// Ported from vscode/src/vs/platform/contextview/browser/contextViewService.ts and contextView.ts (MIT)
package platform_ui

import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// The element that holds the popups of a window: the container of the layout service, or the body without one.
get_layout_container :: proc(services: ^platform.Services, doc: ^dom.Document) -> ^dom.Element {
	if l := services.layout; l != nil && l.get_container != nil do if c := l.get_container(l.data, doc); c != nil do return (^dom.Element)(c)
	return doc.body
}

get_active_layout_container :: proc(services: ^platform.Services) -> ^dom.Element {
	if l := services.layout; l != nil && l.active_container != nil do if c := l.active_container(l.data); c != nil do return (^dom.Element)(c)
	doc := base_ui.get_active_document()
	return doc.body if doc != nil else nil
}

// Shows one view at a time next to an anchor, such as a menu or a list. Found with
// platform.services_get(services, Context_View_Service).
Context_View_Service :: struct {
	services: ^platform.Services,
	view:     ^base_ui.Context_View, // made for the first view: there may be no window before
	open_id:  int, // of the last view that was shown; 0 = none
	next_id:  int,
	store:    base.Disposable_Store,
}

// Registers itself with the services. Free with context_view_service_destroy, before the documents and the services.
context_view_service_create :: proc(services: ^platform.Services) -> ^Context_View_Service {
	s := make_new(Context_View_Service)
	s.services = services
	s.store.items.allocator = heap()
	platform.services_set(services, s)
	if services.layout != nil {
		base.store_add(&s.store, base.subscribe(&services.layout.on_did_layout_container, s, proc(data: rawptr, _: platform.Container_Layout_Event) {
			context_view_service_layout((^Context_View_Service)(data))
		}))
	}
	return s
}

context_view_service_destroy :: proc(s: ^Context_View_Service) {
	if platform.services_get(s.services, Context_View_Service) == s do platform.services_set(s.services, (^Context_View_Service)(nil))
	base.store_destroy(&s.store)
	if s.view != nil do base_ui.context_view_destroy(s.view)
	free_later(s)
}

@(private = "file")
service_view :: proc(s: ^Context_View_Service, container: ^dom.Element) -> ^base_ui.Context_View {
	// A view belongs to one document, its nodes cannot move to another.
	if s.view != nil && s.view.doc != container.doc {
		base_ui.context_view_hide(s.view, nil, true)
		base_ui.context_view_destroy(s.view)
		s.view = nil
	}
	if s.view == nil {
		s.view = base_ui.context_view_create(container, .Absolute, {data = s, get_fallback_container = proc(data: rawptr, owner: ^dom.Element) -> ^dom.Element {
			return get_layout_container((^Context_View_Service)(data).services, owner.doc)
		}})
	}
	return s.view
}

// `container` nil: that of the active window. The delegate is copied; its data must live until on_hide. The result closes the view,
// unless another one has replaced it.
context_view_service_show :: proc(
	s: ^Context_View_Service,
	delegate: base_ui.Context_View_Delegate,
	container: ^dom.Element = nil,
	shadow_root := false,
	use_window_container_for_shadow_root := false,
) -> base.Disposable {
	position := base_ui.Context_View_Dom_Position.Absolute
	target := container if container != nil else get_active_layout_container(s.services)
	if target == nil do return {}
	if container != nil {
		window_container := get_layout_container(s.services, container.doc)
		switch {
		case delegate.host_as_popover != .No && !use_window_container_for_shadow_root:
			position = .Popover_Shadow if shadow_root else .Popover
		case container == window_container:
		case shadow_root: position = .Fixed_Shadow
		case: position = .Fixed
		}
		if use_window_container_for_shadow_root do target = window_container
	}
	view := service_view(s, target)
	// Upstream's order: setContainer, then show, which hides the previous view.
	base_ui.context_view_set_container(view, target, position)
	s.next_id += 1
	id := s.next_id
	s.open_id = id
	base_ui.context_view_show(view, delegate)
	return {s, u64(id), proc(data: rawptr, id: u64) {
		s := (^Context_View_Service)(data)
		if s.open_id == int(id) do context_view_service_hide(s)
	}}
}

// `hide_data` is passed to the delegate's on_hide.
context_view_service_hide :: proc(s: ^Context_View_Service, hide_data: rawptr = nil) {
	if s.view != nil do base_ui.context_view_hide(s.view, hide_data)
	s.open_id = 0
}

context_view_service_layout :: proc(s: ^Context_View_Service) {
	if s.view != nil do base_ui.context_view_layout(s.view)
}

// nil before the first view.
context_view_service_get_view_element :: proc(s: ^Context_View_Service) -> ^dom.Element {
	return base_ui.context_view_get_view_element(s.view) if s.view != nil else nil
}

// For the widgets of base_ui. The service is looked up when a view is shown.
context_view_provider :: proc(services: ^platform.Services) -> base_ui.Context_View_Provider {
	get :: proc(data: rawptr) -> ^Context_View_Service {return platform.services_get((^platform.Services)(data), Context_View_Service)}
	return {
		data = services,
		show_context_view = proc(data: rawptr, delegate: base_ui.Context_View_Delegate, container: ^dom.Element) {
			if s := get(data); s != nil do context_view_service_show(s, delegate, container)
		},
		hide_context_view = proc(data: rawptr) {if s := get(data); s != nil do context_view_service_hide(s)},
		layout = proc(data: rawptr) {if s := get(data); s != nil do context_view_service_layout(s)},
	}
}
