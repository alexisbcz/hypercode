// Ported from pierre/packages/diffs/src/dom/CodeColumns.ts (Apache-2.0)
package diffs

import "hc:base"
import "hc:dom"

@(private = "file")
Column :: struct {
	element:     ^dom.Element, // borrowed
	scroll_left: f64,
	listener:    base.Disposable,
}

// The code columns a component renders (a single file has only a Unified one) and their horizontal scroll offsets, kept from the columns' scroll events so that
// reading them never touches the layout. The columns scroll together, but a narrower column clamps lower, so the largest
// offset is the component's. The zero value is ready; the struct must not move once a column is set.
Code_Columns :: struct {
	columns: [Code_Column_Type]Column,
}

code_columns_get :: proc(c: ^Code_Columns, role: Code_Column_Type) -> ^dom.Element {return c.columns[role].element}

// Installs a role's column. A column already on screen is read once; a new one starts at zero. nil clears the role.
code_columns_set :: proc(c: ^Code_Columns, role: Code_Column_Type, element: ^dom.Element) {
	column := &c.columns[role]
	if column.element == element do return
	base.dispose(&column.listener)
	column^ = {}
	if element == nil do return
	column.element = element
	if dom.is_connected(element) do column.scroll_left = dom.scroll_left(element)
	column.listener = dom.add_listener(element, .Scroll, c, handle_scroll, {passive = true})
}

// Forgets every column. Call it before the elements are destroyed.
code_columns_clean_up :: proc(c: ^Code_Columns) {
	for role in Code_Column_Type do code_columns_set(c, role, nil)
}

code_columns_scroll_left :: proc(c: ^Code_Columns) -> (left: f64) {
	for column in c.columns do left = max(left, column.scroll_left)
	return
}

// Scrolls every column and keeps where each one landed: a column clamps a position past its content, and no scroll event
// follows when it did not move.
code_columns_set_scroll_left :: proc(c: ^Code_Columns, position: f64) {
	for &column in c.columns do if column.element != nil {
		dom.set_scroll_left(column.element, position)
		column.scroll_left = dom.scroll_left(column.element)
	}
}

@(private = "file")
handle_scroll :: proc(data: rawptr, e: ^dom.Event) {
	c := (^Code_Columns)(data)
	for &column in c.columns do if column.element == e.current_target && column.element != nil {
		column.scroll_left = dom.scroll_left(column.element)
	}
}
