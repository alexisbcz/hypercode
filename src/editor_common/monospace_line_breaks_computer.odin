// Ported from vscode/src/vs/editor/common/viewModel/monospaceLineBreaksComputer.ts (MIT)
package editor_common

import "base:runtime"
import "core:math"
import "hc:base"

@(private = "file")
Character_Class :: enum u8 {
	None              = 0,
	Break_Before      = 1,
	Break_After       = 2,
	Break_Ideographic = 3, // for Han and Kana.
}

@(private = "file")
Wrapping_Character_Classifier :: struct {
	ascii: [256]Character_Class,
	other: map[int]Character_Class,
}

// The classes of the characters around which lines may be wrapped. Can create any number of computers.
Monospace_Line_Breaks_Computer_Factory :: struct {
	classifier: Wrapping_Character_Classifier,
	offsets:    [dynamic]int, // scratch for the breaks of one line
	columns:    [dynamic]f64,
}

monospace_line_breaks_computer_factory_create :: proc(options: ^Computed_Editor_Options) -> ^Monospace_Line_Breaks_Computer_Factory {
	f := new(Monospace_Line_Breaks_Computer_Factory)
	f.classifier.other.allocator = context.allocator
	f.offsets.allocator = context.allocator
	f.columns.allocator = context.allocator
	add :: proc(c: ^Wrapping_Character_Classifier, chars: string, class: Character_Class) {
		for r in chars {
			// Upstream goes through UTF-16 units; the options hold no astral characters worth keeping apart
			units: [2]int = {int(r), -1}
			if r > 0xFFFF do units = {0xD800 + (int(r) - 0x10000) >> 10, 0xDC00 + (int(r) - 0x10000) & 0x3FF}
			for unit in units {
				if unit < 0 do continue
				if unit < 256 do c.ascii[unit] = class
				else do c.other[unit] = class
			}
		}
	}
	add(&f.classifier, options.word_wrap_break_before_characters, .Break_Before)
	add(&f.classifier, options.word_wrap_break_after_characters, .Break_After)
	return f
}

monospace_line_breaks_computer_factory_destroy :: proc(f: ^Monospace_Line_Breaks_Computer_Factory) {
	delete(f.classifier.other)
	delete(f.offsets)
	delete(f.columns)
	free(f)
}

// Valid while the factory lives.
monospace_line_breaks_computer_factory_interface :: proc(f: ^Monospace_Line_Breaks_Computer_Factory) -> Line_Breaks_Computer_Factory {
	return {data = f, create_line_breaks_computer = create_line_breaks_computer}
}

@(private = "file")
Request :: struct {
	line_number: int,
	previous:    ^Model_Line_Projection_Data,
}

@(private = "file")
Settings :: struct {
	classifier:                        ^Wrapping_Character_Classifier,
	tab_size:                          int,
	first_line_break_column:           int,
	columns_for_full_width_char:       f64,
	font_info:                         Font_Info,
	wrapping_indent:                   Wrapping_Indent,
	is_keep_all:                       bool,
	wrap_on_escaped_line_feeds:        bool,
	use_two_cell_fullwidth_characters: bool,
}

@(private = "file")
Computer :: struct {
	using settings: Settings,
	factory:        ^Monospace_Line_Breaks_Computer_Factory,
	line_context:   Line_Breaks_Computer_Context,
	requests:       [dynamic]Request,
	allocator:      runtime.Allocator,
}

@(private = "file")
create_line_breaks_computer :: proc(
	data: rawptr,
	line_context: Line_Breaks_Computer_Context,
	font_info: Font_Info,
	tab_size, wrapping_column: int,
	wrapping_indent: Wrapping_Indent,
	word_break: Word_Break,
	wrap_on_escaped_line_feeds, use_two_cell_fullwidth_characters: bool,
) -> Line_Breaks_Computer {
	c := new(Computer)
	c.allocator = context.allocator
	c.requests.allocator = context.allocator
	c.factory = (^Monospace_Line_Breaks_Computer_Factory)(data)
	c.line_context = line_context
	c.settings = {
		classifier                        = &c.factory.classifier,
		tab_size                          = tab_size,
		first_line_break_column           = wrapping_column,
		columns_for_full_width_char       = font_info.typical_fullwidth_character_width / font_info.typical_halfwidth_character_width,
		font_info                         = font_info,
		wrapping_indent                   = wrapping_indent,
		is_keep_all                       = word_break == .Keep_All,
		wrap_on_escaped_line_feeds        = wrap_on_escaped_line_feeds,
		use_two_cell_fullwidth_characters = use_two_cell_fullwidth_characters,
	}
	return {
		data = c,
		add_request = proc(computer: rawptr, line_number: int, previous_line_break_data: ^Model_Line_Projection_Data) {
			append(&(^Computer)(computer).requests, Request{line_number, previous_line_break_data})
		},
		finalize = finalize,
	}
}

// Releases the computer.
@(private = "file")
finalize :: proc(computer: rawptr, allocator := context.allocator) -> []^Model_Line_Projection_Data {
	c := (^Computer)(computer)
	defer {
		delete(c.requests)
		free(c, c.allocator)
	}
	result := make([]^Model_Line_Projection_Data, len(c.requests), allocator)
	context.allocator = c.allocator
	for request, i in c.requests {
		injected := c.line_context.get_line_injected_text(c.line_context.data, request.line_number)
		text := c.line_context.get_line_content(c.line_context.data, request.line_number)
		wrap_line_feeds := c.wrap_on_escaped_line_feeds && base.text_includes(text, "\"") && base.text_includes(text, "\\n")
		previous := request.previous
		if previous != nil && previous.injection_options == nil && len(injected) == 0 && !wrap_line_feeds {
			result[i] = create_line_breaks_from_previous_line_breaks(c, previous, text)
		} else {
			result[i] = create_line_breaks(c, text, injected, wrap_line_feeds)
		}
	}
	return result
}

@(private = "file")
classify :: proc(c: ^Wrapping_Character_Classifier, char_code: int) -> Character_Class {
	if char_code < 0 do return .None
	if char_code < 256 do return c.ascii[char_code]
	switch char_code {
	case 0x3040 ..= 0x30FF, 0x3400 ..= 0x4DBF, 0x4E00 ..= 0x9FFF:
		// Hiragana and Katakana, CJK Unified Ideographs Extension A, CJK Unified Ideographs
		return .Break_Ideographic
	}
	return c.other[char_code]
}

@(private = "file")
char_at :: #force_inline proc(s: string16, i: int) -> int {return base.text_char_code_at(s, i)}

// Replaces the breaks by the ones in the scratch buffers of the factory.
@(private = "file")
store_breaks :: proc(f: ^Monospace_Line_Breaks_Computer_Factory, data: ^Model_Line_Projection_Data) {
	if len(data.break_offsets) != len(f.offsets) {
		delete(data.break_offsets)
		data.break_offsets = make([]int, len(f.offsets))
	}
	if len(data.break_offsets_visible_column) != len(f.columns) {
		delete(data.break_offsets_visible_column)
		data.break_offsets_visible_column = make([]f64, len(f.columns))
	}
	copy(data.break_offsets, f.offsets[:])
	copy(data.break_offsets_visible_column, f.columns[:])
}

// Returns `previous` with new breaks, or nil if the line does not have to be wrapped; then `previous` still belongs to the
// caller.
@(private = "file")
create_line_breaks_from_previous_line_breaks :: proc(
	c: ^Computer,
	previous: ^Model_Line_Projection_Data,
	line_text: string16,
) -> ^Model_Line_Projection_Data {
	if c.first_line_break_column == -1 do return nil
	length := len(line_text)
	if length <= 1 do return nil

	prev_offsets := previous.break_offsets
	prev_columns := previous.break_offsets_visible_column
	prev_len := len(prev_offsets)

	wrapped_text_indent_length := compute_wrapped_text_indent_length(c, line_text, nil)
	wrapped_line_break_column := f64(c.first_line_break_column - wrapped_text_indent_length)

	offsets, columns := &c.factory.offsets, &c.factory.columns
	clear(offsets)
	clear(columns)
	last_offset := 0
	last_column := 0.0
	breaking_column := f64(c.first_line_break_column)

	// Moves `index` to the previous break that is closest to `column`
	closest :: proc(prev_columns: []f64, index: int, column: f64) -> int {
		at := index
		best := abs(prev_columns[at] - column)
		for at + 1 < len(prev_columns) {
			distance := abs(prev_columns[at + 1] - column)
			if distance >= best do break
			best = distance
			at += 1
		}
		return at
	}
	prev_index := closest(prev_columns, 0, breaking_column)

	for prev_index < prev_len {
		// Allow for prev_index to be -1 (for the case where we hit a tab when walking backwards from the first break)
		prev_break_offset := prev_index < 0 ? 0 : prev_offsets[prev_index]
		prev_break_column := prev_index < 0 ? 0 : prev_columns[prev_index]
		if last_offset > prev_break_offset {
			prev_break_offset = last_offset
			prev_break_column = last_column
		}

		break_offset, forced_break_offset := 0, 0
		break_column, forced_break_column := 0.0, 0.0

		// initially, we search as much as possible to the right (if it fits)
		if prev_break_column <= breaking_column {
			visible_column := prev_break_column
			prev_char_code := prev_break_offset == 0 ? 0 : char_at(line_text, prev_break_offset - 1)
			prev_class := prev_break_offset == 0 ? Character_Class.None : classify(c.classifier, prev_char_code)
			entire_line_fits := true
			for i := prev_break_offset; i < length; i += 1 {
				char_start_offset := i
				char_code := char_at(line_text, i)
				class := Character_Class.None
				char_width := 2.0
				if base.is_high_surrogate(char_code) {
					// A surrogate pair must always be considered as a single unit, so it is never to be broken
					i += 1
				} else {
					class = classify(c.classifier, char_code)
					char_width = compute_char_width(c, char_code, visible_column)
				}

				if char_start_offset > last_offset && can_break(prev_char_code, prev_class, char_code, class, c.is_keep_all) {
					break_offset = char_start_offset
					break_column = visible_column
				}

				visible_column += char_width

				// check if adding character at `i` will go over the breaking column
				if visible_column > breaking_column {
					// We need to break at least before character at `i`:
					if char_start_offset > last_offset {
						forced_break_offset = char_start_offset
						forced_break_column = visible_column - char_width
					} else {
						// we need to advance at least by one character
						forced_break_offset = i + 1
						forced_break_column = visible_column
					}
					// Cannot break at `break_offset` => reset it if it was set
					if visible_column - break_column > wrapped_line_break_column do break_offset = 0
					entire_line_fits = false
					break
				}

				prev_char_code = char_code
				prev_class = class
			}

			if entire_line_fits {
				// there is no more need to break => stop the outer loop!
				if len(offsets) > 0 {
					// Add last segment, no need to assign to `last_offset` and `last_column`
					append(offsets, prev_offsets[prev_len - 1])
					append(columns, prev_columns[prev_len - 1])
				}
				break
			}
		}

		if break_offset == 0 {
			// must search left
			visible_column := prev_break_column
			char_code := char_at(line_text, prev_break_offset)
			class := classify(c.classifier, char_code)
			hit_a_tab_character := false
			for i := prev_break_offset - 1; i >= last_offset; i -= 1 {
				char_start_offset := i + 1
				prev_char_code := char_at(line_text, i)
				if prev_char_code == '\t' {
					// cannot determine the width of a tab when going backwards, so we must go forwards
					hit_a_tab_character = true
					break
				}

				prev_class := Character_Class.None
				prev_char_width := 2.0
				if base.is_low_surrogate(prev_char_code) {
					// A surrogate pair must always be considered as a single unit, so it is never to be broken
					i -= 1
				} else {
					prev_class = classify(c.classifier, prev_char_code)
					prev_char_width = base.is_full_width_character(prev_char_code) ? full_width_character_columns(c) : 1
				}

				if visible_column <= breaking_column {
					if forced_break_offset == 0 {
						forced_break_offset = char_start_offset
						forced_break_column = visible_column
					}
					if visible_column <= breaking_column - wrapped_line_break_column do break // went too far!
					if can_break(prev_char_code, prev_class, char_code, class, c.is_keep_all) {
						break_offset = char_start_offset
						break_column = visible_column
						break
					}
				}

				visible_column -= prev_char_width
				char_code = prev_char_code
				class = prev_class
			}

			if break_offset != 0 {
				remaining := wrapped_line_break_column - (forced_break_column - break_column)
				if remaining <= f64(c.tab_size) {
					code := char_at(line_text, forced_break_offset)
					// A surrogate pair must always be considered as a single unit, so it is never to be broken
					char_width := base.is_high_surrogate(code) ? 2 : compute_char_width(c, code, forced_break_column)
					// it is not worth it to break at break_offset, it just introduces an extra needless line!
					if remaining - char_width < 0 do break_offset = 0
				}
			}

			if hit_a_tab_character {
				// cannot determine the width of a tab when going backwards, so we must go forwards from the previous break
				prev_index -= 1
				continue
			}
		}

		if break_offset == 0 {
			// Could not find a good breaking point
			break_offset = forced_break_offset
			break_column = forced_break_column
		}

		if break_offset <= last_offset {
			// Make sure that we are advancing (at least one character)
			code := char_at(line_text, last_offset)
			if base.is_high_surrogate(code) {
				// A surrogate pair must always be considered as a single unit, so it is never to be broken
				break_offset = last_offset + 2
				break_column = last_column + 2
			} else {
				break_offset = last_offset + 1
				break_column = last_column + compute_char_width(c, code, last_column)
			}
		}

		last_offset = break_offset
		last_column = break_column
		append(offsets, break_offset)
		append(columns, break_column)
		breaking_column = break_column + wrapped_line_break_column

		for prev_index < 0 || (prev_index < prev_len && prev_columns[prev_index] < break_column) do prev_index += 1
		if prev_index < prev_len do prev_index = closest(prev_columns, prev_index, breaking_column)
	}

	if len(offsets) == 0 do return nil
	store_breaks(c.factory, previous)
	previous.wrapped_text_indent_length = wrapped_text_indent_length
	return previous
}

// The result is new and owned by the caller; nil = no wrapping and no injected text.
@(private = "file")
create_line_breaks :: proc(
	c: ^Computer,
	original_text: string16,
	injected_texts: []Line_Injected_Text,
	wrap_on_escaped_line_feeds: bool,
) -> ^Model_Line_Projection_Data {
	line_text := original_text
	fixed_width_ranges: []Fixed_Width_Injected_Text_Range
	if len(injected_texts) > 0 {
		line_text = line_injected_text_apply_injected_text(original_text, injected_texts, context.temp_allocator)
		fixed_width_ranges = line_injected_text_get_fixed_width_injected_text_ranges(injected_texts, context.temp_allocator)
	}
	offsets, columns := &c.factory.offsets, &c.factory.columns
	clear(offsets)
	clear(columns)

	new_data :: proc(
		c: ^Computer,
		injected_texts: []Line_Injected_Text,
		wrapped_text_indent_length: int,
	) -> ^Model_Line_Projection_Data {
		data := new(Model_Line_Projection_Data)
		if len(injected_texts) > 0 {
			data.injection_offsets = make([]int, len(injected_texts))
			data.injection_options = make([]^Injected_Text_Options, len(injected_texts))
			for t, i in injected_texts {
				data.injection_offsets[i] = t.column - 1
				data.injection_options[i] = t.options
			}
		}
		data.wrapped_text_indent_length = wrapped_text_indent_length
		store_breaks(c.factory, data)
		return data
	}

	length := len(line_text)
	if c.first_line_break_column == -1 || length <= 1 {
		if len(injected_texts) == 0 do return nil
		// Invalid `break_offsets_visible_column` are OK here because they will never be used: the line contains injected text
		append(offsets, length)
		return new_data(c, injected_texts, 0)
	}

	wrapped_text_indent_length := compute_wrapped_text_indent_length(c, line_text, fixed_width_ranges)

	// The wrapping decision is taken in pixels, because injected text can request an arbitrary width via `width_in_em` which
	// does not map to a whole number of columns.
	halfwidth := c.font_info.typical_halfwidth_character_width
	wrapped_line_break_pixel_width := f64(c.first_line_break_column - wrapped_text_indent_length) * halfwidth

	break_offset := 0
	break_column := 0.0
	break_pixel_width := 0.0
	breaking_pixel_width := f64(c.first_line_break_column) * halfwidth
	fixed_index := 0

	prev_char_code: int
	prev_class: Character_Class
	visible_column: f64
	line_pixel_width: f64
	start_offset: int
	if len(fixed_width_ranges) > 0 && fixed_width_ranges[0].start_offset == 0 {
		first := fixed_width_ranges[0]
		visible_column = compute_fixed_width_range_column_width(c, line_text, first, 0)
		line_pixel_width = first.width_in_em * c.font_info.font_size
		start_offset = first.end_offset
		fixed_index += 1
	} else {
		prev_char_code = char_at(line_text, 0)
		visible_column = compute_char_width(c, prev_char_code, 0)
		line_pixel_width = compute_char_pixel_width(c, prev_char_code, 0)
		start_offset = 1
		if base.is_high_surrogate(prev_char_code) {
			// A surrogate pair must always be considered as a single unit, so it is never to be broken
			visible_column += 1
			line_pixel_width += halfwidth
			prev_char_code = char_at(line_text, 1)
			start_offset += 1
		}
		prev_class = classify(c.classifier, prev_char_code)
	}

	for i := start_offset; i < length; i += 1 {
		char_start_offset := i
		char_code := char_at(line_text, i)
		class := Character_Class.None
		char_width, char_pixel_width: f64
		wrap_escaped_line_feed := false

		if fixed_index < len(fixed_width_ranges) && fixed_width_ranges[fixed_index].start_offset == i {
			range := fixed_width_ranges[fixed_index]
			char_code = 0
			char_width = compute_fixed_width_range_column_width(c, line_text, range, visible_column)
			char_pixel_width = range.width_in_em * c.font_info.font_size
			i = range.end_offset - 1
			fixed_index += 1
		} else if base.is_high_surrogate(char_code) {
			// A surrogate pair must always be considered as a single unit, so it is never to be broken
			i += 1
			char_width = 2
			char_pixel_width = 2 * halfwidth
		} else {
			class = classify(c.classifier, char_code)
			char_width = compute_char_width(c, char_code, visible_column)
			char_pixel_width = compute_char_pixel_width(c, char_code, visible_column)
		}

		// literal \n shall trigger a softwrap
		wrap_escaped_line_feed = wrap_on_escaped_line_feeds && is_escaped_line_break_at_position(line_text, char_start_offset)
		if wrap_escaped_line_feed || can_break(prev_char_code, prev_class, char_code, class, c.is_keep_all) {
			break_offset = char_start_offset
			break_column = visible_column
			break_pixel_width = line_pixel_width
		}

		visible_column += char_width
		line_pixel_width += char_pixel_width

		// check if adding character at `i` will go over the breaking width
		if line_pixel_width > breaking_pixel_width || wrap_escaped_line_feed {
			// We need to break at least before character at `i`:
			if break_offset == 0 || line_pixel_width - break_pixel_width > wrapped_line_break_pixel_width {
				// Cannot break at `break_offset`, must break at `i`
				break_offset = char_start_offset
				break_column = visible_column - char_width
				break_pixel_width = line_pixel_width - char_pixel_width
			}

			current_line_start_offset := len(offsets) > 0 ? offsets[len(offsets) - 1] : 0
			if break_offset > current_line_start_offset {
				// Breaking at the start of the current output line would emit an empty line, which happens when an oversized leading
				// width-only injection cannot fit before the first character. In that case keep the content on the current line and
				// defer the break.
				append(offsets, break_offset)
				append(columns, break_column)
				breaking_pixel_width = break_pixel_width + wrapped_line_break_pixel_width
				break_offset = 0
			}
		}

		prev_char_code = char_code
		prev_class = class
	}

	if len(offsets) == 0 && len(injected_texts) == 0 do return nil

	// Add last segment
	append(offsets, length)
	append(columns, visible_column)
	return new_data(c, injected_texts, wrapped_text_indent_length)
}

@(private = "file")
tab_character_width :: proc(visible_column: f64, tab_size: int) -> f64 {
	return f64(tab_size) - math.mod(visible_column, f64(tab_size))
}

@(private = "file")
compute_char_width :: proc(c: ^Computer, char_code: int, visible_column: f64) -> f64 {
	if char_code == '\t' do return tab_character_width(visible_column, c.tab_size)
	if base.is_full_width_character(char_code) do return full_width_character_columns(c)
	// when using `editor.renderControlCharacters`, the substitutions are often wide
	if char_code >= 0 && char_code < 32 do return c.columns_for_full_width_char
	return 1
}

// The number of columns a full-width character occupies: exactly two cells when full-width characters are forced into two
// monospace cells, otherwise the ratio measured from the font.
@(private = "file")
full_width_character_columns :: proc(c: ^Computer) -> f64 {
	return c.use_two_cell_fullwidth_characters ? 2 : c.columns_for_full_width_char
}

// The width in pixels a character occupies. Used for the wrapping decision, which must reason in real widths because injected
// text can request an arbitrary width via `width_in_em`.
@(private = "file")
compute_char_pixel_width :: proc(c: ^Computer, char_code: int, visible_column: f64) -> f64 {
	halfwidth := c.font_info.typical_halfwidth_character_width
	fullwidth := c.font_info.typical_fullwidth_character_width
	if char_code == '\t' do return tab_character_width(visible_column, c.tab_size) * halfwidth
	if base.is_full_width_character(char_code) do return c.use_two_cell_fullwidth_characters ? 2 * halfwidth : fullwidth
	// when using `editor.renderControlCharacters`, the substitutions are often wide
	if char_code >= 0 && char_code < 32 do return fullwidth
	return halfwidth
}

// The number of columns the characters of a fixed width injected text range occupy, which is 0 for a width-only injection.
// `width_in_em` is deliberately ignored here: `visible_column` only drives tab expansion, which must stay in sync with the line
// rendering, and the rendering does not know about `width_in_em`.
@(private = "file")
compute_fixed_width_range_column_width :: proc(
	c: ^Computer,
	line_text: string16,
	range: Fixed_Width_Injected_Text_Range,
	visible_column: f64,
) -> f64 {
	width := 0.0
	for i in range.start_offset ..< range.end_offset {
		width += compute_char_width(c, char_at(line_text, i), visible_column + width)
	}
	return width
}

// Checks if the current position in the text should trigger a soft wrap due to escaped line feeds.
// This handles the wrap_on_escaped_line_feeds feature which allows \n sequences in strings to trigger wrapping.
@(private = "file")
is_escaped_line_break_at_position :: proc(line_text: string16, i: int) -> bool {
	if i < 2 || char_at(line_text, i - 1) != 'n' do return false
	// Check if there's an odd number of backslashes
	escape_count := 0
	for j := i - 2; j >= 0; j -= 1 {
		if char_at(line_text, j) != '\\' do return escape_count % 2 == 1
		escape_count += 1
	}
	return false
}

// Kinsoku Shori : Don't break after a leading character, like an open bracket
// Kinsoku Shori : Don't break before a trailing character, like a period
@(private = "file")
can_break :: proc(prev_char_code: int, prev_class: Character_Class, char_code: int, class: Character_Class, is_keep_all: bool) -> bool {
	if char_code == ' ' do return false
	return(
		(prev_class == .Break_After && class != .Break_After) || // break at the end of multiple BREAK_AFTER
		(prev_class != .Break_Before && class == .Break_Before) || // break at the start of multiple BREAK_BEFORE
		(!is_keep_all && prev_class == .Break_Ideographic && class != .Break_After) ||
		(!is_keep_all && class == .Break_Ideographic && prev_class != .Break_Before) \
	)
}

@(private = "file")
compute_wrapped_text_indent_length :: proc(
	c: ^Computer,
	line_text: string16,
	fixed_width_ranges: []Fixed_Width_Injected_Text_Range,
) -> int {
	if c.wrapping_indent == .None do return 0
	first_non_whitespace_index := base.first_non_whitespace_index(line_text)
	if first_non_whitespace_index == -1 do return 0

	// Track existing indent
	indent := 0
	for i in 0 ..< first_non_whitespace_index {
		if len(fixed_width_ranges) > 0 && fixed_width_ranges[0].start_offset == i do break
		indent += char_at(line_text, i) == '\t' ? c.tab_size - indent % c.tab_size : 1
	}

	// Increase indent of continuation lines, if desired
	additional_tabs := 0
	#partial switch c.wrapping_indent {
	case .Indent: additional_tabs = 1
	case .Deep_Indent: additional_tabs = 2
	}
	for _ in 0 ..< additional_tabs do indent += c.tab_size - indent % c.tab_size

	// Force sticking to beginning of line if no character would fit except for the indentation
	if f64(indent) + full_width_character_columns(c) > f64(c.first_line_break_column) do return 0
	return indent
}
