// CGB / DMG 完整 PPU：OAM 掃描與排序、VRAM Bank 0/1 背景與 Window 屬性、
// Sprite 翻轉與 CGB/DMG 優先級、RGB555→RGBA8888 色彩校正、雙緩衝輸出
// 恆定運作於 4.194304 MHz Base 時鐘域（每行 456 dots，每幀 70,224 dots）

namespace core;

import core.types;
import core.interrupts;
import core.mmu;

struct SpriteEntry {
    oam_index: u8 = 0,
    y_pos: u8 = 0,
    x_pos: u8 = 0,
    tile_index: u8 = 0,
    attributes: u8 = 0,
}

struct Ppu {
    // 標準 LCD 暫存器 (0xFF40..=0xFF4B)
    lcdc: u8 = 0x91,
    stat: u8 = 0x85,
    scy: u8 = 0x00,
    scx: u8 = 0x00,
    ly: u8 = 0x00,
    lyc: u8 = 0x00,
    dma: u8 = 0x00,
    bgp: u8 = 0xFC,
    obp0: u8 = 0xFF,
    obp1: u8 = 0xFF,
    wy: u8 = 0x00,
    wx: u8 = 0x00,

    // CGB 彩色調色盤 (0xFF68..=0xFF6C)
    bcps: u8 = 0x00,
    bg_cram: u8[64] = [0xFF; 64],
    ocps: u8 = 0x00,
    obj_cram: u8[64] = [0xFF; 64],
    opri: u8 = 0x00, // 0=CGB OAM index 順序, 1=DMG X 座標優先

    // Dot 狀態機
    mode: LcdMode = LcdMode.OamSearch,
    dots: u16 = 0,
    prev_stat_irq: bool = false,
    entered_hblank: bool = false,
    window_line_counter: u8 = 0,
    window_triggered: bool = false,
    frame_ready: bool = false,
    color_correction: bool = true,
    dmg_green_palette: bool = false,

    oam_sprites: SpriteEntry[10] = [SpriteEntry {}; 10],
    oam_sprite_count: u8 = 0,

    // 雙緩衝 RGBA8888 (160 * 144)
    framebuffer: u32[23040] = [0xFFFFFFFF; 23040],
    present_buffer: u32[23040] = [0xFFFFFFFF; 23040],
}

fn ppu_mode_code(m: LcdMode) -> u8 {
    match m {
        HBlank => 0,
        VBlank => 1,
        OamSearch => 2,
        PixelTransfer => 3,
    }
}

fn ppu_lcd_enabled(p: const Ppu&) -> bool {
    (p.lcdc & 0x80) != 0
}

// CPU 存取鎖定檢查：LCD 開啟時，Mode 3 鎖 VRAM 與 CRAM；Mode 2/3 鎖 OAM
fn ppu_vram_locked(p: const Ppu&) -> bool {
    ppu_lcd_enabled(p) && p.mode == LcdMode.PixelTransfer
}

fn ppu_oam_locked(p: const Ppu&) -> bool {
    ppu_lcd_enabled(p) && (p.mode == LcdMode.OamSearch || p.mode == LcdMode.PixelTransfer)
}

// RGB555 (小端 2 bytes) 轉 RGBA8888，支援可選的 GBC LCD 色彩校正
fn rgb555_to_rgba(lo: u8, hi: u8, color_correction: bool) -> u32 {
    let raw = lo | ((hi as u16) << 8);
    let r5 = (raw & 0x1F) as i64;
    let g5 = ((raw >> 5) & 0x1F) as i64;
    let b5 = ((raw >> 10) & 0x1F) as i64;

    if !color_correction {
        let r = ((r5 << 3) | (r5 >> 2)) as u8;
        let g = ((g5 << 3) | (g5 >> 2)) as u8;
        let b = ((b5 << 3) | (b5 >> 2)) as u8;
        return pack_rgb(r, g, b);
    }

    // 經典 GBC LCD 色彩校正矩陣（最大值 31 * 32 = 992 -> 255，保留純白）
    let rc = ((r5 * 26 + g5 * 4 + b5 * 2) * 255) / 992;
    let gc = ((g5 * 24 + b5 * 8) * 255) / 992;
    let bc = ((r5 * 6 + g5 * 4 + b5 * 22) * 255) / 992;
    pack_rgb(rc as u8, gc as u8, bc as u8)
}

fn dmg_shade_to_rgba(shade: u8, green: bool) -> u32 {
    if green {
        return match shade & 3 {
            0 => pack_rgb(224, 248, 208),
            1 => pack_rgb(136, 192, 112),
            2 => pack_rgb(52, 104, 86),
            _ => pack_rgb(8, 24, 32),
        };
    }
    match shade & 3 {
        0 => pack_rgb(248, 248, 248),
        1 => pack_rgb(168, 168, 168),
        2 => pack_rgb(88, 88, 88),
        _ => pack_rgb(8, 8, 8),
    }
}

fn ppu_cram_color(cram: const u8[:], pal_idx: i64, color_idx: i64, color_correction: bool) -> u32 {
    let off = (pal_idx & 7) * 8 + (color_idx & 3) * 2;
    rgb555_to_rgba(cram[off], cram[off + 1], color_correction)
}

fn ppu_reset(p: Ppu&, cgb_mode: bool) {
    p.lcdc = 0x91;
    p.stat = 0x85;
    p.scy = 0; p.scx = 0; p.ly = 0; p.lyc = 0; p.dma = 0;
    p.bgp = 0xFC; p.obp0 = 0xFF; p.obp1 = 0xFF;
    p.wy = 0; p.wx = 0;
    p.bcps = 0; p.ocps = 0;
    p.opri = if cgb_mode { 0 } else { 1 };

    // 預設 BG 調色盤初始化為標準灰階 RGB555（避免未設 CRAM 的 DMG 風格測試 ROM 全白）
    let default_shades: u16[4] = [0x7FFF, 0x56B5, 0x294A, 0x0000];
    for pal in 8 {
        for c in 4 {
            let off = pal * 8 + c * 2;
            let v = default_shades[c];
            p.bg_cram[off] = (v & 0xFF) as u8;
            p.bg_cram[off + 1] = (v >> 8) as u8;
            p.obj_cram[off] = (v & 0xFF) as u8;
            p.obj_cram[off + 1] = (v >> 8) as u8;
        }
    }

    p.mode = LcdMode.OamSearch;
    p.dots = 0;
    p.prev_stat_irq = false;
    p.entered_hblank = false;
    p.window_line_counter = 0;
    p.window_triggered = false;
    p.frame_ready = false;
    p.oam_sprite_count = 0;

    let white = pack_rgb(248, 248, 248);
    for i in FRAME_PIXELS {
        p.framebuffer[i] = white;
        p.present_buffer[i] = white;
    }
}

fn ppu_update_stat(p: Ppu&, ir: Interrupts&) {
    if p.ly == p.lyc {
        p.stat |= 0x04;
    } else {
        p.stat &= ~0x04;
    }

    var irq = false;
    if (p.stat & 0x40) != 0 && (p.stat & 0x04) != 0 { irq = true; }
    match p.mode {
        HBlank    => { if (p.stat & 0x08) != 0 { irq = true; } },
        VBlank    => { if (p.stat & 0x10) != 0 { irq = true; } },
        OamSearch => { if (p.stat & 0x20) != 0 { irq = true; } },
        PixelTransfer => {},
    }

    if irq && !p.prev_stat_irq {
        irq_request(ir, IRQ_STAT);
    }
    p.prev_stat_irq = irq;
}

fn ppu_set_mode(p: Ppu&, mode: LcdMode, ir: Interrupts&) {
    p.mode = mode;
    p.stat = (p.stat & 0xFC) | ppu_mode_code(mode);
    if mode == LcdMode.OamSearch {
        p.oam_sprite_count = 0;
    }
    ppu_update_stat(p, ir);
}

fn ppu_read_reg(p: const Ppu&, addr: u16) -> u8 {
    match addr {
        0xFF40 => p.lcdc,
        0xFF41 => (p.stat & 0xFC) | ppu_mode_code(p.mode) | 0x80,
        0xFF42 => p.scy,
        0xFF43 => p.scx,
        0xFF44 => p.ly,
        0xFF45 => p.lyc,
        0xFF46 => p.dma,
        0xFF47 => p.bgp,
        0xFF48 => p.obp0,
        0xFF49 => p.obp1,
        0xFF4A => p.wy,
        0xFF4B => p.wx,
        _ => 0xFF,
    }
}

fn ppu_write_reg(p: Ppu&, addr: u16, val: u8, ir: Interrupts&) {
    match addr {
        0xFF40 => {
            let was_on = (p.lcdc & 0x80) != 0;
            let now_on = (val & 0x80) != 0;
            p.lcdc = val;
            if was_on && !now_on {
                p.ly = 0;
                p.dots = 0;
                p.mode = LcdMode.HBlank;
                p.stat = (p.stat & 0xFC) | 0x00;
                p.window_line_counter = 0;
                p.window_triggered = false;
                let blank = dmg_shade_to_rgba(0, p.dmg_green_palette);
                for i in FRAME_PIXELS { p.framebuffer[i] = blank; }
            } else if !was_on && now_on {
                p.ly = 0;
                p.dots = 0;
                p.window_line_counter = 0;
                p.window_triggered = false;
                ppu_set_mode(p, LcdMode.OamSearch, ir);
            }
        },
        0xFF41 => {
            p.stat = (p.stat & 0x07) | (val & 0x78) | 0x80;
            ppu_update_stat(p, ir);
        },
        0xFF42 => { p.scy = val; },
        0xFF43 => { p.scx = val; },
        0xFF44 => {},
        0xFF45 => {
            p.lyc = val;
            ppu_update_stat(p, ir);
        },
        0xFF46 => { p.dma = val; },
        0xFF47 => { p.bgp = val; },
        0xFF48 => { p.obp0 = val; },
        0xFF49 => { p.obp1 = val; },
        0xFF4A => { p.wy = val; },
        0xFF4B => { p.wx = val; },
        _ => {},
    }
}

// CGB 調色盤與 OPRI 暫存器讀寫 (0xFF68..=0xFF6C)
fn ppu_read_cgb_reg(p: const Ppu&, addr: u16) -> u8 {
    match addr {
        0xFF68 => p.bcps | 0x40,
        0xFF69 => {
            if ppu_vram_locked(p) { return 0xFF; }
            p.bg_cram[(p.bcps & 0x3F) as i64]
        },
        0xFF6A => p.ocps | 0x40,
        0xFF6B => {
            if ppu_vram_locked(p) { return 0xFF; }
            p.obj_cram[(p.ocps & 0x3F) as i64]
        },
        0xFF6C => 0xFE | (p.opri & 0x01),
        _ => 0xFF,
    }
}

fn ppu_write_cgb_reg(p: Ppu&, addr: u16, val: u8) {
    match addr {
        0xFF68 => { p.bcps = val & 0xBF; },
        0xFF69 => {
            if !ppu_vram_locked(p) {
                p.bg_cram[(p.bcps & 0x3F) as i64] = val;
            }
            if (p.bcps & 0x80) != 0 {
                let next_idx = ((p.bcps & 0x3F) + 1) & 0x3F;
                p.bcps = (p.bcps & 0x80) | next_idx;
            }
        },
        0xFF6A => { p.ocps = val & 0xBF; },
        0xFF6B => {
            if !ppu_vram_locked(p) {
                p.obj_cram[(p.ocps & 0x3F) as i64] = val;
            }
            if (p.ocps & 0x80) != 0 {
                let next_idx = ((p.ocps & 0x3F) + 1) & 0x3F;
                p.ocps = (p.ocps & 0x80) | next_idx;
            }
        },
        0xFF6C => { p.opri = val & 0x01; },
        _ => {},
    }
}

// --- OAM 掃描與排序 -----------------------------------------------------------

fn ppu_check_sprite(p: Ppu&, mmu: const Mmu&, idx: i64) {
    if p.oam_sprite_count >= 10 { return; }
    let base = idx * 4;
    let y_pos = mmu.oam[base];
    let x_pos = mmu.oam[base + 1];
    let tile_index = mmu.oam[base + 2];
    let attributes = mmu.oam[base + 3];

    let sprite_h: i64 = if (p.lcdc & 0x04) != 0 { 16 } else { 8 };
    let sprite_y: i64 = (y_pos as i64) - 16;
    let ly = p.ly as i64;

    if ly >= sprite_y && ly < sprite_y + sprite_h {
        let slot = p.oam_sprite_count as i64;
        p.oam_sprites[slot] = SpriteEntry {
            oam_index: idx as u8,
            y_pos: y_pos,
            x_pos: x_pos,
            tile_index: tile_index,
            attributes: attributes,
        };
        p.oam_sprite_count += 1;
    }
}

// DMG (或 OPRI=1)：依 X 座標升序排序，相同時依 OAM Index 升序；CGB (OPRI=0) 原順序即正確
fn ppu_sort_sprites(p: Ppu&, cgb_mode: bool) {
    if cgb_mode && (p.opri & 0x01) == 0 { return; }
    let n = p.oam_sprite_count as i64;
    var i: i64 = 1;
    while i < n {
        let key = p.oam_sprites[i];
        var j = i - 1;
        while j >= 0 {
            let cur = p.oam_sprites[j];
            let swap_needed = cur.x_pos > key.x_pos
                              || (cur.x_pos == key.x_pos && cur.oam_index > key.oam_index);
            if !swap_needed { break; }
            p.oam_sprites[j + 1] = cur;
            j -= 1;
        }
        p.oam_sprites[j + 1] = key;
        i += 1;
    }
}

// --- 掃描線渲染 (CGB 15-bit 全彩 + DMG 相容) ----------------------------------

fn ppu_render_scanline(p: Ppu&, mmu: const Mmu&, cgb_mode: bool) {
    let ly = p.ly as i64;
    if ly >= SCREEN_H { return; }

    let lcdc = p.lcdc;
    let bg_enabled = (lcdc & 0x01) != 0;
    let sprite_enabled = (lcdc & 0x02) != 0;
    let sprite_size_16 = (lcdc & 0x04) != 0;
    let sprite_h: i64 = if sprite_size_16 { 16 } else { 8 };
    let bg_map_base: i64 = if (lcdc & 0x08) != 0 { 0x1C00 } else { 0x1800 };
    let tile_data_8000 = (lcdc & 0x10) != 0;
    let window_enabled = (lcdc & 0x20) != 0;
    let win_map_base: i64 = if (lcdc & 0x40) != 0 { 0x1C00 } else { 0x1800 };

    if ly == p.wy {
        p.window_triggered = true;
    }
    let can_render_window = p.window_triggered && window_enabled && (cgb_mode || bg_enabled);
    let win_start_x = (p.wx as i64) - 7;
    var window_used_this_line = false;

    let row_base = ly * SCREEN_W;
    let sprite_count = p.oam_sprite_count as i64;

    for x in SCREEN_W {
        var bg_color_idx: i64 = 0;
        var bg_attr: u8 = 0;
        var final_rgba: u32 = dmg_shade_to_rgba(0, p.dmg_green_palette);

        let use_window = can_render_window && x >= win_start_x;
        if use_window || cgb_mode || bg_enabled {
            var map_off: i64 = 0;
            var px_x: i64 = 0;
            var px_y: i64 = 0;

            if use_window {
                px_x = x - win_start_x;
                px_y = p.window_line_counter;
                map_off = win_map_base + ((px_y / 8) & 31) * 32 + ((px_x / 8) & 31);
                window_used_this_line = true;
            } else {
                px_x = (x + p.scx) & 0xFF;
                px_y = (ly + p.scy) & 0xFF;
                map_off = bg_map_base + (px_y / 8) * 32 + (px_x / 8);
            }

            let tile_idx = mmu_read_vram_bank(mmu, 0, map_off);
            if cgb_mode {
                bg_attr = mmu_read_vram_bank(mmu, 1, map_off);
            }

            let tile_bank: i64 = if cgb_mode && (bg_attr & 0x08) != 0 { 1 } else { 0 };
            let tile_line = if (bg_attr & 0x40) != 0 { 7 - (px_y & 7) } else { px_y & 7 };
            let bit_idx = if (bg_attr & 0x20) != 0 { px_x & 7 } else { 7 - (px_x & 7) };

            var tile_data_off: i64 = 0;
            if tile_data_8000 {
                tile_data_off = (tile_idx as i64) * 16;
            } else {
                let signed_idx: i64 = if tile_idx >= 128 { (tile_idx as i64) - 256 } else { tile_idx };
                tile_data_off = 0x1000 + signed_idx * 16;
            }

            let line_off = tile_data_off + tile_line * 2;
            let lo = mmu_read_vram_bank(mmu, tile_bank, line_off);
            let hi = mmu_read_vram_bank(mmu, tile_bank, line_off + 1);
            let lo_bit = ((lo >> bit_idx) & 1) as i64;
            let hi_bit = ((hi >> bit_idx) & 1) as i64;
            bg_color_idx = (hi_bit << 1) | lo_bit;

            if cgb_mode {
                final_rgba = ppu_cram_color(p.bg_cram, bg_attr & 7, bg_color_idx, p.color_correction);
            } else {
                let shade = (p.bgp >> (bg_color_idx * 2)) & 0x03;
                final_rgba = dmg_shade_to_rgba(shade, p.dmg_green_palette);
            }
        }

        // Sprite 疊加與優先級判定
        if sprite_enabled && sprite_count > 0 {
            for si in sprite_count {
                let sp = p.oam_sprites[si];
                let sp_x = (sp.x_pos as i64) - 8;
                if x < sp_x || x >= sp_x + 8 { continue; }

                let rel_x = x - sp_x;
                var rel_y = ly - ((sp.y_pos as i64) - 16);
                if (sp.attributes & 0x40) != 0 {
                    rel_y = sprite_h - 1 - rel_y;
                }

                var tile_idx = sp.tile_index;
                if sprite_size_16 {
                    tile_idx = if rel_y >= 8 { tile_idx | 0x01 } else { tile_idx & 0xFE };
                }

                let sp_bank: i64 = if cgb_mode && (sp.attributes & 0x08) != 0 { 1 } else { 0 };
                let line_off = (tile_idx as i64) * 16 + (rel_y & 7) * 2;
                let lo = mmu_read_vram_bank(mmu, sp_bank, line_off);
                let hi = mmu_read_vram_bank(mmu, sp_bank, line_off + 1);

                let bit_idx = if (sp.attributes & 0x20) != 0 { rel_x } else { 7 - rel_x };
                let lo_bit = ((lo >> bit_idx) & 1) as i64;
                let hi_bit = ((hi >> bit_idx) & 1) as i64;
                let sp_color_idx = (hi_bit << 1) | lo_bit;

                // 顏色索引 0 為透明，繼續檢查下一個優先級較低的精靈
                if sp_color_idx == 0 { continue; }

                // CGB vs DMG 優先級規則
                var bg_wins = false;
                if bg_color_idx != 0 {
                    if cgb_mode {
                        // CGB: LCDC.bit0 == 0 時關閉 Master Priority -> Sprite 一律蓋在 BG 上
                        if bg_enabled && ((bg_attr & 0x80) != 0 || (sp.attributes & 0x80) != 0) {
                            bg_wins = true;
                        }
                    } else {
                        if (sp.attributes & 0x80) != 0 {
                            bg_wins = true;
                        }
                    }
                }

                if !bg_wins {
                    if cgb_mode {
                        final_rgba = ppu_cram_color(p.obj_cram, sp.attributes & 7,
                                                    sp_color_idx, p.color_correction);
                    } else {
                        let pal = if (sp.attributes & 0x10) != 0 { p.obp1 } else { p.obp0 };
                        let shade = (pal >> (sp_color_idx * 2)) & 0x03;
                        final_rgba = dmg_shade_to_rgba(shade, p.dmg_green_palette);
                    }
                }
                break;
            }
        }

        p.framebuffer[row_base + x] = final_rgba;
    }

    if window_used_this_line {
        p.window_line_counter += 1;
    }
}

// 每個 Base T-cycle (恆定 4.194304 MHz) 呼叫一次
fn ppu_tick(p: Ppu&, mmu: const Mmu&, ir: Interrupts&, cgb_mode: bool) {
    p.entered_hblank = false;
    if !ppu_lcd_enabled(p) { return; }

    p.dots += 1;
    match p.mode {
        OamSearch => {
            if p.dots == 1 && p.ly == p.wy {
                p.window_triggered = true;
            }
            // 每 2 dots 掃描 1 筆 OAM（共 40 筆）
            if (p.dots & 1) == 0 {
                let idx = (p.dots / 2 - 1) as i64;
                if idx < 40 {
                    ppu_check_sprite(p, mmu, idx);
                }
            }
            if p.dots >= 80 {
                ppu_sort_sprites(p, cgb_mode);
                ppu_set_mode(p, LcdMode.PixelTransfer, ir);
            }
        },
        PixelTransfer => {
            if p.dots >= 252 {
                ppu_render_scanline(p, mmu, cgb_mode);
                ppu_set_mode(p, LcdMode.HBlank, ir);
                p.entered_hblank = true;
            }
        },
        HBlank => {
            if p.dots >= 456 {
                p.dots = 0;
                p.ly += 1;
                ppu_update_stat(p, ir);
                if p.ly >= 144 {
                    ppu_set_mode(p, LcdMode.VBlank, ir);
                    irq_request(ir, IRQ_VBLANK);
                    for i in FRAME_PIXELS {
                        p.present_buffer[i] = p.framebuffer[i];
                    }
                    p.frame_ready = true;
                } else {
                    ppu_set_mode(p, LcdMode.OamSearch, ir);
                }
            }
        },
        VBlank => {
            if p.dots >= 456 {
                p.dots = 0;
                p.ly += 1;
                ppu_update_stat(p, ir);
                if p.ly >= 154 {
                    p.ly = 0;
                    p.window_line_counter = 0;
                    p.window_triggered = false;
                    ppu_set_mode(p, LcdMode.OamSearch, ir);
                }
            }
        },
    }
}
