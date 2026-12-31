// Virtual key codes to DOM KeyboardEvent.code and .key.
#+private
package gfx

import "core:strings"
import "core:unicode/utf16"
import "core:unicode/utf8"

foreign import Carbon "system:Carbon.framework"
@(private = "file", default_calling_convention = "c")
foreign Carbon {
	kTISPropertyUnicodeKeyLayoutData, kTISNotifySelectedKeyboardInputSourceChanged: id
	TISCopyCurrentKeyboardLayoutInputSource :: proc() -> rawptr ---
	TISCopyCurrentASCIICapableKeyboardLayoutInputSource :: proc() -> rawptr ---
	TISGetInputSourceProperty :: proc(source: rawptr, key: id) -> rawptr ---
	LMGetKbdType :: proc() -> u8 ---
	UCKeyTranslate :: proc(
		layout: rawptr, key_code, action: u16, modifiers, keyboard_type, options: u32, dead_key_state: ^u32,
		max_length: uint, length: ^uint, out: [^]u16,
	) -> i32 ---
}

FLAG_CAPS :: uint(1 << 16)
FLAG_SHIFT :: uint(1 << 17)
FLAG_CTRL :: uint(1 << 18)
FLAG_ALT :: uint(1 << 19)
FLAG_META :: uint(1 << 20)
FLAG_FN :: uint(1 << 23)

Key_Name :: struct { code, key: string } // key empty: depends on the layout

// Same mapping as Chromium. ISO keyboards report the key left of "1" as IntlBackslash, which editors already account for.
@(rodata)
KEYS := [128]Key_Name{
	0x00 = {"KeyA", ""}, 0x01 = {"KeyS", ""}, 0x02 = {"KeyD", ""}, 0x03 = {"KeyF", ""}, 0x04 = {"KeyH", ""}, 0x05 = {"KeyG", ""},
	0x06 = {"KeyZ", ""}, 0x07 = {"KeyX", ""}, 0x08 = {"KeyC", ""}, 0x09 = {"KeyV", ""}, 0x0A = {"IntlBackslash", ""}, 0x0B = {"KeyB", ""},
	0x0C = {"KeyQ", ""}, 0x0D = {"KeyW", ""}, 0x0E = {"KeyE", ""}, 0x0F = {"KeyR", ""}, 0x10 = {"KeyY", ""}, 0x11 = {"KeyT", ""},
	0x12 = {"Digit1", ""}, 0x13 = {"Digit2", ""}, 0x14 = {"Digit3", ""}, 0x15 = {"Digit4", ""}, 0x16 = {"Digit6", ""}, 0x17 = {"Digit5", ""},
	0x18 = {"Equal", ""}, 0x19 = {"Digit9", ""}, 0x1A = {"Digit7", ""}, 0x1B = {"Minus", ""}, 0x1C = {"Digit8", ""}, 0x1D = {"Digit0", ""},
	0x1E = {"BracketRight", ""}, 0x1F = {"KeyO", ""}, 0x20 = {"KeyU", ""}, 0x21 = {"BracketLeft", ""}, 0x22 = {"KeyI", ""}, 0x23 = {"KeyP", ""},
	0x24 = {"Enter", "Enter"}, 0x25 = {"KeyL", ""}, 0x26 = {"KeyJ", ""}, 0x27 = {"Quote", ""}, 0x28 = {"KeyK", ""}, 0x29 = {"Semicolon", ""},
	0x2A = {"Backslash", ""}, 0x2B = {"Comma", ""}, 0x2C = {"Slash", ""}, 0x2D = {"KeyN", ""}, 0x2E = {"KeyM", ""}, 0x2F = {"Period", ""},
	0x30 = {"Tab", "Tab"}, 0x31 = {"Space", ""}, 0x32 = {"Backquote", ""}, 0x33 = {"Backspace", "Backspace"}, 0x34 = {"NumpadEnter", "Enter"},
	0x35 = {"Escape", "Escape"}, 0x36 = {"MetaRight", "Meta"}, 0x37 = {"MetaLeft", "Meta"}, 0x38 = {"ShiftLeft", "Shift"},
	0x39 = {"CapsLock", "CapsLock"}, 0x3A = {"AltLeft", "Alt"}, 0x3B = {"ControlLeft", "Control"}, 0x3C = {"ShiftRight", "Shift"},
	0x3D = {"AltRight", "Alt"}, 0x3E = {"ControlRight", "Control"}, 0x3F = {"Fn", "Fn"}, 0x40 = {"F17", "F17"}, 0x41 = {"NumpadDecimal", ""},
	0x43 = {"NumpadMultiply", ""}, 0x45 = {"NumpadAdd", ""}, 0x47 = {"NumLock", "Clear"}, 0x48 = {"AudioVolumeUp", "AudioVolumeUp"},
	0x49 = {"AudioVolumeDown", "AudioVolumeDown"}, 0x4A = {"AudioVolumeMute", "AudioVolumeMute"}, 0x4B = {"NumpadDivide", ""},
	0x4C = {"NumpadEnter", "Enter"}, 0x4E = {"NumpadSubtract", ""}, 0x4F = {"F18", "F18"}, 0x50 = {"F19", "F19"}, 0x51 = {"NumpadEqual", ""},
	0x52 = {"Numpad0", ""}, 0x53 = {"Numpad1", ""}, 0x54 = {"Numpad2", ""}, 0x55 = {"Numpad3", ""}, 0x56 = {"Numpad4", ""}, 0x57 = {"Numpad5", ""},
	0x58 = {"Numpad6", ""}, 0x59 = {"Numpad7", ""}, 0x5A = {"F20", "F20"}, 0x5B = {"Numpad8", ""}, 0x5C = {"Numpad9", ""}, 0x5D = {"IntlYen", ""},
	0x5E = {"IntlRo", ""}, 0x5F = {"NumpadComma", ""}, 0x60 = {"F5", "F5"}, 0x61 = {"F6", "F6"}, 0x62 = {"F7", "F7"}, 0x63 = {"F3", "F3"},
	0x64 = {"F8", "F8"}, 0x65 = {"F9", "F9"}, 0x66 = {"Lang2", "Eisu"}, 0x67 = {"F11", "F11"}, 0x68 = {"Lang1", "KanjiMode"}, 0x69 = {"F13", "F13"},
	0x6A = {"F16", "F16"}, 0x6B = {"F14", "F14"}, 0x6D = {"F10", "F10"}, 0x6E = {"ContextMenu", "ContextMenu"}, 0x6F = {"F12", "F12"},
	0x71 = {"F15", "F15"}, 0x72 = {"Insert", "Help"}, 0x73 = {"Home", "Home"}, 0x74 = {"PageUp", "PageUp"}, 0x75 = {"Delete", "Delete"},
	0x76 = {"F4", "F4"}, 0x77 = {"End", "End"}, 0x78 = {"F2", "F2"}, 0x79 = {"PageDown", "PageDown"}, 0x7A = {"F1", "F1"},
	0x7B = {"ArrowLeft", "ArrowLeft"}, 0x7C = {"ArrowRight", "ArrowRight"}, 0x7D = {"ArrowDown", "ArrowDown"}, 0x7E = {"ArrowUp", "ArrowUp"},
}

modifiers_of :: proc "contextless" (flags: uint) -> (m: Modifiers) {
	if flags & FLAG_SHIFT != 0 do m += {.Shift}
	if flags & FLAG_CTRL != 0 do m += {.Ctrl}
	if flags & FLAG_ALT != 0 do m += {.Alt}
	if flags & FLAG_META != 0 do m += {.Meta}
	if flags & FLAG_CAPS != 0 do m += {.Caps_Lock}
	return
}

// What the layout produces for a key event under the given modifiers; empty for dead keys.
@(private = "file")
layout_text :: proc(event: id, flags: uint) -> string {
	return string_from_ns(send(id, event, "charactersByApplyingModifiers:", flags))
}

// Only for key-down and key-up events. The result is borrowed (static or temp).
key_names :: proc(event: id) -> (code, key: string) {
	index := send(u16, event, "keyCode")
	if index < len(KEYS) {
		code, key = KEYS[index].code, KEYS[index].key
		if key != "" do return
	}
	flags := send(uint, event, "modifierFlags")
	// DOM: the character with Shift, Option and Caps Lock applied, but not Control.
	relevant := flags & (FLAG_SHIFT | FLAG_ALT | FLAG_CAPS)
	key = layout_text(event, relevant)
	if flags & FLAG_META != 0 {
		// Layouts such as "Dvorak - QWERTY ⌘" switch while Command is held.
		plain := layout_text(event, 0)
		with_command := layout_text(event, FLAG_META)
		if with_command != "" && with_command[0] >= 0x20 && !strings.equal_fold(plain, with_command) {
			key = strings.to_upper(with_command, context.temp_allocator) if flags & FLAG_SHIFT != 0 else with_command
		}
	}
	if key == "" do return code, "Dead"
	r, _ := utf8.decode_rune(key)
	if r < 0x20 || r == 0x7F || (r >= 0xF700 && r <= 0xF7FF) {
		key = layout_text(event, 0)
		r, _ = utf8.decode_rune(key)
		if key == "" || r < 0x20 || r == 0x7F || (r >= 0xF700 && r <= 0xF7FF) do key = "Unidentified"
	}
	return
}

// ---- Unmodified and shifted characters of every key, cached until the input source or the keyboard type changes

@(private = "file")
Layout_Text :: struct { bytes: [16]u8, length: int }
@(private = "file")
layout: struct {
	valid:         bool,
	keyboard_type: u8, // ANSI, ISO and JIS keyboards differ within one layout
	keys:          [128][2]Layout_Text, // plain, with Shift
}

layout_observe :: proc(observer: id) {
	center := send(id, class("NSDistributedNotificationCenter"), "defaultCenter")
	send(
		nil, center, "addObserver:selector:name:object:", observer, selector("hcLayoutChanged:"),
		kTISNotifySelectedKeyboardInputSourceChanged, id(nil),
	)
}

layout_changed :: proc "c" (self: id, _: SEL, notification: id) { layout.valid = false }

@(private = "file")
layout_refresh :: proc(keyboard_type: u8) {
	layout.valid, layout.keyboard_type = true, keyboard_type
	layout.keys = {}
	source := TISCopyCurrentKeyboardLayoutInputSource()
	defer if source != nil do CFRelease(source)
	data := TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) if source != nil else nil
	ascii: rawptr
	defer if ascii != nil do CFRelease(ascii)
	if data == nil { // a layout without Unicode data
		ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()
		if ascii != nil do data = TISGetInputSourceProperty(ascii, kTISPropertyUnicodeKeyLayoutData)
	}
	if data == nil do return
	table := CFDataGetBytePtr(data)
	KEY_DOWN, SHIFT, NO_DEAD_KEYS :: u16(0), u32(2), u32(1) // SHIFT is shiftKey >> 8
	for &levels, code in layout.keys {
		if KEYS[code].code == "" || KEYS[code].key != "" do continue // unknown, or types nothing
		for &text, level in levels {
			dead: u32
			units: [4]u16
			length: uint
			status := UCKeyTranslate(table, u16(code), KEY_DOWN, SHIFT * u32(level), u32(keyboard_type), NO_DEAD_KEYS, &dead, len(units), &length, &units[0])
			if status != 0 || length == 0 || units[0] < 0x20 || units[0] == 0x7F do continue
			text.length = utf16.decode_to_utf8(text.bytes[:], units[:min(length, len(units))])
		}
	}
}

// Everything about a key-down or key-up event. The strings are static or temp.
key_event_of :: proc(event: id, down: bool) -> (e: Key_Event) {
	e.down = down
	e.repeat = down && send(bool, event, "isARepeat")
	e.code, e.key = key_names(event)
	flags := send(uint, event, "modifierFlags")
	e.mods = modifiers_of(flags)
	e.left_mods, e.right_mods = modifier_sides(flags)
	keyboard_type := LMGetKbdType()
	if !layout.valid || layout.keyboard_type != keyboard_type do layout_refresh(keyboard_type)
	if index := send(u16, event, "keyCode"); index < len(KEYS) {
		// Copied, because a nested event loop inside the callback may refresh the cache.
		levels := &layout.keys[index]
		e.key_unmodified = strings.clone(string(levels[0].bytes[:levels[0].length]), context.temp_allocator)
		e.key_shifted = strings.clone(string(levels[1].bytes[:levels[1].length]), context.temp_allocator)
	}
	return
}

modifier_sides :: proc "contextless" (flags: uint) -> (left, right: Modifiers) {
	Side :: struct { modifier: Modifier, general, left, right: uint }
	sides := [4]Side{ // NX_DEVICE... masks of IOLLEvent.h
		{.Shift, FLAG_SHIFT, 0x02, 0x04}, {.Ctrl, FLAG_CTRL, 0x01, 0x2000},
		{.Alt, FLAG_ALT, 0x20, 0x40}, {.Meta, FLAG_META, 0x08, 0x10},
	}
	for s in sides {
		if flags & s.general == 0 do continue
		if flags & s.right != 0 do right += {s.modifier}
		if flags & s.left != 0 || flags & s.right == 0 do left += {s.modifier}
	}
	return
}

// Whether the modifier key with this code is down, from the flags of a flagsChanged event.
modifier_is_down :: proc "contextless" (key_code: u16, flags: uint) -> (down, known: bool) {
	side :: proc "contextless" (flags, own, other, general: uint) -> bool {
		if flags & (own | other) == 0 do return flags & general != 0 // synthetic events carry no left/right bits
		return flags & own != 0
	}
	switch key_code { // left/right bits are the NX_DEVICE... masks of IOLLEvent.h
	case 0x38: return side(flags, 0x02, 0x04, FLAG_SHIFT), true
	case 0x3C: return side(flags, 0x04, 0x02, FLAG_SHIFT), true
	case 0x3B: return side(flags, 0x01, 0x2000, FLAG_CTRL), true
	case 0x3E: return side(flags, 0x2000, 0x01, FLAG_CTRL), true
	case 0x3A: return side(flags, 0x20, 0x40, FLAG_ALT), true
	case 0x3D: return side(flags, 0x40, 0x20, FLAG_ALT), true
	case 0x37: return side(flags, 0x08, 0x10, FLAG_META), true
	case 0x36: return side(flags, 0x10, 0x08, FLAG_META), true
	case 0x39: return flags & FLAG_CAPS != 0, true
	case 0x3F: return flags & FLAG_FN != 0, true
	}
	return false, false
}

// DOM key name to an NSMenuItem key equivalent.
key_equivalent :: proc(key: string) -> string {
	switch key {
	case "": return ""
	case "Enter": return "\r"
	case "Tab": return "\t"
	case "Escape": return "\e"
	case "Backspace": return "\b"
	case "Space": return " "
	case "Delete": return "\uF728"
	case "ArrowUp": return "\uF700"
	case "ArrowDown": return "\uF701"
	case "ArrowLeft": return "\uF702"
	case "ArrowRight": return "\uF703"
	case "Insert", "Help": return "\uF746"
	case "Home": return "\uF729"
	case "End": return "\uF72B"
	case "PageUp": return "\uF72C"
	case "PageDown": return "\uF72D"
	}
	if key[0] == 'F' && len(key) > 1 && len(key) <= 3 {
		n := 0
		for c in key[1:] do n = n * 10 + int(c - '0') if c >= '0' && c <= '9' else -1000
		if n >= 1 && n <= 35 {
			bytes, size := utf8.encode_rune(rune(0xF703 + n))
			return strings.clone(string(bytes[:size]), context.temp_allocator)
		}
	}
	return strings.to_lower(key, context.temp_allocator) // Shift goes into the modifier mask
}
