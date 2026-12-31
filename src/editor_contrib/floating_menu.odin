// Ported from vscode/src/vs/editor/contrib/floatingMenu/browser/{floatingMenu,floatingMenu.contribution}.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

FLOATING_EDITOR_TOOLBAR_ID :: "editor.contrib.floatingToolbar"

// The actions of the menu Editor_Content, in the lower right corner of the editor. Their commands get a ^base.Uri: the document.
Floating_Editor_Toolbar :: struct {
	editor:            ^eb.Code_Editor,
	widget:            ^eb.Overlay_Widget,
	is_shown:          bool,
	element:           ^dom.Element, // retained
	menu:              ^platform.Menu,
	tool_bar:          ^pui.Menu_Workbench_Tool_Bar, // nil without actions
	primary_action_id: string, // owned
	uri:               base.Uri, // of the document, owned
	disposables:       base.Disposable_Store,
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	t := p2_new(Floating_Editor_Toolbar)
	t.editor = editor
	t.element = dom.node_retain(ui.emmet(p2_doc(editor), "div.floating-menu-overlay-widget"))
	t.widget = p2_new(eb.Overlay_Widget)
	t.widget^ = {
		data                        = t,
		get_id                      = proc(data: rawptr) -> string {return FLOATING_EDITOR_TOOLBAR_ID},
		get_dom_node                = proc(data: rawptr) -> ^dom.Element {return (^Floating_Editor_Toolbar)(data).element},
		get_position                = proc(data: rawptr) -> Maybe(eb.Overlay_Widget_Position) {return eb.Overlay_Widget_Position{preference = .Bottom_Right_Corner}},
		get_min_content_width_in_px = proc(data: rawptr) -> f64 {return 0},
	}
	t.menu = platform.menu_service_create_menu(editor.services.menus, platform.MENU_EDITOR_CONTENT, editor.context_key_service)
	base.store_add(&t.disposables, platform.menu_subscribe(t.menu, t, proc(data: rawptr, _: platform.Menu_Change_Event) {update(cast(^Floating_Editor_Toolbar)data)}))
	p2_listen(&t.disposables, &editor.on_did_change_model, t, proc(data: rawptr, _: ec.Model_Changed_Event) {update_context(cast(^Floating_Editor_Toolbar)data)})
	update_context(t)
	update(t)
	return {data = t, dispose = proc(data: rawptr) {
		self := cast(^Floating_Editor_Toolbar)data
		base.store_destroy(&self.disposables)
		if self.is_shown do eb.code_editor_remove_overlay_widget(self.editor, self.widget)
		if self.tool_bar != nil do pui.menu_workbench_tool_bar_destroy(self.tool_bar)
		platform.menu_destroy(self.menu)
		dom.remove(self.element)
		p2_release_node(&self.element)
		p2_delete(self.primary_action_id)
		base.uri_destroy(self.uri, p2_heap())
		p2_free_later(self.widget)
		p2_free_later(self)
	}}
}

@(private = "file")
update_context :: proc(t: ^Floating_Editor_Toolbar) {
	model := eb.code_editor_get_model(t.editor)
	base.uri_destroy(t.uri, p2_heap())
	t.uri = base.uri_clone(model.uri, p2_heap()) if model != nil else {}
	if t.tool_bar != nil do ui.tool_bar_set_context(t.tool_bar.tool_bar, &t.uri if model != nil else nil)
}

@(private = "file")
update :: proc(t: ^Floating_Editor_Toolbar) {
	groups := platform.menu_get_actions(t.menu)
	lists := pui.get_action_bar_actions(groups, {is_primary = proc(_: rawptr, _: string) -> bool {return true}})
	count := 0
	first_id := ""
	for action in lists.primary do if action.id != base.SEPARATOR_ID {
		if count == 0 do first_id = action.id
		count += 1
	}
	p2_assign(&t.primary_action_id, first_id)
	pui.primary_and_secondary_actions_destroy(&lists)
	platform.menu_action_groups_destroy(groups)

	is_single_button := count == 1
	dom.toggle_class(t.element, "single-button", is_single_button)
	// Set height explicitly to ensure that the floating menu element is rendered in the lower right corner at the correct position.
	dom.style_set(t.element, .Height, "28px" if is_single_button else "26px")

	if t.tool_bar != nil do pui.menu_workbench_tool_bar_destroy(t.tool_bar)
	t.tool_bar = nil
	if count > 0 {
		t.tool_bar = pui.menu_workbench_tool_bar_create(t.element, platform.MENU_EDITOR_CONTENT, t.editor.services, {
			workbench                         = {
				hidden_item_strategy = .Ignore,
				menu_options         = platform.Menu_Action_Options{should_forward_args = true},
				context_keys         = t.editor.context_key_service,
			},
			primary_group                     = {is_primary = proc(_: rawptr, _: string) -> bool {return true}},
			use_separators_in_primary_actions = true,
			action_view_item_provider         = {t, create_view_item},
		})
		update_context(t)
	}
	if count > 0 && !t.is_shown do eb.code_editor_add_overlay_widget(t.editor, t.widget)
	else if count == 0 && t.is_shown do eb.code_editor_remove_overlay_widget(t.editor, t.widget)
	else if t.is_shown do eb.code_editor_layout_overlay_widget(t.editor, t.widget)
	t.is_shown = count > 0
}

// ---- items ----

@(private = "file")
Floating_View_Item :: struct {
	using entry:         pui.Menu_Entry_Action_View_Item, // first field
	owner:               ^Floating_Editor_Toolbar,
	render_menu_entry:   proc(item: ^ui.Base_Action_View_Item, container: ^dom.Element),
}

@(private = "file")
create_view_item :: proc(data: rawptr, action: ^base.Action, options: ui.Action_View_Item_Options) -> ^ui.Base_Action_View_Item {
	if platform.menu_item_action_of(action) == nil do return nil
	t := cast(^Floating_Editor_Toolbar)data
	item := p2_new(Floating_View_Item)
	pui.menu_entry_action_view_item_init(item, action, t.editor.services, {
		draggable                          = options.draggable,
		keybinding                         = options.keybinding,
		hover_delegate                     = options.hover_delegate,
		keybinding_not_rendered_with_label = true,
	}, t.editor.context_key_service)
	item.owner = t
	item.render_menu_entry = item.class.render
	item.class.render = proc(b: ^ui.Base_Action_View_Item, container: ^dom.Element) {
		self := cast(^Floating_View_Item)b
		self.render_menu_entry(b, container)
		// Highlight the primary action
		if self.element != nil && self.action.id == self.owner.primary_action_id do dom.add_class(self.element, "primary")
	}
	item.class.update_label = proc(b: ^ui.Base_Action_View_Item) {
		self := cast(^Floating_View_Item)b
		if self.label == nil || !(self.options.label.? or_else true) do return
		command := self.action
		if self.wants_alt_command && command.alt != nil do command = command.alt
		keys := p2_keybinding_label(self.services, self.action.id)
		dom.set_text_utf8(self.label, fmt.tprintf("%s (%s)", command.label, keys) if keys != "" else command.label)
	}
	item.class.destroy = proc(b: ^ui.Base_Action_View_Item) {
		pui.menu_entry_action_view_item_deinit(cast(^Floating_View_Item)b)
		p2_free_later(b)
	}
	return item
}

register_floating_menu :: proc() {
	eb.register_editor_contribution(FLOATING_EDITOR_TOOLBAR_ID, create, .After_First_Render)
}
