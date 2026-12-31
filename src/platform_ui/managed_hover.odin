// Ported from vscode/src/vs/platform/hover/browser/{hoverService,updatableHoverWidget}.ts (MIT): the managed hover
package platform_ui

import "core:log"
import "core:slice"
import "hc:base"
import "hc:base_ui"
import "hc:dom"

// The hover of one element and its ManagedHoverWidget.
@(private)
Managed_Hover_State :: struct {
	service:            ^Hover_Service, // nil once it is gone
	delegate:           ^base_ui.Hover_Delegate,
	target:             ^dom.Element, // retained
	content:            base_ui.Managed_Hover_Content, // owned
	options:            base_ui.Managed_Hover_Options, // owned
	store:              base.Disposable_Store,
	is_mouse_down:      bool,
	mouse_x:            Maybe(f64),
	// While the mouse is over the element or it has the focus
	is_preparing:       bool,
	preparation:        base.Disposable_Store,
	timer:              base.Timeout_Timer,
	pending_focus:      bool,
	pending_trap_focus: bool,
	pending_at_mouse:   bool,
	pending_fade_in:    bool,
	// The widget
	has_widget:         bool,
	shown:              Maybe(base_ui.Shown_Hover),
	focus:              bool,
	trap_focus:         bool,
	at_mouse:           bool,
	fade_in:            bool,
	loading:            base.Disposable, // the promise of the content
	cancellation:       ^base.Cancellation_Token_Source,
}

@(private = "file")
content_clone :: proc(content: base_ui.Managed_Hover_Content) -> base_ui.Managed_Hover_Content {
	switch c in content {
	case string: return clone(c)
	case base_ui.Managed_Hover_Markdown:
		m := c
		switch t in c.markdown {
		case string: m.markdown = clone(t)
		case base.Markdown_String: m.markdown = base.markdown_string_clone(t, heap())
		}
		if t, ok := c.markdown_not_supported_fallback.?; ok do m.markdown_not_supported_fallback = clone(t)
		return m
	case ^dom.Element: return dom.node_retain(c) if c != nil else nil
	case base_ui.Managed_Hover_Element, base_ui.Managed_Hover_Factory:
	}
	return content
}

@(private = "file")
content_destroy :: proc(content: ^base_ui.Managed_Hover_Content) {
	switch &c in content {
	case string: drop(c)
	case base_ui.Managed_Hover_Markdown:
		switch &t in c.markdown {
		case string: drop(t)
		case base.Markdown_String: base.markdown_string_destroy(&t)
		}
		if t, ok := c.markdown_not_supported_fallback.?; ok do drop(t)
	case ^dom.Element: dom.node_release(c) // a hover that still shows it frees it
	case base_ui.Managed_Hover_Element, base_ui.Managed_Hover_Factory:
	}
	content^ = nil
}

@(private = "file")
options_clone :: proc(options: base_ui.Managed_Hover_Options) -> base_ui.Managed_Hover_Options {
	o := options
	o.actions = slice.clone(options.actions, heap())
	for &a in o.actions do a.label, a.command_id, a.icon_class = clone(a.label), clone(a.command_id), clone(a.icon_class)
	o.additional_classes = clone_strings(options.additional_classes)
	return o
}

@(private = "file")
options_destroy :: proc(o: ^base_ui.Managed_Hover_Options) {
	for a in o.actions {
		drop(a.label)
		drop(a.command_id)
		drop(a.icon_class)
	}
	delete(o.actions, heap())
	drop_strings(o.additional_classes)
	o^ = {}
}

@(private)
managed_create :: proc(
	s: ^Hover_Service, delegate: ^base_ui.Hover_Delegate, target: ^dom.Element, content: base_ui.Managed_Hover_Content, options: base_ui.Managed_Hover_Options,
) -> base_ui.Managed_Hover {
	if delegate.show_native_hover do return setup_native_hover(target, content)
	dom.set_attribute(target, "custom-hover", "true")
	if title, ok := dom.get_attribute(target, "title"); ok && title != "" {
		log.warn("The element already has a title attribute, which will conflict with the custom hover. Please remove the title attribute.")
		dom.remove_attribute(target, "title")
	}

	m := make_new(Managed_Hover_State)
	m.service, m.delegate = s, delegate
	m.target = dom.node_retain(target)
	m.content, m.options = content_clone(content), options_clone(options)
	m.store.items.allocator = heap()
	m.preparation.items.allocator = heap()

	base.store_add(&m.store, dom.add_listener(target, .Mouse_Down, m, proc(data: rawptr, _: ^dom.Event) {
		m := (^Managed_Hover_State)(data)
		m.is_mouse_down = true
		managed_hide(m, true, true)
	}, {capture = true}))
	base.store_add(&m.store, dom.add_listener(target, .Mouse_Up, m, proc(data: rawptr, _: ^dom.Event) {(^Managed_Hover_State)(data).is_mouse_down = false}, {capture = true}))
	base.store_add(&m.store, dom.add_listener(target, .Mouse_Leave, m, proc(data: rawptr, e: ^dom.Event) {
		m := (^Managed_Hover_State)(data)
		m.is_mouse_down = false
		managed_hide(m, false, e.target == m.target)
	}, {capture = true}))
	base.store_add(&m.store, dom.add_listener(target, .Mouse_Over, m, on_mouse_over, {capture = true}))
	// Do not show hover when focusing an input or textarea
	if !base_ui.is_editable_element(target) do base.store_add(&m.store, dom.add_listener(target, .Focus, m, on_focus, {capture = true}))
	hover_service_add_managed(s, m, target)

	return {
		data = m,
		show = proc(data: rawptr, focus: bool) {managed_show((^Managed_Hover_State)(data), focus)},
		hide = proc(data: rawptr) {managed_hide((^Managed_Hover_State)(data), true, true)},
		update = proc(data: rawptr, content: base_ui.Managed_Hover_Content, options: base_ui.Managed_Hover_Options) {
			m := (^Managed_Hover_State)(data)
			// Copies first: the arguments may borrow from the old values
			new_content, new_options := content_clone(content), options_clone(options)
			content_destroy(&m.content)
			options_destroy(&m.options)
			m.content, m.options = new_content, new_options
			m.trap_focus = options.trap_focus
			if m.has_widget do widget_update(m)
		},
		dispose = proc(data: rawptr) {
			m := (^Managed_Hover_State)(data)
			hover_service_remove_managed(m.service, m, m.target)
			base.store_destroy(&m.store)
			managed_hide(m, true, true)
			base.store_destroy(&m.preparation)
			base.timeout_timer_destroy(&m.timer)
			content_destroy(&m.content)
			options_destroy(&m.options)
			dom.node_release(m.target)
			free_later(m)
		},
	}
}

@(private = "file")
is_related_to_target :: proc(e: ^dom.Event, target: ^dom.Element) -> bool {
	el := e.target
	if el == nil || el.kind != .Element do return false
	for el != nil && el != target && !dom.has_attribute(el, "custom-hover") do el = dom.parent_element(el)
	return el == target
}

@(private = "file")
delegate_delay :: proc(m: ^Managed_Hover_State) -> f64 {
	return m.delegate.delay(m.delegate.data, m.content) if m.delegate.delay != nil else 0
}

@(private = "file")
on_mouse_over :: proc(data: rawptr, e: ^dom.Event) {
	m := (^Managed_Hover_State)(data)
	if m.is_preparing do return
	m.is_preparing = true
	m.mouse_x = nil
	if (m.delegate.placement.? or_else .Mouse) == .Mouse {
		// track the mouse position
		base.store_add(&m.preparation, dom.add_listener(m.target, .Mouse_Move, m, proc(data: rawptr, e: ^dom.Event) {
			m := (^Managed_Hover_State)(data)
			m.mouse_x = e.client_x + 10
			if !is_related_to_target(e, m.target) do managed_hide(m, true, true)
		}, {capture = true}))
	}
	// Do not show hover when the mouse is over another hover target
	if is_related_to_target(e, m.target) do trigger_show(m, delegate_delay(m), false, true, false)
}

@(private = "file")
on_focus :: proc(data: rawptr, e: ^dom.Event) {
	m := (^Managed_Hover_State)(data)
	if m.is_mouse_down || m.is_preparing do return
	// If focus is returning from a dismissed hover (e.g. Esc) or from window reactivation, don't re-show.
	related := e.related_target
	if related == nil || base_ui.has_parent_with_class(related, "monaco-hover") do return
	// If focus leaves a quick input, e.g. a closing quick pick restoring focus to where it was opened, don't show. Focus moving
	// within the quick input still shows hovers on its buttons.
	if quick_input := base_ui.find_parent_with_class(related, "quick-input-widget"); quick_input != nil && !dom.contains(quick_input, m.target) do return
	// Do not show hover when the focus is on another hover target
	if !is_related_to_target(e, m.target) do return

	m.is_preparing = true
	m.mouse_x = nil
	base.store_add(&m.preparation, dom.add_listener(m.target, .Blur, m, proc(data: rawptr, _: ^dom.Event) {
		managed_hide((^Managed_Hover_State)(data), true, true)
	}, {capture = true}))
	trigger_show(m, delegate_delay(m), false, true, false)
}

// There is one timer: a new preparation only starts after the old one ended, and showing at once ends it.
@(private = "file")
trigger_show :: proc(m: ^Managed_Hover_State, delay: f64, focus, at_mouse, trap_focus: bool) {
	m.pending_focus, m.pending_at_mouse, m.pending_trap_focus, m.pending_fade_in = focus, at_mouse, trap_focus, delay > 0
	base.timeout_timer_cancel_and_set(&m.timer, m, proc(data: rawptr) {
		m := (^Managed_Hover_State)(data)
		if m.has_widget && !widget_is_disposed(m) do return
		m.has_widget = true
		m.shown = nil
		m.focus, m.trap_focus, m.at_mouse, m.fade_in = m.pending_focus, m.pending_trap_focus, m.pending_at_mouse, m.pending_fade_in
		widget_update(m)
	}, max(delay, 0))
}

@(private)
managed_show :: proc(m: ^Managed_Hover_State, focus: bool) {
	managed_hide(m, true, true) // terminate an ongoing preparation and recreate the hover with the requested focus
	trigger_show(m, 0, focus, false, focus)
}

@(private)
managed_hide :: proc(m: ^Managed_Hover_State, dispose_widget, dispose_preparation: bool) {
	had_hover := m.has_widget
	if dispose_widget {
		m.has_widget = false
		cancel_loading(m)
		dispose_shown(m)
	}
	if dispose_widget || dispose_preparation do base.timeout_timer_cancel(&m.timer)
	if dispose_preparation {
		m.is_preparing = false
		base.store_clear(&m.preparation)
	}
	if had_hover && m.delegate.on_did_hide_hover != nil do m.delegate.on_did_hide_hover(m.delegate.data)
}

// #region The widget

@(private = "file")
widget_is_disposed :: proc(m: ^Managed_Hover_State) -> bool {
	shown, ok := m.shown.?
	return ok && shown.is_disposed(shown.data)
}

@(private = "file")
dispose_shown :: proc(m: ^Managed_Hover_State) {
	shown, ok := m.shown.?
	m.shown = nil
	if ok do shown.dispose(shown.data)
}

@(private = "file")
cancel_loading :: proc(m: ^Managed_Hover_State) {
	base.dispose(&m.loading)
	if m.cancellation != nil do base.cancellation_token_source_destroy(m.cancellation, true)
	m.cancellation = nil
}

@(private = "file")
widget_update :: proc(m: ^Managed_Hover_State) {
	cancel_loading(m)
	if widget_is_disposed(m) do return
	content := m.content
	if f, ok := content.(base_ui.Managed_Hover_Factory); ok do content = f.create(f.data)
	switch c in content {
	case nil: widget_show(m, nil, false)
	case string: widget_show(m, c, false)
	case ^dom.Element: widget_show(m, c, false)
	case base_ui.Managed_Hover_Markdown:
		if c.resolve != nil {
			m.cancellation = base.cancellation_token_source_create()
			p := c.resolve(c.data, base.cancellation_token_source_token(m.cancellation))
			m.loading = base.promise_then(p, m, proc(data: rawptr, value: Maybe(base.Markdown_String), err: base.Error) {
				m := (^Managed_Hover_State)(data)
				if err != nil {
					base.on_unexpected_error(err)
					return
				}
				if text, ok := value.?; ok {
					widget_show(m, text, false)
				} else {
					fallback := ""
					if md, is_markdown := m.content.(base_ui.Managed_Hover_Markdown); is_markdown do fallback = md.markdown_not_supported_fallback.? or_else ""
					widget_show(m, fallback, false)
				}
			})
			base.promise_release(p)
			// show 'Loading' if no hover is up yet
			if m.shown == nil do widget_show(m, "Loading...", false)
			return
		}
		switch t in c.markdown {
		case string: widget_show(m, t, false)
		case base.Markdown_String: widget_show(m, t, false)
		case: widget_show(m, c.markdown_not_supported_fallback.? or_else "", false)
		}
	case base_ui.Managed_Hover_Element:
		m.cancellation = base.cancellation_token_source_create()
		token := base.cancellation_token_source_token(m.cancellation)
		if c.create != nil {
			widget_show(m, c.create(c.data, token), c.content_owns_padding)
			return
		}
		if c.create_async == nil do return
		p := c.create_async(c.data, token)
		call := proc(data: rawptr, value: ^dom.Element, err: base.Error) {
			m := (^Managed_Hover_State)(data)
			if err != nil {
				base.on_unexpected_error(err)
				return
			}
			element, ok := m.content.(base_ui.Managed_Hover_Element)
			widget_show(m, value, ok && element.content_owns_padding)
		}
		m.loading = base.promise_then(p, m, call)
		base.promise_release(p)
		if m.shown == nil do widget_show(m, "Loading...", false)
	case base_ui.Managed_Hover_Factory: // must not return another factory
	}
}

@(private = "file")
widget_show :: proc(m: ^Managed_Hover_State, content: base_ui.Hover_Content, content_owns_padding: bool) {
	had_hover := m.shown != nil
	// A pinned hover must release its lock before its replacement is shown.
	dispose_shown(m)
	switch c in content {
	case nil: return
	case string: if c == "" do return
	case base.Markdown_String: if c.value == "" do return
	case ^dom.Element: if c == nil do return
	}

	classes := make([dynamic]string, context.temp_allocator)
	append(&classes, ..m.options.additional_classes)
	if content_owns_padding do append(&classes, "managed-hover-content-owns-padding")
	elements := [1]^dom.Element{m.target}
	options := base_ui.Hover_Delegate_Options {
		managed = m.options,
		content = content,
		target = {target_elements = elements[:], x = m.mouse_x if m.at_mouse else nil, data = m, dispose = proc(data: rawptr) {
			m := (^Managed_Hover_State)(data)
			if m.shown != nil do cancel_loading(m) // there's a computation ongoing for a hover that is gone
		}},
		show_pointer = m.delegate.placement == .Element,
		skip_fade_in_animation = !m.fade_in || had_hover, // do not fade in if the hover is already showing
		hover_position = .Below,
	}
	options.trap_focus = m.trap_focus || m.focus
	options.additional_classes = classes[:]
	m.shown = m.delegate.show_hover(m.delegate.data, options, m.focus)
}

// #endregion

@(private = "file")
setup_native_hover :: proc(target: ^dom.Element, content: base_ui.Managed_Hover_Content) -> base_ui.Managed_Hover {
	update_title :: proc(target: ^dom.Element, content: base_ui.Managed_Hover_Content) {
		content := content
		if f, ok := content.(base_ui.Managed_Hover_Factory); ok do content = f.create(f.data)
		title := ""
		#partial switch c in content {
		case string: title = base.strip_icons(c, context.temp_allocator) // Icons don't render in the native hover so we strip them out
		case base_ui.Managed_Hover_Markdown: title = c.markdown_not_supported_fallback.? or_else ""
		}
		set_attr(target, "title", title)
	}
	update_title(target, content)
	return {
		data = dom.node_retain(target),
		update = proc(data: rawptr, content: base_ui.Managed_Hover_Content, _: base_ui.Managed_Hover_Options) {update_title((^dom.Element)(data), content)},
		dispose = proc(data: rawptr) {
			target := (^dom.Element)(data)
			dom.remove_attribute(target, "title")
			dom.node_release(target)
		},
	}
}
