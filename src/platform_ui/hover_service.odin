// Ported from vscode/src/vs/platform/hover/browser/hoverService.ts (MIT)
package platform_ui

import "core:fmt"
import "core:slice"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// The maximum number of hovers inside hovers.
@(private = "file")
MAX_HOVER_NESTING_DEPTH :: 3

// Shows the hovers of all widgets. Found with platform.services_get(services, Hover_Service).
//
// Options and contents are copied. Callbacks and their `data` must stay valid until the hover is gone; for hovers from the setup
// procedures, until the setup is disposed.
Hover_Service :: struct {
	services:              ^platform.Services,
	store:                 base.Disposable_Store,
	stack:                 [dynamic]^Hover, // visible; the last one is the topmost, inside the others
	hovers:                map[u64]^Hover, // all that are not disposed, for handles
	delayed:               ^Hover,
	delayed_was_shown:     bool,
	delayed_group:         string, // owned; "" = none
	delayed_timer:         base.Timer,
	last:                  ^Kept_Hover_Options,
	last_target:           base_ui.Hover_Target, // elements retained, slice owned
	last_setup:            ^Hover_Setup, // where the last hover came from, if that still exists
	setups:                map[^dom.Element]^Hover_Setup, // the latest of each target
	managed:               map[^dom.Element]^Managed_Hover_State,
	creating_setup:        ^Hover_Setup, // while one shows a hover
}

// Registers itself with the services and serves the widgets of base_ui. Create it after the context menu service, which hides
// hovers. Free with hover_service_destroy, before the windows and the services.
hover_service_create :: proc(services: ^platform.Services) -> ^Hover_Service {
	s := make_new(Hover_Service)
	s.services = services
	context.allocator = heap()
	s.store.items.allocator = heap()
	s.stack.allocator = heap()
	s.hovers = make(map[u64]^Hover)
	s.setups = make(map[^dom.Element]^Hover_Setup)
	s.managed = make(map[^dom.Element]^Managed_Hover_State)
	platform.services_set(services, s)

	if menus := platform.services_get(services, Context_Menu_Service); menus != nil {
		base.store_add(&s.store, base.subscribe(&menus.on_did_show_context_menu, s, proc(data: rawptr, _: struct{}) {hover_service_hide((^Hover_Service)(data))}))
	}
	base.store_add(&s.store, platform.register_command_and_keybinding_rule({
		rule = {
			id      = "workbench.action.showHover",
			weight  = int(platform.Keybinding_Weight.Editor_Core),
			primary = base.key_chord(base.KEY_MOD_CTRL_CMD | u32(base.Key_Code.Key_K), base.KEY_MOD_CTRL_CMD | u32(base.Key_Code.Key_I)),
		},
		data = s,
		handler = proc(data: rawptr, _: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			show_and_focus_hover_for_active_element((^Hover_Service)(data))
			return nil
		},
	}))
	// The service outlives the windows, their elements do not
	base.store_add(&s.store, base.event_subscribe(base_ui.on_will_unregister_window(), s, proc(data: rawptr, doc: ^dom.Document) {
		s := (^Hover_Service)(data)
		cancel_pending(s)
		hide_all(s)
		if elements := s.last_target.target_elements; len(elements) > 0 && elements[0].doc == doc do forget_last(s)
	}))
	base.store_add(&s.store, platform.register_theming_participant(s, proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
		border, ok := platform.color_theme_get_color(theme, platform.EDITOR_HOVER_BORDER).?
		if !ok do return
		css := base.color_css_format(base.color_transparent(border, 0.5), context.temp_allocator)
		collector.add_rule(collector.data, fmt.tprintf(".monaco-hover.workbench-hover .hover-row:not(:first-child):not(:empty) {{ border-top: 1px solid %s; }}", css))
		collector.add_rule(collector.data, fmt.tprintf(".monaco-hover.workbench-hover hr {{ border-top: 1px solid %s; }}", css))
	}))

	base_ui.set_base_layer_hover_delegate({
		data = s,
		show_instant_hover = proc(data: rawptr, options: base_ui.Hover_Options, focus: bool) -> Maybe(base_ui.Shown_Hover) {
			return hover_service_show_instant_hover((^Hover_Service)(data), options, focus)
		},
		show_delayed_hover = proc(data: rawptr, options: base_ui.Hover_Options, group_id: string) -> Maybe(base_ui.Shown_Hover) {
			return hover_service_show_delayed_hover((^Hover_Service)(data), options, {group_id = group_id})
		},
		setup_delayed_hover = proc(data: rawptr, target: ^dom.Element, options: base_ui.Hover_Options_Or_Factory, lifecycle: base_ui.Hover_Lifecycle_Options) -> base.Disposable {
			return hover_service_setup_delayed_hover((^Hover_Service)(data), target, options, lifecycle)
		},
		setup_delayed_hover_at_mouse = proc(data: rawptr, target: ^dom.Element, options: base_ui.Hover_Options_Or_Factory, lifecycle: base_ui.Hover_Lifecycle_Options) -> base.Disposable {
			return hover_service_setup_delayed_hover_at_mouse((^Hover_Service)(data), target, options, lifecycle)
		},
		hide_hover = proc(data: rawptr, force: bool) {hover_service_hide((^Hover_Service)(data), force)},
		show_and_focus_last_hover = proc(data: rawptr) {hover_service_show_and_focus_last_hover((^Hover_Service)(data))},
		setup_managed_hover = proc(data: rawptr, delegate: ^base_ui.Hover_Delegate, target: ^dom.Element, content: base_ui.Managed_Hover_Content, options: base_ui.Managed_Hover_Options) -> base_ui.Managed_Hover {
			return hover_service_setup_managed_hover((^Hover_Service)(data), delegate, target, content, options)
		},
		show_managed_hover = proc(data: rawptr, target: ^dom.Element) {hover_service_show_managed_hover((^Hover_Service)(data), target)},
	})
	base_ui.set_hover_delegate_factory({s, proc(data: rawptr, placement: base_ui.Hover_Placement, enable_instant_hover: bool) -> ^base_ui.Hover_Delegate {
		return &workbench_hover_delegate_create((^Hover_Service)(data).services, placement, {instant_hover = enable_instant_hover}).delegate
	}})
	return s
}

hover_service_destroy :: proc(s: ^Hover_Service) {
	context.allocator = heap()
	if platform.services_get(s.services, Hover_Service) == s do platform.services_set(s.services, (^Hover_Service)(nil))
	base_ui.set_base_layer_hover_delegate({})
	base_ui.set_hover_delegate_factory({})
	hide_all(s)
	cancel_pending(s)
	setups, _ := slice.map_values(s.setups, context.temp_allocator)
	for setup in setups do setup.service = nil
	managed, _ := slice.map_values(s.managed, context.temp_allocator)
	for m in managed {
		managed_hide(m, true, true)
		m.service = nil
	}
	forget_last(s)
	base.store_destroy(&s.store)
	drop(s.delayed_group)
	delete(s.stack)
	delete(s.hovers)
	delete(s.setups)
	delete(s.managed)
	free_later(s)
}

// Upstream registers this with the settings of the workbench. Call once at startup.
register_hover_configuration :: proc() {
	n := platform.configuration_node_create("workbench", "Workbench", 7)
	platform.configuration_node_add_property(n, "workbench.hover.delay", {
		type        = {.Number},
		description = "Controls the delay in milliseconds after which the hover is shown for workbench items (ex. some extension provided tree view items). Already visible items may require a refresh before reflecting this setting change.",
		default     = f64(1500 when base.IS_MACINTOSH else 500),
		minimum     = 0,
	})
	platform.configuration_node_add_property(n, "workbench.hover.reducedDelay", {
		type        = {.Number},
		description = "Controls the reduced delay in milliseconds used for showing hovers in specific contexts where faster feedback is beneficial.",
		default     = f64(500),
		minimum     = 0,
	})
	platform.configuration_registry_register_configuration(platform.get_configuration_registry(), n)
}

@(private)
hover_delay :: proc(s: ^platform.Services, reduced := false) -> f64 {
	if reduced do return platform.configuration_service_get_number(s.configuration, "workbench.hover.reducedDelay", 500)
	return platform.configuration_service_get_number(s.configuration, "workbench.hover.delay", 1500 when base.IS_MACINTOSH else 500)
}

// #region Showing

@(private = "file")
last_hover_id: u64

@(private = "file")
handle_of :: proc(h: ^Hover) -> Maybe(base_ui.Shown_Hover) {
	if h == nil do return nil
	// The handle stays usable after the hover and the service are gone: it is a number that is never used again.
	find :: proc(data: rawptr) -> ^Hover {
		s := (^Hover_Service)(base_ui.get_base_layer_hover_delegate().data)
		return s.hovers[u64(uintptr(data))] if s != nil else nil
	}
	return base_ui.Shown_Hover {
		data        = rawptr(uintptr(h.id)),
		is_disposed = proc(data: rawptr) -> bool {return find(data) == nil},
		dispose     = proc(data: rawptr) {if h := find(data); h != nil do hover_dispose(h)},
	}
}

@(private = "file")
current :: proc(s: ^Hover_Service) -> ^Hover {return s.stack[len(s.stack) - 1] if len(s.stack) > 0 else nil}

// The index of the topmost hover on the stack that contains the target, or -1.
@(private = "file")
containing_index :: proc(s: ^Hover_Service, targets: []^dom.Element) -> int {
	#reverse for h, i in s.stack do for el in targets do if dom.contains(h.box.container_dom_node, el) do return i
	return -1
}

@(private = "file")
same_identity :: proc(h: ^Hover, options: ^Kept_Hover_Options) -> bool {
	if h == nil do return false
	return h.options == options || options.id != "" && h.options.id == options.id
}

// Shows a hover at once. nil when there is nothing to show, or when a locked hover is on the screen.
hover_service_show_instant_hover :: proc(s: ^Hover_Service, options: base_ui.Hover_Options, focus := false) -> Maybe(base_ui.Shown_Hover) {
	kept := hover_options_keep(options)
	defer hover_options_release(kept)
	return handle_of(show_instant(s, kept, options.target, focus))
}

@(private = "file")
show_instant :: proc(s: ^Hover_Service, options: ^Kept_Hover_Options, target: base_ui.Hover_Target, focus := false, skip_last_focused_update := false) -> ^Hover {
	h := create_hover(s, options, target, skip_last_focused_update)
	if h == nil do return nil
	show_hover(s, h, focus)
	return h if !h.is_disposed else nil // e.g. on_did_show hid it; h is freed later
}

// Shows a hover after a delay, or at once when a hover of the same group is on the screen.
hover_service_show_delayed_hover :: proc(s: ^Hover_Service, options: base_ui.Hover_Options, lifecycle := base_ui.Hover_Lifecycle_Options{}) -> Maybe(base_ui.Shown_Hover) {
	kept := hover_options_keep(options)
	defer hover_options_release(kept)
	return handle_of(show_delayed(s, kept, options.target, lifecycle))
}

@(private = "file")
show_delayed :: proc(s: ^Hover_Service, options: ^Kept_Hover_Options, target: base_ui.Hover_Target, lifecycle: base_ui.Hover_Lifecycle_Options) -> ^Hover {
	top := current(s)
	if s.delayed == nil || s.delayed_was_shown {
		// Current hover is locked, reject, unless this is a nesting scenario
		if top != nil && top.is_locked && containing_index(s, target.target_elements) < 0 do return nil
		// Identity is the same, return current hover
		if same_identity(top, options) do return top
		// Check group identity, if it's the same skip the delay and show the hover immediately
		if top != nil && s.delayed_group != "" && s.delayed_group == lifecycle.group_id {
			options.appearance.skip_fade_in_animation = true
			return show_instant(s, options, target)
		}
	} else if same_identity(top, options) {
		// If the hover is the same but timeout is not finished yet, return the current hover
		return s.delayed
	}

	h := create_hover(s, options, target)
	s.delayed = h
	s.delayed_was_shown = false
	assign(&s.delayed_group, lifecycle.group_id if h != nil else "")
	if h == nil do return nil
	base.clear_timeout(s.delayed_timer)
	s.delayed_timer = base.set_timeout(hover_delay(s.services, lifecycle.reduced_delay), s, proc(data: rawptr) {
		s := (^Hover_Service)(data)
		s.delayed_timer = 0
		if s.delayed == nil do return
		s.delayed_was_shown = true
		show_hover(s, s.delayed, false)
	})
	return h
}

@(private = "file")
create_hover :: proc(s: ^Hover_Service, options: ^Kept_Hover_Options, target: base_ui.Hover_Target, skip_last_focused_update := false) -> ^Hover {
	assert(len(target.target_elements) > 0, "a hover needs a target")
	containing := containing_index(s, target.target_elements)
	if d := s.delayed; d != nil {
		// Keep a shown delayed hover alive when it owns the target of a nested hover.
		index, on_stack := slice.linear_search(s.stack[:], d)
		if !on_stack || index > containing do hover_dispose(d)
	}
	s.delayed = nil
	if hover_options_is_empty(options) do return nil

	containing = containing_index(s, target.target_elements)
	if containing >= 0 {
		// When nesting, don't check if the parent is locked: we allow nested hovers inside locked parents
		if len(s.stack) >= MAX_HOVER_NESTING_DEPTH do return nil
	} else if top := current(s); top != nil {
		if top.is_locked || same_identity(top, options) do return nil
	}

	keep_last(s, options, target)
	active := base_ui.get_active_element()

	h := hover_create(s, options, target)
	last_hover_id += 1
	h.id = last_hover_id
	s.hovers[h.id] = h
	sticky := options.persistence.sticky
	if sticky do hover_set_locked(h, true)
	if !skip_last_focused_update && active != nil && (options.trap_focus || is_screen_reader_optimized(s.services)) && !dom.has_class(active, "monaco-hover") {
		h.last_focused = dom.node_retain(active)
	}

	base.store_add(&h.store, dom.add_listener(h.doc.root, .Mouse_Down, h, proc(data: rawptr, e: ^dom.Event) {
		h := (^Hover)(data)
		if !base_ui.is_ancestor(e.target, h.box.container_dom_node) do hide_with_descendants(h.service, h)
	}))
	if !sticky {
		for el in h.target.target_elements {
			base.store_add(&h.store, dom.add_listener(el, .Click, h, proc(data: rawptr, _: ^dom.Event) {
				h := (^Hover)(data)
				hide_with_descendants(h.service, h)
			}))
		}
		if active != nil {
			for node in ([]^dom.Node{active, active.doc.root}) {
				base.store_add(&h.store, dom.add_listener(node, .Key_Down, h, proc(data: rawptr, e: ^dom.Event) {on_key_down((^Hover)(data), e)}))
				base.store_add(&h.store, dom.add_listener(node, .Key_Up, h, proc(data: rawptr, e: ^dom.Event) {on_key_up((^Hover)(data), e)}))
			}
		}
	}

	h.intersection = dom.intersection_observer_create(h.doc, {}, h, proc(data: rawptr, entries: []dom.Intersection_Entry) {
		if !entries[len(entries) - 1].intersecting do hover_dispose((^Hover)(data))
	})
	dom.intersection_observe(h.intersection, h.target.target_elements[0])
	return h
}

@(private = "file")
show_hover :: proc(s: ^Hover_Service, h: ^Hover, focus: bool) {
	// Check if the target is inside an existing hover (nesting scenario)
	containing := containing_index(s, h.target.target_elements)
	// Close all hovers that do not contain the target. This ensures hovers within the same container are exclusive.
	for len(s.stack) > containing + 1 do hover_dispose(s.stack[len(s.stack) - 1])
	// Parent hovers treat the nested hover as part of themselves, so they won't close when the mouse moves into the nested hover.
	for parent in s.stack do mouse_tracker_add_element(parent.lock_mouse_tracker, h.box.container_dom_node)

	container := h.options.container
	if container == nil do container = get_layout_container(s.services, h.doc)
	h.focus_when_shown = focus
	h.context_view = base_ui.context_view_create(container, .Absolute)
	append(&s.stack, h)

	base_ui.context_view_show(h.context_view, {
		data = h,
		// Render over all other context views, with higher layers for nested hovers
		layer = len(s.stack),
		anchor_position = .Above,
		get_anchor = proc(data: rawptr) -> base_ui.View_Anchor {
			h := (^Hover)(data)
			// The side can change in each layout; the view reads it after the anchor.
			h.context_view.delegate.anchor_position = .Below if h.position == .Below else .Above
			return base.Anchor{x = h.x, y = h.y}
		},
		render = proc(data: rawptr, container: ^dom.Element, _: base_ui.Context_View_Render_Context) -> base.Disposable {
			h := (^Hover)(data)
			hover_render(h, container)
			if h.focus_when_shown do dom.focus(h.box.container_dom_node)
			return {}
		},
		layout = proc(data: rawptr) {hover_layout((^Hover)(data))},
	})
	if h.is_disposed do return

	// Re-layout when the window resizes so the hover tracks its anchor. Only for hovers that persist long enough.
	if focus || h.options.persistence.sticky {
		base.store_add(&h.store, dom.add_listener(h.doc.window, .Resize, h, proc(data: rawptr, _: ^dom.Event) {
			base_ui.context_view_layout((^Hover)(data).context_view)
		}))
	}
	if h.options.on_did_show != nil do h.options.on_did_show(h.options.data)
}

// The first step of hover_dispose.
@(private)
hover_service_on_hover_disposed :: proc(h: ^Hover) {
	s := h.service
	delete_key(&s.hovers, h.id)
	if s.delayed == h {
		s.delayed = nil
		if !s.delayed_was_shown {
			base.clear_timeout(s.delayed_timer)
			s.delayed_timer = 0
			assign(&s.delayed_group, "")
		}
	}
	index, on_stack := slice.linear_search(s.stack[:], h)
	if !on_stack do return

	// Restore focus if this hover was focused
	if h.last_focused != nil && dom.is_connected(h.last_focused) && base_ui.is_ancestor_of_active_element(h.box.container_dom_node) do dom.focus(h.last_focused)
	// Also dispose all nested hovers
	for len(s.stack) > index + 1 do hover_dispose(s.stack[len(s.stack) - 1])
	if i, ok := slice.linear_search(s.stack[:], h); ok do ordered_remove(&s.stack, i)
	for parent in s.stack do mouse_tracker_remove_element(parent.lock_mouse_tracker, h.box.container_dom_node)
	base_ui.context_view_destroy(h.context_view)
	if h.options.on_did_hide != nil do h.options.on_did_hide(h.options.data)
}

// Hides a hover and all hovers nested inside it, or cancels it while it waits for its delay.
@(private = "file")
hide_with_descendants :: proc(s: ^Hover_Service, h: ^Hover) {
	if h.context_view != nil || h == s.delayed do hover_dispose(h)
}

@(private = "file")
cancel_pending :: proc(s: ^Hover_Service) {
	if s.delayed != nil && !s.delayed_was_shown do hover_dispose(s.delayed)
}

@(private = "file")
hide_all :: proc(s: ^Hover_Service) {
	for len(s.stack) > 0 do hover_dispose(s.stack[len(s.stack) - 1])
}

// Hides the topmost hover, unless it is locked and `force` is not set.
hover_service_hide :: proc(s: ^Hover_Service, force := false) {
	top := current(s)
	if !force && top != nil && top.is_locked do return
	// A delayed hover would pop up on top of whatever took over in the meantime such as a context menu.
	cancel_pending(s)
	if top = current(s); top != nil do hover_dispose(top)
}

// The sticky hover of an element, if one is on the screen.
hover_service_get_sticky_hover :: proc(s: ^Hover_Service, target: ^dom.Element) -> Maybe(base_ui.Shown_Hover) {
	for h in s.stack do if h.options.persistence.sticky && slice.contains(h.target.target_elements, target) do return handle_of(h)
	return nil
}

// #endregion
// #region The last hover

@(private = "file")
forget_last :: proc(s: ^Hover_Service) {
	for el in s.last_target.target_elements do dom.node_release(el)
	delete(s.last_target.target_elements, heap())
	hover_options_release(s.last)
	s.last, s.last_target, s.last_setup = nil, {}, nil
}

@(private = "file")
keep_last :: proc(s: ^Hover_Service, options: ^Kept_Hover_Options, target: base_ui.Hover_Target) {
	kept := hover_options_retain(options)
	copied := target
	copied.dispose = nil
	copied.target_elements = slice.clone(target.target_elements, heap())
	for el in copied.target_elements do dom.node_retain(el)
	setup := s.creating_setup
	forget_last(s)
	s.last, s.last_target, s.last_setup = kept, copied, setup
}

// A hover from a widget that is gone shows its content again, but no longer calls the widget: its buttons do nothing.
hover_service_show_and_focus_last_hover :: proc(s: ^Hover_Service) {
	if s.last == nil || !dom.is_connected(s.last_target.target_elements[0]) do return
	if s.last_setup != nil {
		setup_show(s.last_setup, true, nil, true)
		return
	}
	last, target := hover_options_retain(s.last), s.last_target
	defer hover_options_release(last)
	last.data, last.link_handler, last.on_did_show, last.on_did_hide = nil, nil, nil, nil
	for &a in last.actions do a.data, a.run = nil, nil
	target.target_elements = slice.clone(target.target_elements, context.temp_allocator)
	show_instant(s, last, target, true, true)
}

@(private = "file")
show_and_focus_hover_for_active_element :: proc(s: ^Hover_Service) {
	for el := base_ui.get_active_element(); el != nil; el = dom.parent_element(el) {
		if setup := s.setups[el]; setup != nil {
			setup_show(setup, true)
			return
		}
		if m := s.managed[el]; m != nil {
			managed_show(m, true)
			return
		}
	}
}

// #endregion
// #region Keys

@(private = "file")
on_key_down :: proc(h: ^Hover, e: ^dom.Event) {
	s := h.service
	if h.is_disposed do return
	if e.key == "Alt" {
		// Lock all hovers in the stack when Alt is pressed
		for x in s.stack do hover_set_locked(x, true)
		return
	}
	event := base_ui.standard_keyboard_event(e)
	keys := to_keyboard_event(&event)
	keybinding := platform.keybinding_service_resolve_keyboard_event(s.services.keybindings, keys)
	for chord in keybinding.get_single_modifier_dispatch_chords(keybinding.data, context.temp_allocator) do if chord != nil do return
	if platform.keybinding_service_soft_dispatch(s.services.keybindings, keys, e.target).kind != .No_Matching_Kb do return
	top := current(s)
	if !(h.options.persistence.hide_on_key_down.? or_else false) || top != nil && top.options.trap_focus && e.key == "Tab" do return
	last_focused := h.last_focused if h.context_view != nil else nil
	if last_focused != nil do dom.node_retain(last_focused)
	hide_with_descendants(s, h)
	focus_and_release(last_focused)
}

@(private = "file")
focus_and_release :: proc(el: ^dom.Element) {
	if el == nil do return
	if dom.is_connected(el) do dom.focus(el)
	dom.node_release(el)
}

@(private = "file")
on_key_up :: proc(h: ^Hover, e: ^dom.Event) {
	if h.is_disposed || e.key != "Alt" do return
	s := h.service
	any_mouse_in := false
	for x in s.stack {
		if !x.options.persistence.sticky do hover_set_locked(x, false)
		any_mouse_in ||= x.lock_mouse_tracker.is_mouse_in
	}
	// Hide all hovers if the mouse is not over any of them
	if any_mouse_in do return
	top := current(s)
	last_focused := top.last_focused if top != nil else nil
	if last_focused != nil do dom.node_retain(last_focused)
	hide_all(s)
	focus_and_release(last_focused)
}

// #endregion
// #region Setups

@(private)
Hover_Setup :: struct {
	service:         ^Hover_Service, // nil once it is gone
	target:          ^dom.Element, // retained
	at_mouse:        bool,
	kept:            ^Kept_Hover_Options, // nil with a factory
	factory:         base_ui.Hover_Options_Or_Factory,
	group_id:        string, // owned
	reduced_delay:   bool,
	shown:           Maybe(base_ui.Shown_Hover), // the last hover of this setup
	store:           base.Disposable_Store,
}

// Shows a hover when the mouse stays over an element. `target` of the options is not used. Dispose the result to end it; this also
// hides its hover.
hover_service_setup_delayed_hover :: proc(
	s: ^Hover_Service, target: ^dom.Element, options: base_ui.Hover_Options_Or_Factory, lifecycle := base_ui.Hover_Lifecycle_Options{},
) -> base.Disposable {
	return setup_create(s, target, options, lifecycle, false)
}

// The same at the position of the mouse.
hover_service_setup_delayed_hover_at_mouse :: proc(
	s: ^Hover_Service, target: ^dom.Element, options: base_ui.Hover_Options_Or_Factory, lifecycle := base_ui.Hover_Lifecycle_Options{},
) -> base.Disposable {
	return setup_create(s, target, options, lifecycle, true)
}

@(private = "file")
setup_create :: proc(s: ^Hover_Service, target: ^dom.Element, options: base_ui.Hover_Options_Or_Factory, lifecycle: base_ui.Hover_Lifecycle_Options, at_mouse: bool) -> base.Disposable {
	setup := make_new(Hover_Setup)
	setup.service, setup.at_mouse = s, at_mouse
	setup.target = dom.node_retain(target)
	setup.store.items.allocator = heap()
	setup.group_id, setup.reduced_delay = clone(lifecycle.group_id), lifecycle.reduced_delay
	if options.create != nil do setup.factory = {data = options.data, create = options.create}
	else do setup.kept = hover_options_keep(options.options)

	base.store_add(&setup.store, dom.add_listener(target, .Mouse_Over, setup, proc(data: rawptr, e: ^dom.Event) {setup_show((^Hover_Setup)(data), false, e)}))
	if lifecycle.setup_keyboard_events {
		base.store_add(&setup.store, dom.add_listener(target, .Key_Down, setup, proc(data: rawptr, e: ^dom.Event) {
			event := base_ui.standard_keyboard_event(e)
			if key_is(&event, .Space) || key_is(&event, .Enter) do setup_show((^Hover_Setup)(data), true)
		}))
	}
	s.setups[target] = setup
	return base.to_disposable(setup, proc(data: rawptr) {
		setup := (^Hover_Setup)(data)
		if s := setup.service; s != nil {
			if s.setups[setup.target] == setup do delete_key(&s.setups, setup.target)
			// Its callbacks may be gone now.
			if shown, ok := setup.shown.?; ok do shown.dispose(shown.data)
			if s.last_setup == setup do s.last_setup = nil
		}
		base.store_destroy(&setup.store)
		hover_options_release(setup.kept)
		drop(setup.group_id)
		dom.node_release(setup.target)
		free_later(setup)
	})
}

// Without a mouse event the hover appears at once.
@(private = "file")
setup_show :: proc(setup: ^Hover_Setup, focus: bool, e: ^dom.Event = nil, skip_last_focused_update := false) {
	s := setup.service
	if s == nil do return
	kept := hover_options_retain(setup.kept) if setup.kept != nil else hover_options_keep(setup.factory.create(setup.factory.data))
	defer hover_options_release(kept)
	elements := [1]^dom.Element{setup.target}
	target := base_ui.Hover_Target{target_elements = elements[:]}
	if e != nil && (setup.at_mouse || kept.style == .Mouse) do target.x = e.client_x + 10

	s.creating_setup = setup
	defer s.creating_setup = nil
	h: ^Hover
	if e != nil do h = show_delayed(s, kept, target, {group_id = setup.group_id, reduced_delay = setup.reduced_delay})
	else do h = show_instant(s, kept, target, focus, skip_last_focused_update)
	// The result can be the hover of another setup with the same text.
	if h != nil && h.options == kept do setup.shown = handle_of(h)
}

// #endregion
// #region Managed hovers

// Creates the hover of a widget: the text of a button, for example. Everything in `content` and `options` is copied; an element
// passes to the hover.
hover_service_setup_managed_hover :: proc(
	s: ^Hover_Service,
	delegate: ^base_ui.Hover_Delegate,
	target: ^dom.Element,
	content: base_ui.Managed_Hover_Content,
	options := base_ui.Managed_Hover_Options{},
) -> base_ui.Managed_Hover {
	return managed_create(s, delegate, target, content, options)
}

hover_service_show_managed_hover :: proc(s: ^Hover_Service, target: ^dom.Element) {
	if m := s.managed[target]; m != nil do managed_show(m, true)
}

// Called by the managed hover at its end.
@(private)
hover_service_remove_managed :: proc(s: ^Hover_Service, m: ^Managed_Hover_State, target: ^dom.Element) {
	if s != nil && s.managed[target] == m do delete_key(&s.managed, target)
}

@(private)
hover_service_add_managed :: proc(s: ^Hover_Service, m: ^Managed_Hover_State, target: ^dom.Element) {s.managed[target] = m}

// #endregion
