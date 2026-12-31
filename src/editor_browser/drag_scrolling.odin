// Ported from vscode/src/vs/editor/browser/controller/dragScrolling.ts (MIT)
package editor_browser

import "core:time"
import "hc:base"
import ui "hc:base_ui"
import ec "hc:editor_common"

Drag_Scrolling_Axis :: enum u8 {
	Top_Bottom, // `TopBottomDragScrolling`
	Left_Right, // `LeftRightDragScrolling`
}

// Scrolls and extends the selection in every frame while the mouse is held outside of the editor. Must not move while it is running.
Drag_Scrolling :: struct {
	ctx:            ^ec.View_Context,
	helper:         Pointer_Handler_Helper,
	factory:        ^Mouse_Target_Factory,
	axis:           Drag_Scrolling_Axis,
	data:           rawptr,
	dispatch_mouse: proc(data: rawptr, position: Mouse_Target, in_selection_mode: bool, reveal_type: Navigation_Command_Reveal_Type),

	// The operation
	is_running:     bool,
	position:       ec.Position,
	mouse_column:   int,
	outside:        Mouse_Target_Outside_Data,
	mouse_x:        f64,
	last_time:      time.Tick,
	frame:          base.Disposable,
}

drag_scrolling_init :: proc(
	d: ^Drag_Scrolling,
	ctx: ^ec.View_Context,
	helper: Pointer_Handler_Helper,
	factory: ^Mouse_Target_Factory,
	axis: Drag_Scrolling_Axis,
	data: rawptr,
	dispatch_mouse: proc(data: rawptr, position: Mouse_Target, in_selection_mode: bool, reveal_type: Navigation_Command_Reveal_Type),
) {
	d^ = {ctx = ctx, helper = helper, factory = factory, axis = axis, data = data, dispatch_mouse = dispatch_mouse}
}

drag_scrolling_destroy :: proc(d: ^Drag_Scrolling) {drag_scrolling_stop(d)}

// `target` is of the type Outside_Editor. Updates a running operation.
drag_scrolling_start :: proc(d: ^Drag_Scrolling, target: Mouse_Target, mouse_event: ^Editor_Dom_Mouse_Event) {
	d.position = target.position.? or_else {1, 1}
	d.mouse_column = target.mouse_column
	d.outside = target.detail.(Mouse_Target_Outside_Data)
	d.mouse_x = mouse_event.pos.x
	if d.is_running do return
	d.is_running = true
	d.last_time = time.tick_now()
	schedule(d)
}

drag_scrolling_stop :: proc(d: ^Drag_Scrolling) {
	base.dispose(&d.frame)
	d.is_running = false
}

@(private = "file")
schedule :: proc(d: ^Drag_Scrolling) {
	d.frame = ui.schedule_at_next_animation_frame(d.helper.view_dom_node.doc, d, proc(data: rawptr) {
		d := cast(^Drag_Scrolling)data
		d.frame = {}
		switch d.axis {
		case .Top_Bottom: execute_top_bottom(d)
		case .Left_Right: execute_left_right(d)
		}
		if d.is_running do schedule(d)
	})
}

// The seconds since the last call.
@(private = "file")
tick :: proc(d: ^Drag_Scrolling) -> f64 {
	now := time.tick_now()
	elapsed := time.duration_seconds(time.tick_diff(d.last_time, now))
	d.last_time = now
	return elapsed
}

// Lines or characters per second, for a viewport and a distance in lines or characters.
@(private = "file")
get_scroll_speed :: proc(viewport, outside_distance: f64) -> f64 {
	if outside_distance <= 1.5 do return max(30, viewport * (1 + outside_distance))
	if outside_distance <= 3 do return max(60, viewport * (2 + outside_distance))
	return max(200, viewport * (7 + outside_distance))
}

@(private = "file")
execute_top_bottom :: proc(d: ^Drag_Scrolling) {
	options := d.ctx.configuration.options
	vm := d.ctx.view_model
	is_above := d.outside.outside_position == .Above
	line_height := f64(options.line_height)
	horizontal_scrollbar_height := f64(options.layout_info.horizontal_scrollbar_height)
	scroll := get_scroll_speed(f64(options.layout_info.height) / line_height, d.outside.outside_distance / line_height) * tick(d) * line_height

	ec.view_layout_delta_scroll_now(d.ctx.view_layout, 0, -scroll if is_above else scroll)
	pointer_handler_helper_render_now(d.helper)

	viewport_data := ec.view_layout_get_lines_viewport_data(d.ctx.view_layout, context.temp_allocator)
	edge_line_number := viewport_data.start_line_number if is_above else viewport_data.end_line_number
	cannot_scroll_anymore := edge_line_number == (1 if is_above else ec.view_model_get_line_count(vm))

	// First, try to find a position that matches the horizontal position of the mouse
	editor_pos := create_editor_page_position(d.helper.view_dom_node)
	pos := Page_Coordinates{d.mouse_x, editor_pos.y + editor_pos.height - horizontal_scrollbar_height - 0.1}
	relative_pos := create_coordinates_relative_to_editor(d.helper.view_dom_node, editor_pos, pos)
	target := mouse_target_factory_create_mouse_target(
		d.factory, pointer_handler_helper_get_last_render_data(d.helper), editor_pos, pos, relative_pos, nil,
	)
	p, has_position := target.position.?
	if !has_position || p.line_number != edge_line_number || cannot_scroll_anymore {
		column := 1 if is_above else ec.view_model_get_line_max_column(vm, edge_line_number)
		target = mouse_target_create_outside_editor(
			d.mouse_column, {edge_line_number, column}, .Above if is_above else .Below, d.outside.outside_distance,
		)
	}
	d.dispatch_mouse(d.data, target, true, .None)
}

@(private = "file")
execute_left_right :: proc(d: ^Drag_Scrolling) {
	options := d.ctx.configuration.options
	vm := d.ctx.view_model
	char_width := options.font_info.typical_fullwidth_character_width
	scroll :=
		get_scroll_speed(f64(options.layout_info.content_width) / char_width, d.outside.outside_distance / char_width) * tick(d) * char_width * 0.5

	ec.view_layout_delta_scroll_now(d.ctx.view_layout, -scroll if d.outside.outside_position == .Left else scroll, 0)
	pointer_handler_helper_render_now(d.helper)

	// In case of RTL, the line is exceeded on the left. Otherwise on the right.
	edge_line_number := d.position.line_number
	is_rtl := ec.view_model_get_text_direction(vm, edge_line_number) == .RTL
	exceeding_position: Mouse_Target_Outside_Position = .Left if is_rtl else .Right
	target: Mouse_Target
	if d.outside.outside_position == exceeding_position {
		// Move the selection to the far end of the line.
		column := ec.view_model_get_line_max_column(vm, edge_line_number)
		target = mouse_target_create_outside_editor(column, {edge_line_number, column}, .Right, d.outside.outside_distance)
	} else {
		// Move the selection to the beginning of the line.
		target = mouse_target_create_outside_editor(1, {edge_line_number, 1}, .Left, d.outside.outside_distance)
	}
	d.dispatch_mouse(d.data, target, true, .None)
}
