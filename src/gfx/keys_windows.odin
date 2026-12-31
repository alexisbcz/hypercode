// Scan codes and virtual keys to DOM KeyboardEvent.code and .key, for every layout.
//
// `code` comes from the scan code, which names the place of a key. `key` comes from the active layout through ToUnicodeEx, called in a way that
// leaves the state of dead keys alone. AltGr is Ctrl+Alt for Windows; here it is no modifier where it only selects a character.
#+private
package gfx

import "core:strings"
import win "core:sys/windows"

// Scan codes of set 1; the ones with the prefix E0 have EXTENDED added. Same table as in Chromium.
@(private = "file") EXTENDED :: 0x80

@(private = "file", rodata)
CODES := [256]string{
	0x01 = "Escape", 0x02 = "Digit1", 0x03 = "Digit2", 0x04 = "Digit3", 0x05 = "Digit4", 0x06 = "Digit5", 0x07 = "Digit6", 0x08 = "Digit7",
	0x09 = "Digit8", 0x0A = "Digit9", 0x0B = "Digit0", 0x0C = "Minus", 0x0D = "Equal", 0x0E = "Backspace", 0x0F = "Tab",
	0x10 = "KeyQ", 0x11 = "KeyW", 0x12 = "KeyE", 0x13 = "KeyR", 0x14 = "KeyT", 0x15 = "KeyY", 0x16 = "KeyU", 0x17 = "KeyI",
	0x18 = "KeyO", 0x19 = "KeyP", 0x1A = "BracketLeft", 0x1B = "BracketRight", 0x1C = "Enter", 0x1D = "ControlLeft", 0x1E = "KeyA", 0x1F = "KeyS",
	0x20 = "KeyD", 0x21 = "KeyF", 0x22 = "KeyG", 0x23 = "KeyH", 0x24 = "KeyJ", 0x25 = "KeyK", 0x26 = "KeyL", 0x27 = "Semicolon",
	0x28 = "Quote", 0x29 = "Backquote", 0x2A = "ShiftLeft", 0x2B = "Backslash", 0x2C = "KeyZ", 0x2D = "KeyX", 0x2E = "KeyC", 0x2F = "KeyV",
	0x30 = "KeyB", 0x31 = "KeyN", 0x32 = "KeyM", 0x33 = "Comma", 0x34 = "Period", 0x35 = "Slash", 0x36 = "ShiftRight", 0x37 = "NumpadMultiply",
	0x38 = "AltLeft", 0x39 = "Space", 0x3A = "CapsLock", 0x3B = "F1", 0x3C = "F2", 0x3D = "F3", 0x3E = "F4", 0x3F = "F5",
	0x40 = "F6", 0x41 = "F7", 0x42 = "F8", 0x43 = "F9", 0x44 = "F10", 0x45 = "Pause", 0x46 = "ScrollLock", 0x47 = "Numpad7",
	0x48 = "Numpad8", 0x49 = "Numpad9", 0x4A = "NumpadSubtract", 0x4B = "Numpad4", 0x4C = "Numpad5", 0x4D = "Numpad6", 0x4E = "NumpadAdd", 0x4F = "Numpad1",
	0x50 = "Numpad2", 0x51 = "Numpad3", 0x52 = "Numpad0", 0x53 = "NumpadDecimal", 0x54 = "PrintScreen", 0x56 = "IntlBackslash", 0x57 = "F11", 0x58 = "F12",
	0x59 = "NumpadEqual", 0x64 = "F13", 0x65 = "F14", 0x66 = "F15", 0x67 = "F16", 0x68 = "F17", 0x69 = "F18", 0x6A = "F19",
	0x6B = "F20", 0x6C = "F21", 0x6D = "F22", 0x6E = "F23", 0x70 = "KanaMode", 0x71 = "Lang2", 0x72 = "Lang1", 0x73 = "IntlRo",
	0x76 = "F24", 0x79 = "Convert", 0x7B = "NonConvert", 0x7D = "IntlYen", 0x7E = "NumpadComma",

	EXTENDED + 0x10 = "MediaTrackPrevious", EXTENDED + 0x19 = "MediaTrackNext", EXTENDED + 0x1C = "NumpadEnter", EXTENDED + 0x1D = "ControlRight",
	EXTENDED + 0x20 = "AudioVolumeMute", EXTENDED + 0x21 = "LaunchApp2", EXTENDED + 0x22 = "MediaPlayPause", EXTENDED + 0x24 = "MediaStop",
	EXTENDED + 0x2E = "AudioVolumeDown", EXTENDED + 0x30 = "AudioVolumeUp", EXTENDED + 0x32 = "BrowserHome", EXTENDED + 0x35 = "NumpadDivide",
	EXTENDED + 0x37 = "PrintScreen", EXTENDED + 0x38 = "AltRight", EXTENDED + 0x45 = "NumLock", EXTENDED + 0x46 = "Pause", EXTENDED + 0x47 = "Home",
	EXTENDED + 0x48 = "ArrowUp", EXTENDED + 0x49 = "PageUp", EXTENDED + 0x4B = "ArrowLeft", EXTENDED + 0x4D = "ArrowRight", EXTENDED + 0x4F = "End",
	EXTENDED + 0x50 = "ArrowDown", EXTENDED + 0x51 = "PageDown", EXTENDED + 0x52 = "Insert", EXTENDED + 0x53 = "Delete", EXTENDED + 0x5B = "MetaLeft",
	EXTENDED + 0x5C = "MetaRight", EXTENDED + 0x5D = "ContextMenu", EXTENDED + 0x5E = "Power", EXTENDED + 0x5F = "Sleep", EXTENDED + 0x63 = "WakeUp",
	EXTENDED + 0x65 = "BrowserSearch", EXTENDED + 0x66 = "BrowserFavorites", EXTENDED + 0x67 = "BrowserRefresh", EXTENDED + 0x68 = "BrowserStop",
	EXTENDED + 0x69 = "BrowserForward", EXTENDED + 0x6A = "BrowserBack", EXTENDED + 0x6B = "LaunchApp1", EXTENDED + 0x6C = "LaunchMail", EXTENDED + 0x6D = "MediaSelect",
}

// Keys whose name does not depend on the layout, by virtual key.
@(private = "file", rodata)
NAMES := [256]string{
	0x03 = "Cancel", 0x08 = "Backspace", 0x09 = "Tab", 0x0C = "Clear", 0x0D = "Enter", 0x10 = "Shift", 0x11 = "Control", 0x12 = "Alt", 0x13 = "Pause",
	0x14 = "CapsLock", 0x15 = "KanaMode", 0x17 = "JunjaMode", 0x18 = "FinalMode", 0x19 = "KanjiMode", 0x1B = "Escape", 0x1C = "Convert", 0x1D = "NonConvert",
	0x1E = "Accept", 0x1F = "ModeChange", 0x21 = "PageUp", 0x22 = "PageDown", 0x23 = "End", 0x24 = "Home", 0x25 = "ArrowLeft", 0x26 = "ArrowUp",
	0x27 = "ArrowRight", 0x28 = "ArrowDown", 0x29 = "Select", 0x2A = "Print", 0x2B = "Execute", 0x2C = "PrintScreen", 0x2D = "Insert", 0x2E = "Delete",
	0x2F = "Help", 0x5B = "Meta", 0x5C = "Meta", 0x5D = "ContextMenu", 0x5F = "Standby",
	0x70 = "F1", 0x71 = "F2", 0x72 = "F3", 0x73 = "F4", 0x74 = "F5", 0x75 = "F6", 0x76 = "F7", 0x77 = "F8", 0x78 = "F9", 0x79 = "F10", 0x7A = "F11", 0x7B = "F12",
	0x7C = "F13", 0x7D = "F14", 0x7E = "F15", 0x7F = "F16", 0x80 = "F17", 0x81 = "F18", 0x82 = "F19", 0x83 = "F20", 0x84 = "F21", 0x85 = "F22", 0x86 = "F23", 0x87 = "F24",
	0x90 = "NumLock", 0x91 = "ScrollLock", 0xA0 = "Shift", 0xA1 = "Shift", 0xA2 = "Control", 0xA3 = "Control", 0xA4 = "Alt", 0xA5 = "Alt",
	0xA6 = "BrowserBack", 0xA7 = "BrowserForward", 0xA8 = "BrowserRefresh", 0xA9 = "BrowserStop", 0xAA = "BrowserSearch", 0xAB = "BrowserFavorites", 0xAC = "BrowserHome",
	0xAD = "AudioVolumeMute", 0xAE = "AudioVolumeDown", 0xAF = "AudioVolumeUp", 0xB0 = "MediaTrackNext", 0xB1 = "MediaTrackPrevious", 0xB2 = "MediaStop",
	0xB3 = "MediaPlayPause", 0xB4 = "LaunchMail", 0xB5 = "LaunchMediaPlayer", 0xB6 = "LaunchApplication1", 0xB7 = "LaunchApplication2",
	0xF6 = "Attn", 0xF7 = "CrSel", 0xF8 = "ExSel", 0xF9 = "EraseEof", 0xFA = "Play", 0xFB = "ZoomToggle", 0xFE = "Clear",
}

VK_PROCESSKEY :: 0xE5
VK_PACKET :: 0xE7

// ---- The active layout

@(private = "file")
Level :: enum { Shift, Caps, Alt_Gr }
@(private = "file")
Levels :: bit_set[Level]

@(private = "file")
layout: struct { handle: rawptr, has_alt_gr: bool }

// The character of a key; for a dead key its accent. The text is temp, empty if there is none.
@(private = "file")
layout_text :: proc(key, scan: u32, levels: Levels) -> (out: string, dead: bool) {
	state: [256]u8
	DOWN :: 0x80
	if .Shift in levels do state[win.VK_SHIFT], state[win.VK_LSHIFT] = DOWN, DOWN
	if .Caps in levels do state[win.VK_CAPITAL] = 1
	if .Alt_Gr in levels {
		state[win.VK_CONTROL], state[win.VK_LCONTROL] = DOWN, DOWN
		state[win.VK_MENU], state[win.VK_RMENU] = DOWN, DOWN
	}
	// The digits of the numeric keypad have keys of their own while NumLock is on
	KEEP_STATE :: 4 // Windows 10 1607
	units: [8]u16
	n := ToUnicodeEx(key, scan, &state[0], &units[0], len(units), KEEP_STATE, layout.handle)
	if n == 0 do return "", false
	count := 1 if n < 0 else min(int(n), len(units))
	if units[0] < 0x20 || units[0] == 0x7F do return "", false
	return utf8_of(units[:count]), n < 0
}

keys_layout_changed :: proc() {
	layout.handle = GetKeyboardLayout(0)
	layout.has_alt_gr = false
	for key in u32(0x30) ..= 0xE2 {
		if NAMES[key] != "" || (key >= 0x60 && key <= 0x6F) do continue
		scan := MapVirtualKeyExW(key, 0, layout.handle)
		if scan == 0 do continue
		if out, _ := layout_text(key, scan, {.Alt_Gr}); out != "" {
			layout.has_alt_gr = true
			return
		}
	}
}

// ---- Modifiers

@(private = "file")
is_down :: proc "contextless" (key: i32) -> bool { return win.GetKeyState(key) < 0 }

// As of the message that is being handled, not of this moment. `fake_control`: the left Ctrl is only a part of AltGr.
modifier_sides :: proc(fake_control := false) -> (left, right: Modifiers) {
	if is_down(win.VK_LSHIFT) do left += {.Shift}
	if is_down(win.VK_RSHIFT) do right += {.Shift}
	if is_down(win.VK_LCONTROL) && !fake_control do left += {.Ctrl}
	if is_down(win.VK_RCONTROL) do right += {.Ctrl}
	if is_down(win.VK_LMENU) do left += {.Alt}
	if is_down(win.VK_RMENU) do right += {.Alt}
	if is_down(win.VK_LWIN) do left += {.Meta}
	if is_down(win.VK_RWIN) do right += {.Meta}
	if is_down(win.VK_SHIFT) && .Shift not_in (left | right) do left += {.Shift} // from programs that send keys without a side
	if is_down(win.VK_CONTROL) && !fake_control && .Ctrl not_in (left | right) do left += {.Ctrl}
	if is_down(win.VK_MENU) && .Alt not_in (left | right) do left += {.Alt}
	return
}

modifiers_now :: proc(fake_control := false) -> Modifiers {
	left, right := modifier_sides(fake_control)
	m := left | right
	if win.GetKeyState(win.VK_CAPITAL) & 1 != 0 do m += {.Caps_Lock}
	return m
}

// ---- Events

scan_of :: proc(key: u32, lparam: win.LPARAM) -> (scan: u32, extended: bool) {
	bits := u32(lparam)
	scan, extended = bits >> 16 & 0xFF, bits & (1 << 24) != 0
	if scan == 0 { // sent by a program
		VSC_WITH_PREFIX :: 4
		full := MapVirtualKeyExW(key, VSC_WITH_PREFIX, layout.handle)
		scan, extended = full & 0xFF, full >> 8 == 0xE0 || full >> 8 == 0xE1
	}
	return
}

code_of :: proc(key: u32, lparam: win.LPARAM) -> string {
	scan, extended := scan_of(key, lparam)
	return CODES[scan & 0x7F | (EXTENDED if extended else 0)]
}

// Everything about a key-down or key-up message. The strings are static or temp.
key_event_of :: proc(key: u32, lparam: win.LPARAM, down, fake_control: bool) -> (e: Key_Event) {
	if GetKeyboardLayout(0) != layout.handle do keys_layout_changed() // without the focus nobody tells
	e.down = down
	e.repeat = down && u32(lparam) & (1 << 30) != 0
	e.code = code_of(key, lparam)
	e.left_mods, e.right_mods = modifier_sides(fake_control)
	e.mods = modifiers_now(fake_control)
	name := NAMES[key & 0xFF]
	if name != "" {
		e.key = name
		if key == win.VK_MENU && e.code == "AltRight" && layout.has_alt_gr {
			// AltGr itself is none of the four modifiers
			e.key = "AltGraph"
			e.right_mods -= {.Alt}
			e.mods = e.left_mods | e.right_mods | (e.mods & {.Caps_Lock})
		}
		return
	}
	scan, _ := scan_of(key, lparam)
	e.key_unmodified, _ = layout_text(key, scan, {})
	e.key_shifted, _ = layout_text(key, scan, {.Shift})

	levels: Levels
	if .Shift in e.mods do levels += {.Shift}
	if .Caps_Lock in e.mods do levels += {.Caps}
	dead: bool
	if layout.has_alt_gr && is_down(win.VK_RMENU) {
		e.key, dead = layout_text(key, scan, levels + {.Alt_Gr})
		if e.key != "" {
			// It types a character: AltGr is used up
			e.right_mods -= {.Alt}
			e.mods = e.left_mods | e.right_mods | (e.mods & {.Caps_Lock})
		}
	}
	if e.key == "" do e.key, dead = layout_text(key, scan, levels)
	if dead do e.key = "Dead"
	else if e.key == "" do e.key = "Unidentified"
	return
}

// "Ctrl+Shift+P" for the right side of a native menu.
shortcut_label :: proc(key: string, mods: Modifiers) -> string {
	if key == "" do return ""
	b := strings.builder_make(context.temp_allocator)
	if .Ctrl in mods do strings.write_string(&b, "Ctrl+")
	if .Shift in mods do strings.write_string(&b, "Shift+")
	if .Alt in mods do strings.write_string(&b, "Alt+")
	if .Meta in mods do strings.write_string(&b, "Win+")
	switch key {
	case "ArrowUp":    strings.write_string(&b, "Up")
	case "ArrowDown":  strings.write_string(&b, "Down")
	case "ArrowLeft":  strings.write_string(&b, "Left")
	case "ArrowRight": strings.write_string(&b, "Right")
	case " ":          strings.write_string(&b, "Space")
	case:              strings.write_string(&b, strings.to_upper(key, context.temp_allocator) if len(key) == 1 else key)
	}
	return strings.to_string(b)
}
