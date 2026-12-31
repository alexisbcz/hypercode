// Ported from vscode/src/vs/base/browser/keyboardEvent.ts (MIT)
package base_ui

import "core:strings"
import "hc:base"
import "hc:dom"

@(private = "file")
CTRL_KEY_MOD :: base.KEY_MOD_WIN_CTRL when base.IS_MACINTOSH else base.KEY_MOD_CTRL_CMD
@(private = "file")
META_KEY_MOD :: base.KEY_MOD_CTRL_CMD when base.IS_MACINTOSH else base.KEY_MOD_WIN_CTRL

// The key of a character in the US layout, without Shift.
@(private = "file")
character_key :: proc(c: u8) -> base.Key_Code {
	switch c {
	case 'a' ..= 'z': return base.Key_Code(int(base.Key_Code.Key_A) + int(c - 'a'))
	case 'A' ..= 'Z': return base.Key_Code(int(base.Key_Code.Key_A) + int(c - 'A'))
	case '0' ..= '9': return base.Key_Code(int(base.Key_Code.Digit0) + int(c - '0'))
	case ';': return .Semicolon
	case '=': return .Equal
	case ',': return .Comma
	case '-': return .Minus
	case '.': return .Period
	case '/': return .Slash
	case '`': return .Backquote
	case '[': return .Bracket_Left
	case '\\': return .Backslash
	case ']': return .Bracket_Right
	case '\'': return .Quote
	}
	return .Unknown
}

// What Chromium's `keyCode` gives: the character typed without modifiers, otherwise the place of the key.
@(private = "file")
extract_key_code :: proc(e: ^dom.Event) -> base.Key_Code {
	numpad := strings.has_prefix(e.code, "Numpad")
	if !numpad && len(e.key_unmodified) == 1 {
		if code := character_key(e.key_unmodified[0]); code != .Unknown do return code
	}
	scan := base.scan_code_utils_to_enum(e.code)
	if scan != .None {
		if code := base.IMMUTABLE_CODE_TO_KEY_CODE[scan]; code != .Depends_On_Kb_Layout do return code
	}
	switch {
	case len(e.code) == 4 && strings.has_prefix(e.code, "Key"): return character_key(e.code[3])
	case len(e.code) == 6 && strings.has_prefix(e.code, "Digit"): return character_key(e.code[5])
	}
	switch e.code {
	case "Semicolon": return .Semicolon
	case "Equal": return .Equal
	case "Comma": return .Comma
	case "Minus": return .Minus
	case "Period": return .Period
	case "Slash": return .Slash
	case "Backquote": return .Backquote
	case "BracketLeft": return .Bracket_Left
	case "Backslash", "IntlHash": return .Backslash
	case "BracketRight": return .Bracket_Right
	case "Quote": return .Quote
	case "IntlBackslash": return .Intl_Backslash
	}
	return .Unknown
}

// IKeyboardEvent and StandardKeyboardEvent. A plain value; `browser_event` and `code` are borrowed for the duration of the callback.
Standard_Keyboard_Event :: struct {
	browser_event:                          ^dom.Event,
	target:                                 ^dom.Element,
	ctrl_key, shift_key, alt_key, meta_key: bool,
	alt_graph_key:                          bool,
	key_code:                               base.Key_Code,
	code:                                   string,
	keybinding:                             u32, // modifiers and key; compare with standard_keyboard_event_equals
}

standard_keyboard_event :: proc(e: ^dom.Event) -> Standard_Keyboard_Event {
	r := Standard_Keyboard_Event {
		browser_event = e,
		target        = e.target,
		alt_graph_key = e.key == "AltGraph",
		// X11 keycode 113 is Right Alt on XFree86 keyboards but Left Arrow on evdev (#24783).
		code          = "AltRight" if base.IS_LINUX && e.code == "ArrowLeft" && e.key == "AltGraph" else e.code,
		// The IME owns every keystroke of a composition.
		key_code      = .KEY_IN_COMPOSITION if e.is_composing else extract_key_code(e),
	}
	r.ctrl_key = e.ctrl_key || r.key_code == .Ctrl
	r.alt_key = e.alt_key || r.key_code == .Alt
	r.shift_key = e.shift_key || r.key_code == .Shift
	r.meta_key = e.meta_key || r.key_code == .Meta
	if r.ctrl_key do r.keybinding |= CTRL_KEY_MOD
	if r.alt_key do r.keybinding |= base.KEY_MOD_ALT
	if r.shift_key do r.keybinding |= base.KEY_MOD_SHIFT
	if r.meta_key do r.keybinding |= META_KEY_MOD
	if !base.is_modifier_key(r.key_code) do r.keybinding |= u32(r.key_code)
	return r
}

standard_keyboard_event_prevent_default :: proc(e: ^Standard_Keyboard_Event) {
	if e.browser_event != nil do dom.prevent_default(e.browser_event)
}
standard_keyboard_event_stop_propagation :: proc(e: ^Standard_Keyboard_Event) {
	if e.browser_event != nil do dom.stop_propagation(e.browser_event)
}

// `keybinding` is a key code with KEY_MOD_* flags: standard_keyboard_event_equals(&e, u32(base.Key_Code.Enter)).
standard_keyboard_event_equals :: proc(e: ^Standard_Keyboard_Event, keybinding: u32) -> bool {
	return e.keybinding == keybinding
}

standard_keyboard_event_to_key_code_chord :: proc(e: ^Standard_Keyboard_Event) -> base.Key_Code_Chord {
	return {
		modifiers = {ctrl_key = e.ctrl_key, shift_key = e.shift_key, alt_key = e.alt_key, meta_key = e.meta_key},
		key_code = .Unknown if base.is_modifier_key(e.key_code) else e.key_code,
	}
}

has_modifier_keys :: proc(ctrl_key, shift_key, alt_key, meta_key: bool) -> bool {
	return ctrl_key || shift_key || alt_key || meta_key
}
