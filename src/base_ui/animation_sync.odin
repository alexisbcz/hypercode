// Ported from vscode/src/vs/base/browser/animationSync.ts (MIT)
package base_ui

import "core:slice"
import "hc:base"
import "hc:dom"

// Strings are borrowed while the options are in use.
Synchronize_Animations_Options :: struct {
	subtree:         bool, // also the descendants, e.g. the dots of a spinner
	animation_names: []string, // nil = all CSS animations
}

// Aligns running CSS animations, so that all of the same duration show the same frame. Their `animation-delay` is kept.
synchronize_css_animations :: proc(element: ^dom.Element, options := Synchronize_Animations_Options{}) {
	for n := element; n != nil; n = dom.next_node(n, element) if options.subtree else nil {
		if n.kind != .Element do continue
		for h in dom.get_animations(n) {
			name := dom.atom_string(dom.animation_name_of(h))
			if name == "" || options.animation_names != nil && !slice.contains(options.animation_names, name) do continue
			// A paused animation keeps its place: there it would only be moved.
			if !dom.animation_is_running(h) do continue
			dom.animation_set_current_time(h, element.doc.frame_time)
		}
	}
}

Pause_Css_Animations_When_Hidden_Options :: struct {
	using sync:               Synchronize_Animations_Options,
	paused_class:             string,
	data:                     rawptr,
	on_did_change_visibility: proc(data: rawptr, visible: bool), // optional
}

@(private = "file")
Tracked_Animation :: struct {
	id:      u64,
	element: ^dom.Element, // retained
	options: Pause_Css_Animations_When_Hidden_Options,
	visible: bool,
}

@(private = "file")
Visibility_Observer :: struct {
	doc:      ^dom.Document,
	observer: ^dom.Intersection_Observer,
	tracked:  [dynamic]Tracked_Animation,
}

@(private = "file")
observers: [dynamic]^Visibility_Observer
@(private = "file")
last_id: u64
@(private = "file")
unregister_window_listener: base.Disposable

@(private = "file")
find_tracked :: proc(id: u64) -> (o: ^Visibility_Observer, index: int) {
	for v in observers do for t, i in v.tracked do if t.id == id do return v, i
	return nil, -1
}

@(private = "file")
on_intersection :: proc(data: rawptr, entries: []dom.Intersection_Entry) {
	o := cast(^Visibility_Observer)data
	changed := make([dynamic]u64, context.temp_allocator)
	for entry in entries do for &t in o.tracked do if t.element == entry.target {
		dom.toggle_class(t.element, t.options.paused_class, !entry.intersecting)
		if t.visible != entry.intersecting {
			t.visible = entry.intersecting
			append(&changed, t.id)
		}
		if entry.intersecting do synchronize_css_animations(t.element, t.options.sync)
	}
	for id in changed {
		v, i := find_tracked(id) // an earlier callback may have removed it
		if v == nil do continue
		t := v.tracked[i]
		if t.options.on_did_change_visibility != nil do t.options.on_did_change_visibility(t.options.data, t.visible)
	}
}

@(private = "file")
observer_free :: proc(o: ^Visibility_Observer) {
	for v, i in observers do if v == o {
		unordered_remove(&observers, i)
		break
	}
	dom.intersection_observer_destroy(o.observer)
	for &t in o.tracked do ui_release_node(cast(^^dom.Node)&t.element)
	delete(o.tracked)
	free(o, ui_heap())
	if len(observers) == 0 do base.dispose(&unregister_window_listener)
}

// Sets `paused_class` while the element is outside of the viewport. Dispose the result when the element is no longer reused; it keeps
// the element alive until then.
pause_css_animations_when_hidden :: proc(element: ^dom.Element, options: Pause_Css_Animations_When_Hidden_Options) -> base.Disposable {
	context.allocator = ui_heap()
	o: ^Visibility_Observer
	for v in observers do if v.doc == element.doc do o = v
	if o == nil {
		if observers.allocator.procedure == nil do observers.allocator = ui_heap()
		if unregister_window_listener.dispose == nil {
			unregister_window_listener = base.event_subscribe(on_will_unregister_window(), nil, proc(_: rawptr, doc: ^dom.Document) {
				for v in observers do if v.doc == doc {
					hidden := make([dynamic]Pause_Css_Animations_When_Hidden_Options, context.temp_allocator)
					for t in v.tracked do if t.visible && t.options.on_did_change_visibility != nil do append(&hidden, t.options)
					observer_free(v)
					for h in hidden do h.on_did_change_visibility(h.data, false)
					return
				}
			})
		}
		o = new(Visibility_Observer)
		o.doc = element.doc
		o.tracked.allocator = ui_heap()
		o.observer = dom.intersection_observer_create(element.doc, {}, o, on_intersection)
		append(&observers, o)
	}
	last_id += 1
	id := last_id
	dom.add_class(element, options.paused_class)
	append(&o.tracked, Tracked_Animation{id, dom.node_retain(element), options, false})
	if options.on_did_change_visibility != nil do options.on_did_change_visibility(options.data, false)
	dom.intersection_observe(auto_cast o.observer, element)
	return {nil, id, proc(_: rawptr, id: u64) {
		v, i := find_tracked(id)
		if v == nil do return
		t := v.tracked[i]
		ordered_remove(&v.tracked, i)
		dom.intersection_unobserve(auto_cast v.observer, t.element)
		dom.remove_class(t.element, t.options.paused_class)
		element := cast(^dom.Node)t.element
		if element.parent == nil do ui_release_node(&element)
		else do dom.node_release(element)
		if len(v.tracked) == 0 do observer_free(v)
	}}
}
