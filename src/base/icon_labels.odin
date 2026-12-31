// Ported from vscode/src/vs/base/common/iconLabels.ts (MIT)
// Labels with icons: `$(iconId)xyz`.
package base

import "base:runtime"

@(private = "file")
is_icon_name_character :: proc(c: u32) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-': return true
	}
	return false
}

// Matches `$(name)` and `$(name~modifier)` at `i`; returns the end, or -1.
@(private = "file")
match_icon :: proc(s: $S, i: int) -> int {
	if i + 1 >= len(s) || s[i] != '$' || s[i + 1] != '(' do return -1
	j := i + 2
	for j < len(s) && is_icon_name_character(u32(s[j])) do j += 1
	if j == i + 2 do return -1
	if j < len(s) && s[j] == '~' {
		j += 1
		modifier := j
		for j < len(s) && ((s[j] >= 'a' && s[j] <= 'z') || (s[j] >= 'A' && s[j] <= 'Z')) do j += 1
		if j == modifier do return -1
	}
	return j + 1 if j < len(s) && s[j] == ')' else -1
}

@(private = "file")
write_escaped_icons :: proc(buf: ^[dynamic]$E, text: $S) {
	for i := 0; i < len(text); {
		start := i
		escaped := text[i] == '\\'
		end := match_icon(text, i + 1 if escaped else i)
		if end < 0 {
			append(buf, text[i])
			i += 1
			continue
		}
		if !escaped do append(buf, '\\')
		text_append(buf, text[start:end])
		i = end
	}
}

escape_icons_utf8 :: proc(text: string, allocator := context.allocator) -> string {
	buf := text_buffer(u8, len(text) + 4, allocator)
	write_escaped_icons(&buf, text)
	return text_finish(buf)
}
escape_icons_utf16 :: proc(text: string16, allocator := context.allocator) -> string16 {
	buf := text_buffer(u16, len(text) + 4, allocator)
	write_escaped_icons(&buf, text)
	return text_finish(buf)
}
// Puts a backslash before each icon that has none.
escape_icons :: proc {
	escape_icons_utf8,
	escape_icons_utf16,
}

@(private = "file")
write_stripped_icons :: proc(buf: ^[dynamic]$E, text: $S) {
	for i := 0; i < len(text); {
		cp, width := text_code_point_at(text, i)
		// `(\s)?(\\)?icon(\s)?`
		before := width if text_is_white_space(cp) else 0
		icon := i + before
		escaped := icon < len(text) && text[icon] == '\\'
		if escaped do icon += 1
		end := match_icon(text, icon)
		if end < 0 {
			text_append(buf, text[i:i + width])
			i += width
			continue
		}
		after := 0
		if end < len(text) {
			if next, next_width := text_code_point_at(text, end); text_is_white_space(next) do after = next_width
		}
		if escaped do text_append(buf, text[i:end + after])
		else if before > 0 do text_append(buf, text[i:i + before])
		else do text_append(buf, text[end:end + after])
		i = end + after
	}
}

strip_icons_utf8 :: proc(text: string, allocator := context.allocator) -> string {
	buf := text_buffer(u8, len(text), allocator)
	write_stripped_icons(&buf, text)
	return text_finish(buf)
}
strip_icons_utf16 :: proc(text: string16, allocator := context.allocator) -> string16 {
	buf := text_buffer(u16, len(text), allocator)
	write_stripped_icons(&buf, text)
	return text_finish(buf)
}
// Takes a label with icons (`$(iconId)xyz`)  and strips the icons out (`xyz`)
strip_icons :: proc {
	strip_icons_utf8,
	strip_icons_utf16,
}

// Takes a label with icons (`$(iconId)xyz`), removes the icon syntax adds whitespace so that screen readers can read the
// text better.
get_codicon_aria_label :: proc(text: string, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	buf := text_buffer(u8, len(text), context.temp_allocator)
	outer: for i := 0; i < len(text); {
		if text_starts_with(text, "$(", i) {
			// `\$\((.*?)\)`: the name ends at the first parenthesis of the line
			for j := i + 2; j < len(text); {
				cp, width := text_code_point_at(text, j)
				if cp == ')' {
					text_append(&buf, " ")
					text_append(&buf, text[i + 2:j])
					text_append(&buf, " ")
					i = j + 1
					continue outer
				}
				if cp == '\n' || cp == '\r' || cp == 0x2028 || cp == 0x2029 do break
				j += width
			}
		}
		append(&buf, text[i])
		i += 1
	}
	return text_clone(text_trim(text_finish(buf)), allocator)
}

Parsed_Label_With_Icons :: struct {
	text:         string16,
	icon_offsets: []int, // for each unit of `text`, the length of all icons before it; can be nil
}

// Takes a label with icons (`abc $(iconId)xyz`) and returns the text (`abc xyz`) and the offsets of the icons.
// Free with parsed_label_with_icons_destroy.
parse_label_with_icons :: proc(input: string16, allocator := context.allocator) -> Parsed_Label_With_Icons {
	text := text_buffer(u16, len(input), allocator)
	icon_offsets := make([dynamic]int, 0, len(input), allocator)
	icons_offset := 0
	for i := 0; i < len(input); {
		// `\$\([A-Za-z0-9~-]+\)`
		if text_starts_with(input, "$(", i) {
			j := i + 2
			for j < len(input) && (is_icon_name_character(u32(input[j])) || input[j] == '~') do j += 1
			if j > i + 2 && j < len(input) && input[j] == ')' {
				icons_offset += j + 1 - i
				i = j + 1
				continue
			}
		}
		append(&text, input[i])
		append(&icon_offsets, icons_offset)
		i += 1
	}
	return {text_finish(text), icon_offsets[:]}
}

parsed_label_with_icons_destroy :: proc(label: ^Parsed_Label_With_Icons, allocator := context.allocator) {
	text_delete_utf16(label.text, allocator)
	delete(label.icon_offsets, allocator)
	label^ = {}
}

// The matches are offsets into the label with icons. They are owned by the caller.
matches_fuzzy_icon_aware :: proc(
	query: string16,
	target: Parsed_Label_With_Icons,
	enable_separate_substring_matching := false,
	allocator := context.allocator,
) -> (
	matches: []Match,
	ok: bool,
) {
	// Return early if there are no icon markers in the word to match against
	if len(target.icon_offsets) == 0 {
		return matches_fuzzy(query, target.text, enable_separate_substring_matching, allocator)
	}

	// Trim the word to match against because it could have leading whitespace now if the word started with an icon
	trimmed := ltrim(target.text, string16(" "))
	leading_whitespace_offset := len(target.text) - len(trimmed)

	// match on value without icon
	matches = matches_fuzzy(query, trimmed, enable_separate_substring_matching, allocator) or_return
	if len(query) == 0 do return matches, true // the static `emptyMatches` upstream, which is not mapped

	// Map matches back to offsets with icon and trimming
	for &m in matches {
		// Only an empty match can start after the last unit; upstream computes NaN for it
		index := min(m.start + leading_whitespace_offset, len(target.icon_offsets) - 1)
		icon_offset := target.icon_offsets[index] + leading_whitespace_offset
		m.start += icon_offset
		m.end += icon_offset
	}
	return matches, true
}
