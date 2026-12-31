// ResizeObserver, IntersectionObserver and MutationObserver.
package dom

import "core:slice"
import "core:strings"

// ---- resize ----

Resize_Entry :: struct {
	target:         ^Element,
	content_width, content_height: f64, // contentRect / contentBoxSize
	border_width, border_height: f64, // borderBoxSize
}

@(private = "file")
Resize_Target :: struct { el: ^Element, w, h: f64, border_box: bool }

// Fields are read-only for users.
Resize_Observer :: struct {
	doc:      ^Document,
	data:     rawptr,
	call:     proc(data: rawptr, entries: []Resize_Entry),
	targets:  [dynamic]Resize_Target,
}

// new ResizeObserver(callback). Free with resize_observer_destroy, also inside of the callback.
resize_observer_create :: proc(d: ^Document, data: rawptr, call: proc(data: rawptr, entries: []Resize_Entry)) -> ^Resize_Observer {
	o := new(Resize_Observer, d.allocator)
	o.doc, o.data, o.call = d, data, call
	o.targets.allocator = d.allocator
	append(&d.resize_observers, o)
	return o
}

// Reports the size before the next paint, and again whenever it changes.
resize_observe :: proc(o: ^Resize_Observer, el: ^Element, border_box := false) {
	resize_unobserve(o, el)
	rare_get(el)
	append(&o.targets, Resize_Target{el, -1, -1, border_box})
	request_frame(o.doc)
}

resize_unobserve :: proc(o: ^Resize_Observer, el: ^Element) {
	for t, i in o.targets do if t.el == el {
		ordered_remove(&o.targets, i)
		return
	}
}

resize_disconnect :: proc(o: ^Resize_Observer) {clear(&o.targets)}

resize_observer_destroy :: proc(o: ^Resize_Observer) {
	if o == nil do return
	d := o.doc
	if i, ok := slice.linear_search(d.resize_observers[:], o); ok do ordered_remove(&d.resize_observers, i)
	resize_observer_free(o)
}

@(private)
resize_observer_free :: proc(o: ^Resize_Observer) {
	delete(o.targets)
	free(o, o.doc.allocator)
}

// Calls the observers whose targets changed. True when any ran.
@(private)
resize_observers_run :: proc(d: ^Document) -> (ran: bool) {
	if len(d.resize_observers) == 0 do return false
	list := slice.clone(d.resize_observers[:], context.temp_allocator)
	for o in list {
		if !slice.contains(d.resize_observers[:], o) do continue
		entries := make([dynamic]Resize_Entry, 0, 4, context.temp_allocator)
		for &t in o.targets {
			w, h, bw, bh: f64
			if has_box(t.el) {
				bw, bh = t.el.w, t.el.h
				w, h = content_size(t.el)
			}
			x, y := t.border_box ? bw : w, t.border_box ? bh : h
			if x == t.w && y == t.h do continue
			first := t.w < 0
			t.w, t.h = x, y
			if first && x == 0 && y == 0 && !is_connected(t.el) do continue
			append(&entries, Resize_Entry{t.el, w, h, bw, bh})
		}
		if len(entries) == 0 do continue
		ran = true
		o.call(o.data, entries[:])
	}
	return
}

// ---- intersection ----

Intersection_Entry :: struct {
	target:       ^Element,
	intersecting: bool,
	ratio:        f64,
	bounds:       Box, // boundingClientRect
	visible:      Box, // intersectionRect
	root:         Box, // rootBounds
	time:         f64,
}

Intersection_Options :: struct {
	root:       ^Element, // nil = viewport
	margin:     [4]f64, // rootMargin in pixels: top, right, bottom, left
	thresholds: []f64, // nil = {0}
}

@(private = "file")
Intersection_Target :: struct { el: ^Element, step: int } // step -1 = never reported

// Fields are read-only for users.
Intersection_Observer :: struct {
	doc:        ^Document,
	data:       rawptr,
	call:       proc(data: rawptr, entries: []Intersection_Entry),
	options:    Intersection_Options,
	thresholds: []f64, // owned, ascending
	targets:    [dynamic]Intersection_Target,
}

intersection_observer_create :: proc(d: ^Document, options: Intersection_Options, data: rawptr, call: proc(data: rawptr, entries: []Intersection_Entry)) -> ^Intersection_Observer {
	o := new(Intersection_Observer, d.allocator)
	o.doc, o.data, o.call, o.options = d, data, call, options
	o.thresholds = slice.clone(len(options.thresholds) == 0 ? []f64{0} : options.thresholds, d.allocator)
	slice.sort(o.thresholds)
	o.targets.allocator = d.allocator
	if options.root != nil do rare_get(options.root)
	append(&d.intersection_observers, o)
	return o
}

intersection_observe :: proc(o: ^Intersection_Observer, el: ^Element) {
	for t in o.targets do if t.el == el do return
	rare_get(el)
	append(&o.targets, Intersection_Target{el, -1})
	request_frame(o.doc)
}

intersection_unobserve :: proc(o: ^Intersection_Observer, el: ^Element) {
	for t, i in o.targets do if t.el == el {
		ordered_remove(&o.targets, i)
		return
	}
}

intersection_disconnect :: proc(o: ^Intersection_Observer) {clear(&o.targets)}

intersection_observer_destroy :: proc(o: ^Intersection_Observer) {
	if o == nil do return
	d := o.doc
	if i, ok := slice.linear_search(d.intersection_observers[:], o); ok do ordered_remove(&d.intersection_observers, i)
	intersection_observer_free(o)
}

@(private)
intersection_observer_free :: proc(o: ^Intersection_Observer) {
	delete(o.thresholds, o.doc.allocator)
	delete(o.targets)
	free(o, o.doc.allocator)
}

@(private = "file")
padding_box_in_viewport :: proc(n: ^Node) -> Box {
	return matrix_box(viewport_matrix(n), {n.bord[3], n.bord[0], n.w - n.bord[1] - n.bord[3] - n.bar_w, n.h - n.bord[0] - n.bord[2] - n.bar_h})
}

@(private)
intersection_observers_run :: proc(d: ^Document) {
	if len(d.intersection_observers) == 0 do return
	list := slice.clone(d.intersection_observers[:], context.temp_allocator)
	for o in list {
		if !slice.contains(d.intersection_observers[:], o) do continue
		root := Box{0, 0, d.width, d.height}
		if r := o.options.root; r != nil do root = has_box(r) ? padding_box_in_viewport(r) : {}
		m := o.options.margin
		root = {root.x - m[3], root.y - m[0], root.w + m[1] + m[3], root.h + m[0] + m[2]}
		entries := make([dynamic]Intersection_Entry, 0, 4, context.temp_allocator)
		for &t in o.targets {
			e := Intersection_Entry{target = t.el, root = root, time = d.frame_time}
			if has_box(t.el) && (o.options.root == nil || contains_composed(o.options.root, t.el)) {
				e.bounds = get_bounding_client_rect(t.el)
				v := e.bounds
				touching := true
				clip :: proc(v: ^Box, c: Box) -> bool {
					x0, y0 := max(v.x, c.x), max(v.y, c.y)
					x1, y1 := min(v.x + v.w, c.x + c.w), min(v.y + v.h, c.y + c.h)
					if x1 < x0 || y1 < y0 do return false
					v^ = {x0, y0, x1 - x0, y1 - y0}
					return true
				}
				for p := t.el.cb; p != nil && p.kind == .Element && p != o.options.root; p = p.cb {
					if p.style != nil && clips(p.style) && !clip(&v, padding_box_in_viewport(p)) {
						touching = false
						break
					}
				}
				if touching do touching = clip(&v, root)
				if touching {
					e.intersecting = true
					e.visible = v
					area := e.bounds.w * e.bounds.h
					e.ratio = area > 0 ? min(v.w * v.h / area, 1) : 1
				}
			}
			step := 0
			if e.intersecting {
				step = 1
				for x, i in o.thresholds do if e.ratio >= x do step = i + 2
			}
			if step == t.step do continue
			t.step = step
			e.intersecting = e.intersecting && (o.thresholds[0] == 0 || e.ratio >= o.thresholds[0])
			append(&entries, e)
		}
		if len(entries) > 0 do o.call(o.data, entries[:])
	}
}

// ---- mutation ----

Mutation_Kind :: enum u8 { Child_List, Attributes, Character_Data }

// Nodes in `added` and `removed` may be destroyed by the time of the callback: compare them, do not read them, unless you
// retain them.
Mutation_Record :: struct {
	kind:           Mutation_Kind,
	target:         ^Node,
	added, removed: []^Node,
	previous, next: ^Node,
	attribute:      Atom,
	old_value:      string,
}

Mutation_Options :: struct {
	child_list, attributes, character_data, subtree: bool,
	attribute_filter: []string, // implies attributes
}

@(private = "file")
Mutation_Target :: struct { node: ^Node, options: Mutation_Options, filter: []Atom }

// Fields are read-only for users.
Mutation_Observer :: struct {
	doc:     ^Document,
	data:    rawptr,
	call:    proc(data: rawptr, records: []Mutation_Record),
	targets: [dynamic]Mutation_Target,
	records: [dynamic]Mutation_Record,
}

mutation_observer_create :: proc(d: ^Document, data: rawptr, call: proc(data: rawptr, records: []Mutation_Record)) -> ^Mutation_Observer {
	o := new(Mutation_Observer, d.allocator)
	o.doc, o.data, o.call = d, data, call
	o.targets.allocator = d.allocator
	o.records.allocator = d.allocator
	append(&d.mutation_observers, o)
	return o
}

mutation_observe :: proc(o: ^Mutation_Observer, n: ^Node, options: Mutation_Options) {
	mutation_unobserve(o, n)
	rare_get(n)
	filter := make([]Atom, len(options.attribute_filter), context.temp_allocator)
	for a, i in options.attribute_filter do filter[i] = atom(a)
	t := Mutation_Target{n, options, intern_list(filter)}
	t.options.attribute_filter = nil
	if len(filter) > 0 do t.options.attributes = true
	append(&o.targets, t)
}

@(private = "file")
mutation_unobserve :: proc(o: ^Mutation_Observer, n: ^Node) {
	for t, i in o.targets do if t.node == n {
		ordered_remove(&o.targets, i)
		return
	}
}

mutation_disconnect :: proc(o: ^Mutation_Observer) {
	clear(&o.targets)
	records_free(o, o.records[:])
	clear(&o.records)
}

// observer.takeRecords(): drops the pending records and returns how many there were.
mutation_discard_records :: proc(o: ^Mutation_Observer) -> int {
	n := len(o.records)
	records_free(o, o.records[:])
	clear(&o.records)
	return n
}

mutation_observer_destroy :: proc(o: ^Mutation_Observer) {
	if o == nil do return
	d := o.doc
	if i, ok := slice.linear_search(d.mutation_observers[:], o); ok do ordered_remove(&d.mutation_observers, i)
	mutation_observer_free(o)
}

@(private = "file")
records_free :: proc(o: ^Mutation_Observer, records: []Mutation_Record) {
	for r in records {
		delete(r.added, o.doc.allocator)
		delete(r.removed, o.doc.allocator)
		delete(r.old_value, o.doc.allocator)
	}
}

@(private)
mutation_observer_free :: proc(o: ^Mutation_Observer) {
	records_free(o, o.records[:])
	delete(o.records)
	delete(o.targets)
	free(o, o.doc.allocator)
}

@(private = "file")
watches :: proc(o: ^Mutation_Observer, n: ^Node, kind: Mutation_Kind, attribute: Atom) -> bool {
	for t in o.targets {
		if t.node != n && !(t.options.subtree && contains(t.node, n)) do continue
		switch kind {
		case .Child_List: if t.options.child_list do return true
		case .Character_Data: if t.options.character_data do return true
		case .Attributes: if t.options.attributes && (len(t.filter) == 0 || slice.contains(t.filter, attribute)) do return true
		}
	}
	return false
}

@(private = "file")
record :: proc(d: ^Document, r: Mutation_Record) {
	for o in d.mutation_observers do if watches(o, r.target, r.kind, r.attribute) {
		c := r
		c.added = slice.clone(r.added, d.allocator)
		c.removed = slice.clone(r.removed, d.allocator)
		c.old_value = strings.clone(r.old_value, d.allocator)
		append(&o.records, c)
		request_frame(d)
	}
}

@(private)
notify_children :: proc(p: ^Node, added, removed: []^Node, prev, next: ^Node) {
	record(p.doc, {kind = .Child_List, target = p, added = added, removed = removed, previous = prev, next = next})
}
@(private)
notify_text :: proc(n: ^Node) {record(n.doc, {kind = .Character_Data, target = n})}
@(private)
notify_attribute :: proc(n: ^Node, name: Atom, old: string) {
	if len(n.doc.mutation_observers) > 0 do record(n.doc, {kind = .Attributes, target = n, attribute = name, old_value = old})
}

// Delivers pending records. True when any observer ran.
@(private)
mutation_observers_run :: proc(d: ^Document) -> (ran: bool) {
	if len(d.mutation_observers) == 0 do return false
	list := slice.clone(d.mutation_observers[:], context.temp_allocator)
	for o in list {
		if !slice.contains(d.mutation_observers[:], o) || len(o.records) == 0 do continue
		records := slice.clone(o.records[:], context.temp_allocator)
		clear(&o.records)
		ran = true
		o.call(o.data, records)
		for r in records {
			delete(r.added, d.allocator)
			delete(r.removed, d.allocator)
			delete(r.old_value, d.allocator)
		}
	}
	return
}

// `n` dies. Observed nodes always have rare data, so this runs for all of them.
@(private)
observers_forget :: proc(d: ^Document, n: ^Node) {
	for o in d.resize_observers do resize_unobserve(o, n)
	for o in d.intersection_observers {
		intersection_unobserve(o, n)
		if o.options.root == n do o.options.root = nil
	}
	for o in d.mutation_observers {
		mutation_unobserve(o, n)
		for i := len(o.records) - 1; i >= 0; i -= 1 do if o.records[i].target == n {
			records_free(o, o.records[i:i + 1])
			ordered_remove(&o.records, i)
		}
	}
}
