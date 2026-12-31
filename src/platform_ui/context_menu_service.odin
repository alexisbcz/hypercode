// Ported from vscode/src/vs/platform/contextview/browser/contextMenuHandler.ts and contextMenuService.ts (MIT)
package platform_ui

import "core:slice"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// How menus are drawn.
Context_Menu_Style :: enum u8 {
	Setting, // follows the setting window.menuStyle: on macOS native unless it says "custom", elsewhere by default like the title bar
	Custom, // by the editor
	Native, // by the operating system, where it can: see prefers_custom
}

// What to show. With a `menu_id` the items of that menu follow those of the delegate, whose get_actions is then optional.
Context_Menu_Request :: struct {
	using delegate: base_ui.Context_Menu_Delegate,
	menu_id:        platform.Menu_Id,
	menu_options:   platform.Menu_Action_Options,
	context_keys:   ^platform.Context_Key_Service, // for the menu; default: the root
	native:         Maybe(bool), // wins over the style of the service and over prefers_custom
}

Context_Menu_Service :: struct {
	services:                 ^platform.Services,
	style:                    Context_Menu_Style,
	no_block_mouse:           bool, // `blockMouse: false`: clicks beside the menu reach what is below
	current:                  ^Menu_Session, // the menu on the screen
	native:                   ^base_ui.Native_Context_Menu, // made for the first menu; this service is its fallback
	native_store:             base.Disposable_Store,
	on_did_show_context_menu: base.Emitter(struct{}),
	on_did_hide_context_menu: base.Emitter(struct{}),
}

// Everything that belongs to one open menu.
@(private = "file")
Menu_Session :: struct {
	service:         ^Context_Menu_Service, // nil once the service is gone
	request:         Context_Menu_Request,
	actions:         []^base.Action, // shown; owned slice
	groups:          []platform.Menu_Action_Group, // of the menu id
	lists:           Primary_And_Secondary_Actions,
	separators:      base.Disposable_Store,
	menu:            ^base_ui.Menu,
	runner:          ^base.Action_Runner, // owned; nil when the delegate has one
	container:       ^dom.Element,
	focus_to_return: ^dom.Element, // retained
	block:           ^dom.Element,
	store:           base.Disposable_Store,
	hidden:          bool,
}

// Registers itself with the services. Needs a Context_View_Service. Free with context_menu_service_destroy.
context_menu_service_create :: proc(services: ^platform.Services) -> ^Context_Menu_Service {
	s := make_new(Context_Menu_Service)
	s.services = services
	s.native_store.items.allocator = heap()
	platform.services_set(services, s)
	return s
}

context_menu_service_destroy :: proc(s: ^Context_Menu_Service) {
	if platform.services_get(s.services, Context_Menu_Service) == s do platform.services_set(s.services, (^Context_Menu_Service)(nil))
	if m := s.current; m != nil {
		context_view_hide_current(s, false)
		m.service = nil
	}
	base.store_destroy(&s.native_store)
	if s.native != nil do base_ui.native_context_menu_destroy(s.native)
	base.emitter_destroy(&s.on_did_show_context_menu)
	base.emitter_destroy(&s.on_did_hide_context_menu)
	free_later(s)
}

// For the widgets of base_ui. The service is looked up when a menu is shown.
context_menu_provider :: proc(services: ^platform.Services) -> base_ui.Context_Menu_Provider {
	return {services, proc(data: rawptr, delegate: base_ui.Context_Menu_Delegate) {
		if s := platform.services_get((^platform.Services)(data), Context_Menu_Service); s != nil do context_menu_service_show(s, {delegate = delegate})
	}}
}

// Shows a menu unless it would be empty. Everything in the request must live until on_hide; actions also until their run has ended.
context_menu_service_show :: proc(s: ^Context_Menu_Service, request: Context_Menu_Request) {
	context.allocator = heap()
	m := make_new(Menu_Session)
	m.service, m.request = s, request
	m.separators.items.allocator = heap()
	m.store.items.allocator = heap()
	collect_actions(m)
	if len(m.actions) == 0 { // Don't render an empty context menu
		session_free(m)
		return
	}
	show_menu(s, m)
}

@(private = "file")
collect_actions :: proc(m: ^Menu_Session) {
	r := &m.request
	own := r.get_actions(r.data) if r.get_actions != nil else nil
	if r.menu_id != "" {
		services := m.service.services
		m.groups = platform.menu_service_get_menu_actions(services.menus, r.menu_id, r.context_keys if r.context_keys != nil else services.context_keys, r.menu_options)
		m.lists = get_flat_context_menu_actions(m.groups)
	}
	joined := base.separator_join(&m.separators, own, m.lists.primary[:], allocator = heap())
	m.actions = slice.clone(joined[:], heap())
	delete(joined)
}

// The actions may still run: see destroy_action_later.
@(private = "file")
session_free :: proc(m: ^Menu_Session) {
	base.store_destroy(&m.store)
	if m.focus_to_return != nil do dom.node_release(m.focus_to_return)
	base.set_timeout(0, m, proc(data: rawptr) {
		m := (^Menu_Session)(data)
		if m.runner != nil {
			base.action_runner_destroy(m.runner)
			free(m.runner, heap())
		}
		primary_and_secondary_actions_destroy(&m.lists)
		platform.menu_action_groups_destroy(m.groups)
		base.store_destroy(&m.separators)
		delete(m.actions, heap())
		free(m, heap())
	})
}

@(private = "file")
session_hidden :: proc(m: ^Menu_Session, did_cancel: bool) {
	if m.hidden do return
	m.hidden = true
	if m.request.on_hide != nil do m.request.on_hide(m.request.data, did_cancel)
}

// The runner of the delegate, or an own one that reports errors.
@(private = "file")
session_runner :: proc(m: ^Menu_Session) -> ^base.Action_Runner {
	if m.request.action_runner != nil do return m.request.action_runner
	if m.runner != nil do return m.runner
	m.runner = make_new(base.Action_Runner)
	m.runner.data = m.service.services
	// The menu, and with it the listeners, are gone when the action ends.
	m.runner.run_action = proc(data: rawptr, action: ^base.Action, ctx: rawptr) -> ^base.Promise(struct{}) {
		p := base.action_run(action, ctx)
		base.promise_then(p, data, proc(data: rawptr, _: struct{}, err: base.Error) {notify_error((^platform.Services)(data), err)})
		return p
	}
	return m.runner
}

@(private = "file")
session_after_hide :: proc(m: ^Menu_Session) {
	base_ui.modifier_key_emitter_reset_key_status(base_ui.modifier_key_emitter_get_instance())
	if s := m.service; s != nil do base.fire(&s.on_did_hide_context_menu, struct{}{})
}

// #region Drawn by the editor

// `hide_data` of the context view: not nil means cancelled.
@(private = "file")
context_view_hide_current :: proc(s: ^Context_Menu_Service, did_cancel: bool) {
	views := platform.services_get(s.services, Context_View_Service)
	if views != nil do context_view_service_hide(views, s if did_cancel else nil)
}

@(private = "file")
session_hide :: proc(m: ^Menu_Session, did_cancel: bool) {
	if !m.hidden && m.service != nil do context_view_hide_current(m.service, did_cancel)
}

@(private = "file")
show_custom_menu :: proc(s: ^Context_Menu_Service, m: ^Menu_Session) {
	views := platform.services_get(s.services, Context_View_Service)
	assert(views != nil, "the context menu service needs a Context_View_Service")
	if active := base_ui.get_active_element(); active != nil do m.focus_to_return = dom.node_retain(active)

	r := &m.request
	context_view_service_show(views, {
		data = m,
		get_anchor = proc(data: rawptr) -> base_ui.View_Anchor {
			r := &(^Menu_Session)(data).request
			return r.get_anchor(r.data)
		},
		can_relayout = false,
		anchor_alignment = r.anchor_alignment,
		anchor_axis_alignment = r.anchor_axis_alignment,
		close_animation = r.close_animation.? or_else base_ui.context_view_menu_close_animation(),
		host_as_popover = r.host_as_popover,
		layer = r.layer.? or_else 0,
		render = render_custom_menu,
		focus = proc(data: rawptr) {
			m := (^Menu_Session)(data)
			if m.menu == nil do return
			switch selection in base_ui.get_context_menu_auto_select_item(&m.request.delegate, m.actions) {
			case int:
				// The menu adds group headers and removes redundant separators, which can move the selected action
				index := base_ui.menu_index_of_action(m.menu, m.actions[selection])
				base_ui.action_bar_focus_item(m.menu, index if index >= 0 else selection)
			case bool:
				base_ui.action_bar_focus(m.menu, selection)
			}
		},
		on_hide = proc(data: rawptr, hide_data: rawptr) {
			m := (^Menu_Session)(data)
			if m.service != nil && m.service.current == m do m.service.current = nil
			had_focus := m.container != nil && base_ui.is_ancestor_of_active_element(m.container)
			if m.block != nil do dom.destroy(m.block)
			m.block = nil
			// The owner may free its actions in on_hide, so the closing animation plays on a copy without behavior.
			if m.menu != nil && m.container != nil {
				still := make([dynamic]^dom.Node, context.temp_allocator)
				for n := m.container.first; n != nil; n = n.next do append(&still, dom.clone_node(n, true))
				base_ui.menu_destroy(m.menu)
				m.menu = nil
				dom.replace_children(m.container, ..still[:])
			}
			session_hidden(m, hide_data != nil)
			active := base_ui.get_active_element()
			focus_is_free := active == nil || active == active.doc.body || active == m.container
			if had_focus && focus_is_free && m.focus_to_return != nil && dom.is_connected(m.focus_to_return) do dom.focus(m.focus_to_return)
			m.container = nil
			session_after_hide(m)
		},
	}, r.dom_for_shadow_root, r.dom_for_shadow_root != nil, r.use_window_container_for_shadow_root)
	if m.hidden do return
	s.current = m
	if r.on_show != nil do r.on_show(r.data)
	base.fire(&s.on_did_show_context_menu, struct{}{})
}

@(private = "file")
render_custom_menu :: proc(data: rawptr, container: ^dom.Element, _: base_ui.Context_View_Render_Context) -> base.Disposable {
	m := (^Menu_Session)(data)
	s, r := m.service, &m.request
	m.container = container
	if r.get_menu_class_name != nil do add_class(container, r.get_menu_class_name(r.data))

	// Render invisible div to block mouse interaction in the rest of the UI
	if !s.no_block_mouse {
		block := base_ui.append_emmet(container, ".context-view-block")
		dom.style_set_css_text(block, "position: fixed; cursor: initial; left: 0; top: 0; width: 100%; height: 100%; z-index: -1")
		dom.add_listener(block, .Mouse_Down, m, proc(_: rawptr, e: ^dom.Event) {dom.stop_propagation(e)})
		m.block = block
	}

	runner := session_runner(m)
	base.store_add(&m.store, base.subscribe(&runner.on_will_run, m, proc(data: rawptr, _: base.Run_Event) {session_hide((^Menu_Session)(data), false)}))

	m.menu = base_ui.menu_create(container, m.actions, {
		ctx = r.get_actions_context(r.data, nil) if r.get_actions_context != nil else nil,
		action_runner = runner,
		data = m,
		get_key_binding = session_key_binding,
		action_view_item_provider = {m, session_action_view_item} if r.get_action_view_item != nil else {},
		get_group_title = proc(_: rawptr, action: ^base.Action) -> string {return platform.get_menu_action_group_title(action)},
	}, DEFAULT_MENU_STYLES)
	base.store_add(&m.store, base.subscribe(&m.menu.on_did_cancel, m, proc(data: rawptr, _: struct{}) {session_hide((^Menu_Session)(data), true)}))
	base.store_add(&m.store, base.subscribe(&m.menu.on_did_blur, m, proc(data: rawptr, _: struct{}) {session_hide((^Menu_Session)(data), true)}))

	base.store_add(&m.store, dom.add_listener(container.doc.window, .Blur, m, proc(data: rawptr, _: ^dom.Event) {
		m := (^Menu_Session)(data)
		// Content such as a text field may keep the menu open while an operating system picker has focus
		if m.menu == nil || !base_ui.menu_retain_on_window_blur(m.menu) do session_hide(m, true)
	}))
	base.store_add(&m.store, dom.add_listener(container.doc.window, .Mouse_Down, m, proc(data: rawptr, e: ^dom.Event) {
		m := (^Menu_Session)(data)
		// With the right button we are likely creating a context menu
		if e.default_prevented || e.button == 2 do return
		target := e.real_target if e.real_target != nil else e.target
		if m.container != nil && dom.contains_composed(m.container, target) do return
		session_hide(m, true)
	}))
	return base.to_disposable(m, proc(data: rawptr) {
		m := (^Menu_Session)(data)
		if m.menu != nil do base_ui.menu_destroy(m.menu)
		m.menu = nil
		session_free(m)
	})
}

@(private = "file")
session_action_view_item :: proc(data: rawptr, action: ^base.Action, options: base_ui.Action_View_Item_Options) -> ^base_ui.Base_Action_View_Item {
	r := &(^Menu_Session)(data).request
	o := options
	return r.get_action_view_item(r.data, action, &o)
}

@(private = "file")
session_key_binding :: proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding {
	m := (^Menu_Session)(data)
	if m.request.get_key_binding != nil do return m.request.get_key_binding(m.request.data, action)
	return lookup_keybinding(m.service.services, action.id) if m.service != nil else nil
}

// #endregion
// #region Drawn by the operating system

// Item views of the delegate, a selected item and places other than the mouse need a menu of our own. So do documents without a
// window. Menus with content of their own, such as a filter, are found by base_ui.context_menu_is_native_capable.
@(private = "file")
prefers_custom :: proc(m: ^Menu_Session) -> bool {
	when !base.IS_MACINTOSH do return true // gfx has no native menus there
	r, s := &m.request, m.service
	doc: ^dom.Document
	mouse, is_mouse := r.get_anchor(r.data).(base_ui.Standard_Mouse_Event)
	if is_mouse && mouse.target != nil do doc = mouse.target.doc
	else if el, ok := r.get_anchor(r.data).(^dom.Element); ok do doc = el.doc
	else do doc = base_ui.get_active_document()
	if doc == nil || doc.host.data == nil do return true

	if native, ok := r.native.?; ok do return !native
	switch s.style {
	case .Custom: return true
	case .Native:
	case .Setting:
		c := s.services.configuration
		when base.IS_MACINTOSH {
			if platform.configuration_service_get_string(c, platform.MENU_STYLE_SETTING) == platform.MENU_STYLE_CUSTOM do return true
		} else {
			if !platform.has_native_context_menu(c) do return true
		}
	}
	return !is_mouse || r.get_action_view_item != nil || r.auto_select_item != false
}

@(private = "file")
show_menu :: proc(s: ^Context_Menu_Service, m: ^Menu_Session) {
	if s.native == nil {
		fallback_1 := base_ui.Context_Menu_Provider{s, proc(data: rawptr, delegate: base_ui.Context_Menu_Delegate) {
			show_custom_menu((^Context_Menu_Service)(data), (^Menu_Session)(delegate.data))
		}}
		s.native = base_ui.native_context_menu_create(base_ui.get_active_document(), {
			data = s,
			fallback = fallback_1,
			prefer_custom = proc(_: rawptr, delegate: ^base_ui.Context_Menu_Delegate) -> bool {return prefers_custom((^Menu_Session)(delegate.data))},
			get_key_binding = proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding {
				return lookup_keybinding((^Context_Menu_Service)(data).services, action.id)
			},
			get_group_title = proc(_: rawptr, action: ^base.Action) -> string {return platform.get_menu_action_group_title(action)},
		})
		base.store_add(&s.native_store, base.subscribe(&s.native.on_did_show_context_menu, s, proc(data: rawptr, _: struct{}) {
			base.fire(&(^Context_Menu_Service)(data).on_did_show_context_menu, struct{}{})
		}))
		base.store_add(&s.native_store, base.subscribe(&s.native.on_did_hide_context_menu, s, proc(data: rawptr, _: struct{}) {
			base.fire(&(^Context_Menu_Service)(data).on_did_hide_context_menu, struct{}{})
		}))
	}
	s.native.doc = base_ui.get_active_document()

	d := m.request.delegate
	d.data = m
	d.action_runner = session_runner(m)
	d.get_anchor = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {
		r := &(^Menu_Session)(data).request
		return r.get_anchor(r.data)
	}
	d.get_actions = proc(data: rawptr) -> []^base.Action {return (^Menu_Session)(data).actions}
	d.get_key_binding = session_key_binding
	if d.get_actions_context != nil do d.get_actions_context = proc(data: rawptr, event: Maybe(base_ui.Context_Menu_Event)) -> rawptr {
		r := &(^Menu_Session)(data).request
		return r.get_actions_context(r.data, event)
	}
	if d.on_show != nil do d.on_show = proc(data: rawptr) {
		r := &(^Menu_Session)(data).request
		r.on_show(r.data)
	}
	// The action runs right after this; the session is freed in a later turn.
	d.on_hide = proc(data: rawptr, did_cancel: bool) {
		m := (^Menu_Session)(data)
		session_hidden(m, did_cancel)
		session_free(m)
	}
	base_ui.native_context_menu_show(s.native, d)
}

// #endregion
