// Ported from vscode/src/vs/base/browser/contextmenu.ts (MIT)
package base_ui

import "hc:base"
import "hc:dom"

Context_Menu_Event :: struct {
	shift_key, ctrl_key, alt_key, meta_key: bool,
}

// Where a menu opens: next to an element, at a mouse event, or at a place in the window.
Context_Menu_Anchor :: union {
	^dom.Element,
	Standard_Mouse_Event,
	base.Anchor,
}

Checked_Actions_Representation :: enum u8 {
	Checkbox,
	Radio,
}

// `true` selects the first enabled action. A number is an index in get_actions, counting separators and each submenu as one item.
Auto_Select_Item :: union #no_nil {
	bool,
	int,
}

// IContextMenuDelegate. Procedures get `data` first; all but get_anchor and get_actions are optional.
Context_Menu_Delegate :: struct {
	data:                               rawptr,
	get_anchor:                         proc(data: rawptr) -> Context_Menu_Anchor,
	get_actions:                        proc(data: rawptr) -> []^base.Action, // borrowed until on_hide
	get_checked_actions_representation: proc(data: rawptr, action: ^base.Action) -> Checked_Actions_Representation,
	get_action_view_item:               proc(data: rawptr, action: ^base.Action, options: ^Action_View_Item_Options) -> ^Base_Action_View_Item,
	get_actions_context:                proc(data: rawptr, event: Maybe(Context_Menu_Event)) -> rawptr,
	get_key_binding:                    proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding,
	get_menu_class_name:                proc(data: rawptr) -> string,
	on_show:                            proc(data: rawptr), // only if the menu is shown, not when it has no actions
	on_hide:                            proc(data: rawptr, did_cancel: bool),
	action_runner:                      ^base.Action_Runner,
	auto_select_item:                   Auto_Select_Item,
	anchor_alignment:                   base.Anchor_Alignment,
	anchor_axis_alignment:              base.Anchor_Axis_Alignment,
	dom_for_shadow_root:                ^dom.Element,
	use_window_container_for_shadow_root: bool, // mount the shadow root in the window container instead
	layer:                              Maybe(int), // higher layers are above lower ones
	close_animation:                    Maybe(Context_View_Close_Animation), // borrowed while the menu is shown
	host_as_popover:                    Host_As_Popover,
}

Context_Menu_Provider :: struct {
	data:              rawptr,
	show_context_menu: proc(data: rawptr, delegate: Context_Menu_Delegate),
}

// Normalizes the initial selection: an index out of range becomes false.
get_context_menu_auto_select_item :: proc(delegate: ^Context_Menu_Delegate, actions: []^base.Action) -> Auto_Select_Item {
	switch v in delegate.auto_select_item {
	case int: return v if v >= 0 && v < len(actions) else false
	case bool: return v
	}
	return false
}
