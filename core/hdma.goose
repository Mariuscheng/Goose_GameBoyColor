// CGB VRAM DMA 控制器 (0xFF51..=0xFF55)
// 支援 GDMA (立即搬移) 與 HDMA (每次進入 HBlank 搬移 16 bytes)

namespace core;

import core.mmu;

struct Hdma {
    src: u16 = 0x0000,
    dst: u16 = 0x8000,
    blocks_remaining: u8 = 0, // 剩餘 16-byte 區塊數 (0..128)
    active: bool = false,     // 是否處於 HBlank DMA 進行中
}

fn hdma_reset(h: Hdma&) {
    h.src = 0x0000;
    h.dst = 0x8000;
    h.blocks_remaining = 0;
    h.active = false;
}

fn hdma_transfer_block(h: Hdma&, m: Mmu&) {
    for i in 16 {
        let byte = mmu_read_dma(m, h.src + (i as u16));
        let vram_addr = 0x8000 | ((h.dst + (i as u16)) & 0x1FFF);
        mmu_write_vram_current(m, vram_addr, byte);
    }
    h.src += 16;
    h.dst = 0x8000 | ((h.dst + 16) & 0x1FFF);
}

fn hdma_read(h: const Hdma&, addr: u16) -> u8 {
    if addr == 0xFF55 {
        if h.active && h.blocks_remaining > 0 {
            return (h.blocks_remaining - 1) & 0x7F; // Bit 7 = 0 表示進行中
        }
        if h.blocks_remaining > 0 {
            // 被中止的 HDMA：Bit 7 = 1 + 剩餘區塊數 - 1
            return 0x80 | ((h.blocks_remaining - 1) & 0x7F);
        }
        return 0xFF; // 已完成或未啟動
    }
    0xFF // 0xFF51..0xFF54 為唯寫
}

// 寫入 0xFF51..=0xFF55；回傳因 GDMA 阻塞的 CPU T-cycles（正常速度 32T/塊，雙倍速 64T/塊）
fn hdma_write(h: Hdma&, m: Mmu&, addr: u16, val: u8, double_speed: bool) -> u32 {
    match addr {
        0xFF51 => {
            h.src = (h.src & 0x00FF) | ((val as u16) << 8);
            0
        },
        0xFF52 => {
            h.src = (h.src & 0xFF00) | (val & 0xF0);
            0
        },
        0xFF53 => {
            h.dst = 0x8000 | (h.dst & 0x00FF) | (((val & 0x1F) as u16) << 8);
            0
        },
        0xFF54 => {
            h.dst = 0x8000 | (h.dst & 0x1F00) | (val & 0xF0);
            0
        },
        0xFF55 => {
            let is_hblank_mode = (val & 0x80) != 0;
            // 若 HBlank HDMA 正在執行且寫入 Bit 7 = 0 -> 中止 HDMA
            if h.active && !is_hblank_mode {
                h.active = false;
                return 0;
            }

            let blocks = (val & 0x7F) + 1; // 1..128 塊 (16..2048 bytes)
            if is_hblank_mode {
                h.blocks_remaining = blocks;
                h.active = true;
                return 0;
            } else {
                // GDMA：立刻搬移全部區塊
                for _ in blocks {
                    hdma_transfer_block(h, m);
                }
                h.blocks_remaining = 0;
                h.active = false;
                let per_block: u32 = if double_speed { 64 } else { 32 };
                return blocks * per_block;
            }
        },
        _ => 0,
    }
}

// PPU 每次在可見行進入 HBlank (且 CPU 非 Halted) 時呼叫，搬移 16 bytes
fn hdma_step_hblank(h: Hdma&, m: Mmu&, double_speed: bool) -> u32 {
    if !h.active || h.blocks_remaining == 0 {
        return 0;
    }
    hdma_transfer_block(h, m);
    h.blocks_remaining -= 1;
    if h.blocks_remaining == 0 {
        h.active = false;
    }
    if double_speed { 64 } else { 32 }
}
