# Goose-GameBoy Color (GBC / CGB) 系統架構設計文件

本文件定義以 **Goose 語言** 實作 **Game Boy Color（CGB，並向下相容 DMG）模擬器** 的整體程式架構、資料結構（`struct`）、模組串連規則、Timing 雙速時鐘架構，以及分級驗證方法。

本設計以原本的 `Rust_GameBoy`（DMG 版）為基礎，直接升級為原生 **GBC 架構**，同時消除原版中因 Rust 借用檢查引入的裸指標與 `Opcodes.json` 執行期開銷。

---

## 1. 設計目標：從 Rust DMG 升級為 Goose GBC

### 1.1 相較於原版 `Rust_GameBoy` 的架構升級

| 項目 | 原版 `Rust_GameBoy` (DMG) | 新版 `Goose-GameBoy` (GBC / CGB) | 好處 |
| :--- | :--- | :--- | :--- |
| **硬體世代** | 僅 DMG（4 階灰階、單倍速、MBC1） | **完整 CGB**（RGB555 彩色、雙倍速、VRAM/WRAM Bank、GDMA/HDMA、MBC1/3/5）並相容 DMG | 可直接跑 CGB 專屬遊戲（如寶可夢金銀水晶、薩爾達、Wario Land 3） |
| **匯流排串連** | `Box<GameBoy>` + `Box<dyn IoHandler>` + 裸指標 `unsafe` | 頂層 `GameBoy` 統一 `bus_read`/`bus_write` 路由 | **零 `unsafe`、零裸指標、零動態分派** |
| **中斷狀態** | `mmu.if_reg` 與 `interrupt_handler` 雙份同步 | 單一真相來源 `gb.interrupts`（`ie` / `if_reg`） | 消除雙份狀態不同步問題 |
| **CPU 解碼** | 執行期用 `serde_json` 讀 `Opcodes.json` 做字串比對 | 編譯期固定 `u8` 數值 `match`（`0xCB` 用位元公式） | 零外部檔案依賴、效能數倍提升 |
| **畫面緩衝區** | 2-bit 灰階 `Vec<u8>`，前端再查表 | 直接輸出 `u32[23040]`（RGBA8888），支援 RGB555 色彩校正 | 直接上傳 `gfx` GPU Texture，支援 15-bit 全彩 |
| **Joypad 解耦** | `joypad.rs` 耦合 `sdl3::keyboard::Scancode` | `joypad.goose` 僅管硬體 8 鍵矩陣；鍵盤映射留在前端 | 核心 100% Headless 可自動化跑測試 ROM |

### 1.2 GBC 模式偵測（Cartridge Header `0x0143`）

載入 ROM 時讀取位址 `0x0143`（CGB Flag）：
- `0x80`（CGB Enhanced）或 `0xC0`（CGB Only）→ 啟用 **`cgb_mode = true`**，CPU 初始值 `A = 0x11`（遊戲藉此辨識主機為 GBC）。
- 其他（如 `0x00`，純 DMG 卡帶）→ **`cgb_mode = false`**（DMG 相容模式），保留經典 4 色調色盤與 DMG Sprite 優先級規則，確保原本的 `.gb` 測試 ROM 與遊戲全數相容。

---

## 2. 整體程式架構與檔案規劃

### 2.1 分層架構圖

```mermaid
flowchart TD
    subgraph Entry["程式入口"]
        MAIN["main.goose\n僅負責讀取/驗證 ROM 路徑\n(支援 CLI 參數)，轉交啟動"]
    end

    subgraph Frontend["前端層 (Host / UI)"]
        APP["frontend/app.goose\n持有 GameBoy 實例、主迴圈、Frame Pacing"]
        GFX["frontend/video.goose\nGoose 內建 gfx (SDL3 GPU)\n160x144 RGBA8888 Texture + 鍵盤輸入"]
        UI["frontend/overlay.goose (選配)\nGoose 內建 ui (Nuklear)\nFPS / 色彩校正開關 / Debug 面板"]
        AUD["frontend/audio_out.goose\nGoose 內建 audio / SDL3 PCM\n44100Hz 音訊輸出"]
    end

    subgraph Core["GBC 模擬器核心 (100% Headless)"]
        GB["core/gameboy.goose\n頂層 GameBoy struct\nBus 路由 / 雙速時鐘調度 / GDMA & HDMA"]
        CPU["core/cpu.goose + opcodes.goose\nLR35902、中斷、STOP 切雙倍速"]
        MMU["core/mmu.goose + cart.goose\nMBC1/3/5 + 16KB VRAM (2 Banks)\n32KB WRAM (8 Banks) + OAM + HRAM + Serial"]
        PPU["core/ppu.goose\nCGB Dot 狀態機、CRAM 64B×2 調色盤\nVRAM Bank 1 屬性、CGB 優先級、雙緩衝 RGBA"]
        TMR["core/timer.goose\n16-bit DIV、TIMA/TMA/TAC、負緣偵測"]
        JOY["core/joypad.goose\n0xFF00 硬體矩陣"]
        APU["core/apu.goose\n4 聲道、固定 4.19MHz 基準、Ring Buffer"]
    end

    MAIN --> APP
    APP --> GFX
    APP --> UI
    APP --> AUD
    APP --> GB

    GB --> CPU
    GB --> MMU
    GB --> PPU
    GB --> TMR
    GB --> JOY
    GB --> APU

    CPU -. "透過 GameBoy& 呼叫 bus_read / bus_write" .-> GB
    PPU -. "透過 const Mmu& 直接存取 vram[0..1] / oam" .-> MMU
    GB -. "HBlank 觸發 HDMA 16-byte 傳輸" .-> MMU
```

### 2.2 建議目錄與檔案結構

依賴方向嚴格**由上往下，無循環依賴**：

```text
Goose-GameBoy/
├── ARCHITECTURE.md          # 本架構文件
├── main.goose               # 極簡程式入口：只負責讀取/解析 ROM 路徑，再交給 frontend/app.goose 啟動
├── frontend/
│   ├── app.goose            # 應用主控：建立 GameBoy 實例、載入 ROM、主迴圈與 59.7275 FPS Frame Pacing
│   ├── video.goose          # gfx 視窗、160x144 RGBA Texture 上傳、整數倍縮放、鍵盤映射
│   ├── audio_out.goose      # 44100Hz PCM 串流輸出
│   └── overlay.goose        # (選配) Nuklear UI (FPS、GBC LCD 色彩校正切換、VRAM/CRAM 檢視器)
└── core/
    ├── types.goose          # 共用常數與 enum (LcdMode, JoypadKey, MbcKind, CpuState, ImeState)
    ├── cart.goose           # 讀取 .gb/.gbc、解析 Header (0x0143/0x0147/0x0149)、MBC1/3/5 + 存檔
    ├── interrupts.goose     # IE / IF 單一真相來源與 Joypad 中斷延遲
    ├── timer.goose          # DIV / TIMA / TMA / TAC 與負緣偵測
    ├── joypad.goose         # 0xFF00 P1/JOYP 硬體矩陣
    ├── mmu.goose            # 16KB VRAM (VBK)、32KB WRAM (SVBK)、OAM、HRAM、Serial、OAM DMA
    ├── hdma.goose           # CGB VRAM DMA 狀態機 (0xFF51..0xFF55: GDMA & HBlank HDMA)
    ├── ppu.goose            # CGB/DMG PPU、BG/OBJ CRAM 調色盤、RGB555→RGBA8888、雙緩衝
    ├── apu.goose            # 4 聲道 + 512Hz Frame Sequencer + 固定大小 Ring Buffer
    ├── cpu.goose            # 暫存器、旗標、中斷服務、KEY1 速度切換
    ├── opcodes.goose        # Unprefixed (0x00..0xFF) 與 CB-prefixed 指令實作
    └── gameboy.goose        # 頂層 GameBoy struct、統一 Bus 路由、雙速時鐘推進、run_frame
```

### 2.3 Goose 記憶體模型配置原則

配合 Goose 的 Data Stack（無 Heap、無 GC）設計：
- **長生命週期主狀態**：`var gb: GameBoy` 與 ROM `u8[>..]` 宣告於 `frontend/app.goose` 的主函式最外層（`main.goose` 只負責取得 `rom_path` 並呼叫啟動），透過 `gb: GameBoy&` 傳入各模組，不移動不重新配置。
- **全部主機 RAM 用內嵌固定陣列**：
  - `vram: u8[16384]`（2 Banks × 8KB）
  - `wram: u8[32768]`（8 Banks × 4KB）
  - `oam: u8[160]`、`hram: u8[127]`
  - `bg_cram: u8[64]`、`obj_cram: u8[64]`
  - `framebuffer: u32[23040]`、`present_buffer: u32[23040]`（`160 × 144` RGBA8888，各約 92KB）
  - `oam_sprites: SpriteEntry[10]`、`audio_ring: f32[8192]`
- **動態大小資料**：僅 Cartridge ROM（最大 8MB）與 ExtRAM（最大 128KB）使用 grow-only 陣列 `u8[>..]`，只在 `load_rom` 時載入一次。

---

## 3. 核心 Struct 設計（GBC 原生）

> 以下以 Goose 語法風格描述（`T&` 為可寫參考、`const T&` 為唯讀參考、`T[N]` 固定陣列、`T[>..]` 可成長陣列）。

### 3.1 共用列舉 (`core/types.goose`)

```goose
enum LcdMode {
    HBlank = 0,
    VBlank = 1,
    OamSearch = 2,
    PixelTransfer = 3,
}

enum MbcKind {
    RomOnly,
    Mbc1,
    Mbc2,
    Mbc3,  // 寶可夢金銀水晶等 (含 RTC 暫存器)
    Mbc5,  // 薩爾達、Wario Land 3 等 (支援 512 ROM Banks、Bank 0 可選)
}

enum JoypadKey {
    Right = 0, Left = 1, Up = 2, Down = 3,
    A = 4,     B = 5,    Select = 6, Start = 7,
}

enum CpuState { Running, Halted }
enum ImeState { Disabled, Pending, Enabled }
```

### 3.2 中斷控制器 (`core/interrupts.goose`)

```goose
struct Interrupts {
    ie: u8,                   // 0xFFFF
    if_reg: u8,               // 0xFF0F (高 3 位恆為 1 -> | 0xE0)
    joypad_delay_active: bool,
    joypad_delay_cycles: u8,  // 4 T-cycles 延遲
}
```

### 3.3 CPU 與速度控制 (`core/cpu.goose`)

```goose
struct Cpu {
    // 暫存器（CGB 模式初始：A=0x11, F=0x80, B=0x00, C=0x00, D=0xFF, E=0x56, H=0x00, L=0x0D）
    // （DMG 模式初始：A=0x01, F=0xB0, B=0x00, C=0x13, D=0x00, E=0xD8, H=0x01, L=0x4D）
    a: u8, f: u8,
    b: u8, c: u8,
    d: u8, e: u8,
    h: u8, l: u8,

    sp: u16,                  // 0xFFFE
    pc: u16,                  // 0x0100

    state: CpuState,
    ime: ImeState,
    halt_bug: bool,
    branch_taken: bool,

    // CGB 雙倍速控制 (0xFF4D KEY1)
    double_speed: bool,       // Bit 7: false = 4.19MHz, true = 8.38MHz
    speed_switch_armed: bool, // Bit 0: 寫入 1 預備，執行 STOP 時切換
    instr_count: u64,
}
```

### 3.4 MMU 與卡帶 MBC (`core/mmu.goose`, `core/cart.goose`)

```goose
struct Cart {
    rom: u8[>..],
    ext_ram: u8[>..],
    cgb_flag: u8,             // rom[0x0143]: 0x80 或 0xC0 啟用 CGB 模式
    mbc: MbcKind,
    rom_bank: u16,            // MBC5 支援 9-bit (0..511)；MBC1/3 預設 1
    ram_bank: u8,             // MBC5 支援 4-bit (0..15)
    ram_enabled: bool,
    banking_mode: u8,         // MBC1 用
    rtc_selected: bool,       // MBC3 寫入 0x08..0x0C 時切到 RTC 暫存器
    rtc_regs: u8[5],          // S, M, H, DL, DH
    save_path: u8[>..],       // 依 ROM 檔名對應的 .sav 路徑
}

struct Mmu {
    cart: Cart,

    // CGB 擴充記憶體
    vram: u8[16384],          // 2 Banks × 8KB (Bank 0: 0..8191, Bank 1: 8192..16383)
    vbk: u8,                  // 0xFF4F: 目前 VRAM Bank (0 或 1)

    wram: u8[32768],          // 8 Banks × 4KB (Bank 0 固定於 0xC000..0xCFFF)
    svbk: u8,                 // 0xFF70: 0xD000..0xDFFF 對應的 Bank (寫 0 視為 Bank 1)

    oam:  u8[160],            // 0xFE00..0xFE9F
    hram: u8[127],            // 0xFF80..0xFFFE

    // Serial 介面 (0xFF01 SB, 0xFF02 SC)
    serial_data: u8,
    serial_control: u8,
    serial_output: u8[>..],
}
```

### 3.5 CGB VRAM DMA (`core/hdma.goose`)

```goose
struct Hdma {
    src: u16,                 // 由 0xFF51 (高) + 0xFF52 (低 & 0xF0) 組成
    dst: u16,                 // 由 (0xFF53 & 0x1F) + (0xFF54 & 0xF0) 組成，強制對齊 0x8000..0x9FF0
    blocks_remaining: u8,     // 剩餘 16-byte 區塊數 (0..128)
    active: bool,             // 是否處於 HBlank DMA 進行中
}
```

### 3.6 CGB PPU (`core/ppu.goose`)

```goose
struct SpriteEntry {
    oam_index: u8,
    y_pos: u8,
    x_pos: u8,
    tile_index: u8,
    attributes: u8,           // CGB: Bit0-2=Palette, Bit3=VRAM Bank, Bit5=XFlip, Bit6=YFlip, Bit7=Priority
}

struct Ppu {
    // 標準 LCD 暫存器 0xFF40..0xFF4B
    lcdc: u8, stat: u8, scy: u8, scx: u8,
    ly: u8,   lyc: u8,  dma: u8,
    bgp: u8,  obp0: u8, obp1: u8,
    wy: u8,   wx: u8,

    // CGB 彩色調色盤暫存器與 CRAM (0xFF68..0xFF6C)
    bcps: u8,                 // 0xFF68: Bit0-5=index (0..63), Bit7=auto-increment
    bg_cram: u8[64],          // 8 個 BG 調色盤 × 4 色 × 2 bytes (RGB555 little-endian)
    ocps: u8,                 // 0xFF6A: Bit0-5=index (0..63), Bit7=auto-increment
    obj_cram: u8[64],         // 8 個 OBJ 調色盤 × 4 色 × 2 bytes (RGB555 little-endian)
    opri: u8,                 // 0xFF6C: 0=CGB OAM 順序優先 (預設), 1=DMG X 座標優先

    // 狀態機與內部計數
    mode: LcdMode,
    dots: u16,
    prev_stat_irq: bool,
    entered_hblank: bool,     // 供 GameBoy 偵測 HBlank 升緣以觸發 16-byte HDMA
    window_line_counter: u8,
    window_triggered: bool,
    frame_ready: bool,
    color_correction: bool,   // 是否套用 GBC LCD 色彩校正矩陣

    // 掃描線 Sprite 快取 (固定 10 格)
    oam_sprites: SpriteEntry[10],
    oam_sprite_count: u8,

    // 雙緩衝 RGBA8888 (160 * 144 = 23040)
    framebuffer: u32[23040],
    present_buffer: u32[23040],
}
```

### 3.7 Timer、Joypad、APU 與頂層 `GameBoy`

- `Timer`（`core/timer.goose`）：`div: u16`, `tima: u8`, `tma: u8`, `tac: u8`, `pending_overflow: bool`, `overflow_cycles: u8`。
- `Joypad`（`core/joypad.goose`）：`action_keys: u8`, `direction_keys: u8`, `select: u8`（皆為 Active-Low）。
- `Apu`（`core/apu.goose`）：`pulse_a`, `pulse_b`, `wave`, `noise`, `nr50..nr52`, `fs_timer`, `fs_step`, `sample_counter`, `audio_ring: f32[8192]`, `ring_head`, `ring_tail`。
- **頂層系統容器 (`core/gameboy.goose`)**：

```goose
struct GameBoy {
    cgb_mode: bool,           // 由 Cart Header 0x0143 決定
    cpu: Cpu,
    mmu: Mmu,
    hdma: Hdma,
    ppu: Ppu,
    apu: Apu,
    timer: Timer,
    joypad: Joypad,
    interrupts: Interrupts,
    total_cpu_cycles: u64,
}
```

---

## 4. 模組串連規則（GBC Wiring Contract）

### 4.1 統一匯流排路由表（`0x0000`–`0xFFFF`）

所有 CPU 記憶體存取統一經過 `bus_read(gb: GameBoy&, addr: u16)` 與 `bus_write(gb: GameBoy&, addr: u16, val: u8)`：

| 位址範圍 | 目標子系統 | GBC / DMG 關鍵規則 |
| :--- | :--- | :--- |
| `0x0000..=0x7FFF` | `gb.mmu.cart` (ROM + MBC) | 依 `mbc` 類型路由 MBC1 / MBC3 / MBC5 切頁（注意 **MBC5 允許 `0x4000..0x7FFF` 映射到 Bank 0**！） |
| `0x8000..=0x9FFF` | `gb.mmu.vram` | 實際偏移 = `(vbk & 1) * 8192 + (addr - 0x8000)`；**LCD 開啟且 Mode 3 時 CPU 讀回 `0xFF`、寫入忽略** |
| `0xA000..=0xBFFF` | `gb.mmu.cart.ext_ram` / RTC | `ram_enabled` 時讀寫對應 `ram_bank`（或 MBC3 RTC 暫存器），否則讀回 `0xFF` |
| `0xC000..=0xCFFF` | `gb.mmu.wram` Bank 0 | 固定偏移 `addr - 0xC000` |
| `0xD000..=0xDFFF` | `gb.mmu.wram` Bank 1..7 | `bank = (svbk & 0x07) == 0 ? 1 : (svbk & 0x07)`；偏移 = `bank * 4096 + (addr - 0xD000)` |
| `0xE000..=0xFDFF` | `gb.mmu.wram` (Echo) | 鏡像 `addr - 0x2000`（`0xF000..0xFDFF` 跟隨目前 `svbk`！） |
| `0xFE00..=0xFE9F` | `gb.mmu.oam` | **LCD 開啟且 Mode 2/3 時 CPU 讀回 `0xFF`、寫入忽略** |
| `0xFEA0..=0xFEFF` | 禁止區域 | 讀回 `0xFF`、寫入忽略 |
| `0xFF00` | `gb.joypad` | P1/JOYP 矩陣（Active-Low） |
| `0xFF01..=0xFF02` | `gb.mmu` (Serial) | 寫 `SC Bit 7=1` 時輸出 `SB` 至 `serial_output`、清 Bit 7、置 `IF Bit 3`、`SB=0xFF` |
| `0xFF04..=0xFF07` | `gb.timer` | 寫 `DIV`/`TAC` 時偵測負緣並可能遞增 `TIMA` |
| `0xFF0F` | `gb.interrupts.if_reg` | 讀寫一律 `val \| 0xE0` |
| `0xFF10..=0xFF3F` | `gb.apu` | APU 4 聲道與 Wave RAM |
| `0xFF40..=0xFF4B` | `gb.ppu` (+ OAM DMA) | 寫 `0xFF46` 觸發 OAM DMA：從 `(val << 8) + 0..160` 呼叫 `mmu_read_dma` 複製到 `oam` |
| `0xFF4D` | `gb.cpu` (**KEY1**) | 僅 CGB 模式有效：讀回 `(double_speed << 7) \| 0x7E \| speed_switch_armed`；寫入設 Bit 0 |
| `0xFF4F` | `gb.mmu.vbk` (**VBK**) | 僅 CGB 模式有效：讀回 `0xFE \| (vbk & 1)`；寫入設 Bit 0 |
| `0xFF51..=0xFF55` | `gb.hdma` (**HDMA1–5**) | 僅 CGB 模式有效：寫 `0xFF55` 啟動 GDMA（立即搬移並耗 CPU 週期）或 HBlank HDMA（或寫 Bit 7=0 中止進行中 HDMA） |
| `0xFF68..=0xFF6B` | `gb.ppu` (**BCPS/BCPD/OCPS/OCPD**) | 僅 CGB 模式有效：讀寫 64B BG/OBJ CRAM；寫入 Data 時若 Index Bit 7=1 則自動 `(idx + 1) & 0x3F`；Mode 3 期間鎖定 |
| `0xFF6C` | `gb.ppu.opri` (**OPRI**) | 僅 CGB 模式有效：Bit 0 控制 OAM 優先級規則（`0`=OAM index，`1`=X 座標） |
| `0xFF70` | `gb.mmu.svbk` (**SVBK**) | 僅 CGB 模式有效：讀回 `0xF8 \| (svbk & 0x07)`；寫入設 Bits 0..2 |
| `0xFF80..=0xFFFE` | `gb.mmu.hram` | 高速內部 RAM |
| `0xFFFF` | `gb.interrupts.ie` | Interrupt Enable |

> **DMG 模式隔離**：當 `gb.cgb_mode == false` 時，`0xFF4D`、`0xFF4F`、`0xFF51..0xFF55`、`0xFF68..0xFF6C`、`0xFF70` 全部讀回 `0xFF`、寫入忽略，且 `vbk = 0`、`svbk = 1`，避免舊遊戲誤寫暫存器破壞相容性。

### 4.2 CGB PPU 的 4 個關鍵串連差異（切勿與 DMG 混用！）

1. **雙 Bank VRAM 讀取**：PPU 渲染每一個 BG/Window Tile 時，永遠從 **VRAM Bank 0** 讀 Tile Index，並同時從 **VRAM Bank 1 相同位址** 讀 Attribute Byte（包含調色盤編號 `0..7`、Tile Data 所在 VRAM Bank `0/1`、H/V 翻轉、BG Priority）。
2. **Sprite 優先級排序**：
   - **CGB 模式（`opri == 0`）**：**只看 OAM Index（越小越優先）**，完全不按 X 座標排序！
   - **DMG 模式（或 `opri == 1`）**：先比 X 座標小者優先，X 相同才比 OAM Index。
3. **BG vs Sprite 疊加優先級（CGB 模式）**：
   - `LCDC Bit 0` 在 CGB 模式下**不再關閉 BG/Window**，而是控制「Master Priority」！
   - 判定順序：
     1. 若 `bg_color_idx == 0`（透明）→ **Sprite 勝**
     2. 否則若 `LCDC.bit0 == 0`（Master Priority 關閉）→ **Sprite 勝**
     3. 否則若 `bg_attr.bit7 == 1` 或 `sprite_attr.bit7 == 1` → **BG 勝**
     4. 否則 → **Sprite 勝**
4. **RGB555 轉 RGBA8888**：
   - 從 `bg_cram` / `obj_cram` 取出 2 bytes 小端 `rgb555`：`r5 = c & 0x1F`, `g5 = (c >> 5) & 0x1F`, `b5 = (c >> 10) & 0x1F`。
   - 原色展開：`v8 = (v5 << 3) | (v5 >> 2)`；若開啟 `color_correction`，則套用標準 GBC LCD 色彩矩陣讓畫面接近實機柔和色調（不會過曝刺眼）。

### 4.3 Frontend ↔ Core 邊界介面（5 個函式）

- `gb_load_rom(gb: GameBoy&, path: const u8[:]) -> bool`
- `gb_set_key(gb: GameBoy&, key: JoypadKey, pressed: bool)`
- `gb_run_frame(gb: GameBoy&)`
- `gb_present_framebuffer(gb: const GameBoy&) -> const u32[:]`（直接是 `160×144` RGBA8888）
- `gb_drain_audio(gb: GameBoy&, out: f32[:]) -> u32`

---

## 5. Timing 架構（GBC 雙速時鐘域設計）

這是 GBC 模擬器最核心的設計：**CPU/Timer 會隨雙倍速變快 2 倍，但 PPU 與 APU 永遠維持恆定的 4.194304 MHz 物理時鐘！**

### 5.1 雙時鐘域對照表

| 硬體子系統 | Normal Speed (`KEY1.bit7 = 0`) | Double Speed (`KEY1.bit7 = 1`) | 所屬時鐘域 |
| :--- | :--- | :--- | :--- |
| **CPU (LR35902)** | `4,194,304 Hz` (`70,224 T/frame`) | **`8,388,608 Hz` (`140,448 T/frame`)** | CPU Clock (`cpu_t`) |
| **Timer (`DIV` / `TIMA`)** | `4,194,304 Hz` | **`8,388,608 Hz`（2× 快）** | CPU Clock (`cpu_t`) |
| **OAM DMA (`0xFF46`)** | 160 M-cycles (`~152.6 µs`) | 160 CPU M-cycles（`~76.3 µs`，2× 快） | CPU Clock (`cpu_t`) |
| **PPU (Dots / Scanlines)** | `4,194,304 Hz` (`70,224 dots/frame`) | **`4,194,304 Hz`（恆定 `59.7275 FPS`）** | Base Clock (`base_t`) |
| **APU (聲音合成與 512Hz FS)** | `4,194,304 Hz` / `44,100 Hz` 採樣 | **`4,194,304 Hz`（音高與節奏恆定）** | Base Clock (`base_t`) |
| **GDMA / HDMA (每 16B 區塊)** | 阻塞 CPU `32 cpu_t` (8 M-cycles) | 阻塞 CPU **`64 cpu_t` (16 CPU M-cycles)** | Base Clock（恆定 `32 base_t`/塊） |

### 5.2 精確換算公式（零誤差整數比）

因為 Game Boy 每條 CPU 指令消耗的 `cpu_cycles` 永遠是 **4 的倍數**（1 M-cycle = 4 T-cycles）：

```text
Normal Speed (double_speed == false):
    base_cycles = cpu_cycles          // 1 CPU M-cycle (4T) = 4 PPU dots

Double Speed (double_speed == true):
    base_cycles = cpu_cycles / 2      // 1 CPU M-cycle (4T) = 2 PPU dots
```

> **零小數誤差**：由於 `cpu_cycles` 必為 4 的倍數，`cpu_cycles / 2` 永遠是整數（偶數），完全不需要浮點數或餘數累積器！

### 5.3 主時序推進流程圖

```mermaid
sequenceDiagram
    participant Host as Host Main Loop (59.7275 FPS)
    participant GB as GameBoy::run_frame
    participant CPU as CPU (4.19MHz / 8.38MHz)
    participant TMR as Timer (CPU Clock)
    participant PPU as PPU (恆定 4.19MHz)
    participant HDMA as CGB HDMA
    participant APU as APU (恆定 4.19MHz)

    Host->>Host: 1. 收集鍵盤事件 -> gb_set_key()
    Host->>GB: 2. 呼叫 gb_run_frame()
    loop 直到 ppu.frame_ready 升緣 (恆定 70,224 base_t)
        GB->>CPU: cpu_step() -> 回傳 cpu_cycles (含 GDMA 阻塞週期)
        Note over GB: 計算 base_cycles = double_speed ? (cpu_cycles / 2) : cpu_cycles

        loop 執行 cpu_cycles 次 (CPU 時鐘域)
            GB->>TMR: timer_tick() (DIV+1, 負緣偵測, 4T 溢位延遲)
            GB->>GB: Joypad 中斷延遲倒數
        end

        loop 執行 base_cycles 次 (恆定 4.19MHz 時鐘域)
            GB->>PPU: ppu_tick() (+1 dot, 狀態機切換, LY==144 快照 present_buffer)
            GB->>APU: apu_tick() (512Hz FS + 4 聲道 + 44100Hz 整數採樣)
            opt 剛進入 HBlank 且 hdma.active 且 !CPU.Halted
                GB->>HDMA: 搬移 16 bytes -> VRAM[vbk]，追加 32 base_t (64 cpu_t @2x) 阻塞
            end
        end
    end
    GB-->>Host: 返回 (一整幀已完成)
    Host->>Host: 3. 讀取 gb_drain_audio() 送入音訊串流
    Host->>Host: 4. 讀取 gb_present_framebuffer() (RGBA8888) 上傳 Texture 繪製
    Host->>Host: 5. Frame Pacing: next_frame += 16743us (sleep + spin)
```

### 5.4 各子系統關鍵時序規範

1. **CPU 與 `STOP` 速度切換**
   - 中斷服務固定 `20 cpu_t`；HALT 每次 `4 cpu_t`；`EI` 延遲 1 指令生效；支援 HALT bug。
   - 執行 `STOP`（`0x10`）時，若 `cgb_mode && cpu.speed_switch_armed`：
     - 反轉 `cpu.double_speed`、清除 `speed_switch_armed`、歸零 `timer.div = 0`，並可消耗約 `8200` 切換週期（不進入永久停機）。
2. **PPU 掃描線狀態機（恆定每行 456 dots，每幀 70,224 dots）**
   - `LY 0..143`：
     - `dots 1..=80` → **Mode 2 (OAM Search)**：每 2 dots 掃描 1 筆 OAM，最多收 10 個可見 Sprite；dot 80 依 `cgb_mode`/`opri` 排序。
     - `dots 81..=252` → **Mode 3 (Pixel Transfer)**：dot 252 渲染該掃描線到 `framebuffer`（`u32` RGBA8888）。
     - `dots 253..=456` → **Mode 0 (HBlank)**：剛進入 Mode 0 時拉高 `entered_hblank`（供 HDMA 搬 16 bytes）；dot 456 時 `LY += 1`，達 `LY == 144` 進入 VBlank、觸發 `IF Bit 0`、快照 `framebuffer -> present_buffer`、置 `frame_ready = true`。
   - `LY 144..153` → **Mode 1 (VBlank)**：每行 456 dots，`LY == 154` 時歸零 `LY` 與 Window 狀態回 Mode 2。
   - **STAT 中斷**：4 條件 OR 後僅於**上升緣（`false -> true`）**觸發 `IF Bit 1`。
3. **Timer（CPU 時鐘域）**
   - `div` 每 `cpu_t` 遞增 1；監聽 TAC 對應位元（Bit 9/3/5/7）的 **`1 -> 0` 負緣**（含寫 `DIV`/`TAC` 觸發）；`TIMA` 溢位延遲 **4 `cpu_t`** 重載 `TMA` 並拉高 `IF Bit 2`。
4. **APU（恆定 4.194304 MHz Base 時鐘域）**
   - 每 `8192 base_t`（512Hz）推進 Frame Sequencer（Length: 0/2/4/6、Sweep: 2/6、Envelope: 7）。
   - 純整數採樣累積器：`sample_counter += 44100`，`>= 4194304` 時減去 `4194304` 輸出單聲道（或立體聲）樣本進 Ring Buffer。
5. **Host Frame Pacing**
   - 累加目標時間點 `next_frame += 16,743 µs`（59.7275 FPS），剩餘 > 2ms 先 sleep，最後 2ms 自旋補齊；落後時以 `while next_frame + 16743us <= now` 對齊，避免暴衝。
6. **未來升級 M-cycle 精確度預留**
   - 因所有存取集中於 `bus_read` / `bus_write`，後續若要對齊極端時序測試，可直接在 `bus_read`/`bus_write` 內部改以 1 M-cycle（`4 cpu_t` / `2 or 4 base_t`）即時推進子系統，不須重寫指令表。

---

## 6. 怎樣才知道各模組已正確串連？（GBC 分級驗證清單）

每實作完一個階段就跑對應驗證，不把 bug 留到最後才找：

### Level 1：匯流排與 GBC 硬體接線單元測試（寫完 MMU / HDMA / Timer / Joypad 立刻跑）
寫一個 `verify_wiring()` 測試函式，斷言以下 **10 條連線**全部通過：
- [ ] **WRAM 8-Bank 與 Echo RAM**：設 `SVBK = 0` → `0xD000` 映射到 Bank 1；設 `SVBK = 3` 寫 `0xD100 = 0x5A`，切 `SVBK = 4` 讀 `0xD100 != 0x5A`，切回 `SVBK = 3` 讀 `0xD100 == 0x5A` 且 Echo `0xF100 == 0x5A`。
- [ ] **VRAM 2-Bank (`VBK`)**：`VBK = 0` 寫 `0x8000 = 0x11`、`VBK = 1` 寫 `0x8000 = 0x22`，切回 `VBK = 0` 讀回 `0x11`，確認兩組 Bank 獨立不互蓋。
- [ ] **CRAM 自動遞增 (`BCPS/BCPD`, `OCPS/OCPD`)**：寫 `BCPS = 0x80`（Index 0 + Auto-Inc），連寫 2 bytes 到 `BCPD` → `BCPS` 自動變成 `0x82` 且 `bg_cram[0..2]` 正確寫入。
- [ ] **GDMA 搬移 (`0xFF51..0xFF55`)**：在 WRAM `0xC000` 放 32 bytes，設來源 `0xC000`、目的 `0x8000`、`VBK = 1`、寫 `HDMA5 = 0x01`（2 塊 = 32 bytes, Bit7=0）→ `vram[Bank1][0..32]` 一致且讀 `HDMA5 == 0xFF`。
- [ ] **HDMA HBlank 搬移**：設定 `HDMA5 = 0x81`（Bit7=1, 2 塊），推進 PPU 經過 1 次 HBlank → 只搬 16 bytes 且 `HDMA5` 剩餘減 1；再經過 1 次 HBlank → 搬完第 2 塊且 `HDMA5 == 0xFF`。
- [ ] **KEY1 雙倍速切換**：寫 `KEY1 = 0x01`，執行 `STOP` → `KEY1` 讀回 `0xFE`（Bit 7=1, Bit 0=0），且 `timer.div == 0`；再跑 `400 cpu_t` → `timer` 進 `400`、`ppu.dots` 只進 `200`。
- [ ] **MBC5 Bank 0 與大容積切換**：寫 `0x2000 = 0x00`、`0x3000 = 0x00` → `0x4000..0x7FFF` 確實讀到 ROM Bank 0（不同於 MBC1 的強制轉 Bank 1）。
- [ ] **Interrupt 單一真相 + Timer 負緣 + Joypad Active-Low**：確認 `IF | 0xE0`、寫 `DIV` 觸發 TIMA、按下按鍵 4T 後拉高 `IF Bit 4`。
- [ ] **OAM DMA + Mode 2/3 鎖定**：確認 `0xFF46` 搬移 160 bytes；Mode 3 時 CPU 讀 VRAM/CRAM 回 `0xFF`，PPU 內部仍可讀。
- [ ] **Serial 輸出**：寫 `SB` + `SC=0x81` 正確累積字元到 `serial_output` 並拉高 `IF Bit 3`。

### Level 2：核心無頭測試（寫完 CPU + Opcodes，不需 UI）
以 `--headless` 透過 Serial 驗證：
- [ ] **Blargg `cpu_instrs`（01 ~ 11 全過）** → 證明所有 CPU 指令、旗標、中斷、Timer、MBC 串通。
- [ ] **`instr_timing.gb` & `mem_timing_1.gb` 全過** → 證明指令週期與記憶體時序正確。

### Level 3：CGB 彩色 PPU 與前端串連測試（寫完 PPU + `frontend/video.goose`）
- [ ] **前端獨立測試**：用假資料填入 `160×144` RGBA8888 彩色漸層/移動格紋 → 確認 `gfx` 視窗正常整數倍縮放、像素銳利、鍵盤事件正常。
- [ ] **`dmg-acid2.gb` 通過** → 證明 DMG 相容模式（BG/Window/Sprite/翻轉/X 座標優先級）完全正確。
- [ ] **`cgb-acid2.gb` 通過（最關鍵的 GBC 驗收！）** → 一張圖即可同時驗證 **CRAM 8 組 BG/OBJ 調色盤、VRAM Bank 1 屬性（H/V 翻轉、Tile Bank 選擇、BG Priority）、CGB OAM 索引優先級、`LCDC.bit0` Master Priority** 全部正確串連！
- [ ] **實機 CGB 遊戲驗收**：
  - *Tetris*（DMG 相容）
  - *Wario Land 3*（CGB Only + MBC5 + 外部 RAM 存檔）
  - *The Legend of Zelda: Oracle of Ages / Seasons*（MBC5 + 大量 CGB 調色盤與 HDMA 動畫）
  - *Pokémon Crystal / Gold*（MBC3 + 雙倍速 + HDMA + 存檔）

### Level 4：音訊串連測試（寫完 APU + `frontend/audio_out.goose`）
- [ ] **`cgb_sound` / `dmg_sound`（01 ~ 12）** 驗證各聲道暫存器與長度/掃頻/包絡線。
- [ ] **雙倍速音高驗收**：進入會開啟 Double Speed 的 CGB 遊戲，確認背景音樂**不會變成 2 倍快或高八度**（直接證明 CPU 時鐘域與 APU Base 時鐘域成功分離！）。

---

### 附錄：GBC 專屬常見「串錯線」症狀快速診斷表

| 症狀 | 最可能出錯的連線 / 邏輯 |
| :--- | :--- |
| 遊戲顯示「This game can only be played on a Game Boy Color」 | `cart.cgb_flag` 未啟用 `cgb_mode`，或 CPU 初始暫存器 `A` 不是 `0x11` |
| 畫面全黑或顏色完全亂掉（但形狀對） | `BCPS/BCPD` 自動遞增（Bit 7）沒做、RGB555 紅藍高低位接反，或忘了初始化 CRAM |
| 角色/背景出現錯亂的磚塊（Tile 亂碼） | PPU 沒讀 VRAM Bank 1 Attribute 的 **Bit 3（Tile VRAM Bank）**，全部都從 Bank 0 抓 Tile |
| 角色被背景蓋住不見，或該藏在背景後面的精靈跑出來 | CGB 模式誤用了 DMG 的 `LCDC.bit0` 行為（關掉整個 BG），或忘了處理 BG Attribute Bit 7 優先級 |
| 精靈重疊順序在 `cgb-acid2` 錯掉 | CGB 模式誤用了 DMG 的「X 座標優先」排序，應改為只依 OAM Index 排序（除非 `OPRI.bit0 == 1`） |
| 進入遊戲後畫面定格、動畫不更新或捲動花屏 | **HDMA (`0xFF55`)** 沒在每個 HBlank 搬移 16 bytes，或 GDMA 寫完沒將 `HDMA5` 設為 `0xFF` |
| 遊戲一進標題或過場就死當 | `STOP` 指令未處理 `KEY1` 雙倍速切換，直接讓 CPU 永久停機；或 MBC5 把 Bank 0 錯誤改成 Bank 1 |
| 畫面速度突然變 2 倍快、音樂變高音花栗鼠 | Double Speed 模式下沒有把 `base_cycles = cpu_cycles / 2`，讓 PPU/APU 跟著 CPU 一起加速 |
