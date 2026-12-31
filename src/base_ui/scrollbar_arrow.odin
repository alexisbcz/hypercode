// Ported from vscode/src/vs/base/browser/ui/scrollbar/scrollbarArrow.ts (MIT)
package base_ui

import "hc:base"
import "hc:dom"

ARROW_IMG_SIZE :: 11

Scrollbar_Arrow_Options :: struct {
	data:                     rawptr,
	on_activate:              proc(data: rawptr),
	class_name:               string,
	icon:                     base.Theme_Icon,
	bg_width, bg_height:      f64,
	top, left, bottom, right: Maybe(f64),
}

// The nodes belong to the tree they are put in. Must not move after init.
Scrollbar_Arrow :: struct {
	widget:                            Widget,
	data:                              rawptr,
	on_activate:                       proc(data: rawptr),
	bg_dom_node, dom_node:             ^dom.Element,
	pointerdown_repeat_timer:          base.Interval_Timer,
	pointerdown_schedule_repeat_timer: base.Timeout_Timer,
	pointer_move_monitor:              Global_Pointer_Move_Monitor,
}

scrollbar_arrow_init :: proc(a: ^Scrollbar_Arrow, doc: ^dom.Document, options: Scrollbar_Arrow_Options) {
	a^ = {data = options.data, on_activate = options.on_activate}
	a.bg_dom_node = emmet(doc, ".arrow-background")
	dom.style_set(a.bg_dom_node, .Position, "absolute")
	dom_size(a.bg_dom_node, options.bg_width, options.bg_height)
	a.dom_node = dom.create_element(doc, "div")
	dom.set_class_name(a.dom_node, options.class_name)
	dom.add_class(a.dom_node, base.theme_icon_as_class_name(options.icon, context.temp_allocator))
	dom.style_set(a.dom_node, .Position, "absolute")
	dom_size(a.dom_node, ARROW_IMG_SIZE, ARROW_IMG_SIZE)
	insets := [4]Maybe(f64){options.top, options.left, options.bottom, options.right}
	props := [4]dom.Prop{.Top, .Left, .Bottom, .Right}
	for inset, i in insets do if v, ok := inset.?; ok {
		dom.style_set_px(a.bg_dom_node, props[i], 0)
		dom.style_set_px(a.dom_node, props[i], v)
	}
	for node in ([2]^dom.Element{a.bg_dom_node, a.dom_node}) {
		widget_register(&a.widget, dom.add_listener(node, .Pointer_Down, a, proc(data: rawptr, e: ^dom.Event) {
			scrollbar_arrow_delegate_pointer_down(cast(^Scrollbar_Arrow)data, e)
		}))
	}
}

scrollbar_arrow_destroy :: proc(a: ^Scrollbar_Arrow) {
	widget_destroy(&a.widget)
	global_pointer_move_monitor_destroy(&a.pointer_move_monitor)
	base.interval_timer_destroy(&a.pointerdown_repeat_timer)
	base.timeout_timer_destroy(&a.pointerdown_schedule_repeat_timer)
}

// Activates now, and repeatedly while the pointer is held down.
scrollbar_arrow_delegate_pointer_down :: proc(a: ^Scrollbar_Arrow, e: ^dom.Event) {
	if e.target == nil || e.target.kind != .Element do return
	a.on_activate(a.data)
	base.interval_timer_cancel(&a.pointerdown_repeat_timer)
	base.timeout_timer_cancel_and_set(&a.pointerdown_schedule_repeat_timer, a, proc(data: rawptr) {
		self := cast(^Scrollbar_Arrow)data
		base.interval_timer_cancel_and_set(&self.pointerdown_repeat_timer, self.data, self.on_activate, 1000.0 / 24)
	}, 200)
	global_pointer_move_monitor_start_monitoring(
		&a.pointer_move_monitor,
		e.target,
		e.buttons,
		a,
		proc(data: rawptr, e: ^dom.Event) {},
		proc(data: rawptr, e: ^dom.Event) {
			self := cast(^Scrollbar_Arrow)data
			base.interval_timer_cancel(&self.pointerdown_repeat_timer)
			base.timeout_timer_cancel(&self.pointerdown_schedule_repeat_timer)
		},
	)
	dom.prevent_default(e)
}
