// The text of an editor for assistive technology: the whole document, read from the model when a client asks. Upstream can only give a browser
// the page of text around the cursor (screen_reader_content_simple.odin). Lines are those on the screen, so wrapped and folded lines count as
// the cursor moves through them.
package editor_browser

import "base:runtime"
import "hc:dom"
import ec "hc:editor_common"
import "hc:gfx"

@(private)
Editor_Accessible_Text :: struct {
	using text:      dom.Accessible_Text,
	node:            ^dom.Element, // of the edit context
	guard:           ^dom.Element, // whose top left corner the layout counts from
	ctx:             ^ec.View_Context,
	view_controller: ^View_Controller,
	ranges:          Visible_Range_Provider,
	selection:       ^ec.Selection, // the primary one, in model coordinates
}

@(private)
editor_accessible_text_init :: proc(
	t: ^Editor_Accessible_Text, node, guard: ^dom.Element, ctx: ^ec.View_Context, view_controller: ^View_Controller, ranges: Visible_Range_Provider,
	selection: ^ec.Selection,
) {
	t^ = {node = node, guard = guard, ctx = ctx, view_controller = view_controller, ranges = ranges, selection = selection}
	t.text = {
		data = t, frame = frame, info = info, slice = text_slice, line_at = line_at, line = line_range, bounds = bounds, offset_at = offset_at,
		select = select, replace = replace,
	}
	dom.set_accessible_text(node, &t.text)
}

@(private)
editor_accessible_text_destroy :: proc(t: ^Editor_Accessible_Text) {dom.set_accessible_text(t.node, nil)}

@(private = "file")
model_of :: proc(t: ^Editor_Accessible_Text) -> ^ec.Text_Model {return t.ctx.view_model.model}

// The offset of a position on the screen.
@(private = "file")
offset_of_view :: proc(t: ^Editor_Accessible_Text, line_number, column: int) -> int {
	c := t.ctx.view_model.coordinates_converter
	return ec.text_model_get_offset_at(model_of(t), c.convert_view_position_to_model_position(c.data, {line_number, column}))
}

@(private = "file")
view_position_at :: proc(t: ^Editor_Accessible_Text, offset: int) -> ec.Position {
	c := t.ctx.view_model.coordinates_converter
	return c.convert_model_position_to_view_position(c.data, ec.text_model_get_position_at(model_of(t), offset))
}

@(private = "file")
frame :: proc(data: rawptr) -> dom.Box {
	t := (^Editor_Accessible_Text)(data)
	box := dom.get_bounding_client_rect(t.guard)
	layout := &t.ctx.configuration.options.layout_info
	return {box.x + f64(layout.content_left), box.y, max(box.w - f64(layout.content_left), 0), box.h}
}

@(private = "file")
visible_lines :: proc(t: ^Editor_Accessible_Text) -> (first, last: int) {
	layout := t.ctx.view_layout
	viewport := ec.view_layout_get_current_viewport(layout)
	first = ec.view_layout_get_line_number_at_vertical_offset(layout, viewport.top)
	last = ec.view_layout_get_line_number_at_vertical_offset(layout, max(viewport.top + viewport.height - 1, viewport.top))
	return
}

@(private = "file")
info :: proc(data: rawptr) -> (i: gfx.Accessible_Text_Info) {
	t := (^Editor_Accessible_Text)(data)
	model := model_of(t)
	i.length = ec.text_model_get_value_length(model)
	i.start = ec.text_model_get_offset_at(model, ec.range_get_start_position(t.selection.range))
	i.end = ec.text_model_get_offset_at(model, ec.range_get_end_position(t.selection.range))
	i.backward = ec.selection_get_direction(t.selection^) == .RTL
	first, last := visible_lines(t)
	i.visible_start, _, _ = line_range(t, first - 1)
	_, i.visible_end, _ = line_range(t, last - 1)
	return
}

@(private = "file")
text_slice :: proc(data: rawptr, start, end: int, allocator: runtime.Allocator) -> string16 {
	model := model_of((^Editor_Accessible_Text)(data))
	range := ec.range_from_positions(ec.text_model_get_position_at(model, start), ec.text_model_get_position_at(model, end))
	return ec.text_model_get_value_in_range(model, range, .Text_Defined, allocator)
}

@(private = "file")
line_at :: proc(data: rawptr, offset: int) -> int {return view_position_at((^Editor_Accessible_Text)(data), offset).line_number - 1}

@(private = "file")
line_range :: proc(data: rawptr, line: int) -> (start, end: int, ok: bool) {
	t := (^Editor_Accessible_Text)(data)
	vm := t.ctx.view_model
	number := line + 1
	if number < 1 || number > ec.view_model_get_line_count(vm) do return
	model := model_of(t)
	c := vm.coordinates_converter
	start = offset_of_view(t, number, ec.view_model_get_line_min_column(vm, number))
	last := c.convert_view_position_to_model_position(c.data, {number, ec.view_model_get_line_max_column(vm, number)})
	end = ec.text_model_get_offset_at(model, last)
	if last.column == ec.text_model_get_line_max_column(model, last.line_number) && last.line_number < ec.text_model_get_line_count(model) {
		end += len(ec.text_model_get_eol(model)) // the line break
	}
	return start, max(start, end), true
}

@(private = "file")
bounds :: proc(data: rawptr, start, end: int) -> (box: dom.Box, ok: bool) {
	t := (^Editor_Accessible_Text)(data)
	first, last := visible_lines(t)
	from, to := view_position_at(t, start), view_position_at(t, max(start, end))
	if to.line_number > from.line_number && to.column <= ec.view_model_get_line_min_column(t.ctx.view_model, to.line_number) {
		to = {to.line_number - 1, ec.view_model_get_line_max_column(t.ctx.view_model, to.line_number - 1)} // up to a line break
	}
	if to.line_number < first || from.line_number > last do return
	layout := t.ctx.view_layout
	guard := dom.get_bounding_client_rect(t.guard)
	content := frame(t)
	left := content.x - ec.view_layout_get_current_scroll_left(layout)
	top := guard.y - ec.view_layout_get_current_scroll_top(layout)
	box = content
	if from.line_number == to.line_number {
		// The first call can render the lines again, so both answers come after it
		a, a_ok := visible_range_provider_visible_range_for_position(t.ranges, from).?
		b, b_ok := visible_range_provider_visible_range_for_position(t.ranges, to).?
		if a_ok && b_ok do box.x, box.w = left + min(a.left, b.left), max(abs(b.left - a.left), 1)
	}
	y0 := ec.view_layout_get_vertical_offset_for_line_number(layout, max(from.line_number, first))
	y1 := ec.view_layout_get_vertical_offset_after_line_number(layout, min(to.line_number, last))
	box.y, box.h = top + y0, y1 - y0
	return box, true
}

@(private = "file")
offset_at :: proc(data: rawptr, x, y: f64) -> (offset: int, ok: bool) {
	t := (^Editor_Accessible_Text)(data)
	layout := t.ctx.view_layout
	vm := t.ctx.view_model
	line := ec.view_layout_get_line_number_at_vertical_offset(layout, y - dom.get_bounding_client_rect(t.guard).y + ec.view_layout_get_current_scroll_top(layout))
	want := x - frame(t).x + ec.view_layout_get_current_scroll_left(layout)
	// The last column that starts at or before the point
	low, high := ec.view_model_get_line_min_column(vm, line), ec.view_model_get_line_max_column(vm, line)
	for low < high {
		middle := (low + high + 1) / 2
		place := visible_range_provider_visible_range_for_position(t.ranges, {line, middle}).? or_break
		if place.left <= want do low = middle
		else do high = middle - 1
	}
	return offset_of_view(t, line, low), true
}

@(private = "file")
select :: proc(data: rawptr, start, end: int) {
	t := (^Editor_Accessible_Text)(data)
	model := model_of(t)
	view_controller_set_selection(t.view_controller, ec.selection_from_positions(ec.text_model_get_position_at(model, start), ec.text_model_get_position_at(model, end)))
	ec.view_model_reveal_primary_cursor(t.ctx.view_model, "accessibility", true)
}

@(private = "file")
replace :: proc(data: rawptr, text: string16, all: bool) {
	t := (^Editor_Accessible_Text)(data)
	if t.ctx.configuration.options.read_only do return
	if all do view_controller_set_selection(t.view_controller, ec.selection_create(1, 1, max(int) / 4, max(int) / 4))
	view_controller_paste(t.view_controller, text, false, nil, "", false)
}
