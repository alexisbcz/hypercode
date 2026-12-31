// Ported from vscode/src/vs/editor/contrib/hover/browser/{hoverUtils,hoverActionIds}.ts (MIT)
package editor_contrib

import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

SHOW_OR_FOCUS_HOVER_ACTION_ID :: "editor.action.showHover"
SHOW_DEFINITION_PREVIEW_HOVER_ACTION_ID :: "editor.action.showDefinitionPreviewHover"
HIDE_HOVER_ACTION_ID :: "editor.action.hideHover"
SCROLL_UP_HOVER_ACTION_ID :: "editor.action.scrollUpHover"
SCROLL_DOWN_HOVER_ACTION_ID :: "editor.action.scrollDownHover"
SCROLL_LEFT_HOVER_ACTION_ID :: "editor.action.scrollLeftHover"
SCROLL_RIGHT_HOVER_ACTION_ID :: "editor.action.scrollRightHover"
PAGE_UP_HOVER_ACTION_ID :: "editor.action.pageUpHover"
PAGE_DOWN_HOVER_ACTION_ID :: "editor.action.pageDownHover"
GO_TO_TOP_HOVER_ACTION_ID :: "editor.action.goToTopHover"
GO_TO_BOTTOM_HOVER_ACTION_ID :: "editor.action.goToBottomHover"
INCREASE_HOVER_VERBOSITY_ACTION_ID :: "editor.action.increaseHoverVerbosityLevel"
INCREASE_HOVER_VERBOSITY_ACCESSIBLE_ACTION_ID :: "editor.action.increaseHoverVerbosityLevelFromAccessibleView"
INCREASE_HOVER_VERBOSITY_ACTION_LABEL :: "Increase Hover Verbosity Level"
DECREASE_HOVER_VERBOSITY_ACTION_ID :: "editor.action.decreaseHoverVerbosityLevel"
DECREASE_HOVER_VERBOSITY_ACCESSIBLE_ACTION_ID :: "editor.action.decreaseHoverVerbosityLevelFromAccessibleView"
DECREASE_HOVER_VERBOSITY_ACTION_LABEL :: "Decrease Hover Verbosity Level"
HIDE_LONG_LINE_WARNING_HOVER_ACTION_ID :: "editor.action.hideLongLineWarningHover"

// With a margin of 3 pixels inside of the element.
is_mouse_position_within_element :: proc(element: ^dom.Element, posx, posy: f64) -> bool {
	PADDING :: 3
	r := ui.get_dom_node_page_position(element)
	return posx >= r.left + PADDING && posx <= r.left + r.width - PADDING && posy >= r.top + PADDING && posy <= r.top + r.height - PADDING
}

// Whether a hover shows for a mouse event, depending on the setting and the modifiers that are pressed.
should_show_hover :: proc(enabled: ec.Hover_Enabled, multi_cursor_modifier: ec.Multi_Cursor_Modifier, event: ^ui.Standard_Mouse_Event) -> bool {
	switch enabled {
	case .On: return true
	case .Off: return false
	case .On_Keyboard_Modifier:
	}
	return is_trigger_modifier_pressed(multi_cursor_modifier, event.ctrl_key, event.meta_key, event.alt_key)
}

// The modifier that is not the one for multiple cursors.
is_trigger_modifier_pressed :: proc(multi_cursor_modifier: ec.Multi_Cursor_Modifier, ctrl_key, meta_key, alt_key: bool) -> bool {
	return ctrl_key || meta_key if multi_cursor_modifier == .Alt_Key else alt_key
}
