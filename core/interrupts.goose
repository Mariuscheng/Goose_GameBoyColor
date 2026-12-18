// 中斷控制器：全系統唯一的 IE (0xFFFF) 與 IF (0xFF0F) 真相來源

namespace core;

let IRQ_VBLANK: u8 = 0x01; // Bit 0 -> 0x0040
let IRQ_STAT: u8   = 0x02; // Bit 1 -> 0x0048
let IRQ_TIMER: u8  = 0x04; // Bit 2 -> 0x0050
let IRQ_SERIAL: u8 = 0x08; // Bit 3 -> 0x0058
let IRQ_JOYPAD: u8 = 0x10; // Bit 4 -> 0x0060

struct Interrupts {
    ie: u8 = 0x00,
    if_reg: u8 = 0xE0, // 高 3 位恆為 1
    joypad_delay_active: bool = false,
    joypad_delay_cycles: u8 = 0,
}

fn irq_reset(ir: Interrupts&) {
    ir.ie = 0x00;
    ir.if_reg = 0xE1; // 開機後預設狀態 (高 3 位為 1)
    ir.joypad_delay_active = false;
    ir.joypad_delay_cycles = 0;
}

fn irq_read_if(ir: const Interrupts&) -> u8 {
    ir.if_reg | 0xE0
}

fn irq_write_if(ir: Interrupts&, val: u8) {
    ir.if_reg = val | 0xE0;
}

fn irq_request(ir: Interrupts&, mask: u8) {
    ir.if_reg = (ir.if_reg | mask) | 0xE0;
}

fn irq_schedule_joypad(ir: Interrupts&) {
    if !ir.joypad_delay_active {
        ir.joypad_delay_active = true;
        ir.joypad_delay_cycles = 4;
    }
}

// 每個 CPU T-cycle 呼叫一次，推進 Joypad 中斷延遲
fn irq_tick_joypad_delay(ir: Interrupts&) {
    if !ir.joypad_delay_active { return; }
    if ir.joypad_delay_cycles > 0 {
        ir.joypad_delay_cycles -= 1;
    }
    if ir.joypad_delay_cycles == 0 {
        ir.joypad_delay_active = false;
        ir.if_reg = (ir.if_reg | IRQ_JOYPAD) | 0xE0;
    }
}

fn irq_pending(ir: const Interrupts&) -> u8 {
    ir.ie & ir.if_reg & 0x1F
}
