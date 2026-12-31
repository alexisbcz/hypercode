// Ported from pierre/packages/diffs/src/managers/ResizeManager.ts (Apache-2.0)
// Upstream shares one observer between all managers and sorts its entries by manager. Here every manager owns one, which
// gives the same grouping.
package diffs

import "core:math"
import "hc:base"
import "hc:dom"

Resize_Column_Variables :: enum u8 {Apply, Measure}

Resize_Setup_Options :: struct {
	disable_annotations: bool,
	column_variables:    Resize_Column_Variables,
}

// Observes the code columns, to publish their widths as CSS variables, and the annotations of a split view, to give both
// halves of a pair the same height. The zero value is ready; the struct must not move between setup and clean_up.
Resize_Manager :: struct {
	observer:    rawptr, // of dom, which does not export the type
	codes:       [dynamic]^Observed_Grid_Nodes,
	annotations: [dynamic]^Observed_Annotation_Nodes,
}

resize_manager_setup :: proc(m: ^Resize_Manager, pre: ^dom.Element, options: Resize_Setup_Options) {
	if m.observer == nil do m.observer = dom.resize_observer_create(pre.doc, m, handle_entries)
	apply := options.column_variables == .Apply
	code_tag := dom.atom("code")
	old_codes, old_annotations := m.codes, m.annotations
	m.codes = make([dynamic]^Observed_Grid_Nodes, 0, 2, old_codes.allocator.procedure != nil ? old_codes.allocator : context.allocator)
	m.annotations = make([dynamic]^Observed_Annotation_Nodes, m.codes.allocator)
	defer {
		delete(old_codes)
		delete(old_annotations)
	}

	for element := dom.first_element(pre); element != nil && len(m.codes) < 2; element = dom.next_element(element) {
		if element.tag != code_tag do continue
		number := dom.first_element(element)
		item: ^Observed_Grid_Nodes
		for old, i in old_codes do if old.code_element == element {
			item = old
			unordered_remove(&old_codes, i)
			break
		}
		if item != nil {
			if item.number_element != number {
				unobserve(m, item.number_element)
				item.number_element = retain(number)
				if number != nil do dom.resize_observe(auto_cast m.observer, number)
				item.number_width = 0
			}
			if item.apply_column_variables != apply {
				item.apply_column_variables = apply
				if apply do apply_variables(item, true, true)
				else do remove_variables(item.code_element)
			}
		} else {
			item = new(Observed_Grid_Nodes, m.codes.allocator)
			item^ = {code_element = retain(element), number_element = retain(number), apply_column_variables = apply}
			dom.resize_observe(auto_cast m.observer, element)
			if number != nil do dom.resize_observe(auto_cast m.observer, number)
		}
		append(&m.codes, item)
	}

	if len(m.codes) > 1 && !options.disable_annotations do pair_annotations(m, pre, &old_annotations)

	for item in old_codes {
		if dom.is_connected(item.code_element) do remove_variables(item.code_element)
		free_code(m, item)
	}
	// A row whose annotation content was rewritten keeps its container, which a new item now owns, so only containers that no
	// item uses lose their paired height.
	for item in old_annotations {
		stale: for container in ([2]^dom.Element{item.column1.container, item.column2.container}) {
			if !dom.is_connected(container) do continue
			for used in m.annotations do if used.column1.container == container || used.column2.container == container do continue stale
			dom.style_remove_property(container, "--diffs-annotation-min-height")
		}
		free_annotation(m, item)
	}
}

resize_manager_clean_up :: proc(m: ^Resize_Manager) {
	for item in m.codes do free_code(m, item)
	for item in m.annotations do free_annotation(m, item)
	delete(m.codes)
	delete(m.annotations)
	dom.resize_observer_destroy(auto_cast m.observer)
	m^ = {}
}

@(private = "file")
pair_annotations :: proc(m: ^Resize_Manager, pre: ^dom.Element, old_annotations: ^[dynamic]^Observed_Annotation_Nodes) {
	Pair :: struct {
		key:        string,
		containers: [2]^dom.Element,
		count:      int,
	}
	pairs := make([dynamic]Pair, context.temp_allocator)
	for element in dom.query_all(pre, `[data-line-annotation*=","]`) {
		key, _ := dom.get_attribute(element, "data-line-annotation")
		at := -1
		for p, i in pairs do if p.key == key do at = i
		if at < 0 {
			at = len(pairs)
			append(&pairs, Pair{key = key})
		}
		p := &pairs[at]
		if p.count < 2 do p.containers[p.count] = element
		p.count += 1
	}

	// Measure every height first and write the styles after, so that setup does not lay out once for every pair.
	Update :: struct {
		item:   ^Observed_Annotation_Nodes,
		height: f64,
	}
	updates := make([dynamic]Update, context.temp_allocator)
	for p in pairs {
		if p.count != 2 do continue
		children := [2]^dom.Element{dom.first_element(p.containers[0]), dom.first_element(p.containers[1])}
		if children[0] == nil || children[1] == nil do continue
		heights := [2]f64{dom.get_bounding_client_rect(children[0]).h, dom.get_bounding_client_rect(children[1]).h}
		item: ^Observed_Annotation_Nodes
		for old, i in old_annotations do if old.column1.child == children[0] && old.column2.child == children[1] {
			item = old
			unordered_remove(old_annotations, i)
			break
		}
		if item != nil {
			// A row patched in place keeps its elements, so a height the render changed is applied in this frame rather than
			// when the observer reports it.
			if item.column1.child_height == heights[0] && item.column2.child_height == heights[1] {
				append(&m.annotations, item)
				continue
			}
			item.column1.child_height, item.column2.child_height = heights[0], heights[1]
		} else {
			item = new(Observed_Annotation_Nodes, m.annotations.allocator)
			item.column1 = {retain(p.containers[0]), retain(children[0]), heights[0]}
			item.column2 = {retain(p.containers[1]), retain(children[1]), heights[1]}
			for child in children do dom.resize_observe(auto_cast m.observer, child, border_box = true)
		}
		append(&m.annotations, item)
		append(&updates, Update{item, max(heights[0], heights[1])})
	}
	for u in updates do apply_height(u.item, u.height)
}

// Elements are retained while they are observed: a freed node could otherwise be reused for another element.
@(private = "file")
retain :: proc(el: ^dom.Element) -> ^dom.Element {
	if el != nil do dom.node_retain(el)
	return el
}

@(private = "file")
unobserve :: proc(m: ^Resize_Manager, el: ^dom.Element) {
	if el == nil do return
	dom.resize_unobserve(auto_cast m.observer, el)
	dom.node_release(el)
}

@(private = "file")
free_code :: proc(m: ^Resize_Manager, item: ^Observed_Grid_Nodes) {
	unobserve(m, item.number_element)
	unobserve(m, item.code_element)
	free(item, m.codes.allocator)
}

@(private = "file")
free_annotation :: proc(m: ^Resize_Manager, item: ^Observed_Annotation_Nodes) {
	unobserve(m, item.column1.child)
	unobserve(m, item.column2.child)
	dom.node_release(item.column1.container)
	dom.node_release(item.column2.container)
	free(item, m.annotations.allocator)
}

@(private = "file")
handle_entries :: proc(data: rawptr, entries: []dom.Resize_Entry) {
	m := (^Resize_Manager)(data)
	for item in m.annotations {
		changed := false
		for e in entries {
			if e.target == item.column1.child do item.column1.child_height, changed = e.border_height, true
			else if e.target == item.column2.child do item.column2.child_height, changed = e.border_height, true
		}
		if changed do apply_height(item, max(item.column1.child_height, item.column2.child_height))
	}
	for item in m.codes {
		code_width, number_width := item.code_width, item.number_width
		for e in entries {
			if e.target == item.code_element {
				width := math.floor(e.content_width)
				code_width = width > 0 ? width : nil
			}
			else if e.target == item.number_element do number_width = max(math.ceil(e.content_width), 0)
		}
		code_changed, number_changed := code_width != item.code_width, number_width != item.number_width
		if !code_changed && !number_changed do continue
		item.code_width, item.number_width = code_width, number_width
		if item.apply_column_variables do apply_variables(item, code_changed, number_changed)
	}
}

@(private = "file")
apply_height :: proc(item: ^Observed_Annotation_Nodes, height: f64) {
	if height == item.current_height do return
	item.current_height = max(height, 0)
	value := px_text(max(height, 0))
	dom.style_set_property(item.column1.container, "--diffs-annotation-min-height", value)
	dom.style_set_property(item.column2.container, "--diffs-annotation-min-height", value)
}

@(private = "file")
apply_variables :: proc(item: ^Observed_Grid_Nodes, code_changed, number_changed: bool) {
	set :: proc(el: ^dom.Element, name: string, width: f64) {
		dom.style_set_property(el, name, width > 0 ? px_text(width) : "auto")
	}
	code_width, has_code_width := item.code_width.?
	if code_changed do set(item.code_element, "--diffs-column-width", code_width)
	if number_changed do set(item.code_element, "--diffs-column-number-width", item.number_width)
	if code_changed || has_code_width do set(item.code_element, "--diffs-column-content-width", code_width - item.number_width)
}

@(private = "file")
remove_variables :: proc(code: ^dom.Element) {
	dom.style_remove_property(code, "--diffs-column-content-width")
	dom.style_remove_property(code, "--diffs-column-number-width")
	dom.style_remove_property(code, "--diffs-column-width")
}
