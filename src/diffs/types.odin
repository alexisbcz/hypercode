// Ported from pierre/packages/diffs/src/types.ts (Apache-2.0)
// The shared data types of the diff viewer. Row descriptions are in row_spec.odin.
//
// Conventions of this package:
// - Line text is UTF-16 (string16) and keeps its line break. Names, languages, messages and cache keys are UTF-8.
// - `undefined` strings are "". Enums start with upstream's default, so a zeroed option means "default". Numbers whose
//   default is not zero are Maybe(int).
// - Line numbers are 1-based, line indexes are 0-based, both are offsets into whole lines as upstream has them.
// - Main thread only, except where a comment says otherwise.
package diffs

import "hc:dom"
import "hc:patches"

// ---------------------------------------------------------------------------------------------------------------------
// Input

// The options of `patches.create_two_files_patch` plus upstream's line matching. `patches` is the only diff library, so
// there is no `preferredDiffLib`.
Parse_Diff_Options :: struct {
	using patch:           patches.Create_Patch_Options,
	// Keep the patch's change blocks and line order without similarity realignment.
	disable_line_matching: bool,
}

Parse_Patch_Options :: struct {
	disable_line_matching: bool,
	cache_key_prefix:      string, // "": parsed files get no cache key
	// Stop at the first invalid part. Otherwise errors are collected and parsing goes on as well as it can.
	throw_on_error:        bool,
}

Code_View_Scroll_Behavior :: enum u8 {
	Instant,
	Smooth,
	Smooth_Auto,
}

// How a requested line scroll ended.
Scroll_Request_Result :: enum u8 {
	Settled, // the line's rows exist
	Cancelled, // the user took over or a newer request replaced it
}

// A file's contents. Reference-counted and immutable after creation: see file_contents_create in storage.odin. A plain
// struct on the stack is fine for the parse procedures, which only read it.
File_Contents :: struct {
	name:      string, // shown in the header, and decides the language
	contents:  string16,
	lang:      Supported_Languages, // "": from the name
	header:    string, // written into generated patches
	cache_key: string, // "": not cached
	refs:      int, // atomic; 0 = not managed
	storage:   ^Storage, // owns the strings
}

// Both sides of a changed file, or `old_file` nil for a pure rename.
File_Diff_Loaded_Files :: struct {
	old_file: ^File_Contents,
	new_file: ^File_Contents,
}

// Either side may be nil, not both.
Diff_File_Input :: struct {
	old_file: ^File_Contents,
	new_file: ^File_Contents,
}

// Calls `done` once, now or later, on the main thread. `files` are borrowed for the duration of that call; retain them to
// keep them. `err` is "" on success. `file_diff` is borrowed during the call.
File_Diff_Contents_Loader :: struct {
	data: rawptr,
	call: proc(
		data: rawptr,
		file_diff: ^File_Diff_Metadata,
		done_data: rawptr,
		done: proc(done_data: rawptr, files: File_Diff_Loaded_Files, err: string),
	),
}

Diffs_Theme_Names :: string

// One theme for both appearances (`single`), or a pair. The zero value means DEFAULT_THEMES.
Themes_Type :: struct {
	single: Diffs_Theme_Names,
	dark:   Diffs_Theme_Names,
	light:  Diffs_Theme_Names,
}

Change_Types :: enum u8 {
	Change, // content changed, name unchanged
	Rename_Pure, // renamed without content changes
	Rename_Changed,
	New,
	Deleted,
}

// One commit of a patch. Owned by parse_patch_files's caller: parsed_patches_destroy.
Parsed_Patch :: struct {
	patch_metadata: string16, // text before the file diffs; "" when absent
	files:          []^File_Diff_Metadata,
}

Hunk_Content_Type :: enum u8 {
	Context,
	Change,
}

// A run of unchanged lines (ContextContent) or of changed lines (ChangeContent) in a hunk.
Hunk_Content :: struct {
	type:                Hunk_Content_Type,
	lines:               int, // .Context: number of lines
	deletions:           int, // .Change: lines with `-`
	additions:           int, // .Change: lines with `+`
	deletion_line_index: int, // first line in File_Diff_Metadata.deletion_lines
	addition_line_index: int, // first line in File_Diff_Metadata.addition_lines
}

// One `@@ ... @@` block.
Hunk :: struct {
	collapsed_before:    int, // unchanged lines between the previous hunk (or file start) and this one

	addition_start:      int, // `+X` of the header
	addition_count:      int, // `+X,count`: context and added lines
	addition_lines:      int, // lines with `+`
	addition_line_index: int, // where the hunk starts in File_Diff_Metadata.addition_lines

	deletion_start:      int,
	deletion_count:      int,
	deletion_lines:      int,
	deletion_line_index: int,

	hunk_content:        []Hunk_Content,
	hunk_context:        string16, // text after the second `@@`; "" when absent
	hunk_specs:          string16, // the header, such as `@@ -1,5 +1,7 @@`; "" when absent

	split_line_start:    int,
	split_line_count:    int,
	unified_line_start:  int,
	unified_line_count:  int,

	no_eof_cr_deletions: bool, // the old file has no line break at its end
	no_eof_cr_additions: bool,
}

// A single file's diff. Reference-counted, see storage.odin: file_diff_retain, file_diff_release. Everything it points to
// is immutable and lives in `storage`; only hydration (hydrate_partial_diff) replaces its fields, on the main thread.
File_Diff_Metadata :: struct {
	name:                     string,
	prev_name:                string, // "" unless renamed
	lang:                     Supported_Languages, // "": from the name
	new_object_id:            string,
	prev_object_id:           string,
	mode:                     string,
	prev_mode:                string,
	type:                     Change_Types,
	hunks:                    []Hunk,
	split_line_count:         int,
	unified_line_count:       int,
	// true: from a patch, the line arrays hold only the patch's lines. false: they hold the complete files.
	is_partial:               bool,
	deletion_lines:           []string16,
	addition_lines:           []string16,
	deletion_character_count: int, // UTF-16 units in deletion_lines
	addition_character_count: int,
	cache_key:                string,
	refs:                     int, // atomic
	storage:                  ^Storage,
}

Merge_Conflict_Marker_Row_Type :: enum u8 {
	Marker_Start,
	Marker_Base,
	Marker_Separator,
	Marker_End,
}

Merge_Conflict_Marker_Row :: struct {
	type:           Merge_Conflict_Marker_Row_Type,
	hunk_index:     int,
	content_index:  int, // into hunk.hunk_content
	conflict_index: int,
	line_text:      string16, // borrowed from the parsed diff
	line_index:     int, // unified row index where the row is injected
}

// A `highlights` language name or alias, or "text".
Supported_Languages :: string

// Line types in a patch file.
Hunk_Line_Type :: enum u8 {
	Context,
	Expanded,
	Addition,
	Deletion,
	Metadata,
}

// ---------------------------------------------------------------------------------------------------------------------
// Options

Theme_Types :: enum u8 {
	System,
	Light,
	Dark,
}

Post_Render_Phase :: enum u8 {
	Mount,
	Update,
	Unmount,
}

Hunk_Separators :: enum u8 {
	Line_Info,
	Line_Info_Basic,
	Simple,
	Metadata,
	Custom,
}

Line_Diff_Types :: enum u8 {
	Word_Alt, // joins changed words that one character separates
	Word_Line, // one range for each line
	Word,
	Char,
	None,
}

Diff_Indicators :: enum u8 {
	Bars,
	Classic,
	None,
}

Overflow :: enum u8 {
	Scroll,
	Wrap,
}

Diff_Style :: enum u8 {
	Split,
	Unified,
}

Base_Code_Options :: struct {
	theme:                          Themes_Type,
	theme_type:                     Theme_Types,
	overflow:                       Overflow,
	disable_line_numbers:           bool,
	collapsed:                      bool,
	disable_file_header:            bool,
	disable_virtualization_buffers: bool,
	sticky_header:                  bool,
	tokenize_max_line_length:       Maybe(int), // DEFAULT_TOKENIZE_MAX_LINE_LENGTH; longer lines are plain and cut off
	tokenize_max_length:            Maybe(int), // DEFAULT_TOKENIZE_MAX_LENGTH; files with more lines are plain
	unsafe_css:                     string, // extra rules
}

Base_Diff_Options :: struct {
	using code:                  Base_Code_Options,
	diff_style:                  Diff_Style,
	diff_indicators:             Diff_Indicators,
	disable_background:          bool,
	hunk_separators:             Hunk_Separators,
	expand_unchanged:            bool,
	load_diff_files:             File_Diff_Contents_Loader, // `call` nil: partial diffs stay partial
	collapsed_context_threshold: Maybe(int), // DEFAULT_COLLAPSED_CONTEXT_THRESHOLD; smaller gaps are not collapsed
	line_diff_type:              Line_Diff_Types,
	max_line_diff_length:        Maybe(int), // DEFAULT_MAX_LINE_DIFF_LENGTH
	expansion_line_count:        Maybe(int), // DEFAULT_EXPANSION_LINE_COUNT; lines opened by one click
	parse_diff_options:          Parse_Diff_Options,
}

Pre_Type :: enum u8 {
	Diff, // data-diff=""
	File, // data-file=""
}

// The attributes of a `pre` element.
Pre_Properties_Config :: struct {
	type:                 Pre_Type,
	diff_indicators:      Diff_Indicators, // data-indicators, absent for .None
	disable_background:   bool, // data-background="" when false
	disable_line_numbers: bool, // data-disable-line-numbers
	overflow:             Overflow, // data-overflow
	split:                bool, // data-diff-type = split | single, for .Diff
	total_lines:          int, // --diffs-min-number-column-width-default: <digits>ch
	has_merge_conflict:   bool, // data-has-merge-conflict
}

File_Header_Render_Mode :: enum u8 {
	Default,
	Custom,
}

// ---------------------------------------------------------------------------------------------------------------------
// Selection and annotations

// DOM values: "deletions" and "additions", see selection_side_name.
Selection_Side :: enum u8 {
	Deletions,
	Additions,
}
Annotation_Side :: Selection_Side

Selected_Line_Range :: struct {
	start:    int,
	side:     Maybe(Selection_Side),
	end:      int,
	end_side: Maybe(Selection_Side),
}

// `line_number` 0 is a file-level annotation above the first line. `metadata` belongs to the caller.
Line_Annotation :: struct {
	line_number: int,
	metadata:    rawptr,
}

Diff_Line_Annotation :: struct {
	side:        Annotation_Side,
	line_number: int,
	metadata:    rawptr,
}

// Annotations by line number. The pointers go into the renderer's copy of the list.
Annotation_Line_Map :: map[int][dynamic]^Diff_Line_Annotation
File_Annotation_Line_Map :: map[int][dynamic]^Line_Annotation

Selection_Point :: struct {
	line_number: int,
	side:        Maybe(Selection_Side),
}

// ---------------------------------------------------------------------------------------------------------------------
// Code view

Code_View_Item_Type :: enum u8 {
	File,
	Diff,
}

// CodeViewFileItem and CodeViewDiffItem.
Code_View_Item :: struct {
	id:               string,
	type:             Code_View_Item_Type,
	file:             ^File_Contents, // .File
	file_diff:        ^File_Diff_Metadata, // .Diff
	file_annotations: []Line_Annotation, // .File
	diff_annotations: []Diff_Line_Annotation, // .Diff
	version:          Maybe(int),
	collapsed:        bool,
}

Scroll_Align :: enum u8 {
	Start,
	Center,
	End,
	Nearest,
}

Code_View_Position_Scroll_Target :: struct {
	position: f64,
	behavior: Maybe(Code_View_Scroll_Behavior),
}

Code_View_Line_Scroll_Target :: struct {
	id:          string,
	line_number: int,
	side:        Maybe(Selection_Side),
	align:       Maybe(Scroll_Align),
	offset:      f64,
	behavior:    Maybe(Code_View_Scroll_Behavior),
}

Code_View_Range_Scroll_Target :: struct {
	id:       string,
	range:    Selected_Line_Range,
	align:    Maybe(Scroll_Align),
	offset:   f64,
	behavior: Maybe(Code_View_Scroll_Behavior),
}

Code_View_Item_Scroll_Target :: struct {
	id:       string,
	align:    Maybe(Scroll_Align),
	offset:   f64,
	behavior: Maybe(Code_View_Scroll_Behavior),
}

Code_View_Scroll_Target :: union {
	Code_View_Position_Scroll_Target,
	Code_View_Line_Scroll_Target,
	Code_View_Range_Scroll_Target,
	Code_View_Item_Scroll_Target,
}

Numeric_Scroll_Line_Anchor :: struct {
	line_number: int,
	top:         f64,
	side:        Maybe(Selection_Side),
}

Pending_Code_View_Layout_Reset :: struct {
	metrics:                        Maybe(Virtual_File_Metrics),
	reset_file_layout_cache:        bool,
	reset_diff_layout_cache:        bool,
	includes_estimated_diff_heights: bool,
}

Code_View_Layout :: struct {
	padding_top:    f64,
	padding_bottom: f64,
	gap:            f64, // between items
}

Smooth_Scroll_Settings :: struct {
	omega:            f64, // natural frequency of the critically damped spring, rad/ms
	position_epsilon: f64, // px
	velocity_epsilon: f64, // px/ms
}

// ---------------------------------------------------------------------------------------------------------------------
// Merge conflicts

Merge_Conflict_Resolution :: enum u8 {
	Current,
	Incoming,
	Both,
}
Conflict_Resolver_Types :: Merge_Conflict_Resolution

Merge_Conflict_Region :: struct {
	conflict_index:          int,
	start_line_index:        int,
	start_line_number:       int,
	separator_line_index:    int,
	separator_line_number:   int,
	end_line_index:          int,
	end_line_number:         int,
	base_marker_line_index:  Maybe(int),
	base_marker_line_number: Maybe(int),
}

Merge_Conflict_Action_Payload :: struct {
	resolution: Merge_Conflict_Resolution,
	conflict:   Merge_Conflict_Region,
}

// Where a conflict sits in the parsed diff: indexes into hunk.hunk_content.
Process_File_Conflict_Data :: struct {
	hunk_index:               int,
	start_content_index:      int, // also anchors the start marker
	end_content_index:        int,
	current_content_index:    Maybe(int),
	base_content_index:       Maybe(int),
	incoming_content_index:   Maybe(int),
	end_marker_content_index: int,
}

// The marker lines of a conflict as written, with their line breaks.
Merge_Conflict_Marker_Lines :: struct {
	start:     string16,
	base:      Maybe(string16),
	separator: string16,
	end:       string16,
}

Merge_Conflict_Diff_Action :: struct {
	using data:     Process_File_Conflict_Data,
	conflict_index: int,
	conflict:       Merge_Conflict_Region,
	marker_lines:   Merge_Conflict_Marker_Lines, // borrowed from the parsed diff
}

Diff_Accept_Reject_Hunk_Type :: enum u8 {
	Accept,
	Reject,
	Both,
}

Diff_Accept_Reject_Hunk_Config :: struct {
	type:         Diff_Accept_Reject_Hunk_Type,
	change_index: int,
}

// ---------------------------------------------------------------------------------------------------------------------
// Rendering

// DOM values (`data-line-type`): line_type_name.
Line_Types :: enum u8 {
	Context,
	Context_Expanded,
	Change_Deletion,
	Change_Addition,
}

// DOM values: code_column_type_name.
Code_Column_Type :: enum u8 {
	Unified,
	Additions,
	Deletions,
}

Hunk_Expandable :: struct {
	chunked: bool,
	up:      bool,
	down:    bool,
}

// One separator that was laid out. Its slot name is get_hunk_separator_slot_name(type, hunk_index).
Hunk_Data :: struct {
	hunk_index:       int,
	lines:            int,
	line_count_known: bool,
	type:             Code_Column_Type,
	expandable:       Maybe(Hunk_Expandable),
}

Expansion_Directions :: enum u8 {
	Up,
	Down,
	Both,
}

Hunk_Expansion_Region :: struct {
	from_start: int,
	from_end:   int,
}

// How far each collapsed region is expanded, by hunk index; the index after the last hunk is the trailing region.
Expanded_Hunks_Map :: map[int]Hunk_Expansion_Region

// `all` stands for upstream's `true`. The map is borrowed; nil means nothing is expanded.
Expanded_Hunks :: struct {
	all:     bool,
	regions: ^Expanded_Hunks_Map,
}

// Dense rendered-row indexes for the active diff style, or line indexes of a file.
Render_Range :: struct {
	starting_line: int,
	total_lines:   int, // INFINITE_LINES: everything
	buffer_before: f64, // px
	buffer_after:  f64,
}

Render_Window :: struct {
	top:    f64,
	bottom: f64,
}

// Edges of the active virtual window in scroll-space pixels.
Virtual_Window_Specs :: struct {
	top:    f64,
	bottom: f64,
}

Virtual_File_Metrics :: struct {
	hunk_line_count:       int, // rows per chunk
	line_height:           f64, // estimate until a row is measured
	diff_header_height:    f64,
	hunk_separator_height: Maybe(f64),
	spacing:               f64,
	padding_top:           Maybe(f64),
	padding_bottom:        Maybe(f64),
}

Applied_Theme_Style_Cache :: struct {
	theme:            Themes_Type,
	theme_styles:     string,
	theme_type:       Theme_Types,
	base_theme_type:  Maybe(Base_Theme_Type),
	scrollbar_gutter: Maybe(f64),
}

Base_Theme_Type :: enum u8 {
	Light,
	Dark,
}

Sticky_Specs :: struct {
	top_offset: f64,
	height:     f64,
}

// ---------------------------------------------------------------------------------------------------------------------
// Events and observed nodes (used by managers/ and components/)

// LineEventBaseProps, and DiffLineEventBaseProps when `is_diff`.
Line_Event_Base_Props :: struct {
	is_diff:         bool,
	line_number:     int,
	line_element:    ^dom.Element,
	number_element:  ^dom.Element,
	number_column:   bool,
	annotation_side: Annotation_Side, // is_diff
	line_type:       Line_Types, // is_diff
}

// TokenEventBase, and DiffTokenEventBaseProps when `is_diff`.
Token_Event_Base :: struct {
	is_diff:         bool,
	line_number:     int,
	line_char_start: int,
	line_char_end:   int,
	token_text:      string16, // valid during the event
	token_element:   ^dom.Element,
	side:            Annotation_Side, // is_diff
}

Observed_Annotation_Column :: struct {
	container:    ^dom.Element,
	child:        ^dom.Element,
	child_height: f64,
}

Observed_Annotation_Nodes :: struct {
	column1:        Observed_Annotation_Column,
	column2:        Observed_Annotation_Column,
	current_height: Maybe(f64), // nil: auto
}

Observed_Grid_Nodes :: struct {
	code_element:           ^dom.Element,
	number_element:         ^dom.Element, // may be nil
	code_width:             Maybe(f64), // nil: auto
	number_width:           f64,
	apply_column_variables: bool,
}

// ---------------------------------------------------------------------------------------------------------------------
// Names used in attributes and slots

selection_side_name :: proc(side: Selection_Side) -> string {
	return "deletions" if side == .Deletions else "additions"
}

code_column_type_name :: proc(type: Code_Column_Type) -> string {
	switch type {
	case .Unified: return "unified"
	case .Additions: return "additions"
	case .Deletions: return "deletions"
	}
	return ""
}

line_type_name :: proc(type: Line_Types) -> string {
	switch type {
	case .Context: return "context"
	case .Context_Expanded: return "context-expanded"
	case .Change_Deletion: return "change-deletion"
	case .Change_Addition: return "change-addition"
	}
	return ""
}

change_type_name :: proc(type: Change_Types) -> string {
	switch type {
	case .Change: return "change"
	case .Rename_Pure: return "rename-pure"
	case .Rename_Changed: return "rename-changed"
	case .New: return "new"
	case .Deleted: return "deleted"
	}
	return ""
}

hunk_separators_name :: proc(type: Hunk_Separators) -> string {
	switch type {
	case .Line_Info: return "line-info"
	case .Line_Info_Basic: return "line-info-basic"
	case .Simple: return "simple"
	case .Metadata: return "metadata"
	case .Custom: return "custom"
	}
	return ""
}

merge_conflict_resolution_name :: proc(resolution: Merge_Conflict_Resolution) -> string {
	switch resolution {
	case .Current: return "current"
	case .Incoming: return "incoming"
	case .Both: return "both"
	}
	return ""
}
