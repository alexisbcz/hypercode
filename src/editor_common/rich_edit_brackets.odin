// Ported from vscode/src/vs/editor/common/languages/supports/richEditBrackets.ts (MIT)
package editor_common

import "core:slice"

import "hc:base"
import "hc:regex"

// A group of bracket pairs that share an open or a close text. open[i] and close[i] are a pair. All texts are lower case.
Rich_Edit_Bracket :: struct {
	language_id:    string,
	index:          int, // 0-based and consecutive over the groups of the language
	open:           []string16,
	close:          []string16,
	// These find the brackets of this group in a text. They know the other brackets of the language, so they may also match
	// brackets of other groups: with the pairs `begin`/`end` and `end if`, a longer bracket hides the shorter one in it.
	forward_regex:  ^Lazy_Reg_Exp,
	reversed_regex: ^Lazy_Reg_Exp, // for the reversed text
}

rich_edit_bracket_is_open :: proc(b: ^Rich_Edit_Bracket, text: string16) -> bool {return slice.contains(b.open, text)}
rich_edit_bracket_is_close :: proc(b: ^Rich_Edit_Bracket, text: string16) -> bool {return slice.contains(b.close, text)}

Rich_Edit_Brackets :: struct {
	brackets:             []Rich_Edit_Bracket, // all groups of the language
	forward_regex:        ^Lazy_Reg_Exp, // all brackets
	reversed_regex:       ^Lazy_Reg_Exp, // all brackets, for the reversed text
	max_bracket_length:   int,
	text_is_bracket:      map[string16]^Rich_Edit_Bracket, // the group of a match, by its lower case text
	text_is_open_bracket: map[string16]bool,
}

@(private = "file")
Internal_Bracket :: struct {
	open:  []string16,
	close: []string16,
}

// Groups brackets with equal open or close sequences: ['IF','END'], ['for','end'], ['{','}'] become
// { open: ['if', 'for'], close: ['end', 'end'] } and { open: ['{'], close: ['}'] }.
@(private = "file")
group_fuzzy_brackets :: proc(pairs: []Character_Pair, allocator := context.allocator) -> []Internal_Bracket {
	n := len(pairs)
	brackets := make([]Character_Pair, n, context.temp_allocator)
	group := make([]int, n, context.temp_allocator)
	for p, i in pairs {
		brackets[i] = {base.text_to_lower_case(p[0], allocator), base.text_to_lower_case(p[1], allocator)}
		group[i] = i
	}
	for a, i in brackets do for j in i + 1 ..< n {
		b := brackets[j]
		if a[0] != b[0] && a[0] != b[1] && a[1] != b[0] && a[1] != b[1] do continue
		new_group := min(group[i], group[j])
		old_group := max(group[i], group[j])
		for &g in group do if g == old_group do g = new_group
	}
	result := make([dynamic]Internal_Bracket, allocator)
	for g in 0 ..< n {
		open := make([dynamic]string16, allocator)
		close := make([dynamic]string16, allocator)
		for b, i in brackets do if group[i] == g {
			append(&open, b[0])
			append(&close, b[1])
		}
		if len(open) > 0 do append(&result, Internal_Bracket{open[:], close[:]})
	}
	return result[:]
}

// `allocator` should be an arena: there is no destroy. `language_id` is borrowed.
rich_edit_brackets_create :: proc(language_id: string, pairs: []Character_Pair, allocator := context.allocator) -> ^Rich_Edit_Brackets {
	groups := group_fuzzy_brackets(pairs, allocator)
	r := new(Rich_Edit_Brackets, allocator)
	r.brackets = make([]Rich_Edit_Bracket, len(groups), allocator)
	r.text_is_bracket.allocator = allocator
	r.text_is_open_bracket.allocator = allocator
	all := make([dynamic]string16, context.temp_allocator)
	for g, i in groups {
		pieces := pieces_of_group(groups, i)
		r.brackets[i] = {
			language_id    = language_id,
			index          = i,
			open           = g.open,
			close          = g.close,
			forward_regex  = create_bracket_or_reg_exp(pieces, {}, allocator),
			reversed_regex = create_bracket_or_reg_exp(reverse_all(pieces), {}, allocator),
		}
		for open in g.open {
			append_unique(&all, open)
			r.text_is_bracket[open] = &r.brackets[i]
			r.text_is_open_bracket[open] = true
			r.max_bracket_length = max(r.max_bracket_length, len(open))
		}
		for close in g.close {
			append_unique(&all, close)
			r.text_is_bracket[close] = &r.brackets[i]
			r.text_is_open_bracket[close] = false
			r.max_bracket_length = max(r.max_bracket_length, len(close))
		}
	}
	r.forward_regex = create_bracket_or_reg_exp(all[:], {}, allocator)
	r.reversed_regex = create_bracket_or_reg_exp(reverse_all(all[:]), {}, allocator)
	return r
}

@(private = "file")
append_unique :: proc(list: ^[dynamic]string16, text: string16) {
	if !slice.contains(list[:], text) do append(list, text)
}

// The brackets of a group and all brackets of other groups that contain one of them, longest first.
@(private = "file")
pieces_of_group :: proc(groups: []Internal_Bracket, current: int) -> []string16 {
	pieces := make([dynamic]string16, context.temp_allocator)
	collect :: proc(groups: []Internal_Bracket, current: int, text: string16, pieces: ^[dynamic]string16) {
		for g, i in groups {
			if i == current do continue
			for open in g.open do if base.text_includes(open, text) do append_unique(pieces, open)
			for close in g.close do if base.text_includes(close, text) do append_unique(pieces, close)
		}
	}
	// Upstream removes duplicates at the end, which gives the same order.
	for open in groups[current].open do append_unique(&pieces, open)
	for close in groups[current].close do append_unique(&pieces, close)
	for i in 0 ..< len(pieces) do collect(groups, current, pieces[i], &pieces)
	slice.stable_sort_by(pieces[:], proc(a, b: string16) -> bool {return len(a) < len(b)})
	slice.reverse(pieces[:])
	return pieces[:]
}

@(private = "file")
reverse_all :: proc(pieces: []string16) -> []string16 {
	out := make([]string16, len(pieces), context.temp_allocator)
	for p, i in pieces do out[i] = reversed_string(p)
	return out
}

@(private = "file")
reversed_string :: proc(s: string16) -> string16 {
	units := make([]u16, len(s), context.temp_allocator)
	for i in 0 ..< len(s) do units[len(s) - 1 - i] = s[i]
	return transmute(string16)units
}

// Matches any of the texts, as whole words if they consist of letters. Ignores case unless `options.match_case`.
// Free with lazy_reg_exp_destroy.
create_bracket_or_reg_exp :: proc(pieces: []string16, options := regex.Reg_Exp_Options{}, allocator := context.allocator) -> ^Lazy_Reg_Exp {
	source := make([dynamic]u16, context.temp_allocator)
	append(&source, '(')
	for piece, i in pieces {
		if i > 0 do append(&source, ')', '|', '(')
		words := len(piece) > 0 // `begin` and `end` need word boundaries: /^[\w ]+$/
		for u in base.text_units(piece) do if u != ' ' && !base.text_is_word_char(u32(u)) do words = false
		if words do append(&source, '\\', 'b')
		append(&source, ..base.text_units(regex.escape_reg_exp_characters(piece, context.temp_allocator)))
		if words do append(&source, '\\', 'b')
	}
	append(&source, ')')
	flags: regex.Flags
	if options.global do flags += {.Global}
	if !options.match_case do flags += {.Ignore_Case}
	if options.multiline do flags += {.Multiline}
	if options.unicode do flags += {.Unicode}
	return lazy_reg_exp_create(string16(source[:]), flags, allocator)
}

// Searches backwards: forwards in the reversed text with a reversed regex. Offsets are 0-based.
brackets_utils_find_prev_bracket_in_range :: proc(
	reversed_bracket_regex: ^Lazy_Reg_Exp,
	line_number: int,
	line_text: string16,
	start_offset, end_offset: int,
) -> (
	range: Range,
	ok: bool,
) {
	start := clamp(start_offset, 0, len(line_text))
	end := clamp(end_offset, 0, len(line_text))
	if start > end do start, end = end, start // as `substring`
	reversed := reversed_string(line_text[start:end])
	match := lazy_reg_exp_exec(reversed_bracket_regex, reversed) or_return
	whole := match.captures[0]
	match_end := start_offset + len(reversed) - whole.start
	return range_create(line_number, match_end - (whole.end - whole.start) + 1, line_number, match_end + 1), true
}

// `offset` is where `text` starts in the line.
brackets_utils_find_next_bracket_in_text :: proc(
	bracket_regex: ^Lazy_Reg_Exp,
	line_number: int,
	text: string16,
	offset: int,
) -> (
	range: Range,
	ok: bool,
) {
	match := lazy_reg_exp_exec(bracket_regex, text) or_return
	whole := match.captures[0]
	if whole.start == whole.end do return
	return range_create(line_number, offset + whole.start + 1, line_number, offset + whole.end + 1), true
}

brackets_utils_find_next_bracket_in_range :: proc(
	bracket_regex: ^Lazy_Reg_Exp,
	line_number: int,
	line_text: string16,
	start_offset, end_offset: int,
) -> (
	range: Range,
	ok: bool,
) {
	start := clamp(start_offset, 0, len(line_text))
	end := clamp(end_offset, 0, len(line_text))
	if start > end do start, end = end, start
	return brackets_utils_find_next_bracket_in_text(bracket_regex, line_number, line_text[start:end], start_offset)
}
