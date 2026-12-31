// Ported from vscode/src/vs/workbench/services/keybinding/common/{macLinuxKeyboardMapper,fallbackKeyboardMapper}.ts and
// vscode/src/vs/platform/keyboardLayout/common/{keyboardMapper,keyboardLayout}.ts (MIT)
package platform

import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:unicode/utf8"
import "hc:base"

@(private = "file")
SCAN_CODES :: int(base.Scan_Code.MAX_VALUE)
@(private = "file")
KEY_CODES :: 256

// The characters that a key types, as UTF-16 units; 0 for nothing. AltGr is Option on macOS.
Key_Mapping :: struct {
	value:             u16,
	with_shift:        u16,
	with_alt_gr:       u16,
	with_shift_alt_gr: u16,
	present:           bool, // the layout knows the key
}

// Indexed by scan code.
Keyboard_Mapping :: [base.Scan_Code.MAX_VALUE]Key_Mapping

Keyboard_Layout :: struct {
	id:             string, // e.g. "com.apple.keylayout.US"; owned
	localized_name: string, // owned
	is_us_standard: bool,
	mapping:        Keyboard_Mapping,
}

keyboard_layout_destroy :: proc(l: ^Keyboard_Layout) {
	delete(l.id, heap())
	delete(l.localized_name, heap())
	l^ = {}
}

// Turns key events and keybindings into resolved keybindings for one keyboard layout, or, as fallback, for the US layout by key
// code. Resolved keybindings are cached and live as long as the mapper.
@(private)
Keyboard_Mapper :: struct {
	fallback:                bool,
	layout:                  Keyboard_Layout,
	map_alt_gr_to_ctrl_alt:  bool,
	os:                      base.Operating_System,
	arena:                   virtual.Arena,
	by_hash:                 base.Js_Map(string, []base.Resolved_Keybinding), // by the hash of the keybinding
	interned:                base.Js_Map(string, base.Resolved_Keybinding), // by the hash of the resolved chords
	// A combination is code << 3 | alt << 2 | shift << 1 | ctrl. The preferred one comes first.
	scan_code_to_key_code:   [][dynamic]u16,
	key_code_to_scan_code:   [][dynamic]u16,
	scan_code_to_label:      [base.Scan_Code.MAX_VALUE]Maybe(string),
	scan_code_to_dispatch:   [base.Scan_Code.MAX_VALUE]string, // "" when the key cannot dispatch
}

@(private = "file")
CTRL :: u16(1)
@(private = "file")
SHIFT :: u16(2)
@(private = "file")
ALT :: u16(4)

@(private = "file")
Key :: struct {
	key_code: base.Key_Code,
	shift:    bool,
}

@(private = "file")
depends_on_layout :: proc(scan_code: base.Scan_Code) -> bool {
	return base.IMMUTABLE_CODE_TO_KEY_CODE[scan_code] == .Depends_On_Kb_Layout
}

// Takes over the layout. With `fallback` it is only used for debugging.
@(private)
keyboard_mapper_create :: proc(layout: Keyboard_Layout, fallback, map_alt_gr_to_ctrl_alt: bool, os := base.OS) -> ^Keyboard_Mapper {
	m := new(Keyboard_Mapper, heap())
	m.layout = layout
	m.fallback = fallback
	m.map_alt_gr_to_ctrl_alt = map_alt_gr_to_ctrl_alt
	m.os = os
	err := virtual.arena_init_growing(&m.arena)
	assert(err == nil, "out of memory")
	allocator := virtual.arena_allocator(&m.arena)
	base.js_map_init(&m.by_hash, heap())
	base.js_map_init(&m.interned, heap())
	if fallback do return m

	m.scan_code_to_key_code = make([][dynamic]u16, SCAN_CODES << 3, allocator)
	m.key_code_to_scan_code = make([][dynamic]u16, KEY_CODES << 3, allocator)
	for &list in m.scan_code_to_key_code do list.allocator = allocator
	for &list in m.key_code_to_scan_code do list.allocator = allocator

	// Immutable mappings
	for i in 0 ..< SCAN_CODES {
		scan_code := base.Scan_Code(i)
		if depends_on_layout(scan_code) do continue
		key_code := base.IMMUTABLE_CODE_TO_KEY_CODE[scan_code]
		register_all_combos(m, scan_code, key_code)
		m.scan_code_to_label[i] = base.key_code_utils_to_string(key_code)
		if key_code != .Unknown && !base.is_modifier_key(key_code) do m.scan_code_to_dispatch[i] = fmt.aprintf("[%s]", base.scan_code_utils_to_string(scan_code), allocator = allocator)
	}

	// Try to identify keyboard layouts where characters A-Z are missing and forcibly map them to their scan codes.
	mappings := layout.mapping
	produces_letter: [26]bool
	for &key, i in mappings {
		if !key.present || !depends_on_layout(base.Scan_Code(i)) do continue
		if value := char_code(key.value); value >= 'a' && value <= 'z' do produces_letter[value - 'a'] = true
	}
	for produced, i in produces_letter {
		if produced do continue
		key := &mappings[int(base.Scan_Code.Key_A) + i]
		if key.present do key^ = {value = u16('a' + i), with_shift = u16('A' + i), present = true}
	}

	for &key, i in mappings {
		if !key.present do continue
		scan_code := base.Scan_Code(i)
		if scan_code == .None || !depends_on_layout(scan_code) {
			key.present = false
			continue
		}
		key.value = char_code(key.value)
		key.with_shift = char_code(key.with_shift)
		key.with_alt_gr = char_code(key.with_alt_gr)
		key.with_shift_alt_gr = char_code(key.with_shift_alt_gr)
		m.scan_code_to_dispatch[i] = fmt.aprintf("[%s]", base.scan_code_utils_to_string(scan_code), allocator = allocator)
		if key.value == 0 do continue
		r := rune(key.value)
		if r >= 'a' && r <= 'z' do r -= 'a' - 'A'
		if !utf8.valid_rune(r) do r = utf8.RUNE_ERROR // half of a surrogate pair
		m.scan_code_to_label[i] = fmt.aprintf("%c", r, allocator = allocator)
	}

	// with_shift_alt_gr
	#reverse for key, i in mappings {
		if !key.present || key.with_shift_alt_gr == key.with_alt_gr || key.with_shift_alt_gr == key.with_shift || key.with_shift_alt_gr == key.value do continue
		kb := char_code_to_key(key.with_shift_alt_gr) or_continue
		register_if_unknown(m, base.Scan_Code(i), CTRL | SHIFT | ALT, kb.key_code, SHIFT if kb.shift else 0)
	}
	// with_alt_gr
	#reverse for key, i in mappings {
		if !key.present || key.with_alt_gr == key.with_shift || key.with_alt_gr == key.value do continue
		kb := char_code_to_key(key.with_alt_gr) or_continue
		register_if_unknown(m, base.Scan_Code(i), CTRL | ALT, kb.key_code, SHIFT if kb.shift else 0)
	}
	// with_shift
	#reverse for key, i in mappings {
		if !key.present || key.with_shift == key.value do continue
		kb := char_code_to_key(key.with_shift) or_continue
		for others in ([4]u16{0, ALT, CTRL, CTRL | ALT}) {
			// Shift+ScanCode => KeyCode
			if !kb.shift do register_if_unknown(m, base.Scan_Code(i), SHIFT | others, kb.key_code, others)
			// Shift+ScanCode => Shift+KeyCode
			register_if_unknown(m, base.Scan_Code(i), SHIFT | others, kb.key_code, SHIFT | others)
		}
	}
	// value
	#reverse for key, i in mappings {
		if !key.present do continue
		kb := char_code_to_key(key.value) or_continue
		if kb.shift {
			// ScanCode => Shift+KeyCode
			for others in ([4]u16{0, ALT, CTRL, CTRL | ALT}) do register_if_unknown(m, base.Scan_Code(i), others, kb.key_code, SHIFT | others)
		} else {
			// ScanCode => KeyCode
			for mods in ([8]u16{0, ALT, SHIFT, SHIFT | ALT, CTRL, CTRL | ALT, CTRL | SHIFT, CTRL | SHIFT | ALT}) {
				register_if_unknown(m, base.Scan_Code(i), mods, kb.key_code, mods)
			}
		}
	}
	// Handle all left-over available digits
	for i in 0 ..< 9 do register_all_combos(m, base.Scan_Code(int(base.Scan_Code.Digit1) + i), base.Key_Code(int(base.Key_Code.Digit1) + i))
	register_all_combos(m, .Digit0, .Digit0)

	// Intl_Hash and Intl_Backslash are rare keys, so ensure they don't end up being the preferred...
	move_to_end(m, .Intl_Hash)
	move_to_end(m, .Intl_Backslash)
	return m
}

@(private)
keyboard_mapper_destroy :: proc(m: ^Keyboard_Mapper) {
	base.js_map_destroy(&m.by_hash)
	base.js_map_destroy(&m.interned)
	virtual.arena_destroy(&m.arena)
	keyboard_layout_destroy(&m.layout)
	free(m, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// The scan code to key code table

@(private = "file")
register_all_combos :: proc(m: ^Keyboard_Mapper, scan_code: base.Scan_Code, key_code: base.Key_Code) {
	// ctrl, shift, alt: the last one changes first
	for mods in ([8]u16{0, ALT, SHIFT, SHIFT | ALT, CTRL, CTRL | ALT, CTRL | SHIFT, CTRL | SHIFT | ALT}) {
		register_if_unknown(m, scan_code, mods, key_code, mods)
	}
}

@(private = "file")
register_if_unknown :: proc(m: ^Keyboard_Mapper, scan_code: base.Scan_Code, scan_mods: u16, key_code: base.Key_Code, key_mods: u16) {
	if key_code == .Unknown do return
	scan := u16(scan_code) << 3 | scan_mods
	key := u16(key_code) << 3 | key_mods
	existing := &m.scan_code_to_key_code[scan]
	// Allow a scan code to map to multiple key codes if it is a digit or a letter key code.
	if key_code >= .Digit0 && key_code <= .Digit9 || key_code >= .Key_A && key_code <= .Key_Z {
		for other in existing do if other == key do return
	} else if len(existing) != 0 {
		return
	}
	inject_at(existing, 0, key)
	inject_at(&m.key_code_to_scan_code[key], 0, scan)
}

@(private = "file")
move_to_end :: proc(m: ^Keyboard_Mapper, scan_code: base.Scan_Code) {
	for mods in 0 ..< 8 {
		scan := u16(scan_code) << 3 | u16(mods)
		for key in m.scan_code_to_key_code[scan] {
			scans := &m.key_code_to_scan_code[key]
			for other, i in scans do if other == scan {
				ordered_remove(scans, i)
				append(scans, scan)
				break
			}
		}
	}
}

@(private = "file")
guess_stable_key_code :: proc(m: ^Keyboard_Mapper, scan_code: base.Scan_Code) -> base.Key_Code {
	if scan_code == .Digit0 do return .Digit0
	if scan_code >= .Digit1 && scan_code <= .Digit9 do return base.Key_Code(int(base.Key_Code.Digit1) + int(scan_code) - int(base.Scan_Code.Digit1))
	// Look up the scan code with and without shift and see if the key code is stable.
	plain := m.scan_code_to_key_code[u16(scan_code) << 3]
	shifted := m.scan_code_to_key_code[u16(scan_code) << 3 | SHIFT]
	if len(plain) == 1 && len(shifted) == 1 {
		if plain[0] >> 3 == shifted[0] >> 3 && plain[0] & SHIFT != shifted[0] & SHIFT do return base.Key_Code(plain[0] >> 3)
	}
	return .Depends_On_Kb_Layout
}

// Combining accents as the accents themselves, for dead keys.
@(private = "file")
char_code :: proc(c: u16) -> u16 {
	switch c {
	case 0x0300: return 0x0060 // grave accent
	case 0x0301: return 0x00B4 // acute accent
	case 0x0302: return 0x005E // circumflex
	case 0x0303: return 0x02DC // small tilde
	case 0x0304: return 0x00AF // macron
	case 0x0305: return 0x203E // overline
	case 0x0306: return 0x02D8 // breve
	case 0x0307: return 0x02D9 // dot above
	case 0x0308: return 0x00A8 // diaeresis
	case 0x030A: return 0x02DA // ring above
	case 0x030B: return 0x02DD // double acute accent
	}
	return c
}

// The key of the US layout that types a character.
@(private = "file")
char_code_to_key :: proc(c: u16) -> (key: Key, ok: bool) {
	switch c {
	case 'A' ..= 'Z': return {base.Key_Code(int(base.Key_Code.Key_A) + int(c - 'A')), true}, true
	case 'a' ..= 'z': return {base.Key_Code(int(base.Key_Code.Key_A) + int(c - 'a')), false}, true
	case ';', 0xFF1B: return {.Semicolon, false}, true
	case ':': return {.Semicolon, true}, true
	case '=': return {.Equal, false}, true
	case '+': return {.Equal, true}, true
	case ',', 0xFF0C: return {.Comma, false}, true
	case '<': return {.Comma, true}, true
	case '-': return {.Minus, false}, true
	case '_': return {.Minus, true}, true
	case '.', 0x3002: return {.Period, false}, true
	case '>': return {.Period, true}, true
	case '/': return {.Slash, false}, true
	case '?': return {.Slash, true}, true
	case '`': return {.Backquote, false}, true
	case '~': return {.Backquote, true}, true
	case '[', 0x300C, 0x3010: return {.Bracket_Left, false}, true
	case '{': return {.Bracket_Left, true}, true
	case '\\': return {.Backslash, false}, true
	case '|': return {.Backslash, true}, true
	case ']', 0x300D, 0x3011: return {.Bracket_Right, false}, true
	case '}': return {.Bracket_Right, true}, true
	case '\'': return {.Quote, false}, true
	case '"': return {.Quote, true}, true
	}
	return {}, false
}

// ---------------------------------------------------------------------------------------------------------------------
// Labels

@(private)
keyboard_mapper_ui_label :: proc(m: ^Keyboard_Mapper, chord: base.Scan_Code_Chord) -> Maybe(string) {
	if base.chord_is_duplicate_modifier_case(chord) do return ""
	if m.os == .Macintosh {
		#partial switch chord.scan_code {
		case .Arrow_Left: return "←"
		case .Arrow_Up: return "↑"
		case .Arrow_Right: return "→"
		case .Arrow_Down: return "↓"
		}
	}
	return m.scan_code_to_label[chord.scan_code]
}

@(private)
keyboard_mapper_aria_label :: proc(m: ^Keyboard_Mapper, chord: base.Scan_Code_Chord) -> Maybe(string) {
	if base.chord_is_duplicate_modifier_case(chord) do return ""
	return m.scan_code_to_label[chord.scan_code]
}

@(private)
keyboard_mapper_dispatch_string :: proc(m: ^Keyboard_Mapper, chord: base.Scan_Code_Chord, allocator := context.allocator) -> Maybe(string) {
	code := m.scan_code_to_dispatch[chord.scan_code]
	if code == "" do return nil
	b := strings.builder_make(allocator)
	write_modifiers(&b, chord.modifiers)
	strings.write_string(&b, code)
	return strings.to_string(b)
}

// Scratch memory.
@(private)
keyboard_mapper_user_settings_label :: proc(m: ^Keyboard_Mapper, chord: base.Scan_Code_Chord) -> Maybe(string) {
	if base.chord_is_duplicate_modifier_case(chord) do return ""
	if immutable := base.IMMUTABLE_CODE_TO_KEY_CODE[chord.scan_code]; immutable != .Depends_On_Kb_Layout {
		return strings.to_lower(base.key_code_utils_to_user_settings_us(immutable), context.temp_allocator)
	}
	// Check if this scan code always maps to the same key code and back.
	if stable := guess_stable_key_code(m, chord.scan_code); stable != .Depends_On_Kb_Layout {
		for reverse in key_code_chord_to_scan_code_chords(m, {chord.modifiers, stable}) do if reverse.scan_code == chord.scan_code {
			return strings.to_lower(base.key_code_utils_to_user_settings_us(stable), context.temp_allocator)
		}
	}
	code := m.scan_code_to_dispatch[chord.scan_code]
	return code if code != "" else nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Resolving

// Scratch memory.
@(private = "file")
key_code_chord_to_scan_code_chords :: proc(m: ^Keyboard_Mapper, chord: base.Key_Code_Chord) -> []base.Scan_Code_Chord {
	out := make([dynamic]base.Scan_Code_Chord, context.temp_allocator)
	// Avoid double Enter bindings (both Numpad_Enter and Enter point to Key_Code.Enter).
	if chord.key_code == .Enter {
		append(&out, base.Scan_Code_Chord{chord.modifiers, .Enter})
		return out[:]
	}
	if chord.key_code < .Unknown || int(chord.key_code) >= KEY_CODES do return nil
	key := u16(chord.key_code) << 3
	if chord.ctrl_key do key |= CTRL
	if chord.shift_key do key |= SHIFT
	if chord.alt_key do key |= ALT
	for scan in m.key_code_to_scan_code[key] {
		append(&out, base.Scan_Code_Chord{{scan & CTRL != 0, scan & SHIFT != 0, scan & ALT != 0, chord.meta_key}, base.Scan_Code(scan >> 3)})
	}
	return out[:]
}

@(private = "file")
intern_scan_codes :: proc(m: ^Keyboard_Mapper, chords: []base.Scan_Code_Chord) -> base.Resolved_Keybinding {
	keybinding := base.Keybinding{make([]base.Chord, len(chords), context.temp_allocator)}
	for c, i in chords do keybinding.chords[i] = c
	hash := base.keybinding_get_hash_code(keybinding, context.temp_allocator)
	if existing, ok := base.js_map_get(&m.interned, hash); ok do return existing
	allocator := virtual.arena_allocator(&m.arena)
	data := new_clone(Resolved_Chords{mapper = m, os = m.os, scan_codes = make([]base.Scan_Code_Chord, len(chords), allocator)}, allocator)
	copy(data.scan_codes, chords)
	resolved := resolved_keybinding_of(data)
	base.js_map_set(&m.interned, strings.clone(hash, allocator), resolved)
	return resolved
}

@(private = "file")
intern_key_codes :: proc(m: ^Keyboard_Mapper, chords: []base.Key_Code_Chord) -> base.Resolved_Keybinding {
	keybinding := base.Keybinding{make([]base.Chord, len(chords), context.temp_allocator)}
	for c, i in chords do keybinding.chords[i] = c
	hash := base.keybinding_get_hash_code(keybinding, context.temp_allocator)
	if existing, ok := base.js_map_get(&m.interned, hash); ok do return existing
	allocator := virtual.arena_allocator(&m.arena)
	data := new_clone(Resolved_Chords{os = m.os, key_codes = make([]base.Key_Code_Chord, len(chords), allocator)}, allocator)
	copy(data.key_codes, chords)
	resolved := resolved_keybinding_of(data)
	base.js_map_set(&m.interned, strings.clone(hash, allocator), resolved)
	return resolved
}

@(private)
keyboard_mapper_resolve_keyboard_event :: proc(m: ^Keyboard_Mapper, e: Keyboard_Event) -> base.Resolved_Keybinding {
	modifiers := e.modifiers
	if m.map_alt_gr_to_ctrl_alt && e.alt_graph_key {
		modifiers.ctrl_key = true
		modifiers.alt_key = true
	}
	if m.fallback do return intern_key_codes(m, {{modifiers, e.key_code}})

	code := base.scan_code_utils_to_enum(e.code)
	if code == .Numpad_Enter do code = .Enter // treat Numpad_Enter as Enter
	by_key_code := false
	#partial switch e.key_code {
	case .Left_Arrow, .Up_Arrow, .Right_Arrow, .Down_Arrow, .Delete, .Insert, .Home, .End, .Page_Down, .Page_Up, .Backspace:
		// "Dispatch" on the key code for these keys to work around issues with remote desktoping software where the scan codes
		// appear to be incorrect (see https://github.com/microsoft/vscode/issues/24107).
		by_key_code = true
	case:
		#partial switch code {
		case .Numpad1 ..= .Numpad0, .Numpad_Decimal:
			// "Dispatch" on the key code for all numpad keys in order for NumLock to work correctly.
			by_key_code = e.key_code >= .Unknown
		}
	}
	if by_key_code && int(e.key_code) < len(base.IMMUTABLE_KEY_CODE_TO_CODE) {
		if immutable := base.IMMUTABLE_KEY_CODE_TO_CODE[e.key_code]; immutable != .Depends_On_Kb_Layout do code = immutable
	}
	return intern_scan_codes(m, {{modifiers, code}})
}

// Borrowed from the mapper. More than one when several key combinations type the characters; the preferred one comes first.
@(private)
keyboard_mapper_resolve_keybinding :: proc(m: ^Keyboard_Mapper, keybinding: base.Keybinding) -> []base.Resolved_Keybinding {
	hash := base.keybinding_get_hash_code(keybinding, context.temp_allocator)
	if known, ok := base.js_map_get(&m.by_hash, hash); ok do return known
	allocator := virtual.arena_allocator(&m.arena)
	out := make([dynamic]base.Resolved_Keybinding, allocator)
	if m.fallback {
		chords := make([dynamic]base.Key_Code_Chord, context.temp_allocator)
		for chord in keybinding.chords {
			c, ok := us_layout_key_code_chord(chord)
			if !ok {
				clear(&chords)
				break
			}
			append(&chords, c)
		}
		if len(chords) > 0 do append(&out, intern_key_codes(m, chords[:]))
	} else if len(keybinding.chords) > 0 {
		parts := make([][]base.Scan_Code_Chord, len(keybinding.chords), context.temp_allocator)
		for chord, i in keybinding.chords {
			switch c in chord {
			case base.Scan_Code_Chord:
				parts[i] = make([]base.Scan_Code_Chord, 1, context.temp_allocator)
				parts[i][0] = c
			case base.Key_Code_Chord: parts[i] = key_code_chord_to_scan_code_chords(m, c)
			}
		}
		combine(m, parts, make([]base.Scan_Code_Chord, len(parts), context.temp_allocator), 0, &out)
	}
	base.js_map_set(&m.by_hash, strings.clone(hash, allocator), out[:])
	return out[:]
}

@(private = "file")
combine :: proc(m: ^Keyboard_Mapper, parts: [][]base.Scan_Code_Chord, chosen: []base.Scan_Code_Chord, i: int, out: ^[dynamic]base.Resolved_Keybinding) {
	if i == len(parts) {
		append(out, intern_scan_codes(m, chosen))
		return
	}
	for chord in parts[i] {
		chosen[i] = chord
		combine(m, parts, chosen, i + 1, out)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Debugging

@(private = "file")
combo_string :: proc(mods: u16, name: string) -> string {
	return fmt.tprintf("%s%s%s%s", "Ctrl+" if mods & CTRL != 0 else "", "Shift+" if mods & SHIFT != 0 else "", "Alt+" if mods & ALT != 0 else "", name)
}

// Owned by the caller.
@(private)
keyboard_mapper_dump_debug_info :: proc(m: ^Keyboard_Mapper, allocator := context.allocator) -> string {
	if m.fallback do return strings.clone("FallbackKeyboardMapper dispatching on keyCode", allocator)
	b := strings.builder_make(allocator)
	LINE := strings.repeat("-", 184, context.temp_allocator)
	fmt.sbprintfln(&b, "isUSStandard: %v", m.layout.is_us_standard)
	fmt.sbprintln(&b, LINE)
	count := 0
	for i in 0 ..< SCAN_CODES {
		scan_code := base.Scan_Code(i)
		if !depends_on_layout(scan_code) && scan_code != .Arrow_Up && scan_code != .Numpad0 do continue
		if count % 4 == 0 {
			fmt.sbprintln(&b, "|       HW Code combination      |  Key  |    KeyCode combination    | Pri |          UI label         |         User settings          |       Dispatching string       | WYSIWYG |")
			fmt.sbprintln(&b, LINE)
		}
		count += 1
		mapping := m.layout.mapping[i]
		for mods in 0 ..< u16(8) {
			resolved := intern_scan_codes(m, {{{mods & CTRL != 0, mods & SHIFT != 0, mods & ALT != 0, false}, scan_code}})
			c := cast(^Resolved_Chords)resolved.data
			produced := mapping.value
			if mods == CTRL | SHIFT | ALT do produced = mapping.with_shift_alt_gr
			else if mods & (CTRL | ALT) == CTRL | ALT do produced = mapping.with_alt_gr
			else if mods & SHIFT != 0 do produced = mapping.with_shift
			produced = char_code(produced)
			out_key: string
			switch {
			case produced == 0: out_key = " --- "
			case produced >= 0x0300 && produced <= 0x036F: out_key = fmt.tprintf("U+%x", produced)
			case: out_key = fmt.tprintf("  %c  ", rune(produced))
			}
			label, _ := strings.replace(resolved.get_aria_label(c, context.temp_allocator).? or_else "null", "Control+", "Ctrl+", 1, context.temp_allocator)
			settings := resolved.get_user_settings_label(c, context.temp_allocator).? or_else "null"
			dispatch := resolved.get_dispatch_chords(c, context.temp_allocator)[0].? or_else "null"
			wysiwyg := "       " if resolved.is_wysiwyg(c) else "   NO  "
			name := combo_string(mods, base.scan_code_utils_to_string(scan_code))
			scan := u16(i) << 3 | mods
			keys := m.scan_code_to_key_code[scan]
			if len(keys) == 0 {
				fmt.sbprintfln(&b, "| %30s | %s | %25s | %3s | %25s | %30s | %30s | %s |", name, out_key, "", "", label, settings, dispatch, wysiwyg)
			}
			for key, k in keys {
				// The priority of this scan code for this key code
				priority := ""
				scans := m.key_code_to_scan_code[key]
				if len(scans) != 1 do for other, j in scans do if other == scan do priority = fmt.tprint(j + 1)
				key_name := combo_string(key & 7, base.key_code_utils_to_string(base.Key_Code(key >> 3)))
				if k == 0 do fmt.sbprintfln(&b, "| %30s | %s | %25s | %3s | %25s | %30s | %30s | %s |", name, out_key, key_name, priority, label, settings, dispatch, wysiwyg)
				else do fmt.sbprintfln(&b, "| %30s |       | %25s | %3s | %25s | %30s | %30s |         |", "", key_name, priority, "", "", "")
			}
		}
		fmt.sbprintln(&b, LINE)
	}
	return strings.to_string(b)
}
