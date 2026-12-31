// Ported from vscode/src/vs/editor/contrib/gotoSymbol/browser/peek/referencesController.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

CTX_REFERENCE_SEARCH_VISIBLE := platform.Raw_Context_Key {
	key           = "referenceSearchVisible",
	default_value = false,
	description   = "Whether reference peek is visible, like 'Peek References' or 'Peek Definition'",
}

REFERENCES_CONTROLLER_ID :: "editor.contrib.referencesController"

@(private = "file")
STORAGE_KEY :: "peekViewLayout"

References_Controller :: struct {
	editor:                     ^eb.Code_Editor,
	services:                   ^platform.Services,
	refs:                       int, // the editor and pending work
	is_disposed:                bool,
	listeners:                  base.Disposable_Store,
	widget:                     ^Reference_Widget,
	model:                      ^References_Model, // retained
	model_promise:              ^base.Promise(^References_Model), // of the last request, retained
	peek_mode:                  bool,
	request_id_pool:            int,
	ignore_model_change_event:  bool,
	reference_search_visible:   platform.Context_Key,
}

references_controller_get :: proc(editor: ^eb.Code_Editor) -> ^References_Controller {
	return cast(^References_Controller)eb.code_editor_get_contribution(editor, REFERENCES_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(References_Controller, lf_heap())
	c.editor, c.services, c.refs = editor, editor.services, 1
	c.listeners.items.allocator = lf_heap()
	c.reference_search_visible = platform.raw_context_key_bind_to(CTX_REFERENCE_SEARCH_VISIBLE, editor.context_key_service)
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^References_Controller)data
		c.is_disposed = true
		platform.context_key_reset(c.reference_search_visible)
		clear_widget(c)
		base.store_destroy(&c.listeners)
		controller_release(c)
	}}
}

@(private = "file")
controller_release :: proc(data: rawptr) {
	c := cast(^References_Controller)data
	c.refs -= 1
	if c.refs == 0 do free(c, lf_heap())
}

@(private = "file")
clear_widget :: proc(c: ^References_Controller) {
	widget, model := c.widget, c.model
	if widget != nil do zone_widget_dispose(widget) // on_did_close clears c.widget
	c.widget, c.model = nil, nil
	if model != nil {
		references_model_dispose(model)
		references_model_release(model)
	}
	if p := c.model_promise; p != nil {
		c.model_promise = nil
		base.promise_release(p)
	}
}

// Shows or hides the peek view at `range`. Takes over the promise, which has to retain its value for its own lifetime.
references_controller_toggle_widget :: proc(c: ^References_Controller, range: ec.Range, model_promise: ^base.Promise(^References_Model), peek_mode: bool) {
	// close current widget and return early is position didn't change
	widget_position: Maybe(ec.Position)
	if c.widget != nil do widget_position = zone_widget_get_position(c.widget)
	references_controller_close_widget(c)
	if position, ok := widget_position.?; ok && ec.range_contains_position(range, position) {
		base.promise_release(model_promise)
		return
	}

	c.peek_mode = peek_mode
	c.model_promise = model_promise
	platform.context_key_set(c.reference_search_visible, true)

	// close the widget on model/mode changes
	base.store_add(&c.listeners, base.subscribe(&c.editor.on_did_change_model_language, c, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {
		references_controller_close_widget(cast(^References_Controller)data)
	}))
	base.store_add(&c.listeners, base.subscribe(&c.editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		c := cast(^References_Controller)data
		if !c.ignore_model_change_event do references_controller_close_widget(c)
	}))
	stored := "{}"
	if c.services.storage != nil do if value, ok := platform.storage_service_get(c.services.storage, STORAGE_KEY, .Profile); ok do stored = value
	w := reference_widget_create(c.services, c.editor, false, reference_layout_data_from_json(stored))
	c.widget = w
	peek_view_widget_set_title(w, "Loading...")
	reference_widget_show(w, range)

	base.store_add(&c.listeners, base.subscribe(&w.on_did_close, c, proc(data: rawptr, closed: ^Peek_View_Widget) {
		c := cast(^References_Controller)data
		if c.model_promise != nil do base.promise_cancel(c.model_promise)
		if c.widget == nil || c.widget != cast(^Reference_Widget)closed do return
		if c.services.storage != nil {
			platform.storage_service_store(c.services.storage, STORAGE_KEY, reference_layout_data_to_json(c.widget.layout_data), .Profile, .Machine)
		}
		c.widget = nil
	}))
	base.store_add(&c.listeners, base.subscribe(&w.on_did_select_reference, c, proc(data: rawptr, event: Reference_Selection_Event) {
		c := cast(^References_Controller)data
		element, ok := event.element.?
		if !ok do return
		switch event.kind {
		case .Show:
		case .Open:
			// when stable peek is configured we don't close
			// the peek window on selecting the editor
			if event.source != .Editor || !platform.configuration_service_get_bool(c.services.configuration, "editor.stablePeek") {
				references_controller_open_reference(c, element, false, false)
			}
		case .Side: references_controller_open_reference(c, element, true, false)
		case .Goto:
			if c.peek_mode do lf_ignore(goto_reference(c, element, true))
			else do references_controller_open_reference(c, element, false, true)
		}
	}))

	Request :: struct {
		controller: ^References_Controller, // a reference
		id:         int,
		range:      ec.Range,
	}
	c.request_id_pool += 1
	r := new(Request, lf_heap())
	r^ = {c, c.request_id_pool, range}
	c.refs += 1
	drop :: proc(data: rawptr) {
		r := cast(^Request)data
		controller_release(r.controller)
		free(r, lf_heap())
	}
	base.promise_then(model_promise, r, proc(data: rawptr, model: ^References_Model, err: base.Error) {
		r := cast(^Request)data
		defer drop(r)
		c := r.controller
		if err != nil {
			if !c.is_disposed do lf_notify_error(c.services, err)
			return
		}
		// still current request? widget still open?
		if c.is_disposed || r.id != c.request_id_pool || c.widget == nil || model == nil do return
		references_model_release(c.model)
		c.model = references_model_retain(model)
		w := c.widget

		// show widget
		reference_widget_set_model(w, model)
		text_model := eb.code_editor_get_model(c.editor)
		if text_model == nil || c.widget != w do return // might have been closed

		// set title
		if references_model_is_empty(model) do peek_view_widget_set_meta_title(w, "")
		else do peek_view_widget_set_meta_title(w, fmt.tprintf("%s (%d)", model.title, len(model.references)))

		// set 'best' selection
		selection := references_model_nearest_reference(model, text_model.uri, {r.range.start_line_number, r.range.start_column})
		if selection == nil do return
		selected := reference_widget_set_selection(w, selection)
		c.refs += 1
		base.promise_then(selected, c, proc(data: rawptr, _: struct{}, err: base.Error) {
			c := cast(^References_Controller)data
			if err != nil do base.on_unexpected_error(err)
			else if c.widget != nil && eb.code_editor_get_options(c.editor).peek_widget_default_focus == .Editor {
				reference_widget_focus_on_preview_editor(c.widget)
			}
			controller_release(c)
		}, controller_release)
		base.promise_release(selected)
	}, drop)
}

references_controller_change_focus_between_preview_and_references :: proc(c: ^References_Controller) {
	// can be called while still resolving...
	if c.widget == nil do return
	if reference_widget_is_preview_editor_focused(c.widget) do reference_widget_focus_on_reference_tree(c.widget)
	else do reference_widget_focus_on_preview_editor(c.widget)
}

references_controller_go_to_next_or_previous_reference :: proc(c: ^References_Controller, forward: bool) {
	model := eb.code_editor_get_model(c.editor)
	// can be called while still resolving...
	if model == nil || c.model == nil || c.widget == nil do return
	position, has_position := zone_widget_get_position(c.widget).?
	if !has_position do return
	source := references_model_nearest_reference(c.model, model.uri, position)
	if source == nil do return

	Request :: struct {
		controller:                         ^References_Controller, // a reference
		model:                              ^References_Model, // retained
		target:                             ^One_Reference,
		editor_focus, preview_editor_focus: bool,
	}
	r := new(Request, lf_heap())
	r^ = {
		c, references_model_retain(c.model), references_model_next_or_previous_reference(c.model, source, forward),
		eb.code_editor_has_text_focus(c.editor), reference_widget_is_preview_editor_focused(c.widget),
	}
	c.refs += 1
	drop :: proc(data: rawptr) {
		r := cast(^Request)data
		controller_release(r.controller)
		references_model_release(r.model)
		free(r, lf_heap())
	}
	selected := reference_widget_set_selection(c.widget, r.target)
	base.promise_then(selected, r, proc(data: rawptr, _: struct{}, err: base.Error) {
		r := cast(^Request)data
		c := r.controller
		if err != nil || c.is_disposed {
			if err != nil do base.on_unexpected_error(err)
			drop(r)
			return
		}
		opened := goto_reference(c, {r.target.link.uri, one_reference_get_range(r.target)}, false)
		base.promise_then(opened, r, proc(data: rawptr, _: struct{}, _: base.Error) {
			r := cast(^Request)data
			defer drop(r)
			c := r.controller
			if c.is_disposed do return
			if r.editor_focus do eb.code_editor_focus(c.editor)
			else if c.widget != nil && r.preview_editor_focus do reference_widget_focus_on_preview_editor(c.widget)
		}, drop)
		base.promise_release(opened)
	}, drop)
	base.promise_release(selected)
}

references_controller_reveal_reference :: proc(c: ^References_Controller, reference: ^One_Reference) {
	// can be called while still resolving...
	if !eb.code_editor_has_model(c.editor) || c.model == nil || c.widget == nil do return
	reference_widget_reveal_reference(c.widget, reference)
}

references_controller_close_widget :: proc(c: ^References_Controller, focus_editor := true) {
	clear_widget(c)
	platform.context_key_reset(c.reference_search_visible)
	base.store_clear(&c.listeners)
	if focus_editor do eb.code_editor_focus(c.editor)
	c.request_id_pool += 1 // Cancel pending requests
}

// The location is borrowed for the call. The caller owns the promise.
@(private = "file")
goto_reference :: proc(c: ^References_Controller, location: ec.Location, pinned: bool) -> ^base.Promise(struct{}) {
	if c.widget != nil do zone_widget_hide(c.widget)
	c.ignore_model_change_event = true

	Request :: struct {
		controller: ^References_Controller, // a reference
		range:      ec.Range,
		out:        ^base.Promise(struct{}),
	}
	out := base.promise_create(struct{})
	r := new(Request, lf_heap())
	r^ = {c, ec.range_collapse_to_start(location.range), base.promise_retain(out)}
	c.refs += 1
	drop :: proc(data: rawptr) {
		r := cast(^Request)data
		controller_release(r.controller)
		base.promise_release(r.out)
		free(r, lf_heap())
	}
	opened := lf_open_code_editor(c.services, location.uri, platform.Text_Editor_Options {
		pinned           = pinned,
		selection        = lf_editor_selection(r.range),
		selection_source = platform.TEXT_EDITOR_SELECTION_SOURCE_JUMP,
	}, c.editor)
	base.promise_then(opened, r, proc(data: rawptr, editor: ^eb.Code_Editor, err: base.Error) {
		r := cast(^Request)data
		defer drop(r)
		defer base.promise_resolve(r.out, struct{}{})
		c := r.controller
		c.ignore_model_change_event = false
		if err != nil {
			base.on_unexpected_error(err)
			return
		}
		if c.is_disposed do return
		if editor == nil || c.widget == nil || c.model == nil {
			// something went wrong...
			references_controller_close_widget(c)
			return
		}
		if c.editor == editor {
			reference_widget_show(c.widget, r.range)
			reference_widget_focus_on_reference_tree(c.widget)
			return
		}
		// we opened a different editor instance which means a different controller instance.
		// therefore we stop with this controller and continue with the other
		other := references_controller_get(editor)
		model := references_model_clone(c.model)
		peek_mode := c.peek_mode
		references_controller_close_widget(c)
		eb.code_editor_focus(editor)
		if other != nil do references_controller_toggle_widget(other, r.range, references_model_promise(model), peek_mode)
		else do references_model_release(model)
	}, drop)
	base.promise_release(opened)
	return out
}

// A resolved promise that takes over the reference to the model.
references_model_promise :: proc(model: ^References_Model) -> ^base.Promise(^References_Model) {
	return base.promise_resolved(model, references_model_release)
}

// The location is borrowed for the call.
references_controller_open_reference :: proc(c: ^References_Controller, location: ec.Location, side_by_side, pinned: bool) {
	uri := base.uri_clone(location.uri, context.temp_allocator)
	// clear stage
	if !side_by_side do references_controller_close_widget(c)
	lf_ignore(lf_open_code_editor(c.services, uri, platform.Text_Editor_Options {
		pinned           = pinned,
		selection        = lf_editor_selection(location.range),
		selection_source = platform.TEXT_EDITOR_SELECTION_SOURCE_JUMP,
	}, c.editor, side_by_side))
}

// Commands -------------------------------------------------------------------------------------------------------------

@(private = "file")
controller_of_outer_editor :: proc(services: ^platform.Services) -> ^References_Controller {
	outer := eb.get_outer_editor(services)
	return references_controller_get(outer) if outer != nil else nil
}

@(private)
register_references_controller :: proc() {
	platform.register_raw_context_keys(&CTX_REFERENCE_SEARCH_VISIBLE)
	eb.register_editor_contribution(REFERENCES_CONTROLLER_ID, create, .Lazy)

	CONTRIB :: int(platform.Keybinding_Weight.Editor_Contrib)
	WORKBENCH :: int(platform.Keybinding_Weight.Workbench_Contrib)
	key :: proc(code: base.Key_Code, mod: u32 = 0) -> u32 {return mod | u32(code)}
	visible := platform.raw_context_key_expr(CTX_REFERENCE_SEARCH_VISIBLE)
	in_peek := platform.context_key_expr_or(visible, platform.raw_context_key_expr(PEEK_CONTEXT_IN_PEEK_EDITOR))

	_ = platform.register_command_and_keybinding_rule({
		id = "togglePeekWidgetFocus", weight = CONTRIB, when_ = in_peek,
		primary = base.key_chord(key(.Key_K, base.KEY_MOD_CTRL_CMD), key(.F2)),
		handler = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if c := controller_of_outer_editor(services); c != nil do references_controller_change_focus_between_preview_and_references(c)
			return nil
		},
	})
	_ = platform.register_command_and_keybinding_rule({
		id = "goToNextReference", weight = CONTRIB - 10, when_ = in_peek, primary = key(.F4), secondary = {key(.F12)},
		handler = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if c := controller_of_outer_editor(services); c != nil do references_controller_go_to_next_or_previous_reference(c, true)
			return nil
		},
	})
	_ = platform.register_command_and_keybinding_rule({
		id = "goToPreviousReference", weight = CONTRIB - 10, when_ = in_peek,
		primary = key(.F4, base.KEY_MOD_SHIFT), secondary = {key(.F12, base.KEY_MOD_SHIFT)},
		handler = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if c := controller_of_outer_editor(services); c != nil do references_controller_go_to_next_or_previous_reference(c, false)
			return nil
		},
	})

	// commands that aren't needed anymore because there is now ContextKeyExpr.OR
	_ = platform.commands_registry_register_command_alias("goToNextReferenceFromEmbeddedEditor", "goToNextReference")
	_ = platform.commands_registry_register_command_alias("goToPreviousReferenceFromEmbeddedEditor", "goToPreviousReference")

	// close
	_ = platform.commands_registry_register_command_alias("closeReferenceSearchEditor", "closeReferenceSearch")
	_ = platform.commands_registry_register_command("closeReferenceSearch", nil, proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
		if c := controller_of_outer_editor(services); c != nil do references_controller_close_widget(c)
		return nil
	})
	not_stable := platform.context_key_expr_not("config.editor.stablePeek")
	platform.register_keybinding_rule_forever({
		id = "closeReferenceSearch", weight = CONTRIB - 101, primary = key(.Escape), secondary = {key(.Escape, base.KEY_MOD_SHIFT)},
		when_ = platform.context_key_expr_and(platform.raw_context_key_expr(PEEK_CONTEXT_IN_PEEK_EDITOR), not_stable),
	})
	platform.register_keybinding_rule_forever({
		id = "closeReferenceSearch", weight = WORKBENCH + 50, primary = key(.Escape), secondary = {key(.Escape, base.KEY_MOD_SHIFT)},
		when_ = platform.context_key_expr_and(
			visible,
			not_stable,
			platform.context_key_expr_or(
				platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS),
				platform.context_key_expr_not(platform.INPUT_FOCUSED_CONTEXT_KEY),
			),
		),
	})

	on_leaf := platform.context_key_expr_and(
		visible,
		pui.list_focus_context(),
		platform.raw_context_key_to_negated(pui.TREE_ELEMENT_CAN_COLLAPSE_CONTEXT),
		platform.raw_context_key_to_negated(pui.TREE_ELEMENT_CAN_EXPAND_CONTEXT),
	)
	_ = platform.register_command_and_keybinding_rule({
		id = "revealReference", weight = WORKBENCH, when_ = on_leaf, primary = key(.Enter),
		mac = platform.Platform_Keys{primary = key(.Enter), secondary = {key(.Down_Arrow, base.KEY_MOD_CTRL_CMD)}},
		handler = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			reference := references_tree_last_focused_reference(services)
			if reference == nil do return nil
			if c := controller_of_outer_editor(services); c != nil do references_controller_reveal_reference(c, reference)
			return nil
		},
	})
	open_focused :: proc(services: ^platform.Services, side_by_side: bool) {
		reference := references_tree_last_focused_reference(services)
		if reference == nil do return
		c := controller_of_outer_editor(services)
		if c != nil do references_controller_open_reference(c, {reference.link.uri, one_reference_get_range(reference)}, side_by_side, true)
	}
	_ = platform.register_command_and_keybinding_rule({
		id = "openReferenceToSide", weight = CONTRIB, when_ = on_leaf, primary = key(.Enter, base.KEY_MOD_CTRL_CMD),
		mac = platform.Platform_Keys{primary = key(.Enter, base.KEY_MOD_WIN_CTRL)},
		handler = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			open_focused(services, true)
			return nil
		},
	})
	_ = platform.commands_registry_register_command("openReference", nil, proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
		open_focused(services, false)
		return nil
	})
}
