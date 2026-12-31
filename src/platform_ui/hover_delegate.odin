// Ported from vscode/src/vs/platform/hover/browser/hover.ts (MIT)
package platform_ui

import "core:slice"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

Workbench_Hover_Delegate_Options :: struct {
	instant_hover: bool, // without delay when a hover of this delegate was visible a moment ago
	data:          rawptr, // for the callbacks
	// The delay in milliseconds for a content; nil = the setting workbench.hover.delay.
	dynamic_delay: proc(data: rawptr, content: base_ui.Managed_Hover_Content) -> Maybe(f64),
	// Changes the options of each hover.
	override:      proc(data: rawptr, options: ^base_ui.Hover_Options, focus: bool),
}

// How the widgets of the workbench show hovers. Pass `&d.delegate` to widgets of base_ui.
Workbench_Hover_Delegate :: struct {
	using delegate:       base_ui.Hover_Delegate, // first field
	services:             ^platform.Services,
	options:              Workbench_Hover_Delegate_Options,
	last_hover_hide_time: f64,
	time_limit:           f64, // ms, for instant hovers
	key_listeners:        base.Disposable_Store,
}

// Uses the Hover_Service of the services. Free with base_ui.scoped_hover_delegate_destroy, after the hovers that use it.
workbench_hover_delegate_create :: proc(services: ^platform.Services, placement: base_ui.Hover_Placement, options := Workbench_Hover_Delegate_Options{}) -> ^Workbench_Hover_Delegate {
	d := make_new(Workbench_Hover_Delegate)
	d.services, d.options = services, options
	d.time_limit = 200
	d.key_listeners.items.allocator = heap()
	d.delegate = {
		data = d,
		placement = placement,
		show_hover = proc(data: rawptr, options: base_ui.Hover_Delegate_Options, focus: bool) -> Maybe(base_ui.Shown_Hover) {
			return delegate_show_hover((^Workbench_Hover_Delegate)(data), options, focus)
		},
		on_did_hide_hover = proc(data: rawptr) {
			d := (^Workbench_Hover_Delegate)(data)
			base.store_clear(&d.key_listeners)
			if d.options.instant_hover do d.last_hover_hide_time = date_now()
		},
		delay = proc(data: rawptr, content: base_ui.Managed_Hover_Content) -> f64 {
			d := (^Workbench_Hover_Delegate)(data)
			if is_instantly_hovering(d) do return 0 // show instantly when a hover was recently shown
			if d.options.dynamic_delay != nil do if delay, ok := d.options.dynamic_delay(d.options.data, content).?; ok do return delay
			return hover_delay(d.services)
		},
		dispose = proc(data: rawptr) {
			d := (^Workbench_Hover_Delegate)(data)
			base.store_destroy(&d.key_listeners)
			free_later(d)
		},
	}
	return d
}

@(private = "file")
is_instantly_hovering :: proc(d: ^Workbench_Hover_Delegate) -> bool {
	return d.options.instant_hover && date_now() - d.last_hover_hide_time < d.time_limit
}

@(private = "file")
delegate_show_hover :: proc(d: ^Workbench_Hover_Delegate, options: base_ui.Hover_Delegate_Options, focus: bool) -> Maybe(base_ui.Shown_Hover) {
	s := platform.services_get(d.services, Hover_Service)
	if s == nil do return nil
	// close hover on escape
	base.store_clear(&d.key_listeners)
	for target in options.target.target_elements {
		base.store_add(&d.key_listeners, dom.add_listener(target, .Key_Down, d, proc(data: rawptr, e: ^dom.Event) {
			event := base_ui.standard_keyboard_event(e)
			if !key_is(&event, .Escape) do return
			if s := platform.services_get((^Workbench_Hover_Delegate)(data).services, Hover_Service); s != nil do hover_service_hide(s)
		}))
	}

	o := base_ui.Hover_Options {
		content            = options.content,
		target             = options.target,
		container          = options.container,
		actions            = slice.clone(options.actions, context.temp_allocator),
		additional_classes = options.additional_classes,
		data               = options.data,
		link_handler       = options.link_handler,
		trap_focus         = options.trap_focus,
		on_did_show        = options.on_did_show,
		position           = {hover_position = options.hover_position, anchor_alignment = options.anchor_alignment},
		persistence        = {hide_on_key_down = true},
		appearance         = {
			show_pointer           = options.show_pointer,
			show_hover_hint        = options.show_hover_hint,
			compact                = true,
			skip_fade_in_animation = is_instantly_hovering(d),
		},
	}
	if d.options.override != nil do d.options.override(d.options.data, &o, focus)
	return hover_service_show_instant_hover(s, o, focus)
}
