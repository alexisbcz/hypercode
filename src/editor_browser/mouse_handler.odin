// Ported from vscode/src/vs/editor/browser/controller/mouseHandler.ts (MIT)
//
// `IPointerHandlerHelper` is Pointer_Handler_Helper (view.odin).
package editor_browser

import "core:time"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

Mouse_Handler :: struct {
	using handler:         ec.View_Event_Handler,
	ctx:                   ^ec.View_Context,
	view_controller:       ^View_Controller,
	helper:                Pointer_Handler_Helper,
	mouse_target_factory:  Mouse_Target_Factory,
	mouse_down_operation:  Mouse_Down_Operation,
	last_mouse_leave_time: f64,
	height:                int,
	mouse_leave_monitor:   base.Disposable,
	capture_pointer_id:    int,
	wheel:                 Wheel_Zoom,
	store:                 base.Disposable_Store,
}

@(private = "file")
Wheel_Zoom :: struct {
	prev_mouse_wheel_time:       f64,
	gesture_start_zoom_level:    f64,
	gesture_has_zoom_modifiers:  bool,
	gesture_accumulated_delta:   f64,
}

@(private = "file")
now_ms :: proc() -> f64 {return f64(time.to_unix_nanoseconds(time.now()) / 1_000_000)}

// Owned by the caller; end it with mouse_handler_destroy.
mouse_handler_create :: proc(ctx: ^ec.View_Context, view_controller: ^View_Controller, helper: Pointer_Handler_Helper) -> ^Mouse_Handler {
	h := new(Mouse_Handler)
	ec.view_event_handler_init(&h.handler, h)
	h.ctx, h.view_controller, h.helper = ctx, view_controller, helper
	h.mouse_target_factory = {ctx, helper}
	mouse_down_operation_init(&h.mouse_down_operation, h)
	h.last_mouse_leave_time = -1
	h.height = ctx.configuration.options.layout_info.height

	node := helper.view_dom_node
	listen :: proc(h: ^Mouse_Handler, type: dom.Event_Type, callback: proc(data: rawptr, e: ^Editor_Dom_Mouse_Event)) {
		base.store_add(&h.store, editor_mouse_event_listen(h.helper.view_dom_node, h.helper.view_dom_node, type, h, callback))
	}
	listen(h, .Contextmenu, proc(data: rawptr, e: ^Editor_Dom_Mouse_Event) {
		h := cast(^Mouse_Handler)data
		view_controller_emit_context_menu(h.view_controller, {&e.standard, mouse_handler_create_mouse_target(h, e, true)})
	})
	listen(h, .Mouse_Move, proc(data: rawptr, e: ^Editor_Dom_Mouse_Event) {
		h := cast(^Mouse_Handler)data
		on_mouse_move(h, e)
		// A mouse that moves really quickly may leave without an event. As long as the mouse is over the editor, this listener recovers.
		if h.mouse_leave_monitor.dispose == nil {
			h.mouse_leave_monitor = dom.add_listener(h.helper.view_dom_node.doc.root, .Mouse_Move, h, proc(data: rawptr, e: ^dom.Event) {
				h := cast(^Mouse_Handler)data
				if ui.is_ancestor(e.target, h.helper.view_dom_node) do return
				event := editor_dom_mouse_event_create(e, false, h.helper.view_dom_node)
				on_mouse_leave(h, &event)
			})
		}
	})
	listen(h, .Mouse_Up, proc(data: rawptr, e: ^Editor_Dom_Mouse_Event) {
		h := cast(^Mouse_Handler)data
		view_controller_emit_mouse_up(h.view_controller, {&e.standard, mouse_handler_create_mouse_target(h, e, true)})
	})
	listen(h, .Mouse_Leave, proc(data: rawptr, e: ^Editor_Dom_Mouse_Event) {on_mouse_leave(cast(^Mouse_Handler)data, e)})
	// The pointer id is saved for the .Mouse_Down that follows, which has the click count.
	listen(h, .Pointer_Down, proc(data: rawptr, e: ^Editor_Dom_Mouse_Event) {
		h := cast(^Mouse_Handler)data
		h.capture_pointer_id = int(e.browser_event.pointer_id)
	})
	// The monitor of the operation is registered in .Mouse_Down and may miss a .Pointer_Up that was already on its way.
	base.store_add(&h.store, dom.add_listener(node, .Pointer_Up, h, proc(data: rawptr, e: ^dom.Event) {
		h := cast(^Mouse_Handler)data
		global_editor_pointer_move_monitor_stop_monitoring(&h.mouse_down_operation.mouse_move_monitor, e)
	}))
	listen(h, .Mouse_Down, proc(data: rawptr, e: ^Editor_Dom_Mouse_Event) {
		h := cast(^Mouse_Handler)data
		on_mouse_down(h, e, h.capture_pointer_id)
	})
	h.wheel.gesture_start_zoom_level = ec.editor_zoom_get_zoom_level()
	base.store_add(&h.store, dom.add_listener(node, .Wheel, h, on_mouse_wheel, {capture = true, passive = false}))

	h.on_configuration_changed = proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
		h := cast(^Mouse_Handler)data
		if ec.view_configuration_changed_event_has_changed(e, .Layout_Info) {
			height := h.ctx.configuration.options.layout_info.height
			if h.height != height {
				h.height = height
				global_editor_pointer_move_monitor_stop_monitoring(&h.mouse_down_operation.mouse_move_monitor)
			}
		}
		return false
	}
	h.on_cursor_state_changed = proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
		h := cast(^Mouse_Handler)data
		h.mouse_down_operation.current_selection = e.selections[0]
		return false
	}
	ec.view_context_add_event_handler(ctx, &h.handler)
	return h
}

mouse_handler_destroy :: proc(h: ^Mouse_Handler) {
	ec.view_context_remove_event_handler(h.ctx, &h.handler)
	base.dispose(&h.mouse_leave_monitor)
	base.store_destroy(&h.store)
	mouse_down_operation_destroy(&h.mouse_down_operation)
	free(h)
}

// nil: outside of the editor.
mouse_handler_get_target_at_client_point :: proc(h: ^Mouse_Handler, client_x, client_y: f64) -> Maybe(Mouse_Target) {
	pos := Page_Coordinates{client_x, client_y}
	editor_pos := create_editor_page_position(h.helper.view_dom_node)
	if pos.y < editor_pos.y || pos.y > editor_pos.y + editor_pos.height || pos.x < editor_pos.x || pos.x > editor_pos.x + editor_pos.width {
		return nil
	}
	relative_pos := create_coordinates_relative_to_editor(h.helper.view_dom_node, editor_pos, pos)
	last_render_data := pointer_handler_helper_get_last_render_data(h.helper)
	return mouse_target_factory_create_mouse_target(&h.mouse_target_factory, last_render_data, editor_pos, pos, relative_pos, nil)
}

// With `test_event_target` false the target is what is at the position of the event.
mouse_handler_create_mouse_target :: proc(h: ^Mouse_Handler, e: ^Editor_Dom_Mouse_Event, test_event_target: bool) -> Mouse_Target {
	target: ^dom.Element
	if test_event_target {
		target = e.target
		view_dom_node := h.helper.view_dom_node
		if !ui.is_ancestor(target, view_dom_node) && ui.is_in_shadow_dom(view_dom_node) {
			target = nil
			for el in dom.elements_from_point(view_dom_node.doc, e.posx, e.posy, context.temp_allocator) {
				if dom.contains(view_dom_node, el) {
					target = el
					break
				}
			}
		}
	}
	relative_pos := editor_dom_mouse_event_get_relative_pos(e)
	return mouse_target_factory_create_mouse_target(
		&h.mouse_target_factory,
		pointer_handler_helper_get_last_render_data(h.helper),
		editor_dom_mouse_event_get_editor_pos(e),
		e.pos,
		relative_pos,
		target,
	)
}

@(private = "file")
on_mouse_move :: proc(h: ^Mouse_Handler, e: ^Editor_Dom_Mouse_Event) {
	if !mouse_target_factory_mouse_target_is_widget(&h.mouse_target_factory, e) do ui.standard_mouse_event_prevent_default(&e.standard)
	if h.mouse_down_operation.is_active do return // In selection/drag operation
	if e.timestamp < h.last_mouse_leave_time do return // It occurred before the mouse left the editor

	target := mouse_handler_create_mouse_target(h, e, true)
	// Show the text cursor where a click in the margin places the cursor (see hit_test_margin)
	options := h.ctx.configuration.options
	is_content_in_margin := target.type == .Content_Empty && editor_dom_mouse_event_get_relative_pos(e).x < f64(options.layout_info.content_left)
	dom.toggle_class(h.helper.margin_dom_node, ui.MOUSE_CURSOR_TEXT_CSS_CLASS_NAME, is_content_in_margin && options.mouse_style == .Text)
	view_controller_emit_mouse_move(h.view_controller, {&e.standard, target})
}

@(private = "file")
on_mouse_leave :: proc(h: ^Mouse_Handler, e: ^Editor_Dom_Mouse_Event) {
	base.dispose(&h.mouse_leave_monitor)
	dom.remove_class(h.helper.margin_dom_node, ui.MOUSE_CURSOR_TEXT_CSS_CLASS_NAME)
	h.last_mouse_leave_time = now_ms()
	view_controller_emit_mouse_leave(h.view_controller, {event = &e.standard})
}

@(private = "file")
on_mouse_down :: proc(h: ^Mouse_Handler, e: ^Editor_Dom_Mouse_Event, pointer_id: int) {
	focus :: proc(h: ^Mouse_Handler, e: ^Editor_Dom_Mouse_Event) {
		ui.standard_mouse_event_prevent_default(&e.standard)
		pointer_handler_helper_focus_text_area(h.helper)
	}

	t := mouse_handler_create_mouse_target(h, e, true)
	should_handle := e.left_button || e.middle_button
	if base.IS_MACINTOSH && e.left_button && e.ctrl_key do should_handle = false

	is_selectable := t.type == .Content_Text || t.type == .Content_Empty
	if t.type == .Gutter_Line_Numbers && h.ctx.configuration.options.select_on_line_numbers do is_selectable = true

	if should_handle && is_selectable {
		focus(h, e)
		mouse_down_operation_start(&h.mouse_down_operation, t.type, e, pointer_id)
	} else {
		#partial switch t.type {
		case .Gutter_Glyph_Margin, .Gutter_Line_Numbers, .Gutter_Line_Decorations:
			// Do not steal focus
			ui.standard_mouse_event_prevent_default(&e.standard)
		case .Content_View_Zone, .Gutter_View_Zone:
			zone := t.detail.(Mouse_Target_View_Zone_Data)
			if should_handle && pointer_handler_helper_should_suppress_mouse_down_on_view_zone(h.helper, zone.view_zone_id) {
				focus(h, e)
				mouse_down_operation_start(&h.mouse_down_operation, t.type, e, pointer_id)
			}
		case .Content_Widget:
			if pointer_handler_helper_should_suppress_mouse_down_on_widget(h.helper, string(t.detail.(Mouse_Target_Widget_Id))) do focus(h, e)
		}
	}
	view_controller_emit_mouse_down(h.view_controller, {&e.standard, t})
}

@(private = "file")
on_mouse_wheel :: proc(data: rawptr, browser_event: ^dom.Event) {
	// On macOS this is cmd + two fingers scroll (`meta_key`) and also the two fingers pinch gesture (`ctrl_key`)
	has_zoom_modifiers :: proc(e: ^dom.Event) -> bool {
		if e.shift_key || e.alt_key do return false
		return e.meta_key || e.ctrl_key if base.IS_MACINTOSH else e.ctrl_key && !e.meta_key
	}

	h := cast(^Mouse_Handler)data
	e := ui.standard_wheel_event(browser_event)
	view_controller_emit_mouse_wheel(h.view_controller, &e)
	if !h.ctx.configuration.options.mouse_wheel_zoom do return

	ui.mouse_wheel_classifier_accept_standard_wheel_event(&ui.mouse_wheel_classifier, &e)
	w := &h.wheel
	if ui.mouse_wheel_classifier_is_physical_mouse_wheel(&ui.mouse_wheel_classifier) {
		if !has_zoom_modifiers(browser_event) do return
		ec.editor_zoom_set_zoom_level(ec.editor_zoom_get_zoom_level() + (1 if e.delta_y > 0 else -1))
	} else {
		// Events within 50ms of each other are part of the same gesture. The keys count only at its start, not in the inertia phase. The
		// deltas of a gesture are accumulated.
		now := now_ms()
		if now - w.prev_mouse_wheel_time > 50 {
			w.gesture_start_zoom_level = ec.editor_zoom_get_zoom_level()
			w.gesture_has_zoom_modifiers = has_zoom_modifiers(browser_event)
			w.gesture_accumulated_delta = 0
		}
		w.prev_mouse_wheel_time = now
		w.gesture_accumulated_delta += e.delta_y
		if !w.gesture_has_zoom_modifiers do return
		ec.editor_zoom_set_zoom_level(w.gesture_start_zoom_level + w.gesture_accumulated_delta / 5)
	}
	dom.prevent_default(browser_event)
	dom.stop_propagation(browser_event)
}

// ---------------------------------------------------------------------------------------------------------------------

// From the press of a button to its release: selects, extends the selection or drags it. Part of the Mouse_Handler.
Mouse_Down_Operation :: struct {
	owner:                       ^Mouse_Handler,
	mouse_move_monitor:          Global_Editor_Pointer_Move_Monitor,
	top_bottom_drag_scrolling:   Drag_Scrolling,
	left_right_drag_scrolling:   Drag_Scrolling,
	mouse_state:                 Mouse_Down_State,
	current_selection:           ec.Selection, // in view coordinates
	is_active:                   bool,
	last_mouse_event:            Editor_Dom_Mouse_Event, // a kept copy, see editor_dom_mouse_event_keep
	last_mouse_event_is_start:   bool, // the mouse did not move since the press
	// Of the event that started the operation
	start_left_button:           bool,
	start_shift_key:             bool,
	start_pointer_id:            int,
}

@(private = "file")
mouse_down_operation_init :: proc(op: ^Mouse_Down_Operation, owner: ^Mouse_Handler) {
	op.owner = owner
	global_editor_pointer_move_monitor_init(&op.mouse_move_monitor, owner.helper.view_dom_node)
	dispatch :: proc(data: rawptr, position: Mouse_Target, in_selection_mode: bool, reveal_type: Navigation_Command_Reveal_Type) {
		dispatch_mouse(cast(^Mouse_Down_Operation)data, position, in_selection_mode, reveal_type)
	}
	drag_scrolling_init(&op.top_bottom_drag_scrolling, owner.ctx, owner.helper, &owner.mouse_target_factory, .Top_Bottom, op, dispatch)
	drag_scrolling_init(&op.left_right_drag_scrolling, owner.ctx, owner.helper, &owner.mouse_target_factory, .Left_Right, op, dispatch)
	op.current_selection = ec.selection_create(1, 1, 1, 1)
}

@(private = "file")
mouse_down_operation_destroy :: proc(op: ^Mouse_Down_Operation) {
	global_editor_pointer_move_monitor_destroy(&op.mouse_move_monitor)
	drag_scrolling_destroy(&op.top_bottom_drag_scrolling)
	drag_scrolling_destroy(&op.left_right_drag_scrolling)
	editor_dom_mouse_event_release(&op.last_mouse_event)
}

@(private = "file")
set_last_mouse_event :: proc(op: ^Mouse_Down_Operation, e: ^Editor_Dom_Mouse_Event, is_start: bool) {
	kept := editor_dom_mouse_event_keep(e)
	editor_dom_mouse_event_release(&op.last_mouse_event)
	op.last_mouse_event, op.last_mouse_event_is_start = kept, is_start
}

@(private = "file")
on_mouse_down_then_move :: proc(data: rawptr, e: ^Editor_Dom_Mouse_Event) {
	op := cast(^Mouse_Down_Operation)data
	set_last_mouse_event(op, e, false)
	mouse_down_state_set_modifiers(&op.mouse_state, e)

	position, ok := find_mouse_position(op, e, false).?
	if !ok do return // the position is unknown
	if op.mouse_state.is_drag_and_drop {
		view_controller_emit_mouse_drag(op.owner.view_controller, {&e.standard, position})
	} else if outside, is_outside := position.detail.(Mouse_Target_Outside_Data); is_outside {
		if outside.outside_position == .Above || outside.outside_position == .Below {
			drag_scrolling_start(&op.top_bottom_drag_scrolling, position, e)
			drag_scrolling_stop(&op.left_right_drag_scrolling)
		} else {
			drag_scrolling_start(&op.left_right_drag_scrolling, position, e)
			drag_scrolling_stop(&op.top_bottom_drag_scrolling)
		}
	} else {
		drag_scrolling_stop(&op.top_bottom_drag_scrolling)
		drag_scrolling_stop(&op.left_right_drag_scrolling)
		dispatch_mouse(op, position, true, .Minimal)
	}
}

@(private = "file")
mouse_down_operation_start :: proc(op: ^Mouse_Down_Operation, target_type: Mouse_Target_Type, e: ^Editor_Dom_Mouse_Event, pointer_id: int) {
	set_last_mouse_event(op, e, !op.is_active)
	state := &op.mouse_state
	state.started_on_line_numbers = target_type == .Gutter_Line_Numbers
	state.left_button, state.middle_button = e.left_button, e.middle_button
	mouse_down_state_set_modifiers(state, e)

	target, has_target := find_mouse_position(op, e, true).?
	if !has_target do return // the position is unknown
	position, has_position := target.position.?
	if !has_position do return

	mouse_down_state_try_set_count(state, int(e.detail), position)
	// The event goes out and contributions might rely on the count.
	e.detail = type_of(e.detail)(state.count)
	op.last_mouse_event.detail = e.detail

	options := op.owner.ctx.configuration.options
	lines := op.owner.helper.view_lines_dom_node
	if !op.is_active {
		op.start_left_button, op.start_shift_key, op.start_pointer_id = e.left_button, e.shift_key, pointer_id
	}

	if !options.read_only &&
	   options.drag_and_drop &&
	   !options.column_selection &&
	   !state.alt_key && // we don't support multiple mouse
	   state.count < 2 && // only single click on a selection can work
	   !op.is_active && // the mouse is not down yet
	   !ec.range_is_empty(op.current_selection.range) && // we don't drag single cursor
	   target.type == .Content_Text && // single click on text
	   ec.range_contains_position(op.current_selection.range, position) { 	// single click on a selection
		state.is_drag_and_drop = true
		op.is_active = true
		global_editor_pointer_move_monitor_start_monitoring(
			&op.mouse_move_monitor, lines, int(e.buttons), op, on_mouse_down_then_move, on_drag_and_drop_stop,
		)
		return
	}

	state.is_drag_and_drop = false
	dispatch_mouse(op, target, e.shift_key, .Minimal)
	if !op.is_active {
		op.is_active = true
		global_editor_pointer_move_monitor_start_monitoring(
			&op.mouse_move_monitor, lines, int(e.buttons), op, on_mouse_down_then_move,
			proc(data: rawptr, release: ^dom.Event) {
				op := cast(^Mouse_Down_Operation)data
				stop(op)
				emit_mouse_selection_end_if_released(op, release)
			},
		)
	}
}

@(private = "file")
on_drag_and_drop_stop :: proc(data: rawptr, browser_event: ^dom.Event) {
	op := cast(^Mouse_Down_Operation)data
	c := op.owner.view_controller
	if browser_event != nil && (browser_event.type == .Key_Down || browser_event.type == .Key_Up) {
		view_controller_emit_mouse_drop_canceled(c)
	} else {
		drop := Partial_Editor_Mouse_Event{event = &op.last_mouse_event.standard}
		// Without a position, such as in a view zone, there is no target.
		if find_mouse_position(op, &op.last_mouse_event, false) != nil {
			drop.target = mouse_handler_create_mouse_target(op.owner, &op.last_mouse_event, true)
		}
		view_controller_emit_mouse_drop(c, drop)
	}
	stop(op)
	// A Shift-click without a drag applies its selection in the drop handler.
	if op.start_shift_key && op.last_mouse_event_is_start do emit_mouse_selection_end_if_released(op, browser_event)
}

@(private = "file")
emit_mouse_selection_end_if_released :: proc(op: ^Mouse_Down_Operation, release: ^dom.Event) {
	if !op.start_left_button || release == nil do return
	#partial switch release.type {
	case .Pointer_Up, .Pointer_Move, .Pointer_Cancel:
	case: return
	}
	if int(release.pointer_id) != op.start_pointer_id || release.buttons & 1 != 0 do return
	view_controller_emit_mouse_selection_end(op.owner.view_controller)
}

@(private = "file")
stop :: proc(op: ^Mouse_Down_Operation) {
	op.is_active = false
	drag_scrolling_stop(&op.top_bottom_drag_scrolling)
	drag_scrolling_stop(&op.left_right_drag_scrolling)
}

@(private = "file")
get_position_outside_editor :: proc(op: ^Mouse_Down_Operation, e: ^Editor_Dom_Mouse_Event) -> Maybe(Mouse_Target) {
	ctx := op.owner.ctx
	vm, layout := ctx.view_model, ctx.view_layout
	content := editor_dom_mouse_event_get_editor_pos(e)
	relative_pos := editor_dom_mouse_event_get_relative_pos(e)
	mouse_column := mouse_target_factory_get_mouse_column(&op.owner.mouse_target_factory, relative_pos)

	if is_above := e.posy < content.y; is_above || e.posy > content.y + content.height {
		outside_position: Mouse_Target_Outside_Position = .Above if is_above else .Below
		outside_distance := content.y - e.posy if is_above else e.posy - content.y - content.height
		vertical_offset := ec.view_layout_get_current_scroll_top(layout)
		vertical_offset = max(vertical_offset - outside_distance, 0) if is_above else vertical_offset + relative_pos.y
		if zone, ok := mouse_target_get_zone_at_coord(ctx, vertical_offset).?; ok {
			if new_position, found := help_position_jump_over_view_zone(op, zone).?; found {
				return mouse_target_create_outside_editor(mouse_column, new_position, outside_position, outside_distance)
			}
		}
		line_number := ec.view_layout_get_line_number_at_vertical_offset(layout, vertical_offset)
		column := 1 if is_above else ec.view_model_get_line_max_column(vm, line_number)
		return mouse_target_create_outside_editor(mouse_column, {line_number, column}, outside_position, outside_distance)
	}

	info := &ctx.configuration.options.layout_info
	x_left := f64(info.content_left)
	// 0: the minimap is hidden
	x_right := f64(info.width - info.vertical_scrollbar_width if info.minimap.minimap_left == 0 else info.minimap.minimap_left)
	is_left := relative_pos.x <= x_left
	if !is_left && relative_pos.x < x_right do return nil

	line_number := ec.view_layout_get_line_number_at_vertical_offset(layout, ec.view_layout_get_current_scroll_top(layout) + relative_pos.y)
	is_rtl := ec.view_model_get_text_direction(vm, line_number) == .RTL
	column := 1 if is_left != is_rtl else ec.view_model_get_line_max_column(vm, line_number)
	if is_left do return mouse_target_create_outside_editor(mouse_column, {line_number, column}, .Left, x_left - relative_pos.x)
	return mouse_target_create_outside_editor(mouse_column, {line_number, column}, .Right, relative_pos.x - x_right)
}

@(private = "file")
find_mouse_position :: proc(op: ^Mouse_Down_Operation, e: ^Editor_Dom_Mouse_Event, test_event_target: bool) -> Maybe(Mouse_Target) {
	if outside, ok := get_position_outside_editor(op, e).?; ok do return outside
	t := mouse_handler_create_mouse_target(op.owner, e, test_event_target)
	if t.position == nil do return nil
	if zone, is_zone := t.detail.(Mouse_Target_View_Zone_Data); is_zone {
		if new_position, ok := help_position_jump_over_view_zone(op, zone).?; ok {
			t.position = new_position
			t.range = ec.range_from_positions(new_position)
		}
	}
	return t
}

// Force position on view zones to go above or below depending on where selection started from
@(private = "file")
help_position_jump_over_view_zone :: proc(op: ^Mouse_Down_Operation, zone: Mouse_Target_View_Zone_Data) -> Maybe(ec.Position) {
	before, has_before := zone.position_before.?
	after, has_after := zone.position_after.?
	if !has_before || !has_after do return nil
	return before if ec.position_is_before(before, ec.selection_get_selection_start(op.current_selection)) else after
}

@(private = "file")
dispatch_mouse :: proc(op: ^Mouse_Down_Operation, target: Mouse_Target, in_selection_mode: bool, reveal_type: Navigation_Command_Reveal_Type) {
	position, ok := target.position.?
	if !ok do return
	text, is_text := target.detail.(Mouse_Target_Content_Text_Data)
	s := &op.mouse_state
	view_controller_dispatch_mouse(op.owner.view_controller, {
		position                = position,
		mouse_column            = target.mouse_column,
		reveal_type             = reveal_type,
		started_on_line_numbers = s.started_on_line_numbers,
		in_selection_mode       = in_selection_mode,
		mouse_down_count        = s.count,
		alt_key                 = s.alt_key,
		ctrl_key                = s.ctrl_key,
		meta_key                = s.meta_key,
		shift_key               = s.shift_key,
		left_button             = s.left_button,
		middle_button           = s.middle_button,
		on_injected_text        = is_text && text.injected_text != nil,
	})
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
CLEAR_MOUSE_DOWN_COUNT_TIME :: 400 // ms

Mouse_Down_State :: struct {
	alt_key, ctrl_key, meta_key, shift_key: bool,
	left_button, middle_button:             bool,
	started_on_line_numbers:                bool,
	is_drag_and_drop:                       bool,
	count:                                  int,
	last_position:                          Maybe(ec.Position),
	last_position_equal_count:              int,
	last_set_count_time:                    f64,
}

@(private = "file")
mouse_down_state_set_modifiers :: proc(s: ^Mouse_Down_State, e: ^Editor_Dom_Mouse_Event) {
	s.alt_key, s.ctrl_key, s.meta_key, s.shift_key = e.alt_key, e.ctrl_key, e.meta_key, e.shift_key
}

@(private = "file")
mouse_down_state_try_set_count :: proc(s: ^Mouse_Down_State, mouse_down_count: int, position: ec.Position) {
	count := mouse_down_count
	// a. Invalidate multiple clicking if too much time has passed
	now := now_ms()
	if now - s.last_set_count_time > CLEAR_MOUSE_DOWN_COUNT_TIME do count = 1
	s.last_set_count_time = now
	// b. Ensure that we don't jump from single click to triple click in one go
	count = min(count, s.count + 1)
	// c. Invalidate multiple clicking if the logical position is different
	if last, ok := s.last_position.?; ok && last == position do s.last_position_equal_count += 1
	else do s.last_position_equal_count = 1
	s.last_position = position
	s.count = min(count, s.last_position_equal_count)
}
