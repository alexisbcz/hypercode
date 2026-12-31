// Ported from vscode/src/vs/platform/layout/browser/layoutService.ts (MIT)
package platform

import "hc:base"

Dimension :: struct {
	width, height: f64,
}

Layout_Offset_Info :: struct {
	top:            f64, // generic offset below the title bar and banners
	quick_pick_top: f64, // offset specific to quick pick
}

// A container is the root element of a window: a ^dom.Node, or whatever the application passes to this package as a target.
Layout_Container :: rawptr

Container_Layout_Event :: struct {
	container: Layout_Container,
	dimension: Dimension,
}

Container_Added_Event :: struct {
	container:   Layout_Container,
	disposables: ^base.Disposable_Store, // cleared when the container goes away
}

// Interface, implemented by the application.
Layout_Service :: struct {
	data:                           rawptr,
	on_did_layout_main_container:   base.Emitter(Dimension),
	on_did_layout_container:        base.Emitter(Container_Layout_Event),
	on_did_layout_active_container: base.Emitter(Dimension),
	on_did_add_container:           base.Emitter(Container_Added_Event),
	on_did_change_active_container: base.Emitter(struct{}),
	main_container_dimension:       proc(data: rawptr) -> Dimension,
	active_container_dimension:     proc(data: rawptr) -> Dimension,
	main_container:                 proc(data: rawptr) -> Layout_Container,
	active_container:               proc(data: rawptr) -> Layout_Container, // the one with focus, or the last one that had it
	containers:                     proc(data: rawptr, allocator := context.allocator) -> []Layout_Container,
	get_container:                  proc(data: rawptr, window: rawptr) -> Layout_Container,
	main_container_offset:          proc(data: rawptr) -> Layout_Offset_Info,
	active_container_offset:        proc(data: rawptr) -> Layout_Offset_Info,
	focus:                          proc(data: rawptr), // focuses the primary component of the active container
}

layout_service_destroy_events :: proc(s: ^Layout_Service) {
	base.emitter_destroy(&s.on_did_layout_main_container)
	base.emitter_destroy(&s.on_did_layout_container)
	base.emitter_destroy(&s.on_did_layout_active_container)
	base.emitter_destroy(&s.on_did_add_container)
	base.emitter_destroy(&s.on_did_change_active_container)
}
