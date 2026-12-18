// Joypad 硬體暫存器 (0xFF00 P1/JOYP) - 與前端 UI 完全解耦
// Active-Low：位元 0 = 按下 / 選取，位元 1 = 放開 / 未選取

namespace core;

import core.types;
import core.interrupts;

struct Joypad {
    // Bit 0..3: Direction=(Right, Left, Up, Down), Action=(A, B, Select, Start)
    direction_keys: u8 = 0x0F,
    action_keys: u8 = 0x0F,
    // Bit 4 = 選取方向鍵 (0=選取)，Bit 5 = 選取功能鍵 (0=選取)
    select: u8 = 0x30,
}

fn joypad_read(j: const Joypad&) -> u8 {
    var result: u8 = 0xC0 | (j.select & 0x30) | 0x0F;
    if (j.select & 0x10) == 0 {
        result &= (0xF0 | (j.direction_keys & 0x0F));
    }
    if (j.select & 0x20) == 0 {
        result &= (0xF0 | (j.action_keys & 0x0F));
    }
    result
}

fn joypad_write(j: Joypad&, val: u8) {
    j.select = val & 0x30;
}

// 更新單一按鍵狀態；若從放開變按下則排程 Joypad 中斷 (4 T-cycles 延遲)
fn joypad_set_key(j: Joypad&, key: JoypadKey, pressed: bool, ir: Interrupts&) {
    let old_low = joypad_read(j) & 0x0F;

    match key {
        Right  => { if pressed { j.direction_keys &= ~0x01; } else { j.direction_keys |= 0x01; } },
        Left   => { if pressed { j.direction_keys &= ~0x02; } else { j.direction_keys |= 0x02; } },
        Up     => { if pressed { j.direction_keys &= ~0x04; } else { j.direction_keys |= 0x04; } },
        Down   => { if pressed { j.direction_keys &= ~0x08; } else { j.direction_keys |= 0x08; } },
        A      => { if pressed { j.action_keys &= ~0x01; } else { j.action_keys |= 0x01; } },
        B      => { if pressed { j.action_keys &= ~0x02; } else { j.action_keys |= 0x02; } },
        Select => { if pressed { j.action_keys &= ~0x04; } else { j.action_keys |= 0x04; } },
        Start  => { if pressed { j.action_keys &= ~0x08; } else { j.action_keys |= 0x08; } },
    }

    let new_low = joypad_read(j) & 0x0F;
    // 任一輸出腳位由 1 -> 0（下降緣）即觸發 Joypad 中斷
    if (old_low & ~new_low) != 0 {
        irq_schedule_joypad(ir);
    }
}
