// Ported from vscode/src/vs/editor/contrib/unicodeHighlighter/browser/bannerController.ts (MIT)
package editor_contrib

import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import "hc:platform"
import pui "hc:platform_ui"

@(private = "file")
BANNER_ELEMENT_HEIGHT :: 26

// Everything is copied.
Banner_Item :: struct {
	id:         string,
	icon:       Maybe(base.Theme_Icon),
	message:    union {
		string,
		base.Markdown_String,
	},
	actions:    []pui.Link_Descriptor,
	aria_label: string,
	data:       rawptr,
	on_close:   proc(data: rawptr), // the user closed the banner; optional
}

// A line above the text of an editor.
Banner_Controller :: struct {
	editor:     ^eb.Code_Editor,
	element:    ^dom.Element, // retained
	links:      [dynamic]^pui.Link,
	message:    ^pui.Rendered_Markdown,
	action_bar: ^ui.Action_Bar,
	close:      ^base.Action,
	data:       rawptr,
	on_close:   proc(data: rawptr),
}

banner_controller_create :: proc(editor: ^eb.Code_Editor) -> ^Banner_Controller {
	c := p2_new(Banner_Controller)
	c.editor = editor
	c.links.allocator = p2_heap()
	c.element = dom.node_retain(ui.emmet(p2_doc(editor), "div.editor-banner"))
	p2_set_tab_index(c.element, "0")
	return c
}

banner_controller_destroy :: proc(c: ^Banner_Controller) {
	if c == nil do return
	// The editor goes away as well, so its layout can stay.
	if c.editor.banner_dom_node == c.element do c.editor.banner_dom_node = nil
	clear_banner(c)
	dom.remove(c.element)
	p2_release_node(&c.element)
	delete(c.links)
	p2_free_later(c)
}

@(private = "file")
clear_banner :: proc(c: ^Banner_Controller) {
	for link in c.links do pui.link_destroy(link)
	clear(&c.links)
	if c.action_bar != nil do ui.action_bar_destroy(c.action_bar)
	c.action_bar = nil
	if c.close != nil {
		// It may be running
		c.close.data = nil
		base.set_timeout(0, c.close, proc(data: rawptr) {base.action_destroy(cast(^base.Action)data)})
	}
	c.close = nil
	if c.message != nil do pui.rendered_markdown_destroy(c.message)
	c.message = nil
	c.data, c.on_close = nil, nil
	dom.replace_children(c.element)
}

banner_controller_hide :: proc(c: ^Banner_Controller) {
	if c.editor.banner_dom_node == c.element do eb.code_editor_set_banner(c.editor, nil, 0)
	clear_banner(c)
}

banner_controller_show :: proc(c: ^Banner_Controller, item: Banner_Item) {
	clear_banner(c)
	services := c.editor.services

	// Banner aria label
	aria_label := item.aria_label
	if text, ok := item.message.(string); ok && aria_label == "" do aria_label = text
	if aria_label != "" do dom.set_attribute(c.element, "aria-label", aria_label)

	// Icon
	icon_container := ui.append_emmet(c.element, "div.icon-container", {"aria-hidden", "true"})
	if icon, ok := item.icon.?; ok {
		ui.append_emmet(icon_container, strings.concatenate({"div", base.theme_icon_as_css_selector(icon, context.temp_allocator)}, context.temp_allocator))
	}

	// Message
	message_container := ui.append_emmet(c.element, "div.message-container", {"aria-hidden", "true"})
	switch message in item.message {
	case string: dom.set_text_utf8(ui.append_emmet(message_container, "span"), message)
	case base.Markdown_String:
		c.message = pui.render_markdown(services, p2_doc(c.editor), message)
		dom.append_child(message_container, c.message.view.element)
	}

	// Message actions
	actions_container := ui.append_emmet(c.element, "div.message-actions-container")
	for action in item.actions {
		descriptor := action
		descriptor.tab_index = -1
		append(&c.links, pui.link_create(services, actions_container, descriptor))
	}

	// Action
	c.data, c.on_close = item.data, item.on_close
	c.action_bar = ui.action_bar_create(ui.append_emmet(c.element, "div.action-container"))
	c.close = base.action_create("banner.close", "Close Banner", base.theme_icon_as_class_name(platform.WIDGET_CLOSE, context.temp_allocator), data = c, callback = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		c := cast(^Banner_Controller)data
		if c == nil do return p2_done()
		on_close, on_close_data := c.on_close, c.data
		banner_controller_hide(c)
		if on_close != nil do on_close(on_close_data)
		return p2_done()
	})
	ui.action_bar_push(c.action_bar, {c.close}, {icon = true, label = false})
	ui.action_bar_set_focusable(c.action_bar, false)

	eb.code_editor_set_banner(c.editor, c.element, BANNER_ELEMENT_HEIGHT)
}
