// Sharp LR35902 完整指令解碼器 (M-cycle 精確步進)
// 涵蓋全部 256 條 Unprefixed 與 256 條 CB-Prefixed 指令、中斷派發、EI 延遲、HALT bug、CGB STOP 雙倍速切換

namespace core;

import std;
import os;
import core.types;
import core.interrupts;
import core.cpu;
import core.mmu;
import core.gameboy;

// --- M-cycle 記憶體與時序原語 (1 M-cycle = 4 CPU T-cycles) -------------------

fn tick_m(gb: GameBoy&) {
    gb_advance_cycles(gb, 4);
}

fn cpu_read(gb: GameBoy&, addr: u16) -> u8 {
    let v = bus_read(gb, addr);
    tick_m(gb);
    v
}

fn cpu_write(gb: GameBoy&, addr: u16, val: u8) {
    bus_write(gb, addr, val);
    tick_m(gb);
    // 若寫入 0xFF55 觸發 GDMA，消耗其對應的阻塞週期
    if gb.pending_gdma_cycles > 0 {
        let stall = gb.pending_gdma_cycles;
        gb.pending_gdma_cycles = 0;
        gb_advance_cycles(gb, stall);
    }
}

fn cpu_fetch8(gb: GameBoy&) -> u8 {
    let v = cpu_read(gb, gb.cpu.pc);
    if gb.cpu.halt_bug {
        gb.cpu.halt_bug = false;
    } else {
        gb.cpu.pc += 1;
    }
    v
}

fn cpu_fetch16(gb: GameBoy&) -> u16 {
    let lo = cpu_fetch8(gb) as u16;
    let hi = cpu_fetch8(gb) as u16;
    lo | (hi << 8)
}

fn cpu_push16(gb: GameBoy&, val: u16) {
    tick_m(gb); // PUSH / CALL / RST / IRQ 皆有 1 個內部 M-cycle
    gb.cpu.sp -= 1;
    cpu_write(gb, gb.cpu.sp, (val >> 8) as u8);
    gb.cpu.sp -= 1;
    cpu_write(gb, gb.cpu.sp, val as u8);
}

fn cpu_pop16(gb: GameBoy&) -> u16 {
    let lo = cpu_read(gb, gb.cpu.sp) as u16;
    gb.cpu.sp += 1;
    let hi = cpu_read(gb, gb.cpu.sp) as u16;
    gb.cpu.sp += 1;
    lo | (hi << 8)
}

// --- 8-bit 通用暫存器編碼 (0=B, 1=C, 2=D, 3=E, 4=H, 5=L, 6=(HL), 7=A) --------

fn read_r8(gb: GameBoy&, idx: u8) -> u8 {
    match idx & 7 {
        0 => gb.cpu.b,
        1 => gb.cpu.c,
        2 => gb.cpu.d,
        3 => gb.cpu.e,
        4 => gb.cpu.h,
        5 => gb.cpu.l,
        6 => cpu_read(gb, cpu_hl(gb.cpu)),
        _ => gb.cpu.a,
    }
}

fn write_r8(gb: GameBoy&, idx: u8, val: u8) {
    match idx & 7 {
        0 => { gb.cpu.b = val; },
        1 => { gb.cpu.c = val; },
        2 => { gb.cpu.d = val; },
        3 => { gb.cpu.e = val; },
        4 => { gb.cpu.h = val; },
        5 => { gb.cpu.l = val; },
        6 => { cpu_write(gb, cpu_hl(gb.cpu), val); },
        _ => { gb.cpu.a = val; },
    }
}

fn check_cond(cpu: const Cpu&, cc: u8) -> bool {
    match cc & 3 {
        0 => !flag_z(cpu), // NZ
        1 => flag_z(cpu),  // Z
        2 => !flag_c(cpu), // NC
        _ => flag_c(cpu),  // C
    }
}

// --- ALU 輔助運算 -------------------------------------------------------------

fn alu_add(cpu: Cpu&, v: u8) {
    let a = cpu.a as i64;
    let b = v as i64;
    let sum = a + b;
    let res = (sum & 0xFF) as u8;
    cpu.a = res;
    set_flags(cpu, res == 0, false, ((a & 0xF) + (b & 0xF)) > 0xF, sum > 0xFF);
}

fn alu_adc(cpu: Cpu&, v: u8) {
    let a = cpu.a as i64;
    let b = v as i64;
    let c: i64 = if flag_c(cpu) { 1 } else { 0 };
    let sum = a + b + c;
    let res = (sum & 0xFF) as u8;
    cpu.a = res;
    set_flags(cpu, res == 0, false, ((a & 0xF) + (b & 0xF) + c) > 0xF, sum > 0xFF);
}

fn alu_sub(cpu: Cpu&, v: u8) {
    let a = cpu.a as i64;
    let b = v as i64;
    let diff = a - b;
    let res = (diff & 0xFF) as u8;
    cpu.a = res;
    set_flags(cpu, res == 0, true, (a & 0xF) < (b & 0xF), a < b);
}

fn alu_sbc(cpu: Cpu&, v: u8) {
    let a = cpu.a as i64;
    let b = v as i64;
    let c: i64 = if flag_c(cpu) { 1 } else { 0 };
    let diff = a - b - c;
    let res = (diff & 0xFF) as u8;
    cpu.a = res;
    set_flags(cpu, res == 0, true, (a & 0xF) < (b & 0xF) + c, a < b + c);
}

fn alu_and(cpu: Cpu&, v: u8) {
    let res = cpu.a & v;
    cpu.a = res;
    set_flags(cpu, res == 0, false, true, false);
}

fn alu_xor(cpu: Cpu&, v: u8) {
    let res = cpu.a ^ v;
    cpu.a = res;
    set_flags(cpu, res == 0, false, false, false);
}

fn alu_or(cpu: Cpu&, v: u8) {
    let res = cpu.a | v;
    cpu.a = res;
    set_flags(cpu, res == 0, false, false, false);
}

fn alu_cp(cpu: Cpu&, v: u8) {
    let a = cpu.a as i64;
    let b = v as i64;
    set_flags(cpu, a == b, true, (a & 0xF) < (b & 0xF), a < b);
}

fn alu_op(cpu: Cpu&, kind: u8, v: u8) {
    match kind & 7 {
        0 => alu_add(cpu, v),
        1 => alu_adc(cpu, v),
        2 => alu_sub(cpu, v),
        3 => alu_sbc(cpu, v),
        4 => alu_and(cpu, v),
        5 => alu_xor(cpu, v),
        6 => alu_or(cpu, v),
        _ => alu_cp(cpu, v),
    }
}

fn alu_inc8(cpu: Cpu&, v: u8) -> u8 {
    let res = v + 1;
    set_flags(cpu, res == 0, false, (v & 0x0F) == 0x0F, flag_c(cpu));
    res
}

fn alu_dec8(cpu: Cpu&, v: u8) -> u8 {
    let res = v - 1;
    set_flags(cpu, res == 0, true, (v & 0x0F) == 0x00, flag_c(cpu));
    res
}

fn alu_add_hl(gb: GameBoy&, v: u16) {
    let hl = cpu_hl(gb.cpu) as i64;
    let rhs = v as i64;
    let sum = hl + rhs;
    cpu_set_hl(gb.cpu, (sum & 0xFFFF) as u16);
    set_flags(gb.cpu, flag_z(gb.cpu), false, ((hl & 0x0FFF) + (rhs & 0x0FFF)) > 0x0FFF, sum > 0xFFFF);
    tick_m(gb);
}

fn alu_add_sp_e8(cpu: Cpu&, raw: u8) -> u16 {
    let sp = cpu.sp as i64;
    let signed: i64 = if raw >= 0x80 { (raw as i64) - 256 } else { raw };
    let u = raw as i64;
    let h = ((sp & 0x0F) + (u & 0x0F)) > 0x0F;
    let c = ((sp & 0xFF) + (u & 0xFF)) > 0xFF;
    set_flags(cpu, false, false, h, c);
    ((sp + signed) & 0xFFFF) as u16
}

fn alu_daa(cpu: Cpu&) {
    var a = cpu.a as i64;
    var adjust: i64 = 0;
    var carry = flag_c(cpu);
    if !flag_n(cpu) {
        if carry || a > 0x99 {
            adjust |= 0x60;
            carry = true;
        }
        if flag_h(cpu) || (a & 0x0F) > 0x09 {
            adjust |= 0x06;
        }
        a = (a + adjust) & 0xFF;
    } else {
        if carry { adjust |= 0x60; }
        if flag_h(cpu) { adjust |= 0x06; }
        a = (a - adjust) & 0xFF;
    }
    cpu.a = a as u8;
    set_flags(cpu, a == 0, flag_n(cpu), false, carry);
}

// --- 0xCB 前綴指令 (全部 256 條，純位元公式解碼) ------------------------------

fn exec_cb(gb: GameBoy&) {
    let op = cpu_fetch8(gb);
    let r = op & 7;
    let y = (op >> 3) & 7;
    let group = op >> 6;

    let v = read_r8(gb, r);
    match group {
        0 => {
            // Rotate / Shift / SWAP
            var res: u8 = 0;
            var carry = false;
            match y {
                0 => { // RLC
                    carry = (v & 0x80) != 0;
                    res = (v << 1) | (if carry { 1 } else { 0 });
                },
                1 => { // RRC
                    carry = (v & 0x01) != 0;
                    res = (v >> 1) | (if carry { 0x80 } else { 0 });
                },
                2 => { // RL
                    let old_c: u8 = if flag_c(gb.cpu) { 1 } else { 0 };
                    carry = (v & 0x80) != 0;
                    res = (v << 1) | old_c;
                },
                3 => { // RR
                    let old_c: u8 = if flag_c(gb.cpu) { 0x80 } else { 0 };
                    carry = (v & 0x01) != 0;
                    res = (v >> 1) | old_c;
                },
                4 => { // SLA
                    carry = (v & 0x80) != 0;
                    res = v << 1;
                },
                5 => { // SRA (保留符號位 Bit 7)
                    carry = (v & 0x01) != 0;
                    res = (v >> 1) | (v & 0x80);
                },
                6 => { // SWAP
                    carry = false;
                    res = (v << 4) | (v >> 4);
                },
                _ => { // SRL
                    carry = (v & 0x01) != 0;
                    res = v >> 1;
                },
            }
            set_flags(gb.cpu, res == 0, false, false, carry);
            write_r8(gb, r, res);
        },
        1 => {
            // BIT y, r (不寫回)
            let bit_zero = (v & (1 as u8 << y)) == 0;
            set_flags(gb.cpu, bit_zero, false, true, flag_c(gb.cpu));
        },
        2 => {
            // RES y, r
            let mask: u8 = ~(1 as u8 << y);
            write_r8(gb, r, v & mask);
        },
        _ => {
            // SET y, r
            let mask: u8 = 1 as u8 << y;
            write_r8(gb, r, v | mask);
        },
    }
}

// --- CPU 單步執行 (含中斷派發、HALT、EI 延遲與 256 條 Unprefixed 指令) ---------

fn cpu_step(gb: GameBoy&) {
    let pending = irq_pending(gb.interrupts);

    // 1. 若處於 HALT 狀態
    if gb.cpu.state == CpuState.Halted {
        if pending != 0 {
            gb.cpu.state = CpuState.Running;
            gb.cpu_halted = false;
        } else {
            tick_m(gb);
            return;
        }
    }

    // 2. 若 IME 已啟用且有待處理中斷 -> 固定消耗 5 M-cycles (20 T-cycles)
    if gb.cpu.ime == ImeState.Enabled && pending != 0 {
        gb.cpu.ime = ImeState.Disabled;
        var bit: u8 = 0;
        while bit < 5 {
            if (pending & (1 as u8 << bit)) != 0 { break; }
            bit += 1;
        }
        gb.interrupts.if_reg &= ~(1 as u8 << bit);
        gb.interrupts.if_reg |= 0xE0;

        tick_m(gb); // 2 個內部 M-cycles (+ push16 內的 1M + 2寫 = 共 5M = 20T)
        tick_m(gb);
        let cur_pc = gb.cpu.pc;
        cpu_push16(gb, cur_pc);
        gb.cpu.pc = 0x0040 + ((bit as u16) * 8);
        return;
    }

    // 記錄 EI 延遲狀態：本條指令執行完畢後若仍為 Pending 才正式啟用 IME
    let promote_ime = gb.cpu.ime == ImeState.Pending;

    let op = cpu_fetch8(gb);
    gb.cpu.instr_count += 1;

    // 3. 區塊快速解碼：LD r8, r8 (0x40..=0x7F，排除 0x76 HALT)
    if op >= 0x40 && op <= 0x7F {
        if op == 0x76 {
            // HALT + HALT bug
            if gb.cpu.ime == ImeState.Disabled && irq_pending(gb.interrupts) != 0 {
                gb.cpu.halt_bug = true;
            } else {
                gb.cpu.state = CpuState.Halted;
                gb.cpu_halted = true;
            }
        } else {
            let dst = (op >> 3) & 7;
            let src = op & 7;
            let v = read_r8(gb, src);
            write_r8(gb, dst, v);
        }
    } else if op >= 0x80 && op <= 0xBF {
        // 8-bit ALU A, r8 (0x80..=0xBF)
        let kind = (op >> 3) & 7;
        let v = read_r8(gb, op & 7);
        alu_op(gb.cpu, kind, v);
    } else {
        // 其餘 Unprefixed 指令
        match op {
            0x00 => {}, // NOP
            0x10 => {
                // STOP：CGB 雙倍速切換或消耗 padding byte
                let _ = cpu_fetch8(gb);
                let _ = gb_try_speed_switch(gb);
            },

            // LD rr, d16
            0x01 => { let v = cpu_fetch16(gb); cpu_set_bc(gb.cpu, v); },
            0x11 => { let v = cpu_fetch16(gb); cpu_set_de(gb.cpu, v); },
            0x21 => { let v = cpu_fetch16(gb); cpu_set_hl(gb.cpu, v); },
            0x31 => { gb.cpu.sp = cpu_fetch16(gb); },

            // LD (rr), A & LD A, (rr)
            0x02 => { cpu_write(gb, cpu_bc(gb.cpu), gb.cpu.a); },
            0x12 => { cpu_write(gb, cpu_de(gb.cpu), gb.cpu.a); },
            0x22 => { let hl = cpu_hl(gb.cpu); cpu_write(gb, hl, gb.cpu.a); cpu_set_hl(gb.cpu, hl + 1); },
            0x32 => { let hl = cpu_hl(gb.cpu); cpu_write(gb, hl, gb.cpu.a); cpu_set_hl(gb.cpu, hl - 1); },

            0x0A => { gb.cpu.a = cpu_read(gb, cpu_bc(gb.cpu)); },
            0x1A => { gb.cpu.a = cpu_read(gb, cpu_de(gb.cpu)); },
            0x2A => { let hl = cpu_hl(gb.cpu); gb.cpu.a = cpu_read(gb, hl); cpu_set_hl(gb.cpu, hl + 1); },
            0x3A => { let hl = cpu_hl(gb.cpu); gb.cpu.a = cpu_read(gb, hl); cpu_set_hl(gb.cpu, hl - 1); },

            // LD (a16), SP
            0x08 => {
                let addr = cpu_fetch16(gb);
                cpu_write(gb, addr, gb.cpu.sp as u8);
                cpu_write(gb, addr + 1, (gb.cpu.sp >> 8) as u8);
            },

            // INC rr / DEC rr (2 M-cycles，不影響旗標)
            0x03 => { cpu_set_bc(gb.cpu, cpu_bc(gb.cpu) + 1); tick_m(gb); },
            0x13 => { cpu_set_de(gb.cpu, cpu_de(gb.cpu) + 1); tick_m(gb); },
            0x23 => { cpu_set_hl(gb.cpu, cpu_hl(gb.cpu) + 1); tick_m(gb); },
            0x33 => { gb.cpu.sp += 1; tick_m(gb); },

            0x0B => { cpu_set_bc(gb.cpu, cpu_bc(gb.cpu) - 1); tick_m(gb); },
            0x1B => { cpu_set_de(gb.cpu, cpu_de(gb.cpu) - 1); tick_m(gb); },
            0x2B => { cpu_set_hl(gb.cpu, cpu_hl(gb.cpu) - 1); tick_m(gb); },
            0x3B => { gb.cpu.sp -= 1; tick_m(gb); },

            // ADD HL, rr
            0x09 => alu_add_hl(gb, cpu_bc(gb.cpu)),
            0x19 => alu_add_hl(gb, cpu_de(gb.cpu)),
            0x29 => alu_add_hl(gb, cpu_hl(gb.cpu)),
            0x39 => alu_add_hl(gb, gb.cpu.sp),

            // INC r8 / DEC r8
            0x04, 0x0C, 0x14, 0x1C, 0x24, 0x2C, 0x34, 0x3C => {
                let r = (op >> 3) & 7;
                let v = read_r8(gb, r);
                write_r8(gb, r, alu_inc8(gb.cpu, v));
            },
            0x05, 0x0D, 0x15, 0x1D, 0x25, 0x2D, 0x35, 0x3D => {
                let r = (op >> 3) & 7;
                let v = read_r8(gb, r);
                write_r8(gb, r, alu_dec8(gb.cpu, v));
            },

            // LD r8, d8
            0x06, 0x0E, 0x16, 0x1E, 0x26, 0x2E, 0x36, 0x3E => {
                let r = (op >> 3) & 7;
                let v = cpu_fetch8(gb);
                write_r8(gb, r, v);
            },

            // 累加器旋轉 (Z 一律清為 0)
            0x07 => { // RLCA
                let c = (gb.cpu.a & 0x80) != 0;
                gb.cpu.a = (gb.cpu.a << 1) | (if c { 1 } else { 0 });
                set_flags(gb.cpu, false, false, false, c);
            },
            0x0F => { // RRCA
                let c = (gb.cpu.a & 0x01) != 0;
                gb.cpu.a = (gb.cpu.a >> 1) | (if c { 0x80 } else { 0 });
                set_flags(gb.cpu, false, false, false, c);
            },
            0x17 => { // RLA
                let old_c: u8 = if flag_c(gb.cpu) { 1 } else { 0 };
                let c = (gb.cpu.a & 0x80) != 0;
                gb.cpu.a = (gb.cpu.a << 1) | old_c;
                set_flags(gb.cpu, false, false, false, c);
            },
            0x1F => { // RRA
                let old_c: u8 = if flag_c(gb.cpu) { 0x80 } else { 0 };
                let c = (gb.cpu.a & 0x01) != 0;
                gb.cpu.a = (gb.cpu.a >> 1) | old_c;
                set_flags(gb.cpu, false, false, false, c);
            },

            // DAA / CPL / SCF / CCF
            0x27 => alu_daa(gb.cpu),
            0x2F => {
                gb.cpu.a = ~gb.cpu.a;
                set_flags(gb.cpu, flag_z(gb.cpu), true, true, flag_c(gb.cpu));
            },
            0x37 => { set_flags(gb.cpu, flag_z(gb.cpu), false, false, true); },
            0x3F => { set_flags(gb.cpu, flag_z(gb.cpu), false, false, !flag_c(gb.cpu)); },

            // JR e8 & JR cc, e8
            0x18 => {
                let raw = cpu_fetch8(gb);
                let rel: i64 = if raw >= 0x80 { (raw as i64) - 256 } else { raw };
                gb.cpu.pc = ((gb.cpu.pc + rel) & 0xFFFF) as u16;
                tick_m(gb);
            },
            0x20, 0x28, 0x30, 0x38 => {
                let raw = cpu_fetch8(gb);
                if check_cond(gb.cpu, (op >> 3) & 3) {
                    let rel: i64 = if raw >= 0x80 { (raw as i64) - 256 } else { raw };
                    gb.cpu.pc = ((gb.cpu.pc + rel) & 0xFFFF) as u16;
                    tick_m(gb);
                }
            },

            // ALU A, d8
            0xC6, 0xCE, 0xD6, 0xDE, 0xE6, 0xEE, 0xF6, 0xFE => {
                let v = cpu_fetch8(gb);
                alu_op(gb.cpu, (op >> 3) & 7, v);
            },

            // RET / RETI / RET cc
            0xC9 => {
                gb.cpu.pc = cpu_pop16(gb);
                tick_m(gb);
            },
            0xD9 => {
                gb.cpu.pc = cpu_pop16(gb);
                gb.cpu.ime = ImeState.Enabled;
                tick_m(gb);
            },
            0xC0, 0xC8, 0xD0, 0xD8 => {
                tick_m(gb); // 判斷條件消耗 1 M-cycle
                if check_cond(gb.cpu, (op >> 3) & 3) {
                    gb.cpu.pc = cpu_pop16(gb);
                    tick_m(gb);
                }
            },

            // JP a16 / JP cc, a16 / JP (HL)
            0xC3 => {
                gb.cpu.pc = cpu_fetch16(gb);
                tick_m(gb);
            },
            0xC2, 0xCA, 0xD2, 0xDA => {
                let addr = cpu_fetch16(gb);
                if check_cond(gb.cpu, (op >> 3) & 3) {
                    gb.cpu.pc = addr;
                    tick_m(gb);
                }
            },
            0xE9 => { gb.cpu.pc = cpu_hl(gb.cpu); },

            // CALL a16 / CALL cc, a16
            0xCD => {
                let addr = cpu_fetch16(gb);
                let ret_pc = gb.cpu.pc;
                cpu_push16(gb, ret_pc);
                gb.cpu.pc = addr;
            },
            0xC4, 0xCC, 0xD4, 0xDC => {
                let addr = cpu_fetch16(gb);
                if check_cond(gb.cpu, (op >> 3) & 3) {
                    let ret_pc = gb.cpu.pc;
                    cpu_push16(gb, ret_pc);
                    gb.cpu.pc = addr;
                }
            },

            // RST 00..38
            0xC7, 0xCF, 0xD7, 0xDF, 0xE7, 0xEF, 0xF7, 0xFF => {
                let vec = (((op >> 3) & 7) as u16) * 8;
                let ret_pc = gb.cpu.pc;
                cpu_push16(gb, ret_pc);
                gb.cpu.pc = vec;
            },

            // PUSH / POP
            0xC5 => cpu_push16(gb, cpu_bc(gb.cpu)),
            0xD5 => cpu_push16(gb, cpu_de(gb.cpu)),
            0xE5 => cpu_push16(gb, cpu_hl(gb.cpu)),
            0xF5 => cpu_push16(gb, cpu_af(gb.cpu)),

            0xC1 => { let v = cpu_pop16(gb); cpu_set_bc(gb.cpu, v); },
            0xD1 => { let v = cpu_pop16(gb); cpu_set_de(gb.cpu, v); },
            0xE1 => { let v = cpu_pop16(gb); cpu_set_hl(gb.cpu, v); },
            0xF1 => { let v = cpu_pop16(gb); cpu_set_af(gb.cpu, v); },

            // 0xCB 前綴
            0xCB => exec_cb(gb),

            // High RAM / I/O & 絕對位址載入
            0xE0 => {
                let off = cpu_fetch8(gb) as u16;
                cpu_write(gb, 0xFF00 + off, gb.cpu.a);
            },
            0xF0 => {
                let off = cpu_fetch8(gb) as u16;
                gb.cpu.a = cpu_read(gb, 0xFF00 + off);
            },
            0xE2 => { cpu_write(gb, 0xFF00 + (gb.cpu.c as u16), gb.cpu.a); },
            0xF2 => { gb.cpu.a = cpu_read(gb, 0xFF00 + (gb.cpu.c as u16)); },
            0xEA => {
                let addr = cpu_fetch16(gb);
                cpu_write(gb, addr, gb.cpu.a);
            },
            0xFA => {
                let addr = cpu_fetch16(gb);
                gb.cpu.a = cpu_read(gb, addr);
            },

            // SP 運算與載入
            0xE8 => {
                let raw = cpu_fetch8(gb);
                gb.cpu.sp = alu_add_sp_e8(gb.cpu, raw);
                tick_m(gb);
                tick_m(gb);
            },
            0xF8 => {
                let raw = cpu_fetch8(gb);
                let res = alu_add_sp_e8(gb.cpu, raw);
                cpu_set_hl(gb.cpu, res);
                tick_m(gb);
            },
            0xF9 => {
                gb.cpu.sp = cpu_hl(gb.cpu);
                tick_m(gb);
            },

            // DI / EI
            0xF3 => { gb.cpu.ime = ImeState.Disabled; },
            0xFB => {
                if gb.cpu.ime == ImeState.Disabled {
                    gb.cpu.ime = ImeState.Pending;
                }
            },

            // 未定義非法 opcode（無動作）
            _ => {},
        }
    }

    if promote_ime && gb.cpu.ime == ImeState.Pending {
        gb.cpu.ime = ImeState.Enabled;
    }
}

// 執行到下一幀進入 VBlank（供前端或 headless 使用）
fn gb_run_frame(gb: GameBoy&) {
    gb.ppu.frame_ready = false;
    let start_base = gb.total_base_cycles;
    // 防護上限：即使 LCD 關閉也不會死迴圈（最多跑 70,224 base cycles）
    while !gb.ppu.frame_ready && (gb.total_base_cycles - start_base) < 70224 {
        cpu_step(gb);
    }
}

// --- Level 2 Headless 測試執行器 (支援 Blargg Serial 與 0xA000 RAM 協議) -----

fn contains_bytes(haystack: const u8[:], needle: const u8[:]) -> bool {
    if needle.len == 0 || haystack.len < needle.len { return false; }
    let limit = haystack.len - needle.len + 1;
    for i in limit {
        var matched = true;
        for j in needle.len {
            if haystack[i + j] != needle[j] {
                matched = false;
                break;
            }
        }
        if matched { return true; }
    }
    false
}

fn gb_run_headless(rom_path: const u8[:], max_frames: i64) -> bool {
    var gb = GameBoy {};
    if !gb_load_rom(gb, rom_path) {
        write_stderr(str("無法載入 ROM: ", rom_path, "\n"));
        return false;
    }

    let mode_str = if gb.cgb_mode { "CGB" } else { "DMG" };
    print("=== Headless 測試: ", rom_path, " (模式: ", mode_str, ", 上限 ", max_frames, " 幀) ===");

    var last_serial_len: i64 = 0;
    var ram_test_seen_running = false;

    for frame in max_frames {
        gb_run_frame(gb);

        // 即時列印新增的 Serial 輸出
        if gb.mmu.serial_output.len > last_serial_len {
            write_stdout(gb.mmu.serial_output[last_serial_len..]);
            flush_stdout();
            last_serial_len = gb.mmu.serial_output.len;
        }

        // 檢查 Serial 是否已輸出 Passed / Failed
        if contains_bytes(gb.mmu.serial_output, "Passed") {
            print("\n[RESULT] PASSED (第 ", frame + 1, " 幀, ", gb.cpu.instr_count, " 指令)");
            return true;
        }
        if contains_bytes(gb.mmu.serial_output, "Failed") {
            print("\n[RESULT] FAILED (第 ", frame + 1, " 幀)");
            return false;
        }

        // 檢查 Blargg 新版 Cartridge RAM 輸出協議 (0xA001..0xA003 == 0xDE 0xB0 0x61)
        if gb.mmu.cart.ext_ram_len >= 64 {
            let sig = gb.mmu.cart.ext_ram[1] == 0xDE
                      && gb.mmu.cart.ext_ram[2] == 0xB0
                      && gb.mmu.cart.ext_ram[3] == 0x61;
            if sig {
                let status = gb.mmu.cart.ext_ram[0];
                if status == 0x80 {
                    ram_test_seen_running = true;
                } else if ram_test_seen_running {
                    // 讀取 0xA004 開始的 null-terminated 結果字串
                    var msg: u8[..1024] = [];
                    var k: i64 = 4;
                    while k < gb.mmu.cart.ext_ram_len && msg.len < 1024 {
                        let ch = gb.mmu.cart.ext_ram[k];
                        if ch == 0 { break; }
                        msg.push(ch);
                        k += 1;
                    }
                    print(msg);
                    if status == 0x00 {
                        print("[RESULT] PASSED (RAM 協議, 第 ", frame + 1, " 幀)");
                        return true;
                    } else {
                        print("[RESULT] FAILED (status=", status, ", 第 ", frame + 1, " 幀)");
                        return false;
                    }
                }
            }
        }
    }

    print("\n[RESULT] TIMEOUT (", max_frames, " 幀, ", gb.cpu.instr_count, " 指令)");
    false
}
