// Game Boy Color / DMG 4 聲道 APU (0xFF10..=0xFF3F)
// 恆定運作於 4.194304 MHz Base 時鐘域，透過 DIV-APU (512Hz) 驅動 Frame Sequencer，
// 並以無漂移整數累積器輸出 44100 Hz 立體聲 f32 樣本至固定大小 Ring Buffer

namespace core;

let APU_SAMPLE_NUM: u32 = 4194304;
let APU_SAMPLE_DEN: u32 = 44100;
let AUDIO_RING_CAP: i64 = 16384; // 8192 組交錯立體聲 (L, R) 樣本 (約 185ms)

// --- 方波聲道 (Pulse 1 含 Sweep，Pulse 2 無 Sweep) -----------------------------

struct PulseChannel {
    has_sweep: bool = false,
    enabled: bool = false,
    dac_enabled: bool = false,

    // 暫存器欄位
    sweep_period: u8 = 0,
    sweep_negate: bool = false,
    sweep_shift: u8 = 0,
    duty: u8 = 0,
    env_init_vol: u8 = 0,
    env_add: bool = false,
    env_period: u8 = 0,
    freq: u16 = 0,
    length_enabled: bool = false,

    // 內部計數器
    length_counter: u16 = 0,
    timer: i32 = 0,
    duty_pos: u8 = 0,
    volume: u8 = 0,
    env_timer: u8 = 0,

    // Sweep 內部狀態
    sweep_enabled: bool = false,
    sweep_timer: u8 = 0,
    sweep_shadow_freq: u16 = 0,
    sweep_negate_used: bool = false,
}

fn pulse_duty_bit(duty: u8, pos: u8) -> bool {
    let pattern: u8 = match duty & 3 {
        0 => 0x01, // 00000001 (12.5%)
        1 => 0x81, // 10000001 (25%)
        2 => 0x87, // 10000111 (50%)
        _ => 0x7E, // 01111110 (75%)
    };
    ((pattern >> (pos & 7)) & 1) != 0
}

fn pulse_calc_sweep_freq(ch: PulseChannel&) -> i32 {
    let delta = (ch.sweep_shadow_freq >> ch.sweep_shift) as i32;
    if ch.sweep_negate {
        ch.sweep_negate_used = true;
        ch.sweep_shadow_freq - delta
    } else {
        ch.sweep_shadow_freq + delta
    }
}

fn pulse_power_off(ch: PulseChannel&, cgb_mode: bool) {
    ch.enabled = false;
    ch.dac_enabled = false;
    ch.sweep_period = 0;
    ch.sweep_negate = false;
    ch.sweep_shift = 0;
    ch.duty = 0;
    ch.env_init_vol = 0;
    ch.env_add = false;
    ch.env_period = 0;
    ch.freq = 0;
    ch.length_enabled = false;
    if cgb_mode {
        ch.length_counter = 0;
    }
    ch.timer = 0;
    ch.duty_pos = 0;
    ch.volume = 0;
    ch.env_timer = 0;
    ch.sweep_enabled = false;
    ch.sweep_timer = 0;
    ch.sweep_shadow_freq = 0;
    ch.sweep_negate_used = false;
}

fn pulse_clock_length(ch: PulseChannel&) {
    if ch.length_enabled && ch.length_counter > 0 {
        ch.length_counter -= 1;
        if ch.length_counter == 0 {
            ch.enabled = false;
        }
    }
}

fn pulse_clock_sweep(ch: PulseChannel&) {
    if !ch.has_sweep { return; }
    if ch.sweep_timer > 0 { ch.sweep_timer -= 1; }
    if ch.sweep_timer == 0 {
        ch.sweep_timer = if ch.sweep_period == 0 { 8 } else { ch.sweep_period };
        if ch.sweep_enabled && ch.sweep_period > 0 {
            let new_freq = pulse_calc_sweep_freq(ch);
            if new_freq > 2047 {
                ch.enabled = false;
            } else if ch.sweep_shift > 0 {
                ch.sweep_shadow_freq = new_freq as u16;
                ch.freq = new_freq as u16;
                // 硬體會立刻再做一次溢位檢查
                if pulse_calc_sweep_freq(ch) > 2047 {
                    ch.enabled = false;
                }
            }
        }
    }
}

fn pulse_clock_envelope(ch: PulseChannel&) {
    if ch.env_period == 0 { return; }
    if ch.env_timer > 0 { ch.env_timer -= 1; }
    if ch.env_timer == 0 {
        ch.env_timer = ch.env_period;
        if ch.env_add && ch.volume < 15 {
            ch.volume += 1;
        } else if !ch.env_add && ch.volume > 0 {
            ch.volume -= 1;
        }
    }
}

fn pulse_tick(ch: PulseChannel&) {
    if !ch.enabled { return; }
    ch.timer -= 1;
    if ch.timer <= 0 {
        ch.timer = ((2048 - (ch.freq as i32)) * 4);
        ch.duty_pos = (ch.duty_pos + 1) & 7;
    }
}

fn pulse_trigger(ch: PulseChannel&, next_fs_step: u8) {
    ch.enabled = ch.dac_enabled;
    if ch.length_counter == 0 {
        ch.length_counter = 64;
        // 額外長度計時：若觸發時長度已啟用且處於奇數步，立刻減 1
        if ch.length_enabled && (next_fs_step & 1) == 1 {
            ch.length_counter -= 1;
        }
    }
    ch.timer = (2048 - (ch.freq as i32)) * 4;
    ch.volume = ch.env_init_vol;
    ch.env_timer = if ch.env_period == 0 { 8 } else { ch.env_period };

    if ch.has_sweep {
        ch.sweep_shadow_freq = ch.freq;
        ch.sweep_timer = if ch.sweep_period == 0 { 8 } else { ch.sweep_period };
        ch.sweep_enabled = ch.sweep_period > 0 || ch.sweep_shift > 0;
        ch.sweep_negate_used = false;
        if ch.sweep_shift > 0 {
            if pulse_calc_sweep_freq(ch) > 2047 {
                ch.enabled = false;
            }
        }
    }
}

fn pulse_sample(ch: const PulseChannel&) -> f32 {
    if !ch.dac_enabled { return 0.0; }
    let dac_in: f32 = if ch.enabled && pulse_duty_bit(ch.duty, ch.duty_pos) {
        ch.volume
    } else {
        0.0
    };
    (dac_in / 7.5) - 1.0
}

// --- 波形聲道 (Wave - 0xFF1A..0xFF1E + Wave RAM 0xFF30..0xFF3F) ---------------

struct WaveChannel {
    enabled: bool = false,
    dac_enabled: bool = false,
    volume_code: u8 = 0,
    freq: u16 = 0,
    length_enabled: bool = false,
    length_counter: u16 = 0,
    timer: i32 = 0,
    position: u8 = 0,          // 0..31 (32 個 4-bit 樣本)
    sample_buf: u8 = 0,        // 最近一次讀取的 byte
    just_read_ticks: u8 = 0,   // DMG 精確存取窗格計數
    wave_ram: u8[16] = [0x00, 0xFF, 0x00, 0xFF, 0x00, 0xFF, 0x00, 0xFF,
                        0x00, 0xFF, 0x00, 0xFF, 0x00, 0xFF, 0x00, 0xFF],
}

fn wave_power_off(ch: WaveChannel&, cgb_mode: bool) {
    ch.enabled = false;
    ch.dac_enabled = false;
    ch.volume_code = 0;
    ch.freq = 0;
    ch.length_enabled = false;
    if cgb_mode {
        ch.length_counter = 0;
    }
    ch.timer = 0;
    ch.position = 0;
    ch.sample_buf = 0;
    ch.just_read_ticks = 0;
}

fn wave_clock_length(ch: WaveChannel&) {
    if ch.length_enabled && ch.length_counter > 0 {
        ch.length_counter -= 1;
        if ch.length_counter == 0 {
            ch.enabled = false;
        }
    }
}

fn wave_tick(ch: WaveChannel&) {
    if ch.just_read_ticks > 0 {
        ch.just_read_ticks -= 1;
    }
    if !ch.enabled { return; }
    ch.timer -= 1;
    if ch.timer <= 0 {
        ch.timer = (2048 - (ch.freq as i32)) * 2;
        ch.position = (ch.position + 1) & 31;
        ch.sample_buf = ch.wave_ram[(ch.position >> 1) as i64];
        ch.just_read_ticks = 2;
    }
}

fn wave_trigger(ch: WaveChannel&, next_fs_step: u8, cgb_mode: bool) {
    // DMG 在 Wave 剛讀取時重新觸發會損毀 Wave RAM（CGB 已修復此硬體 bug）
    if !cgb_mode && ch.enabled && ch.timer == 2 {
        let next_pos = ((ch.position + 1) & 31) >> 1;
        if next_pos < 4 {
            ch.wave_ram[0] = ch.wave_ram[next_pos as i64];
        } else {
            let blk = (next_pos & 0x0C) as i64;
            for i in 4 {
                ch.wave_ram[i] = ch.wave_ram[blk + i];
            }
        }
    }

    ch.enabled = ch.dac_enabled;
    if ch.length_counter == 0 {
        ch.length_counter = 256;
        if ch.length_enabled && (next_fs_step & 1) == 1 {
            ch.length_counter -= 1;
        }
    }
    ch.position = 0;
    // 觸發後有 6 T-cycles 啟動延遲
    ch.timer = (2048 - (ch.freq as i32)) * 2 + 6;
}

fn wave_read_ram(ch: const WaveChannel&, offset: i64, cgb_mode: bool) -> u8 {
    if ch.enabled {
        if cgb_mode || ch.just_read_ticks > 0 {
            return ch.wave_ram[(ch.position >> 1) as i64];
        }
        return 0xFF;
    }
    ch.wave_ram[offset & 15]
}

fn wave_write_ram(ch: WaveChannel&, offset: i64, val: u8, cgb_mode: bool) {
    if ch.enabled {
        if cgb_mode || ch.just_read_ticks > 0 {
            ch.wave_ram[(ch.position >> 1) as i64] = val;
        }
        return;
    }
    ch.wave_ram[offset & 15] = val;
}

fn wave_sample(ch: const WaveChannel&) -> f32 {
    if !ch.dac_enabled { return 0.0; }
    if !ch.enabled || ch.volume_code == 0 { return -1.0; }
    let nibble = if (ch.position & 1) == 0 {
        (ch.sample_buf >> 4) & 0x0F
    } else {
        ch.sample_buf & 0x0F
    };
    let shifted: u8 = match ch.volume_code {
        1 => nibble,
        2 => nibble >> 1,
        3 => nibble >> 2,
        _ => 0,
    };
    (shifted / 7.5) - 1.0
}

// --- 噪音聲道 (Noise - 0xFF20..0xFF23) ---------------------------------------

struct NoiseChannel {
    enabled: bool = false,
    dac_enabled: bool = false,
    env_init_vol: u8 = 0,
    env_add: bool = false,
    env_period: u8 = 0,
    clock_shift: u8 = 0,
    width_7bit: bool = false,
    divisor_code: u8 = 0,
    length_enabled: bool = false,

    length_counter: u16 = 0,
    timer: i32 = 0,
    volume: u8 = 0,
    env_timer: u8 = 0,
    lfsr: u16 = 0x7FFF,
}

fn noise_period(ch: const NoiseChannel&) -> i32 {
    let base: i32 = match ch.divisor_code & 7 {
        0 => 8,
        1 => 16,
        2 => 32,
        3 => 48,
        4 => 64,
        5 => 80,
        6 => 96,
        _ => 112,
    };
    base << ch.clock_shift
}

fn noise_power_off(ch: NoiseChannel&, cgb_mode: bool) {
    ch.enabled = false;
    ch.dac_enabled = false;
    ch.env_init_vol = 0;
    ch.env_add = false;
    ch.env_period = 0;
    ch.clock_shift = 0;
    ch.width_7bit = false;
    ch.divisor_code = 0;
    ch.length_enabled = false;
    if cgb_mode {
        ch.length_counter = 0;
    }
    ch.timer = 0;
    ch.volume = 0;
    ch.env_timer = 0;
    ch.lfsr = 0x7FFF;
}

fn noise_clock_length(ch: NoiseChannel&) {
    if ch.length_enabled && ch.length_counter > 0 {
        ch.length_counter -= 1;
        if ch.length_counter == 0 {
            ch.enabled = false;
        }
    }
}

fn noise_clock_envelope(ch: NoiseChannel&) {
    if ch.env_period == 0 { return; }
    if ch.env_timer > 0 { ch.env_timer -= 1; }
    if ch.env_timer == 0 {
        ch.env_timer = ch.env_period;
        if ch.env_add && ch.volume < 15 {
            ch.volume += 1;
        } else if !ch.env_add && ch.volume > 0 {
            ch.volume -= 1;
        }
    }
}

fn noise_tick(ch: NoiseChannel&) {
    if !ch.enabled { return; }
    ch.timer -= 1;
    if ch.timer <= 0 {
        ch.timer = noise_period(ch);
        let xor_bit = (ch.lfsr & 0x01) ^ ((ch.lfsr >> 1) & 0x01);
        ch.lfsr = (ch.lfsr >> 1) | (xor_bit << 14);
        if ch.width_7bit {
            ch.lfsr = (ch.lfsr & ~0x40) | (xor_bit << 6);
        }
    }
}

fn noise_trigger(ch: NoiseChannel&, next_fs_step: u8) {
    ch.enabled = ch.dac_enabled;
    if ch.length_counter == 0 {
        ch.length_counter = 64;
        if ch.length_enabled && (next_fs_step & 1) == 1 {
            ch.length_counter -= 1;
        }
    }
    ch.timer = noise_period(ch);
    ch.volume = ch.env_init_vol;
    ch.env_timer = if ch.env_period == 0 { 8 } else { ch.env_period };
    ch.lfsr = 0x7FFF;
}

fn noise_sample(ch: const NoiseChannel&) -> f32 {
    if !ch.dac_enabled { return 0.0; }
    let dac_in: f32 = if ch.enabled && (ch.lfsr & 0x01) == 0 {
        ch.volume
    } else {
        0.0
    };
    (dac_in / 7.5) - 1.0
}

// --- 頂層 APU 控制器 ----------------------------------------------------------

struct Apu {
    pulse_a: PulseChannel = PulseChannel { has_sweep: true },
    pulse_b: PulseChannel = PulseChannel { has_sweep: false },
    wave: WaveChannel = WaveChannel {},
    noise: NoiseChannel = NoiseChannel {},

    nr50: u8 = 0x77,
    nr51: u8 = 0xF3,
    powered_on: bool = true,

    // Frame Sequencer 下一個要執行的步驟 (0..7)
    fs_step: u8 = 0,
    prev_div_apu_bit: bool = false,

    // 44100Hz 整數採樣累積器與去直流高通濾波器
    sample_counter: u32 = 0,
    cap_l: f32 = 0.0,
    cap_r: f32 = 0.0,

    // 固定大小交錯立體聲 Ring Buffer (L0, R0, L1, R1, ...)
    audio_ring: f32[16384] = [0.0; 16384],
    ring_read: i64 = 0,
    ring_write: i64 = 0,
}

fn apu_reset(a: Apu&, cgb_mode: bool) {
    a.pulse_a = PulseChannel { has_sweep: true };
    a.pulse_b = PulseChannel { has_sweep: false };
    a.wave = WaveChannel {};
    a.noise = NoiseChannel {};
    a.nr50 = 0x77;
    a.nr51 = 0xF3;
    a.powered_on = true;
    a.fs_step = 0;
    a.prev_div_apu_bit = false;
    a.sample_counter = 0;
    a.cap_l = 0.0;
    a.cap_r = 0.0;
    a.ring_read = 0;
    a.ring_write = 0;
    let _ = cgb_mode;
}

fn apu_power_off(a: Apu&, cgb_mode: bool) {
    pulse_power_off(a.pulse_a, cgb_mode);
    pulse_power_off(a.pulse_b, cgb_mode);
    wave_power_off(a.wave, cgb_mode);
    noise_power_off(a.noise, cgb_mode);
    a.nr50 = 0;
    a.nr51 = 0;
    a.powered_on = false;
}

// 由 DIV-APU 負緣呼叫 (512Hz：Normal 看 DIV bit 12，Double Speed 看 DIV bit 13)
fn apu_clock_frame_sequencer(a: Apu&) {
    if !a.powered_on { return; }
    let step = a.fs_step;

    if (step & 1) == 0 {
        pulse_clock_length(a.pulse_a);
        pulse_clock_length(a.pulse_b);
        wave_clock_length(a.wave);
        noise_clock_length(a.noise);
    }
    if step == 2 || step == 6 {
        pulse_clock_sweep(a.pulse_a);
    }
    if step == 7 {
        pulse_clock_envelope(a.pulse_a);
        pulse_clock_envelope(a.pulse_b);
        noise_clock_envelope(a.noise);
    }

    a.fs_step = (step + 1) & 7;
}

// 檢查 DIV 對應位元的負緣 (1 -> 0) 以同步 512Hz Frame Sequencer
fn apu_sync_div(a: Apu&, div: u16, double_speed: bool) {
    let bit_pos: u16 = if double_speed { 13 } else { 12 };
    let cur_bit = ((div >> bit_pos) & 1) != 0;
    if a.prev_div_apu_bit && !cur_bit {
        apu_clock_frame_sequencer(a);
    }
    a.prev_div_apu_bit = cur_bit;
}

fn apu_push_stereo(a: Apu&, left: f32, right: f32) {
    let next_w = (a.ring_write + 2) % AUDIO_RING_CAP;
    if next_w == a.ring_read {
        // 緩衝已滿時略過，防止覆蓋未讀資料
        return;
    }
    a.audio_ring[a.ring_write] = left;
    a.audio_ring[a.ring_write + 1] = right;
    a.ring_write = next_w;
}

// 前端取出立體聲交錯樣本（回傳實際取出的 float 總數，恆為偶數）
fn apu_drain_samples(a: Apu&, out: f32[:]) -> i64 {
    var count: i64 = 0;
    let max_out = out.len & ~1;
    while count < max_out && a.ring_read != a.ring_write {
        out[count] = a.audio_ring[a.ring_read];
        out[count + 1] = a.audio_ring[a.ring_read + 1];
        a.ring_read = (a.ring_read + 2) % AUDIO_RING_CAP;
        count += 2;
    }
    count
}

fn apu_output_sample(a: Apu&) {
    var left: f32 = 0.0;
    var right: f32 = 0.0;

    if a.powered_on {
        let s1 = pulse_sample(a.pulse_a);
        let s2 = pulse_sample(a.pulse_b);
        let s3 = wave_sample(a.wave);
        let s4 = noise_sample(a.noise);

        if (a.nr51 & 0x10) != 0 { left += s1; }
        if (a.nr51 & 0x20) != 0 { left += s2; }
        if (a.nr51 & 0x40) != 0 { left += s3; }
        if (a.nr51 & 0x80) != 0 { left += s4; }

        if (a.nr51 & 0x01) != 0 { right += s1; }
        if (a.nr51 & 0x02) != 0 { right += s2; }
        if (a.nr51 & 0x04) != 0 { right += s3; }
        if (a.nr51 & 0x08) != 0 { right += s4; }

        let vol_l = ((((a.nr50 >> 4) & 7) + 1) as f32) / 8.0;
        let vol_r = (((a.nr50 & 7) + 1) as f32) / 8.0;
        left = (left * 0.25) * vol_l;
        right = (right * 0.25) * vol_r;
    }

    // 簡易高通濾波器去除直流偏移（模擬 Game Boy 類比輸出電容）
    let out_l = left - a.cap_l;
    a.cap_l = left - out_l * 0.996;
    let out_r = right - a.cap_r;
    a.cap_r = right - out_r * 0.996;

    apu_push_stereo(a, out_l * 0.6, out_r * 0.6);
}

// 每個 Base T-cycle (恆定 4.194304 MHz) 呼叫一次
fn apu_tick(a: Apu&) {
    if a.powered_on {
        pulse_tick(a.pulse_a);
        pulse_tick(a.pulse_b);
        wave_tick(a.wave);
        noise_tick(a.noise);
    }

    a.sample_counter += APU_SAMPLE_DEN;
    if a.sample_counter >= APU_SAMPLE_NUM {
        a.sample_counter -= APU_SAMPLE_NUM;
        apu_output_sample(a);
    }
}

// --- 暫存器讀寫 (0xFF10..=0xFF3F) --------------------------------------------

fn pulse_read_nrx0(ch: const PulseChannel&) -> u8 {
    let neg: u8 = if ch.sweep_negate { 0x08 } else { 0 };
    0x80 | ((ch.sweep_period & 7) << 4) | neg | (ch.sweep_shift & 7)
}

fn pulse_read_nrx2(ch: const PulseChannel&) -> u8 {
    let dir: u8 = if ch.env_add { 0x08 } else { 0 };
    ((ch.env_init_vol & 0x0F) << 4) | dir | (ch.env_period & 7)
}

fn pulse_write_nrx4(ch: PulseChannel&, val: u8, next_fs_step: u8) {
    let prev_len_en = ch.length_enabled;
    ch.length_enabled = (val & 0x40) != 0;
    ch.freq = (ch.freq & 0x00FF) | (((val & 0x07) as u16) << 8);

    // 額外長度計時：長度由關變開且下一個 Frame Sequencer 步驟不計時長度（奇數步）
    if !prev_len_en && ch.length_enabled && (next_fs_step & 1) == 1 && ch.length_counter > 0 {
        ch.length_counter -= 1;
        if ch.length_counter == 0 && (val & 0x80) == 0 {
            ch.enabled = false;
        }
    }

    if (val & 0x80) != 0 {
        pulse_trigger(ch, next_fs_step);
    }
}

fn apu_read(a: const Apu&, addr: u16, cgb_mode: bool) -> u8 {
    if addr >= 0xFF30 && addr <= 0xFF3F {
        return wave_read_ram(a.wave, addr - 0xFF30, cgb_mode);
    }
    match addr {
        0xFF10 => pulse_read_nrx0(a.pulse_a),
        0xFF11 => ((a.pulse_a.duty & 3) << 6) | 0x3F,
        0xFF12 => pulse_read_nrx2(a.pulse_a),
        0xFF13 => 0xFF,
        0xFF14 => (if a.pulse_a.length_enabled { 0x40 } else { 0 }) | 0xBF,

        0xFF15 => 0xFF,
        0xFF16 => ((a.pulse_b.duty & 3) << 6) | 0x3F,
        0xFF17 => pulse_read_nrx2(a.pulse_b),
        0xFF18 => 0xFF,
        0xFF19 => (if a.pulse_b.length_enabled { 0x40 } else { 0 }) | 0xBF,

        0xFF1A => (if a.wave.dac_enabled { 0x80 } else { 0 }) | 0x7F,
        0xFF1B => 0xFF,
        0xFF1C => ((a.wave.volume_code & 3) << 5) | 0x9F,
        0xFF1D => 0xFF,
        0xFF1E => (if a.wave.length_enabled { 0x40 } else { 0 }) | 0xBF,

        0xFF1F => 0xFF,
        0xFF20 => 0xFF,
        0xFF21 => {
            let dir: u8 = if a.noise.env_add { 0x08 } else { 0 };
            ((a.noise.env_init_vol & 0x0F) << 4) | dir | (a.noise.env_period & 7)
        },
        0xFF22 => {
            let w: u8 = if a.noise.width_7bit { 0x08 } else { 0 };
            ((a.noise.clock_shift & 0x0F) << 4) | w | (a.noise.divisor_code & 7)
        },
        0xFF23 => (if a.noise.length_enabled { 0x40 } else { 0 }) | 0xBF,

        0xFF24 => a.nr50,
        0xFF25 => a.nr51,
        0xFF26 => {
            var st: u8 = 0x70;
            if a.powered_on { st |= 0x80; }
            if a.pulse_a.enabled { st |= 0x01; }
            if a.pulse_b.enabled { st |= 0x02; }
            if a.wave.enabled { st |= 0x04; }
            if a.noise.enabled { st |= 0x08; }
            st
        },
        _ => 0xFF,
    }
}

fn apu_write(a: Apu&, addr: u16, val: u8, cgb_mode: bool) {
    // Wave RAM 隨時可寫
    if addr >= 0xFF30 && addr <= 0xFF3F {
        wave_write_ram(a.wave, addr - 0xFF30, val, cgb_mode);
        return;
    }

    // NR52 主電源控制隨時可寫
    if addr == 0xFF26 {
        let now_on = (val & 0x80) != 0;
        if a.powered_on && !now_on {
            apu_power_off(a, cgb_mode);
        } else if !a.powered_on && now_on {
            a.powered_on = true;
            a.fs_step = 0;
        }
        return;
    }

    // APU 關閉時：CGB 忽略所有暫存器寫入；DMG 僅允許寫入長度計數器
    if !a.powered_on {
        if !cgb_mode {
            match addr {
                0xFF11 => { a.pulse_a.length_counter = 64 - (val & 0x3F); },
                0xFF16 => { a.pulse_b.length_counter = 64 - (val & 0x3F); },
                0xFF1B => { a.wave.length_counter = 256 - (val as u16); },
                0xFF20 => { a.noise.length_counter = 64 - (val & 0x3F); },
                _ => {},
            }
        }
        return;
    }

    match addr {
        // Pulse A
        0xFF10 => {
            let new_neg = (val & 0x08) != 0;
            if a.pulse_a.sweep_negate_used && !new_neg {
                a.pulse_a.enabled = false;
            }
            a.pulse_a.sweep_period = (val >> 4) & 7;
            a.pulse_a.sweep_negate = new_neg;
            a.pulse_a.sweep_shift = val & 7;
        },
        0xFF11 => {
            a.pulse_a.duty = (val >> 6) & 3;
            a.pulse_a.length_counter = 64 - (val & 0x3F);
        },
        0xFF12 => {
            a.pulse_a.env_init_vol = (val >> 4) & 0x0F;
            a.pulse_a.env_add = (val & 0x08) != 0;
            a.pulse_a.env_period = val & 7;
            a.pulse_a.dac_enabled = (val & 0xF8) != 0;
            if !a.pulse_a.dac_enabled { a.pulse_a.enabled = false; }
        },
        0xFF13 => { a.pulse_a.freq = (a.pulse_a.freq & 0x0700) | val; },
        0xFF14 => pulse_write_nrx4(a.pulse_a, val, a.fs_step),

        // Pulse B
        0xFF16 => {
            a.pulse_b.duty = (val >> 6) & 3;
            a.pulse_b.length_counter = 64 - (val & 0x3F);
        },
        0xFF17 => {
            a.pulse_b.env_init_vol = (val >> 4) & 0x0F;
            a.pulse_b.env_add = (val & 0x08) != 0;
            a.pulse_b.env_period = val & 7;
            a.pulse_b.dac_enabled = (val & 0xF8) != 0;
            if !a.pulse_b.dac_enabled { a.pulse_b.enabled = false; }
        },
        0xFF18 => { a.pulse_b.freq = (a.pulse_b.freq & 0x0700) | val; },
        0xFF19 => pulse_write_nrx4(a.pulse_b, val, a.fs_step),

        // Wave
        0xFF1A => {
            a.wave.dac_enabled = (val & 0x80) != 0;
            if !a.wave.dac_enabled { a.wave.enabled = false; }
        },
        0xFF1B => { a.wave.length_counter = 256 - (val as u16); },
        0xFF1C => { a.wave.volume_code = (val >> 5) & 3; },
        0xFF1D => { a.wave.freq = (a.wave.freq & 0x0700) | val; },
        0xFF1E => {
            let prev_len_en = a.wave.length_enabled;
            a.wave.length_enabled = (val & 0x40) != 0;
            a.wave.freq = (a.wave.freq & 0x00FF) | (((val & 0x07) as u16) << 8);
            if !prev_len_en && a.wave.length_enabled && (a.fs_step & 1) == 1 && a.wave.length_counter > 0 {
                a.wave.length_counter -= 1;
                if a.wave.length_counter == 0 && (val & 0x80) == 0 {
                    a.wave.enabled = false;
                }
            }
            if (val & 0x80) != 0 {
                wave_trigger(a.wave, a.fs_step, cgb_mode);
            }
        },

        // Noise
        0xFF20 => { a.noise.length_counter = 64 - (val & 0x3F); },
        0xFF21 => {
            a.noise.env_init_vol = (val >> 4) & 0x0F;
            a.noise.env_add = (val & 0x08) != 0;
            a.noise.env_period = val & 7;
            a.noise.dac_enabled = (val & 0xF8) != 0;
            if !a.noise.dac_enabled { a.noise.enabled = false; }
        },
        0xFF22 => {
            a.noise.clock_shift = (val >> 4) & 0x0F;
            a.noise.width_7bit = (val & 0x08) != 0;
            a.noise.divisor_code = val & 7;
        },
        0xFF23 => {
            let prev_len_en = a.noise.length_enabled;
            a.noise.length_enabled = (val & 0x40) != 0;
            if !prev_len_en && a.noise.length_enabled && (a.fs_step & 1) == 1 && a.noise.length_counter > 0 {
                a.noise.length_counter -= 1;
                if a.noise.length_counter == 0 && (val & 0x80) == 0 {
                    a.noise.enabled = false;
                }
            }
            if (val & 0x80) != 0 {
                noise_trigger(a.noise, a.fs_step);
            }
        },

        0xFF24 => { a.nr50 = val; },
        0xFF25 => { a.nr51 = val; },
        _ => {},
    }
}
