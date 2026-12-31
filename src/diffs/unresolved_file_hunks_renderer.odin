// Ported from pierre/packages/diffs/src/renderers/UnresolvedFileHunksRenderer.ts (Apache-2.0)
// Renders a file with merge conflicts: a unified diff of the two sides with rows for the conflict markers and for the
// buttons that resolve a conflict. Everything else, rendering included, goes through the procedures of Diff_Hunks_Renderer on
// `&r.renderer`.
package diffs

import "base:runtime"

Merge_Conflict_Actions_Type :: enum u8 {
	Default, // buttons and a slot
	Custom, // only the slot
	None, // as Custom; the owner shows nothing in it
}

@(private = "file")
Conflict_Row :: struct {
	id:     u64,
	cell:   Row_Cell,
	action: bool,
	after:  bool,
}

Unresolved_File_Hunks_Renderer :: struct {
	using renderer: Diff_Hunks_Renderer,
	actions_type:   Merge_Conflict_Actions_Type,
	actions:        []Maybe(Merge_Conflict_Diff_Action), // owned, their text is borrowed from `source`
	marker_rows:    []Merge_Conflict_Marker_Row, // same
	source:         ^File_Diff_Metadata, // retained
	rows:           map[[2]int][dynamic]Conflict_Row, // by hunk index and unified line index
	// What `rows` was made for
	synced_diff:    ^File_Diff_Metadata, // retained
	synced_hunks:   rawptr,
}

// The caller owns it.
unresolved_file_hunks_renderer_create :: proc(
	options := Diff_Hunks_Renderer_Options{},
	data: rawptr = nil,
	on_render_update: proc(data: rawptr) = nil,
	pool: ^Worker_Pool_Manager = nil,
	actions_type := Merge_Conflict_Actions_Type.Default,
) -> ^Unresolved_File_Hunks_Renderer {
	r := new(Unresolved_File_Hunks_Renderer, runtime.heap_allocator())
	diff_hunks_renderer_init(&r.renderer, options, data, on_render_update, pool)
	r.actions_type = actions_type
	r.unresolved = true
	r.host = {
		data                    = r,
		unified_line_decoration = decorate_unified_line,
		split_line_decoration   = decorate_split_line,
		unified_injected_rows   = injected_rows,
	}
	return r
}

unresolved_file_hunks_renderer_destroy :: proc(r: ^Unresolved_File_Hunks_Renderer) {
	if r == nil do return
	heap := runtime.heap_allocator()
	delete(r.actions, heap)
	delete(r.marker_rows, heap)
	clear_rows(r)
	delete(r.rows)
	file_diff_release(r.source)
	file_diff_release(r.synced_diff)
	diff_hunks_renderer_deinit(&r.renderer)
	free(r, heap)
}

unresolved_file_hunks_renderer_set_options :: proc(r: ^Unresolved_File_Hunks_Renderer, options: Diff_Hunks_Renderer_Options, actions_type: Merge_Conflict_Actions_Type) {
	diff_hunks_renderer_set_options(&r.renderer, options)
	r.actions_type = actions_type
}

// Copies the lists. `diff` is the diff they came with.
unresolved_file_hunks_renderer_set_conflict_state :: proc(
	r: ^Unresolved_File_Hunks_Renderer,
	actions: []Maybe(Merge_Conflict_Diff_Action),
	marker_rows: []Merge_Conflict_Marker_Row,
	diff: ^File_Diff_Metadata,
) {
	heap := runtime.heap_allocator()
	file_diff_retain(diff)
	next_actions := make([]Maybe(Merge_Conflict_Diff_Action), len(actions), heap)
	copy(next_actions, actions)
	next_rows := make([]Merge_Conflict_Marker_Row, len(marker_rows), heap)
	copy(next_rows, marker_rows)
	delete(r.actions, heap)
	delete(r.marker_rows, heap)
	file_diff_release(r.source)
	r.actions, r.marker_rows, r.source = next_actions, next_rows, diff
	sync_rows(r, diff)
}

// Runs before each render: places the rows in the diff that is about to be shown.
@(private)
unresolved_file_hunks_renderer_sync :: proc(r: ^Unresolved_File_Hunks_Renderer, diff: ^File_Diff_Metadata) {
	next := diff_hunks_renderer_get_diff_for_next_render(&r.renderer, diff)
	if next != r.synced_diff || raw_data(next.hunks) != r.synced_hunks do sync_rows(r, next)
}

@(private = "file")
clear_rows :: proc(r: ^Unresolved_File_Hunks_Renderer) {
	for _, list in r.rows do delete(list)
	clear(&r.rows)
}

@(private = "file")
sync_rows :: proc(r: ^Unresolved_File_Hunks_Renderer, diff: ^File_Diff_Metadata) {
	file_diff_retain(diff)
	file_diff_release(r.synced_diff)
	r.synced_diff, r.synced_hunks = diff, raw_data(diff.hunks)
	if r.rows.allocator.procedure == nil do r.rows.allocator = runtime.heap_allocator()
	clear_rows(r)
	add :: proc(r: ^Unresolved_File_Hunks_Renderer, hunk_index, line_index: int, row: Conflict_Row) {
		key := [2]int{hunk_index, line_index}
		if key not_in r.rows do r.rows[key] = make([dynamic]Conflict_Row, runtime.heap_allocator())
		append(&r.rows[key], row)
	}
	for &item in r.actions {
		action := (&item.?) or_continue
		anchor := get_merge_conflict_action_anchor(action, diff) or_continue
		add(r, anchor.hunk_index, anchor.line_index, {
			id = row_id(anchor.hunk_index, action.conflict_index, 0),
			action = true,
			cell = Merge_Conflict_Actions_Cell {
				hunk_index = anchor.hunk_index,
				line_index = anchor.line_index,
				conflict_index = action.conflict_index,
			},
		})
	}
	for row in r.marker_rows {
		add(r, row.hunk_index, row.line_index, {
			id = row_id(row.hunk_index, row.conflict_index, 1 + int(row.type)),
			after = row.type == .Marker_End,
			cell = Merge_Conflict_Marker_Cell{row.type, without_line_break(row.line_text)},
		})
	}
}

// Keeps a row's element as the lines around it move. Never 0.
@(private = "file")
row_id :: proc(hunk_index, conflict_index, kind: int) -> u64 {
	return u64(hunk_index) << 36 | u64(conflict_index) << 4 | u64(kind + 1)
}

@(private = "file")
without_line_break :: proc(text: string16) -> string16 {
	if len(text) > 0 && text[len(text) - 1] == '\r' do return text[:len(text) - 1]
	return clean_last_newline(text)
}

@(private = "file")
conflict_decoration :: proc(type: Row_Type, line_type: Line_Types, deletion: bool) -> Line_Decoration {
	if type != .Change do return {line_type = line_type, gutter_line_type = line_type}
	side := Merge_Conflict_Line_Type.Current if deletion else .Incoming
	return {line_type = .Context, gutter_line_type = .Context, merge_conflict = side, gutter_merge_conflict = side}
}

@(private = "file")
decorate_unified_line :: proc(data: rawptr, props: Unified_Line_Decoration_Props) -> Line_Decoration {
	return conflict_decoration(props.type, props.line_type, props.line_type == .Change_Deletion)
}

@(private = "file")
decorate_split_line :: proc(data: rawptr, props: Split_Line_Decoration_Props) -> Line_Decoration {
	return conflict_decoration(props.type, .Context_Expanded if props.type == .Context_Expanded else .Context, props.side == .Deletions)
}

@(private = "file")
injected_rows :: proc(data: rawptr, line: Rendered_Line_Context, allocator: runtime.Allocator) -> (placement: Unified_Injected_Row_Placement) {
	r := (^Unresolved_File_Hunks_Renderer)(data)
	rows := r.rows[{line.hunk_index, line.line_index}]
	if len(rows) == 0 do return
	before := make([dynamic]Injected_Row, allocator)
	after := make([dynamic]Injected_Row, allocator)
	for row in rows {
		cell := row.cell
		if row.action {
			actions := cell.(Merge_Conflict_Actions_Cell)
			actions.include_default_actions = r.actions_type == .Default
			cell = actions
		}
		append(&after if row.after else &before, Injected_Row{row.id, cell})
	}
	return {before[:], after[:]}
}
