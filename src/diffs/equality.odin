// Ported from pierre/packages/diffs/src/utils/{are*,isDefaultRenderRange,getThemes,getHunkSeparatorSlotName,getMergeConflictActionSlotName,getLineAnnotationName,includesFileAnnotations}.ts (Apache-2.0)
// Comparisons that decide whether something has to render again, and the names of slots.
//
// A struct whose upstream comparison looks at every field compares with ==: Render_Range, Virtual_Window_Specs,
// Selection_Point, Selected_Line_Range, Hunk_Data, Pre_Properties_Config, Line_Annotation, Diff_Line_Annotation.
package diffs

import "core:fmt"
import "hc:base"

FILE_ANNOTATION_LINE_NUMBER :: 0
FILE_ANNOTATION_HUNK_INDEX :: -1
FILE_ANNOTATION_LINE_INDEX :: -1
FILE_ANNOTATION_DOM_KEY :: "-1,-1"

// The theme with the zero value replaced by DEFAULT_THEMES.
effective_theme :: proc(theme: Themes_Type) -> Themes_Type {
	return DEFAULT_THEMES if theme == {} else theme
}

are_themes_equal :: proc(a, b: Themes_Type) -> bool {
	x, y := effective_theme(a), effective_theme(b)
	if x.single != "" || y.single != "" do return x.single == y.single
	return x == y
}

// The names a theme setting needs: one, or the dark and the light one.
get_themes :: proc(theme: Themes_Type) -> (names: [2]Diffs_Theme_Names, count: int) {
	t := effective_theme(theme)
	if t.single != "" do return {t.single, ""}, 1
	return {t.dark, t.light}, 2
}

are_files_equal :: proc(a, b: ^File_Contents) -> bool {
	if a == b do return true
	if a == nil || b == nil do return false
	return a.cache_key == b.cache_key && same_file_content(a, b)
}

// Whether two files are the same input. A cache key names a complete version of a file, so it decides alone when there is one.
are_file_targets_equal :: proc(a, b: ^File_Contents) -> bool {
	if a == b do return true
	if a == nil || b == nil do return false
	if a.cache_key != "" || b.cache_key != "" do return a.cache_key == b.cache_key
	return same_file_content(a, b)
}

@(private = "file")
same_file_content :: proc(a, b: ^File_Contents) -> bool {
	return a.name == b.name && a.lang == b.lang && same_text(a.contents, b.contents)
}

// Two slices of the same memory are equal without reading them.
@(private = "file")
same_text :: proc(a, b: string16) -> bool {
	return len(a) == len(b) && (raw_data(a) == raw_data(b) || a == b)
}

// Diffs can be very large, so without a cache key only the same object is the same input.
are_diff_targets_equal :: proc(a, b: ^File_Diff_Metadata) -> bool {
	if a == b do return true
	if a == nil || b == nil do return false
	return a.cache_key != "" && a.cache_key == b.cache_key
}

are_diff_line_annotations_equal :: proc(a, b: []Diff_Line_Annotation) -> bool {
	if len(a) != len(b) do return false
	for item, i in a do if item != b[i] do return false
	return true
}

are_line_annotations_equal :: proc(a, b: []Line_Annotation) -> bool {
	if len(a) != len(b) do return false
	for item, i in a do if item != b[i] do return false
	return true
}

are_hunk_data_lists_equal :: proc(a, b: []Hunk_Data) -> bool {
	if len(a) != len(b) do return false
	for item, i in a do if item != b[i] do return false
	return true
}

is_default_render_range :: proc(r: Render_Range) -> bool {
	return r == DEFAULT_RENDER_RANGE
}

are_code_options_equal :: proc(a, b: Base_Code_Options) -> bool {
	x, y := a, b
	if !are_themes_equal(x.theme, y.theme) do return false
	x.theme, y.theme = {}, {}
	return x == y
}

are_diff_options_equal :: proc(a, b: Base_Diff_Options) -> bool {
	x, y := a, b
	if !are_themes_equal(x.theme, y.theme) do return false
	x.theme, y.theme = {}, {}
	return x == y
}

// Whether the annotations hold one for the whole file.
includes_file_annotations :: proc {
	includes_line_file_annotations,
	includes_diff_file_annotations,
}

includes_line_file_annotations :: proc(annotations: []Line_Annotation) -> bool {
	for a in annotations do if a.line_number == FILE_ANNOTATION_LINE_NUMBER do return true
	return false
}

includes_diff_file_annotations :: proc(annotations: []Diff_Line_Annotation) -> bool {
	for a in annotations do if a.line_number == FILE_ANNOTATION_LINE_NUMBER do return true
	return false
}

should_render_file_annotations :: proc(range: Render_Range) -> bool {
	return range.starting_line == FILE_ANNOTATION_LINE_NUMBER && range.total_lines > 0
}

// ---------------------------------------------------------------------------------------------------------------------
// Slot names

get_hunk_separator_slot_name :: proc(type: Code_Column_Type, hunk_index: int, allocator := context.allocator) -> string {
	return fmt.aprintf("hunk-separator-%s-%d", code_column_type_name(type), hunk_index, allocator = allocator)
}

get_merge_conflict_action_slot_name :: proc(hunk_index, line_index, conflict_index: int, allocator := context.allocator) -> string {
	return fmt.aprintf("merge-conflict-action-%d-%d-%d", hunk_index, line_index, conflict_index, allocator = allocator)
}

get_line_annotation_name :: proc {
	get_file_line_annotation_name,
	get_diff_line_annotation_name,
}

get_file_line_annotation_name :: proc(annotation: Line_Annotation, allocator := context.allocator) -> string {
	return fmt.aprintf("annotation-%d", annotation.line_number, allocator = allocator)
}

get_diff_line_annotation_name :: proc(annotation: Diff_Line_Annotation, allocator := context.allocator) -> string {
	return fmt.aprintf("annotation-%s-%d", selection_side_name(annotation.side), annotation.line_number, allocator = allocator)
}

// ---------------------------------------------------------------------------------------------------------------------

// FNV-1a over the words that decide how a cell looks. Used for the cell ids of Row_Spec.
@(private)
Cell_Hash :: struct {
	value: u64,
}

@(private)
cell_hash_begin :: proc(kind: u64) -> Cell_Hash {
	h := Cell_Hash{0xcbf29ce484222325}
	cell_hash_add(&h, kind)
	return h
}

@(private)
cell_hash_add :: #force_inline proc(h: ^Cell_Hash, word: u64) {
	x := (h.value ~ word) * 0x9E3779B97F4A7C15
	h.value = x ~ (x >> 32)
}

@(private)
cell_hash_add_text :: proc(h: ^Cell_Hash, text: string) {
	cell_hash_add(h, u64(len(text)))
	for c in transmute([]u8)text do cell_hash_add(h, u64(c))
}

@(private)
cell_hash_add_text16 :: proc(h: ^Cell_Hash, text: string16) {
	cell_hash_add(h, u64(len(text)))
	for c in base.text_units(text) do cell_hash_add(h, u64(c))
}
