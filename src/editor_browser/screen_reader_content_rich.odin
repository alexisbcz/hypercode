// Ported from vscode/src/vs/editor/browser/controller/editContext/native/screenReaderContentRich.ts (MIT)
package editor_browser

import "core:slice"
import "core:strconv"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
LINE_NUMBER_ATTRIBUTE :: "data-line-number"

@(private = "file")
Rendered_Line :: struct {
	dom_node:          ^dom.Element, // child of the edit context node
	character_mapping: ec.Character_Mapping, // owned
}

@(private = "file")
Line_Interval :: struct {
	start_line, end_line: int, // inclusive
}

// `RichScreenReaderState`: the zero value is NULL.
@(private = "file")
State :: struct {
	value:          string16, // owned
	intervals:      [2]Line_Interval,
	interval_count: int,
}

@(private = "file")
Rich_Screen_Reader_Content :: struct {
	dom_node:                       ^dom.Element, // borrowed
	ctx:                            ^ec.View_Context,
	view_controller:                ^View_Controller,
	selection_change_listener:      base.Mutable_Disposable,
	previous_selection_change_time: f64,
	accessibility_support:          platform.Accessibility_Support,
	accessibility_page_size:        int,
	ignore_selection_change_time:   f64,
	state:                          State,
	rendered_lines:                 map[int]Rendered_Line,
	rendered_selection:             ec.Selection,
}

// The caller ends it with `dispose`.
rich_screen_reader_content_create :: proc(dom_node: ^dom.Element, ctx: ^ec.View_Context, view_controller: ^View_Controller) -> Screen_Reader_Content {
	s := new(Rich_Screen_Reader_Content)
	s.dom_node, s.ctx, s.view_controller = dom_node, ctx, view_controller
	s.rendered_selection = ec.selection_create(1, 1, 1, 1)
	on_configuration_changed(s, ctx.configuration.options)
	return {
		data = s,
		dispose = proc(data: rawptr) {
			c := cast(^Rich_Screen_Reader_Content)data
			base.mutable_disposable_destroy(&c.selection_change_listener)
			clear_rendered_lines(c)
			delete(c.rendered_lines)
			base.text_delete_utf16(c.state.value)
			free(c)
		},
		on_will_cut = touched,
		on_will_paste = touched,
		on_focus_change = proc(data: rawptr, focused: bool) {
			c := cast(^Rich_Screen_Reader_Content)data
			if focused do set_selection_change_listener(c)
			else do base.mutable_disposable_clear(&c.selection_change_listener)
		},
		on_configuration_changed = on_configuration_changed,
		update_screen_reader_content = update_screen_reader_content,
		update_scroll_top = update_scroll_top,
	}
}

@(private = "file")
clear_rendered_lines :: proc(s: ^Rich_Screen_Reader_Content) {
	for _, &line in s.rendered_lines do ec.character_mapping_destroy(&line.character_mapping)
	clear(&s.rendered_lines)
}

// `setIgnoreSelectionChangeTime`
@(private = "file")
touched :: proc(data: rawptr) {(cast(^Rich_Screen_Reader_Content)data).ignore_selection_change_time = screen_reader_now()}

@(private = "file")
on_configuration_changed :: proc(data: rawptr, options: ^ec.Computed_Editor_Options) {
	s := cast(^Rich_Screen_Reader_Content)data
	s.accessibility_support = options.accessibility_support
	s.accessibility_page_size = options.accessibility_page_size
}

@(private = "file")
update_screen_reader_content :: proc(data: rawptr, primary_selection: ec.Selection) {
	s := cast(^Rich_Screen_Reader_Content)data
	node := s.dom_node
	if dom.active_element(node.doc) != node do return
	if s.accessibility_support != .Enabled {
		base.text_delete_utf16(s.state.value)
		s.state = {}
		clear_rendered_lines(s) // their nodes go away below
		touched(s)
		dom.set_text(node, {})
		return
	}
	state := get_line_intervals(s, primary_selection)
	if slice.equal(base.text_units(s.state.value), base.text_units(state.value)) {
		base.text_delete_utf16(state.value)
	} else {
		base.text_delete_utf16(s.state.value)
		s.state = state
		render_screen_reader_content(s)
	}
	if !ec.selection_equals_selection(s.rendered_selection, primary_selection) {
		s.rendered_selection = primary_selection
		set_selection_on_screen_reader_content(s, primary_selection)
	}
}

@(private = "file")
update_scroll_top :: proc(data: rawptr, primary_selection: ec.Selection) {
	s := cast(^Rich_Screen_Reader_Content)data
	if s.state.interval_count == 0 do return
	layout := s.ctx.view_layout
	offset_of_start := ec.view_layout_get_vertical_offset_for_line_number(layout, s.state.intervals[0].start_line)
	offset_of_position := ec.view_layout_get_vertical_offset_for_line_number(layout, primary_selection.position_line_number)
	dom.set_scroll_top(s.dom_node, offset_of_position - offset_of_start)
}

// See screen_reader_content_simple.odin.
@(private = "file")
set_selection_change_listener :: proc(s: ^Rich_Screen_Reader_Content) {
	s.previous_selection_change_time = 0
	base.mutable_disposable_set(&s.selection_change_listener, dom.add_listener(s.dom_node.doc.root, .Selection_Change, s, proc(data: rawptr, _: ^dom.Event) {
		c := cast(^Rich_Screen_Reader_Content)data
		if dom.active_element(c.dom_node.doc) != c.dom_node do return
		if c.accessibility_support != .Enabled || !base.ime_is_enabled() do return
		now := screen_reader_now()
		since_previous := now - c.previous_selection_change_time
		c.previous_selection_change_time = now
		if since_previous < 5 do return // another event within 5ms of the previous one => ignore it
		since_touched := now - c.ignore_selection_change_time
		c.ignore_selection_change_time = 0
		if since_touched < 100 do return // an event within 100ms since we touched the hidden node => ignore it, since we caused it
		if selection, ok := get_editor_selection_from_dom_range(c); ok do view_controller_set_selection(c.view_controller, selection)
	}))
}

@(private = "file")
render_screen_reader_content :: proc(s: ^Rich_Screen_Reader_Content) {
	clear_rendered_lines(s)
	output: ec.Render_Line_Output
	defer ec.render_line_output_destroy(&output)
	b := dom.build_begin(s.dom_node.doc)
	for interval in s.state.intervals[:s.state.interval_count] {
		for line_number in interval.start_line ..= interval.end_line do s.rendered_lines[line_number] = render_line(s, &b, &output, line_number)
	}
	touched(s)
	dom.build_replace_children(&b, s.dom_node)
}

@(private = "file")
render_line :: proc(s: ^Rich_Screen_Reader_Content, b: ^dom.Builder, output: ^ec.Render_Line_Output, view_line_number: int) -> Rendered_Line {
	line_data := ec.view_model_get_view_line_rendering_data(s.ctx.view_model, view_line_number, context.temp_allocator)
	options := s.ctx.configuration.options
	font_info := &options.font_info
	input := ec.Render_Line_Input {
		use_monospace_optimizations = font_info.is_monospace && !options.disable_monospace_optimizations,
		can_use_halfwidth_rightwards_arrow = font_info.can_use_halfwidth_rightwards_arrow,
		line_content = line_data.content,
		continues_with_wrapped_line = line_data.continues_with_wrapped_line,
		is_basic_ascii = line_data.is_basic_ascii,
		contains_rtl = line_data.contains_rtl,
		faux_indent_length = line_data.min_column - 1,
		line_tokens = line_data.tokens,
		line_decorations = ec.line_decoration_filter(line_data.inline_decorations, view_line_number, line_data.min_column, line_data.max_column, context.temp_allocator),
		tab_size = line_data.tab_size,
		start_visible_column = line_data.start_visible_column,
		space_width = font_info.space_width,
		middot_width = font_info.middot_width,
		wsmiddot_width = font_info.wsmiddot_width,
		stop_rendering_line_after = options.stop_rendering_line_after,
		render_whitespace = options.render_whitespace if options.experimental_whitespace_rendering == .Off else .None,
		render_control_characters = options.render_control_characters,
		font_ligatures = options.font_ligatures != ec.FONT_LIGATURES_OFF,
		render_new_line_when_empty = true,
	}
	ec.render_line_input_resolve(&input)
	ec.render_view_line(&input, output)

	line_height := ec.view_layout_get_line_height_for_line_number(s.ctx.view_layout, view_line_number)
	node := dom.build_open(b, "div")
	dom.build_style_px(b, .Line_Height, line_height)
	dom.build_style_px(b, .Height, line_height)
	buffer: [24]u8
	dom.build_attr(b, LINE_NUMBER_ATTRIBUTE, strconv.write_int(buffer[:], i64(view_line_number), 10))
	dom.build_open(b, "span")
	view_line_build_runs(output, b)
	dom.build_close(b)
	dom.build_close(b)

	line := Rendered_Line{dom_node = node}
	line.character_mapping = output.character_mapping
	line.character_mapping.columns = slice.clone_to_dynamic(output.character_mapping.columns[:])
	return line
}

@(private = "file")
set_selection_on_screen_reader_content :: proc(s: ^Rich_Screen_Reader_Content, view_selection: ec.Selection) {
	start_line_number := view_selection.start_line_number
	end_line_number := view_selection.end_line_number
	start_line, has_start := s.rendered_lines[start_line_number]
	end_line, has_end := s.rendered_lines[end_line_number]
	if !has_start || !has_end do return
	vm := s.ctx.view_model
	converter := vm.coordinates_converter
	start_range := ec.range_create(start_line_number, 1, start_line_number, view_selection.selection_start_column)
	characters_for_start := ec.text_model_get_character_count_in_range(vm.model, converter.convert_view_range_to_model_range(converter.data, start_range))
	end_range := ec.range_create(end_line_number, 1, end_line_number, view_selection.position_column)
	characters_for_end := ec.text_model_get_character_count_in_range(vm.model, converter.convert_view_range_to_model_range(converter.data, end_range))
	start_position := ec.character_mapping_get_dom_position(&start_line.character_mapping, characters_for_start)
	end_position := ec.character_mapping_get_dom_position(&end_line.character_mapping, characters_for_end)

	// The text of the run
	text_of :: proc(line: Rendered_Line, part_index: int) -> ^dom.Node {
		run := line.dom_node.first.first
		for _ in 0 ..< part_index do if run != nil do run = run.next
		return run.first if run != nil else nil
	}
	start_node := text_of(start_line, start_position.part_index)
	end_node := text_of(end_line, end_position.part_index)
	if start_node == nil || end_node == nil do return
	touched(s)
	dom.selection_set(
		s.dom_node.doc,
		{start_node, 0 if view_selection.start_column == 1 else start_position.char_index + 1},
		{end_node, 0 if view_selection.end_column == 1 else end_position.char_index + 1},
	)
}

// `RichPagedScreenReaderStrategy.fromEditorSelection`. The value belongs to the caller.
@(private = "file")
get_line_intervals :: proc(s: ^Rich_Screen_Reader_Content, view_selection: ec.Selection) -> State {
	model := ec.view_model_as_screen_reader_simple_model(s.ctx.view_model)
	lines_per_page := s.accessibility_page_size
	get_range_for_page :: proc(model: ec.Screen_Reader_Simple_Model, page, lines_per_page: int) -> Line_Interval {
		offset := page * lines_per_page
		return {offset + 1, min(offset + lines_per_page, model.get_line_count(model.data))}
	}
	start_page := (view_selection.start_line_number - 1) / lines_per_page
	end_page := (view_selection.end_line_number - 1) / lines_per_page
	state: State
	state.intervals[0] = get_range_for_page(model, start_page, lines_per_page)
	state.interval_count = 1
	if start_page + 1 < end_page {
		state.intervals[1] = get_range_for_page(model, end_page, lines_per_page)
		state.interval_count = 2
	}
	value := make([dynamic]u16)
	for interval in state.intervals[:state.interval_count] {
		for line_number in interval.start_line ..= interval.end_line {
			append(&value, ..base.text_units(model.get_line_content(model.data, line_number, context.temp_allocator)))
			append(&value, '\n')
		}
	}
	shrink(&value)
	state.value = string16(value[:])
	return state
}

@(private = "file")
get_editor_selection_from_dom_range :: proc(s: ^Rich_Screen_Reader_Content) -> (selection: ec.Selection, ok: bool) {
	doc := s.dom_node.doc
	if doc.selection.anchor.node == nil do return
	range := dom.selection_range(doc)

	resolve :: proc(s: ^Rich_Screen_Reader_Content, at: dom.Position_In_Tree) -> (line_number, column: int, ok: bool) {
		// text > run > span > line
		span := dom.parent_element(at.node)
		if span == nil do return
		inner := dom.parent_element(span)
		if inner == nil do return
		line_node := dom.parent_element(inner)
		if line_node == nil do return
		attribute := dom.get_attribute(line_node, LINE_NUMBER_ATTRIBUTE) or_return
		line_number = strconv.parse_int(attribute, 10) or_return
		line := (&s.rendered_lines[line_number]) or_return
		return line_number, get_column_of_node_offset(&line.character_mapping, span, at.offset), true
	}
	start_line, start_column := resolve(s, range.start) or_return
	end_line, end_column := resolve(s, range.end) or_return
	if !dom.selection_is_collapsed(doc) && range.start == doc.selection.anchor do return ec.selection_create(start_line, start_column, end_line, end_column), true
	return ec.selection_create(end_line, end_column, start_line, start_column), true
}
