// Ported from vscode/src/vs/editor/browser/view/viewLayer.ts (MIT)
//
// Rows are nodes, not HTML: new rows are built in one dom.Builder and enter the document in one step, a changed row is replaced on its
// own and every other row only gets a new position. Upstream drops lines and rows for the garbage collector; here a line that leaves the
// collection is destroyed together with its row.
package editor_browser

import "base:runtime"
import "hc:dom"
import ec "hc:editor_common"

// What a collection needs to know about its lines. `T` is usually a pointer.
Line_Operations :: struct($T: typeid) {
	data:               rawptr,
	create_line:        proc(data: rawptr) -> T,
	destroy_line:       proc(line: T), // not its row; may be nil
	on_content_changed: proc(line: ^T),
	on_tokens_changed:  proc(line: ^T),
	// Only for Visible_Lines_Collection.
	get_dom_node:       proc(line: T) -> ^dom.Element,
	set_dom_node:       proc(line: T, node: ^dom.Element),
	// Returns false if the row can stay as it is, otherwise builds the new row.
	render_line:        proc(line: T, line_number: int, delta_top, line_height: f64, viewport_data: ^ec.Viewport_Data, b: ^dom.Builder) -> bool,
	layout_line:        proc(line: T, line_number: int, delta_top, line_height: f64),
}

// The lines that are rendered now: consecutive line numbers from `rend_line_number_start`.
Rendered_Lines_Collection :: struct($T: typeid) {
	lines:                  [dynamic]T,
	rend_line_number_start: int,
	ops:                    Line_Operations(T),
}

rendered_lines_collection_init :: proc(c: ^Rendered_Lines_Collection($T), ops: Line_Operations(T)) {
	c^ = {ops = ops, rend_line_number_start = 1}
	c.lines.allocator = runtime.heap_allocator()
}

rendered_lines_collection_destroy :: proc(c: ^Rendered_Lines_Collection($T)) {
	rendered_lines_collection_flush(c)
	delete(c.lines)
	c^ = {}
}

@(private = "file")
destroy_lines :: proc(c: ^Rendered_Lines_Collection($T), lines: []T) {
	if c.ops.destroy_line != nil do for line in lines do c.ops.destroy_line(line)
}

rendered_lines_collection_flush :: proc(c: ^Rendered_Lines_Collection($T)) {
	rendered_lines_collection_set(c, 1, nil)
}

// `_set`: destroys the old lines and takes over the new ones, but copies the slice.
rendered_lines_collection_set :: proc(c: ^Rendered_Lines_Collection($T), rend_line_number_start: int, lines: []T) {
	destroy_lines(c, c.lines[:])
	clear(&c.lines)
	append(&c.lines, ..lines)
	c.rend_line_number_start = rend_line_number_start
}

rendered_lines_collection_get_start_line_number :: proc(c: ^Rendered_Lines_Collection($T)) -> int {return c.rend_line_number_start}

rendered_lines_collection_get_end_line_number :: proc(c: ^Rendered_Lines_Collection($T)) -> int {
	return c.rend_line_number_start + len(c.lines) - 1
}

rendered_lines_collection_get_count :: proc(c: ^Rendered_Lines_Collection($T)) -> int {return len(c.lines)}

rendered_lines_collection_get_line :: proc(c: ^Rendered_Lines_Collection($T), line_number: int) -> T {
	return c.lines[line_number - c.rend_line_number_start]
}

// Takes lines out and returns them, in the temporary allocator. The caller destroys them.
@(private = "file")
splice_out :: proc(c: ^Rendered_Lines_Collection($T), index, count: int) -> []T {
	removed := make([]T, count, context.temp_allocator)
	copy(removed, c.lines[index:index + count])
	remove_range(&c.lines, index, index + count)
	return removed
}

// Returns the lines that were removed. They belong to the caller, the slice is temporary.
rendered_lines_collection_on_lines_deleted :: proc(c: ^Rendered_Lines_Collection($T), delete_from_line_number, delete_to_line_number: int) -> []T {
	if len(c.lines) == 0 do return nil
	start_line_number := rendered_lines_collection_get_start_line_number(c)
	end_line_number := rendered_lines_collection_get_end_line_number(c)

	if delete_to_line_number < start_line_number {
		// deleting above the viewport
		c.rend_line_number_start -= delete_to_line_number - delete_from_line_number + 1
		return nil
	}
	if delete_from_line_number > end_line_number do return nil // deleted below the viewport

	first := max(delete_from_line_number, start_line_number)
	last := min(delete_to_line_number, end_line_number)
	index := first - c.rend_line_number_start
	// Adjust the start for lines deleted above
	if delete_from_line_number < start_line_number do c.rend_line_number_start -= start_line_number - delete_from_line_number
	return splice_out(c, index, max(0, last - first + 1))
}

rendered_lines_collection_on_lines_changed :: proc(c: ^Rendered_Lines_Collection($T), change_from_line_number, change_count: int) -> bool {
	if len(c.lines) == 0 do return false
	from := max(change_from_line_number, rendered_lines_collection_get_start_line_number(c))
	to := min(change_from_line_number + change_count - 1, rendered_lines_collection_get_end_line_number(c))
	for line_number in from ..= to do c.ops.on_content_changed(&c.lines[line_number - c.rend_line_number_start])
	return from <= to
}

// Returns the lines that were pushed out. They belong to the caller, the slice is temporary.
rendered_lines_collection_on_lines_inserted :: proc(c: ^Rendered_Lines_Collection($T), insert_from_line_number, insert_to_line_number: int) -> []T {
	if len(c.lines) == 0 do return nil
	insert_count := insert_to_line_number - insert_from_line_number + 1
	start_line_number := rendered_lines_collection_get_start_line_number(c)
	end_line_number := rendered_lines_collection_get_end_line_number(c)

	if insert_from_line_number <= start_line_number {
		// inserting above the viewport
		c.rend_line_number_start += insert_count
		return nil
	}
	if insert_from_line_number > end_line_number do return nil // inserting below the viewport

	insert_index := insert_from_line_number - c.rend_line_number_start
	if insert_count + insert_from_line_number > end_line_number {
		// insert inside the viewport in such a way that all remaining lines are pushed outside
		return splice_out(c, insert_index, end_line_number - insert_from_line_number + 1)
	}

	// insert inside the viewport, push out some lines, but not all remaining lines
	deleted := splice_out(c, len(c.lines) - insert_count, insert_count)
	resize(&c.lines, len(c.lines) + insert_count)
	copy(c.lines[insert_index + insert_count:], c.lines[insert_index:len(c.lines) - insert_count])
	for &line in c.lines[insert_index:insert_index + insert_count] do line = c.ops.create_line(c.ops.data)
	return deleted
}

rendered_lines_collection_on_tokens_changed :: proc(c: ^Rendered_Lines_Collection($T), ranges: []ec.Line_Number_Range) -> bool {
	if len(c.lines) == 0 do return false
	start_line_number := rendered_lines_collection_get_start_line_number(c)
	end_line_number := rendered_lines_collection_get_end_line_number(c)
	notified_someone := false
	for r in ranges {
		for line_number in max(start_line_number, r.from_line_number) ..= min(end_line_number, r.to_line_number) {
			c.ops.on_tokens_changed(&c.lines[line_number - c.rend_line_number_start])
			notified_someone = true
		}
	}
	return notified_someone
}

// ---------------------------------------------------------------------------------------------------------------------

// Rendered lines with a row each in `dom_node`. The node is created here; whoever owns the collection inserts and destroys it.
Visible_Lines_Collection :: struct($T: typeid) {
	dom_node:         ^dom.Element,
	lines_collection: Rendered_Lines_Collection(T),
	ctx:              ^ec.View_Context, // borrowed
}

visible_lines_collection_init :: proc(c: ^Visible_Lines_Collection($T), ctx: ^ec.View_Context, doc: ^dom.Document, ops: Line_Operations(T)) {
	c.ctx = ctx
	c.dom_node = vp_div(doc, "view-layer")
	dom.style_set(c.dom_node, .Position, "absolute")
	vp_set_presentation(c.dom_node)
	rendered_lines_collection_init(&c.lines_collection, ops)
}

visible_lines_collection_destroy :: proc(c: ^Visible_Lines_Collection($T)) {
	rendered_lines_collection_destroy(&c.lines_collection)
	vp_destroy_node(&c.dom_node)
}

// ---- begin view event handlers

visible_lines_collection_on_configuration_changed :: proc(c: ^Visible_Lines_Collection($T), e: ec.View_Configuration_Changed_Event) -> bool {
	return ec.view_configuration_changed_event_has_changed(e, .Layout_Info)
}

// The rows stay until the next render, which replaces them all.
visible_lines_collection_on_flushed :: proc(c: ^Visible_Lines_Collection($T), _: ec.View_Flushed_Event) -> bool {
	rendered_lines_collection_flush(&c.lines_collection)
	return true
}

visible_lines_collection_on_lines_changed :: proc(c: ^Visible_Lines_Collection($T), e: ec.View_Lines_Changed_Event) -> bool {
	return rendered_lines_collection_on_lines_changed(&c.lines_collection, e.from_line_number, e.count)
}

@(private = "file")
destroy_lines_and_rows :: proc(c: ^Visible_Lines_Collection($T), lines: []T) {
	ops := &c.lines_collection.ops
	for line in lines do if node := ops.get_dom_node(line); node != nil do dom.destroy(node)
	destroy_lines(&c.lines_collection, lines)
}

visible_lines_collection_on_lines_deleted :: proc(c: ^Visible_Lines_Collection($T), e: ec.View_Lines_Deleted_Event) -> bool {
	destroy_lines_and_rows(c, rendered_lines_collection_on_lines_deleted(&c.lines_collection, e.from_line_number, e.to_line_number))
	return true
}

visible_lines_collection_on_lines_inserted :: proc(c: ^Visible_Lines_Collection($T), e: ec.View_Lines_Inserted_Event) -> bool {
	destroy_lines_and_rows(c, rendered_lines_collection_on_lines_inserted(&c.lines_collection, e.from_line_number, e.to_line_number))
	return true
}

visible_lines_collection_on_scroll_changed :: proc(c: ^Visible_Lines_Collection($T), e: ec.View_Scroll_Changed_Event) -> bool {
	return e.scroll_top_changed
}

visible_lines_collection_on_tokens_changed :: proc(c: ^Visible_Lines_Collection($T), e: ec.View_Tokens_Changed_Event) -> bool {
	return rendered_lines_collection_on_tokens_changed(&c.lines_collection, e.ranges)
}

visible_lines_collection_on_zones_changed :: proc(c: ^Visible_Lines_Collection($T), _: ec.View_Zones_Changed_Event) -> bool {
	return true
}

// ---- end view event handlers

visible_lines_collection_get_start_line_number :: proc(c: ^Visible_Lines_Collection($T)) -> int {
	return rendered_lines_collection_get_start_line_number(&c.lines_collection)
}

visible_lines_collection_get_end_line_number :: proc(c: ^Visible_Lines_Collection($T)) -> int {
	return rendered_lines_collection_get_end_line_number(&c.lines_collection)
}

visible_lines_collection_get_visible_line :: proc(c: ^Visible_Lines_Collection($T), line_number: int) -> T {
	return rendered_lines_collection_get_line(&c.lines_collection, line_number)
}

// `ViewLayerRenderer`: brings the rows in line with the viewport.
visible_lines_collection_render_lines :: proc(c: ^Visible_Lines_Collection($T), viewport_data: ^ec.Viewport_Data) {
	lc := &c.lines_collection
	ops := &lc.ops
	start_line_number, stop_line_number := viewport_data.start_line_number, viewport_data.end_line_number
	delta_top := viewport_data.relative_vertical_offset

	if rendered_lines_collection_get_end_line_number(lc) < start_line_number || stop_line_number < lc.rend_line_number_start {
		// There is no overlap whatsoever
		rendered_lines_collection_flush(lc)
		lc.rend_line_number_start = start_line_number
		for _ in start_line_number ..= stop_line_number do append(&lc.lines, ops.create_line(ops.data))
		finish_rendering(c, true, viewport_data)
		return
	}

	// Update lines which will remain untouched
	for line_number in max(start_line_number, lc.rend_line_number_start) ..= min(stop_line_number, rendered_lines_collection_get_end_line_number(lc)) {
		line := lc.lines[line_number - lc.rend_line_number_start]
		ops.layout_line(line, line_number, delta_top[line_number - start_line_number], ec.view_layout_get_line_height_for_line_number(c.ctx.view_layout, line_number))
	}

	if lc.rend_line_number_start > start_line_number {
		// Insert lines before
		count := lc.rend_line_number_start - start_line_number
		old := len(lc.lines)
		resize(&lc.lines, old + count)
		copy(lc.lines[count:], lc.lines[:old])
		for &line in lc.lines[:count] do line = ops.create_line(ops.data)
	} else if lc.rend_line_number_start < start_line_number {
		// Remove lines before
		destroy_lines_and_rows(c, splice_out(lc, 0, min(len(lc.lines), start_line_number - lc.rend_line_number_start)))
	}
	lc.rend_line_number_start = start_line_number

	want := stop_line_number - start_line_number + 1
	if have := len(lc.lines); have < want {
		// Insert lines after
		for _ in have ..< want do append(&lc.lines, ops.create_line(ops.data))
	} else if have > want {
		// Remove lines after
		destroy_lines_and_rows(c, splice_out(lc, want, have - want))
	}
	finish_rendering(c, false, viewport_data)
}

@(private = "file")
finish_rendering :: proc(c: ^Visible_Lines_Collection($T), dom_node_is_empty: bool, viewport_data: ^ec.Viewport_Data) {
	lc := &c.lines_collection
	ops := &lc.ops
	doc := c.dom_node.doc
	delta_top := viewport_data.relative_vertical_offset
	start := lc.rend_line_number_start

	was_new := make([dynamic]T, 0, len(lc.lines), context.temp_allocator)
	is_new := make([]bool, len(lc.lines), context.temp_allocator)
	b := dom.build_begin(doc)
	for line, i in lc.lines {
		if ops.get_dom_node(line) != nil do continue
		line_height := ec.view_layout_get_line_height_for_line_number(c.ctx.view_layout, start + i)
		if !ops.render_line(line, start + i, delta_top[i], line_height, viewport_data, &b) do continue
		append(&was_new, line)
		is_new[i] = true
	}
	if len(was_new) > 0 {
		rows := dom.build_replace_children(&b, c.dom_node) if dom_node_is_empty else dom.build_append_to(&b, c.dom_node)
		for row, i in rows do ops.set_dom_node(was_new[i], row)
		b = dom.build_begin(doc)
	}

	for line, i in lc.lines {
		if is_new[i] do continue
		line_height := ec.view_layout_get_line_height_for_line_number(c.ctx.view_layout, start + i)
		if !ops.render_line(line, start + i, delta_top[i], line_height, viewport_data, &b) do continue
		row := dom.build_replace_node(&b, ops.get_dom_node(line))
		ops.set_dom_node(line, row[0])
		b = dom.build_begin(doc)
	}
	dom.build_abort(&b)
}
