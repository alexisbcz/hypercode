// Ported from vscode/src/vs/platform/opener/browser/link.ts (MIT)
package platform_ui

import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// Strings are copied; an element passes to the link.
Link_Descriptor :: struct {
	label:     union {
		string,
		^dom.Element,
	},
	href:      string,
	title:     string,
	tab_index: Maybe(int),
}

Link_Options :: struct {
	data:           rawptr,
	opener:         proc(data: rawptr, href: string), // default: the opener service
	hover_delegate: ^base_ui.Hover_Delegate,
}

Link :: struct {
	el:             ^dom.Element, // retained
	services:       ^platform.Services,
	options:        Link_Options,
	href:           string, // owned
	hover:          base_ui.Managed_Hover,
	hover_delegate: ^base_ui.Hover_Delegate,
	enabled:        bool,
	store:          base.Disposable_Store,
}

// Free with link_destroy.
link_create :: proc(services: ^platform.Services, container: ^dom.Element, link: Link_Descriptor, options := Link_Options{}) -> ^Link {
	l := make_new(Link)
	l.services, l.options = services, options
	l.store.items.allocator = heap()
	l.el = dom.node_retain(base_ui.append_emmet(container, "a.monaco-link"))
	set_tab_index(l.el, link.tab_index.? or_else 0)
	l.hover_delegate = options.hover_delegate if options.hover_delegate != nil else base_ui.get_default_hover_delegate(.Mouse)
	dom.set_attribute(l.el, "role", "button")
	link_set_enabled(l, true)
	link_set(l, link)

	base.store_add(&l.store, dom.add_listener(l.el, .Click, l, proc(data: rawptr, e: ^dom.Event) {link_open((^Link)(data), e)}))
	base.store_add(&l.store, dom.add_listener(l.el, .Key_Down, l, proc(data: rawptr, e: ^dom.Event) {
		k := base_ui.standard_keyboard_event(e)
		if k.key_code == .Enter || k.key_code == .Space do link_open((^Link)(data), e)
	}))
	return l
}

link_destroy :: proc(l: ^Link) {
	if l == nil do return
	base.store_destroy(&l.store)
	base_ui.managed_hover_dispose(&l.hover)
	release_node(&l.el)
	drop(l.href)
	l.href = ""
	free_later(l)
}

link_set :: proc(l: ^Link, link: Link_Descriptor) {
	switch label in link.label {
	case string: dom.set_text_utf8(l.el, label)
	case ^dom.Element: dom.replace_children(l.el, label)
	}
	dom.set_attribute(l.el, "href", link.href)
	if index, ok := link.tab_index.?; ok do set_tab_index(l.el, index)
	if l.hover.data != nil do base_ui.managed_hover_update(l.hover, link.title if link.title != "" else nil)
	else if link.title != "" {
		if hovers := platform.services_get(l.services, Hover_Service); hovers != nil {
			l.hover = hover_service_setup_managed_hover(hovers, l.hover_delegate, l.el, link.title)
		}
	}
	assign(&l.href, link.href)
}

link_set_enabled :: proc(l: ^Link, enabled: bool) {
	dom.set_attribute(l.el, "aria-disabled", "false" if enabled else "true")
	set_tab_index(l.el, 0 if enabled else -1)
	dom.style_set(l.el, .Pointer_Events, "auto" if enabled else "none")
	dom.style_set(l.el, .Opacity, "1" if enabled else "0.4")
	dom.style_set(l.el, .Cursor, "pointer" if enabled else "default")
	l.enabled = enabled
}

@(private = "file")
link_open :: proc(l: ^Link, e: ^dom.Event) {
	if !l.enabled do return
	base_ui.event_helper_stop(e, true)
	if l.options.opener != nil do l.options.opener(l.options.data, l.href)
	else do base.promise_release(platform.opener_service_open(l.services.opener, l.href, {allow_commands = true}))
}
