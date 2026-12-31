// Ported from vscode/src/vs/editor/common/viewLayout/viewLineRenderer.ts (MIT)
//
// Upstream writes HTML. This produces the same parts ("spans") as compact styled runs: every Render_Line_Run has the UTF-16
// range of the line it covers, its styling and the UTF-16 text to draw. The Character_Mapping between columns and
// (part, char in part) is the same as upstream's, with the parts being the indices of `runs`.
//
// Differences that follow from not being HTML: spaces and expanded tabs are written as U+0020 instead of U+00A0, nothing is
// escaped, and NUL without `render_control_characters` is written as U+FFFD, which is what `&#00;` parses to.
package editor_common

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"

// Everything is borrowed. Fill it, then call render_line_input_resolve.
Render_Line_Input :: struct {
	use_monospace_optimizations:        bool,
	can_use_halfwidth_rightwards_arrow: bool,
	line_content:                       string16,
	continues_with_wrapped_line:        bool,
	is_basic_ascii:                     bool,
	contains_rtl:                       bool,
	faux_indent_length:                 int,
	line_tokens:                        View_Line_Tokens,
	line_decorations:                   []Line_Decoration,
	tab_size:                           int,
	start_visible_column:               int,
	space_width:                        f64,
	middot_width:                       f64,
	wsmiddot_width:                     f64,
	stop_rendering_line_after:          int, // -1 = never
	render_whitespace:                  Render_Whitespace,
	render_control_characters:          bool,
	font_ligatures:                     bool,
	// Only with render_whitespace = .Selection. Selections do not overlap.
	selections_on_line:                 Maybe([]Offset_Range),
	text_direction:                     Maybe(Text_Direction),
	vertical_scrollbar_size:            f64,
	render_new_line_when_empty:         bool, // when rendering an empty line, whether to render a new line instead
	use_two_cell_fullwidth_characters:  bool, // render full-width characters centered in exactly two character cells
	// Computed by render_line_input_resolve.
	render_space_width:                 f64,
	render_space_char_code:             u16,
}

// The rest of upstream's constructor: sorts `line_decorations` and `selections_on_line` in place and picks the whitespace dot.
render_line_input_resolve :: proc(input: ^Render_Line_Input) {
	line_decoration_sort(input.line_decorations)
	if selections, ok := input.selections_on_line.?; ok {
		slice.stable_sort_by(selections, proc(a, b: Offset_Range) -> bool {return a.start < b.start})
	}
	if abs(input.wsmiddot_width - input.space_width) < abs(input.middot_width - input.space_width) {
		input.render_space_width = input.wsmiddot_width
		input.render_space_char_code = 0x2E31 // U+2E31 - WORD SEPARATOR MIDDLE DOT
	} else {
		input.render_space_width = input.middot_width
		input.render_space_char_code = 0xB7 // U+00B7 - MIDDLE DOT
	}
}

render_line_input_is_ltr :: proc(input: ^Render_Line_Input) -> bool {
	return !input.contains_rtl && input.text_direction != .RTL
}

@(private = "file")
same_selection :: proc(a, b: Maybe([]Offset_Range)) -> bool {
	x, x_ok := a.?
	y, y_ok := b.?
	return x_ok == y_ok && slice.equal(x, y)
}

// Both inputs must be resolved.
render_line_input_equals :: proc(a, b: ^Render_Line_Input) -> bool {
	return(
		a.use_monospace_optimizations == b.use_monospace_optimizations &&
		a.can_use_halfwidth_rightwards_arrow == b.can_use_halfwidth_rightwards_arrow &&
		a.continues_with_wrapped_line == b.continues_with_wrapped_line &&
		a.is_basic_ascii == b.is_basic_ascii &&
		a.contains_rtl == b.contains_rtl &&
		a.faux_indent_length == b.faux_indent_length &&
		a.tab_size == b.tab_size &&
		a.start_visible_column == b.start_visible_column &&
		a.space_width == b.space_width &&
		a.render_space_width == b.render_space_width &&
		a.render_space_char_code == b.render_space_char_code &&
		a.stop_rendering_line_after == b.stop_rendering_line_after &&
		a.render_whitespace == b.render_whitespace &&
		a.render_control_characters == b.render_control_characters &&
		a.font_ligatures == b.font_ligatures &&
		a.text_direction == b.text_direction &&
		a.vertical_scrollbar_size == b.vertical_scrollbar_size &&
		a.render_new_line_when_empty == b.render_new_line_when_empty &&
		a.use_two_cell_fullwidth_characters == b.use_two_cell_fullwidth_characters &&
		a.line_content == b.line_content &&
		line_decoration_equals_arr(a.line_decorations, b.line_decorations) &&
		view_line_tokens_equals(a.line_tokens, b.line_tokens) &&
		same_selection(a.selections_on_line, b.selections_on_line) \
	)
}

// ---------------------------------------------------------------------------------------------------------------------
// Character mapping

// Upstream's DomPosition: `part_index` is an index of Render_Line_Output.runs, `char_index` an offset in the text of the run.
Dom_Position :: struct {
	part_index: int,
	char_index: int,
}

@(private = "file")
Column_Info :: struct {
	part_data:         u32, // part_index << 16 | char_index
	horizontal_offset: u32,
}

// Provides a both direction mapping between a line's character and its rendered position.
Character_Mapping :: struct {
	columns: [dynamic]Column_Info,
}

character_mapping_destroy :: proc(m: ^Character_Mapping) {
	delete(m.columns)
	m^ = {}
}

character_mapping_length :: proc(m: ^Character_Mapping) -> int {return len(m.columns)}

// Clears the mapping and gives it room for `length` columns.
character_mapping_reset :: proc(m: ^Character_Mapping, length: int) {
	clear(&m.columns)
	resize(&m.columns, length)
}

character_mapping_set_column_info :: proc(m: ^Character_Mapping, column, part_index, char_index, horizontal_offset: int) {
	m.columns[column - 1] = {pack(part_index, char_index), u32(horizontal_offset)}
}

@(private = "file")
pack :: #force_inline proc "contextless" (part_index, char_index: int) -> u32 {return u32(part_index) << 16 | u32(char_index)}

// In characters, relative to the start of the line.
character_mapping_get_horizontal_offset :: proc(m: ^Character_Mapping, column: int) -> int {
	if len(m.columns) == 0 do return 0 // No characters on this line
	return int(m.columns[column - 1].horizontal_offset)
}

character_mapping_get_dom_position :: proc(m: ^Character_Mapping, column: int) -> Dom_Position {
	if len(m.columns) == 0 do return {}
	data := m.columns[clamp(column - 1, 0, len(m.columns) - 1)].part_data
	return {int(data >> 16), int(data & 0xFFFF)}
}

// `part_length` is the length of the text of the part.
character_mapping_get_column :: proc(m: ^Character_Mapping, position: Dom_Position, part_length: int) -> int {
	return part_data_to_char_offset(m, position.part_index, part_length, position.char_index) + 1
}

@(private = "file")
part_data_to_char_offset :: proc(m: ^Character_Mapping, part_index, part_length, char_index: int) -> int {
	if len(m.columns) == 0 do return 0
	search_entry := pack(part_index, char_index)
	low, high := 0, len(m.columns) - 1
	for low + 1 < high {
		mid := (low + high) / 2
		entry := m.columns[mid].part_data
		if entry == search_entry do return mid
		if entry > search_entry do high = mid
		else do low = mid
	}
	if low == high do return low

	low_entry := m.columns[low].part_data
	high_entry := m.columns[high].part_data
	if low_entry == search_entry do return low
	if high_entry == search_entry do return high

	// sitting between parts?
	high_char_index := low_entry >> 16 != high_entry >> 16 ? part_length : int(high_entry & 0xFFFF)
	low_distance := char_index - int(low_entry & 0xFFFF)
	high_distance := high_char_index - char_index
	return low_distance <= high_distance ? low : high
}

// ---------------------------------------------------------------------------------------------------------------------
// Output

Foreign_Element :: enum u8 {
	Before,
	After,
}
Foreign_Element_Type :: bit_set[Foreign_Element;u8]

Render_Line_Run_Flag :: enum u8 {
	Whitespace, // the text shows whitespace symbols
	Isolate_Bidi, // `unicode-bidi: isolate`
	Full_Width, // one full-width character, to be centered in `width`
	Pseudo_Before, // carries a before content decoration
	Pseudo_After, // carries an after content decoration
	Overflow, // the "Show more" text after a line that was cut off; not part of the character mapping
}

Render_Line_Run :: struct {
	class_name:     string, // space separated classes without the token classes; borrowed from the output
	token_metadata: u32, // encoded token metadata, valid if `has_token`
	has_token:      bool,
	flags:          bit_set[Render_Line_Run_Flag;u8],
	start_index:    int, // offset range in the line content
	end_index:      int,
	text_start:     int, // range in Render_Line_Output.text
	text_end:       int,
	width:          f64, // fixed width in pixels; 0 = the natural width of the text
}

// Reusable: rendering clears it and keeps the memory. The zero value is ready to use.
Render_Line_Output :: struct {
	runs:                      [dynamic]Render_Line_Run,
	text:                      [dynamic]u16,
	class_names:               [dynamic]u8, // backing store of the class names of the runs
	character_mapping:         Character_Mapping,
	contains_foreign_elements: Foreign_Element_Type,
}

render_line_output_destroy :: proc(o: ^Render_Line_Output) {
	delete(o.runs)
	delete(o.text)
	delete(o.class_names)
	character_mapping_destroy(&o.character_mapping)
	o^ = {}
}

// Borrowed from the output.
render_line_run_text :: proc(o: ^Render_Line_Output, run: Render_Line_Run) -> string16 {
	return string16(o.text[run.text_start:run.text_end])
}

// `reserve_class_names` must have made room for all class names, so that earlier runs keep valid strings.
@(private = "file")
store_class_name :: proc(o: ^Render_Line_Output, parts: ..string) -> string {
	start := len(o.class_names)
	for part in parts {
		if len(part) == 0 do continue
		if len(o.class_names) > start do append(&o.class_names, ' ')
		append(&o.class_names, part)
	}
	return string(o.class_names[start:])
}

// Renders the line into `output`. `input` must be resolved.
render_view_line :: proc(input: ^Render_Line_Input, output: ^Render_Line_Output) {
	clear(&output.runs)
	clear(&output.text)
	clear(&output.class_names)
	output.contains_foreign_elements = {}

	if len(input.line_content) > 0 {
		render_line(input, output)
		return
	}

	if len(input.line_decorations) == 0 {
		// completely empty line
		run: Render_Line_Run
		if input.render_new_line_when_empty {
			append(&output.text, '\n')
			run.text_end = 1
		}
		append(&output.runs, run)
		character_mapping_reset(&output.character_mapping, 0)
		return
	}

	// This line is empty, but it contains inline decorations
	size := 0
	for d in input.line_decorations do size += len(d.class_name)
	reserve(&output.class_names, size)
	before_count := 0
	for d in input.line_decorations {
		run: Render_Line_Run
		#partial switch d.type {
		case .After:
			run.flags = {.Pseudo_After}
			output.contains_foreign_elements += {.After}
		case .Before, .Width_Only:
			// Width only decorations sit before the character at their column, just like before content decorations.
			if d.type == .Before do run.flags = {.Pseudo_Before}
			output.contains_foreign_elements += {.Before}
			before_count += 1
		case:
			continue
		}
		run.class_name = store_class_name(output, d.class_name)
		append(&output.runs, run)
	}
	character_mapping_reset(&output.character_mapping, 1)
	character_mapping_set_column_info(&output.character_mapping, 1, before_count, 0, 0)
}

// ---------------------------------------------------------------------------------------------------------------------
// Line parts. All of these work on scratch memory.

@(private = "file")
WHITESPACE_CLASS :: "mtkw"
@(private = "file")
WHITESPACE_WITH_WIDTH_CLASS :: "mtkz"
@(private = "file")
CONTROL_CLASS :: "mtkcontrol"
@(private = "file")
FULL_WIDTH_CLASS :: "mtkfullwidth"
@(private = "file")
OVERFLOW_CLASS :: "mtkoverflow"

@(private = "file")
parts_make :: proc(capacity: int) -> [dynamic]Line_Part {
	return make([dynamic]Line_Part, 0, capacity, context.temp_allocator)
}

@(private = "file")
part_ending_at :: proc(part: Line_Part, end_index: int) -> Line_Part {
	p := part
	p.end_index = end_index
	return p
}

@(private = "file")
whitespace_part :: proc(end_index: int) -> Line_Part {
	return {end_index = end_index, class_name = WHITESPACE_CLASS, metadata = {.Is_Whitespace}}
}

@(private = "file")
char_at :: #force_inline proc(line_content: string16, index: int) -> int {return base.text_char_code_at(line_content, index)}

// In the rendering phase, characters are always looped until part.end_index.
// Ensure that all tokens end before `length` and the last one ends precisely at `length`.
@(private = "file")
transform_and_remove_overflowing :: proc(input: ^Render_Line_Input, length: int) -> []Line_Part {
	line_content := input.line_content
	count := view_line_tokens_get_count(input.line_tokens)
	result := parts_make(count + 1)

	// The faux indent part of the line should have no token type
	if input.faux_indent_length > 0 do append(&result, Line_Part{end_index = input.faux_indent_length})
	start_offset := input.faux_indent_length
	for token_index in 0 ..< count {
		end_index := view_line_tokens_get_end_offset(input.line_tokens, token_index)
		// The faux indent part of the line should have no token type
		if end_index <= input.faux_indent_length do continue
		is_last := end_index >= length
		if is_last do end_index = length
		// `substring` swaps its arguments if they are in the wrong order
		contains_rtl := input.contains_rtl && base.contains_rtl(line_content[min(start_offset, end_index):max(start_offset, end_index)])
		append(
			&result,
			Line_Part {
				end_index = end_index,
				has_token = true,
				token_metadata = view_line_tokens_get_metadata(input.line_tokens, token_index),
				contains_rtl = contains_rtl,
			},
		)
		if is_last do break
		start_offset = end_index
	}
	return result[:]
}

// Splits parts such that every full-width character ends up in a part of its own.
@(private = "file")
split_full_width_characters :: proc(line_content: string16, parts: []Line_Part) -> []Line_Part {
	result := parts_make(len(parts) + 8)
	start_offset := 0
	for part in parts {
		did_split := false
		for offset := start_offset; offset < part.end_index; offset += 1 {
			if !base.is_full_width_character(char_at(line_content, offset)) do continue
			if offset > start_offset do append(&result, part_ending_at(part, offset))
			append(&result, part_ending_at(part, offset + 1))
			start_offset = offset + 1
			did_split = true
		}
		if !did_split || part.end_index > start_offset do append(&result, part)
		start_offset = part.end_index
	}
	return result[:]
}

@(private = "file")
LONG_TOKEN :: 50

// See https://github.com/microsoft/vscode/issues/6885.
// It appears that having very large spans causes very slow reading of character positions.
// So here we try to avoid that.
@(private = "file")
split_large_tokens :: proc(line_content: string16, tokens: []Line_Part, only_at_spaces: bool) -> []Line_Part {
	last_token_end_index := 0
	needs_split := false
	for token in tokens {
		if token.end_index - last_token_end_index > LONG_TOKEN do needs_split = true
		last_token_end_index = token.end_index
	}
	if !needs_split do return tokens

	result := parts_make(len(tokens) + len(line_content) / LONG_TOKEN + 1)
	last_token_end_index = 0
	for token in tokens {
		token_end_index := token.end_index
		length := token_end_index - last_token_end_index
		if length <= LONG_TOKEN {
			append(&result, token)
		} else if only_at_spaces {
			// Split only at spaces => we need to walk each character
			last_space_offset := -1
			curr_token_start := last_token_end_index
			for j in last_token_end_index ..< token_end_index {
				if char_at(line_content, j) == ' ' do last_space_offset = j
				if last_space_offset != -1 && j - curr_token_start >= LONG_TOKEN {
					// Split at `last_space_offset` + 1
					append(&result, part_ending_at(token, last_space_offset + 1))
					curr_token_start = last_space_offset + 1
					last_space_offset = -1
				}
			}
			if curr_token_start != token_end_index do append(&result, token)
		} else {
			// Split anywhere => we don't need to walk each character
			for end := last_token_end_index + LONG_TOKEN; end < token_end_index; end += LONG_TOKEN {
				append(&result, part_ending_at(token, end))
			}
			append(&result, token)
		}
		last_token_end_index = token_end_index
	}
	return result[:]
}

// Splits leading whitespace from the first token if it contains RTL text.
@(private = "file")
split_leading_whitespace_from_rtl :: proc(line_content: string16, tokens: []Line_Part) -> []Line_Part {
	if len(tokens) == 0 || !tokens[0].contains_rtl do return tokens

	// Check if the first token starts with whitespace
	first_non_whitespace_index := 0
	for i in 0 ..< tokens[0].end_index {
		c := char_at(line_content, i)
		if c != ' ' && c != '\t' {
			first_non_whitespace_index = i
			break
		}
	}
	if first_non_whitespace_index == 0 do return tokens // No leading whitespace

	// Split the first token into leading whitespace and the rest
	result := parts_make(len(tokens) + 1)
	leading := part_ending_at(tokens[0], first_non_whitespace_index)
	leading.contains_rtl = false
	append(&result, leading)
	append(&result, ..tokens)
	return result[:]
}

@(private = "file")
is_control_character :: proc(char_code: int) -> bool {
	if char_code < 32 do return char_code != '\t'
	switch char_code {
	case 127: // DEL
		return true
	case 0x202A ..= 0x202E, 0x2066 ..= 0x2069, 0x200E ..= 0x200F, 0x061C:
		// Unicode Directional Formatting Characters: LRE, RLE, PDF, LRO, RLO, LRI, RLI, FSI, PDI, LRM, RLM, ALM
		return true
	}
	return false
}

@(private = "file")
extract_control_characters :: proc(line_content: string16, tokens: []Line_Part) -> []Line_Part {
	result := parts_make(len(tokens) + 8)
	last_end_index := 0
	char_offset := 0
	for token in tokens {
		for ; char_offset < token.end_index; char_offset += 1 {
			if !is_control_character(char_at(line_content, char_offset)) do continue
			// emit previous part if it has text
			if char_offset > last_end_index do append(&result, part_ending_at(token, char_offset))
			last_end_index = char_offset + 1
			append(&result, Line_Part{end_index = last_end_index, class_name = CONTROL_CLASS, metadata = token.metadata})
		}
		if char_offset > last_end_index {
			// emit previous part if it has text
			append(&result, token)
			last_end_index = token.end_index
		}
	}
	return result[:]
}

@(private = "file")
append_whitespace_parts :: proc(result: ^[dynamic]Line_Part, faux_indent_length, end: int, one_for_each: bool) {
	if !one_for_each {
		append(result, whitespace_part(end))
		return
	}
	last_end_index := len(result) > 0 ? result[len(result) - 1].end_index : faux_indent_length
	for i in last_end_index + 1 ..= end do append(result, whitespace_part(i))
}

// Whitespace is rendered by "replacing" tokens with a special-purpose `mtkw` class that is later recognized in the rendering
// phase. Moreover, a part is created for every visual indent because on some fonts the glyphs used for rendering whitespace
// (arrow or middle dot) do not have the same width as a space. The rendering phase gives these parts a fixed width.
@(private = "file")
apply_render_whitespace :: proc(input: ^Render_Line_Input, length: int, tokens: []Line_Part) -> []Line_Part {
	line_content := input.line_content
	faux_indent_length := input.faux_indent_length
	tab_size := input.tab_size
	selections, has_selections := input.selections_on_line.?
	only_boundary := input.render_whitespace == .Boundary
	only_trailing := input.render_whitespace == .Trailing
	one_part_for_each := input.render_space_width != input.space_width

	result := parts_make(len(tokens) + 16)
	token_index := 0
	token := tokens[0]
	token.metadata = {}

	line_is_empty_or_whitespace := false
	first_non_whitespace_index := base.first_non_whitespace_index(line_content)
	last_non_whitespace_index: int
	if first_non_whitespace_index == -1 {
		line_is_empty_or_whitespace = true
		first_non_whitespace_index = length
		last_non_whitespace_index = length
	} else {
		last_non_whitespace_index = base.last_non_whitespace_index(line_content)
	}

	was_in_whitespace := false
	selection_index := 0
	tmp_indent := input.start_visible_column % tab_size
	for char_index in faux_indent_length ..< length {
		c := char_at(line_content, char_index)

		if selection_index < len(selections) && selections[selection_index].end_exclusive <= char_index do selection_index += 1

		is_in_whitespace: bool
		if char_index < first_non_whitespace_index || char_index > last_non_whitespace_index {
			// in leading or trailing whitespace
			is_in_whitespace = true
		} else if c == '\t' {
			// a tab character is rendered both in all and boundary cases
			is_in_whitespace = true
		} else if c == ' ' {
			// hit a space character
			if only_boundary && !was_in_whitespace {
				next := char_index + 1 < length ? char_at(line_content, char_index + 1) : 0
				is_in_whitespace = next == ' ' || next == '\t'
			} else {
				is_in_whitespace = true
			}
		}

		// If rendering whitespace on selection, check that the char_index falls within a selection
		if is_in_whitespace && has_selections {
			is_in_whitespace =
				selection_index < len(selections) &&
				selections[selection_index].start <= char_index &&
				char_index < selections[selection_index].end_exclusive
		}

		// If rendering only trailing whitespace, check that the char_index points to trailing whitespace.
		if is_in_whitespace && only_trailing {
			is_in_whitespace = line_is_empty_or_whitespace || char_index > last_non_whitespace_index
		}

		// If the token contains RTL text, breaking it up into multiple line parts to render whitespace might affect the bidi
		// layout. We render whitespace in such tokens only if the whitespace is the leading or the trailing whitespace of the
		// line, which doesn't affect the bidi layout.
		if is_in_whitespace && token.contains_rtl {
			if char_index >= first_non_whitespace_index && char_index <= last_non_whitespace_index do is_in_whitespace = false
		}

		if was_in_whitespace {
			// was in whitespace token
			if !is_in_whitespace || (!input.use_monospace_optimizations && tmp_indent >= tab_size) {
				// leaving whitespace token or entering a new indent
				append_whitespace_parts(&result, faux_indent_length, char_index, one_part_for_each)
				tmp_indent %= tab_size
			}
		} else {
			// was in regular token
			if char_index == token.end_index || (is_in_whitespace && char_index > faux_indent_length) {
				append(&result, part_ending_at(token, char_index))
				tmp_indent %= tab_size
			}
		}

		if c == '\t' do tmp_indent = tab_size
		else if base.is_full_width_character(c) do tmp_indent += 2
		else do tmp_indent += 1

		was_in_whitespace = is_in_whitespace

		for char_index == token.end_index {
			token_index += 1
			if token_index >= len(tokens) do break
			token = tokens[token_index]
			token.metadata = {}
		}
	}

	generate_whitespace := was_in_whitespace
	if was_in_whitespace && input.continues_with_wrapped_line && only_boundary {
		last := length > 0 ? char_at(line_content, length - 1) : 0
		previous := length > 1 ? char_at(line_content, length - 2) : 0
		is_single_trailing_space := last == ' ' && previous != ' ' && previous != '\t'
		if is_single_trailing_space do generate_whitespace = false
	}

	if generate_whitespace do append_whitespace_parts(&result, faux_indent_length, length, one_part_for_each)
	else do append(&result, part_ending_at(token, length))
	return result[:]
}

// Inline decorations are "merged" on top of tokens.
// Special care must be taken when multiple inline decorations are at play and they overlap.
@(private = "file")
apply_inline_decorations :: proc(line_content: string16, tokens: []Line_Part, sorted: []Line_Decoration) -> []Line_Part {
	decorate :: proc(token: Line_Part, end_index: int, d: Decoration_Segment) -> Line_Part {
		p := part_ending_at(token, end_index)
		p.metadata += d.metadata
		if p.class_name == "" do p.class_name = d.class_name
		else if d.class_name != "" do p.class_name = strings.concatenate({p.class_name, " ", d.class_name}, context.temp_allocator)
		return p
	}

	decorations := line_decorations_normalizer_normalize(line_content, sorted)
	index := 0
	result := parts_make(len(tokens) + 2 * len(decorations))
	last_result_end_index := 0
	for token in tokens {
		for index < len(decorations) && decorations[index].start_offset < token.end_index {
			d := decorations[index]
			if d.start_offset > last_result_end_index {
				last_result_end_index = d.start_offset
				append(&result, part_ending_at(token, last_result_end_index))
			}
			if d.end_offset + 1 <= token.end_index {
				// This line decoration ends before this token ends
				last_result_end_index = d.end_offset + 1
				append(&result, decorate(token, last_result_end_index, d))
				index += 1
			} else {
				// This line decoration continues on to the next token
				last_result_end_index = token.end_index
				append(&result, decorate(token, last_result_end_index, d))
				break
			}
		}
		if token.end_index > last_result_end_index {
			last_result_end_index = token.end_index
			append(&result, token)
		}
	}

	last_token_end_index := tokens[len(tokens) - 1].end_index
	for ; index < len(decorations) && decorations[index].start_offset == last_token_end_index; index += 1 {
		append(
			&result,
			Line_Part {
				end_index = last_result_end_index,
				class_name = decorations[index].class_name,
				metadata = decorations[index].metadata,
			},
		)
	}
	return result[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// Rendering

@(private = "file")
render_line :: proc(input: ^Render_Line_Input, output: ^Render_Line_Output) {
	line_content := input.line_content
	length := len(line_content)
	overflowing_char_count := 0
	if input.stop_rendering_line_after != -1 && input.stop_rendering_line_after < length {
		overflowing_char_count = length - input.stop_rendering_line_after
		length = input.stop_rendering_line_after
	}

	parts := transform_and_remove_overflowing(input, length)
	if input.render_control_characters && !input.is_basic_ascii {
		// Calling `extract_control_characters` before adding (possibly empty) line parts for inline decorations.
		// `extract_control_characters` removes empty line parts.
		parts = extract_control_characters(line_content, parts)
	}
	render_whitespace: bool
	switch input.render_whitespace {
	case .All, .Boundary: render_whitespace = true
	case .Selection: render_whitespace = input.selections_on_line != nil
	case .Trailing: render_whitespace = !input.continues_with_wrapped_line
	case .None:
	}
	if render_whitespace && len(parts) > 0 do parts = apply_render_whitespace(input, length, parts)

	contains_foreign_elements: Foreign_Element_Type
	if len(input.line_decorations) > 0 && len(parts) > 0 {
		for d in input.line_decorations {
			switch d.type {
			case .Regular:
			case .After:
				contains_foreign_elements += {.After}
			case .Before, .Regular_Affecting_Letter_Spacing, .Width_Only:
				// Pretend there are foreign elements for the last two... although not 100% accurate.
				contains_foreign_elements += {.Before}
			}
		}
		parts = apply_inline_decorations(line_content, parts, input.line_decorations)
	}
	if !input.contains_rtl {
		// We can never split RTL text, as it ruins the rendering
		parts = split_large_tokens(line_content, parts, !input.is_basic_ascii || input.font_ligatures)
	} else {
		// Split the first token if it contains both leading whitespace and RTL text
		parts = split_leading_whitespace_from_rtl(line_content, parts)
	}
	if input.use_two_cell_fullwidth_characters do parts = split_full_width_characters(line_content, parts)

	output.contains_foreign_elements = contains_foreign_elements
	render_parts(input, parts, length, overflowing_char_count, output)
}

@(private = "file")
render_parts :: proc(input: ^Render_Line_Input, parts: []Line_Part, length, overflowing_char_count: int, output: ^Render_Line_Output) {
	line_content := input.line_content
	faux_indent_length := input.faux_indent_length
	tab_size := input.tab_size
	render_control_characters := input.render_control_characters
	mapping := &output.character_mapping
	character_mapping_reset(mapping, length + 1)

	class_size := len(OVERFLOW_CLASS)
	for part in parts do class_size += len(part.class_name) + 1 + len(FULL_WIDTH_CLASS)
	reserve(&output.class_names, class_size)
	reserve(&output.runs, len(parts) + 1)
	reserve(&output.text, length + 16)

	last_character_mapping_defined := false
	char_index := 0
	visible_column := input.start_visible_column
	char_offset_in_part := 0 // the character offset in the current part
	char_horizontal_offset := 0 // the character horizontal position in terms of chars relative to line start
	part_displacement := 0

	for part, part_index in parts {
		renders_whitespace := input.render_whitespace != .None && .Is_Whitespace in part.metadata
		renders_whitespace_with_width :=
			renders_whitespace &&
			!input.use_monospace_optimizations &&
			((!part.has_token && part.class_name == WHITESPACE_CLASS) || output.contains_foreign_elements == {})
		is_empty_and_has_pseudo_after := char_index == part.end_index && .Pseudo_After in part.metadata
		// A full-width character is centered in two cells, unless the part already needs its style for bidi isolation.
		is_centered_full_width :=
			!part.contains_rtl &&
			input.use_two_cell_fullwidth_characters &&
			base.is_full_width_character(char_at(line_content, char_index))
		char_offset_in_part = 0

		run := Render_Line_Run {
			start_index    = char_index,
			end_index      = part.end_index,
			text_start     = len(output.text),
			token_metadata = part.token_metadata,
			has_token      = part.has_token,
		}
		if part.contains_rtl {
			run.flags += {.Isolate_Bidi}
		} else if is_centered_full_width {
			run.flags += {.Full_Width}
			run.width = 2 * input.space_width
		}
		if .Pseudo_Before in part.metadata do run.flags += {.Pseudo_Before}
		if .Pseudo_After in part.metadata do run.flags += {.Pseudo_After}
		if renders_whitespace_with_width do run.has_token = false
		run.class_name = store_class_name(
			output,
			renders_whitespace_with_width ? WHITESPACE_WITH_WIDTH_CLASS : part.class_name,
			is_centered_full_width ? FULL_WIDTH_CLASS : "",
		)

		if renders_whitespace {
			run.flags += {.Whitespace}
			part_start_horizontal_offset := char_horizontal_offset
			for ; char_index < part.end_index; char_index += 1 {
				character_mapping_set_column_info(
					mapping,
					char_index + 1,
					part_index - part_displacement,
					char_offset_in_part,
					char_horizontal_offset,
				)
				part_displacement = 0

				produced_characters, char_width: int
				if char_at(line_content, char_index) == '\t' {
					char_width = tab_size - visible_column % tab_size
					produced_characters = char_width
					if !input.can_use_halfwidth_rightwards_arrow || char_width > 1 do append(&output.text, 0x2192) // RIGHTWARDS ARROW
					else do append(&output.text, 0xFFEB) // HALFWIDTH RIGHTWARDS ARROW
					for _ in 1 ..< char_width do append(&output.text, ' ')
				} else { 	// must be a space
					produced_characters = 2
					char_width = 1
					append(&output.text, input.render_space_char_code) // middle dot or word separator middle dot
					append(&output.text, 0x200C) // ZERO WIDTH NON-JOINER
				}

				char_offset_in_part += produced_characters
				char_horizontal_offset += char_width
				if char_index >= faux_indent_length do visible_column += char_width
			}
			if renders_whitespace_with_width {
				run.width = input.space_width * f64(char_horizontal_offset - part_start_horizontal_offset)
			}
		} else {
			for ; char_index < part.end_index; char_index += 1 {
				character_mapping_set_column_info(
					mapping,
					char_index + 1,
					part_index - part_displacement,
					char_offset_in_part,
					char_horizontal_offset,
				)
				part_displacement = 0
				c := char_at(line_content, char_index)
				produced_characters, char_width := 1, 1

				switch c {
				case '\t':
					produced_characters = tab_size - visible_column % tab_size
					char_width = produced_characters
					for _ in 0 ..< produced_characters do append(&output.text, ' ')
				case 0:
					// See https://unicode-table.com/en/blocks/control-pictures/
					append(&output.text, render_control_characters ? 0x2400 : 0xFFFD)
				case 0xFEFF, 0x2028, 0x2029, 0x85:
					// BOM, LINE SEPARATOR, PARAGRAPH SEPARATOR, NEXT LINE
					append(&output.text, 0xFFFD)
				case:
					if base.is_full_width_character(c) do char_width += 1
					if !render_control_characters || !is_control_character(c) {
						append(&output.text, u16(c))
					} else if c < 32 {
						append(&output.text, u16(0x2400 + c))
					} else if c == 127 {
						append(&output.text, 0x2421) // DEL
					} else {
						buf: [16]u8
						for b in transmute([]u8)fmt.bprintf(buf[:], "[U+%04X]", c) do append(&output.text, u16(b))
						produced_characters = 8
						char_width = produced_characters
					}
				}

				char_offset_in_part += produced_characters
				char_horizontal_offset += char_width
				if char_index >= faux_indent_length do visible_column += char_width
			}
		}

		if is_empty_and_has_pseudo_after do part_displacement += 1
		else do part_displacement = 0

		if char_index >= length && !last_character_mapping_defined && .Pseudo_After in part.metadata {
			last_character_mapping_defined = true
			character_mapping_set_column_info(mapping, char_index + 1, part_index, char_offset_in_part, char_horizontal_offset)
		}

		run.text_end = len(output.text)
		append(&output.runs, run)
	}

	if !last_character_mapping_defined {
		// For the last character, take the end of the last part instead of the beginning of a next one
		character_mapping_set_column_info(mapping, length + 1, max(0, len(parts) - 1), char_offset_in_part, char_horizontal_offset)
	}

	if overflowing_char_count > 0 {
		run := Render_Line_Run {
			class_name  = store_class_name(output, OVERFLOW_CLASS),
			flags       = {.Overflow},
			start_index = length,
			end_index   = len(line_content),
			text_start  = len(output.text),
		}
		buf: [64]u8
		text: string
		switch {
		case overflowing_char_count < 1024:
			text = fmt.bprintf(buf[:], "Show more (%d chars)", overflowing_char_count)
		case overflowing_char_count < 1024 * 1024:
			text = fmt.bprintf(buf[:], "Show more (%.1f KB)", f64(overflowing_char_count) / 1024)
		case:
			text = fmt.bprintf(buf[:], "Show more (%.1f MB)", f64(overflowing_char_count) / 1024 / 1024)
		}
		for b in transmute([]u8)text do append(&output.text, u16(b))
		run.text_end = len(output.text)
		append(&output.runs, run)
	}
}
