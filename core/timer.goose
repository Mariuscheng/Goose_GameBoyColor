// Game Boy 計時器 (0xFF04 DIV, 0xFF05 TIMA, 0xFF06 TMA, 0xFF07 TAC)
// 屬於 CPU 時鐘域（雙倍速模式下以 8.388608 MHz 運作）

namespace core;

import core.interrupts;

struct Timer {
    div: u16 = 0xAB00,          // 內部 16-bit 分頻器，0xFF04 回傳 div >> 8
    tima: u8 = 0x00,            // 0xFF05 - Timer Counter
    tma: u8 = 0x00,             // 0xFF06 - Timer Modulo
    tac: u8 = 0xF8,             // 0xFF07 - Timer Control (高 5 位恆為 1)
    pending_overflow: bool = false,
    overflow_cycles: u8 = 0,    // TIMA 溢位後 4 T-cycles 才重載 TMA 並拉高 IRQ
}

fn timer_bit_value(t: const Timer&) -> u16 {
    let bit_pos: u16 = match t.tac & 0x03 {
        0 => 9, // 4,096 Hz   (每 1024 T-cycles)
        1 => 3, // 262,144 Hz (每 16 T-cycles)
        2 => 5, // 65,536 Hz  (每 64 T-cycles)
        _ => 7, // 16,384 Hz  (每 256 T-cycles)
    };
    (t.div >> bit_pos) & 0x01
}

fn timer_effective_bit(t: const Timer&) -> u16 {
    if (t.tac & 0x04) != 0 {
        timer_bit_value(t)
    } else {
        0
    }
}

fn timer_increment_tima(t: Timer&) {
    if t.tima == 0xFF {
        t.tima = 0x00;
        t.pending_overflow = true;
        t.overflow_cycles = 4;
    } else {
        t.tima += 1;
    }
}

// 每個 CPU T-cycle 呼叫一次
fn timer_tick(t: Timer&, ir: Interrupts&) {
    if t.pending_overflow {
        if t.overflow_cycles > 0 {
            t.overflow_cycles -= 1;
        }
        if t.overflow_cycles == 0 {
            t.pending_overflow = false;
            t.tima = t.tma;
            irq_request(ir, IRQ_TIMER);
        }
    }

    let old_eff = timer_effective_bit(t);
    t.div += 1; // Goose 無號整數自動 wrap (u16)
    let new_eff = timer_effective_bit(t);

    if old_eff == 1 && new_eff == 0 {
        timer_increment_tima(t);
    }
}

fn timer_read(t: const Timer&, addr: u16) -> u8 {
    match addr {
        0xFF04 => (t.div >> 8) as u8,
        0xFF05 => t.tima,
        0xFF06 => t.tma,
        0xFF07 => t.tac | 0xF8,
        _ => 0xFF,
    }
}

fn timer_write(t: Timer&, addr: u16, val: u8) {
    match addr {
        0xFF04 => {
            // 寫入任何值將 DIV 清零，並檢查是否產生負緣
            let old_eff = timer_effective_bit(t);
            t.div = 0;
            if old_eff == 1 {
                timer_increment_tima(t);
            }
        },
        0xFF05 => {
            // 溢位延遲期間寫入 TIMA 會取消溢位重載與中斷
            if t.pending_overflow {
                t.pending_overflow = false;
                t.overflow_cycles = 0;
            }
            t.tima = val;
        },
        0xFF06 => {
            t.tma = val;
        },
        0xFF07 => {
            let old_eff = timer_effective_bit(t);
            t.tac = (val & 0x07) | 0xF8;
            let new_eff = timer_effective_bit(t);
            if old_eff == 1 && new_eff == 0 {
                timer_increment_tima(t);
            }
        },
        _ => {},
    }
}
