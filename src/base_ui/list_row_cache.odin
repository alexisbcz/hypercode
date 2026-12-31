// Ported from vscode/src/vs/base/browser/ui/list/rowCache.ts (MIT)
package base_ui

import "hc:dom"

// Lives until the cache is destroyed. The last fields remember what is in the DOM, to skip writes that change nothing.
@(private)
List_Row :: struct {
	dom_node:        ^dom.Element, // retained
	renderer:        int, // index in List_Row_Cache.renderers
	template_data:   rawptr,
	pending_removal: bool, // released in the running transaction, still in the DOM
	index:           int, // -1 = not written
	set_size:        int,
	pos_in_set:      int,
	is_last:         i8, // -1 = not written
	draggable:       i8,
	has_dom_id:      bool,
}

@(private)
List_Row_Cache :: struct {
	renderers: []List_Renderer, // borrowed
	free:      [][dynamic]^List_Row, // for each renderer
	pending:   [dynamic]^List_Row,
	depth:     int, // of transactions
}

@(private)
list_row_cache_init :: proc(c: ^List_Row_Cache, renderers: []List_Renderer) {
	c^ = {renderers = renderers}
	c.free = make([][dynamic]^List_Row, len(renderers), ui_heap())
	for &rows in c.free do rows.allocator = ui_heap()
	c.pending.allocator = ui_heap()
}

@(private)
list_row_dispose :: proc(c: ^List_Row_Cache, row: ^List_Row) {
	r := c.renderers[row.renderer]
	r.dispose_template(r.data, row.template_data)
	ui_release_node(cast(^^dom.Node)&row.dom_node)
	free(row, ui_heap())
}

@(private)
list_row_cache_destroy :: proc(c: ^List_Row_Cache) {
	for rows in c.free {
		for row in rows do list_row_dispose(c, row)
		delete(rows)
	}
	delete(c.free, ui_heap())
	delete(c.pending)
}

// A released row of the same renderer, or a new one. `is_stale`: its node is still in the DOM, at an old position.
@(private)
list_row_cache_alloc :: proc(c: ^List_Row_Cache, doc: ^dom.Document, renderer: int) -> (row: ^List_Row, is_stale: bool) {
	if len(c.free[renderer]) > 0 {
		row = pop(&c.free[renderer])
		if row.pending_removal {
			row.pending_removal = false
			is_stale = true
			for p, i in c.pending do if p == row {
				unordered_remove(&c.pending, i)
				break
			}
		}
		return
	}
	row = new(List_Row, ui_heap())
	row.dom_node = dom.node_retain(emmet(doc, ".monaco-list-row"))
	row.renderer = renderer
	row.index, row.set_size, row.pos_in_set, row.is_last, row.draggable = -1, min(int), min(int), -1, -1
	r := c.renderers[renderer]
	row.template_data = r.render_template(r.data, row.dom_node)
	return
}

@(private)
list_row_cache_release :: proc(c: ^List_Row_Cache, row: ^List_Row) {
	if c.depth > 0 {
		if !row.pending_removal {
			row.pending_removal = true
			append(&c.pending, row)
		}
	} else {
		remove_node(row)
	}
	append(&c.free[row.renderer], row)
}

@(private = "file")
remove_node :: proc(row: ^List_Row) {
	dom.remove_class(row.dom_node, "scrolling")
	if row.dom_node.parent != nil do dom.remove(row.dom_node)
}

// Between these, a row that is released and allocated again stays in the DOM.
@(private)
list_row_cache_begin :: proc(c: ^List_Row_Cache) {c.depth += 1}
@(private)
list_row_cache_end :: proc(c: ^List_Row_Cache) {
	c.depth -= 1
	if c.depth > 0 do return
	for row in c.pending {
		row.pending_removal = false
		remove_node(row)
	}
	clear(&c.pending)
}
