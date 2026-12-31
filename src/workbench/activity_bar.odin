// The bar at the edge of the window: one icon per container of the primary side bar, and the gear.
package workbench

import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

@(private)
Activity_Bar :: struct {
	w:       ^Workbench,
	element: ^dom.Element, // .part.activitybar, retained
	content: ^dom.Element,
	manage:  ^dom.Element,
	hover:   base_ui.Managed_Hover,
	store:   base.Disposable_Store,
}

@(private)
activity_bar_create :: proc(w: ^Workbench) -> ^Activity_Bar {
	b := sh_new(Activity_Bar)
	w.activity_bar = b
	b.w = w
	b.element = sh_element(w.doc, "part activitybar")
	dom.set_attribute(b.element, "role", "none")
	b.content = sh_append(b.element, "content")
	w.views.activity_bar = composite_bar_create(w, b.content, .Side_Bar, true, true)
	global := sh_append(b.content, "global-activity")
	bar := sh_append(global, "monaco-action-bar vertical")
	b.manage = sh_append(sh_append(bar, "actions-container", "ul"), "action-item icon", "li")
	dom.set_attribute(b.manage, "tabindex", "0")
	dom.set_attribute(b.manage, "role", "button")
	dom.set_attribute(b.manage, "aria-haspopup", "true")
	dom.set_attribute(b.manage, "aria-label", "Manage")
	label := sh_append(b.manage, "action-label", "a")
	dom.add_class(label, base.theme_icon_as_class_name(base.CODICON_SETTINGS_GEAR, context.temp_allocator))
	hover := base_ui.get_base_layer_hover_delegate()
	b.hover = hover.setup_managed_hover(hover.data, base_ui.get_default_hover_delegate(.Element), b.manage, "Manage", {})
	show :: proc(data: rawptr) {
		b := (^Activity_Bar)(data)
		popup_menu_show(b.w, {menu = platform.MENU_GLOBAL_ACTIVITY, anchor = b.manage})
	}
	sh_listen(&b.store, b.manage, .Click, b, proc(data: rawptr, _: ^dom.Event) {show(data)})
	sh_listen(&b.store, b.manage, .Key_Down, b, proc(data: rawptr, e: ^dom.Event) {
		b := (^Activity_Bar)(data)
		switch e.key {
		case "Enter", " ": show(b)
		case "ArrowUp": composite_bar_focus(b.w.views.activity_bar)
		case: return
		}
		base_ui.event_helper_stop(e, true)
	})
	return b
}

@(private)
activity_bar_destroy :: proc(b: ^Activity_Bar) {
	if b == nil do return
	base_ui.managed_hover_dispose(&b.hover)
	base.store_destroy(&b.store)
	composite_bar_destroy(b.w.views.activity_bar)
	b.w.views.activity_bar = nil
	sh_release(&b.element)
	b.w.activity_bar = nil
	sh_free_later(b)
}

@(private)
activity_bar_layout :: proc(w: ^Workbench, height: f64) {
	composite_bar_layout(w.views.activity_bar, max(ACTIVITY_BAR_WIDTH, height - ACTIVITY_BAR_WIDTH))
}
