// Ported from vscode/src/vs/base/browser/ui/resizable/resizable.ts (MIT)
package base_ui

import "hc:base"
import "hc:dom"

Resize_Reset :: enum u8 {
	None,
	Width,
	Height,
}

Resize_Event :: struct {
	dimension:                Dimension,
	done:                     bool,
	reset:                    Resize_Reset, // double click on a sash: back to the preferred size
	north, east, south, west: bool, // the dragged side
}

// ResizableHTMLElement: a <div> with a sash on each side. On the heap; its listeners must not destroy it.
Resizable_Element :: struct {
	dom_node:           ^dom.Element, // retained; the caller puts it into the document
	north_sash:         ^Sash,
	east_sash:          ^Sash,
	south_sash:         ^Sash,
	west_sash:          ^Sash,
	size:               Dimension, // set it with resizable_element_layout
	min_size, max_size: Dimension, // may be changed; used by the next layout
	preferred_size:     Maybe(Dimension), // may be changed
	is_resizing:        bool,
	start_size:         Dimension,
	delta_x, delta_y:   f64,
	disposables:        base.Disposable_Store,
	on_did_will_resize: base.Emitter(struct{}),
	on_did_resize:      base.Emitter(Resize_Event),
}

resizable_element_create :: proc(doc: ^dom.Document) -> ^Resizable_Element {
	context.allocator = ui_heap()
	r := new(Resizable_Element)
	r.max_size = {9007199254740991, 9007199254740991}
	r.dom_node = dom.node_retain(dom.create_element(doc, "div"))
	zero := proc(_: rawptr, _: ^Sash) -> f64 {return 0}
	r.east_sash = sash_create(r.dom_node, {data = r, get_position = proc(data: rawptr, _: ^Sash) -> f64 {
		return (cast(^Resizable_Element)data).size.width
	}}, {orientation = .Vertical})
	r.west_sash = sash_create(r.dom_node, {data = r, get_position = zero}, {orientation = .Vertical})
	r.north_sash = sash_create(r.dom_node, {data = r, get_position = zero}, {orientation = .Horizontal, orthogonal_edge = .North})
	r.south_sash = sash_create(r.dom_node, {data = r, get_position = proc(data: rawptr, _: ^Sash) -> f64 {
		return (cast(^Resizable_Element)data).size.height
	}}, {orientation = .Horizontal, orthogonal_edge = .South})
	sash_set_orthogonal_start_sash(r.north_sash, r.west_sash)
	sash_set_orthogonal_end_sash(r.north_sash, r.east_sash)
	sash_set_orthogonal_start_sash(r.south_sash, r.west_sash)
	sash_set_orthogonal_end_sash(r.south_sash, r.east_sash)

	r.disposables.items.allocator = ui_heap()
	add :: proc(r: ^Resizable_Element, d: base.Disposable) {base.store_add(&r.disposables, d)}
	for sash in ([4]^Sash{r.north_sash, r.east_sash, r.south_sash, r.west_sash}) {
		add(r, base.subscribe(&sash.on_did_start, r, proc(data: rawptr, _: Sash_Event) {
			self := cast(^Resizable_Element)data
			if self.is_resizing do return
			base.fire(&self.on_did_will_resize, struct{}{})
			self.is_resizing, self.start_size, self.delta_x, self.delta_y = true, self.size, 0, 0
		}))
		add(r, base.subscribe(&sash.on_did_end, r, proc(data: rawptr, _: struct{}) {
			self := cast(^Resizable_Element)data
			if !self.is_resizing do return
			self.is_resizing = false
			base.fire(&self.on_did_resize, Resize_Event{dimension = self.size, done = true})
		}))
	}
	resized :: proc(r: ^Resizable_Element, e: Resize_Event) {
		resizable_element_layout(r, r.start_size.height + r.delta_y, r.start_size.width + r.delta_x)
		event := e
		event.dimension = r.size
		base.fire(&r.on_did_resize, event)
	}
	add(r, base.subscribe(&r.east_sash.on_did_change, r, proc(data: rawptr, e: Sash_Event) {
		self := cast(^Resizable_Element)data
		if !self.is_resizing do return
		self.delta_x = e.current_x - e.start_x
		resized(self, {east = true})
	}))
	add(r, base.subscribe(&r.west_sash.on_did_change, r, proc(data: rawptr, e: Sash_Event) {
		self := cast(^Resizable_Element)data
		if !self.is_resizing do return
		self.delta_x = e.start_x - e.current_x
		resized(self, {west = true})
	}))
	add(r, base.subscribe(&r.north_sash.on_did_change, r, proc(data: rawptr, e: Sash_Event) {
		self := cast(^Resizable_Element)data
		if !self.is_resizing do return
		self.delta_y = e.start_y - e.current_y
		resized(self, {north = true})
	}))
	add(r, base.subscribe(&r.south_sash.on_did_change, r, proc(data: rawptr, e: Sash_Event) {
		self := cast(^Resizable_Element)data
		if !self.is_resizing do return
		self.delta_y = e.current_y - e.start_y
		resized(self, {south = true})
	}))
	for sash in ([2]^Sash{r.east_sash, r.west_sash}) do add(r, base.subscribe(&sash.on_did_reset, r, proc(data: rawptr, _: struct{}) {
		self := cast(^Resizable_Element)data
		preferred, ok := self.preferred_size.?
		if !ok do return
		resizable_element_layout(self, self.size.height, preferred.width)
		base.fire(&self.on_did_resize, Resize_Event{dimension = self.size, done = true, reset = .Width})
	}))
	for sash in ([2]^Sash{r.north_sash, r.south_sash}) do add(r, base.subscribe(&sash.on_did_reset, r, proc(data: rawptr, _: struct{}) {
		self := cast(^Resizable_Element)data
		preferred, ok := self.preferred_size.?
		if !ok do return
		resizable_element_layout(self, preferred.height, self.size.width)
		base.fire(&self.on_did_resize, Resize_Event{dimension = self.size, done = true, reset = .Height})
	}))
	return r
}

resizable_element_destroy :: proc(r: ^Resizable_Element) {
	base.store_destroy(&r.disposables)
	sash_destroy(r.north_sash)
	sash_destroy(r.south_sash)
	sash_destroy(r.east_sash)
	sash_destroy(r.west_sash)
	base.emitter_destroy(&r.on_did_resize)
	base.emitter_destroy(&r.on_did_will_resize)
	ui_release_node(cast(^^dom.Node)&r.dom_node)
	free(r, ui_heap())
}

resizable_element_enable_sashes :: proc(r: ^Resizable_Element, north, east, south, west: bool) {
	sash_set_state(r.north_sash, .Enabled if north else .Disabled)
	sash_set_state(r.east_sash, .Enabled if east else .Disabled)
	sash_set_state(r.south_sash, .Enabled if south else .Disabled)
	sash_set_state(r.west_sash, .Enabled if west else .Disabled)
}

// Unset values keep the current size. The result is clamped to min_size and max_size.
resizable_element_layout :: proc(r: ^Resizable_Element, height: Maybe(f64) = nil, width: Maybe(f64) = nil) {
	size := Dimension {
		width  = max(r.min_size.width, min(r.max_size.width, width.? or_else r.size.width)),
		height = max(r.min_size.height, min(r.max_size.height, height.? or_else r.size.height)),
	}
	if size == r.size do return
	dom_size(r.dom_node, size.width, size.height)
	r.size = size
	sash_layout(r.north_sash)
	sash_layout(r.east_sash)
	sash_layout(r.south_sash)
	sash_layout(r.west_sash)
}

resizable_element_clear_sash_hover_state :: proc(r: ^Resizable_Element) {
	sash_clear_sash_hover_state(r.east_sash)
	sash_clear_sash_hover_state(r.west_sash)
	sash_clear_sash_hover_state(r.north_sash)
	sash_clear_sash_hover_state(r.south_sash)
}
