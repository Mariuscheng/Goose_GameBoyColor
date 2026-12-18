// 應用主控：持有 GameBoy 實例、驅動主迴圈與 59.7275 FPS Frame Pacing
// 有提供 ROM 時直接運行完整 GBC/DMG 模擬器；無 ROM 時啟動 Step 1 互動彩色測試畫面

namespace frontend;

import std;
import os;
import gfx;
import core.types;
import core.cart;
import core.gameboy;
import core.apu;
import core.opcodes;
import frontend.video;
import frontend.audio_out;

fn sleep_until_ns(deadline: i64) {
    let spin_threshold: i64 = 2000000; // 最後 2ms 改用自旋，避免 Windows sleep 抖動
    loop {
        let now = clock_ns();
        if now >= deadline { break; }
        let rem = deadline - now;
        if rem > spin_threshold {
            sleep_ms((rem - spin_threshold) / 1000000);
        }
    }
}

fn pace_frame(next_frame: i64&) {
    next_frame += core::FRAME_DURATION_NS;
    let now = clock_ns();
    if next_frame > now {
        sleep_until_ns(next_frame);
    } else {
        while next_frame + core::FRAME_DURATION_NS <= now {
            next_frame += core::FRAME_DURATION_NS;
        }
    }
}

// 同步前端 8 鍵輸入至核心 Joypad
fn apply_input_to_gb(gb: core::GameBoy&, input: const InputState&) {
    core::gb_set_key(gb, core::JoypadKey.Right,  input.keys[0]);
    core::gb_set_key(gb, core::JoypadKey.Left,   input.keys[1]);
    core::gb_set_key(gb, core::JoypadKey.Up,     input.keys[2]);
    core::gb_set_key(gb, core::JoypadKey.Down,   input.keys[3]);
    core::gb_set_key(gb, core::JoypadKey.A,      input.keys[4]);
    core::gb_set_key(gb, core::JoypadKey.B,      input.keys[5]);
    core::gb_set_key(gb, core::JoypadKey.Select, input.keys[6]);
    core::gb_set_key(gb, core::JoypadKey.Start,  input.keys[7]);
}

// Step 1 測試模式畫面（無 ROM 時使用）
fn draw_test_pattern(fb: u32[:], tick: i64, box_x: i64, box_y: i64,
                     palette_mode: i64, show_grid: bool, btn_a: bool, btn_b: bool) {
    let bg_tint: u8 = match palette_mode % 3 {
        0 => 40,
        1 => 110,
        _ => 180,
    };

    for y in core::SCREEN_H {
        let row = y * core::SCREEN_W;
        for x in core::SCREEN_W {
            var r = ((x * 255) / core::SCREEN_W) as u8;
            var g = ((y * 255) / core::SCREEN_H) as u8;
            var b = (((x + y + tick) * 2) & 255) as u8;

            if x == 0 || y == 0 || x == core::SCREEN_W - 1 || y == core::SCREEN_H - 1 {
                r = 255; g = 255; b = 255;
            } else if show_grid && ((x % 8) == 0 || (y % 8) == 0) {
                r = r / 2; g = g / 2; b = b / 2;
            } else {
                b = ((b as i64 + bg_tint) / 2) as u8;
            }

            if x >= box_x && x < box_x + 16 && y >= box_y && y < box_y + 16 {
                if btn_a && btn_b {
                    r = 255; g = 240; b = 60;
                } else if btn_a {
                    r = 80; g = 255; b = 120;
                } else if btn_b {
                    r = 255; g = 90; b = 90;
                } else {
                    r = 245; g = 245; b = 255;
                }
                if x == box_x || y == box_y || x == box_x + 15 || y == box_y + 15 {
                    r = 20; g = 20; b = 30;
                }
            }
            fb[row + x] = core::pack_rgb(r, g, b);
        }
    }
}

fn run_test_pattern_loop(max_frames: i64) {
    print("啟動 Step 1 UI 原型模式（方向鍵移動、Z/X 變色、Enter 切換格線、Esc 退出）");

    var video = Video {};
    guard init_video(video, "Goose-GameBoy Color - UI Test", 800, 600) else {
        write_stderr(str("視訊初始化失敗: ", gfx::error(), "\n"));
        return;
    }
    defer close_video(video);

    var framebuffer: u32[23040] = [0; 23040];
    var tick: i64 = 0;
    var box_x: i64 = 72;
    var box_y: i64 = 64;
    var palette_mode: i64 = 0;
    var show_grid = true;
    var prev_start = false;
    var prev_select = false;
    var next_frame = clock_ns();

    while gfx::frame() {
        let input = poll_input();
        if input.quit_requested { break; }

        if input.keys[0] && box_x < core::SCREEN_W - 17 { box_x += 2; }
        if input.keys[1] && box_x > 1 { box_x -= 2; }
        if input.keys[2] && box_y > 1 { box_y -= 2; }
        if input.keys[3] && box_y < core::SCREEN_H - 17 { box_y += 2; }

        if input.keys[7] && !prev_start { show_grid = !show_grid; }
        if input.keys[6] && !prev_select { palette_mode += 1; }
        prev_start = input.keys[7];
        prev_select = input.keys[6];

        draw_test_pattern(framebuffer, tick, box_x, box_y,
                          palette_mode, show_grid, input.keys[4], input.keys[5]);
        present(video, framebuffer);

        tick += 1;
        if max_frames > 0 && tick >= max_frames { break; }
        pace_frame(next_frame);
    }
}

// 應用程式主入口：接收 main.goose 傳入的 ROM 路徑
fn run_app(rom_path: const u8[:], max_frames: i64, screenshot_path: const u8[:]) {
    if rom_path.len == 0 {
        run_test_pattern_loop(max_frames);
        return;
    }

    // 宣告於最外層：整個生命週期不移動、不重複配置
    var gb = core::GameBoy {};
    if !core::gb_load_rom(gb, rom_path) {
        write_stderr(str("無法載入 ROM: ", rom_path, "\n"));
        return;
    }
    defer core::cart_save_ram(gb.mmu.cart);

    let mode_str = if gb.cgb_mode { "CGB" } else { "DMG" };
    print("已載入 ROM: ", rom_path, " (", gb.mmu.cart.rom.len, " bytes, 模式: ", mode_str, ")");
    print("按鍵: 方向鍵=十字鍵, Z=A, X=B, Enter/Space=Start, Right Shift=Select");
    print("熱鍵: F1=切換 CGB 色彩校正, F2=切換 DMG 綠螢幕, F3=靜音, F5=截圖, Esc=退出");

    var title: u8[>..] = [];
    title.append("Goose-GameBoy Color - ");
    title.append(mode_str);

    var video = Video {};
    guard init_video(video, title, 800, 600) else {
        write_stderr(str("視訊初始化失敗: ", gfx::error(), "\n"));
        return;
    }
    defer close_video(video);

    // 互動模式開啟立體聲 44100Hz 音訊串流（批次截圖 --frames 模式略過）
    var audio_open = false;
    if max_frames <= 0 {
        audio_open = audio_stream_open(44100);
    }
    defer if audio_open { audio_stream_close(); };

    var audio_buf: f32[2048] = [0.0; 2048];
    var muted = false;
    var frames: i64 = 0;
    var next_frame = clock_ns();

    while gfx::frame() {
        let input = poll_input();
        if input.quit_requested { break; }

        if gfx::key_pressed("F1") {
            gb.ppu.color_correction = !gb.ppu.color_correction;
            print("CGB 色彩校正: ", gb.ppu.color_correction);
        }
        if gfx::key_pressed("F2") {
            gb.ppu.dmg_green_palette = !gb.ppu.dmg_green_palette;
            print("DMG 經典綠螢幕: ", gb.ppu.dmg_green_palette);
        }
        if gfx::key_pressed("F3") {
            muted = !muted;
            print("靜音: ", muted);
        }
        if gfx::key_pressed("F5") {
            let ok = gfx::screenshot("screenshot.png");
            print("儲存截圖 screenshot.png: ", ok);
        }

        apply_input_to_gb(gb, input);
        core::gb_run_frame(gb);

        // 取出本幀生成的立體聲樣本並送出播放
        let n_samples = core::apu_drain_samples(gb.apu, audio_buf);
        if audio_open && !muted && n_samples > 0 {
            audio_stream_push(audio_buf[..n_samples]);
        }

        present(video, gb.ppu.present_buffer);

        frames += 1;
        if max_frames > 0 && frames >= max_frames {
            if screenshot_path.len > 0 {
                // 補一次 frame 讓上一幀畫完並可截圖
                let ok = gfx::screenshot(screenshot_path);
                print("已輸出截圖 ", screenshot_path, ": ", ok);
            }
            break;
        }

        // 若有指定 --frames（批次測試截圖模式）不限速，否則鎖定 59.7275 FPS
        if max_frames <= 0 {
            pace_frame(next_frame);
        }
    }
}
