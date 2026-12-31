// Ported from vscode/src/vs/editor/browser/view/viewUserInputEvents.ts (MIT)
package editor_browser

import ui "hc:base_ui"
import ec "hc:editor_common"

// What the user does with mouse and keyboard, in model coordinates. The callbacks are upstream's fields that the editor widget sets;
// they get `data` and may be nil. Events are borrowed for the duration of the call.
View_User_Input_Events :: struct {
	data:                   rawptr,
	on_key_down:            proc(data: rawptr, e: ^ui.Standard_Keyboard_Event),
	on_key_up:              proc(data: rawptr, e: ^ui.Standard_Keyboard_Event),
	on_context_menu:        proc(data: rawptr, e: Editor_Mouse_Event),
	on_mouse_move:          proc(data: rawptr, e: Editor_Mouse_Event),
	on_mouse_leave:         proc(data: rawptr, e: Partial_Editor_Mouse_Event),
	on_mouse_down:          proc(data: rawptr, e: Editor_Mouse_Event),
	on_mouse_up:            proc(data: rawptr, e: Editor_Mouse_Event),
	on_mouse_selection_end: proc(data: rawptr),
	on_mouse_drag:          proc(data: rawptr, e: Editor_Mouse_Event),
	on_mouse_drop:          proc(data: rawptr, e: Partial_Editor_Mouse_Event),
	on_mouse_drop_canceled: proc(data: rawptr),
	on_mouse_wheel:         proc(data: rawptr, e: ^ui.Standard_Wheel_Event),
	coordinates_converter:  ec.Coordinates_Converter,
}

view_user_input_events_emit_key_down :: proc(v: ^View_User_Input_Events, e: ^ui.Standard_Keyboard_Event) {
	if v.on_key_down != nil do v.on_key_down(v.data, e)
}

view_user_input_events_emit_key_up :: proc(v: ^View_User_Input_Events, e: ^ui.Standard_Keyboard_Event) {
	if v.on_key_up != nil do v.on_key_up(v.data, e)
}

view_user_input_events_emit_context_menu :: proc(v: ^View_User_Input_Events, e: Editor_Mouse_Event) {
	if v.on_context_menu != nil do v.on_context_menu(v.data, to_model(v, e))
}

view_user_input_events_emit_mouse_move :: proc(v: ^View_User_Input_Events, e: Editor_Mouse_Event) {
	if v.on_mouse_move != nil do v.on_mouse_move(v.data, to_model(v, e))
}

view_user_input_events_emit_mouse_leave :: proc(v: ^View_User_Input_Events, e: Partial_Editor_Mouse_Event) {
	if v.on_mouse_leave != nil do v.on_mouse_leave(v.data, to_model(v, e))
}

view_user_input_events_emit_mouse_down :: proc(v: ^View_User_Input_Events, e: Editor_Mouse_Event) {
	if v.on_mouse_down != nil do v.on_mouse_down(v.data, to_model(v, e))
}

view_user_input_events_emit_mouse_up :: proc(v: ^View_User_Input_Events, e: Editor_Mouse_Event) {
	if v.on_mouse_up != nil do v.on_mouse_up(v.data, to_model(v, e))
}

view_user_input_events_emit_mouse_selection_end :: proc(v: ^View_User_Input_Events) {
	if v.on_mouse_selection_end != nil do v.on_mouse_selection_end(v.data)
}

view_user_input_events_emit_mouse_drag :: proc(v: ^View_User_Input_Events, e: Editor_Mouse_Event) {
	if v.on_mouse_drag != nil do v.on_mouse_drag(v.data, to_model(v, e))
}

view_user_input_events_emit_mouse_drop :: proc(v: ^View_User_Input_Events, e: Partial_Editor_Mouse_Event) {
	if v.on_mouse_drop != nil do v.on_mouse_drop(v.data, to_model(v, e))
}

view_user_input_events_emit_mouse_drop_canceled :: proc(v: ^View_User_Input_Events) {
	if v.on_mouse_drop_canceled != nil do v.on_mouse_drop_canceled(v.data)
}

view_user_input_events_emit_mouse_wheel :: proc(v: ^View_User_Input_Events, e: ^ui.Standard_Wheel_Event) {
	if v.on_mouse_wheel != nil do v.on_mouse_wheel(v.data, e)
}

@(private = "file")
to_model :: proc {
	to_model_full,
	to_model_partial,
}

@(private = "file")
to_model_full :: proc(v: ^View_User_Input_Events, e: Editor_Mouse_Event) -> Editor_Mouse_Event {
	return {e.event, convert_view_to_model_mouse_target(e.target, v.coordinates_converter)}
}

@(private = "file")
to_model_partial :: proc(v: ^View_User_Input_Events, e: Partial_Editor_Mouse_Event) -> Partial_Editor_Mouse_Event {
	target, ok := e.target.?
	if !ok do return e
	return {e.event, convert_view_to_model_mouse_target(target, v.coordinates_converter)}
}

convert_view_to_model_mouse_target :: proc(target: Mouse_Target, c: ec.Coordinates_Converter) -> Mouse_Target {
	result := target
	if position, ok := target.position.?; ok do result.position = c.convert_view_position_to_model_position(c.data, position)
	if range, ok := target.range.?; ok do result.range = c.convert_view_range_to_model_range(c.data, range)
	if zone, ok := target.detail.(Mouse_Target_View_Zone_Data); ok {
		converted := Mouse_Target_View_Zone_Data {
			view_zone_id      = zone.view_zone_id,
			position          = c.convert_view_position_to_model_position(c.data, zone.position),
			after_line_number = c.convert_view_position_to_model_position(c.data, {zone.after_line_number, 1}).line_number,
		}
		if p, has := zone.position_before.?; has do converted.position_before = c.convert_view_position_to_model_position(c.data, p)
		if p, has := zone.position_after.?; has do converted.position_after = c.convert_view_position_to_model_position(c.data, p)
		result.detail = converted
	}
	return result
}
