// 共用常數、列舉與像素工具 (Game Boy Color / DMG)

namespace core;

let SCREEN_W: i64 = 160;
let SCREEN_H: i64 = 144;
let FRAME_PIXELS: i64 = 23040; // 160 * 144

// 精確幀率：4,194,304 Hz / 70,224 T-cycles = 59.72750057 FPS (約 16,742.706 us)
let FRAME_DURATION_NS: i64 = 16742706;

enum LcdMode {
    HBlank,
    VBlank,
    OamSearch,
    PixelTransfer,
}

enum MbcKind {
    RomOnly,
    Mbc1,
    Mbc2,
    Mbc3,
    Mbc5,
}

enum JoypadKey {
    Right,
    Left,
    Up,
    Down,
    A,
    B,
    Select,
    Start,
}

enum CpuState {
    Running,
    Halted,
}

enum ImeState {
    Disabled,
    Pending,
    Enabled,
}

// 將 (r, g, b, a) 打包成符合 Little-Endian RGBA8 紋理記憶體順序的 u32
fn pack_rgba(r: u8, g: u8, b: u8, a: u8) -> u32 {
    r | ((g as u32) << 8) | ((b as u32) << 16) | ((a as u32) << 24)
}

fn pack_rgb(r: u8, g: u8, b: u8) -> u32 {
    pack_rgba(r, g, b, 255)
}
