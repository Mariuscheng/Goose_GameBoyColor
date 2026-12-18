// 頂層 GameBoy Color 系統容器：統一匯流排路由、雙速時鐘推進與 Level 1 接線驗證
// 零 unsafe、零裸指標、零雙份中斷狀態

namespace core;

import std;
import core.types;
import core.cart;
import core.interrupts;
import core.timer;
import core.joypad;
import core.cpu;
import core.mmu;
import core.hdma;
import core.ppu;
import core.apu;

struct GameBoy {
    cgb_mode: bool = true,
    double_speed: bool = false,       // 0xFF4D KEY1 Bit 7
    speed_switch_armed: bool = false, // 0xFF4D KEY1 Bit 0
    cpu_halted: bool = false,         // 供 HDMA 判斷 CPU 是否處於 Halted

    cpu: Cpu = Cpu {},
    ppu: Ppu = Ppu {},
    apu: Apu = Apu {},
    timer: Timer = Timer {},
    joypad: Joypad = Joypad {},
    interrupts: Interrupts = Interrupts {},
    hdma: Hdma = Hdma {},

    pending_gdma_cycles: u32 = 0,
    total_cpu_cycles: u64 = 0,
    total_base_cycles: u64 = 0,

    // mmu 含可成長 rom 陣列，置於 struct 最後
    mmu: Mmu = Mmu {},
}

fn gb_reset(gb: GameBoy&, cgb_mode: bool) {
    gb.cgb_mode = cgb_mode;
    gb.double_speed = false;
    gb.speed_switch_armed = false;
    gb.cpu_halted = false;
    gb.pending_gdma_cycles = 0;
    gb.total_cpu_cycles = 0;
    gb.total_base_cycles = 0;

    cpu_reset(gb.cpu, cgb_mode);
    mmu_reset(gb.mmu);
    hdma_reset(gb.hdma);
    ppu_reset(gb.ppu, cgb_mode);
    apu_reset(gb.apu, cgb_mode);
    irq_reset(gb.interrupts);
    gb.timer = Timer {};
    apu_sync_div(gb.apu, gb.timer.div, gb.double_speed);
    gb.joypad = Joypad {};
}

fn gb_load_rom(gb: GameBoy&, path: const u8[:]) -> bool {
    if !cart_load_rom(gb.mmu.cart, path) {
        return false;
    }
    gb_reset(gb, cart_is_cgb(gb.mmu.cart));
    true
}

fn gb_set_key(gb: GameBoy&, key: JoypadKey, pressed: bool) {
    joypad_set_key(gb.joypad, key, pressed, gb.interrupts);
}

// CGB KEY1 + STOP 雙倍速切換：成功切換回傳 true
fn gb_try_speed_switch(gb: GameBoy&) -> bool {
    if !gb.cgb_mode || !gb.speed_switch_armed {
        return false;
    }
    gb.double_speed = !gb.double_speed;
    gb.speed_switch_armed = false;
    gb.timer.div = 0;
    apu_sync_div(gb.apu, gb.timer.div, gb.double_speed);
    true
}

// 雙時鐘域推進：
// - CPU / Timer / Joypad 延遲跑在 cpu_cycles (4.19MHz 或 8.38MHz)
// - PPU / APU / HDMA 跑在恆定 4.194304 MHz 的 base_cycles = double_speed ? cpu_cycles / 2 : cpu_cycles
fn gb_advance_cycles(gb: GameBoy&, cpu_cycles: u32) {
    let base_cycles = if gb.double_speed { cpu_cycles / 2 } else { cpu_cycles };
    gb.total_cpu_cycles += cpu_cycles;
    gb.total_base_cycles += base_cycles;

    for _ in cpu_cycles {
        timer_tick(gb.timer, gb.interrupts);
        apu_sync_div(gb.apu, gb.timer.div, gb.double_speed);
        irq_tick_joypad_delay(gb.interrupts);
    }

    var hdma_stall_cpu: u32 = 0;
    for _ in base_cycles {
        ppu_tick(gb.ppu, gb.mmu, gb.interrupts, gb.cgb_mode);
        apu_tick(gb.apu);
        if gb.cgb_mode && gb.ppu.entered_hblank && !gb.cpu_halted {
            hdma_stall_cpu += hdma_step_hblank(gb.hdma, gb.mmu, gb.double_speed);
        }
    }

    // HDMA 搬移 16 bytes 期間 CPU 暫停，但 Timer、PPU 與 APU 仍持續計時
    if hdma_stall_cpu > 0 {
        let stall_base = if gb.double_speed { hdma_stall_cpu / 2 } else { hdma_stall_cpu };
        gb.total_cpu_cycles += hdma_stall_cpu;
        gb.total_base_cycles += stall_base;
        for _ in hdma_stall_cpu {
            timer_tick(gb.timer, gb.interrupts);
            apu_sync_div(gb.apu, gb.timer.div, gb.double_speed);
            irq_tick_joypad_delay(gb.interrupts);
        }
        for _ in stall_base {
            ppu_tick(gb.ppu, gb.mmu, gb.interrupts, gb.cgb_mode);
            apu_tick(gb.apu);
        }
    }
}

// --- 統一匯流排讀寫 (0x0000..=0xFFFF) ---------------------------------------

fn bus_read(gb: const GameBoy&, addr: u16) -> u8 {
    if addr < 0x8000 {
        return cart_read_rom(gb.mmu.cart, addr);
    } else if addr < 0xA000 {
        if ppu_vram_locked(gb.ppu) { return 0xFF; }
        return mmu_read_vram_current(gb.mmu, addr);
    } else if addr < 0xC000 {
        return cart_read_ram(gb.mmu.cart, addr);
    } else if addr < 0xFE00 {
        return mmu_read_wram(gb.mmu, addr);
    } else if addr < 0xFEA0 {
        if ppu_oam_locked(gb.ppu) { return 0xFF; }
        return gb.mmu.oam[(addr - 0xFE00) as i64];
    } else if addr < 0xFF00 {
        return 0xFF; // 禁止區域
    } else if addr < 0xFF80 {
        // I/O 暫存器區
        if addr == 0xFF00 { return joypad_read(gb.joypad); }
        if addr == 0xFF01 || addr == 0xFF02 { return mmu_read_serial(gb.mmu, addr); }
        if addr >= 0xFF04 && addr <= 0xFF07 { return timer_read(gb.timer, addr); }
        if addr == 0xFF0F { return irq_read_if(gb.interrupts); }
        if addr >= 0xFF10 && addr <= 0xFF3F { return apu_read(gb.apu, addr, gb.cgb_mode); }
        if addr >= 0xFF40 && addr <= 0xFF4B { return ppu_read_reg(gb.ppu, addr); }

        // CGB 專屬暫存器（DMG 模式下讀回 0xFF）
        if gb.cgb_mode {
            if addr == 0xFF4D {
                let spd: u8 = if gb.double_speed { 0x80 } else { 0x00 };
                let arm: u8 = if gb.speed_switch_armed { 0x01 } else { 0x00 };
                return spd | 0x7E | arm;
            }
            if addr == 0xFF4F { return mmu_read_vbk(gb.mmu); }
            if addr >= 0xFF51 && addr <= 0xFF55 { return hdma_read(gb.hdma, addr); }
            if addr >= 0xFF68 && addr <= 0xFF6C { return ppu_read_cgb_reg(gb.ppu, addr); }
            if addr == 0xFF70 { return mmu_read_svbk(gb.mmu); }
        }
        return 0xFF;
    } else if addr < 0xFFFF {
        return gb.mmu.hram[(addr - 0xFF80) as i64];
    } else {
        return gb.interrupts.ie;
    }
}

fn bus_write(gb: GameBoy&, addr: u16, val: u8) {
    if addr < 0x8000 {
        cart_write_rom(gb.mmu.cart, addr, val);
    } else if addr < 0xA000 {
        if !ppu_vram_locked(gb.ppu) {
            mmu_write_vram_current(gb.mmu, addr, val);
        }
    } else if addr < 0xC000 {
        cart_write_ram(gb.mmu.cart, addr, val);
    } else if addr < 0xFE00 {
        mmu_write_wram(gb.mmu, addr, val);
    } else if addr < 0xFEA0 {
        if !ppu_oam_locked(gb.ppu) {
            gb.mmu.oam[(addr - 0xFE00) as i64] = val;
        }
    } else if addr < 0xFF00 {
        // 禁止區域忽略
    } else if addr < 0xFF80 {
        if addr == 0xFF00 {
            joypad_write(gb.joypad, val);
        } else if addr == 0xFF01 || addr == 0xFF02 {
            mmu_write_serial(gb.mmu, addr, val, gb.interrupts);
        } else if addr >= 0xFF04 && addr <= 0xFF07 {
            timer_write(gb.timer, addr, val);
            if addr == 0xFF04 {
                apu_sync_div(gb.apu, gb.timer.div, gb.double_speed);
            }
        } else if addr == 0xFF0F {
            irq_write_if(gb.interrupts, val);
        } else if addr >= 0xFF10 && addr <= 0xFF3F {
            apu_write(gb.apu, addr, val, gb.cgb_mode);
        } else if addr == 0xFF46 {
            ppu_write_reg(gb.ppu, addr, val, gb.interrupts);
            mmu_perform_oam_dma(gb.mmu, val);
        } else if addr >= 0xFF40 && addr <= 0xFF4B {
            ppu_write_reg(gb.ppu, addr, val, gb.interrupts);
        } else if gb.cgb_mode {
            if addr == 0xFF4D {
                gb.speed_switch_armed = (val & 0x01) != 0;
            } else if addr == 0xFF4F {
                mmu_write_vbk(gb.mmu, val);
            } else if addr >= 0xFF51 && addr <= 0xFF55 {
                let stall = hdma_write(gb.hdma, gb.mmu, addr, val, gb.double_speed);
                gb.pending_gdma_cycles += stall;
            } else if addr >= 0xFF68 && addr <= 0xFF6C {
                ppu_write_cgb_reg(gb.ppu, addr, val);
            } else if addr == 0xFF70 {
                mmu_write_svbk(gb.mmu, val);
            }
        }
    } else if addr < 0xFFFF {
        gb.mmu.hram[(addr - 0xFF80) as i64] = val;
    } else {
        gb.interrupts.ie = val;
    }
}

fn bus_read16(gb: const GameBoy&, addr: u16) -> u16 {
    let lo = bus_read(gb, addr) as u16;
    let hi = bus_read(gb, addr + 1) as u16;
    lo | (hi << 8)
}

fn bus_write16(gb: GameBoy&, addr: u16, val: u16) {
    bus_write(gb, addr, (val & 0xFF) as u8);
    bus_write(gb, addr + 1, ((val >> 8) & 0xFF) as u8);
}

// --- Level 1：10 項 GBC 硬體接線單元測試 (對應 ARCHITECTURE.md §6) ----------

fn check_case(name: const u8[:], ok: bool, passed: i64&, failed: i64&) {
    if ok {
        print("[PASS] ", name);
        passed += 1;
    } else {
        print("[FAIL] ", name);
        failed += 1;
    }
}

fn verify_wiring() -> bool {
    print("=== Level 1: GBC 匯流排與硬體接線驗證 ===");
    var passed: i64 = 0;
    var failed: i64 = 0;

    // 準備一張含 4 個 Bank (64KB) 的 MBC5 + CGB 測試 ROM
    var fake_rom: u8[>..] = [];
    fake_rom.resize(65536, 0x00);
    fake_rom[0x0143] = 0xC0; // CGB Only
    fake_rom[0x0147] = 0x1B; // MBC5 + RAM + BATTERY
    fake_rom[0x0149] = 0x03; // 32KB RAM (4 banks)
    fake_rom[0x0000] = 0xA0; // Bank 0 標記
    fake_rom[0x4000] = 0xA1; // Bank 1 標記
    fake_rom[0x8000] = 0xA2; // Bank 2 標記
    fake_rom[0xC000] = 0xA3; // Bank 3 標記

    var gb = GameBoy {};
    cart_init_from_bytes(gb.mmu.cart, fake_rom, "");
    gb_reset(gb, true);

    // 1. WRAM 8-Bank 與 Echo RAM 鏡像
    bus_write(gb, 0xFF70, 0); // 寫 0 必須映射 Bank 1
    bus_write(gb, 0xD010, 0x11);
    bus_write(gb, 0xFF70, 3);
    bus_write(gb, 0xD010, 0x5A);
    let echo_b3 = bus_read(gb, 0xF010);
    bus_write(gb, 0xFF70, 4);
    let b4_val = bus_read(gb, 0xD010);
    bus_write(gb, 0xFF70, 1);
    let b1_val = bus_read(gb, 0xD010);
    check_case("1. WRAM 8-Bank (SVBK=0->1) & Echo RAM",
               echo_b3 == 0x5A && b4_val == 0x00 && b1_val == 0x11, passed, failed);

    // 2. VRAM 2-Bank (VBK)
    bus_write(gb, 0xFF4F, 0);
    bus_write(gb, 0x8000, 0x11);
    bus_write(gb, 0xFF4F, 1);
    bus_write(gb, 0x8000, 0x22);
    let vbk1_read = bus_read(gb, 0xFF4F);
    bus_write(gb, 0xFF4F, 0);
    let v0 = bus_read(gb, 0x8000);
    let v1_direct = mmu_read_vram_bank(gb.mmu, 1, 0);
    check_case("2. VRAM 2-Bank (VBK) 獨立讀寫",
               vbk1_read == 0xFF && v0 == 0x11 && v1_direct == 0x22, passed, failed);

    // 3. CRAM 自動遞增 (BCPS/BCPD & OCPS/OCPD)
    bus_write(gb, 0xFF68, 0x80); // Index 0 + Auto-Inc
    bus_write(gb, 0xFF69, 0x1F);
    bus_write(gb, 0xFF69, 0x7C);
    let bcps_after = bus_read(gb, 0xFF68) & 0x3F;
    bus_write(gb, 0xFF68, 0x00);
    let c0 = bus_read(gb, 0xFF69);
    bus_write(gb, 0xFF68, 0x01);
    let c1 = bus_read(gb, 0xFF69);
    check_case("3. CGB CRAM (BCPS/BCPD) 自動遞增",
               bcps_after == 2 && c0 == 0x1F && c1 == 0x7C, passed, failed);

    // 4. GDMA 搬移 (0xFF51..0xFF55)
    for i in 32 { bus_write(gb, (0xC000 + i) as u16, (0x30 + i) as u8); }
    bus_write(gb, 0xFF4F, 1);    // 目標 VRAM Bank 1
    bus_write(gb, 0xFF51, 0xC0);
    bus_write(gb, 0xFF52, 0x00);
    bus_write(gb, 0xFF53, 0x81); // 目標 0x8100
    bus_write(gb, 0xFF54, 0x00);
    gb.pending_gdma_cycles = 0;
    bus_write(gb, 0xFF55, 0x01); // Bit7=0 (GDMA), 2 塊 = 32 bytes
    let gdma_ok = bus_read(gb, 0xFF55) == 0xFF
                  && gb.pending_gdma_cycles == 64
                  && mmu_read_vram_bank(gb.mmu, 1, 0x0100) == 0x30
                  && mmu_read_vram_bank(gb.mmu, 1, 0x011F) == 0x4F;
    check_case("4. CGB GDMA 32B 搬移至 VRAM Bank 1", gdma_ok, passed, failed);

    // 5. HBlank HDMA 分塊搬移
    for i in 32 { bus_write(gb, (0xC100 + i) as u16, (0x70 + i) as u8); }
    bus_write(gb, 0xFF4F, 0);
    bus_write(gb, 0xFF51, 0xC1);
    bus_write(gb, 0xFF52, 0x00);
    bus_write(gb, 0xFF53, 0x82); // 目標 0x8200
    bus_write(gb, 0xFF54, 0x00);
    bus_write(gb, 0xFF55, 0x81); // Bit7=1 (HDMA), 2 塊
    gb.ppu.ly = 0; gb.ppu.dots = 0; gb.ppu.mode = LcdMode.OamSearch;
    gb_advance_cycles(gb, 256);  // 跨過 dot 252 進入第 1 次 HBlank
    let after_b1 = bus_read(gb, 0xFF55) == 0x00
                   && mmu_read_vram_bank(gb.mmu, 0, 0x0200) == 0x70
                   && mmu_read_vram_bank(gb.mmu, 0, 0x0210) == 0x00;
    gb_advance_cycles(gb, 456);  // 跨過下一行進入第 2 次 HBlank
    let after_b2 = bus_read(gb, 0xFF55) == 0xFF
                   && mmu_read_vram_bank(gb.mmu, 0, 0x021F) == 0x8F;
    check_case("5. CGB HBlank HDMA 逐行搬移 16B", after_b1 && after_b2, passed, failed);

    // 6. KEY1 雙倍速切換與雙時鐘域比例 (400 cpu_t -> Timer +400, PPU +200)
    bus_write(gb, 0xFF4D, 0x01);
    let switched = gb_try_speed_switch(gb);
    let key1_val = bus_read(gb, 0xFF4D);
    gb.ppu.ly = 0; gb.ppu.dots = 0; gb.ppu.mode = LcdMode.OamSearch;
    gb_advance_cycles(gb, 400);
    let dual_clk_ok = switched && key1_val == 0xFE
                      && gb.timer.div == 400
                      && gb.ppu.dots == 200;
    check_case("6. KEY1 雙倍速與雙時鐘域 (CPU 400T / PPU 200 dots)", dual_clk_ok, passed, failed);

    // 7. MBC5 Bank 0 可選與多 Bank 切換
    bus_write(gb, 0x2000, 0x00);
    bus_write(gb, 0x3000, 0x00);
    let mbc5_b0 = bus_read(gb, 0x4000); // 必須是 Bank 0 (0xA0)，不可轉 Bank 1！
    bus_write(gb, 0x2000, 0x03);
    let mbc5_b3 = bus_read(gb, 0x4000); // Bank 3 (0xA3)
    check_case("7. MBC5 Bank 0 選取與切頁", mbc5_b0 == 0xA0 && mbc5_b3 == 0xA3, passed, failed);

    // 8. Interrupt 遮罩 + Timer DIV 負緣 + 4T 溢位重載 + Joypad Active-Low
    gb_reset(gb, true);
    bus_write(gb, 0xFF0F, 0x00);
    let if_masked = bus_read(gb, 0xFF0F) == 0xE0;
    bus_write(gb, 0xFF06, 0x42); // TMA = 0x42
    bus_write(gb, 0xFF05, 0xFF); // TIMA = 0xFF
    bus_write(gb, 0xFF07, 0x05); // TAC Enable + Bit 3
    gb.timer.div = 0x0008;       // Bit 3 = 1
    bus_write(gb, 0xFF04, 0x00); // 寫 DIV 歸零 -> 負緣 -> TIMA 溢位待重載
    let pending_ok = gb.timer.tima == 0x00 && gb.timer.pending_overflow;
    gb_advance_cycles(gb, 4);    // 4T 後應重載 TMA 並拉高 IRQ_TIMER
    let timer_ok = gb.timer.tima == 0x42 && (bus_read(gb, 0xFF0F) & IRQ_TIMER) != 0;

    bus_write(gb, 0xFF00, 0x10); // Bit5=0 選取 Action 鍵 (Start = Bit 3)
    gb_set_key(gb, JoypadKey.Start, true);
    let joy_low = (bus_read(gb, 0xFF00) & 0x08) == 0;
    gb_advance_cycles(gb, 4);
    let joy_irq = (bus_read(gb, 0xFF0F) & IRQ_JOYPAD) != 0;
    check_case("8. Interrupt 遮罩 + Timer 負緣/4T重載 + Joypad Active-Low",
               if_masked && pending_ok && timer_ok && joy_low && joy_irq, passed, failed);

    // 9. OAM DMA 與 PPU Mode 2/3 CPU 存取鎖定
    bus_write(gb, 0xC200, 0xDE);
    bus_write(gb, 0xC29F, 0xAD);
    bus_write(gb, 0xFF46, 0xC2);
    gb.ppu.mode = LcdMode.HBlank;
    let oam_copied = bus_read(gb, 0xFE00) == 0xDE && bus_read(gb, 0xFE9F) == 0xAD;
    bus_write(gb, 0xFF4F, 0);
    bus_write(gb, 0x8000, 0x77);
    gb.ppu.mode = LcdMode.PixelTransfer; // Mode 3 鎖 VRAM & OAM & CRAM
    let locked_ok = bus_read(gb, 0x8000) == 0xFF
                    && bus_read(gb, 0xFE00) == 0xFF
                    && mmu_read_vram_bank(gb.mmu, 0, 0) == 0x77;
    check_case("9. OAM DMA (0xFF46) 與 PPU Mode 3 存取鎖定",
               oam_copied && locked_ok, passed, failed);

    // 10. Serial 輸出與 IRQ
    bus_write(gb, 0xFF0F, 0x00);
    bus_write(gb, 0xFF01, 'O');
    bus_write(gb, 0xFF02, 0x81);
    bus_write(gb, 0xFF01, 'K');
    bus_write(gb, 0xFF02, 0x81);
    let serial_ok = gb.mmu.serial_output == "OK"
                    && (bus_read(gb, 0xFF02) & 0x80) == 0
                    && (bus_read(gb, 0xFF0F) & IRQ_SERIAL) != 0;
    check_case("10. Serial 輸出擷取與 Serial IRQ", serial_ok, passed, failed);

    print("=== 驗證結果: ", passed, " 通過, ", failed, " 失敗 ===");
    failed == 0
}
