// Ported from vscode/src/vs/editor/contrib/hover/browser/{contentHoverStatusBar,hoverCopyButton}.ts and SimpleButton of
// find/browser/findWidget.ts (MIT)
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import "hc:platform"

// The row of actions at the bottom of a content hover.
Editor_Hover_Status_Bar :: struct {
	services:        ^platform.Services,
	hover_element:   ^dom.Element, // retained
	actions_element: ^dom.Element,
	actions:         [dynamic]^ui.Hover_Action,
	hovers:          [dynamic]ui.Managed_Hover,
	has_content:     bool,
}

@(private)
editor_hover_status_bar_create :: proc(services: ^platform.Services, doc: ^dom.Document) -> ^Editor_Hover_Status_Bar {
	b := p2_new(Editor_Hover_Status_Bar)
	b.services = services
	b.actions.allocator, b.hovers.allocator = p2_heap(), p2_heap()
	b.hover_element = dom.node_retain(ui.emmet(doc, ".hover-row.status-bar"))
	p2_set_tab_index(b.hover_element, "0")
	b.actions_element = ui.append_emmet(b.hover_element, ".actions")
	return b
}

@(private)
editor_hover_status_bar_destroy :: proc(b: ^Editor_Hover_Status_Bar) {
	for &hover in b.hovers do ui.managed_hover_dispose(&hover)
	for action in b.actions do ui.hover_action_destroy(action)
	delete(b.hovers)
	delete(b.actions)
	p2_release_node(&b.hover_element)
	p2_free_later(b)
}

// The strings are copied, options.data stays with the caller. The action belongs to the bar; see ui.hover_action_set_enabled.
editor_hover_status_bar_add_action :: proc(b: ^Editor_Hover_Status_Bar, options: ui.Hover_Action_Options) -> ^ui.Hover_Action {
	b.has_content = true
	action := ui.hover_action_render(b.actions_element, options, p2_keybinding_label(b.services, options.command_id))
	append(&b.actions, action)
	append(&b.hovers, p2_managed_hover(b.services, action.action_container, action.action_rendered_label))
	return action
}

editor_hover_status_bar_append :: proc(b: ^Editor_Hover_Status_Bar, element: ^dom.Element) -> ^dom.Element {
	dom.append_child(b.actions_element, element)
	b.has_content = true
	return element
}

// ---- the copy button ----

@(private)
Hover_Copy_Button :: struct {
	services:    ^platform.Services,
	data:        rawptr,
	get_content: proc(data: rawptr) -> string, // in the temporary allocator
	dom_node:    ^dom.Element, // retained
	hover:       ui.Managed_Hover,
	store:       base.Disposable_Store,
}

@(private)
hover_copy_button_create :: proc(services: ^platform.Services, container: ^dom.Element, data: rawptr, get_content: proc(data: rawptr) -> string) -> ^Hover_Copy_Button {
	b := p2_new(Hover_Copy_Button)
	b.services, b.data, b.get_content = services, data, get_content
	dom.add_class(container, "hover-row-with-copy")

	b.dom_node = dom.node_retain(ui.emmet(container.doc, ".button.hover-copy-button"))
	dom.add_class(b.dom_node, "codicon", "codicon-copy")
	p2_set_tab_index(b.dom_node, "0")
	dom.set_attribute(b.dom_node, "role", "button")
	dom.set_attribute(b.dom_node, "aria-label", "Copy")
	b.hover = p2_managed_hover(services, b.dom_node, "Copy")
	p2_dom_listen(&b.store, b.dom_node, .Click, b, proc(data: rawptr, e: ^dom.Event) {
		copy_content(cast(^Hover_Copy_Button)data)
		dom.prevent_default(e)
	})
	p2_dom_listen(&b.store, b.dom_node, .Key_Down, b, proc(data: rawptr, e: ^dom.Event) {
		event := ui.standard_keyboard_event(e)
		if !ui.standard_keyboard_event_equals(&event, u32(base.Key_Code.Space)) && !ui.standard_keyboard_event_equals(&event, u32(base.Key_Code.Enter)) do return
		copy_content(cast(^Hover_Copy_Button)data)
		dom.prevent_default(e)
	})
	dom.append_child(container, b.dom_node)
	return b
}

@(private)
hover_copy_button_destroy :: proc(b: ^Hover_Copy_Button) {
	ui.managed_hover_dispose(&b.hover)
	base.store_destroy(&b.store)
	p2_release_node(&b.dom_node)
	p2_free_later(b)
}

@(private = "file")
copy_content :: proc(b: ^Hover_Copy_Button) {
	content := b.get_content(b.data)
	if content == "" do return
	platform.clipboard_service_write_text(b.services.clipboard, p2_utf16(content))
	ui.aria_status("Copied to clipboard")
}
