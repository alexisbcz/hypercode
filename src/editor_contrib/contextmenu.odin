// Ported from vscode/src/vs/editor/contrib/contextmenu/browser/contextmenu.ts (MIT)
//
// The context menu service makes the actions from the menu id, and shows them with the menu of the operating system or its own.
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

CONTEXT_MENU_CONTROLLER_ID :: "editor.contrib.contextmenu"

Context_Menu_Controller :: struct {
	editor:       ^eb.Code_Editor,
	shown:        [dynamic]^Menu_On_Screen, // usually none or one
	is_disposing: bool,
	store:        base.Disposable_Store,
}

// Lives until the action that was picked has run.
@(private = "file")
Menu_On_Screen :: struct {
	controller:       ^Context_Menu_Controller, // nil once it is gone
	anchor:           ui.Context_Menu_Anchor,
	is_of_scrollbar:  bool,
	resource:         base.Uri, // owned; the argument of the commands
	args:             [1]any,
	actions:          [dynamic]^base.Action, // owned: those of the scrollbar's menu, submenus last
	top_level:        [dynamic]^base.Action,
	changes:          [dynamic]^Setting_Change,
}

@(private = "file")
Setting_Change :: struct {
	services: ^platform.Services,
	key:      string, // static, as a string value
	value:    base.Js_Value,
}

context_menu_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Context_Menu_Controller {
	return cast(^Context_Menu_Controller)eb.code_editor_get_contribution(editor, CONTEXT_MENU_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Context_Menu_Controller, editing_heap())
	c.editor = editor
	c.shown.allocator = editing_heap()
	c.store.items.allocator = editing_heap()
	base.store_add(&c.store, base.subscribe(&editor.on_context_menu, c, on_context_menu))
	base.store_add(&c.store, base.subscribe(&editor.on_mouse_wheel, c, proc(data: rawptr, _: ^ui.Standard_Wheel_Event) {
		c := cast(^Context_Menu_Controller)data
		if len(c.shown) > 0 do hide_context_view(c)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_key_down, c, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		c := cast(^Context_Menu_Controller)data
		if !eb.code_editor_get_options(c.editor).contextmenu || e.key_code != .Context_Menu do return
		dom.prevent_default(e.browser_event)
		dom.stop_propagation(e.browser_event)
		context_menu_controller_show_context_menu(c)
	}))
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Context_Menu_Controller)data
		base.store_destroy(&c.store)
		c.is_disposing = true
		if len(c.shown) > 0 do hide_context_view(c)
		for m in c.shown do m.controller = nil
		delete(c.shown)
		free(c, editing_heap())
	}}
}

@(private = "file")
hide_context_view :: proc(c: ^Context_Menu_Controller) {
	if views := platform.services_get(c.editor.services, pui.Context_View_Service); views != nil do pui.context_view_service_hide(views)
}

@(private = "file")
on_context_menu :: proc(data: rawptr, e: eb.Editor_Mouse_Event) {
	c := cast(^Context_Menu_Controller)data
	editor := c.editor
	if !editing_has_model(editor) do return
	position, has_position := e.target.position.?
	if !eb.code_editor_get_options(editor).contextmenu {
		eb.code_editor_focus(editor)
		// Ensure the cursor is at the position of the mouse click
		selection, ok := eb.code_editor_get_selection(editor).?
		if has_position && ok && !ec.range_contains_position(selection.range, position) do eb.code_editor_set_position(editor, position)
		return // Context menu is turned off through configuration
	}
	// allow native menu on widgets to support right click on input field for example in find
	if e.target.type == .Overlay_Widget do return
	if detail, is_text := e.target.detail.(eb.Mouse_Target_Content_Text_Data); is_text && e.target.type == .Content_Text && detail.injected_text != nil {
		// Injected text isn't part of the document, so the editor menu doesn't apply.
		// Inlay hints with a location show their own menu (see InlayHintsController).
		dom.prevent_default(e.event.browser_event)
		return
	}
	dom.prevent_default(e.event.browser_event)
	dom.stop_propagation(e.event.browser_event)
	if e.target.type == .Scrollbar {
		show_scrollbar_context_menu(c, e.event^)
		return
	}
	// only support mouse click into text or native context menu key for now
	if e.target.type != .Content_Text && e.target.type != .Content_Empty && e.target.type != .Textarea do return

	// Ensure the editor gets focus if it hasn't, so the right events are being sent to other contributions
	eb.code_editor_focus(editor)
	// Ensure the cursor is at the position of the mouse click
	if has_position {
		has_selection_at_position := false
		for selection in eb.code_editor_get_selections(editor, context.temp_allocator) {
			has_selection_at_position ||= ec.range_contains_position(selection.range, position)
		}
		if !has_selection_at_position do eb.code_editor_set_position(editor, position)
	}
	// Unless the user triggered the context menu through Shift+F10, use the mouse position as menu position
	if e.target.type == .Textarea do context_menu_controller_show_context_menu(c)
	else do context_menu_controller_show_context_menu(c, e.event^)
}

// Without a mouse event the menu opens below the cursor.
context_menu_controller_show_context_menu :: proc(c: ^Context_Menu_Controller, mouse: Maybe(ui.Standard_Mouse_Event) = nil) {
	editor := c.editor
	// Context menu may be turned off through configuration
	if !eb.code_editor_get_options(editor).contextmenu || !editing_has_model(editor) do return
	menus := platform.services_get(editor.services, pui.Context_Menu_Service)
	if menus == nil do return

	anchor: ui.Context_Menu_Anchor
	if event, ok := mouse.?; ok {
		anchor = event
	} else {
		// Ensure selection is visible
		position := eb.code_editor_get_position(editor).? or_else ec.Position{1, 1}
		eb.code_editor_reveal_position(editor, position, .Immediate)
		eb.code_editor_render(editor)
		cursor := eb.code_editor_get_scrolled_visible_position(editor, position).? or_else {}
		// Translate to absolute editor position
		page := ui.get_dom_node_page_position(eb.code_editor_get_dom_node(editor))
		anchor = base.Anchor{x = page.left + cursor.left, y = page.top + cursor.top + cursor.height}
	}
	m := menu_begin(c, anchor)
	m.resource = base.uri_clone(eb.code_editor_get_model(editor).uri, editing_heap())
	m.args = {m.resource}
	pui.context_menu_service_show(menus, {
		delegate = {data = m, get_anchor = get_anchor, on_show = on_show, on_hide = on_hide},
		menu_id = editor.context_menu_id,
		menu_options = {args = m.args[:]},
		context_keys = editor.context_key_service,
	})
	menu_end(m)
}

// ---------------------------------------------------------------------------------------------------------------------
// Lifetime: menu_begin, on_show and on_hide by the service, unless the menu is empty, menu_end.

@(private = "file")
menu_begin :: proc(c: ^Context_Menu_Controller, anchor: ui.Context_Menu_Anchor) -> ^Menu_On_Screen {
	m := new(Menu_On_Screen, editing_heap())
	m.controller, m.anchor = c, anchor
	m.actions.allocator = editing_heap()
	m.top_level.allocator = editing_heap()
	m.changes.allocator = editing_heap()
	return m
}

@(private = "file")
get_anchor :: proc(data: rawptr) -> ui.Context_Menu_Anchor {return (cast(^Menu_On_Screen)data).anchor}

@(private = "file")
on_show :: proc(data: rawptr) {
	m := cast(^Menu_On_Screen)data
	if m.controller != nil do append(&m.controller.shown, m)
}

@(private = "file")
on_hide :: proc(data: rawptr, _: bool) {
	m := cast(^Menu_On_Screen)data
	c := m.controller
	if c == nil do return
	for other, i in c.shown do if other == m {
		unordered_remove(&c.shown, i)
		break
	}
	m.controller = nil
	if m.is_of_scrollbar && !c.is_disposing do eb.code_editor_focus(c.editor)
	free_menu_later(m)
}

// The service did not show an empty menu.
@(private = "file")
menu_end :: proc(m: ^Menu_On_Screen) {
	// A native menu may be gone already, and with it the controller.
	if m.controller == nil do return
	for other in m.controller.shown do if other == m do return
	m.controller = nil
	free_menu_later(m)
}

// The picked action runs after on_hide, and the service frees its own actions in its next turn.
@(private = "file")
free_menu_later :: proc(m: ^Menu_On_Screen) {
	base.set_timeout(0, m, proc(data: rawptr) {
		base.set_timeout(0, data, proc(data: rawptr) {
			m := cast(^Menu_On_Screen)data
			for action in m.actions do base.action_destroy(action)
			for change in m.changes do free(change, editing_heap())
			delete(m.actions)
			delete(m.top_level)
			delete(m.changes)
			base.uri_destroy(m.resource, editing_heap())
			free(m, editing_heap())
		})
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// The minimap settings

@(private = "file")
Choice :: struct {
	label, value: string,
	is_checked:   bool,
}

@(private = "file")
show_scrollbar_context_menu :: proc(c: ^Context_Menu_Controller, mouse: ui.Standard_Mouse_Event) {
	editor := c.editor
	menus := platform.services_get(editor.services, pui.Context_Menu_Service)
	if !editing_has_model(editor) || menus == nil do return
	minimap := eb.code_editor_get_options(editor).minimap
	m := menu_begin(c, mouse)
	m.is_of_scrollbar = true

	add :: proc(m: ^Menu_On_Screen, list: ^[dynamic]^base.Action, label: string, enabled: bool, checked: Maybe(bool), key: string, value: base.Js_Value) {
		change := new(Setting_Change, editing_heap())
		change^ = {m.controller.editor.services, key, value}
		append(&m.changes, change)
		action := base.action_create(key, label, enabled = enabled, data = change, callback = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			change := cast(^Setting_Change)data
			return platform.configuration_service_update_value(change.services.configuration, change.key, change.value)
		})
		action.checked = checked
		append(&m.actions, action)
		append(list, action)
	}
	add_choices :: proc(m: ^Menu_On_Screen, label: string, enabled: bool, key: string, choices: []Choice) {
		if !enabled {
			action := base.action_create(key, label, enabled = false)
			append(&m.actions, action)
			append(&m.top_level, action)
			return
		}
		below := make([dynamic]^base.Action, context.temp_allocator)
		for choice in choices do add(m, &below, choice.label, true, choice.is_checked, key, choice.value)
		submenu := base.submenu_action_create(key, label, below[:])
		append(&m.actions, submenu)
		append(&m.top_level, submenu)
	}

	add(m, &m.top_level, "Minimap", true, minimap.enabled, "editor.minimap.enabled", !minimap.enabled)
	separator := base.separator_create()
	append(&m.actions, separator)
	append(&m.top_level, separator)
	add(m, &m.top_level, "Render Characters", minimap.enabled, minimap.render_characters, "editor.minimap.renderCharacters", !minimap.render_characters)
	add_choices(m, "Vertical size", minimap.enabled, "editor.minimap.size", {
		{"Proportional", "proportional", minimap.size == .Proportional},
		{"Fill", "fill", minimap.size == .Fill},
		{"Fit", "fit", minimap.size == .Fit},
	})
	add_choices(m, "Slider", minimap.enabled, "editor.minimap.showSlider", {
		{"Mouse Over", "mouseover", minimap.show_slider == .Mouseover},
		{"Always", "always", minimap.show_slider == .Always},
	})
	add_choices(m, "Side", minimap.enabled, "editor.minimap.side", {
		{"Right", "right", minimap.side == .Right},
		{"Left", "left", minimap.side == .Left},
	})

	pui.context_menu_service_show(menus, {delegate = {
		data        = m,
		get_anchor  = get_anchor,
		get_actions = proc(data: rawptr) -> []^base.Action {return (cast(^Menu_On_Screen)data).top_level[:]},
		on_show     = on_show,
		on_hide     = on_hide,
	}})
	menu_end(m)
}

register_contextmenu :: proc() {
	eb.register_editor_contribution(CONTEXT_MENU_CONTROLLER_ID, create, .Before_First_Interaction)
	eb.register_editor_action({
		id      = "editor.action.showContextMenu",
		label   = "Show Editor Context Menu",
		kb_opts = {{kb_expr = editing_text_input_focus(), primary = editing_key({.Shift}, .F10), weight = EDITING_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := context_menu_controller_get(editor); c != nil do context_menu_controller_show_context_menu(c)
		return nil
	})
}
