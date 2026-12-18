// 前端視訊與輸入模組：使用 Goose 內建 gfx (SDL3 GPU)
// 負責開視窗、上傳 160x144 RGBA8888 貼圖、整數倍置中渲染、鍵盤/手把讀取

namespace frontend;

import std;
import vec;
import gfx;
import core.types;

struct InputState {
    // 順序對應 core::JoypadKey: 0=Right, 1=Left, 2=Up, 3=Down, 4=A, 5=B, 6=Select, 7=Start
    keys: bool[8] = [false; 8],
    quit_requested: bool = false,
}

struct Video {
    tex: gfx::Texture = gfx::Texture { 0 },
    sampler: gfx::Sampler = gfx::Sampler { 0 },
    pipeline: gfx::Pipeline = gfx::Pipeline { 0 },
    opened: bool = false,
}

// 開啟視窗並建立 160x144 RGBA8 貼圖、Nearest 取樣器與全螢幕三角形管線
fn init_video(v: Video&, title: const u8[:], width: i64, height: i64) -> bool {
    if !gfx::open(title, width, height, gfx::WINDOW_RESIZABLE) {
        return false;
    }

    let vs = embed_shader("vert", """
        layout(location = 0) out vec2 v_uv;
        void main() {
            vec2 pos;
            if (gl_VertexIndex == 0) {
                pos = vec2(-1.0, -1.0);
                v_uv = vec2(0.0, 1.0);
            } else if (gl_VertexIndex == 1) {
                pos = vec2(3.0, -1.0);
                v_uv = vec2(2.0, 1.0);
            } else {
                pos = vec2(-1.0, 3.0);
                v_uv = vec2(0.0, -1.0);
            }
            gl_Position = vec4(pos, 0.0, 1.0);
        }
        """);

    let fs = embed_shader("frag", """
        layout(location = 0) in vec2 v_uv;
        layout(set = 2, binding = 0) uniform sampler2D u_screen;
        layout(location = 0) out vec4 result;
        void main() {
            result = texture(u_screen, v_uv);
        }
        """);

    v.tex = gfx::texture2d(core::SCREEN_W, core::SCREEN_H, gfx::RGBA8, gfx::SAMPLED);
    v.sampler = gfx::sampler(gfx::NEAREST, gfx::CLAMP);
    v.pipeline = gfx::pipeline(vs, fs, gfx::PipelineDesc {
        cull: gfx::CULL_NONE,
        depth_test: false,
        depth_write: false,
    });
    v.opened = true;
    true
}

fn close_video(v: Video&) {
    if !v.opened { return; }
    gfx::release(v.pipeline);
    gfx::release(v.sampler);
    gfx::release(v.tex);
    gfx::close();
    v.opened = false;
}

// 讀取本幀鍵盤與手把狀態（對應原本 Rust_GameBoy 的按鍵配置）
fn poll_input() -> InputState {
    var st = InputState {};
    st.quit_requested = gfx::key_pressed("Escape");

    let has_pad = gfx::gamepad_connected(0);

    st.keys[0] = gfx::key_down("Right") || (has_pad && gfx::gamepad_down(0, gfx::GAMEPAD_DPAD_RIGHT));
    st.keys[1] = gfx::key_down("Left")  || (has_pad && gfx::gamepad_down(0, gfx::GAMEPAD_DPAD_LEFT));
    st.keys[2] = gfx::key_down("Up")    || (has_pad && gfx::gamepad_down(0, gfx::GAMEPAD_DPAD_UP));
    st.keys[3] = gfx::key_down("Down")  || (has_pad && gfx::gamepad_down(0, gfx::GAMEPAD_DPAD_DOWN));
    st.keys[4] = gfx::key_down("Z")     || (has_pad && gfx::gamepad_down(0, gfx::GAMEPAD_EAST));
    st.keys[5] = gfx::key_down("X")     || (has_pad && gfx::gamepad_down(0, gfx::GAMEPAD_SOUTH));
    st.keys[6] = gfx::key_down("Right Shift") || (has_pad && gfx::gamepad_down(0, gfx::GAMEPAD_BACK));
    st.keys[7] = gfx::key_down("Return") || gfx::key_down("Space")
                 || (has_pad && gfx::gamepad_down(0, gfx::GAMEPAD_START));
    st
}

// 上傳 160x144 RGBA8888 緩衝區，並以整數倍置中縮放繪製到視窗
fn present(v: const Video&, framebuffer: const u32[:]) {
    gfx::update_texture(v.tex, bytes_of(framebuffer));

    let size = gfx::screen_size();
    let win_w = size.x as i64;
    let win_h = size.y as i64;

    var scale = min(win_w / core::SCREEN_W, win_h / core::SCREEN_H);
    if scale < 1 { scale = 1; }

    let dst_w = core::SCREEN_W * scale;
    let dst_h = core::SCREEN_H * scale;
    let dst_x = (win_w - dst_w) / 2;
    let dst_y = (win_h - dst_h) / 2;

    if gfx::begin_pass(gfx::screen(), gfx::Texture { 0 }, float4 { 0.05, 0.05, 0.07, 1.0 }) {
        gfx::viewport(dst_x, dst_y, dst_w, dst_h);
        gfx::bind(v.pipeline);
        gfx::bind_texture(gfx::FRAGMENT, 0, v.tex, v.sampler);
        gfx::draw(3);
        gfx::end_pass();
    }
}
