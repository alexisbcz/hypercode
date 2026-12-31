// Ported from vscode/src/vs/editor/browser/view/domLineBreaksComputer.ts (MIT)
//
// Finds where lines wrap by laying them out: the text goes into hidden blocks of the right width, and the vertical position of the
// characters tells on which line they ended up.
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"

// The `dom_line_breaks_computer_factory` of view_model_create. `doc` is borrowed and must outlive the factory.
dom_line_breaks_computer_factory_create :: proc(doc: ^dom.Document) -> ec.Line_Breaks_Computer_Factory {
	return {data = doc, create_line_breaks_computer = create_line_breaks_computer}
}

@(private = "file")
Computer :: struct {
	doc:                               ^dom.Document,
	line_context:                      ec.Line_Breaks_Computer_Context,
	font_info:                         ec.Font_Info,
	tab_size:                          int,
	wrapping_column:                   int,
	wrapping_indent:                   ec.Wrapping_Indent,
	word_break:                        ec.Word_Break,
	use_two_cell_fullwidth_characters: bool,
	line_numbers:                      [dynamic]int,
	allocator:                         runtime.Allocator,
}

@(private = "file")
create_line_breaks_computer :: proc(
	data: rawptr,
	line_context: ec.Line_Breaks_Computer_Context,
	font_info: ec.Font_Info,
	tab_size, wrapping_column: int,
	wrapping_indent: ec.Wrapping_Indent,
	word_break: ec.Word_Break,
	_, use_two_cell_fullwidth_characters: bool,
) -> ec.Line_Breaks_Computer {
	c := new(Computer)
	c^ = {
		doc                               = cast(^dom.Document)data,
		line_context                      = line_context,
		font_info                         = font_info,
		tab_size                          = tab_size,
		wrapping_column                   = wrapping_column,
		wrapping_indent                   = wrapping_indent,
		word_break                        = word_break,
		use_two_cell_fullwidth_characters = use_two_cell_fullwidth_characters,
		allocator                         = context.allocator,
	}
	c.line_numbers.allocator = context.allocator
	return {
		data = c,
		add_request = proc(data: rawptr, line_number: int, previous: ^ec.Model_Line_Projection_Data) {
			self := cast(^Computer)data
			append(&self.line_numbers, line_number)
			ec.model_line_projection_data_destroy(previous, self.allocator)
		},
		finalize = proc(data: rawptr, allocator := context.allocator) -> []^ec.Model_Line_Projection_Data {
			self := cast(^Computer)data
			result := make([]^ec.Model_Line_Projection_Data, len(self.line_numbers), allocator)
			context.allocator = self.allocator
			create_line_breaks(self, result)
			delete(self.line_numbers)
			free(self)
			return result
		},
	}
}

@(private = "file")
injections :: proc(d: ^ec.Model_Line_Projection_Data, injected: []ec.Line_Injected_Text) {
	if len(injected) == 0 do return
	d.injection_offsets = make([]int, len(injected))
	d.injection_options = make([]^ec.Injected_Text_Options, len(injected))
	for t, i in injected do d.injection_offsets[i], d.injection_options[i] = t.column - 1, t.options
}

@(private = "file")
create_empty_line_break_with_possibly_injected_text :: proc(c: ^Computer, line_number: int) -> ^ec.Model_Line_Projection_Data {
	injected := c.line_context.get_line_injected_text(c.line_context.data, line_number)
	if len(injected) == 0 do return nil
	d := new(ec.Model_Line_Projection_Data)
	injections(d, injected)
	content := c.line_context.get_line_content(c.line_context.data, line_number)
	// no `break_offsets_visible_column`: it is never used if the line contains injected text
	d.break_offsets = make([]int, 1)
	d.break_offsets[0] = len(ec.line_injected_text_apply_injected_text(content, injected, context.temp_allocator))
	return d
}

@(private = "file")
Rendered_Line :: struct {
	first_non_whitespace_index: int,
	wrapped_text_indent_length: int,
	content:                    string16,
	char_offsets:               []int,
	span_start_offsets:         []int,
	visible_columns:            []int,
}

@(private = "file")
create_line_breaks :: proc(c: ^Computer, result: []^ec.Model_Line_Projection_Data) {
	if c.wrapping_column == -1 {
		for line_number, i in c.line_numbers do result[i] = create_empty_line_break_with_possibly_injected_text(c, line_number)
		return
	}
	if len(result) == 0 do return

	font_info := &c.font_info
	overall_width := vp_round(f64(c.wrapping_column) * font_info.typical_halfwidth_character_width)
	additional_indent := 2 if c.wrapping_indent == .Deep_Indent else 1 if c.wrapping_indent == .Indent else 0
	additional_indent_size := c.tab_size * additional_indent
	additional_indent_length := math.ceil(font_info.space_width * f64(additional_indent_size))
	// Stretching full-width characters to two cells makes their width independent of the font, so the
	// width the font reports for them must not be used anywhere below. 0 = not stretched.
	fullwidth_character_width := 2 * font_info.space_width if c.use_two_cell_fullwidth_characters else 0

	container := vp_div(c.doc)
	apply_font_info(container, c.font_info)
	rendered := make([]Rendered_Line, len(result), context.temp_allocator)
	b := dom.build_begin(c.doc)
	for line_number, line_index in c.line_numbers {
		injected := c.line_context.get_line_injected_text(c.line_context.data, line_number)
		fixed_width_ranges := ec.line_injected_text_get_fixed_width_injected_text_ranges(injected, context.temp_allocator)
		raw_content := c.line_context.get_line_content(c.line_context.data, line_number)
		line_content := ec.line_injected_text_apply_injected_text(raw_content, injected, context.temp_allocator)
		units := base.text_units(line_content)

		first_non_whitespace_index, wrapped_text_indent_length := 0, 0
		width := overall_width
		if c.wrapping_indent != .None {
			first_non_whitespace_index = base.first_non_whitespace_index(line_content)
			if first_non_whitespace_index == -1 {
				first_non_whitespace_index = 0 // all whitespace line
			} else {
				// Track existing indent
				for i in 0 ..< first_non_whitespace_index {
					if len(fixed_width_ranges) > 0 && fixed_width_ranges[0].start_offset == i {
						first_non_whitespace_index = i
						break
					}
					wrapped_text_indent_length += c.tab_size - wrapped_text_indent_length % c.tab_size if units[i] == '\t' else 1
				}
				indent_width := math.ceil(font_info.space_width * f64(wrapped_text_indent_length))
				// Force sticking to beginning of line if no character would fit except for the indentation
				one_character := fullwidth_character_width if fullwidth_character_width != 0 else font_info.typical_fullwidth_character_width
				if indent_width + one_character > overall_width {
					first_non_whitespace_index = 0
					wrapped_text_indent_length = 0
				} else {
					width = overall_width - indent_width
				}
			}
		}
		if first_non_whitespace_index != 0 {
			for &r in fixed_width_ranges {
				r.start_offset = max(0, r.start_offset - first_non_whitespace_index)
				r.end_offset -= first_non_whitespace_index
			}
		}
		r := &rendered[line_index]
		r.first_non_whitespace_index = first_non_whitespace_index
		r.wrapped_text_indent_length = wrapped_text_indent_length
		r.content = line_content[first_non_whitespace_index:]
		render_line(r, c.tab_size, width, &b, additional_indent_length, fixed_width_ranges, fullwidth_character_width)
	}
	lines := dom.build_append_to(&b, container)

	dom.style_set(container, .Position, "absolute")
	dom.style_set_px(container, .Top, 10000)
	if c.word_break == .Keep_All {
		dom.style_set(container, .Word_Break, "keep-all")
		dom.style_set(container, .Overflow_Wrap, "anywhere")
	} else {
		dom.style_set(container, .Word_Break, "inherit")
		dom.style_set(container, .Overflow_Wrap, "break-word")
	}
	dom.append_child(c.doc.body, container)

	for line_number, i in c.line_numbers {
		r := &rendered[i]
		break_offsets, ok := read_line_breaks(lines[i], r)
		if !ok {
			result[i] = create_empty_line_break_with_possibly_injected_text(c, line_number)
			continue
		}
		d := new(ec.Model_Line_Projection_Data)
		d.break_offsets = make([]int, len(break_offsets))
		d.break_offsets_visible_column = make([]f64, len(break_offsets))
		for offset, j in break_offsets {
			// The offsets are relative to the rendered content, make them absolute again
			d.break_offsets[j] = offset + r.first_non_whitespace_index
			d.break_offsets_visible_column[j] = f64(r.visible_columns[offset])
		}
		d.wrapped_text_indent_length = r.wrapped_text_indent_length + additional_indent_size
		injections(d, c.line_context.get_line_injected_text(c.line_context.data, line_number))
		result[i] = d
	}
	dom.destroy(container)
}

@(private = "file")
SPAN_MODULO_LIMIT :: 16384

// Adds a block with the text to the builder. Text is collected per span, because every text node must be made at once.
@(private = "file")
render_line :: proc(
	r: ^Rendered_Line,
	tab_size: int,
	width: f64,
	b: ^dom.Builder,
	wrapping_indent_length: f64,
	fixed_width_ranges: []ec.Fixed_Width_Injected_Text_Range,
	fullwidth_character_width: f64,
) {
	Spans :: struct {
		b:             ^dom.Builder,
		text:          [dynamic]u16,
		start_offsets: [dynamic]int,
		is_open:       bool,
	}
	open :: proc(s: ^Spans, char_offset: int) {
		dom.build_open(s.b, "span")
		append(&s.start_offsets, char_offset)
		s.is_open = true
	}
	close :: proc(s: ^Spans) {
		if !s.is_open do return
		if len(s.text) > 0 do dom.build_text(s.b, string16(s.text[:]))
		clear(&s.text)
		dom.build_close(s.b)
		s.is_open = false
	}
	open_fixed_width :: proc(s: ^Spans, char_offset: int, width_in_em: f64) {
		open(s, char_offset)
		dom.build_style(s.b, .Display, "inline-block")
		dom.build_style(s.b, .Box_Sizing, "border-box")
		dom.build_style(s.b, .White_Space, "nowrap")
		dom.build_style(s.b, .Width, fmt.tprintf("%vem", width_in_em))
	}

	dom.build_open(b, "div")
	if wrapping_indent_length != 0 {
		dom.build_style_px(b, .Text_Indent, -wrapping_indent_length)
		dom.build_style_px(b, .Padding_Left, wrapping_indent_length)
		dom.build_style(b, .Box_Sizing, "border-box")
	}
	dom.build_style_px(b, .Width, width)

	units := base.text_units(r.content)
	length := len(units)
	visible_column := r.wrapped_text_indent_length
	char_offset := 0
	r.char_offsets = make([]int, length + 1, context.temp_allocator)
	r.visible_columns = make([]int, length + 1, context.temp_allocator)
	s := Spans{b = b}
	s.text.allocator = context.temp_allocator
	s.start_offsets.allocator = context.temp_allocator
	rest := fixed_width_ranges // not yet passed

	open(&s, 0)
	for char_code, char_index in units {
		is_full_width_character := fullwidth_character_width != 0 && base.is_full_width_character(int(char_code))
		if len(rest) > 0 && rest[0].start_offset == char_index {
			close(&s)
			// Injected text that only reserves horizontal space covers no character, so it gets a span of
			// its own. Rendering it inside the span of the character below would make that character fixed
			// width as well. Several such injections can sit at the same offset.
			for len(rest) > 0 && rest[0].start_offset == char_index && rest[0].end_offset == char_index {
				open_fixed_width(&s, char_offset, rest[0].width_in_em)
				close(&s)
				rest = rest[1:]
			}
			// The character below goes into a fixed width span if one still covers it, a normal one
			// otherwise. At most one such range can start here: injections at the same column are laid
			// out one after the other, so only an empty one leaves the next starting at the same offset.
			if len(rest) > 0 && rest[0].start_offset == char_index do open_fixed_width(&s, char_offset, rest[0].width_in_em)
			else do open(&s, char_offset)
		} else if is_full_width_character {
			close(&s)
			open(&s, char_offset)
			dom.set_class_name(b.at, "mtkfullwidth")
			dom.build_style_px(b, .Width, fullwidth_character_width)
		} else if !s.is_open {
			open(&s, char_offset)
		} else if (len(rest) == 0 || char_index < rest[0].start_offset) && char_index != 0 && char_index % SPAN_MODULO_LIMIT == 0 {
			close(&s)
			open(&s, char_offset)
		}

		r.char_offsets[char_index] = char_offset
		r.visible_columns[char_index] = visible_column
		produced_characters, char_width := 1, 1
		if is_full_width_character {
			append(&s.text, char_code)
			char_width = 2
			close(&s)
		} else {
			switch char_code {
			case '\t':
				produced_characters = tab_size - visible_column % tab_size
				char_width = produced_characters
				for _ in 1 ..< produced_characters do append(&s.text, 0xA0) // &nbsp;
				append(&s.text, ' ')
			case ' ':
				append(&s.text, 0xA0 if char_index + 1 < length && units[char_index + 1] == ' ' else ' ')
			case 0:
				append(&s.text, 0xFFFD) // what `&#00;` parses to
			case 0xFEFF, 0x2028, 0x2029, 0x85:
				// BOM, LINE SEPARATOR, PARAGRAPH SEPARATOR, NEXT LINE
				append(&s.text, 0xFFFD)
			case:
				if base.is_full_width_character(int(char_code)) do char_width += 1
				append(&s.text, 9216 + char_code if char_code < 32 else char_code)
			}
		}
		char_offset += produced_characters
		visible_column += char_width

		// A range that covers no character has already been closed above, and must not be consumed here:
		// its end is its start, so this condition would hold one character too early.
		if len(rest) > 0 && rest[0].start_offset < rest[0].end_offset && char_index + 1 == rest[0].end_offset {
			close(&s)
			rest = rest[1:]
		}
	}
	close(&s)
	// A spacing-only injection at the very end of the line is left out on purpose: nothing follows it,
	// so it cannot move a break point. The monospace computer ignores it for the same reason.
	r.char_offsets[length] = char_offset
	r.visible_columns[length] = visible_column
	r.span_start_offsets = s.start_offsets[:]
	dom.build_close(b)
}

@(private = "file")
Reader :: struct {
	using line: ^Rendered_Line,
	spans:      []^dom.Element,
	result:     [dynamic]int,
}

// `ok` is false for a line without breaks. The result is in the temporary allocator.
@(private = "file")
read_line_breaks :: proc(line_dom_node: ^dom.Element, line: ^Rendered_Line) -> (break_offsets: []int, ok: bool) {
	length := len(line.content)
	if length <= 1 do return
	r := Reader {
		line  = line,
		spans = make([]^dom.Element, line_dom_node.child_count, context.temp_allocator),
	}
	r.result.allocator = context.temp_allocator
	i := 0
	for n := line_dom_node.first; n != nil; n = n.next {
		r.spans[i] = n
		i += 1
	}

	low_top, low_ok := read_line_top(&r, 0)
	high_top, high_ok := read_line_top(&r, length - 1)
	if !low_ok || !high_ok {
		log.error("No character of the line has client rects")
		return
	}
	discover_breaks(&r, 0, low_top, length - 1, high_top)
	if len(r.result) == 0 do return
	append(&r.result, length)
	return r.result[:], true
}

@(private = "file")
discover_breaks :: proc(r: ^Reader, low: int, low_top: f64, high: int, high_top: f64) {
	if low == high do return
	if abs(low_top - high_top) <= 0.1 do return // same line
	// there is at least one line break between these two offsets
	if low + 1 == high {
		// the two characters are adjacent, so the line break must be exactly between them
		append(&r.result, high)
		return
	}
	mid := low + (high - low) / 2
	mid_top, _ := read_line_top(r, mid) // some character has rects, so this cannot fail
	discover_breaks(r, low, low_top, mid, mid_top)
	discover_breaks(r, mid, mid_top, high, high_top)
}

// The top of the line that the character at `char_index` is on. Whitespace that is collapsed where a line wraps, such as a space in a
// span of its own next to injected text that only reserves horizontal space, has no client rects. It stays on the line of the character
// before it.
@(private = "file")
read_line_top :: proc(r: ^Reader, char_index: int) -> (top: f64, ok: bool) {
	for i := char_index; i >= 0; i -= 1 {
		if top, ok = read_client_rect_top(r, i); ok do return
	}
	for i in char_index + 1 ..< len(r.char_offsets) - 1 {
		if top, ok = read_client_rect_top(r, i); ok do return
	}
	return
}

@(private = "file")
read_client_rect_top :: proc(r: ^Reader, char_index: int) -> (top: f64, ok: bool) {
	// A character lies within the text of a single span. Ending the range in the span of the next
	// character instead would take in the spans between them, such as those of injected text that only
	// reserves horizontal space, whose boxes do not sit where the text does.
	start_offset, end_offset := r.char_offsets[char_index], r.char_offsets[char_index + 1]
	low, high := 0, len(r.span_start_offsets)
	for low < high {
		mid := (low + high) / 2
		if r.span_start_offsets[mid] <= start_offset do low = mid + 1
		else do high = mid
	}
	text := r.spans[low - 1].first
	span_start := r.span_start_offsets[low - 1]
	rects := dom.get_range_client_rects(dom.range_of_text(text, start_offset - span_start, end_offset - span_start))
	if len(rects) == 0 do return
	return rects[0].y, true
}
