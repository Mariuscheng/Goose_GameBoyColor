// Goose-GameBoy Color 程式入口
// 職責：讀取與驗證命令列 ROM 路徑（或 --test-wiring / --headless 模式），再交由對應模組啟動

import std;
import os;
import core.gameboy;
import core.opcodes;
import frontend.app;

fn main() {
    let argv = args();
    var rom_path: const u8[:] = "";
    var screenshot_path: const u8[:] = "";
    var max_frames: i64 = -1;
    var run_wiring_test = false;
    var headless_mode = false;

    var i: i64 = 1;
    while i < argv.len {
        let a = argv[i];
        if a == "--help" || a == "-h" {
            print("用法: goose run main.goose -- <ROM 路徑 (.gb / .gbc)> [--frames N] [--screenshot out.png]");
            print("      goose run main.goose -- --headless <測試 ROM> [--frames N]");
            print("      goose run main.goose -- --test-wiring");
            print("      goose run main.goose");
            return;
        } else if a == "--test-wiring" {
            run_wiring_test = true;
            i += 1;
        } else if a == "--headless" {
            headless_mode = true;
            i += 1;
        } else if a == "--frames" && i + 1 < argv.len {
            let n, ok = parse_int(argv[i + 1]);
            if ok { max_frames = n; }
            i += 2;
        } else if a == "--screenshot" && i + 1 < argv.len {
            screenshot_path = argv[i + 1];
            i += 2;
        } else {
            rom_path = a;
            i += 1;
        }
    }

    if run_wiring_test {
        if !core::verify_wiring() {
            abort("Level 1 GBC 接線驗證失敗");
        }
        return;
    }

    if rom_path.len > 0 && !file_exists(rom_path) {
        write_stderr(str("找不到 ROM 檔案: ", rom_path, "\n"));
        return;
    }

    if headless_mode {
        if rom_path.len == 0 {
            write_stderr("錯誤: --headless 模式必須提供 ROM 路徑\n");
            return;
        }
        let limit = if max_frames > 0 { max_frames } else { 3600 };
        if !core::gb_run_headless(rom_path, limit) {
            abort("Headless 測試未通過");
        }
        return;
    }

    frontend::run_app(rom_path, max_frames, screenshot_path);
}
