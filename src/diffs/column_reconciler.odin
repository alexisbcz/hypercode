// Ported from pierre/packages/diffs/src/dom/ColumnReconciler.ts (Apache-2.0)
// Keeps a code column's gutter and content children in step with a list of row specs, by key. A reconcile walks the specs
// once against the children: rows whose key is gone are removed, missing rows are inserted in contiguous runs, rows that
// moved are moved, and rows whose cell ids changed are rewritten in place. A row with the same ids as last time is not
// touched, so the layout's memoization decides the cost.
package diffs

import "base:runtime"
import "core:strings"
import "hc:dom"

// One row on screen and the cell ids it was last written from.
@(private)
Reconciled_Row :: struct {
	gutter:     ^dom.Element,
	content:    ^dom.Element,
	gutter_id:  u64,
	content_id: u64,
}

// Owned by the component that owns the code element. Does not own the elements.
Column_Reconciler :: struct {
	gutter:   ^dom.Element,
	content:  ^dom.Element,
	rows:     map[Row_Key]Reconciled_Row,
	keys:     map[^dom.Element]Row_Key, // by content cell
	has_rows: bool,
}

Reconcile_Result :: struct {
	changed:          bool, // a row was inserted or rewritten
	// A row that is not a line changed: the managers pair and measure annotation rows.
	changed_non_line: bool,
	// Rows were created. They carry no attributes set from outside, such as the selection marks.
	attributes_reset: bool,
	// Anything mounted inside a gutter cell from outside, such as the gutter utility, is gone from it.
	gutter_rewritten: bool,
}

// Attributes the managers put on cells; a rewrite keeps them.
@(private = "file", rodata)
EXTERNAL_ATTRIBUTES := [?]string{"data-selected-line", "data-hovered", "data-editor-active-line", "style"}

column_reconciler_init :: proc(r: ^Column_Reconciler, gutter, content: ^dom.Element) {
	column_reconciler_destroy(r)
	r^ = {gutter = gutter, content = content}
	r.rows.allocator = runtime.heap_allocator()
	r.keys.allocator = runtime.heap_allocator()
}

column_reconciler_destroy :: proc(r: ^Column_Reconciler) {
	delete(r.rows)
	delete(r.keys)
	r^ = {}
}

// Writes every row.
column_reconciler_replace_all :: proc(r: ^Column_Reconciler, specs: []Row_Spec) {
	clear(&r.rows)
	clear(&r.keys)
	dom.clear_children(r.gutter)
	dom.clear_children(r.content)
	insert_run(r, specs, nil, nil)
	r.has_rows = true
}

// The elements of the row with this key, if it is on screen.
column_reconciler_element_for :: proc(r: ^Column_Reconciler, key: Row_Key) -> (gutter, content: ^dom.Element, ok: bool) {
	row := r.rows[key] or_return
	return row.gutter, row.content, true
}

// Removes the rows whose keys are not in `specs`, ahead of a reconcile with the same specs. Called for every column before
// any column takes new rows, so the columns of a split view shrink together.
column_reconciler_remove_stale :: proc(r: ^Column_Reconciler, specs: []Row_Spec) {
	if !r.has_rows do return
	keep := make(map[Row_Key]struct{}, len(specs), context.temp_allocator)
	for spec in specs do keep[spec.key] = {}
	stale := make([dynamic]Row_Key, context.temp_allocator)
	for key in r.rows do if (key not_in keep) do append(&stale, key)
	for key in stale do drop_row(r, key)
}

// Brings the columns in step with `specs`.
column_reconciler_reconcile :: proc(r: ^Column_Reconciler, specs: []Row_Spec) -> (result: Reconcile_Result) {
	if !r.has_rows {
		column_reconciler_replace_all(r, specs)
		return {true, true, true, true}
	}
	next_keys := make(map[Row_Key]struct{}, len(specs), context.temp_allocator)
	for spec in specs {
		assert(spec.key not_in next_keys, "Column_Reconciler: duplicate row key")
		next_keys[spec.key] = {}
	}

	cursor := dom.first_element(r.content)
	gutter_cursor := dom.first_element(r.gutter)
	pending := 0 // start of the run of missing rows, specs[pending:i]
	for &spec, i in specs {
		for cursor != nil && (r.keys[cursor] not_in next_keys) {
			next, next_gutter := dom.next_element(cursor), dom.next_element(gutter_cursor)
			drop_row(r, r.keys[cursor])
			cursor, gutter_cursor = next, next_gutter
		}
		existing, found := &r.rows[spec.key]
		if !found do continue
		if pending < i {
			insert_pending(r, specs[pending:i], cursor, gutter_cursor, &result)
			existing = &r.rows[spec.key] // the map may have grown
		}
		pending = i + 1
		if existing.content == cursor {
			cursor, gutter_cursor = dom.next_element(cursor), dom.next_element(gutter_cursor)
		} else {
			dom.insert_before(r.gutter, existing.gutter, gutter_cursor)
			dom.insert_before(r.content, existing.content, cursor)
		}
		patch_row(existing, &spec, r.gutter.doc, &result)
	}
	if pending < len(specs) do insert_pending(r, specs[pending:], cursor, gutter_cursor, &result)
	for cursor != nil {
		next := dom.next_element(cursor)
		drop_row(r, r.keys[cursor])
		cursor = next
	}
	return
}

@(private = "file")
drop_row :: proc(r: ^Column_Reconciler, key: Row_Key) {
	row, found := r.rows[key]
	assert(found, "Column_Reconciler: a row on screen has no key")
	delete_key(&r.rows, key)
	delete_key(&r.keys, row.content)
	dom.destroy(row.gutter)
	dom.destroy(row.content)
}

@(private = "file")
insert_pending :: proc(r: ^Column_Reconciler, specs: []Row_Spec, cursor, gutter_cursor: ^dom.Element, result: ^Reconcile_Result) {
	insert_run(r, specs, cursor, gutter_cursor)
	result.changed = true
	result.attributes_reset = true
	for spec in specs do if !is_line_key(spec.key) do result.changed_non_line = true
}

@(private = "file")
insert_run :: proc(r: ^Column_Reconciler, specs: []Row_Spec, cursor, gutter_cursor: ^dom.Element) {
	if len(specs) == 0 do return
	doc := r.gutter.doc
	gutter_builder, content_builder := dom.build_begin(doc), dom.build_begin(doc)
	for &spec in specs {
		build_gutter_cell(&gutter_builder, &spec)
		build_content_cell(&content_builder, &spec)
	}
	gutters := dom.build_insert_before(&gutter_builder, r.gutter, gutter_cursor)
	contents := dom.build_insert_before(&content_builder, r.content, cursor)
	assert(len(gutters) == len(specs) && len(contents) == len(specs), "Column_Reconciler: a row cell is not one element")
	for spec, i in specs {
		r.rows[spec.key] = {gutters[i], contents[i], spec.gutter_id, spec.content_id}
		r.keys[contents[i]] = spec.key
	}
}

@(private = "file")
patch_row :: proc(row: ^Reconciled_Row, spec: ^Row_Spec, doc: ^dom.Document, result: ^Reconcile_Result) {
	changed := false
	if row.content_id != spec.content_id {
		b := dom.build_begin(doc)
		build_content_cell(&b, spec)
		patch_cell(row.content, dom.build_finish(&b))
		row.content_id = spec.content_id
		changed = true
	}
	if row.gutter_id != spec.gutter_id {
		b := dom.build_begin(doc)
		build_gutter_cell(&b, spec)
		patch_cell(row.gutter, dom.build_finish(&b))
		row.gutter_id = spec.gutter_id
		result.gutter_rewritten = true
		changed = true
	}
	if changed {
		result.changed = true
		if !is_line_key(spec.key) do result.changed_non_line = true
	}
}

// Brings `el` in line with the freshly built cell in `fragment`, which is consumed. The element and the attributes set on
// it from outside stay.
@(private = "file")
patch_cell :: proc(el: ^dom.Element, fragment: ^dom.Node) {
	fresh := dom.first_element(fragment)
	stale := make([dynamic]string, context.temp_allocator)
	outer: for attr in el.attrs {
		name := dom.atom_string(attr.name)
		if dom.has_attribute(fresh, name) do continue
		for external in EXTERNAL_ATTRIBUTES do if name == external do continue outer
		append(&stale, strings.clone(name, context.temp_allocator))
	}
	for name in stale do dom.remove_attribute(el, name)
	for attr in fresh.attrs {
		name := dom.atom_string(attr.name)
		if name == "style" do continue
		if value, found := dom.get_attribute(el, name); !found || value != attr.value do dom.set_attribute(el, name, attr.value)
	}
	if css := dom.style_css_text(fresh); css != "" && css != dom.style_css_text(el) do dom.style_set_css_text(el, css)
	dom.clear_children(el)
	for fresh.first != nil do dom.append_child(el, fresh.first)
	dom.destroy(fragment)
}
