// Ported from vscode/src/vs/base/common/keybindings.ts (MIT)
package base

import "core:slice"
import "core:strings"

// Binary encoding: ---- CSAW KKKK KKKK, with C = ctrlCmd, S = shift, A = alt, W = winCtrl, K = key code. The upper 16 bits
// hold the second chord.
@(private = "file")
KEY_CODE_MASK :: 0xFF

// nil if `keybinding` is 0. The chords are owned by the caller, see keybinding_destroy.
decode_keybinding :: proc(keybinding: u32, os: Operating_System, allocator := context.allocator) -> Maybe(Keybinding) {
	if keybinding == 0 do return nil
	first, second := keybinding & 0xFFFF, keybinding >> 16
	if second != 0 do return decode_keybinding_chords({first, second}, os, allocator)
	return decode_keybinding_chords({first}, os, allocator)
}

// One entry for each chord; there must be at least one.
decode_keybinding_chords :: proc(keybinding: []u32, os: Operating_System, allocator := context.allocator) -> Keybinding {
	assert(len(keybinding) > 0, "Illegal argument: chords")
	chords := make([]Chord, len(keybinding), allocator)
	for k, i in keybinding do chords[i] = create_simple_keybinding(k, os)
	return {chords}
}

create_simple_keybinding :: proc(keybinding: u32, os: Operating_System) -> Key_Code_Chord {
	ctrl_cmd := keybinding & KEY_MOD_CTRL_CMD != 0
	win_ctrl := keybinding & KEY_MOD_WIN_CTRL != 0
	is_mac := os == .Macintosh
	return {
		{
			ctrl_key = win_ctrl if is_mac else ctrl_cmd,
			shift_key = keybinding & KEY_MOD_SHIFT != 0,
			alt_key = keybinding & KEY_MOD_ALT != 0,
			meta_key = ctrl_cmd if is_mac else win_ctrl,
		},
		Key_Code(keybinding & KEY_CODE_MASK),
	}
}

Modifiers :: struct {
	ctrl_key, shift_key, alt_key, meta_key: bool,
}

// A chord is a combination of keys pressed simultaneously. This one uses the `keyCode` field of keyboard events. Compare
// chords with `==`.
Key_Code_Chord :: struct {
	using modifiers: Modifiers,
	key_code:        Key_Code,
}

// This one uses the `code` field of keyboard events.
Scan_Code_Chord :: struct {
	using modifiers: Modifiers,
	scan_code:       Scan_Code,
}

Chord :: union #no_nil {
	Key_Code_Chord,
	Scan_Code_Chord,
}

key_code_chord_is_modifier_key :: proc(c: Key_Code_Chord) -> bool {
	return c.key_code == .Unknown || is_modifier_key(c.key_code)
}

key_code_chord_to_keybinding :: proc(c: Key_Code_Chord, allocator := context.allocator) -> Keybinding {
	return {slice.clone([]Chord{c}, allocator)}
}

// Does this keybinding refer to the key code of a modifier and it also has the modifier flag?
chord_is_duplicate_modifier_case :: proc(chord: Chord) -> bool {
	switch c in chord {
	case Key_Code_Chord:
		return c.ctrl_key && c.key_code == .Ctrl || c.shift_key && c.key_code == .Shift ||
			c.alt_key && c.key_code == .Alt || c.meta_key && c.key_code == .Meta
	case Scan_Code_Chord:
		return c.ctrl_key && (c.scan_code == .Control_Left || c.scan_code == .Control_Right) ||
			c.shift_key && (c.scan_code == .Shift_Left || c.scan_code == .Shift_Right) ||
			c.alt_key && (c.scan_code == .Alt_Left || c.scan_code == .Alt_Right) ||
			c.meta_key && (c.scan_code == .Meta_Left || c.scan_code == .Meta_Right)
	}
	return false
}

@(private = "file")
write_hash_code :: proc(out: ^strings.Builder, chord: Chord) {
	kind: byte
	modifiers: Modifiers
	code: int
	switch c in chord {
	case Key_Code_Chord: kind, modifiers, code = 'K', c.modifiers, int(c.key_code)
	case Scan_Code_Chord: kind, modifiers, code = 'S', c.modifiers, int(c.scan_code)
	}
	strings.write_byte(out, kind)
	for flag in ([4]bool{modifiers.ctrl_key, modifiers.shift_key, modifiers.alt_key, modifiers.meta_key}) {
		strings.write_byte(out, '1' if flag else '0')
	}
	strings.write_int(out, code)
}

chord_get_hash_code :: proc(chord: Chord, allocator := context.allocator) -> string {
	out := strings.builder_make(allocator)
	write_hash_code(&out, chord)
	return strings.to_string(out)
}

// A sequence of one or more chords.
Keybinding :: struct {
	chords: []Chord,
}

keybinding_destroy :: proc(k: Keybinding, allocator := context.allocator) {
	delete(k.chords, allocator)
}

keybinding_equals :: proc(a, b: Keybinding) -> bool {
	return slice.equal(a.chords, b.chords)
}

keybinding_get_hash_code :: proc(k: Keybinding, allocator := context.allocator) -> string {
	out := strings.builder_make(allocator)
	for chord, i in k.chords {
		if i > 0 do strings.write_byte(&out, ';')
		write_hash_code(&out, chord)
	}
	return strings.to_string(out)
}

Resolved_Chord :: struct {
	using modifiers: Modifiers,
	key_label:       Maybe(string),
	key_aria_label:  Maybe(string),
}

Single_Modifier_Chord :: enum u8 {
	Ctrl,
	Shift,
	Alt,
	Meta,
}

// A resolved keybinding. Consists of one or multiple chords. Results are owned by the caller, except for the strings inside
// of resolved chords, which are borrowed from the keybinding.
Resolved_Keybinding :: struct {
	data:                               rawptr,
	// for displaying in the UI
	get_label:                          proc(data: rawptr, allocator := context.allocator) -> Maybe(string),
	// for screen readers
	get_aria_label:                     proc(data: rawptr, allocator := context.allocator) -> Maybe(string),
	get_user_settings_label:            proc(data: rawptr, allocator := context.allocator) -> Maybe(string),
	// Is the user settings label reflecting the label?
	is_wysiwyg:                         proc(data: rawptr) -> bool,
	has_multiple_chords:                proc(data: rawptr) -> bool,
	get_chords:                         proc(data: rawptr, allocator := context.allocator) -> []Resolved_Chord,
	// The chords as strings useful for dispatching; nil for modifier only chords. "D" with shift gives "shift+D".
	get_dispatch_chords:                proc(data: rawptr, allocator := context.allocator) -> []Maybe(string),
	// nil for chords that contain more than one modifier or a regular key.
	get_single_modifier_dispatch_chords: proc(data: rawptr, allocator := context.allocator) -> []Maybe(Single_Modifier_Chord),
	destroy:                            proc(data: rawptr),
}
