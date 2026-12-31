// Ported from vscode/src/vs/editor/common/inputMode.ts (MIT)
package editor_common

import "hc:base"

Input_Mode :: enum u8 {
	Insert,
	Overtype,
}

// One mode for all editors.
input_mode_on_did_change: base.Emitter(Input_Mode)

@(private = "file")
current: Input_Mode

input_mode_get :: proc() -> Input_Mode {return current}

input_mode_set :: proc(mode: Input_Mode) {
	current = mode
	base.fire(&input_mode_on_did_change, mode)
}
