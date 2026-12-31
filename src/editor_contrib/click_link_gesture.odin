// Ported from vscode/src/vs/editor/contrib/gotoSymbol/browser/link/clickLinkGesture.ts (MIT)
//
// Cmd+hover and Cmd+click on something in the editor. Create it with click_link_gesture_create, listen to its three events.
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"

Trigger_Modifier :: enum u8 {
	Ctrl_Key,
	Shift_Key,
	Alt_Key,
	Meta_Key,
}

@(private = "file")
has_modifier :: proc(ctrl, shift, alt, meta: bool, modifier: Trigger_Modifier) -> bool {
	switch modifier {
	case .Ctrl_Key: return ctrl
	case .Shift_Key: return shift
	case .Alt_Key: return alt
	case .Meta_Key: return meta
	}
	return false
}

// An event that encapsulates the various trigger modifiers logic needed for go to definition. The mouse event itself is gone after
// the event, only the values here can be kept: `target.element` and `target.detail` are valid during the event only.
Click_Link_Mouse_Event :: struct {
	target:                        eb.Mouse_Target,
	has_injected_text:             bool, // the target is text that is not part of the document
	has_trigger_modifier:          bool,
	has_side_by_side_modifier:     bool,
	is_none_or_single_mouse_down:  bool,
	is_left_click:                 bool,
	is_middle_click:               bool,
	is_right_click:                bool,
	mouse_middle_click_action:     ec.Mouse_Middle_Click_Action,
}

@(private = "file")
mouse_event_create :: proc(source: eb.Editor_Mouse_Event, opts: Click_Link_Options) -> Click_Link_Mouse_Event {
	s := source.event
	e := Click_Link_Mouse_Event {
		target                    = source.target,
		is_left_click             = s.left_button,
		is_middle_click           = s.middle_button,
		is_right_click            = s.right_button,
		mouse_middle_click_action = opts.mouse_middle_click_action,
		has_trigger_modifier      = has_modifier(s.ctrl_key, s.shift_key, s.alt_key, s.meta_key, opts.trigger_modifier),
		has_side_by_side_modifier = has_modifier(s.ctrl_key, s.shift_key, s.alt_key, s.meta_key, opts.trigger_side_by_side_modifier),
		is_none_or_single_mouse_down = s.detail <= 1,
	}
	if data, ok := source.target.detail.(eb.Mouse_Target_Content_Text_Data); ok do e.has_injected_text = data.injected_text != nil
	if e.is_middle_click && opts.mouse_middle_click_action == .Ctrl_Left_Click {
		// Redirect middle click to left click with modifier
		e.is_middle_click = false
		e.is_left_click = true
		e.has_trigger_modifier = true
	}
	return e
}

Click_Link_Keyboard_Event :: struct {
	key_code_is_trigger_key:      bool,
	key_code_is_side_by_side_key: bool,
	has_trigger_modifier:         bool,
}

@(private = "file")
keyboard_event_create :: proc(s: ^ui.Standard_Keyboard_Event, opts: Click_Link_Options) -> Click_Link_Keyboard_Event {
	return {
		s.key_code == opts.trigger_key,
		s.key_code == opts.trigger_side_by_side_key,
		has_modifier(s.ctrl_key, s.shift_key, s.alt_key, s.meta_key, opts.trigger_modifier),
	}
}

Click_Link_Options :: struct {
	trigger_key:                   base.Key_Code,
	trigger_modifier:              Trigger_Modifier,
	trigger_side_by_side_key:      base.Key_Code,
	trigger_side_by_side_modifier: Trigger_Modifier,
	mouse_middle_click_action:     ec.Mouse_Middle_Click_Action,
}

@(private = "file")
create_options :: proc(editor: ^eb.Code_Editor) -> Click_Link_Options {
	options := eb.code_editor_get_options(editor)
	middle := options.mouse_middle_click_action
	if options.multi_cursor_modifier == .Alt_Key {
		when ODIN_OS == .Darwin do return {.Meta, .Meta_Key, .Alt, .Alt_Key, middle}
		else do return {.Ctrl, .Ctrl_Key, .Alt, .Alt_Key, middle}
	}
	when ODIN_OS == .Darwin do return {.Alt, .Alt_Key, .Meta, .Meta_Key, middle}
	else do return {.Alt, .Alt_Key, .Ctrl, .Ctrl_Key, middle}
}

Click_Link_Gesture_Options :: struct {
	data:                                rawptr,
	// Return 0 if the mouse event should not be considered.
	extract_line_number_from_mouse_event: proc(data: rawptr, e: ^Click_Link_Mouse_Event) -> int,
}

// `keyboard` is nil when the mouse moved.
Click_Link_Move_Event :: struct {
	mouse:    ^Click_Link_Mouse_Event,
	keyboard: ^Click_Link_Keyboard_Event,
}

Click_Link_Gesture :: struct {
	on_mouse_move_or_relevant_key_down: base.Emitter(Click_Link_Move_Event),
	on_execute:                         base.Emitter(^Click_Link_Mouse_Event),
	on_cancel:                          base.Emitter(struct{}),
	// The rest is private.
	editor:                             ^eb.Code_Editor,
	options:                            Click_Link_Gesture_Options,
	opts:                               Click_Link_Options,
	last_mouse_move_event:              Maybe(Click_Link_Mouse_Event),
	has_trigger_key_on_mouse_down:      bool,
	line_number_on_mouse_down:          int,
	store:                              base.Disposable_Store,
}

click_link_gesture_create :: proc(editor: ^eb.Code_Editor, options := Click_Link_Gesture_Options{}) -> ^Click_Link_Gesture {
	g := new(Click_Link_Gesture, lf_heap())
	g.editor, g.options = editor, options
	g.opts = create_options(editor)
	g.store.items.allocator = lf_heap()
	s := &g.store

	base.store_add(s, base.subscribe(&editor.on_did_change_configuration, g, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		g := cast(^Click_Link_Gesture)data
		if !e.values[.Multi_Cursor_Modifier] && !e.values[.Mouse_Middle_Click_Action] do return
		opts := create_options(g.editor)
		if g.opts == opts do return
		g.opts = opts
		g.last_mouse_move_event = nil
		g.has_trigger_key_on_mouse_down = false
		g.line_number_on_mouse_down = 0
		base.fire(&g.on_cancel, struct{}{})
	}))
	base.store_add(s, base.subscribe(&editor.on_mouse_move, g, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		g := cast(^Click_Link_Gesture)data
		event := mouse_event_create(e, g.opts)
		kept := event
		kept.target.element, kept.target.detail = nil, nil
		g.last_mouse_move_event = kept
		base.fire(&g.on_mouse_move_or_relevant_key_down, Click_Link_Move_Event{&event, nil})
	}))
	base.store_add(s, base.subscribe(&editor.on_mouse_down, g, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		g := cast(^Click_Link_Gesture)data
		event := mouse_event_create(e, g.opts)
		// We need to record if we had the trigger key on mouse down because someone might select something in the editor
		// holding the mouse down and then while mouse is down start to press Ctrl/Cmd to start a copy operation and then
		// release the mouse button without wanting to do the navigation.
		// With this flag we prevent goto definition if the mouse was down before the trigger key was pressed.
		g.has_trigger_key_on_mouse_down = event.has_trigger_modifier
		g.line_number_on_mouse_down = extract_line_number(g, &event)
	}))
	base.store_add(s, base.subscribe(&editor.on_mouse_up, g, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		g := cast(^Click_Link_Gesture)data
		event := mouse_event_create(e, g.opts)
		line_number := extract_line_number(g, &event)
		if g.line_number_on_mouse_down == 0 || g.line_number_on_mouse_down != line_number do return
		if g.has_trigger_key_on_mouse_down || event.is_middle_click && event.mouse_middle_click_action == .Open_Link {
			base.fire(&g.on_execute, &event)
		}
	}))
	base.store_add(s, base.subscribe(&editor.on_key_down, g, proc(data: rawptr, source: ^ui.Standard_Keyboard_Event) {
		g := cast(^Click_Link_Gesture)data
		e := keyboard_event_create(source, g.opts)
		last, moved := g.last_mouse_move_event.?
		// User just pressed Ctrl/Cmd (normal goto definition), or Ctrl/Cmd+Alt (goto definition to the side)
		if moved && (e.key_code_is_trigger_key || e.key_code_is_side_by_side_key && e.has_trigger_modifier) {
			base.fire(&g.on_mouse_move_or_relevant_key_down, Click_Link_Move_Event{&last, &e})
		} else if e.has_trigger_modifier {
			// remove decorations if user holds another key with ctrl/cmd to prevent accident goto declaration
			base.fire(&g.on_cancel, struct{}{})
		}
	}))
	base.store_add(s, base.subscribe(&editor.on_key_up, g, proc(data: rawptr, source: ^ui.Standard_Keyboard_Event) {
		g := cast(^Click_Link_Gesture)data
		if keyboard_event_create(source, g.opts).key_code_is_trigger_key do base.fire(&g.on_cancel, struct{}{})
	}))
	base.store_add(s, base.subscribe(&editor.on_mouse_drag, g, proc(data: rawptr, _: eb.Editor_Mouse_Event) {reset(cast(^Click_Link_Gesture)data)}))
	base.store_add(s, base.subscribe(&editor.on_did_change_cursor_selection, g, proc(data: rawptr, e: ec.Cursor_Selection_Changed_Event) {
		// immediately stop this feature if the user starts to select (https://github.com/microsoft/vscode/issues/7827)
		if e.selection.start_column != e.selection.end_column do reset(cast(^Click_Link_Gesture)data)
	}))
	base.store_add(s, base.subscribe(&editor.on_did_change_model, g, proc(data: rawptr, _: ec.Model_Changed_Event) {reset(cast(^Click_Link_Gesture)data)}))
	base.store_add(s, base.subscribe(&editor.on_did_change_model_content, g, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		reset(cast(^Click_Link_Gesture)data)
	}))
	base.store_add(s, base.subscribe(&editor.on_did_scroll_change, g, proc(data: rawptr, e: ec.Scroll_Event) {
		if e.scroll_top_changed || e.scroll_left_changed do reset(cast(^Click_Link_Gesture)data)
	}))
	return g
}

click_link_gesture_destroy :: proc(g: ^Click_Link_Gesture) {
	if g == nil do return
	base.store_destroy(&g.store)
	base.emitter_destroy(&g.on_mouse_move_or_relevant_key_down)
	base.emitter_destroy(&g.on_execute)
	base.emitter_destroy(&g.on_cancel)
	lf_free_later(g)
}

@(private = "file")
extract_line_number :: proc(g: ^Click_Link_Gesture, e: ^Click_Link_Mouse_Event) -> int {
	if g.options.extract_line_number_from_mouse_event != nil do return g.options.extract_line_number_from_mouse_event(g.options.data, e)
	position, ok := e.target.position.?
	return position.line_number if ok else 0
}

@(private = "file")
reset :: proc(g: ^Click_Link_Gesture) {
	g.last_mouse_move_event = nil
	g.has_trigger_key_on_mouse_down = false
	base.fire(&g.on_cancel, struct{}{})
}
