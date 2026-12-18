// 卡帶與 MBC 記憶體分頁控制器 (ROM Only / MBC1 / MBC2 / MBC3 / MBC5) + 外部 RAM 存檔

namespace core;

import std;
import os;
import core.types;

struct Cart {
    cgb_flag: u8 = 0,               // rom[0x0143]: 0x80 或 0xC0 表示支援/限定 CGB
    mbc: MbcKind = MbcKind.RomOnly,
    rom_bank: u16 = 1,              // MBC5 支援 9-bit (0..511)；MBC1/2/3 預設 1
    ram_bank: u8 = 0,               // MBC5 支援 4-bit (0..15)
    ram_enabled: bool = false,
    banking_mode: u8 = 0,           // MBC1 用：0=ROM mode, 1=RAM mode
    mbc1_upper: u8 = 0,             // MBC1 的 2-bit 高位元 bank 暫存器

    // MBC3 RTC 暫存器 (0x08..0x0C: S, M, H, DL, DH)
    rtc_selected: bool = false,
    rtc_reg_idx: u8 = 0,
    rtc_latch_prev: u8 = 0,
    rtc_regs: u8[5] = [0; 5],
    rtc_latched: u8[5] = [0; 5],

    // 外部 RAM（GBC / MBC5 硬體上限為 128KB）
    ext_ram_len: i64 = 0,
    has_battery: bool = false,
    save_path: u8[..512] = [],
    ext_ram: u8[131072] = [0; 131072],

    // 唯一的可成長陣列放在 struct 最後（Goose Data Stack 規範）
    rom: u8[>..] = [],
}

fn cart_is_cgb(c: const Cart&) -> bool {
    c.cgb_flag == 0x80 || c.cgb_flag == 0xC0
}

fn cart_init_from_bytes(c: Cart&, data: const u8[:], save_file: const u8[:]) {
    c.rom.resize(0);
    c.rom.append(data);
    // 確保至少 32KB 空間，避免無效/極短 ROM 越界
    if c.rom.len < 0x8000 {
        c.rom.resize(0x8000, 0xFF);
    }

    c.cgb_flag = c.rom[0x0143];
    let cart_type = c.rom[0x0147];
    let ram_code = c.rom[0x0149];

    c.mbc = match cart_type {
        0x01, 0x02, 0x03 => MbcKind.Mbc1,
        0x05, 0x06 => MbcKind.Mbc2,
        0x0F, 0x10, 0x11, 0x12, 0x13 => MbcKind.Mbc3,
        0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E => MbcKind.Mbc5,
        _ => MbcKind.RomOnly,
    };

    c.has_battery = match cart_type {
        0x03, 0x06, 0x0F, 0x10, 0x13, 0x1B, 0x1E => true,
        _ => false,
    };

    c.ext_ram_len = match ram_code {
        0x01 => 2048,
        0x02 => 8192,
        0x03 => 32768,
        0x04 => 131072,
        0x05 => 65536,
        _ => 0,
    };
    if c.mbc == MbcKind.Mbc2 {
        c.ext_ram_len = 512;
    }

    c.rom_bank = 1;
    c.ram_bank = 0;
    c.ram_enabled = false;
    c.banking_mode = 0;
    c.mbc1_upper = 0;
    c.rtc_selected = false;
    c.rtc_reg_idx = 0;
    c.rtc_latch_prev = 0;
    for i in 5 {
        c.rtc_regs[i] = 0;
        c.rtc_latched[i] = 0;
    }
    for i in c.ext_ram_len {
        c.ext_ram[i] = 0;
    }

    c.save_path.resize(0);
    if save_file.len > 0 && save_file.len <= 512 {
        c.save_path.append(save_file);
    }
    if c.has_battery && c.ext_ram_len > 0 && c.save_path.len > 0 {
        cart_load_save(c);
    }
}

fn cart_load_rom(c: Cart&, path: const u8[:]) -> bool {
    var data: u8[>..] = [];
    if !read_file(path, data) {
        return false;
    }
    var sav: u8[..512] = [];
    if path.len + 4 <= 512 {
        sav.append(path);
        sav.append(".sav");
    }
    cart_init_from_bytes(c, data, sav);
    true
}

fn cart_load_save(c: Cart&) {
    if c.save_path.len == 0 || c.ext_ram_len == 0 { return; }
    var data: u8[>..] = [];
    if !read_file(c.save_path, data) { return; }
    let n = min(data.len, c.ext_ram_len);
    for i in n {
        c.ext_ram[i] = data[i];
    }
}

fn cart_save_ram(c: const Cart&) {
    if !c.has_battery || c.ext_ram_len == 0 || c.save_path.len == 0 { return; }
    write_file(c.save_path, c.ext_ram[..c.ext_ram_len]);
}

// 讀取 ROM 區域 (0x0000..=0x7FFF)
fn cart_read_rom(c: const Cart&, addr: u16) -> u8 {
    let rom_len = c.rom.len;
    if rom_len == 0 { return 0xFF; }

    if addr < 0x4000 {
        var bank0: i64 = 0;
        if c.mbc == MbcKind.Mbc1 && c.banking_mode == 1 {
            bank0 = (c.mbc1_upper as i64) << 5;
        }
        let offset = (bank0 * 0x4000 + addr) % rom_len;
        return c.rom[offset];
    }

    let bank: i64 = match c.mbc {
        RomOnly => 1,
        Mbc1 => ((c.mbc1_upper as i64) << 5) | (c.rom_bank & 0x1F),
        Mbc2 => c.rom_bank & 0x0F,
        Mbc3 => c.rom_bank & 0x7F,
        // MBC5 允許 0x4000..=0x7FFF 選取 Bank 0！
        Mbc5 => c.rom_bank & 0x1FF,
    };
    let offset = (bank * 0x4000 + (addr - 0x4000)) % rom_len;
    c.rom[offset]
}

// 寫入 ROM 區域 (0x0000..=0x7FFF) -> 控制 MBC 切頁
fn cart_write_rom(c: Cart&, addr: u16, val: u8) {
    match c.mbc {
        RomOnly => {},
        Mbc1 => {
            if addr < 0x2000 {
                c.ram_enabled = (val & 0x0F) == 0x0A;
            } else if addr < 0x4000 {
                var bank = (val & 0x1F) as u16;
                if bank == 0 { bank = 1; }
                c.rom_bank = bank;
            } else if addr < 0x6000 {
                c.mbc1_upper = val & 0x03;
            } else {
                c.banking_mode = val & 0x01;
            }
        },
        Mbc2 => {
            if addr < 0x4000 {
                if (addr & 0x0100) == 0 {
                    c.ram_enabled = (val & 0x0F) == 0x0A;
                } else {
                    var bank = (val & 0x0F) as u16;
                    if bank == 0 { bank = 1; }
                    c.rom_bank = bank;
                }
            }
        },
        Mbc3 => {
            if addr < 0x2000 {
                c.ram_enabled = (val & 0x0F) == 0x0A;
            } else if addr < 0x4000 {
                var bank = (val & 0x7F) as u16;
                if bank == 0 { bank = 1; }
                c.rom_bank = bank;
            } else if addr < 0x6000 {
                if val <= 0x03 {
                    c.ram_bank = val;
                    c.rtc_selected = false;
                } else if val >= 0x08 && val <= 0x0C {
                    c.rtc_reg_idx = val - 0x08;
                    c.rtc_selected = true;
                }
            } else {
                // 0x00 -> 0x01 鎖存 RTC
                if c.rtc_latch_prev == 0x00 && val == 0x01 {
                    for i in 5 { c.rtc_latched[i] = c.rtc_regs[i]; }
                }
                c.rtc_latch_prev = val;
            }
        },
        Mbc5 => {
            if addr < 0x2000 {
                c.ram_enabled = (val & 0x0F) == 0x0A;
            } else if addr < 0x3000 {
                // 低 8 位（Bank 0 合法，不轉為 1）
                c.rom_bank = (c.rom_bank & 0x100) | val;
            } else if addr < 0x4000 {
                // 第 9 位 (bit 8)
                c.rom_bank = (c.rom_bank & 0x0FF) | (((val & 0x01) as u16) << 8);
            } else if addr < 0x6000 {
                c.ram_bank = val & 0x0F;
            }
        },
    }
}

// 讀取外部 RAM (0xA000..=0xBFFF)
fn cart_read_ram(c: const Cart&, addr: u16) -> u8 {
    if !c.ram_enabled { return 0xFF; }

    if c.mbc == MbcKind.Mbc3 && c.rtc_selected {
        return c.rtc_latched[c.rtc_reg_idx];
    }
    if c.ext_ram_len == 0 { return 0xFF; }

    if c.mbc == MbcKind.Mbc2 {
        let idx = (addr - 0xA000) & 0x01FF;
        return c.ext_ram[idx] | 0xF0;
    }

    var bank: i64 = 0;
    if c.mbc == MbcKind.Mbc1 {
        if c.banking_mode == 1 { bank = c.mbc1_upper; }
    } else if c.mbc == MbcKind.Mbc3 || c.mbc == MbcKind.Mbc5 {
        bank = c.ram_bank;
    }

    let offset = (bank * 0x2000 + (addr - 0xA000)) % c.ext_ram_len;
    c.ext_ram[offset]
}

// 寫入外部 RAM (0xA000..=0xBFFF)
fn cart_write_ram(c: Cart&, addr: u16, val: u8) {
    if !c.ram_enabled { return; }

    if c.mbc == MbcKind.Mbc3 && c.rtc_selected {
        c.rtc_regs[c.rtc_reg_idx] = val;
        return;
    }
    if c.ext_ram_len == 0 { return; }

    if c.mbc == MbcKind.Mbc2 {
        let idx = (addr - 0xA000) & 0x01FF;
        c.ext_ram[idx] = val & 0x0F;
        return;
    }

    var bank: i64 = 0;
    if c.mbc == MbcKind.Mbc1 {
        if c.banking_mode == 1 { bank = c.mbc1_upper; }
    } else if c.mbc == MbcKind.Mbc3 || c.mbc == MbcKind.Mbc5 {
        bank = c.ram_bank;
    }

    let offset = (bank * 0x2000 + (addr - 0xA000)) % c.ext_ram_len;
    c.ext_ram[offset] = val;
}
