// Ported from vscode/src/vs/editor/browser/config/elementSizeObserver.ts (MIT)
package editor_browser

import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

Element_Size_Observer :: struct {
	element:                                  ^dom.Element, // may be nil, borrowed
	width, height:                            f64,
	on_did_change:                            base.Emitter(struct{}),
	resize_observer:                          ^dom.Resize_Observer,
	observed_dimension:                       Maybe(ec.Dimension),
	should_observe:                           bool,
	already_observed_this_animation_frame:    bool,
	next_frame:                               base.Disposable,
}

// The struct must stay where it is.
element_size_observer_init :: proc(o: ^Element_Size_Observer, element: ^dom.Element, dimension: Maybe(ec.Dimension)) {
	o^ = {element = element, width = -1, height = -1}
	measure_reference_element(o, false, dimension)
}

element_size_observer_destroy :: proc(o: ^Element_Size_Observer) {
	element_size_observer_stop_observing(o)
	base.emitter_destroy(&o.on_did_change)
}

// Reacts to the first resize at once, and then once per animation frame.
element_size_observer_start_observing :: proc(o: ^Element_Size_Observer) {
	if o.resize_observer != nil || o.element == nil do return
	o.resize_observer = dom.resize_observer_create(o.element.doc, o, proc(data: rawptr, entries: []dom.Resize_Entry) {
		self := cast(^Element_Size_Observer)data
		self.observed_dimension = nil
		if len(entries) > 0 do self.observed_dimension = ec.Dimension{entries[0].content_width, entries[0].content_height}
		self.should_observe = true
		update(self)
	})
	dom.resize_observe(o.resize_observer, o.element)
}

@(private = "file")
update :: proc(o: ^Element_Size_Observer) {
	if !o.should_observe || o.already_observed_this_animation_frame do return
	o.should_observe = false
	o.already_observed_this_animation_frame = true
	o.next_frame = ui.schedule_at_next_animation_frame(o.element.doc, o, proc(data: rawptr) {
		self := cast(^Element_Size_Observer)data
		self.next_frame = {}
		self.already_observed_this_animation_frame = false
		update(self)
	})
	element_size_observer_observe(o, o.observed_dimension)
}

element_size_observer_stop_observing :: proc(o: ^Element_Size_Observer) {
	if o.resize_observer == nil do return
	dom.resize_observer_destroy(o.resize_observer)
	o.resize_observer = nil
	base.dispose(&o.next_frame)
	o.should_observe, o.already_observed_this_animation_frame = false, false
}

// Takes the size as it is given, or else measures the element.
element_size_observer_observe :: proc(o: ^Element_Size_Observer, dimension: Maybe(ec.Dimension) = nil) {
	measure_reference_element(o, true, dimension)
}

@(private = "file")
measure_reference_element :: proc(o: ^Element_Size_Observer, emit_event: bool, dimension: Maybe(ec.Dimension)) {
	observed, has_dimension := dimension.?
	if !has_dimension && o.element != nil do observed = {dom.client_width(o.element), dom.client_height(o.element)}
	observed.width = max(5, observed.width)
	observed.height = max(5, observed.height)
	if o.width == observed.width && o.height == observed.height do return
	o.width, o.height = observed.width, observed.height
	if emit_event do base.fire(&o.on_did_change, struct{}{})
}
