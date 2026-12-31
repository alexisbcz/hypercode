// SDL scancodes to DOM KeyboardEvent.code, and .key by the keyboard layout.
#+private
package gfx

import "core:unicode/utf8"
import sdl "vendor:sdl3"

Key_Name :: struct { code, key: string } // key empty: depends on the layout

// Same mapping as Chromium. Scancodes are the usages of USB HID.
@(rodata)
KEYS := #partial #sparse [sdl.Scancode]Key_Name{
	.A = {"KeyA", ""}, .B = {"KeyB", ""}, .C = {"KeyC", ""}, .D = {"KeyD", ""}, .E = {"KeyE", ""}, .F = {"KeyF", ""}, .G = {"KeyG", ""},
	.H = {"KeyH", ""}, .I = {"KeyI", ""}, .J = {"KeyJ", ""}, .K = {"KeyK", ""}, .L = {"KeyL", ""}, .M = {"KeyM", ""}, .N = {"KeyN", ""},
	.O = {"KeyO", ""}, .P = {"KeyP", ""}, .Q = {"KeyQ", ""}, .R = {"KeyR", ""}, .S = {"KeyS", ""}, .T = {"KeyT", ""}, .U = {"KeyU", ""},
	.V = {"KeyV", ""}, .W = {"KeyW", ""}, .X = {"KeyX", ""}, .Y = {"KeyY", ""}, .Z = {"KeyZ", ""},
	._1 = {"Digit1", ""}, ._2 = {"Digit2", ""}, ._3 = {"Digit3", ""}, ._4 = {"Digit4", ""}, ._5 = {"Digit5", ""},
	._6 = {"Digit6", ""}, ._7 = {"Digit7", ""}, ._8 = {"Digit8", ""}, ._9 = {"Digit9", ""}, ._0 = {"Digit0", ""},
	.RETURN = {"Enter", "Enter"}, .ESCAPE = {"Escape", "Escape"}, .BACKSPACE = {"Backspace", "Backspace"}, .TAB = {"Tab", "Tab"},
	.SPACE = {"Space", ""}, .MINUS = {"Minus", ""}, .EQUALS = {"Equal", ""}, .LEFTBRACKET = {"BracketLeft", ""}, .RIGHTBRACKET = {"BracketRight", ""},
	.BACKSLASH = {"Backslash", ""}, .NONUSHASH = {"Backslash", ""}, .SEMICOLON = {"Semicolon", ""}, .APOSTROPHE = {"Quote", ""},
	.GRAVE = {"Backquote", ""}, .COMMA = {"Comma", ""}, .PERIOD = {"Period", ""}, .SLASH = {"Slash", ""}, .NONUSBACKSLASH = {"IntlBackslash", ""},
	.CAPSLOCK = {"CapsLock", "CapsLock"}, .PRINTSCREEN = {"PrintScreen", "PrintScreen"}, .SCROLLLOCK = {"ScrollLock", "ScrollLock"}, .PAUSE = {"Pause", "Pause"},
	.F1 = {"F1", "F1"}, .F2 = {"F2", "F2"}, .F3 = {"F3", "F3"}, .F4 = {"F4", "F4"}, .F5 = {"F5", "F5"}, .F6 = {"F6", "F6"},
	.F7 = {"F7", "F7"}, .F8 = {"F8", "F8"}, .F9 = {"F9", "F9"}, .F10 = {"F10", "F10"}, .F11 = {"F11", "F11"}, .F12 = {"F12", "F12"},
	.F13 = {"F13", "F13"}, .F14 = {"F14", "F14"}, .F15 = {"F15", "F15"}, .F16 = {"F16", "F16"}, .F17 = {"F17", "F17"}, .F18 = {"F18", "F18"},
	.F19 = {"F19", "F19"}, .F20 = {"F20", "F20"}, .F21 = {"F21", "F21"}, .F22 = {"F22", "F22"}, .F23 = {"F23", "F23"}, .F24 = {"F24", "F24"},
	.INSERT = {"Insert", "Insert"}, .HOME = {"Home", "Home"}, .PAGEUP = {"PageUp", "PageUp"}, .DELETE = {"Delete", "Delete"},
	.END = {"End", "End"}, .PAGEDOWN = {"PageDown", "PageDown"}, .RIGHT = {"ArrowRight", "ArrowRight"}, .LEFT = {"ArrowLeft", "ArrowLeft"},
	.DOWN = {"ArrowDown", "ArrowDown"}, .UP = {"ArrowUp", "ArrowUp"}, .NUMLOCKCLEAR = {"NumLock", "NumLock"},
	.KP_DIVIDE = {"NumpadDivide", "/"}, .KP_MULTIPLY = {"NumpadMultiply", "*"}, .KP_MINUS = {"NumpadSubtract", "-"}, .KP_PLUS = {"NumpadAdd", "+"},
	.KP_ENTER = {"NumpadEnter", "Enter"}, .KP_EQUALS = {"NumpadEqual", "="}, .KP_PERIOD = {"NumpadDecimal", ""}, .KP_COMMA = {"NumpadComma", ","},
	.KP_0 = {"Numpad0", ""}, .KP_1 = {"Numpad1", ""}, .KP_2 = {"Numpad2", ""}, .KP_3 = {"Numpad3", ""}, .KP_4 = {"Numpad4", ""},
	.KP_5 = {"Numpad5", ""}, .KP_6 = {"Numpad6", ""}, .KP_7 = {"Numpad7", ""}, .KP_8 = {"Numpad8", ""}, .KP_9 = {"Numpad9", ""},
	.APPLICATION = {"ContextMenu", "ContextMenu"}, .MENU = {"ContextMenu", "ContextMenu"}, .HELP = {"Help", "Help"}, .UNDO = {"Undo", "Undo"}, .CUT = {"Cut", "Cut"},
	.COPY = {"Copy", "Copy"}, .PASTE = {"Paste", "Paste"}, .FIND = {"Find", "Find"}, .MUTE = {"AudioVolumeMute", "AudioVolumeMute"},
	.VOLUMEUP = {"AudioVolumeUp", "AudioVolumeUp"}, .VOLUMEDOWN = {"AudioVolumeDown", "AudioVolumeDown"},
	.INTERNATIONAL1 = {"IntlRo", ""}, .INTERNATIONAL2 = {"KanaMode", "KanaMode"}, .INTERNATIONAL3 = {"IntlYen", ""},
	.INTERNATIONAL4 = {"Convert", "Convert"}, .INTERNATIONAL5 = {"NonConvert", "NonConvert"}, .LANG1 = {"Lang1", "HangulMode"}, .LANG2 = {"Lang2", "HanjaMode"},
	.LCTRL = {"ControlLeft", "Control"}, .LSHIFT = {"ShiftLeft", "Shift"}, .LALT = {"AltLeft", "Alt"}, .LGUI = {"MetaLeft", "Meta"},
	.RCTRL = {"ControlRight", "Control"}, .RSHIFT = {"ShiftRight", "Shift"}, .RALT = {"AltRight", "Alt"}, .RGUI = {"MetaRight", "Meta"},
	.MODE = {"AltRight", "AltGraph"},
	.AC_BACK = {"BrowserBack", "BrowserBack"}, .AC_FORWARD = {"BrowserForward", "BrowserForward"},
}

// What the keys of the number pad do without Num Lock.
@(rodata, private = "file")
PAD := #partial #sparse [sdl.Scancode]string{
	.KP_0 = "Insert", .KP_1 = "End", .KP_2 = "ArrowDown", .KP_3 = "PageDown", .KP_4 = "ArrowLeft", .KP_5 = "Clear", .KP_6 = "ArrowRight",
	.KP_7 = "Home", .KP_8 = "ArrowUp", .KP_9 = "PageUp", .KP_PERIOD = "Delete",
}

modifiers_of :: proc "contextless" (mod: sdl.Keymod) -> (m, left, right: Modifiers) {
	if .LSHIFT in mod do left += {.Shift}
	if .RSHIFT in mod do right += {.Shift}
	if .LCTRL in mod do left += {.Ctrl}
	if .RCTRL in mod do right += {.Ctrl}
	if .LALT in mod do left += {.Alt}
	if .RALT in mod do right += {.Alt}
	if .LGUI in mod do left += {.Meta}
	if .RGUI in mod do right += {.Meta}
	m = left + right
	if .CAPS in mod do m += {.Caps_Lock}
	return
}

modifiers_now :: proc "contextless" () -> Modifiers {
	m, _, _ := modifiers_of(sdl.GetModState())
	return m
}

// ---- Characters of the layout, kept until it changes

@(private = "file")
Char :: struct { bytes: [4]u8, length: u8, known: bool }
@(private = "file")
Level :: enum u8 { Shift, Caps, Third }
@(private = "file")
chars: [256][8]Char

keymap_changed :: proc() { chars = {} }

@(private = "file")
char_of :: proc(code: sdl.Scancode, level: bit_set[Level; u8]) -> ^Char {
	entry := &chars[u32(code) & 255][transmute(u8)level]
	if entry.known do return entry
	entry.known = true
	mod: sdl.Keymod
	if .Shift in level do mod += {.LSHIFT}
	if .Caps in level do mod += {.CAPS}
	if .Third in level do mod += {.MODE}
	key := u32(sdl.GetKeyFromScancode(code, mod, false))
	if key & (sdl.K_SCANCODE_MASK | sdl.K_EXTENDED_MASK) != 0 || key < 0x20 || key == 0x7F do return entry
	bytes, n := utf8.encode_rune(rune(key))
	entry.bytes, entry.length = bytes, u8(n)
	return entry
}

// The strings are borrowed from the table.
key_event_of :: proc(k: ^sdl.KeyboardEvent) -> (e: Key_Event) {
	e.down, e.repeat = k.down, k.repeat
	e.mods, e.left_mods, e.right_mods = modifiers_of(k.mod)
	if u32(k.scancode) >= u32(len(KEYS)) {
		e.key = "Unidentified"
		return
	}
	name := KEYS[k.scancode]
	e.code, e.key = name.code, name.key
	#partial switch k.scancode {
	case .KP_0, .KP_1, .KP_2, .KP_3, .KP_4, .KP_5, .KP_6, .KP_7, .KP_8, .KP_9, .KP_PERIOD:
		@(static, rodata) DIGITS := "1234567890."
		digit := DIGITS[int(k.scancode) - int(sdl.Scancode.KP_1):][:1]
		e.key_unmodified, e.key_shifted = digit, digit
		numbers := (.NUM in k.mod) != (.Shift in e.mods) // Shift reverses Num Lock
		e.key = digit if numbers else PAD[k.scancode]
		return
	case .KP_DIVIDE, .KP_MULTIPLY, .KP_MINUS, .KP_PLUS, .KP_EQUALS, .KP_COMMA:
		e.key_unmodified, e.key_shifted = e.key, e.key
		return
	}
	// The right Alt key chooses the third level in many layouts; its symbol says so
	if k.scancode == .RALT && (.MODE in k.mod || k.key == sdl.K_MODE) do e.key = "AltGraph"
	if e.key != "" do return

	text :: proc(entry: ^Char) -> string { return string(entry.bytes[:entry.length]) }
	level: bit_set[Level; u8]
	if .Shift in e.mods do level += {.Shift}
	if .Caps_Lock in e.mods do level += {.Caps}
	if .MODE in k.mod do level += {.Third}
	e.key = text(char_of(k.scancode, level)) // SDL gives the character of the US layout for a dead key
	e.key_unmodified, e.key_shifted = text(char_of(k.scancode, {})), text(char_of(k.scancode, {.Shift}))
	if e.key == "" do e.key = e.key_unmodified if e.key_unmodified != "" else "Unidentified"
	return
}
