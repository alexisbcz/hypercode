// Ported from vscode/src/vs/editor/browser/controller/editContext/native/screenReaderContentSimple.ts (MIT)
package editor_browser

import "core:slice"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
Simple_Screen_Reader_Content :: struct {
	dom_node:                            ^dom.Element, // borrowed
	ctx:                                 ^ec.View_Context,
	view_controller:                     ^View_Controller,
	selection_change_listener:           base.Mutable_Disposable,
	previous_selection_change_time:      f64,
	accessibility_support:               platform.Accessibility_Support,
	accessibility_page_size:             int,
	ignore_selection_change_time:        f64,
	state:                               Maybe(Simple_Screen_Reader_Content_State), // owns its value
}

// The caller ends it with `dispose`.
simple_screen_reader_content_create :: proc(dom_node: ^dom.Element, ctx: ^ec.View_Context, view_controller: ^View_Controller) -> Screen_Reader_Content {
	s := new(Simple_Screen_Reader_Content)
	s.dom_node, s.ctx, s.view_controller = dom_node, ctx, view_controller
	on_configuration_changed(s, ctx.configuration.options)
	return {
		data = s,
		dispose = proc(data: rawptr) {
			c := cast(^Simple_Screen_Reader_Content)data
			base.mutable_disposable_destroy(&c.selection_change_listener)
			set_state(c, nil)
			free(c)
		},
		on_will_cut = touched,
		on_will_paste = touched,
		on_focus_change = proc(data: rawptr, focused: bool) {
			c := cast(^Simple_Screen_Reader_Content)data
			if focused do set_selection_change_listener(c)
			else do base.mutable_disposable_clear(&c.selection_change_listener)
		},
		on_configuration_changed = on_configuration_changed,
		update_screen_reader_content = update_screen_reader_content,
		update_scroll_top = update_scroll_top,
	}
}

@(private = "file")
set_state :: proc(s: ^Simple_Screen_Reader_Content, state: Maybe(Simple_Screen_Reader_Content_State)) {
	if old, ok := s.state.?; ok do base.text_delete_utf16(old.value)
	s.state = state
}

// `setIgnoreSelectionChangeTime`
@(private = "file")
touched :: proc(data: rawptr) {(cast(^Simple_Screen_Reader_Content)data).ignore_selection_change_time = screen_reader_now()}

@(private = "file")
on_configuration_changed :: proc(data: rawptr, options: ^ec.Computed_Editor_Options) {
	s := cast(^Simple_Screen_Reader_Content)data
	s.accessibility_support = options.accessibility_support
	s.accessibility_page_size = options.accessibility_page_size
}

@(private = "file")
update_screen_reader_content :: proc(data: rawptr, primary_selection: ec.Selection) {
	s := cast(^Simple_Screen_Reader_Content)data
	node := s.dom_node
	if dom.active_element(node.doc) != node do return
	if s.accessibility_support != .Enabled {
		set_state(s, nil)
		touched(s)
		dom.set_text(node, {})
		return
	}
	state := get_screen_reader_content_state(s, primary_selection)
	set_state(s, state)
	if !slice.equal(base.text_units(dom.text_content(node, context.temp_allocator)), base.text_units(state.value)) {
		touched(s)
		dom.set_text(node, state.value)
	}
	// `_getScreenReaderRange`
	text := node.first
	if text == nil do return
	touched(s)
	dom.selection_set(node.doc, {text, state.selection_start}, {text, state.selection_end})
}

@(private = "file")
update_scroll_top :: proc(data: rawptr, primary_selection: ec.Selection) {
	s := cast(^Simple_Screen_Reader_Content)data
	state, ok := s.state.?
	if !ok do return
	layout := s.ctx.view_layout
	offset_of_start := ec.view_layout_get_vertical_offset_for_line_number(layout, state.start_position_within_editor.line_number)
	offset_of_position := ec.view_layout_get_vertical_offset_for_line_number(layout, primary_selection.position_line_number)
	dom.set_scroll_top(s.dom_node, offset_of_position - offset_of_start)
}

// It is possible for users of assistive technology to reposition the system caret. This arrives as a selection change and needs to be
// reflected within the editor. The events often come multiple times for a single logical change, so bursts are throttled.
@(private = "file")
set_selection_change_listener :: proc(s: ^Simple_Screen_Reader_Content) {
	s.previous_selection_change_time = 0
	base.mutable_disposable_set(&s.selection_change_listener, dom.add_listener(s.dom_node.doc.root, .Selection_Change, s, proc(data: rawptr, _: ^dom.Event) {
		c := cast(^Simple_Screen_Reader_Content)data
		state, has_state := c.state.?
		if !has_state || c.accessibility_support != .Enabled || !base.ime_is_enabled() do return
		doc := c.dom_node.doc
		if dom.active_element(doc) != c.dom_node || doc.selection.anchor.node == nil do return
		range := dom.selection_range(doc)

		now := screen_reader_now()
		since_previous := now - c.previous_selection_change_time
		c.previous_selection_change_time = now
		if since_previous < 5 do return // another event within 5ms of the previous one => ignore it
		since_touched := now - c.ignore_selection_change_time
		c.ignore_selection_change_time = 0
		if since_touched < 100 do return // an event within 100ms since we touched the hidden node => ignore it, since we caused it

		forward := !dom.selection_is_collapsed(doc) && range.start == doc.selection.anchor
		view_controller_set_selection(c.view_controller, get_editor_selection_from_dom_range(c, state, forward, range))
	}))
}

// The value belongs to the caller.
@(private = "file")
get_screen_reader_content_state :: proc(s: ^Simple_Screen_Reader_Content, primary_selection: ec.Selection) -> Simple_Screen_Reader_Content_State {
	vm := s.ctx.view_model
	state := simple_paged_screen_reader_strategy_from_editor_selection(
		ec.view_model_as_screen_reader_simple_model(vm),
		primary_selection,
		s.accessibility_page_size,
		s.accessibility_support == .Unknown,
	)
	end_position := ec.text_model_get_position_at(vm.model, max(int))
	if end_position.column == 1 && ec.range_get_end_position(primary_selection.range) == end_position {
		newline := [1]u16{'\n'}
		value := base.text_concat_utf16(context.allocator, state.value, string16(newline[:]))
		base.text_delete_utf16(state.value)
		state.value = value
	}
	return state
}

@(private = "file")
get_editor_selection_from_dom_range :: proc(s: ^Simple_Screen_Reader_Content, state: Simple_Screen_Reader_Content_State, forward: bool, range: dom.Range) -> ec.Selection {
	vm := s.ctx.view_model
	model := vm.model
	converter := vm.coordinates_converter
	content_start := converter.convert_view_position_to_model_position(converter.data, state.start_position_within_editor)
	offset_of_content := ec.text_model_get_offset_at(model, content_start)
	offset_of_start := range.start.offset + offset_of_content
	offset_of_end := range.end.offset + offset_of_content
	if ec.text_model_get_end_of_line_sequence(model) == .CRLF {
		transformer: ec.Position_Offset_Transformer
		ec.position_offset_transformer_init(&transformer, state.value, context.temp_allocator)
		offset_of_start += ec.position_offset_transformer_get_position(&transformer, range.start.offset).line_number - 1
		offset_of_end += ec.position_offset_transformer_get_position(&transformer, range.end.offset).line_number - 1
	}
	start := ec.text_model_get_position_at(model, offset_of_start)
	end := ec.text_model_get_position_at(model, offset_of_end)
	return ec.selection_from_positions(start, end) if forward else ec.selection_from_positions(end, start)
}
