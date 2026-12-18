// 記憶體管理單元 (GBC MMU)
// 持有 16KB VRAM (2 Banks)、32KB WRAM (8 Banks)、OAM、HRAM、Serial、OAM DMA 與 Cart

namespace core;

import std;
import core.types;
import core.cart;
import core.interrupts;

struct Mmu {
    // 16KB VRAM: Bank 0 = 0..8191, Bank 1 = 8192..16383
    vram: u8[16384] = [0; 16384],
    vbk: u8 = 0, // 0xFF4F: Bit 0 選擇 VRAM Bank (0 或 1)

    // 32KB WRAM: Bank 0 = 0..4095, Bank 1..7 = 4096..32767
    wram: u8[32768] = [0; 32768],
    svbk: u8 = 1, // 0xFF70: Bits 0..2 選擇 WRAM Bank (寫 0 視為 Bank 1)

    oam: u8[160] = [0; 160],
    hram: u8[127] = [0; 127],

    // Serial 介面 (0xFF01 SB, 0xFF02 SC) - 供 Blargg 測試 ROM 輸出
    serial_data: u8 = 0x00,
    serial_control: u8 = 0x7E,
    serial_output: u8[..4096] = [],

    // 卡帶放在最後（內部尾巴含有可成長 rom: u8[>..]）
    cart: Cart = Cart {},
}

fn mmu_reset(m: Mmu&) {
    for i in 16384 { m.vram[i] = 0; }
    for i in 32768 { m.wram[i] = 0; }
    for i in 160 { m.oam[i] = 0; }
    for i in 127 { m.hram[i] = 0; }
    m.vbk = 0;
    m.svbk = 1;
    m.serial_data = 0x00;
    m.serial_control = 0x7E;
    m.serial_output.resize(0);
}

fn mmu_wram_bank(m: const Mmu&) -> i64 {
    let b = (m.svbk & 0x07) as i64;
    if b == 0 { 1 } else { b }
}

fn mmu_read_vbk(m: const Mmu&) -> u8 {
    0xFE | (m.vbk & 0x01)
}

fn mmu_write_vbk(m: Mmu&, val: u8) {
    m.vbk = val & 0x01;
}

fn mmu_read_svbk(m: const Mmu&) -> u8 {
    0xF8 | (m.svbk & 0x07)
}

fn mmu_write_svbk(m: Mmu&, val: u8) {
    m.svbk = val & 0x07;
}

// 供 PPU 內部直接存取指定 VRAM Bank (0 或 1)，不受 CPU Mode 3 鎖定影響
fn mmu_read_vram_bank(m: const Mmu&, bank: i64, offset: i64) -> u8 {
    let idx = ((bank & 1) * 8192) + (offset & 0x1FFF);
    m.vram[idx]
}

// 供 CPU 或 GDMA/HDMA 存取目前 VBK 指定的 VRAM Bank
fn mmu_read_vram_current(m: const Mmu&, addr: u16) -> u8 {
    let idx = ((m.vbk & 1) as i64) * 8192 + (addr - 0x8000);
    m.vram[idx]
}

fn mmu_write_vram_current(m: Mmu&, addr: u16, val: u8) {
    let idx = ((m.vbk & 1) as i64) * 8192 + (addr - 0x8000);
    m.vram[idx] = val;
}

fn mmu_read_wram(m: const Mmu&, addr: u16) -> u8 {
    // 支援 0xC000..=0xDFFF 以及 0xE000..=0xFDFF (Echo RAM)
    let mapped = if addr >= 0xE000 { addr - 0x2000 } else { addr };
    if mapped < 0xD000 {
        return m.wram[(mapped - 0xC000) as i64];
    }
    let bank = mmu_wram_bank(m);
    m.wram[bank * 4096 + (mapped - 0xD000)]
}

fn mmu_write_wram(m: Mmu&, addr: u16, val: u8) {
    let mapped = if addr >= 0xE000 { addr - 0x2000 } else { addr };
    if mapped < 0xD000 {
        m.wram[(mapped - 0xC000) as i64] = val;
        return;
    }
    let bank = mmu_wram_bank(m);
    m.wram[bank * 4096 + (mapped - 0xD000)] = val;
}

// 供 OAM DMA 與 CGB GDMA/HDMA 讀取來源記憶體（不受 PPU Mode 2/3 鎖定限制）
fn mmu_read_dma(m: const Mmu&, addr: u16) -> u8 {
    if addr < 0x8000 {
        return cart_read_rom(m.cart, addr);
    } else if addr < 0xA000 {
        return mmu_read_vram_current(m, addr);
    } else if addr < 0xC000 {
        return cart_read_ram(m.cart, addr);
    } else if addr < 0xFE00 {
        return mmu_read_wram(m, addr);
    } else if addr < 0xFEA0 {
        return m.oam[(addr - 0xFE00) as i64];
    }
    0xFF
}

// 執行 OAM DMA (0xFF46)：搬移 160 bytes 至 OAM
fn mmu_perform_oam_dma(m: Mmu&, page: u8) {
    let base = (page as u16) << 8;
    for i in 160 {
        m.oam[i] = mmu_read_dma(m, base + (i as u16));
    }
}

fn mmu_read_serial(m: const Mmu&, addr: u16) -> u8 {
    if addr == 0xFF01 { return m.serial_data; }
    if addr == 0xFF02 { return m.serial_control | 0x7E; }
    0xFF
}

fn mmu_write_serial(m: Mmu&, addr: u16, val: u8, ir: Interrupts&) {
    if addr == 0xFF01 {
        m.serial_data = val;
    } else if addr == 0xFF02 {
        m.serial_control = val;
        // Bit 7 = 1 啟動傳輸：擷取字元至 serial_output，立刻完成並觸發 Serial IRQ
        if (val & 0x80) != 0 {
            let ch = m.serial_data;
            if m.serial_output.len < 4096 {
                if (ch >= 0x20 && ch < 0x7F) || ch == 0x0A {
                    m.serial_output.push(ch);
                }
            }
            m.serial_control &= ~0x80;
            m.serial_data = 0xFF;
            irq_request(ir, IRQ_SERIAL);
        }
    }
}
