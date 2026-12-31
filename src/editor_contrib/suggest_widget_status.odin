// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggestWidgetStatus.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import "hc:platform"
import pui "hc:platform_ui"

// The bar below the list with the entries of a menu.
Suggest_Widget_Status :: struct {
	element:                  ^dom.Element, // in the container
	left_actions:             ^ui.Action_Bar,
	right_actions:            ^ui.Action_Bar,
	services:                 ^platform.Services,
	context_keys:             ^platform.Context_Key_Service,
	menu_id:                  platform.Menu_Id,
	show_icons_no_keybindings: bool,
	menu:                     ^platform.Menu, // nil while hidden
	menu_listener:            base.Disposable,
	groups:                   []platform.Menu_Action_Group, // what the bars show
}

// `show_icons_no_keybindings`: icons instead of text where possible, and no keybindings at all.
suggest_widget_status_create :: proc(
	container: ^dom.Element,
	menu_id: platform.Menu_Id,
	services: ^platform.Services,
	context_keys: ^platform.Context_Key_Service,
	show_icons_no_keybindings := false,
) -> ^Suggest_Widget_Status {
	s := new(Suggest_Widget_Status, runtime.heap_allocator())
	s.services, s.context_keys, s.menu_id = services, context_keys, menu_id
	s.show_icons_no_keybindings = show_icons_no_keybindings
	s.element = dom.node_retain(ui.append_emmet(container, ".suggest-status-bar"))

	provider := ui.Action_View_Item_Provider{s, proc(data: rawptr, action: ^base.Action, _: ui.Action_View_Item_Options) -> ^ui.Base_Action_View_Item {
		s := cast(^Suggest_Widget_Status)data
		if platform.menu_item_action_of(action) == nil do return nil
		if s.show_icons_no_keybindings do return cast(^ui.Base_Action_View_Item)pui.menu_entry_action_view_item_create(action, s.services, context_keys = s.context_keys)
		return cast(^ui.Base_Action_View_Item)pui.text_only_menu_entry_action_view_item_create(action, s.services, context_keys = s.context_keys)
	}}
	s.left_actions = ui.action_bar_create(s.element, {action_view_item_provider = provider})
	s.right_actions = ui.action_bar_create(s.element, {action_view_item_provider = provider})
	dom.add_class(s.left_actions.dom_node, "left")
	dom.add_class(s.right_actions.dom_node, "right")
	return s
}

suggest_widget_status_destroy :: proc(s: ^Suggest_Widget_Status) {
	suggest_widget_status_hide(s)
	ui.action_bar_destroy(s.left_actions)
	ui.action_bar_destroy(s.right_actions)
	platform.menu_action_groups_destroy(s.groups)
	if s.element.parent != nil do dom.remove(s.element)
	dom.node_release(s.element)
	free(s, runtime.heap_allocator())
}

@(private = "file")
render_menu :: proc(s: ^Suggest_Widget_Status) {
	groups := platform.menu_get_actions(s.menu)
	ui.action_bar_clear(s.left_actions)
	ui.action_bar_clear(s.right_actions)
	for group in groups do ui.action_bar_push(s.left_actions if group.id == "left" else s.right_actions, group.actions)
	platform.menu_action_groups_destroy(s.groups)
	s.groups = groups
}

// The entries appear with the first change of the context keys that they depend on.
suggest_widget_status_show :: proc(s: ^Suggest_Widget_Status) {
	if s.menu != nil do return
	s.menu = platform.menu_service_create_menu(s.services.menus, s.menu_id, s.context_keys)
	s.menu_listener = platform.menu_subscribe(s.menu, s, proc(data: rawptr, _: platform.Menu_Change_Event) {
		render_menu(cast(^Suggest_Widget_Status)data)
	})
}

suggest_widget_status_hide :: proc(s: ^Suggest_Widget_Status) {
	if s.menu == nil do return
	base.dispose(&s.menu_listener)
	platform.menu_destroy(s.menu)
	s.menu = nil
}
