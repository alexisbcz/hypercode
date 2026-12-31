// Ported from vscode/src/vs/base/common/keybindingParser.ts (MIT)
package base

import "core:strings"

@(private = "file")
read_modifiers :: proc(input: string) -> (remains: string, modifiers: Modifiers, key: string) {
	rest := text_trim(text_to_lower_case(input, context.temp_allocator))
	take :: proc(rest: ^string, name: string) -> bool {
		if !strings.has_prefix(rest^, name) || len(rest) == len(name) do return false
		if c := rest[len(name)]; c != '+' && c != '-' do return false
		rest^ = rest[len(name) + 1:]
		return true
	}
	for {
		matched := false
		if take(&rest, "ctrl") do modifiers.ctrl_key, matched = true, true
		if take(&rest, "shift") do modifiers.shift_key, matched = true, true
		if take(&rest, "alt") do modifiers.alt_key, matched = true, true
		if take(&rest, "meta") do modifiers.meta_key, matched = true, true
		if take(&rest, "win") do modifiers.meta_key, matched = true, true
		if take(&rest, "cmd") do modifiers.meta_key, matched = true, true
		if !matched do break
	}
	if space := strings.index_byte(rest, ' '); space > 0 do return rest[space:], modifiers, rest[:space]
	return "", modifiers, rest
}

@(private = "file")
parse_chord :: proc(input: string) -> (chord: Chord, remains: string) {
	rest, modifiers, key := read_modifiers(input)
	if len(key) > 2 && key[0] == '[' && strings.index_byte(key, ']') == len(key) - 1 {
		return Scan_Code_Chord{modifiers, scan_code_utils_lower_case_to_enum(key[1:len(key) - 1])}, rest
	}
	return Key_Code_Chord{modifiers, key_code_utils_from_user_settings(key)}, rest
}

// Parses e.g. "ctrl+shift+a cmd+[KeyB]". nil if `input` is empty. The chords are owned by the caller.
keybinding_parser_parse_keybinding :: proc(input: string, allocator := context.allocator) -> Maybe(Keybinding) {
	if input == "" do return nil
	chords := make([dynamic]Chord, 0, 2, allocator)
	for rest := input; len(rest) > 0; {
		chord: Chord
		chord, rest = parse_chord(rest)
		append(&chords, chord)
	}
	return Keybinding{chords[:]}
}
