// Ported from pierre/packages/diffs/src/layout/{DiffLayout,RowCells}.ts (Apache-2.0)
// Places the rows of a diff for one render: which lines show, in which column, with which separators, annotation rows,
// filler rows and "no newline" markers between them. Only the rows of the window are visited, so the cost does not depend
// on the size of the diff.
//
// Upstream remembers the cells of earlier layouts so that an unchanged cell is the same object. Here every cell gets an id
// made from all that decides its looks (see row_spec.odin), so nothing has to be remembered.
package diffs

import "base:runtime"

Diff_Layout_Options :: struct {
	diff_style:                  Diff_Style,
	expand_unchanged:            bool,
	expansion_line_count:        int,
	collapsed_context_threshold: int,
	hunk_separators:             Hunk_Separators,
	line_diff_type:              Line_Diff_Types,
	max_line_diff_length:        int,
	can_hydrate_context:         bool, // collapsed context can still be loaded, so every gap is expandable
}

// How a host marks lines and which rows it adds. nil procedures: the defaults, no rows.
Diff_Layout_Host :: struct {
	data:                        rawptr,
	unified_line_decoration:     proc(data: rawptr, props: Unified_Line_Decoration_Props) -> Line_Decoration,
	split_line_decoration:       proc(data: rawptr, props: Split_Line_Decoration_Props) -> Line_Decoration,
	unified_injected_rows:       proc(data: rawptr, line: Rendered_Line_Context, allocator: runtime.Allocator) -> Unified_Injected_Row_Placement,
	split_injected_rows:         proc(data: rawptr, line: Rendered_Line_Context, allocator: runtime.Allocator) -> Split_Injected_Row_Placement,
}

// The slot name of an annotation. nil `call`: get_line_annotation_name.
Diff_Annotation_Slot_Name :: struct {
	data: rawptr,
	call: proc(data: rawptr, annotation: ^Diff_Line_Annotation, allocator: runtime.Allocator) -> string,
}

Diff_Layout_Input :: struct {
	options:              Diff_Layout_Options,
	host:                 Diff_Layout_Host,
	model:                ^Diff_Model,
	highlight:            ^Highlight_Result, // nil: plain text
	max_highlight_length: int, // lines this long or longer are plain; 0 = no limit
	range:                Render_Range,
	expanded_hunks:       ^Expanded_Hunks_Map,
	annotations:          [Selection_Side]^Annotation_Line_Map,
	annotation_slot_name: Diff_Annotation_Slot_Name,
}

// Valid until the layout runs again or is destroyed.
Diff_Layout_Result :: struct {
	columns:     Layout_Columns,
	hunk_data:   []Hunk_Data,
	row_count:   int,
	total_lines: int,
}

// diff_layout_init, diff_layout_destroy.
Diff_Layout :: struct {
	line_cuts: ^Line_Cuts, // borrowed
	ranges:    Line_Diff_Range_Cache,
	arena:     runtime.Arena, // the last result
}

diff_layout_init :: proc(l: ^Diff_Layout, line_cuts: ^Line_Cuts) {
	l.line_cuts = line_cuts
	l.arena.backing_allocator = runtime.heap_allocator()
}

diff_layout_destroy :: proc(l: ^Diff_Layout) {
	line_diff_range_cache_destroy(&l.ranges)
	runtime.arena_destroy(&l.arena)
	l^ = {}
}

@(private = "file")
Column :: struct {
	specs: [dynamic]Row_Spec,
	last:  Row_Key,
}

// State of one walk.
@(private = "file")
Walk :: struct {
	layout:       ^Diff_Layout,
	input:        ^Diff_Layout_Input,
	allocator:    runtime.Allocator,
	unified:      bool,
	columns:      [Code_Column_Type]Column,
	hunk_data:    [dynamic]Hunk_Data,
	row_count:    int,
	// Filler rows a split view owes one column so that both stay aligned
	pending_size: int,
	pending_side: Selection_Side,
}

@(private = "file")
Separator :: struct {
	hunk_index:       int,
	collapsed_lines:  int,
	line_count_known: bool,
	range_size:       int,
	hunk_specs:       string16,
	is_first_hunk:    bool,
	is_last_hunk:     bool,
	expandable:       bool,
}

diff_layout_run :: proc(l: ^Diff_Layout, input: Diff_Layout_Input) -> Diff_Layout_Result {
	in_ := input
	runtime.arena_free_all(&l.arena)
	line_cuts_start_layout(l.line_cuts)
	model := input.model
	diff := model.diff
	options := input.options
	line_diff_range_cache_prepare(&l.ranges, model, options.line_diff_type, options.max_line_diff_length)

	w := Walk {
		layout    = l,
		input     = &in_,
		allocator = runtime.arena_allocator(&l.arena),
		unified   = options.diff_style == .Unified,
	}
	for &column in w.columns do column.specs.allocator = w.allocator
	w.hunk_data.allocator = w.allocator
	is_expandable := !diff.is_partial || options.can_hydrate_context
	marks := options.line_diff_type != .None

	push_file_annotations(&w)
	trailing_range_size := get_trailing_context_range_size(diff)

	rows := diff_row_cursor_create(
		{
			diff = diff,
			diff_style = .Unified if w.unified else .Split,
			starting_line = input.range.starting_line,
			total_lines = input.range.total_lines,
			expanded_hunks = {all = options.expand_unchanged, regions = input.expanded_hunks},
			collapsed_context_threshold = options.collapsed_context_threshold,
		},
	)
	for diff_row_cursor_next(&rows) {
		line := read_line_context(&rows, w.unified)
		type, hunk_index, hunk := line.type, line.hunk_index, rows.hunk
		deletion, has_deletion := line.deletion_line.?
		addition, has_addition := line.addition_line.?

		if !w.unified && type != .Change do flush_buffer(&w)

		if collapsed := diff_row_cursor_collapsed_before(&rows); collapsed > 0 {
			push_separators(&w, {
				hunk_index = hunk_index,
				collapsed_lines = collapsed,
				line_count_known = true,
				range_size = max(hunk.collapsed_before, 0) if hunk != nil else 0,
				hunk_specs = hunk.hunk_specs if hunk != nil else "",
				is_first_hunk = hunk_index == 0,
				expandable = is_expandable,
			})
		}

		// A changed line gets word diff marks against its partner, which the model knows. Only the type decides: in the
		// unified view the two sides of a pair arrive as separate rows.
		marked := marks && type == .Change

		// The unified row shows the new line when there is one; the rows of a split column hang off that column's own line
		// when it has one.
		key := line_key(.Additions, addition.line_index) if has_addition else line_key(.Deletions, deletion.line_index)
		deletions_key := line_key(.Deletions, deletion.line_index) if has_deletion else key

		if w.unified {
			injected: Unified_Injected_Row_Placement
			if input.host.unified_injected_rows != nil do injected = input.host.unified_injected_rows(input.host.data, line, w.allocator)
			push_unified_injected_rows(&w, injected.before, key, false)

			line_type := Line_Types.Context
			switch type {
			case .Change: line_type = .Change_Addition if has_addition else .Change_Deletion
			case .Context: line_type = .Context
			case .Context_Expanded: line_type = .Context_Expanded
			}
			decoration := Line_Decoration{line_type = line_type, gutter_line_type = line_type}
			if input.host.unified_line_decoration != nil {
				decoration = input.host.unified_line_decoration(input.host.data, {
					type                = type,
					line_type           = line_type,
					addition_line_index = addition.line_index if has_addition else -1,
					deletion_line_index = deletion.line_index if has_deletion else -1,
				})
			}
			cell := Line_Cell {
				side            = .Additions if has_addition else .Deletions,
				line_index      = addition.line_index if has_addition else deletion.line_index,
				line_number     = addition.line_number if has_addition else deletion.line_number,
				alt_line_number = deletion.line_number if has_addition && has_deletion && type != .Change else 0,
				line_index_text = {line.unified_line_index, line.split_line_index},
			}
			push_line(&w, .Unified, key, cell, decoration, marked)

			names := make([dynamic]string, w.allocator)
			if has_deletion do add_annotation_names(&w, &names, .Deletions, deletion.line_number)
			if has_addition do add_annotation_names(&w, &names, .Additions, addition.line_number)
			if len(names) > 0 {
				push_annotation(&w, .Unified, key, hunk_index, line.line_index, names[:])
				w.row_count += 1
			}
			push_unified_injected_rows(&w, injected.after, key, true)
		} else {
			injected: Split_Injected_Row_Placement
			if input.host.split_injected_rows != nil do injected = input.host.split_injected_rows(input.host.data, line, w.allocator)
			push_split_injected_rows(&w, injected.before, key, false)

			if type == .Change && has_addition != has_deletion {
				missing := Selection_Side.Additions if has_deletion else .Deletions
				if w.pending_size > 0 && w.pending_side != missing do flush_buffer(&w)
				w.pending_side = missing
				w.pending_size += 1
			} else if type == .Change {
				// A row with both sides fills the column that a one-sided run was holding open; the filler goes above it.
				flush_buffer(&w)
			}

			names: [Selection_Side][dynamic]string
			for &list in names do list.allocator = w.allocator
			if has_deletion do add_annotation_names(&w, &names[.Deletions], .Deletions, deletion.line_number)
			if has_addition do add_annotation_names(&w, &names[.Additions], .Additions, addition.line_number)
			has_annotations := len(names[.Deletions]) > 0 || len(names[.Additions]) > 0
			if has_annotations do flush_buffer(&w)

			if has_deletion {
				cell := Line_Cell {
					side            = .Deletions,
					line_index      = deletion.line_index,
					line_number     = deletion.line_number,
					alt_line_number = addition.line_number if has_addition && type != .Change else 0,
					line_index_text = {deletion.unified_line_index, line.split_line_index},
				}
				push_line(&w, .Deletions, deletions_key, cell, split_decoration(&w, .Deletions, type, deletion.line_index), marked)
			}
			if has_addition {
				cell := Line_Cell {
					side            = .Additions,
					line_index      = addition.line_index,
					line_number     = addition.line_number,
					alt_line_number = deletion.line_number if has_deletion && type != .Change else 0,
					line_index_text = {addition.unified_line_index, line.split_line_index},
				}
				push_line(&w, .Additions, key, cell, split_decoration(&w, .Additions, type, addition.line_index), marked)
			}
			if has_annotations {
				push_annotation(&w, .Deletions, deletions_key, hunk_index, line.line_index, names[.Deletions][:])
				push_annotation(&w, .Additions, key, hunk_index, line.line_index, names[.Additions][:])
				w.row_count += 1
			}
			push_split_injected_rows(&w, injected.after, key, true)
		}

		is_final_split_row := hunk != nil && line.split_line_index == hunk.split_line_start + hunk.split_line_count - 1
		is_final_hunk_row := hunk != nil && hunk_index == len(diff.hunks) - 1
		if is_final_hunk_row {
			is_final_hunk_row = line.unified_line_index == hunk.unified_line_start + hunk.unified_line_count - 1 if w.unified else is_final_split_row
		}
		no_eof_deletion := has_deletion && deletion.no_eof_cr || !w.unified && is_final_split_row && hunk.no_eof_cr_deletions
		no_eof_addition := has_addition && addition.no_eof_cr || !w.unified && is_final_split_row && hunk.no_eof_cr_additions
		if no_eof_deletion || no_eof_addition {
			flush_buffer(&w)
			if no_eof_deletion {
				push_no_newline(&w, .Deletions, type)
				if !w.unified && !no_eof_addition do push_buffer(&w, .Additions, 1)
			}
			if no_eof_addition && !(w.unified && no_eof_deletion && type != .Change) {
				push_no_newline(&w, .Additions, type)
				if !w.unified && !no_eof_deletion do push_buffer(&w, .Deletions, 1)
			}
			w.row_count += 1
		}

		collapsed_after := diff_row_cursor_collapsed_after(&rows)
		if options.hunk_separators != .Simple && options.hunk_separators != .Metadata && (collapsed_after > 0 || is_final_hunk_row && options.can_hydrate_context) {
			known := !(is_final_hunk_row && options.can_hydrate_context)
			push_separators(&w, {
				hunk_index = hunk_index if type == .Context_Expanded else hunk_index + 1,
				collapsed_lines = collapsed_after if known else 0,
				line_count_known = known,
				range_size = trailing_range_size,
				is_last_hunk = true,
				expandable = is_expandable,
			})
		}
		w.row_count += 1
	}
	flush_buffer(&w)

	has_content := w.row_count > 0 || input.range.buffer_before > 0 || input.range.buffer_after > 0
	result := Diff_Layout_Result {
		hunk_data   = w.hunk_data[:],
		row_count   = w.row_count,
		total_lines = max(get_total_line_count_from_hunks(diff.hunks), diff_model_line_count(model), len(diff.deletion_lines)),
	}
	shown := [Code_Column_Type]bool {
		.Unified   = w.unified,
		.Deletions = !w.unified && diff.type != .New,
		.Additions = !w.unified && diff.type != .Deleted,
	}
	for column, type in w.columns do if shown[type] && has_content do result.columns[type] = {true, column.specs[:]}
	return result
}

@(private = "file")
read_line_context :: proc(rows: ^Diff_Row_Cursor, unified: bool) -> Rendered_Line_Context {
	assert(rows.has_deletion || rows.has_addition, "a diff row has no lines")
	split_index := diff_row_cursor_split_line_index(rows)
	line := Rendered_Line_Context {
		type               = rows.type,
		hunk_index         = rows.hunk_index,
		unified_line_index = diff_row_cursor_unified_line_index(rows),
		split_line_index   = split_index,
	}
	line.line_index = line.unified_line_index if unified else split_index
	if rows.has_deletion {
		line.deletion_line = Diff_Line_Metadata {
			unified_line_index = diff_row_cursor_deletion_unified_line_index(rows),
			split_line_index   = split_index,
			line_index         = diff_row_cursor_deletion_line_index(rows),
			line_number        = diff_row_cursor_deletion_line_number(rows),
			no_eof_cr          = diff_row_cursor_deletion_no_eof_cr(rows),
		}
	}
	if rows.has_addition {
		line.addition_line = Diff_Line_Metadata {
			unified_line_index = diff_row_cursor_addition_unified_line_index(rows),
			split_line_index   = split_index,
			line_index         = diff_row_cursor_addition_line_index(rows),
			line_number        = diff_row_cursor_addition_line_number(rows),
			no_eof_cr          = diff_row_cursor_addition_no_eof_cr(rows),
		}
	}
	return line
}

// The line type of a row whose side has no changed line.
@(private = "file")
plain_line_type :: proc(type: Row_Type) -> Line_Types {
	return .Context_Expanded if type == .Context_Expanded else .Context
}

@(private = "file")
split_decoration :: proc(w: ^Walk, side: Selection_Side, type: Row_Type, line_index: int) -> Line_Decoration {
	host := w.input.host
	if host.split_line_decoration != nil do return host.split_line_decoration(host.data, {side, type, line_index})
	line_type := plain_line_type(type)
	if type == .Change do line_type = .Change_Deletion if side == .Deletions else .Change_Addition
	return {line_type = line_type, gutter_line_type = line_type}
}

@(private = "file")
push_row :: proc(w: ^Walk, column: Code_Column_Type, spec: Row_Spec) {
	append(&w.columns[column].specs, spec)
	w.columns[column].last = spec.key
}

@(private = "file")
push_line :: proc(w: ^Walk, column: Code_Column_Type, key: Row_Key, line: Line_Cell, decoration: Line_Decoration, marked: bool) {
	cell := line
	diff := w.input.model.diff
	cell.line_type = decoration.line_type
	cell.gutter_line_type = decoration.gutter_line_type
	cell.merge_conflict = decoration.merge_conflict
	cell.gutter_merge_conflict = decoration.gutter_merge_conflict
	lines := diff.deletion_lines if cell.side == .Deletions else diff.addition_lines
	text := lines[cell.line_index] if cell.line_index < len(lines) else ""
	marks_id: u64
	if marked do cell.marks, marks_id = line_diff_ranges_for(&w.layout.ranges, w.input.model, cell.side, cell.line_index)
	push_row(w, column, make_line_row(key, cell, text, marks_id, w.input.model.id, w.input.highlight, w.input.max_highlight_length, w.layout.line_cuts))
}

// Finishes a line's cell with its text, tokens and cut, and gives it its ids. Also used by the file layout.
@(private)
make_line_row :: proc(
	key: Row_Key,
	line: Line_Cell,
	text: string16,
	marks_id, model_id: u64,
	highlight: ^Highlight_Result,
	max_highlight_length: int,
	line_cuts: ^Line_Cuts,
) -> Row_Spec {
	cell := line
	cell.text = clean_last_newline(text)
	if max_highlight_length <= 0 || len(cell.text) < max_highlight_length {
		cell.runs = highlight_result_runs(highlight, cell.side, cell.line_index)
	}
	cell.cut_length = line_cuts_length(line_cuts, text, cell.side, cell.line_number)

	index_text := u64(cell.line_index_text.unified) << 32 ~ u64(cell.line_index_text.split)
	gutter := cell_hash_begin(1)
	cell_hash_add(&gutter, u64(cell.gutter_line_type) << 8 | u64(cell.gutter_merge_conflict))
	cell_hash_add(&gutter, u64(cell.line_number))
	cell_hash_add(&gutter, index_text)

	content := cell_hash_begin(2)
	cell_hash_add(&content, model_id)
	cell_hash_add(&content, highlight.id if len(cell.runs) > 0 else 0)
	cell_hash_add(&content, u64(cell.side) << 40 | u64(cell.line_index))
	cell_hash_add(&content, marks_id)
	cell_hash_add(&content, u64(cell.cut_length))
	cell_hash_add(&content, u64(cell.line_type) << 8 | u64(cell.merge_conflict))
	cell_hash_add(&content, u64(cell.line_number))
	cell_hash_add(&content, u64(cell.alt_line_number))
	cell_hash_add(&content, index_text)
	return {key = key, gutter_id = gutter.value, content_id = content.value, cell = cell}
}

// ---------------------------------------------------------------------------------------------------------------------
// Rows that are not lines

@(private = "file")
fixed_row :: proc(key: Row_Key, hash: Cell_Hash, cell: Row_Cell) -> Row_Spec {
	return {key = key, gutter_id = hash.value, content_id = hash.value, cell = cell}
}

@(private = "file")
push_buffer :: proc(w: ^Walk, side: Selection_Side, size: int) {
	column := Code_Column_Type.Deletions if side == .Deletions else .Additions
	key := w.columns[column].last
	key.buffers += 1
	hash := cell_hash_begin(3)
	cell_hash_add(&hash, u64(size))
	push_row(w, column, fixed_row(key, hash, Buffer_Cell{size}))
}

@(private = "file")
flush_buffer :: proc(w: ^Walk) {
	if w.unified || w.pending_size <= 0 do return
	size := w.pending_size
	w.pending_size = 0
	push_buffer(w, w.pending_side, size)
}

// An annotation row is keyed by the line it hangs under.
@(private = "file")
push_annotation :: proc(w: ^Walk, column: Code_Column_Type, under: Row_Key, hunk_index, line_index: int, names: []string) {
	push_row(w, column, make_annotation_row(under, hunk_index, line_index, names))
}

@(private)
make_annotation_row :: proc(under: Row_Key, hunk_index, line_index: int, names: []string) -> Row_Spec {
	key := under
	key.kind = .Annotation
	hash := cell_hash_begin(4)
	cell_hash_add(&hash, u64(hunk_index))
	cell_hash_add(&hash, u64(line_index))
	for name in names do cell_hash_add_text(&hash, name)
	return fixed_row(key, hash, Annotation_Cell{hunk_index, line_index, names})
}

@(private)
FILE_ANNOTATION_KEY :: Row_Key{kind = .Annotation, line = -1}

@(private = "file")
add_annotation_names :: proc(w: ^Walk, names: ^[dynamic]string, side: Selection_Side, line_number: int) {
	lines := w.input.annotations[side]
	if lines == nil do return
	annotations := lines[line_number] // copied: a loop directly over a missing entry crashes, see docs/PORTING.md
	for annotation in annotations {
		slot := w.input.annotation_slot_name
		append(names, slot.call(slot.data, annotation, w.allocator) if slot.call != nil else get_line_annotation_name(annotation^, w.allocator))
	}
}

@(private = "file")
push_file_annotations :: proc(w: ^Walk) {
	if !should_render_file_annotations(w.input.range) do return
	type := w.input.model.diff.type
	names: [Selection_Side][dynamic]string
	for &list in names do list.allocator = w.allocator
	if type != .New do add_annotation_names(w, &names[.Deletions], .Deletions, FILE_ANNOTATION_LINE_NUMBER)
	if type != .Deleted do add_annotation_names(w, &names[.Additions], .Additions, FILE_ANNOTATION_LINE_NUMBER)
	if len(names[.Deletions]) == 0 && len(names[.Additions]) == 0 do return
	push :: proc(w: ^Walk, column: Code_Column_Type, names: []string) {
		push_annotation(w, column, FILE_ANNOTATION_KEY, FILE_ANNOTATION_HUNK_INDEX, FILE_ANNOTATION_LINE_INDEX, names)
	}
	if w.unified {
		append(&names[.Deletions], ..names[.Additions][:])
		push(w, .Unified, names[.Deletions][:])
	} else {
		push(w, .Deletions, names[.Deletions][:])
		push(w, .Additions, names[.Additions][:])
	}
	w.row_count += 1
}

@(private = "file")
push_no_newline :: proc(w: ^Walk, side: Selection_Side, type: Row_Type) {
	line_type := plain_line_type(type)
	if type == .Change do line_type = .Change_Deletion if side == .Deletions else .Change_Addition
	column := Code_Column_Type.Unified
	if !w.unified do column = .Deletions if side == .Deletions else .Additions
	hash := cell_hash_begin(5)
	cell_hash_add(&hash, u64(line_type))
	push_row(w, column, fixed_row({kind = .Eof, side = side}, hash, No_Newline_Cell{line_type}))
}

@(private = "file")
push_separators :: proc(w: ^Walk, s: Separator) {
	flush_buffer(w)
	if w.unified {
		if push_separator(w, .Unified, s) do w.row_count += 1
	} else {
		if push_separator(w, .Deletions, s) do w.row_count += 1
		push_separator(w, .Additions, s)
	}
}

// Returns whether a row was added.
@(private = "file")
push_separator :: proc(w: ^Walk, column: Code_Column_Type, s: Separator) -> bool {
	if s.line_count_known && s.collapsed_lines <= 0 do return false
	type := w.input.options.hunk_separators
	cell := Separator_Cell {
		type          = type,
		column        = column,
		hunk_index    = s.hunk_index,
		is_first_hunk = s.is_first_hunk,
	}
	switch type {
	case .Metadata:
		if s.hunk_specs == "" do return false
		cell.hunk_specs = s.hunk_specs
		cell.is_last_hunk = s.is_last_hunk
	case .Simple:
		if s.hunk_index <= 0 do return false
	case .Line_Info, .Line_Info_Basic, .Custom:
		cell.is_last_hunk = s.is_last_hunk
		cell.collapsed_lines = s.collapsed_lines
		cell.line_count_known = s.line_count_known
		cell.expandable = s.expandable
		cell.chunked = s.range_size > w.input.options.expansion_line_count
		data := Hunk_Data {
			hunk_index       = s.hunk_index,
			lines            = s.collapsed_lines,
			line_count_known = s.line_count_known,
			type             = column,
		}
		if s.expandable do data.expandable = Hunk_Expandable{chunked = cell.chunked, up = !s.is_first_hunk, down = !s.is_last_hunk}
		append(&w.hunk_data, data)
	}
	hash := cell_hash_begin(6)
	cell_hash_add(&hash, u64(type) << 32 | u64(column) << 24 | u64(cell.line_count_known) << 4 | u64(cell.expandable) << 3 | u64(cell.chunked) << 2 | u64(cell.is_first_hunk) << 1 | u64(cell.is_last_hunk))
	cell_hash_add(&hash, u64(cell.hunk_index))
	cell_hash_add(&hash, u64(cell.collapsed_lines))
	cell_hash_add_text16(&hash, cell.hunk_specs)
	push_row(w, column, fixed_row({kind = .Separator, column = column, index = i32(s.hunk_index)}, hash, cell))
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// Rows of the host

@(private = "file")
injected_row :: proc(row: Injected_Row, line: Row_Key, after: bool, index: int) -> Row_Spec {
	key := Row_Key{kind = .Injected, id = row.id}
	if row.id == 0 do key = {kind = .Injected, side = line.side, line = line.line, after = after, index = i32(index)}
	hash := cell_hash_begin(7)
	#partial switch cell in row.cell {
	case Merge_Conflict_Marker_Cell:
		cell_hash_add(&hash, 1 << 8 | u64(cell.type))
		cell_hash_add_text16(&hash, cell.text)
	case Merge_Conflict_Actions_Cell:
		cell_hash_add(&hash, 2 << 8 | u64(cell.include_default_actions))
		cell_hash_add(&hash, u64(cell.hunk_index))
		cell_hash_add(&hash, u64(cell.line_index))
		cell_hash_add(&hash, u64(cell.conflict_index))
	case Annotation_Cell: return make_annotation_injected(key, cell)
	case Buffer_Cell:
		cell_hash_add(&hash, 3 << 8)
		cell_hash_add(&hash, u64(cell.size))
	case No_Newline_Cell: cell_hash_add(&hash, 4 << 8 | u64(cell.line_type))
	case: panic("a host may not inject lines or separators")
	}
	return fixed_row(key, hash, row.cell)
}

@(private = "file")
make_annotation_injected :: proc(key: Row_Key, cell: Annotation_Cell) -> Row_Spec {
	spec := make_annotation_row(key, cell.hunk_index, cell.line_index, cell.annotations)
	spec.key = key
	return spec
}

@(private = "file")
push_unified_injected_rows :: proc(w: ^Walk, rows: []Injected_Row, line: Row_Key, after: bool) {
	for row, i in rows do push_row(w, .Unified, injected_row(row, line, after, i))
	w.row_count += len(rows)
}

@(private = "file")
push_split_injected_rows :: proc(w: ^Walk, rows: []Split_Injected_Row, line: Row_Key, after: bool) {
	for row, i in rows {
		deletion, has_deletion := row.deletion.?
		addition, has_addition := row.addition.?
		if !has_deletion && !has_addition do continue
		missing := Selection_Side.Additions if has_deletion else .Deletions
		one_sided := has_deletion != has_addition
		if !one_sided || w.pending_side != missing do flush_buffer(w)
		if has_deletion do push_row(w, .Deletions, injected_row(deletion, line, after, i))
		if has_addition do push_row(w, .Additions, injected_row(addition, line, after, i))
		if one_sided {
			w.pending_side = missing
			w.pending_size += 1
		}
		w.row_count += 1
	}
}
