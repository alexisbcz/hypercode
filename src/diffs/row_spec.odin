// Ported from pierre/packages/diffs/src/layout/RowSpec.ts and the row builders in src/utils (Apache-2.0)
// What a layout produces: one compact Row_Spec for each row of a column. Upstream builds HTML trees (HAST) here; these
// structs hold the same facts and the DOM layer turns them into elements with dom's builder.
//
// Upstream's reconciler leaves a cell alone when it is the same object as last time. Here every cell has an id:
// `gutter_id` and `content_id` are equal exactly when the cell looks the same, so compare ids, never the cell's data
// (data of an earlier layout may be freed). Row_Spec data is valid until the layout runs again.
package diffs

import "hc:highlights"

Row_Key_Kind :: enum u8 {
	None,
	Line, // a<id>, d<index>
	Annotation, // ann:<line key>, or ann:file when `line` is -1
	Separator, // sep:<column>:<hunk index>
	Eof, // eof:a, eof:d: "No newline at end of file"
	Injected, // inj:<id>, or inj:<line key>:before|after:<n>
}

// The identity of a row for as long as it means the same thing. Usable with == and as a map key.
// A filler row (buf:<key of the row above>) is the key above with `buffers` one higher; kind .None is the column's top.
Row_Key :: struct {
	kind:    Row_Key_Kind,
	side:    Selection_Side, // .Additions for `a`, .Deletions for `d`
	column:  Code_Column_Type, // .Separator
	after:   bool, // .Injected without id
	buffers: i32,
	line:    i32, // line index; -1: the file-level annotation
	index:   i32, // hunk index of a separator, or the position among the injected rows of a line
	id:      u64, // .Injected: the host's id, 0 when it gave none
}
Line_Key :: Row_Key

line_key :: proc(side: Selection_Side, line_index: int) -> Line_Key {
	return {kind = .Line, side = side, line = i32(line_index)}
}

is_line_key :: proc(key: Row_Key) -> bool {
	return key.kind == .Line && key.buffers == 0
}

Row_Spec :: struct {
	key:        Row_Key,
	gutter_id:  u64,
	content_id: u64,
	cell:       Row_Cell,
}

Row_Cell :: union {
	Line_Cell,
	Annotation_Cell,
	Separator_Cell,
	Buffer_Cell,
	No_Newline_Cell,
	Merge_Conflict_Marker_Cell,
	Merge_Conflict_Actions_Cell,
}

// `data-merge-conflict`: merge_conflict_line_type_name; .None writes no attribute.
Merge_Conflict_Line_Type :: enum u8 {
	None,
	Marker_Start,
	Marker_Base,
	Marker_Separator,
	Marker_End,
	Current,
	Base,
	Incoming,
}

// `data-line-index`: "<unified>,<split>" for a diff, "<unified>" when `split` is -1 (a file).
Line_Index :: struct {
	unified: int,
	split:   int,
}

// One range of changed text, UTF-16 offsets, end exclusive. Drawn as <span data-diff-span="">.
Line_Diff_Range :: struct {
	start: int,
	end:   int,
}

// A line of code.
// Gutter: <div data-line-type=gutter_line_type data-column-number=line_number data-line-index data-merge-conflict>
//           <span data-line-number-content>line_number</span></div>
// Content: <div data-line=line_number data-alt-line=alt_line_number data-line-type=line_type data-line-index
//           data-merge-conflict> with the text: split at token and mark edges, a mark wraps the tokens inside it, an empty line
//           is a <br>. row_text_begin / row_text_next (row_text.odin) yield the pieces.
//           Cut lines end with <button type="button" data-expand-line data-addition-line-number data-deletion-line-number
//           aria-label=MESSAGE_EXPAND_LINE> holding the icon diffs-icon-ellipsis.
Line_Cell :: struct {
	side:                  Selection_Side,
	line_index:            int, // in File_Diff_Metadata.<side>_lines, or in the file
	line_number:           int,
	alt_line_number:       int, // number on the other side; 0 = none
	line_index_text:       Line_Index,
	line_type:             Line_Types,
	gutter_line_type:      Line_Types,
	merge_conflict:        Merge_Conflict_Line_Type,
	gutter_merge_conflict: Merge_Conflict_Line_Type,
	cut_length:            int, // show only this many units and the "Show full line" button; -1 = whole line
	text:                  string16, // without its line break
	runs:                  []highlights.Token_Run, // empty: plain text
	marks:                 []Line_Diff_Range, // word diff
}

// Gutter: <div data-gutter-buffer="annotation" data-buffer-size="1" style="grid-row: span 1">
// Content: <div data-line-annotation="hunk_index,line_index"><div data-annotation-content> with one <slot name=...> for each
// name. File-level annotations have both indexes -1.
Annotation_Cell :: struct {
	hunk_index:  int,
	line_index:  int,
	annotations: []string, // slot names
}

// Gutter and content are the same element: <div data-separator=type data-expand-index data-separator-first
// data-separator-last>. A .Simple separator, and any without children, has data-separator="simple".
// - .Metadata: <div data-separator-wrapper>hunk_specs</div>
// - .Line_Info(_Basic): <div data-separator-wrapper data-separator-multi-button> with the buttons (separator_buttons),
//   <div data-separator-content><span data-unmodified-lines>text</span></div> (separator_text) and, when `chunked` and
//   `expandable`, <div role="button" data-expand-button data-expand-all-button>MESSAGE_EXPAND_ALL</div>
// - .Custom: <slot name=get_hunk_separator_slot_name(column, hunk_index)>
Separator_Cell :: struct {
	type:             Hunk_Separators,
	column:           Code_Column_Type,
	hunk_index:       int, // data-expand-index when `expandable`
	collapsed_lines:  int,
	line_count_known: bool,
	hunk_specs:       string16, // .Metadata
	expandable:       bool,
	chunked:          bool, // the gap is larger than one expansion
	is_first_hunk:    bool,
	is_last_hunk:     bool,
}

// Filler that keeps the columns of a split view aligned.
// Gutter: <div data-gutter-buffer="buffer" data-buffer-size=size style="grid-row: span size; min-height: calc(size * 1lh)">
// Content: <div data-content-buffer data-buffer-size=size> with the same style.
Buffer_Cell :: struct {
	size: int,
}

// Gutter: <div data-gutter-buffer="metadata" data-buffer-size="1" data-line-type=line_type style="grid-row: span 1;
// min-height: calc(1 * 1lh)">
// Content: <div data-no-newline data-line-type=line_type data-column-content><span>MESSAGE_NO_NEWLINE_AT_END_OF_FILE</span>
No_Newline_Cell :: struct {
	line_type: Line_Types,
}

// Gutter: <div data-gutter-buffer="merge-conflict-marker-start" (or -base, -separator, -end) data-buffer-size="1"
// style="grid-row: span 1">
// Content: <div data-merge-conflict="marker-..." data-merge-conflict-marker-row>text</div>
Merge_Conflict_Marker_Cell :: struct {
	type: Merge_Conflict_Marker_Row_Type,
	text: string16, // without its line break
}

// Gutter: <div data-gutter-buffer="merge-conflict-action" data-buffer-size="1" style="grid-row: span 1">
// Content: <div data-merge-conflict-actions><div data-merge-conflict-actions-content> with, for `include_default_actions`,
// three <button type="button" data-merge-conflict-action="current|incoming|both" data-merge-conflict-conflict-index=...>
// (MESSAGE_ACCEPT_*) separated by <span data-merge-conflict-action-separator>|</span>, then
// <slot name=get_merge_conflict_action_slot_name(...) data-merge-conflict-action-slot>.
Merge_Conflict_Actions_Cell :: struct {
	hunk_index:              int,
	line_index:              int,
	conflict_index:          int,
	include_default_actions: bool,
}

// The rows of each column in order. A column that is not shown has shown = false.
Layout_Column :: struct {
	shown: bool,
	specs: []Row_Spec,
}
Layout_Columns :: [Code_Column_Type]Layout_Column

// ---------------------------------------------------------------------------------------------------------------------
// What a host adds to a layout

Row_Type :: enum u8 {
	Context,
	Context_Expanded,
	Change,
}

// How a line's cells are marked.
Line_Decoration :: struct {
	line_type:             Line_Types,
	gutter_line_type:      Line_Types,
	merge_conflict:        Merge_Conflict_Line_Type,
	gutter_merge_conflict: Merge_Conflict_Line_Type,
}

Unified_Line_Decoration_Props :: struct {
	type:                Row_Type,
	line_type:           Line_Types,
	addition_line_index: int, // -1 = none
	deletion_line_index: int,
}

Split_Line_Decoration_Props :: struct {
	side:       Selection_Side,
	type:       Row_Type,
	line_index: int, // -1 = none
}

// A row a host adds before or after a line. With an `id` (not 0) the row keeps its element when it moves to another line.
Injected_Row :: struct {
	id:   u64,
	cell: Row_Cell,
}

Split_Injected_Row :: struct {
	deletion: Maybe(Injected_Row),
	addition: Maybe(Injected_Row),
}

Unified_Injected_Row_Placement :: struct {
	before: []Injected_Row,
	after:  []Injected_Row,
}

Split_Injected_Row_Placement :: struct {
	before: []Split_Injected_Row,
	after:  []Split_Injected_Row,
}

// One side of a rendered row: where its line sits in the file and in each view.
Diff_Line_Metadata :: struct {
	unified_line_index: int,
	split_line_index:   int,
	line_index:         int,
	line_number:        int,
	no_eof_cr:          bool,
}

Rendered_Line_Context :: struct {
	type:               Row_Type,
	hunk_index:         int,
	line_index:         int, // unified or split index, by the active style
	unified_line_index: int,
	split_line_index:   int,
	deletion_line:      Maybe(Diff_Line_Metadata),
	addition_line:      Maybe(Diff_Line_Metadata),
}

// ---------------------------------------------------------------------------------------------------------------------
// The file header

File_Header_Icon :: enum u8 {
	File, // diffs-icon-file-code
	Change, // diffs-icon-symbol-modified
	New, // diffs-icon-symbol-added
	Deleted, // diffs-icon-symbol-deleted
	Rename_Pure, // diffs-icon-symbol-moved
	Rename_Changed, // diffs-icon-symbol-moved
}

// createFileHeaderElement. Strings are borrowed from the file or diff.
// <div data-diffs-header=mode data-change-type=change_type data-sticky>
// - .Custom: only <slot name=CUSTOM_HEADER_SLOT_ID>
// - .Default:
//   <div data-header-content> <slot HEADER_PREFIX_SLOT_ID>, the icon with data-change-icon=(change type name | "file"),
//     when prev_name: <div data-prev-name><bdi>prev_name</bdi></div> and the icon diffs-icon-arrow-right-short with
//     data-rename-icon, <div data-title><bdi>name</bdi></div>, <slot HEADER_FILENAME_SUFFIX_SLOT_ID>
//   <div data-metadata> when show_deletions <span data-deletions-count>-N</span>, when show_additions
//     <span data-additions-count>+N</span> (format_number), <slot HEADER_METADATA_SLOT_ID>
File_Header :: struct {
	mode:           File_Header_Render_Mode,
	sticky:         bool,
	is_diff:        bool, // false: no data-change-type
	change_type:    Change_Types,
	icon:           File_Header_Icon,
	name:           string,
	prev_name:      string,
	deletions:      int,
	additions:      int,
	show_deletions: bool,
	show_additions: bool,
}
