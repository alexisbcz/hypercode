// Ported from vscode/src/vs/editor/browser/viewParts/viewLines/viewLine.ts (MIT)
//
// The row of a line is `<div class="view-line"><span>` with one <span> per run of the renderer in it. A line keeps a copy of what it was
// rendered from, so a row whose input did not change is neither built nor shaped again.
//
// Of `canUseFastRenderedViewLine` the native case is ported, of the slow lines the variant without the WebKit workaround.
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

VIEW_LINE_CLASS_NAME :: "view-line"

@(private = "file")
monospace_assumptions_are_valid := true

// Rounding errors occur with long lines, so the purely multiplication based method is only viable for short lines. For longer lines, we
// look up the real position of every 300th character and use multiplication based on that. See microsoft/vscode#33178
@(private = "file")
MAX_MONOSPACE_DISTANCE :: 300

// `IRenderedViewLine`
@(private = "file")
Rendered_Kind :: enum u8 {
	None,
	Fast, // only regular ASCII in a monospace font: positions are computed
	Slow, // positions are read from the row
}

View_Line :: struct {
	options:                   ^View_Line_Options, // borrowed from the View_Lines, the same for all lines
	is_maybe_invalid:          bool,
	kind:                      Rendered_Kind,
	dom_node:                  ^dom.Element, // the row; destroyed by the collection
	input:                     ec.Render_Line_Input, // points into input_memory
	input_memory:              []u8,
	character_mapping:         ec.Character_Mapping,
	cached_width:              f64, // -1 = unknown
	// Pixel offsets, -1 = unknown. Fast: of the key columns. Slow: of every column, only if the line has no right-to-left text.
	pixel_offset_cache:        [dynamic]f32,
	has_pixel_offset_cache:    bool,
	is_whitespace_only:        bool,
	contains_foreign_elements: ec.Foreign_Element_Type,
}

view_line_create :: proc(options: ^View_Line_Options) -> ^View_Line {
	l := new(View_Line, runtime.heap_allocator())
	l.options = options
	l.is_maybe_invalid = true
	l.cached_width = -1
	l.character_mapping.columns.allocator = runtime.heap_allocator()
	l.pixel_offset_cache.allocator = runtime.heap_allocator()
	return l
}

view_line_destroy :: proc(l: ^View_Line) {
	delete(l.input_memory, runtime.heap_allocator())
	delete(l.character_mapping.columns)
	delete(l.pixel_offset_cache)
	free(l, runtime.heap_allocator())
}

// --- begin IVisibleLineData

view_line_on_selection_changed :: proc(l: ^View_Line) -> bool {
	if platform.is_high_contrast(l.options.theme_type) || l.kind != .None && l.input.render_whitespace == .Selection {
		l.is_maybe_invalid = true
		return true
	}
	return false
}

// The class of a token: `TokenMetadata.getClassNameFromMetadata`. The rules are in tokens_css.odin.
@(private = "file")
token_class_names: map[u32]string

@(private = "file")
token_class_name :: proc(metadata: u32) -> string {
	key := metadata & (ec.METADATA_FOREGROUND_MASK | ec.METADATA_FONT_STYLE_MASK)
	if name, ok := token_class_names[key]; ok do return name
	if token_class_names == nil do token_class_names = make(map[u32]string, 64, runtime.heap_allocator())
	p := ec.token_metadata_get_presentation(metadata)
	name := fmt.aprintf(
		"mtk%d%s%s%s%s",
		int(p.foreground),
		" mtki" if p.italic else "",
		" mtkb" if p.bold else "",
		" mtku" if p.underline else "",
		" mtks" if p.strikethrough else "",
		allocator = runtime.heap_allocator(),
	)
	token_class_names[key] = name
	return name
}

// The spans of a rendered line, as children of the open element.
view_line_build_runs :: proc(output: ^ec.Render_Line_Output, b: ^dom.Builder) {
	for run in output.runs {
		class := run.class_name
		if run.has_token {
			class = token_class_name(run.token_metadata)
			if run.class_name != "" do class = fmt.tprintf("%s %s", class, run.class_name)
		}
		if run.width == 0 && .Isolate_Bidi not_in run.flags {
			dom.build_span(b, class, ec.render_line_run_text(output, run))
			continue
		}
		@(static) span: dom.Atom
		if span == 0 do span = dom.atom("span")
		dom.build_open_atom(b, span, class)
		if run.width != 0 do dom.build_style_px(b, .Width, run.width)
		if .Isolate_Bidi in run.flags do dom.build_style(b, .Unicode_Bidi, "isolate")
		if run.text_end > run.text_start do dom.build_text(b, ec.render_line_run_text(output, run))
		dom.build_close(b)
	}
}

// Copies the tokens of the line out of the tokens of its model line, so that inputs can be compared and kept without the latter.
@(private = "file")
flatten_tokens :: proc(t: ec.View_Line_Tokens, content: string16) -> ec.View_Line_Tokens {
	count := ec.view_line_tokens_get_count(t)
	tokens := make([]u32, 2 * count, context.temp_allocator)
	for i in 0 ..< count {
		tokens[2 * i] = u32(ec.view_line_tokens_get_end_offset(t, i))
		tokens[2 * i + 1] = ec.view_line_tokens_get_metadata(t, i)
	}
	return {
		source = {tokens = tokens, text = content, language_id_codec = t.source.language_id_codec},
		count = count,
		end_offset = len(content),
	}
}

// Copies everything that the input borrows into one block.
@(private = "file")
retain_input :: proc(l: ^View_Line, input: ec.Render_Line_Input) {
	align :: proc(n: int) -> int {return mem.align_forward_int(n, 8)}
	selections, has_selections := input.selections_on_line.?
	size := align(len(input.line_content) * 2) + align(len(input.line_tokens.source.tokens) * 4)
	size += align(len(input.line_decorations) * size_of(ec.Line_Decoration)) + len(selections) * size_of(ec.Offset_Range)
	for d in input.line_decorations do size += len(d.class_name)

	memory, _ := runtime.make_aligned([]u8, size, 8, runtime.heap_allocator())
	at := 0
	put :: proc(memory: []u8, at: ^int, items: []$T) -> []T {
		copied := ([^]T)(raw_data(memory)[at^:])[:len(items)]
		copy(copied, items)
		at^ = mem.align_forward_int(at^ + len(items) * size_of(T), 8)
		return copied
	}
	kept := input
	kept.line_content = string16(put(memory, &at, base.text_units(input.line_content)))
	kept.line_tokens.source.tokens = put(memory, &at, input.line_tokens.source.tokens)
	kept.line_tokens.source.text = kept.line_content
	kept.line_decorations = put(memory, &at, input.line_decorations)
	if has_selections do kept.selections_on_line = put(memory, &at, selections)
	at = size
	for &d in kept.line_decorations {
		at -= len(d.class_name)
		copy(memory[at:], d.class_name)
		d.class_name = string(memory[at:at + len(d.class_name)])
	}
	delete(l.input_memory, runtime.heap_allocator())
	l.input, l.input_memory = kept, memory
}

view_line_render_line :: proc(
	l: ^View_Line,
	line_number: int,
	delta_top, line_height: f64,
	viewport_data: ^ec.Viewport_Data,
	b: ^dom.Builder,
) -> bool {
	if !l.is_maybe_invalid do return false // it appears that nothing relevant has changed
	l.is_maybe_invalid = false

	line_data := ec.viewport_data_get_view_line_rendering_data(viewport_data, line_number, context.temp_allocator)
	options := l.options
	is_high_contrast := platform.is_high_contrast(options.theme_type)
	decorations := make([dynamic]ec.Line_Decoration, context.temp_allocator)
	append(&decorations, ..ec.line_decoration_filter(line_data.inline_decorations, line_number, line_data.min_column, line_data.max_column, context.temp_allocator))
	render_whitespace := options.render_whitespace if options.experimental_whitespace_rendering == .Off else .None

	// Only send selection information when needed for rendering whitespace
	selections_on_line := make([dynamic]ec.Offset_Range, context.temp_allocator)
	if is_high_contrast || render_whitespace == .Selection {
		for selection in viewport_data.selections {
			if selection.end_line_number < line_number || selection.start_line_number > line_number do continue
			start_column := selection.start_column if selection.start_line_number == line_number else line_data.min_column
			end_column := selection.end_column if selection.end_line_number == line_number else line_data.max_column
			if start_column >= end_column do continue
			if is_high_contrast do append(&decorations, ec.Line_Decoration{start_column, end_column, "inline-selected-text", .Regular})
			if render_whitespace == .Selection do append(&selections_on_line, ec.Offset_Range{start_column - 1, end_column - 1})
		}
	}

	input := ec.Render_Line_Input {
		use_monospace_optimizations = options.use_monospace_optimizations,
		can_use_halfwidth_rightwards_arrow = options.can_use_halfwidth_rightwards_arrow,
		line_content = line_data.content,
		continues_with_wrapped_line = line_data.continues_with_wrapped_line,
		is_basic_ascii = line_data.is_basic_ascii,
		contains_rtl = line_data.contains_rtl,
		faux_indent_length = line_data.min_column - 1,
		line_tokens = flatten_tokens(line_data.tokens, line_data.content),
		line_decorations = decorations[:],
		tab_size = line_data.tab_size,
		start_visible_column = line_data.start_visible_column,
		space_width = options.space_width,
		middot_width = options.middot_width,
		wsmiddot_width = options.wsmiddot_width,
		stop_rendering_line_after = options.stop_rendering_line_after,
		render_whitespace = render_whitespace,
		render_control_characters = options.render_control_characters,
		font_ligatures = options.font_ligatures != ec.FONT_LIGATURES_OFF,
		text_direction = line_data.text_direction,
		vertical_scrollbar_size = f64(options.vertical_scrollbar_size),
		render_new_line_when_empty = false,
		use_two_cell_fullwidth_characters = options.use_two_cell_fullwidth_characters,
	}
	if len(selections_on_line) > 0 do input.selections_on_line = selections_on_line[:]
	ec.render_line_input_resolve(&input)
	// no need to do anything if we have the same render input
	if l.kind != .None && ec.render_line_input_equals(&l.input, &input) do return false
	retain_input(l, input)

	@(static) output: ec.Render_Line_Output
	if output.runs.allocator.procedure == nil {
		heap := runtime.heap_allocator()
		output.runs.allocator, output.text.allocator, output.class_names.allocator = heap, heap, heap
		output.character_mapping.columns.allocator = heap
	}
	ec.render_view_line(&input, &output)

	@(static) div, span: dom.Atom
	if div == 0 do div, span = dom.atom("div"), dom.atom("span")
	dom.build_open_atom(b, div, VIEW_LINE_CLASS_NAME)
	is_rtl := line_data.text_direction == .RTL
	if is_rtl do dom.build_attr(b, "dir", "rtl")
	else if line_data.contains_rtl do dom.build_attr(b, "dir", "ltr")
	dom.build_style_px(b, .Top, delta_top)
	dom.build_style_px(b, .Height, line_height)
	dom.build_style_px(b, .Line_Height, line_height)
	if is_rtl do dom.build_style_px(b, .Padding_Right, f64(options.vertical_scrollbar_size))
	dom.build_open_atom(b, span)
	view_line_build_runs(&output, b)
	dom.build_close(b)
	dom.build_close(b)

	resize(&l.character_mapping.columns, len(output.character_mapping.columns))
	copy(l.character_mapping.columns[:], output.character_mapping.columns[:])
	if !line_data.has_variable_fonts &&
	   monospace_assumptions_are_valid &&
	   line_data.is_basic_ascii &&
	   ec.render_line_input_is_ltr(&input) &&
	   options.use_monospace_optimizations &&
	   output.contains_foreign_elements == {} {
		l.kind = .Fast
		l.cached_width = -1
		l.contains_foreign_elements = {}
		l.has_pixel_offset_cache = false
		clear(&l.pixel_offset_cache)
		for _ in 0 ..< len(input.line_content) / MAX_MONOSPACE_DISTANCE do append(&l.pixel_offset_cache, -1)
	} else {
		become_slow_line(l, output.contains_foreign_elements)
	}
	return true
}

// `createRenderedLine`
@(private = "file")
become_slow_line :: proc(l: ^View_Line, contains_foreign_elements: ec.Foreign_Element_Type) {
	l.kind = .Slow
	l.cached_width = -1
	l.contains_foreign_elements = contains_foreign_elements
	l.is_whitespace_only = true
	for c in base.text_units(l.input.line_content) do if !is_js_whitespace(c) {
		l.is_whitespace_only = false
		break
	}
	l.has_pixel_offset_cache = ec.render_line_input_is_ltr(&l.input)
	clear(&l.pixel_offset_cache)
	if l.has_pixel_offset_cache {
		resize(&l.pixel_offset_cache, max(2, ec.character_mapping_length(&l.character_mapping) + 1))
		for &x in l.pixel_offset_cache do x = -1
	}
}

// `\s` of a regular expression.
@(private = "file")
is_js_whitespace :: proc(c: u16) -> bool {
	switch c {
	case 0x09 ..= 0x0D, 0x20, 0xA0, 0x1680, 0x2000 ..= 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: return true
	}
	return false
}

view_line_layout_line :: proc(l: ^View_Line, _: int, delta_top, line_height: f64) {
	if l.kind == .None || l.dom_node == nil do return
	dom.style_set_px(l.dom_node, .Top, delta_top)
	dom.style_set_px(l.dom_node, .Height, line_height)
	dom.style_set_px(l.dom_node, .Line_Height, line_height)
}

// --- end IVisibleLineData

// The operations for a Visible_Lines_Collection of view lines. `data` is the ^View_Line_Options.
@(private)
view_line_operations :: proc(options: ^View_Line_Options) -> Line_Operations(^View_Line) {
	invalidate :: proc(line: ^^View_Line) {line^.is_maybe_invalid = true}
	return {
		data = options,
		create_line = proc(data: rawptr) -> ^View_Line {return view_line_create(cast(^View_Line_Options)data)},
		destroy_line = view_line_destroy,
		on_content_changed = invalidate,
		on_tokens_changed = invalidate,
		get_dom_node = proc(line: ^View_Line) -> ^dom.Element {return line.dom_node},
		set_dom_node = proc(line: ^View_Line, node: ^dom.Element) {line.dom_node = node},
		render_line = view_line_render_line,
		layout_line = view_line_layout_line,
	}
}

view_line_is_rendered_rtl :: proc(l: ^View_Line) -> bool {
	return l.kind != .None && l.input.text_direction == .RTL
}

@(private = "file")
reading_target :: proc(l: ^View_Line) -> ^dom.Element {return l.dom_node.first}

// Width of the line in pixels. `c` may be nil.
view_line_get_width :: proc(l: ^View_Line, c: ^Dom_Reading_Context) -> f64 {
	switch l.kind {
	case .None:
		return 0
	case .Fast:
		if l.dom_node == nil || len(l.input.line_content) < MAX_MONOSPACE_DISTANCE {
			horizontal_offset := ec.character_mapping_get_horizontal_offset(&l.character_mapping, ec.character_mapping_length(&l.character_mapping))
			return vp_round(l.input.space_width * f64(horizontal_offset))
		}
	case .Slow:
		if l.dom_node == nil do return 0
	}
	if l.cached_width == -1 {
		l.cached_width = dom.offset_width(reading_target(l))
		dom_reading_context_mark_did_dom_layout(c)
	}
	return l.cached_width
}

view_line_get_width_is_fast :: proc(l: ^View_Line) -> bool {
	switch l.kind {
	case .None: return true
	case .Fast: return len(l.input.line_content) < MAX_MONOSPACE_DISTANCE || l.cached_width != -1
	case .Slow: return l.cached_width != -1
	}
	return true
}

view_line_needs_monospace_font_check :: proc(l: ^View_Line) -> bool {return l.kind == .Fast}

view_line_monospace_assumptions_are_valid :: proc(l: ^View_Line) -> bool {
	if l.kind == .Fast && l.dom_node != nil && len(l.input.line_content) < MAX_MONOSPACE_DISTANCE {
		expected_width := view_line_get_width(l, nil)
		actual_width := dom.offset_width(reading_target(l))
		if abs(expected_width - actual_width) >= 2 {
			// more than 2px off
			log.warn("monospace assumptions have been violated, therefore disabling monospace optimizations!")
			monospace_assumptions_are_valid = false
		}
	}
	return monospace_assumptions_are_valid
}

view_line_on_monospace_assumptions_invalidated :: proc(l: ^View_Line) {
	if l.kind == .Fast do become_slow_line(l, {})
}

view_line_reset_cached_width :: proc(l: ^View_Line) {
	l.cached_width = -1
	if l.kind == .Slow do for &x in l.pixel_offset_cache do x = -1
}

// The ranges are in the temporary allocator.
view_line_get_visible_ranges_for_range :: proc(
	l: ^View_Line,
	line_number, start_column, end_column: int,
	c: ^Dom_Reading_Context,
) -> (result: Visible_Ranges, ok: bool) {
	if l.kind == .None do return
	max_column := len(l.input.line_content) + 1
	start := clamp(start_column, 1, max_column)
	end := clamp(end_column, 1, max_column)

	if stop := l.input.stop_rendering_line_after; stop != -1 {
		if start > stop + 1 && end > stop + 1 {
			// This range is obviously not visible
			ranges := make([]Float_Horizontal_Range, 1, context.temp_allocator)
			ranges[0] = {view_line_get_width(l, c), 0}
			return {true, ranges}, true
		}
		start = min(start, stop + 1)
		end = min(end, stop + 1)
	}

	ranges: []Float_Horizontal_Range
	if l.kind == .Fast {
		start_position := get_column_pixel_offset(l, start, c)
		end_position := get_column_pixel_offset(l, end, c)
		ranges = one_range(start_position, end_position - start_position)
	} else {
		ranges = get_slow_visible_ranges(l, start, end, c)
	}
	return {false, ranges}, len(ranges) > 0
}

@(private = "file")
one_range :: proc(left, width: f64) -> []Float_Horizontal_Range {
	ranges := make([]Float_Horizontal_Range, 1, context.temp_allocator)
	ranges[0] = {left, width}
	return ranges
}

// Fast lines.
@(private = "file")
get_column_pixel_offset :: proc(l: ^View_Line, column: int, c: ^Dom_Reading_Context) -> f64 {
	m := &l.character_mapping
	char_width := l.input.space_width
	horizontal_offset := ec.character_mapping_get_horizontal_offset(m, column)
	if column <= MAX_MONOSPACE_DISTANCE do return char_width * f64(horizontal_offset)

	key_column_ordinal := (column - 1) / MAX_MONOSPACE_DISTANCE - 1
	key_column := (key_column_ordinal + 1) * MAX_MONOSPACE_DISTANCE + 1
	key_column_pixel_offset: f32 = -1
	if key_column_ordinal < len(l.pixel_offset_cache) {
		key_column_pixel_offset = l.pixel_offset_cache[key_column_ordinal]
		if key_column_pixel_offset == -1 && l.dom_node != nil {
			p := ec.character_mapping_get_dom_position(m, key_column)
			r := range_util_read_horizontal_ranges(reading_target(l), p.part_index, p.char_index, p.part_index, p.char_index, c)
			if len(r) > 0 do key_column_pixel_offset = f32(r[0].left)
			l.pixel_offset_cache[key_column_ordinal] = key_column_pixel_offset
		}
	}
	// Could not read actual key column pixel offset
	if key_column_pixel_offset == -1 do return char_width * f64(horizontal_offset)
	key_column_horizontal_offset := ec.character_mapping_get_horizontal_offset(m, key_column)
	return f64(key_column_pixel_offset) + char_width * f64(horizontal_offset - key_column_horizontal_offset)
}

@(private = "file")
get_slow_visible_ranges :: proc(l: ^View_Line, start_column, end_column: int, c: ^Dom_Reading_Context) -> []Float_Horizontal_Range {
	if l.dom_node == nil do return nil
	if l.has_pixel_offset_cache {
		// the text is guaranteed to be entirely LTR
		start_offset := read_pixel_offset(l, start_column, c)
		if start_offset == -1 do return nil
		end_offset := read_pixel_offset(l, end_column, c)
		if end_offset == -1 do return nil
		return one_range(start_offset, end_offset - start_offset)
	}

	if start_column == end_column {
		pixel_offset := read_pixel_offset(l, start_column, c)
		return nil if pixel_offset == -1 else one_range(pixel_offset, 0)
	}
	// Upstream answers a whole left-to-right line with its width here; such lines always have a pixel offset cache.
	start := ec.character_mapping_get_dom_position(&l.character_mapping, start_column)
	end := ec.character_mapping_get_dom_position(&l.character_mapping, end_column)
	return range_util_read_horizontal_ranges(reading_target(l), start.part_index, start.char_index, end.part_index, end.char_index, c)
}

// -1 = unknown.
@(private = "file")
read_pixel_offset :: proc(l: ^View_Line, column: int, c: ^Dom_Reading_Context) -> f64 {
	if ec.render_line_input_is_ltr(&l.input) && len(l.input.line_content) == 0 {
		// This line has no content, but it might contain inline decorations
		switch l.contains_foreign_elements {
		case {}, {.After}: return 0 // The line is really empty, or the foreign elements come after it
		case {.Before}: return view_line_get_width(l, c) // We have foreign elements before the (empty) line
		}
		// We have foreign elements before & after the (empty) line.
		// The cursor sits at the left edge of the first after decoration.
		first_after_index := ec.character_mapping_get_dom_position(&l.character_mapping, column).part_index
		r, ok := range_util_read_horizontal_range_for_element(reading_target(l), first_after_index, c)
		return r.left if ok else 0
	}
	if !l.has_pixel_offset_cache do return actual_read_pixel_offset(l, column, c)

	cached := l.pixel_offset_cache[column]
	if cached != -1 do return f64(cached)
	result := actual_read_pixel_offset(l, column, c)
	l.pixel_offset_cache[column] = f32(result)
	return result
}

@(private = "file")
actual_read_pixel_offset :: proc(l: ^View_Line, column: int, c: ^Dom_Reading_Context) -> f64 {
	m := &l.character_mapping
	target := reading_target(l)
	length := ec.character_mapping_length(m)
	if length == 0 {
		// This line has no content
		r := range_util_read_horizontal_ranges(target, 0, 0, 0, 0, c)
		return r[0].left if len(r) > 0 else -1
	}
	if ec.render_line_input_is_ltr(&l.input) && column == length && l.is_whitespace_only && l.contains_foreign_elements == {} {
		// This branch helps in the case of whitespace only lines which have a width set
		return view_line_get_width(l, c)
	}

	p := ec.character_mapping_get_dom_position(m, column)
	if l.input.use_two_cell_fullwidth_characters {
		is_full_width :: proc(text: string16, index: int) -> bool {
			return index >= 0 && index < len(text) && base.is_full_width_character(int(base.text_units(text)[index]))
		}
		// The first branch needs the left edge of the character to the right
		if is_full_width(l.input.line_content, column - 1) {
			if r, ok := range_util_read_horizontal_range_for_element(target, p.part_index, c); ok do return r.left
		} else if is_full_width(l.input.line_content, column - 2) {
			// The second branch needs the right edge of the character to the left.
			previous := ec.character_mapping_get_dom_position(m, column - 1)
			if r, ok := range_util_read_horizontal_range_for_element(target, previous.part_index, c); ok do return r.left + r.width
		}
	}

	r := range_util_read_horizontal_ranges(target, p.part_index, p.char_index, p.part_index, p.char_index, c)
	if len(r) == 0 do return -1
	result := r[0].left
	if l.input.is_basic_ascii {
		horizontal_offset := ec.character_mapping_get_horizontal_offset(m, column)
		expected_result := vp_round(l.input.space_width * f64(horizontal_offset))
		if abs(expected_result - result) <= 1 do return expected_result
	}
	return result
}

// Returns the column for the text found at a specific offset inside a rendered span.
view_line_get_column_of_node_offset :: proc(l: ^View_Line, span_node: ^dom.Node, offset: int) -> int {
	if l.kind == .None do return 1
	return get_column_of_node_offset(&l.character_mapping, span_node, offset)
}

get_column_of_node_offset :: proc(m: ^ec.Character_Mapping, span_node: ^dom.Node, offset: int) -> int {
	text_length := len(dom.text_content(span_node, context.temp_allocator))
	span_index := -1
	for n := span_node; n != nil; n = n.prev do span_index += 1
	return ec.character_mapping_get_column(m, {span_index, offset}, text_length)
}
