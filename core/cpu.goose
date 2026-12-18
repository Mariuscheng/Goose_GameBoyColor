// Sharp LR35902 CPU 暫存器與旗標狀態

namespace core;

import core.types;

let FLAG_Z: u8 = 0x80; // Zero
let FLAG_N: u8 = 0x40; // Subtract
let FLAG_H: u8 = 0x20; // Half-Carry
let FLAG_C: u8 = 0x10; // Carry

struct Cpu {
    a: u8 = 0x11, f: u8 = 0x80,
    b: u8 = 0x00, c: u8 = 0x00,
    d: u8 = 0xFF, e: u8 = 0x56,
    h: u8 = 0x00, l: u8 = 0x0D,

    sp: u16 = 0xFFFE,
    pc: u16 = 0x0100,

    state: CpuState = CpuState.Running,
    ime: ImeState = ImeState.Disabled,
    halt_bug: bool = false,
    instr_count: u64 = 0,
}

fn cpu_reset(cpu: Cpu&, cgb_mode: bool) {
    if cgb_mode {
        // CGB Boot ROM 結束後的標準暫存器狀態 (A = 0x11)
        cpu.a = 0x11; cpu.f = 0x80;
        cpu.b = 0x00; cpu.c = 0x00;
        cpu.d = 0xFF; cpu.e = 0x56;
        cpu.h = 0x00; cpu.l = 0x0D;
    } else {
        // DMG Boot ROM 結束後的標準暫存器狀態 (A = 0x01)
        cpu.a = 0x01; cpu.f = 0xB0;
        cpu.b = 0x00; cpu.c = 0x13;
        cpu.d = 0x00; cpu.e = 0xD8;
        cpu.h = 0x01; cpu.l = 0x4D;
    }
    cpu.sp = 0xFFFE;
    cpu.pc = 0x0100;
    cpu.state = CpuState.Running;
    cpu.ime = ImeState.Disabled;
    cpu.halt_bug = false;
    cpu.instr_count = 0;
}

// 16-bit 暫存器對讀寫
fn cpu_af(cpu: const Cpu&) -> u16 { ((cpu.a as u16) << 8) | (cpu.f & 0xF0) }
fn cpu_bc(cpu: const Cpu&) -> u16 { ((cpu.b as u16) << 8) | cpu.c }
fn cpu_de(cpu: const Cpu&) -> u16 { ((cpu.d as u16) << 8) | cpu.e }
fn cpu_hl(cpu: const Cpu&) -> u16 { ((cpu.h as u16) << 8) | cpu.l }

fn cpu_set_af(cpu: Cpu&, v: u16) { cpu.a = (v >> 8) as u8; cpu.f = (v as u8) & 0xF0; }
fn cpu_set_bc(cpu: Cpu&, v: u16) { cpu.b = (v >> 8) as u8; cpu.c = v as u8; }
fn cpu_set_de(cpu: Cpu&, v: u16) { cpu.d = (v >> 8) as u8; cpu.e = v as u8; }
fn cpu_set_hl(cpu: Cpu&, v: u16) { cpu.h = (v >> 8) as u8; cpu.l = v as u8; }

// 旗標讀寫
fn flag_z(cpu: const Cpu&) -> bool { (cpu.f & FLAG_Z) != 0 }
fn flag_n(cpu: const Cpu&) -> bool { (cpu.f & FLAG_N) != 0 }
fn flag_h(cpu: const Cpu&) -> bool { (cpu.f & FLAG_H) != 0 }
fn flag_c(cpu: const Cpu&) -> bool { (cpu.f & FLAG_C) != 0 }

fn set_flags(cpu: Cpu&, z: bool, n: bool, h: bool, c: bool) {
    var f: u8 = 0;
    if z { f |= FLAG_Z; }
    if n { f |= FLAG_N; }
    if h { f |= FLAG_H; }
    if c { f |= FLAG_C; }
    cpu.f = f;
}
