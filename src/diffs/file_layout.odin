// Ported from pierre/packages/diffs/src/layout/FileLayout.ts (Apache-2.0)
// Places the rows of a plain file for one render: the file-level annotation row, then one row for each line of the window
// with its annotation row. One column, no marks.
package diffs

import "base:runtime"

// The slot name of an annotation. nil `call`: get_line_annotation_name.
File_Annotation_Slot_Name :: struct {
	data: rawptr,
	call: proc(data: rawptr, annotation: ^Line_Annotation, allocator: runtime.Allocator) -> string,
}

File_Layout_Input :: struct {
	model:                ^File_Model,
	highlight:            ^Highlight_Result, // nil: plain text
	max_highlight_length: int, // lines this long or longer are plain; 0 = no limit
	range:                Render_Range,
	annotations:          ^File_Annotation_Line_Map, // line 0 holds the file-level ones; may be nil
	annotation_slot_name: File_Annotation_Slot_Name,
}

// Valid until the layout runs again or is destroyed.
File_Layout_Result :: struct {
	column:      []Row_Spec,
	row_count:   int,
	total_lines: int,
}

// file_layout_init, file_layout_destroy.
File_Layout :: struct {
	line_cuts: ^Line_Cuts, // borrowed
	arena:     runtime.Arena, // the last result
}

file_layout_init :: proc(l: ^File_Layout, line_cuts: ^Line_Cuts) {
	l.line_cuts = line_cuts
	l.arena.backing_allocator = runtime.heap_allocator()
}

file_layout_destroy :: proc(l: ^File_Layout) {
	runtime.arena_destroy(&l.arena)
	l^ = {}
}

file_layout_run :: proc(l: ^File_Layout, input: File_Layout_Input) -> File_Layout_Result {
	runtime.arena_free_all(&l.arena)
	a := runtime.arena_allocator(&l.arena)
	line_cuts_start_layout(l.line_cuts)
	total := file_model_line_count(input.model)
	start := input.range.starting_line
	end := min(start + input.range.total_lines, total)
	column := make([dynamic]Row_Spec, 0, max(end - start, 0) + 1, a)

	if should_render_file_annotations(input.range) {
		if names := annotation_names(input, FILE_ANNOTATION_LINE_NUMBER, a); len(names) > 0 {
			append(&column, make_annotation_row(FILE_ANNOTATION_KEY, FILE_ANNOTATION_HUNK_INDEX, FILE_ANNOTATION_LINE_INDEX, names))
		}
	}
	for line in start ..< end {
		key := line_key(.Additions, line)
		cell := Line_Cell {
			side            = .Additions,
			line_index      = line,
			line_number     = line + 1,
			line_index_text = {line, -1},
		}
		append(&column, make_line_row(key, cell, input.model.lines[line], 0, input.model.id, input.highlight, input.max_highlight_length, l.line_cuts))
		if names := annotation_names(input, line + 1, a); len(names) > 0 {
			append(&column, make_annotation_row(key, 0, line + 1, names))
		}
	}
	return {column[:], len(column), total}
}

@(private = "file")
annotation_names :: proc(input: File_Layout_Input, line_number: int, allocator: runtime.Allocator) -> []string {
	if input.annotations == nil do return nil
	list := input.annotations[line_number]
	if len(list) == 0 do return nil
	names := make([]string, len(list), allocator)
	slot := input.annotation_slot_name
	for annotation, i in list {
		names[i] = slot.call(slot.data, annotation, allocator) if slot.call != nil else get_line_annotation_name(annotation^, allocator)
	}
	return names
}
