// Ported from vscode/src/vs/editor/common/model.ts (MIT)
//
// `ITextModel` is `^Text_Model` (text_model.odin); its parts are `^Bracket_Pairs_Text_Model_Part`, `^Guides_Text_Model_Part`
// and `^Tokenization_Text_Model_Part`. `ITextBuffer` is `^Piece_Tree_Text_Buffer`, `ITextBufferFactory` and
// `ITextBufferBuilder` are the types of piece_tree_text_buffer_builder.odin, `IGlyphMarginLanesModel` is
// `^Glyph_Margin_Lanes_Model`.
package editor_common

import "hc:base"
import "hc:regex"

// Vertical lane in the overview ruler. 0 = not given, which means Center.
Overview_Ruler_Lane :: enum u8 {
	Left   = 1,
	Center = 2,
	Right  = 4,
	Full   = 7,
}

// Vertical lane in the glyph margin. 0 = not given, which means Center.
Glyph_Margin_Lane :: enum u8 {
	Left   = 1,
	Center = 2,
	Right  = 3,
}

// Where the minimap renders a decoration.
Minimap_Position :: enum u8 {
	Inline = 1,
	Gutter = 2,
}

Minimap_Section_Header_Style :: enum u8 {
	Normal     = 1,
	Underlined = 2,
}

// A CSS color or an id of the color registry. nil = none.
Decoration_Color :: union {
	string,
	base.Theme_Color,
}

Model_Decoration_Glyph_Margin_Options :: struct {
	position:     Glyph_Margin_Lane,
	persist_lane: bool, // keep the lane reserved for every line of the model
}

// Also upstream's class of the same name: `resolved_color` is the cache of ..._get_color in text_model.odin, callers leave it.
Model_Decoration_Overview_Ruler_Options :: struct {
	color:          Decoration_Color,
	dark_color:     Decoration_Color,
	position:       Overview_Ruler_Lane,
	resolved_color: string,
}

// See Model_Decoration_Overview_Ruler_Options about `resolved_color`.
Model_Decoration_Minimap_Options :: struct {
	color:                Decoration_Color,
	dark_color:           Decoration_Color,
	position:             Minimap_Position,
	section_header_style: Maybe(Minimap_Section_Header_Style),
	section_header_text:  string,
	resolved_color:       Maybe(base.Color),
}

// `IModelDecorationOptions` and the class `ModelDecorationOptions` in one. "" and nil mean "not given".
// Decorations keep pointers to options; see text_model.odin for model_decoration_options_register (lives forever) and
// model_decoration_options_create_dynamic (reference counted in `refs`; 0 = never freed).
Model_Decoration_Options :: struct {
	refs:                                     int,
	description:                              string, // for debugging
	stickiness:                               Tracked_Range_Stickiness,
	class_name:                               string,
	should_fill_line_on_line_break:           bool,
	block_class_name:                         string,
	block_is_after_end:                       bool,
	block_does_not_collapse:                  bool,
	block_padding:                            Maybe([4]f64), // top, right, bottom, left
	glyph_margin_hover_message:               []base.Markdown_String,
	hover_message:                            []base.Markdown_String,
	hover_message_copy_content:               string16,
	line_number_hover_message:                []base.Markdown_String,
	is_whole_line:                            bool,
	show_if_collapsed:                        bool,
	collapse_on_replace_edit:                 bool,
	z_index:                                  int,
	overview_ruler:                           ^Model_Decoration_Overview_Ruler_Options,
	minimap:                                  ^Model_Decoration_Minimap_Options,
	glyph_margin_class_name:                  string,
	glyph_margin:                             Maybe(Model_Decoration_Glyph_Margin_Options),
	line_height:                              f64, // multiplier; 0 = not given
	font_family:                              string,
	font_size:                                string,
	font_weight:                              string,
	font_style:                               string,
	lines_decorations_class_name:             string,
	lines_decorations_tooltip:                string,
	line_number_class_name:                   string,
	first_line_decoration_class_name:         string,
	margin_class_name:                        string,
	inline_class_name:                        string,
	inline_class_name_affects_letter_spacing: bool,
	before_content_class_name:                string,
	after_content_class_name:                 string,
	after:                                    ^Injected_Text_Options,
	before:                                   ^Injected_Text_Options,
	hide_in_comment_tokens:                   bool,
	hide_in_string_tokens:                    bool,
	affects_font:                             bool,
	text_direction:                           Maybe(Text_Direction),
}

Text_Direction :: enum u8 {
	LTR = 0,
	RTL = 1,
}

// Text that is rendered before or after a decoration and is not part of the document.
Injected_Text_Options :: struct {
	content:                                  string16, // no line breaks
	tokens:                                   ^Token_Array, // nil = one token
	inline_class_name:                        string,
	inline_class_name_affects_letter_spacing: bool,
	width_in_em:                              Maybe(f64), // fixed width instead of the measured one
	attached_data:                            any, // found again on mouse events; the owner of the decoration keeps it alive
	cursor_stops:                             Injected_Text_Cursor_Stops,
}

Injected_Text_Cursor_Stops :: enum u8 {
	Both,
	Right,
	Left,
	None,
}

// New decoration for delta_decorations. The model takes its own reference to the options.
Model_Delta_Decoration :: struct {
	range:   Range,
	options: ^Model_Decoration_Options,
}

// Borrowed from the model until its next edit or decoration change.
Model_Decoration :: struct {
	id:       string,
	owner_id: int, // 0 = belongs to nobody
	range:    Range,
	options:  ^Model_Decoration_Options,
}

// Only valid inside the callback of text_model_change_decorations. Returned ids are borrowed until the decoration is removed.
Model_Decorations_Change_Accessor :: struct {
	data:                      rawptr,
	add_decoration:            proc(data: rawptr, range: Range, options: ^Model_Decoration_Options) -> string,
	change_decoration:         proc(data: rawptr, id: string, new_range: Range),
	change_decoration_options: proc(data: rawptr, id: string, new_options: ^Model_Decoration_Options),
	remove_decoration:         proc(data: rawptr, id: string),
	// The slice is owned by the caller.
	delta_decorations:         proc(data: rawptr, old_decorations: []string, new_decorations: []Model_Delta_Decoration) -> []string,
}

End_Of_Line_Preference :: enum u8 {
	Text_Defined = 0,
	LF           = 1,
	CRLF         = 2,
}

Default_End_Of_Line :: enum u8 {
	LF   = 1,
	CRLF = 2,
}

End_Of_Line_Sequence :: enum u8 {
	LF   = 0,
	CRLF = 1,
}

Single_Edit_Operation_Identifier :: struct {
	major: int,
	minor: int,
}

Identified_Single_Edit_Operation :: struct {
	using operation:         Single_Edit_Operation,
	identifier:              Maybe(Single_Edit_Operation_Identifier),
	is_auto_whitespace_edit: bool, // the inserted whitespace may be trimmed later
	is_tracked:              bool, // part of a command that tracks its selection
}

Valid_Edit_Operation :: struct {
	identifier:  Maybe(Single_Edit_Operation_Identifier),
	range:       Range,
	text:        string16,
	text_change: Text_Change,
}

// Computes the selections after an edit. nil keeps none; the result is owned by the caller of `call` (context.allocator).
Cursor_State_Computer :: struct {
	data: rawptr,
	call: proc(data: rawptr, inverse_edit_operations: []Valid_Edit_Operation) -> []Selection,
}

// Value of an `indent_size` that follows the tab size (`'tabSize'` upstream).
INDENT_SIZE_TAB_SIZE :: min(int)

Bracket_Pair_Colorization_Options :: struct {
	enabled:                                 bool,
	independent_color_pool_per_bracket_type: bool,
}

Text_Model_Resolved_Options :: struct {
	tab_size:                          int,
	indent_size:                       int, // always a real size
	indent_size_is_tab_size:           bool,
	insert_spaces:                     bool,
	default_eol:                       Default_End_Of_Line,
	trim_auto_whitespace:              bool,
	bracket_pair_colorization_options: Bracket_Pair_Colorization_Options,
}

// `indent_size` may be INDENT_SIZE_TAB_SIZE.
text_model_resolved_options_create :: proc(
	tab_size, indent_size: int,
	insert_spaces: bool,
	default_eol: Default_End_Of_Line,
	trim_auto_whitespace: bool,
	bracket_pair_colorization_options: Bracket_Pair_Colorization_Options,
) -> Text_Model_Resolved_Options {
	tab := max(1, tab_size)
	follows := indent_size == INDENT_SIZE_TAB_SIZE
	return {
		tab_size = tab,
		indent_size = tab if follows else max(1, indent_size),
		indent_size_is_tab_size = follows,
		insert_spaces = insert_spaces,
		default_eol = default_eol,
		trim_auto_whitespace = trim_auto_whitespace,
		bracket_pair_colorization_options = bracket_pair_colorization_options,
	}
}

// The indent size, or INDENT_SIZE_TAB_SIZE.
text_model_resolved_options_original_indent_size :: proc(o: Text_Model_Resolved_Options) -> int {
	return INDENT_SIZE_TAB_SIZE if o.indent_size_is_tab_size else o.indent_size
}

text_model_resolved_options_equals :: proc(a, b: Text_Model_Resolved_Options) -> bool {
	return a == b
}

text_model_resolved_options_create_change_event :: proc(o, new_opts: Text_Model_Resolved_Options) -> Model_Options_Changed_Event {
	return {
		tab_size = o.tab_size != new_opts.tab_size,
		indent_size = o.indent_size != new_opts.indent_size,
		insert_spaces = o.insert_spaces != new_opts.insert_spaces,
		trim_auto_whitespace = o.trim_auto_whitespace != new_opts.trim_auto_whitespace,
	}
}

Text_Model_Creation_Options :: struct {
	tab_size:                          int,
	indent_size:                       int, // or INDENT_SIZE_TAB_SIZE
	insert_spaces:                     bool,
	detect_indentation:                bool,
	trim_auto_whitespace:              bool,
	default_eol:                       Default_End_Of_Line,
	is_for_simple_widget:              bool,
	large_file_optimizations:          bool,
	bracket_pair_colorization_options: Bracket_Pair_Colorization_Options,
}

Text_Model_Update_Options :: struct {
	tab_size:                     Maybe(int),
	indent_size:                  Maybe(int), // or INDENT_SIZE_TAB_SIZE
	insert_spaces:                Maybe(bool),
	trim_auto_whitespace:         Maybe(bool),
	bracket_colorization_options: Maybe(Bracket_Pair_Colorization_Options),
}

// `matches` is nil if it was not asked for; groups that did not take part are "". Owned like the result that contains it.
Find_Match :: struct {
	range:   Range,
	matches: []string16,
}

// What a decoration does when text is typed at its edges.
Tracked_Range_Stickiness :: enum u8 {
	Always_Grows_When_Typing_At_Edges = 0,
	Never_Grows_When_Typing_At_Edges  = 1,
	Grows_Only_When_Typing_Before     = 2,
	Grows_Only_When_Typing_After      = 3,
}

// Reads a whole model in chunks. The text stays the same while the model is edited.
Text_Snapshot :: struct {
	data:    rawptr,
	read:    proc(data: rawptr) -> (chunk: string16, ok: bool), // borrowed until the next read
	destroy: proc(data: rawptr), // may be nil
}

Visible_Lines :: struct {
	start_line_number: int,
	end_line_number:   int,
}

// How a view tells the model which lines it shows. Identified by `data`.
Attached_View :: struct {
	data:              rawptr,
	// `stabilized` is true once the user stopped scrolling.
	set_visible_lines: proc(data: rawptr, visible_lines: []Visible_Lines, stabilized: bool),
}

Position_Affinity :: enum u8 {
	Left                   = 0,
	Right                  = 1,
	None                   = 2,
	Left_Of_Injected_Text  = 3,
	Right_Of_Injected_Text = 4,
}

FIRST_LINE_DETECTION_LENGTH_LIMIT :: 1000

Valid_Annotated_Edit_Operation :: Identified_Single_Edit_Operation

// How to run a search: with `regex`, or with `simple_search` if that is not empty.
Search_Data :: struct {
	regex:           ^regex.Regex,
	word_separators: ^Word_Character_Classifier, // borrowed from the cache, may be nil
	simple_search:   string16,
}

Internal_Model_Content_Change :: struct {
	using change:       Model_Content_Change,
	force_move_markers: bool,
}

// Slices and texts are owned by the caller of apply_edits.
Apply_Edits_Result :: struct {
	reverse_edits:                     []Valid_Edit_Operation, // nil if not asked for
	changes:                           []Internal_Model_Content_Change,
	trim_auto_whitespace_line_numbers: []int, // nil if not asked for
}

should_synchronize_model :: proc(model: ^Text_Model) -> bool {
	return !text_model_is_too_large_for_syncing(model) && !model.is_for_simple_widget
}
