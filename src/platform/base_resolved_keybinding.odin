// Ported from vscode/src/vs/platform/keybinding/common/{baseResolvedKeybinding,usLayoutResolvedKeybinding,
// resolvedKeybindingItem}.ts and the NativeResolvedKeybinding class of
// vscode/src/vs/workbench/services/keybinding/common/macLinuxKeyboardMapper.ts (MIT)
package platform

import "base:runtime"
import "core:strings"
import "hc:base"

// The data of every base.Resolved_Keybinding of this package. It belongs to the keyboard mapper, so `destroy` does nothing.
// Exactly one list has chords: scan codes with a real layout, key codes with the US layout.
@(private)
Resolved_Chords :: struct {
	mapper:     ^Keyboard_Mapper, // nil for key codes
	os:         base.Operating_System,
	scan_codes: []base.Scan_Code_Chord,
	key_codes:  []base.Key_Code_Chord,
}

@(private)
resolved_keybinding_of :: proc(chords: ^Resolved_Chords) -> base.Resolved_Keybinding {
	return {
		data = chords,
		get_label = proc(data: rawptr, allocator: runtime.Allocator) -> Maybe(string) {
			c := cast(^Resolved_Chords)data
			if c.mapper != nil do return base.modifier_label_provider_to_label(&base.ui_label_provider, c.os, c.scan_codes, c, scan_label, allocator)
			return base.modifier_label_provider_to_label(&base.ui_label_provider, c.os, c.key_codes, c, us_label, allocator)
		},
		get_aria_label = proc(data: rawptr, allocator: runtime.Allocator) -> Maybe(string) {
			c := cast(^Resolved_Chords)data
			if c.mapper != nil do return base.modifier_label_provider_to_label(&base.aria_label_provider, c.os, c.scan_codes, c, scan_aria_label, allocator)
			return base.modifier_label_provider_to_label(&base.aria_label_provider, c.os, c.key_codes, c, us_aria_label, allocator)
		},
		get_user_settings_label = proc(data: rawptr, allocator: runtime.Allocator) -> Maybe(string) {
			c := cast(^Resolved_Chords)data
			if c.mapper != nil do return base.modifier_label_provider_to_label(&base.user_settings_label_provider, c.os, c.scan_codes, c, scan_user_settings_label, allocator)
			return base.modifier_label_provider_to_label(&base.user_settings_label_provider, c.os, c.key_codes, c, us_user_settings_label, allocator)
		},
		is_wysiwyg = proc(data: rawptr) -> bool {
			c := cast(^Resolved_Chords)data
			for chord in c.scan_codes do if !scan_is_wysiwyg(c, chord) do return false
			return true
		},
		has_multiple_chords = proc(data: rawptr) -> bool {
			c := cast(^Resolved_Chords)data
			return len(c.scan_codes) + len(c.key_codes) > 1
		},
		get_chords = proc(data: rawptr, allocator: runtime.Allocator) -> []base.Resolved_Chord {
			c := cast(^Resolved_Chords)data
			out := make([]base.Resolved_Chord, len(c.scan_codes) + len(c.key_codes), allocator)
			for chord, i in c.scan_codes do out[i] = {chord.modifiers, scan_label(c, chord), scan_aria_label(c, chord)}
			for chord, i in c.key_codes do out[i] = {chord.modifiers, us_label(c, chord), us_aria_label(c, chord)}
			return out
		},
		get_dispatch_chords = proc(data: rawptr, allocator: runtime.Allocator) -> []Maybe(string) {
			c := cast(^Resolved_Chords)data
			out := make([]Maybe(string), len(c.scan_codes) + len(c.key_codes), allocator)
			for chord, i in c.scan_codes do out[i] = keyboard_mapper_dispatch_string(c.mapper, chord, allocator)
			for chord, i in c.key_codes do out[i] = us_layout_dispatch_string(chord, allocator)
			return out
		},
		get_single_modifier_dispatch_chords = proc(data: rawptr, allocator: runtime.Allocator) -> []Maybe(base.Single_Modifier_Chord) {
			c := cast(^Resolved_Chords)data
			out := make([]Maybe(base.Single_Modifier_Chord), len(c.scan_codes) + len(c.key_codes), allocator)
			for chord, i in c.scan_codes do out[i] = scan_single_modifier(chord)
			for chord, i in c.key_codes do out[i] = us_single_modifier(chord)
			return out
		},
		destroy = proc(_: rawptr) {},
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Scan codes

@(private = "file")
scan_label :: proc(data: rawptr, chord: base.Scan_Code_Chord) -> Maybe(string) {
	return keyboard_mapper_ui_label((cast(^Resolved_Chords)data).mapper, chord)
}

@(private = "file")
scan_aria_label :: proc(data: rawptr, chord: base.Scan_Code_Chord) -> Maybe(string) {
	return keyboard_mapper_aria_label((cast(^Resolved_Chords)data).mapper, chord)
}

@(private = "file")
scan_user_settings_label :: proc(data: rawptr, chord: base.Scan_Code_Chord) -> Maybe(string) {
	return keyboard_mapper_user_settings_label((cast(^Resolved_Chords)data).mapper, chord)
}

@(private = "file")
scan_is_wysiwyg :: proc(c: ^Resolved_Chords, chord: base.Scan_Code_Chord) -> bool {
	if base.IMMUTABLE_CODE_TO_KEY_CODE[chord.scan_code] != .Depends_On_Kb_Layout do return true
	a := scan_aria_label(c, chord).? or_else ""
	b := scan_user_settings_label(c, chord).? or_else ""
	return strings.equal_fold(a, b)
}

@(private = "file")
scan_single_modifier :: proc(c: base.Scan_Code_Chord) -> Maybe(base.Single_Modifier_Chord) {
	#partial switch c.scan_code {
	case .Control_Left, .Control_Right: if !c.shift_key && !c.alt_key && !c.meta_key do return .Ctrl
	case .Alt_Left, .Alt_Right: if !c.ctrl_key && !c.shift_key && !c.meta_key do return .Alt
	case .Shift_Left, .Shift_Right: if !c.ctrl_key && !c.alt_key && !c.meta_key do return .Shift
	case .Meta_Left, .Meta_Right: if !c.ctrl_key && !c.shift_key && !c.alt_key do return .Meta
	}
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Key codes: assumes a US standard keyboard layout

@(private = "file")
us_label :: proc(data: rawptr, chord: base.Key_Code_Chord) -> Maybe(string) {
	if base.chord_is_duplicate_modifier_case(chord) do return ""
	if (cast(^Resolved_Chords)data).os == .Macintosh {
		#partial switch chord.key_code {
		case .Left_Arrow: return "←"
		case .Up_Arrow: return "↑"
		case .Right_Arrow: return "→"
		case .Down_Arrow: return "↓"
		}
	}
	return base.key_code_utils_to_string(chord.key_code)
}

@(private = "file")
us_aria_label :: proc(_: rawptr, chord: base.Key_Code_Chord) -> Maybe(string) {
	if base.chord_is_duplicate_modifier_case(chord) do return ""
	return base.key_code_utils_to_string(chord.key_code)
}

@(private = "file")
us_user_settings_label :: proc(_: rawptr, chord: base.Key_Code_Chord) -> Maybe(string) {
	if base.chord_is_duplicate_modifier_case(chord) do return ""
	return strings.to_lower(base.key_code_utils_to_user_settings_us(chord.key_code), context.temp_allocator)
}

@(private)
write_modifiers :: proc(b: ^strings.Builder, m: base.Modifiers) {
	if m.ctrl_key do strings.write_string(b, "ctrl+")
	if m.shift_key do strings.write_string(b, "shift+")
	if m.alt_key do strings.write_string(b, "alt+")
	if m.meta_key do strings.write_string(b, "meta+")
}

// nil for modifier keys. Owned by the caller.
us_layout_dispatch_string :: proc(chord: base.Key_Code_Chord, allocator := context.allocator) -> Maybe(string) {
	if base.key_code_chord_is_modifier_key(chord) do return nil
	b := strings.builder_make(allocator)
	write_modifiers(&b, chord.modifiers)
	strings.write_string(&b, base.key_code_utils_to_string(chord.key_code))
	return strings.to_string(b)
}

@(private = "file")
us_single_modifier :: proc(c: base.Key_Code_Chord) -> Maybe(base.Single_Modifier_Chord) {
	#partial switch c.key_code {
	case .Ctrl: if !c.shift_key && !c.alt_key && !c.meta_key do return .Ctrl
	case .Shift: if !c.ctrl_key && !c.alt_key && !c.meta_key do return .Shift
	case .Alt: if !c.ctrl_key && !c.shift_key && !c.meta_key do return .Alt
	case .Meta: if !c.ctrl_key && !c.shift_key && !c.alt_key do return .Meta
	}
	return nil
}

@(private)
us_layout_key_code_chord :: proc(chord: base.Chord) -> (out: base.Key_Code_Chord, ok: bool) {
	switch c in chord {
	case base.Key_Code_Chord: return c, true
	case base.Scan_Code_Chord:
		key_code := us_layout_scan_code_to_key_code(c.scan_code)
		return {c.modifiers, key_code}, key_code != .Unknown
	}
	return
}

@(private = "file")
us_layout_scan_code_to_key_code :: proc(scan_code: base.Scan_Code) -> base.Key_Code {
	if scan_code < .None || int(scan_code) >= len(base.IMMUTABLE_CODE_TO_KEY_CODE) do return .Unknown
	if immutable := base.IMMUTABLE_CODE_TO_KEY_CODE[scan_code]; immutable != .Depends_On_Kb_Layout do return immutable
	#partial switch scan_code {
	case .Key_A ..= .Key_Z: return base.Key_Code.Key_A + base.Key_Code(scan_code - .Key_A)
	case .Digit1 ..= .Digit9: return base.Key_Code.Digit1 + base.Key_Code(scan_code - .Digit1)
	case .Digit0: return .Digit0
	case .Minus: return .Minus
	case .Equal: return .Equal
	case .Bracket_Left: return .Bracket_Left
	case .Bracket_Right: return .Bracket_Right
	case .Backslash: return .Backslash
	case .Intl_Hash: return .Unknown // missing
	case .Semicolon: return .Semicolon
	case .Quote: return .Quote
	case .Backquote: return .Backquote
	case .Comma: return .Comma
	case .Period: return .Period
	case .Slash: return .Slash
	case .Intl_Backslash: return .Intl_Backslash
	}
	return .Unknown
}

// ---------------------------------------------------------------------------------------------------------------------
// Items of the resolver

// Borrowed from the keybinding service until the keybindings change; the command and the resolved keybinding live as long as
// the service.
Resolved_Keybinding_Item :: struct {
	resolved_keybinding:  Maybe(base.Resolved_Keybinding),
	chords:               []string, // the dispatch strings; none when unbound
	bubble:               bool,
	command:              string,
	command_args:         base.Js_Value,
	when_:                ^Context_Key_Expression,
	is_default:           bool,
	extension_id:         string, // "" when absent
	is_builtin_extension: bool,
	system_wide:          bool,
	repeat:               ^Context_Key_Expression,
	is_user_defined:      bool,
}

@(rodata, private)
SINGLE_MODIFIER_NAMES := [base.Single_Modifier_Chord]string {
	.Ctrl  = "ctrl",
	.Shift = "shift",
	.Alt   = "alt",
	.Meta  = "meta",
}

// Fills `chords`, `bubble`, `command` (which may start with "^") and `is_user_defined` of a new item. The strings of the
// command are shared.
@(private)
resolved_keybinding_item_create :: proc(from: Resolved_Keybinding_Item, allocator := context.allocator) -> ^Resolved_Keybinding_Item {
	item := new_clone(from, allocator)
	item.is_user_defined = !from.is_default
	item.bubble = strings.has_prefix(from.command, "^")
	if item.bubble do item.command = from.command[1:]
	keybinding, ok := from.resolved_keybinding.?
	if !ok do return item

	chords := make([dynamic]string, allocator)
	dispatch := keybinding.get_dispatch_chords(keybinding.data, allocator)
	for chord in dispatch {
		text, dispatchable := chord.?
		if !dispatchable {
			clear(&chords)
			break
		}
		append(&chords, text)
	}
	if len(chords) == 0 {
		// Handle possible single modifier chord keybindings.
		for chord in keybinding.get_single_modifier_dispatch_chords(keybinding.data, allocator) {
			modifier, is_single := chord.?
			if !is_single {
				clear(&chords)
				break
			}
			append(&chords, SINGLE_MODIFIER_NAMES[modifier])
		}
	}
	item.chords = chords[:]
	return item
}
