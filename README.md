# Goose-GameBoy Color (GBC / DMG)

一個使用 **[Goose](https://github.com/aardappel/goose)** 系統程式語言實作的 **Game Boy Color（CGB，同時向下相容 DMG）模擬器**。

本專案從原本的 `Rust_GameBoy`（DMG 版）重新設計並升級至完整 GBC 架構，充分發揮 Goose **無 Heap、無 GC、無 `unsafe` 裸指標** 的平坦記憶體模型與原生 C 編譯效能。

> 詳細系統架構、核心 `struct`、匯流排串連規則與雙速 Timing 設計請見 [ARCHITECTURE.md](./ARCHITECTURE.md)。

---

## 硬體與功能支援

- **CPU（Sharp LR35902）**
  - 完整 512 條指令（256 Unprefixed + 256 `0xCB` 前綴），純數值解碼、**M-cycle 精確步進**
  - 中斷派發、EI 延遲 1 指令生效、HALT bug、CGB `KEY1` + `STOP` **雙倍速切換（4.19 MHz ↔ 8.38 MHz）**
- **記憶體與卡帶（MMU / Cart）**
  - CGB 擴充 **16KB VRAM（2 Banks, `VBK`）** 與 **32KB WRAM（8 Banks, `SVBK` + Echo RAM）**
  - OAM DMA（`0xFF46`）與 CGB **VRAM GDMA / HBlank HDMA（`0xFF51`–`0xFF55`）**
  - 支援 **ROM Only / MBC1 / MBC2 / MBC3（含 RTC）/ MBC5**
  - 電池備份外部 RAM 自動存讀檔（`<rom>.sav`）
- **圖形處理器（CGB / DMG PPU）**
  - 恆定 `4.194304 MHz`（`456 dots/line`、`70,224 dots/frame`、`59.7275 FPS`）雙緩衝輸出
  - 完整支援 CGB 8 組 BG / 8 組 OBJ RGB555 彩色調色盤（`BCPS/BCPD`、`OCPS/OCPD`）、VRAM Bank 1 Tile 屬性（翻轉／Tile Bank／BG Priority）、CGB `LCDC.bit0` Master Priority 與 `OPRI`
  - 內建 **GBC LCD 色彩校正** 與 **DMG 經典綠螢幕** 即時切換
  - 使用 Goose 內建 `gfx`（SDL3 GPU）進行 `160×144` Nearest-Neighbor 整數倍置中渲染
- **音訊處理器（APU）**
  - 完整 4 聲道（Pulse 1 含 Sweep、Pulse 2、Wave + 16B Wave RAM、Noise 15/7-bit LFSR）
  - 由 **DIV-APU 負緣（512 Hz）** 驅動的 Frame Sequencer 與額外長度計時
  - 無漂移整數採樣（`44,100 Hz` 立體聲 + 高通去直流濾波），透過 `winmm` 連續串流輸出
- **輸入**
  - 支援鍵盤與遊戲手把（Gamepad 0）

---

## 測試成績

以下結果皆以 `goose build main.goose -o gb.exe` 編譯後實測通過（0 錯誤、0 警告）：

### 內建硬體接線驗證（Level 1）
| 測試項目 | 結果 | 內容 |
| :--- | :---: | :--- |
| `--test-wiring` | ✅ **10 / 10** | WRAM 8-Bank、VRAM 2-Bank、CRAM 自動遞增、GDMA/HDMA、KEY1 雙倍速雙時鐘域、MBC5 Bank 0、Timer 負緣/4T 重載、Joypad、OAM DMA & Mode 3 鎖定、Serial |

### Blargg 測試 ROM 套件
| 測試套件 | 結果 | 備註 |
| :--- | :---: | :--- |
| `cpu_instrs` (01–11 合併版) | ✅ **11 / 11 Passed** | 涵蓋全指令集、中斷、MBC1 切頁 |
| `instr_timing` | ✅ **Passed** | 指令週期與 Timer 同步 |
| `mem_timing` (01–03) | ✅ **3 / 3 Passed** | 記憶體讀寫時序 |
| `mem_timing-2` (01–03) | ✅ **3 / 3 Passed** | M-cycle 精確記憶體存取時序 |
| `halt_bug` | ✅ **Passed** | 9 組 IE/IF 組合全數通過 |
| `interrupt_time` | ✅ **Passed** | 單倍速 (`00`) 與 CGB 雙倍速 (`01`) 皆精準 13 M-cycles (`0D`) |
| `cgb_sound` (01–12) | ✅ **12 / 12 Passed** | CGB APU 暫存器、長度、掃頻、DIV-APU 同步、Wave RAM |
| `dmg_sound` (01–12) | ✅ **12 / 12 Passed** | DMG APU 全數通過（含 Wave 重觸發行為） |

---

## 環境需求與建置方式

### 需求
- **[Goose](https://github.com/aardappel/goose)**（建議 `v2026.6+`，含內建 `gfx` 套件）
- C 編譯器（Windows 上如 MSVC / GCC，用於 `goose build` 與連結 `frontend/audio_stream.c` + `winmm`）

### 編譯為原生執行檔（推薦，最佳效能）
```powershell
goose build main.goose -o gb.exe
```

### 執行方式
```powershell
# 使用編譯好的執行檔啟動遊戲
.\gb.exe roms\your_game.gbc

# 或直接以 Goose JIT 執行（注意需加上 -- 分隔程式參數）
goose run main.goose -- roms\your_game.gbc
```

### 測試與開發指令
```powershell
# 1. 執行 Level 1 GBC 硬體接線單元測試 (10 項)
.\gb.exe --test-wiring

# 2. 無頭模式 (Headless) 跑 Blargg 測試 ROM（自動偵測 Serial 與 0xA000 RAM 協議）
.\gb.exe --headless roms\cpu_instrs\cpu_instrs.gb --frames 6000
.\gb.exe --headless roms\cgb_sound\cgb_sound.gb --frames 4000

# 3. 執行指定幀數後輸出 PNG 截圖
.\gb.exe roms\halt_bug.gb --frames 200 --screenshot out.png

# 4. 不帶 ROM 參數啟動前端互動色彩測試畫面
.\gb.exe
```

---

## 操作按鍵與熱鍵

| Game Boy 按鍵 | 鍵盤 | 手把 (Slot 0) |
| :--- | :--- | :--- |
| 方向鍵（上／下／左／右） | `↑` `↓` `←` `→` | D-Pad |
| **A** | `Z` | East (`B` / `○`) |
| **B** | `X` | South (`A` / `×`) |
| **Start** | `Enter` 或 `Space` | Start |
| **Select** | `Right Shift` | Back / Select |

| 功能熱鍵 | 鍵盤 |
| :--- | :--- |
| 切換 GBC LCD 色彩校正 | `F1` |
| 切換 DMG 經典綠螢幕 / 灰階 | `F2` |
| 切換靜音 | `F3` |
| 儲存螢幕截圖 (`screenshot.png`) | `F5` |
| 存檔並退出 | `Esc` |

---

## 專案結構

```text
Goose-GameBoy/
├── README.md                 # 專案說明
├── ARCHITECTURE.md           # GBC 系統架構、struct 串連與雙速 Timing 設計文件
├── main.goose                # 程式入口：解析 ROM 路徑、--test-wiring、--headless
├── main.build                # 原生 C 音訊串流建置設定 (winmm)
├── core/                     # 100% Headless GBC/DMG 模擬器核心
│   ├── types.goose           # 共用常數、列舉與像素打包工具
│   ├── cart.goose            # ROM 載入、Header 解析、MBC1/2/3/5 與 .sav 存檔
│   ├── interrupts.goose      # IE/IF 單一真相來源與 Joypad 中斷延遲
│   ├── timer.goose           # 16-bit DIV、TIMA/TMA/TAC 負緣偵測與 4T 溢位重載
│   ├── joypad.goose          # 0xFF00 Active-Low 按鍵矩陣
│   ├── mmu.goose             # 16KB VRAM (VBK)、32KB WRAM (SVBK)、OAM DMA、Serial
│   ├── hdma.goose            # CGB GDMA / HBlank HDMA (0xFF51..0xFF55)
│   ├── ppu.goose             # CGB/DMG 掃描線 PPU、CRAM 調色盤、RGB555 色彩校正
│   ├── apu.goose             # 4 聲道 APU、DIV-APU 512Hz、44100Hz 立體聲 Ring Buffer
│   ├── cpu.goose             # LR35902 暫存器與旗標
│   ├── opcodes.goose         # 全指令 M-cycle 解碼器與 --headless 測試器
│   └── gameboy.goose         # 頂層 GameBoy、統一 Bus 路由、雙速時鐘推進、接線測試
└── frontend/                 # 視訊與音訊前端
    ├── app.goose             # 主迴圈、熱鍵、59.7275 FPS Frame Pacing
    ├── video.goose           # Goose gfx (SDL3 GPU) 160x144 Texture 渲染與輸入
    ├── audio_out.goose       # 音訊串流 Goose 綁定
    └── audio_stream.c        # Windows winmm 44100Hz 立體聲連續串流
```
