// Ported from vscode/src/vs/editor/common/config/editorOptions.ts (MIT)
// Every editor option: raw input, validation, defaults and computed values. The settings schema is in editor_configuration_schema.odin.
package editor_common

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:net"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"

import "hc:base"
import "hc:platform"
import "hc:regex"

// ---- typed options
//
// Enum values are upstream's strings in Ada_Case ('wordWrapColumn' is .Word_Wrap_Column); editor_option_enum_string turns
// them back.

Editor_Auto_Closing_Strategy :: enum u8 {Always, Language_Defined, Before_Whitespace, Never}
Editor_Auto_Surround_Strategy :: enum u8 {Language_Defined, Quotes, Brackets, Never}
Editor_Auto_Closing_Edit_Strategy :: enum u8 {Always, Auto, Never}
Editor_Auto_Indent_Strategy :: enum u8 {None, Keep, Brackets, Advanced, Full} // ordered: compared with < and >=

Accept_Suggestion_On_Enter :: enum u8 {On, Smart, Off}
Cursor_Smooth_Caret_Animation :: enum u8 {Off, Explicit, On}
Cursor_Surrounding_Lines_Style :: enum u8 {Default, All}
Cursor_Shape :: enum u8 {Square, Rounded}
Experimental_Gpu_Acceleration :: enum u8 {Off, On, Editor_View}
Experimental_Whitespace_Rendering :: enum u8 {Svg, Font, Off}
Folding_Strategy :: enum u8 {Auto, Indentation}
Fullwidth_Character_Width :: enum u8 {Font, Two_Cells}
Match_Brackets :: enum u8 {Always, Near, Never}
Mouse_Style :: enum u8 {Text, Default, Copy}
Mouse_Middle_Click_Action :: enum u8 {Default, Open_Link, Ctrl_Left_Click}
Multi_Cursor_Modifier :: enum u8 {Alt_Key, Meta_Key, Ctrl_Key}
Multi_Cursor_Paste :: enum u8 {Spread, Full}
Occurrences_Highlight :: enum u8 {Off, Single_File, Multi_File}
Peek_Widget_Default_Focus :: enum u8 {Tree, Editor}
Render_Final_Newline :: enum u8 {Off, On, Dimmed}
Render_Line_Highlight :: enum u8 {None, Gutter, Line, All}
Render_Validation_Decorations :: enum u8 {Editable, On, Off}
Render_Whitespace :: enum u8 {None, Boundary, Selection, Trailing, All}
Selected_Text_Match_Mode :: enum u8 {Find_Options, Case_Sensitive, Case_Insensitive}
Show_Folding_Controls :: enum u8 {Always, Never, Mouseover}
Snippet_Suggestions :: enum u8 {Top, Bottom, Inline, None}
Suggest_Selection :: enum u8 {First, Recently_Used, Recently_Used_By_Prefix}
Tab_Completion :: enum u8 {On, Off, Only_Snippets}
Unusual_Line_Terminators :: enum u8 {Auto, Off, Prompt}
Word_Break :: enum u8 {Normal, Keep_All}
Word_Wrap :: enum u8 {Off, On, Word_Wrap_Column, Bounded}
Word_Wrap_Override :: enum u8 {Off, On, Inherit}
Wrapping_Strategy :: enum u8 {Simple, Advanced}
Default_Color_Decorators :: enum u8 {Auto, Always, Never}
Color_Decorators_Activated_On :: enum u8 {Click_And_Hover, Hover, Click}

Wrapping_Indent :: enum u8 {
	None        = 0, // wrapped lines begin at column 1
	Same        = 1, // the indentation of the parent
	Indent      = 2, // +1 indentation toward the parent
	Deep_Indent = 3, // +2 indentation toward the parent
}

Text_Editor_Cursor_Blinking_Style :: enum u8 {
	Hidden = 0,
	Blink  = 1,
	Smooth = 2, // blinking with smooth fading
	Phase  = 3, // blinking with prolonged filled state and smooth fading
	Expand = 4, // expand collapse animation on the y axis
	Solid  = 5, // no blinking
}

Text_Editor_Cursor_Style :: enum u8 {
	Line           = 1, // a vertical line between two characters
	Block          = 2, // on top of a character
	Underline      = 3, // a horizontal line under a character
	Line_Thin      = 4,
	Block_Outline  = 5,
	Underline_Thin = 6,
}

Editor_Comments_Options :: struct {
	insert_space:       bool, // after the line comment token and inside the block comment tokens
	ignore_empty_lines: bool, // when inserting line comments
}

Seed_Search_String_From_Selection :: enum u8 {Never, Always, Selection}
Auto_Find_In_Selection :: enum u8 {Never, Always, Multiline}
Find_History :: enum u8 {Never, Workspace}

Editor_Find_Options :: struct {
	cursor_move_on_type:               bool, // the cursor moves to find matches while typing
	find_on_type:                      bool,
	seed_search_string_from_selection: Seed_Search_String_From_Selection,
	auto_find_in_selection:            Auto_Find_In_Selection,
	global_find_clipboard:             bool, // the shared find clipboard of macOS
	add_extra_space_on_top:            bool, // the find widget adds lines on top of the editor
	loop:                              bool,
	close_on_result:                   bool,
	history:                           Find_History,
	replace_history:                   Find_History,
}

Go_To_Location_Values :: enum u8 {Peek, Goto_And_Peek, Goto}

Go_To_Location_Options :: struct {
	multiple:                            Go_To_Location_Values,
	multiple_definitions:                Go_To_Location_Values,
	multiple_type_definitions:           Go_To_Location_Values,
	multiple_declarations:               Go_To_Location_Values,
	multiple_implementations:            Go_To_Location_Values,
	multiple_references:                 Go_To_Location_Values,
	multiple_tests:                      Go_To_Location_Values,
	alternative_definition_command:      string,
	alternative_type_definition_command: string,
	alternative_declaration_command:     string,
	alternative_implementation_command:  string,
	alternative_reference_command:       string,
	alternative_tests_command:           string,
}

Hover_Enabled :: enum u8 {On, Off, On_Keyboard_Modifier}

Editor_Hover_Options :: struct {
	enabled:                Hover_Enabled,
	delay:                  int, // ms before the hover shows
	sticky:                 bool, // the hover can be clicked and its contents selected
	hiding_delay:           int, // ms the hover stays after the mouse left; needs `sticky`
	above:                  bool, // prefer to show it above the line
	show_long_line_warning: bool,
}

Editor_Markdown_Images_Options :: struct {
	allow_all_origins: bool, // `allowedOrigins: true`
	allowed_origins:   []string, // normalized, see get_url_origin
}

Overview_Ruler_Position :: struct {
	width:  int,
	height: int,
	top:    int,
	right:  int,
}

Render_Minimap :: enum u8 {None, Text, Blocks}

Editor_Minimap_Layout_Info :: struct {
	render_minimap:                  Render_Minimap,
	minimap_left:                    int,
	minimap_width:                   int,
	minimap_height_is_editor_height: bool,
	minimap_is_sampling:             bool,
	minimap_scale:                   int,
	minimap_line_height:             f64,
	minimap_canvas_inner_width:      int,
	minimap_canvas_inner_height:     int,
	minimap_canvas_outer_width:      f64,
	minimap_canvas_outer_height:     f64,
}

// The internal layout details of the editor, in px.
Editor_Layout_Info :: struct {
	width:                             int, // full editor
	height:                            int,
	glyph_margin_left:                 int,
	glyph_margin_width:                int,
	glyph_margin_decoration_lane_count: int,
	line_numbers_left:                 int,
	line_numbers_width:                int,
	decorations_left:                  int,
	decorations_width:                 int,
	content_left:                      int, // the actual text
	content_width:                     int,
	minimap:                           Editor_Minimap_Layout_Info,
	viewport_column:                   int, // columns of typical characters that fit on a viewport line
	is_word_wrap_minified:             bool,
	is_viewport_wrapping:              bool,
	wrapping_column:                   int,
	vertical_scrollbar_width:          int,
	horizontal_scrollbar_height:       int,
	overview_ruler:                    Overview_Ruler_Position,
}

Show_Lightbulb_Icon_Mode :: enum u8 {Off, On_Code, On}

Editor_Lightbulb_Options :: struct {
	enabled: Show_Lightbulb_Icon_Mode,
}

Sticky_Scroll_Default_Model :: enum u8 {Outline_Model, Folding_Provider_Model, Indentation_Model}

Editor_Sticky_Scroll_Options :: struct {
	enabled:            bool,
	max_line_count:     int,
	default_model:      Sticky_Scroll_Default_Model,
	scroll_with_editor: bool, // scroll horizontally with the editor
}

Inlay_Hints_Enabled :: enum u8 {On, Off, Off_Unless_Pressed, On_Unless_Pressed}

Editor_Inlay_Hints_Options :: struct {
	enabled:        Inlay_Hints_Enabled,
	font_size:      int, // 0: 90% of the editor font size
	font_family:    string, // "": the editor font family
	padding:        bool,
	maximum_length: int, // of all hints of a line; 0: unlimited
}

Minimap_Autohide :: enum u8 {None, Mouseover, Scroll}
Minimap_Side :: enum u8 {Right, Left}
Minimap_Size :: enum u8 {Proportional, Fill, Fit}
Minimap_Show_Slider :: enum u8 {Always, Mouseover}

Editor_Minimap_Options :: struct {
	enabled:                       bool,
	autohide:                      Minimap_Autohide,
	side:                          Minimap_Side,
	size:                          Minimap_Size,
	show_slider:                   Minimap_Show_Slider,
	render_characters:             bool, // the actual text, not color blocks
	max_column:                    int,
	scale:                         int, // 1, 2 or 3
	show_region_section_headers:   bool,
	show_mark_section_headers:     bool,
	mark_section_header_regex:     string, // has a group `label`, optionally `separator`
	section_header_font_size:      f64,
	section_header_letter_spacing: f64, // px
}

Internal_Editor_Padding_Options :: struct {
	top:    int,
	bottom: int,
}

Internal_Parameter_Hint_Options :: struct {
	enabled: bool,
	cycle:   bool,
}

Quick_Suggestions_Value :: enum u8 {On, Inline, Off, Off_When_Inline_Completions}

Internal_Quick_Suggestions_Options :: struct {
	other:    Quick_Suggestions_Value,
	comments: Quick_Suggestions_Value,
	strings:  Quick_Suggestions_Value,
}

Render_Line_Numbers_Type :: enum u8 {Off, On, Relative, Interval, Custom}

// Returns the text for a line number, allocated from `allocator`.
Line_Numbers_Function :: struct {
	data: rawptr,
	call: proc(data: rawptr, line_number: int, allocator: runtime.Allocator) -> string,
}

Internal_Editor_Render_Line_Numbers_Options :: struct {
	render_type: Render_Line_Numbers_Type,
	render_fn:   Line_Numbers_Function, // set for .Custom
}

Ruler_Option :: struct {
	column: int,
	color:  Maybe(string),
}

Internal_Editor_Scrollbar_Options :: struct {
	arrow_size:                                    int,
	vertical:                                      base.Scrollbar_Visibility,
	horizontal:                                    base.Scrollbar_Visibility,
	use_shadows:                                   bool,
	vertical_has_arrows:                           bool,
	horizontal_has_arrows:                         bool,
	handle_mouse_wheel:                            bool,
	always_consume_mouse_wheel:                    bool,
	horizontal_scrollbar_size:                     int,
	horizontal_slider_size:                        int,
	vertical_scrollbar_size:                       int,
	vertical_slider_size:                          int,
	scroll_by_page:                                bool, // gutter clicks move by page, not to the position
	ignore_horizontal_scrollbar_in_content_height: bool,
}

// `boolean | 'inUntrustedWorkspace'`
Unicode_Highlight_Setting :: enum u8 {False, True, In_Untrusted_Workspace}

Internal_Unicode_Highlight_Options :: struct {
	non_basic_ascii:      Unicode_Highlight_Setting,
	invisible_characters: bool,
	ambiguous_characters: bool,
	include_comments:     Unicode_Highlight_Setting,
	include_strings:      Unicode_Highlight_Setting,
	allowed_characters:   []string, // the keys of upstream's Record<string, true>
	allowed_locales:      []string, // locales, `_os` or `_vscode`
}

UNICODE_HIGHLIGHT_ALLOWED_CHARACTERS_KEY :: "editor.unicodeHighlight.allowedCharacters"
UNICODE_HIGHLIGHT_INVISIBLE_CHARACTERS_KEY :: "editor.unicodeHighlight.invisibleCharacters"
UNICODE_HIGHLIGHT_NON_BASIC_ASCII_KEY :: "editor.unicodeHighlight.nonBasicASCII"
UNICODE_HIGHLIGHT_AMBIGUOUS_CHARACTERS_KEY :: "editor.unicodeHighlight.ambiguousCharacters"
UNICODE_HIGHLIGHT_INCLUDE_COMMENTS_KEY :: "editor.unicodeHighlight.includeComments"
UNICODE_HIGHLIGHT_INCLUDE_STRINGS_KEY :: "editor.unicodeHighlight.includeStrings"
UNICODE_HIGHLIGHT_ALLOWED_LOCALES_KEY :: "editor.unicodeHighlight.allowedLocales"

Suggest_Preview_Mode :: enum u8 {Prefix, Subword, Subword_Smart}
Inline_Suggest_Show_Toolbar :: enum u8 {Always, On_Hover, Never}
Allow_Code_Shifting :: enum u8 {Always, Horizontal, Never}
Render_Side_By_Side :: enum u8 {Never, Auto}
Show_On_Suggest_Conflict :: enum u8 {Always, Never, When_Suggest_List_Is_Incomplete}

Internal_Inline_Suggest_Options :: struct {
	enabled:                            bool,
	mode:                               Suggest_Preview_Mode,
	show_toolbar:                       Inline_Suggest_Show_Toolbar,
	syntax_highlighting_enabled:        bool,
	suppress_suggestions:               bool,
	min_show_delay:                     int,
	suppress_in_snippet_mode:           bool,
	keep_on_blur:                       bool,
	font_family:                        string, // or "default"
	edits:                              Inline_Suggest_Edits_Options,
	trigger_command_on_provider_change: bool,
	experimental:                       Inline_Suggest_Experimental_Options,
}

Inline_Suggest_Edits_Options :: struct {
	allow_code_shifting:                   Allow_Code_Shifting,
	render_side_by_side:                   Render_Side_By_Side,
	show_collapsed:                        bool,
	show_long_distance_hint:               bool,
	long_distance_hint_context_line_count: int,
	enabled:                               bool,
}

Inline_Suggest_Experimental_Options :: struct {
	suppress_inline_suggestions: string,
	empty_response_information:  bool,
	show_on_suggest_conflict:    Show_On_Suggest_Conflict,
}

Internal_Bracket_Pair_Colorization_Options :: struct {
	enabled:                                bool,
	independent_color_pool_per_bracket_type: bool,
}

Bracket_Guides_Setting :: enum u8 {False, True, Active} // `boolean | 'active'`
Highlight_Active_Indentation :: enum u8 {False, True, Always} // `boolean | 'always'`

Internal_Guides_Options :: struct {
	bracket_pairs:                 Bracket_Guides_Setting, // vertical guides
	bracket_pairs_horizontal:      Bracket_Guides_Setting,
	highlight_active_bracket_pair: bool,
	indentation:                   bool,
	highlight_active_indentation:  Highlight_Active_Indentation,
}

Suggest_Insert_Mode :: enum u8 {Insert, Replace}
Suggest_Selection_Mode :: enum u8 {Always, Never, When_Trigger_Character, When_Quick_Suggestion}

Internal_Suggest_Options :: struct {
	insert_mode:                       Suggest_Insert_Mode,
	filter_graceful:                   bool,
	snippets_prevent_quick_suggestions: bool,
	locality_bonus:                    bool, // favors words close to the cursor
	share_suggest_selections:          bool,
	selection_mode:                    Suggest_Selection_Mode,
	reopen_on_delete:                  bool,
	show_icons:                        bool,
	show_status_bar:                   bool,
	preview:                           bool,
	preview_mode:                      Suggest_Preview_Mode,
	show_inline_details:               bool,
	fit_width_to_details:              bool,
	show_methods:                      bool,
	show_functions:                    bool,
	show_constructors:                 bool,
	show_deprecated:                   bool,
	match_on_word_start_only:          bool,
	show_fields:                       bool,
	show_variables:                    bool,
	show_classes:                      bool,
	show_structs:                      bool,
	show_interfaces:                   bool,
	show_modules:                      bool,
	show_properties:                   bool,
	show_events:                       bool,
	show_operators:                    bool,
	show_units:                        bool,
	show_values:                       bool,
	show_constants:                    bool,
	show_enums:                        bool,
	show_enum_members:                 bool,
	show_keywords:                     bool,
	show_words:                        bool,
	show_colors:                       bool,
	show_files:                        bool,
	show_references:                   bool,
	show_folders:                      bool,
	show_type_parameters:              bool,
	show_issues:                       bool,
	show_users:                        bool,
	show_snippets:                     bool,
}

Smart_Select_Options :: struct {
	select_leading_and_trailing_whitespace: bool,
	select_subwords:                        bool,
}

Editor_Wrapping_Info :: struct {
	is_dominated_by_long_lines: bool,
	is_word_wrap_minified:      bool,
	is_viewport_wrapping:       bool,
	wrapping_column:            int,
}

Show_Drop_Selector :: enum u8 {After_Drop, Never}
Show_Paste_Selector :: enum u8 {After_Paste, Never}

Editor_Drop_Into_Editor_Options :: struct {
	enabled:            bool,
	show_drop_selector: Show_Drop_Selector,
}

Editor_Paste_As_Options :: struct {
	enabled:             bool,
	show_paste_selector: Show_Paste_Selector,
}

MINIMAP_GUTTER_WIDTH :: 8 // px

FONT_LIGATURES_OFF :: `"liga" off, "calt" off` // EditorFontLigatures.OFF
FONT_LIGATURES_ON :: `"liga" on, "calt" on`

WORD_WRAP_BREAK_AFTER_CHARACTERS :: " \t})]?|/&.,;¢°′″‰℃、。｡､￠，．：；？！％・･ゝゞヽヾーァィゥェォッャュョヮヵヶぁぃぅぇぉっゃゅょゎゕゖㇰㇱㇲㇳㇴㇵㇶㇷㇸㇹㇺㇻㇼㇽㇾㇿ々〻ｧｨｩｪｫｬｭｮｯｰ”〉》」』】〕）］｝｣"
WORD_WRAP_BREAK_BEFORE_CHARACTERS :: "([{‘“〈《「『【〔（［｛｢£¥＄￡￥+＋"

@(private = "file")
SUGGEST_DEFAULTS :: Internal_Suggest_Options {
	insert_mode              = .Insert,
	filter_graceful          = true,
	selection_mode           = .Always,
	show_icons               = true,
	preview_mode             = .Subword_Smart,
	show_inline_details      = true,
	show_methods             = true,
	show_functions           = true,
	show_constructors        = true,
	show_deprecated          = true,
	match_on_word_start_only = true,
	show_fields              = true,
	show_variables           = true,
	show_classes             = true,
	show_structs             = true,
	show_interfaces          = true,
	show_modules             = true,
	show_properties          = true,
	show_events              = true,
	show_operators           = true,
	show_units               = true,
	show_values              = true,
	show_constants           = true,
	show_enums               = true,
	show_enum_members        = true,
	show_keywords            = true,
	show_words               = true,
	show_colors              = true,
	show_files               = true,
	show_references          = true,
	show_folders             = true,
	show_type_parameters     = true,
	show_snippets            = true,
	show_users               = true,
	show_issues              = true,
}

@(private = "file")
default_allowed_locales := [?]string{"_os", "_vscode"}

// ---- raw options

// IEditorOptions. A nil value is `undefined`; values are what upstream accepts, for example
// `raw.values[.Word_Wrap] = "on"` or an object for .Minimap. Who fills it owns the values.
Editor_Options :: struct {
	values:            [Editor_Option]base.Js_Value,
	line_numbers_fn:   Line_Numbers_Function, // `lineNumbers` as a function; wins over values[.Line_Numbers]
	read_only_message: ^base.Markdown_String, // `readOnlyMessage`; borrowed
}

// The options below a settings object, such as the value of `editor`. The values are borrowed from `object`.
editor_options_from_object :: proc(object: ^base.Js_Object) -> (raw: Editor_Options) {
	for name, option in EDITOR_OPTION_NAMES do if name != "" do raw.values[option] = base.js_object_get(object, name)
	return
}

// By the name in the settings, without `editor.`.
editor_option_from_name :: proc(name: string) -> (option: Editor_Option, ok: bool) {
	if name == "" do return
	for n, o in EDITOR_OPTION_NAMES do if n == name do return o, true
	return
}

// `applyUpdate` on raw values: merges `update` into `value`, which is owned by `allocator`. `update` is only read.
// Upstream compares objects inside arrays by identity, this by value.
editor_option_apply_update :: proc(option: Editor_Option, value: ^base.Js_Value, update: base.Js_Value, allocator := context.allocator) -> (did_change: bool) {
	if option == .Unicode_Highlighting {
		// These two are atomic: they replace the old value, they do not merge with it.
		into, into_ok := value.(^base.Js_Object)
		from, from_ok := update.(^base.Js_Object)
		if into_ok && from_ok do for key in ([?]string{"allowedCharacters", "allowedLocales"}) {
			next := base.js_object_get(from, key)
			if base.js_value_is_falsy(next) || base.js_value_equals(base.js_object_get(into, key), next) do continue
			base.js_object_set(into, key, base.js_value_clone(next, allocator))
			did_change = true
		}
	}
	return apply_update(value, update, allocator) || did_change
}

// Applies every defined option of `update`. Returns true if a value changed.
editor_options_apply_update :: proc(raw: ^Editor_Options, update: ^Editor_Options, allocator := context.allocator) -> (did_change: bool) {
	for value, option in update.values {
		if value == nil do continue
		if option == .Line_Numbers && raw.line_numbers_fn.call != nil {
			raw.line_numbers_fn = {}
			did_change = true
		}
		if editor_option_apply_update(option, &raw.values[option], value, allocator) do did_change = true
	}
	if update.line_numbers_fn.call != nil && update.line_numbers_fn != raw.line_numbers_fn {
		raw.line_numbers_fn = update.line_numbers_fn
		did_change = true
	}
	if update.read_only_message != nil && update.read_only_message != raw.read_only_message {
		raw.read_only_message = update.read_only_message
		did_change = true
	}
	return
}

@(private = "file")
apply_update :: proc(value: ^base.Js_Value, update: base.Js_Value, allocator: runtime.Allocator) -> (did_change: bool) {
	into, into_ok := value.(^base.Js_Object)
	from, from_ok := update.(^base.Js_Object)
	if !into_ok || !from_ok {
		if base.js_value_equals(value^, update) do return false
		base.js_value_destroy(value^, allocator)
		value^ = base.js_value_clone(update, allocator)
		return true
	}
	cursor: base.Js_Map_Cursor
	for key, next in base.js_map_next(&from.props, &cursor) {
		if slot := base.js_map_get_ptr(&into.props, key); slot != nil {
			if apply_update(slot, next, allocator) do did_change = true
		} else if next != nil {
			base.js_object_set(into, key, base.js_value_clone(next, allocator))
			did_change = true
		}
	}
	return
}

// ---- events and computed options

Configuration_Changed_Event :: struct {
	values: [Editor_Option]bool,
}

configuration_changed_event_has_changed :: proc(e: ^Configuration_Changed_Event, id: Editor_Option) -> bool {
	return e.values[id]
}

Editor_Option :: enum u8 {
	Accept_Suggestion_On_Commit_Character,
	Accept_Suggestion_On_Enter,
	Accessibility_Support,
	Accessibility_Page_Size,
	Allow_Overflow,
	Allow_Variable_Line_Heights,
	Allow_Variable_Fonts,
	Allow_Variable_Fonts_In_Accessibility_Mode,
	Aria_Label,
	Aria_Required,
	Auto_Closing_Brackets,
	Auto_Closing_Comments,
	Screen_Reader_Announce_Inline_Suggestion,
	Auto_Closing_Delete,
	Auto_Closing_Overtype,
	Auto_Closing_Quotes,
	Auto_Indent,
	Auto_Indent_On_Paste,
	Auto_Indent_On_Paste_Within_String,
	Automatic_Layout,
	Auto_Surround,
	Bracket_Pair_Colorization,
	Guides,
	Code_Lens,
	Code_Lens_Font_Family,
	Code_Lens_Font_Size,
	Color_Decorators,
	Color_Decorators_Limit,
	Column_Selection,
	Comments,
	Contextmenu,
	Copy_With_Syntax_Highlighting,
	Cursor_Blinking,
	Cursor_Smooth_Caret_Animation,
	Cursor_Style,
	Cursor_Surrounding_Lines,
	Cursor_Surrounding_Lines_Style,
	Cursor_Width,
	Cursor_Height,
	Disable_Layer_Hinting,
	Disable_Monospace_Optimizations,
	Dom_Read_Only,
	Drag_And_Drop,
	Drop_Into_Editor,
	Edit_Context,
	Empty_Selection_Clipboard,
	Experimental_Gpu_Acceleration,
	Experimental_Whitespace_Rendering,
	Extra_Editor_Class_Name,
	Fast_Scroll_Sensitivity,
	Find,
	Fixed_Overflow_Widgets,
	Folding,
	Folding_Strategy,
	Folding_Highlight,
	Folding_Imports_By_Default,
	Folding_Maximum_Regions,
	Unfold_On_Click_After_End_Of_Line,
	Font_Family,
	Font_Info,
	Font_Ligatures,
	Font_Size,
	Font_Weight,
	Font_Variations,
	Format_On_Paste,
	Format_On_Type,
	Glyph_Margin,
	Goto_Location,
	Hide_Cursor_In_Overview_Ruler,
	Hover,
	In_Diff_Editor,
	Inline_Suggest,
	Letter_Spacing,
	Lightbulb,
	Line_Decorations_Width,
	Line_Height,
	Line_Numbers,
	Line_Numbers_Min_Chars,
	Linked_Editing,
	Links,
	Markdown_Images,
	Match_Brackets,
	Minimap,
	Mouse_Style,
	Mouse_Wheel_Scroll_Sensitivity,
	Mouse_Wheel_Zoom,
	Multi_Cursor_Merge_Overlapping,
	Multi_Cursor_Modifier,
	Mouse_Middle_Click_Action,
	Multi_Cursor_Paste,
	Multi_Cursor_Limit,
	Occurrences_Highlight,
	Occurrences_Highlight_Delay,
	Occurrences_Highlight_From_All_Providers,
	Overtype_Cursor_Style,
	Overtype_On_Paste,
	Overview_Ruler_Border,
	Overview_Ruler_Lanes,
	Padding,
	Paste_As,
	Parameter_Hints,
	Peek_Widget_Default_Focus,
	Placeholder,
	Definition_Link_Opens_In_Peek,
	Quick_Suggestions,
	Quick_Suggestions_Delay,
	Read_Only,
	Read_Only_Message,
	Rename_On_Type,
	Render_Rich_Screen_Reader_Content,
	Render_Control_Characters,
	Render_Final_Newline,
	Render_Line_Highlight,
	Render_Line_Highlight_Only_When_Focus,
	Render_Validation_Decorations,
	Render_Whitespace,
	Reveal_Horizontal_Right_Padding,
	Rounded_Selection,
	Rulers,
	Scrollbar,
	Scroll_Beyond_Last_Column,
	Scroll_Beyond_Last_Line,
	Scroll_Predominant_Axis,
	Selection_Clipboard,
	Selection_Highlight,
	Selection_Highlight_Max_Length,
	Selection_Highlight_Multiline,
	Selected_Text_Match_Mode,
	Select_On_Line_Numbers,
	Show_Folding_Controls,
	Show_Unused,
	Snippet_Suggestions,
	Smart_Select,
	Smooth_Scrolling,
	Sticky_Scroll,
	Sticky_Tab_Stops,
	Stop_Rendering_Line_After,
	Suggest,
	Suggest_Font_Size,
	Suggest_Line_Height,
	Suggest_On_Trigger_Characters,
	Suggest_Selection,
	Tab_Completion,
	Tab_Index,
	Trim_Whitespace_On_Delete,
	Unicode_Highlighting,
	Unusual_Line_Terminators,
	Use_Shadow_DOM,
	Use_Tab_Stops,
	Word_Break,
	Word_Segmenter_Locales,
	Word_Separators,
	Word_Wrap,
	Word_Wrap_Break_After_Characters,
	Word_Wrap_Break_Before_Characters,
	Word_Wrap_Column,
	Word_Wrap_Override1,
	Word_Wrap_Override2,
	Wrapping_Indent,
	Wrapping_Strategy,
	Show_Deprecated,
	Inertial_Scroll,
	Inlay_Hints,
	Wrap_On_Escaped_Line_Feeds,
	Word_Wrap_Indicator,
	// Leave these at the end (because they have dependencies!)
	Effective_Cursor_Style,
	Editor_Class_Name,
	Pixel_Ratio,
	Tab_Focus_Mode,
	Layout_Info,
	Wrapping_Info,
	Default_Color_Decorators,
	Color_Decorators_Activated_On,
	Inline_Completions_Accessibility_Verbose,
	Effective_Edit_Context,
	Scroll_On_Middle_Click,
	Effective_Allow_Variable_Fonts,
	Double_Click_Selects_Block,
	Fullwidth_Character_Width,
	Effective_Fullwidth_Character_Width,
	Cursor_Shape,
}

// The value of every option, in the order of Editor_Option: `options.get(EditorOption.wordWrap)` is `options.word_wrap`.
// The same type holds validated values and, after editor_options_compute, the final ones.
Computed_Editor_Options :: struct {
	// Accept suggestions on provider defined characters. Defaults to true.
	accept_suggestion_on_commit_character: bool,
	// Accept suggestions on ENTER. Defaults to 'on'.
	accept_suggestion_on_enter: Accept_Suggestion_On_Enter,
	// Configure the editor's accessibility support. Defaults to 'auto'. It is best to leave this to 'auto'.
	accessibility_support: platform.Accessibility_Support,
	// Controls the number of lines in the editor that can be read out by a screen reader
	accessibility_page_size: int,
	// Allow content widgets and overflow widgets to overflow the editor viewport. Defaults to `true`.
	allow_overflow: bool,
	// This editor is allowed to use variable line heights.
	allow_variable_line_heights: bool,
	// This editor is allowed to use variable font-sizes and font-families
	allow_variable_fonts: bool,
	// This editor is allowed to use variable font-sizes and font-families in accessibility mode
	allow_variable_fonts_in_accessibility_mode: bool,
	// The aria label for the editor's textarea (when it is focused).
	aria_label: string,
	// Whether the aria-required attribute should be set on the editors textarea.
	aria_required: bool,
	// Options for auto closing brackets. Defaults to language defined behavior.
	auto_closing_brackets: Editor_Auto_Closing_Strategy,
	// Options for auto closing comments. Defaults to language defined behavior.
	auto_closing_comments: Editor_Auto_Closing_Strategy,
	// Control whether a screen reader announces inline suggestion content immediately.
	screen_reader_announce_inline_suggestion: bool,
	// Options for pressing backspace near quotes or bracket pairs.
	auto_closing_delete: Editor_Auto_Closing_Edit_Strategy,
	// Options for typing over closing quotes or brackets.
	auto_closing_overtype: Editor_Auto_Closing_Edit_Strategy,
	// Options for auto closing quotes. Defaults to language defined behavior.
	auto_closing_quotes: Editor_Auto_Closing_Strategy,
	// Controls whether the editor should automatically adjust the indentation when users type, paste, move or indent lines.
	auto_indent: Editor_Auto_Indent_Strategy,
	// Boolean which controls whether to autoindent on paste
	auto_indent_on_paste: bool,
	// Boolean which controls whether to autoindent on paste within a string when autoIndentOnPaste is enabled.
	auto_indent_on_paste_within_string: bool,
	// Enable that the editor will install a ResizeObserver to check if its container dom node size has changed.
	automatic_layout: bool,
	// Options for auto surrounding. Defaults to always allowing auto surrounding.
	auto_surround: Editor_Auto_Surround_Strategy,
	// Configures bracket pair colorization (disabled by default).
	bracket_pair_colorization: Internal_Bracket_Pair_Colorization_Options,
	// Controls the behavior of editor guides.
	guides: Internal_Guides_Options,
	// Show code lens Defaults to true.
	code_lens: bool,
	// Code lens font family. Defaults to editor font family.
	code_lens_font_family: string,
	// Code lens font size. Default to 90% of the editor font size
	code_lens_font_size: int,
	// Enable inline color decorators and color picker rendering.
	color_decorators: bool,
	// Controls the max number of color decorators that can be rendered in an editor at once.
	color_decorators_limit: int,
	// Enable that the selection with the mouse and keys is doing column selection. Defaults to false.
	column_selection: bool,
	// Control the behaviour of comments in the editor.
	comments: Editor_Comments_Options,
	// Enable custom contextmenu. Defaults to true.
	contextmenu: bool,
	// Syntax highlighting is copied.
	copy_with_syntax_highlighting: bool,
	// Control the cursor animation style, possible values are 'blink', 'smooth', 'phase', 'expand' and 'solid'.
	cursor_blinking: Text_Editor_Cursor_Blinking_Style,
	// Enable smooth caret animation. Defaults to 'off'.
	cursor_smooth_caret_animation: Cursor_Smooth_Caret_Animation,
	// Control the cursor style in insert mode. Defaults to 'line'.
	cursor_style: Text_Editor_Cursor_Style,
	// Controls the minimal number of visible leading and trailing lines surrounding the cursor. Defaults to 0.
	cursor_surrounding_lines: int,
	// Controls when `cursorSurroundingLines` should be enforced
	cursor_surrounding_lines_style: Cursor_Surrounding_Lines_Style,
	// Control the width of the cursor when cursorStyle is set to 'line'
	cursor_width: int,
	// Control the height of the cursor when cursorStyle is set to 'line'
	cursor_height: int,
	// Disable the use of `transform: translate3d(0px, 0px, 0px)` for the editor margin and lines layers.
	disable_layer_hinting: bool,
	// Disable the optimizations for monospace fonts. Defaults to false.
	disable_monospace_optimizations: bool,
	// Should the textarea used for input use the DOM `readonly` attribute. Defaults to false.
	dom_read_only: bool,
	// Controls if the editor should allow to move selections via drag and drop. Defaults to false.
	drag_and_drop: bool,
	// Controls dropping into the editor from an external source.
	drop_into_editor: Editor_Drop_Into_Editor_Options,
	// Sets whether the new experimental edit context should be used instead of the text area.
	edit_context: bool,
	// Copying without a selection copies the current line.
	empty_selection_clipboard: bool,
	// Enable experimental rendering using WebGPU. Defaults to 'off'.
	experimental_gpu_acceleration: Experimental_Gpu_Acceleration,
	// Enable experimental whitespace rendering. Defaults to 'svg'.
	experimental_whitespace_rendering: Experimental_Whitespace_Rendering,
	// Class name to be added to the editor.
	extra_editor_class_name: string,
	// FastScrolling mulitplier speed when pressing `Alt` Defaults to 5.
	fast_scroll_sensitivity: f64,
	// Control the behavior of the find widget.
	find: Editor_Find_Options,
	// Display overflow widgets as `fixed`. Defaults to `false`.
	fixed_overflow_widgets: bool,
	// Enable code folding. Defaults to true.
	folding: bool,
	// Selects the folding strategy. 'auto' uses the strategies contributed for the current document, 'indentation' uses the indentation based folding strategy.
	folding_strategy: Folding_Strategy,
	// Enable highlight for folded regions. Defaults to true.
	folding_highlight: bool,
	// Auto fold imports folding regions. Defaults to true.
	folding_imports_by_default: bool,
	// Maximum number of foldable regions. Defaults to 5000.
	folding_maximum_regions: int,
	// Controls whether clicking on the empty content after a folded line will unfold the line. Defaults to false.
	unfold_on_click_after_end_of_line: bool,
	// The font family
	font_family: string,
	font_info: Font_Info,
	// Enable font ligatures. Defaults to false.
	font_ligatures: string,
	// The font size
	font_size: f64,
	// The font weight
	font_weight: string,
	// Enable font variations. Defaults to false.
	font_variations: string,
	// Enable format on paste. Defaults to false.
	format_on_paste: bool,
	// Enable format on type. Defaults to false.
	format_on_type: bool,
	// Enable the rendering of the glyph margin. Defaults to true in vscode and to false in monaco-editor.
	glyph_margin: bool,
	goto_location: Go_To_Location_Options,
	// Should the cursor be hidden in the overview ruler. Defaults to false.
	hide_cursor_in_overview_ruler: bool,
	// Configure the editor's hover.
	hover: Editor_Hover_Options,
	// This editor is used inside a diff editor.
	in_diff_editor: bool,
	inline_suggest: Internal_Inline_Suggest_Options,
	// The letter spacing
	letter_spacing: f64,
	// Control the behavior and rendering of the code action lightbulb.
	lightbulb: Editor_Lightbulb_Options,
	// The width reserved for line decorations (in px).
	line_decorations_width: f64,
	// The line height
	line_height: f64,
	// Control the rendering of line numbers.
	line_numbers: Internal_Editor_Render_Line_Numbers_Options,
	// Control the width of line numbers, by reserving horizontal space for rendering at least an amount of digits.
	line_numbers_min_chars: int,
	// Enable linked editing. Defaults to false.
	linked_editing: bool,
	// Enable detecting links and making them clickable. Defaults to true.
	links: bool,
	// Controls which remote images Markdown rendered by the editor may load,
	markdown_images: Editor_Markdown_Images_Options,
	// Enable highlighting of matching brackets. Defaults to 'always'.
	match_brackets: Match_Brackets,
	// Control the behavior and rendering of the minimap.
	minimap: Editor_Minimap_Options,
	// Control the mouse pointer style, either 'text' or 'default' or 'copy' Defaults to 'text'
	mouse_style: Mouse_Style,
	// A multiplier to be used on the `deltaX` and `deltaY` of mouse wheel scroll events. Defaults to 1.
	mouse_wheel_scroll_sensitivity: f64,
	// Zoom the font in the editor when using the mouse wheel in combination with holding Ctrl. Defaults to false.
	mouse_wheel_zoom: bool,
	// Merge overlapping selections. Defaults to true
	multi_cursor_merge_overlapping: bool,
	// The modifier to be used to add multiple cursors with the mouse. Defaults to 'alt'
	multi_cursor_modifier: Multi_Cursor_Modifier,
	// Enables middle mouse button to open links and Go To Definition
	mouse_middle_click_action: Mouse_Middle_Click_Action,
	// Configure the behaviour when pasting text with a line count equal to the cursor count or when pasting column selections into a single cursor.
	multi_cursor_paste: Multi_Cursor_Paste,
	// Controls the max number of text cursors that can be in an active editor at once.
	multi_cursor_limit: int,
	// Enable semantic occurrences highlight.
	occurrences_highlight: Occurrences_Highlight,
	// Controls delay for occurrences highlighting Defaults to 250. Minimum value is 0 Maximum value is 2000
	occurrences_highlight_delay: int,
	// Merge single-document highlights from all matching providers. Defaults to false.
	occurrences_highlight_from_all_providers: bool,
	// Control the cursor style in overtype mode. Defaults to 'block'.
	overtype_cursor_style: Text_Editor_Cursor_Style,
	// Controls whether paste in overtype mode should overwrite or insert.
	overtype_on_paste: bool,
	// Controls if a border should be drawn around the overview ruler. Defaults to `true`.
	overview_ruler_border: bool,
	// The number of vertical lanes the overview ruler should render. Defaults to 3.
	overview_ruler_lanes: int,
	// Controls the spacing around the editor.
	padding: Internal_Editor_Padding_Options,
	// Controls support for changing how content is pasted into the editor.
	paste_as: Editor_Paste_As_Options,
	// Parameter hint options.
	parameter_hints: Internal_Parameter_Hint_Options,
	// Controls whether to focus the inline editor in the peek widget by default. Defaults to false.
	peek_widget_default_focus: Peek_Widget_Default_Focus,
	// Sets a placeholder for the editor. If set, the placeholder is shown if the editor is empty.
	placeholder: Maybe(string),
	// Controls whether the definition link opens element in the peek widget. Defaults to false.
	definition_link_opens_in_peek: bool,
	// Enable quick suggestions (shadow suggestions) Defaults to true.
	quick_suggestions: Internal_Quick_Suggestions_Options,
	// Quick suggestions show delay (in ms) Defaults to 10 (ms)
	quick_suggestions_delay: int,
	// Should the editor be read only. See also `domReadOnly`. Defaults to false.
	read_only: bool,
	// The message to display when the editor is readonly.
	read_only_message: ^base.Markdown_String,
	// deprecated, use linkedEditing instead
	rename_on_type: bool,
	// Controls whether to render rich HTML screen reader content when the EditContext is enabled
	render_rich_screen_reader_content: bool,
	// Enable rendering of control characters. Defaults to true.
	render_control_characters: bool,
	// Render last line number when the file ends with a newline.
	render_final_newline: Render_Final_Newline,
	// Enable rendering of current line highlight. Defaults to all.
	render_line_highlight: Render_Line_Highlight,
	// Control if the current line highlight should be rendered only the editor is focused. Defaults to false.
	render_line_highlight_only_when_focus: bool,
	// Should the editor render validation decorations. Defaults to editable.
	render_validation_decorations: Render_Validation_Decorations,
	// Enable rendering of whitespace. Defaults to 'selection'.
	render_whitespace: Render_Whitespace,
	// When revealing the cursor, a virtual padding (px) is added to the cursor, turning it into a rectangle.
	reveal_horizontal_right_padding: int,
	// Render the editor selection with rounded borders. Defaults to true.
	rounded_selection: bool,
	// Render vertical lines at the specified columns. Defaults to empty array.
	rulers: []Ruler_Option,
	// Control the behavior and rendering of the scrollbars.
	scrollbar: Internal_Editor_Scrollbar_Options,
	// Enable that scrolling can go beyond the last column by a number of columns. Defaults to 5.
	scroll_beyond_last_column: int,
	// Enable that scrolling can go one screen size after the last line. Defaults to true.
	scroll_beyond_last_line: bool,
	// Enable that the editor scrolls only the predominant axis. Prevents horizontal drift when scrolling vertically on a trackpad.
	scroll_predominant_axis: bool,
	// Enable Linux primary clipboard. Defaults to true.
	selection_clipboard: bool,
	// Enable selection highlight. Defaults to true.
	selection_highlight: bool,
	// Maximum length (in characters) for selection highlights. Set to 0 to have an unlimited length.
	selection_highlight_max_length: int,
	// Enable selection highlight for multiline selections. Defaults to false.
	selection_highlight_multiline: bool,
	// Controls how occurrences of selected text are matched for occurrence selection and highlighting.
	selected_text_match_mode: Selected_Text_Match_Mode,
	// Should the corresponding line be selected when clicking on the line number? Defaults to true.
	select_on_line_numbers: bool,
	// Controls whether the fold actions in the gutter stay always visible or hide unless the mouse is over the gutter.
	show_folding_controls: Show_Folding_Controls,
	// Controls fading out of unused variables.
	show_unused: bool,
	// Enable snippet suggestions. Default to 'true'.
	snippet_suggestions: Snippet_Suggestions,
	// Smart select options.
	smart_select: Smart_Select_Options,
	// Enable that the editor animates scrolling to a position. Defaults to false.
	smooth_scrolling: bool,
	// Control the behavior of sticky scroll options
	sticky_scroll: Editor_Sticky_Scroll_Options,
	// Emulate selection behaviour of tab characters when using spaces for indentation.
	sticky_tab_stops: bool,
	// Performance guard: Stop rendering a line after x characters. Defaults to 10000. Use -1 to never stop rendering
	stop_rendering_line_after: int,
	// Suggest options.
	suggest: Internal_Suggest_Options,
	// The font size for the suggest widget. Defaults to the editor font size.
	suggest_font_size: int,
	// The line height for the suggest widget. Defaults to the editor line height.
	suggest_line_height: int,
	// Enable the suggestion box to pop-up on trigger characters. Defaults to true.
	suggest_on_trigger_characters: bool,
	// The history mode for suggestions.
	suggest_selection: Suggest_Selection,
	// Enable tab completion.
	tab_completion: Tab_Completion,
	// The `tabindex` property of the editor's textarea
	tab_index: int,
	// Controls whether the editor should automatically remove indentation whitespace when joining lines with Delete.
	trim_whitespace_on_delete: bool,
	// Controls the behavior of the unicode highlight feature
	unicode_highlighting: Internal_Unicode_Highlight_Options,
	// Remove unusual line terminators like LINE SEPARATOR (LS), PARAGRAPH SEPARATOR (PS). Defaults to 'prompt'.
	unusual_line_terminators: Unusual_Line_Terminators,
	// Control if the editor should use shadow DOM.
	use_shadow_dom: bool,
	// Inserting and deleting whitespace follows tab stops.
	use_tab_stops: bool,
	// Sets whether line breaks appear wherever the text would otherwise overflow its content box.
	word_break: Word_Break,
	// Locales used for segmenting lines into words when doing word related navigations or operations.
	word_segmenter_locales: []string,
	// A string containing the word separators used when doing word navigation.
	word_separators: string,
	// Control the wrapping of the editor.
	word_wrap: Word_Wrap,
	// Configure word wrapping characters. A break will be introduced after these characters.
	word_wrap_break_after_characters: string,
	// Configure word wrapping characters. A break will be introduced before these characters.
	word_wrap_break_before_characters: string,
	// Control the wrapping of the editor.
	word_wrap_column: int,
	// Override the `wordWrap` setting.
	word_wrap_override1: Word_Wrap_Override,
	// Override the `wordWrapOverride1` setting.
	word_wrap_override2: Word_Wrap_Override,
	// Control indentation of wrapped lines. Can be: 'none', 'same', 'indent' or 'deepIndent'.
	wrapping_indent: Wrapping_Indent,
	// Controls the wrapping strategy to use. Defaults to 'simple'.
	wrapping_strategy: Wrapping_Strategy,
	// Controls strikethrough deprecated variables.
	show_deprecated: bool,
	// Make scrolling inertial - mostly useful with touchpad on linux.
	inertial_scroll: bool,
	// Control the behavior and rendering of the inline hints.
	inlay_hints: Editor_Inlay_Hints_Options,
	// Create a softwrap on every quoted "\n" literal. Defaults to false.
	wrap_on_escaped_line_feeds: bool,
	// Control whether an indicator is rendered at the wrapping column of soft wrapped lines. Defaults to false.
	word_wrap_indicator: bool,
	effective_cursor_style: Text_Editor_Cursor_Style,
	editor_class_name: string,
	pixel_ratio: f64,
	// Controls whether the editor / terminal receives tabs or defers them to the workbench for navigation.
	tab_focus_mode: bool,
	layout_info: Editor_Layout_Info,
	wrapping_info: Editor_Wrapping_Info,
	// Controls whether to use default color decorations or not using the default document color provider
	default_color_decorators: Default_Color_Decorators,
	// Controls what is the condition to spawn a color picker from a color dectorator
	color_decorators_activated_on: Color_Decorators_Activated_On,
	// Controls whether the accessibility hint should be provided to screen reader users when an inline completion is shown.
	inline_completions_accessibility_verbose: bool,
	effective_edit_context: bool,
	// Scroll editor on middle click
	scroll_on_middle_click: bool,
	effective_allow_variable_fonts: bool,
	// Controls whether double-clicking next to a bracket or quote selects the content inside. Defaults to true.
	double_click_selects_block: bool,
	// Controls the width used to render full-width characters. Defaults to 'font'.
	fullwidth_character_width: Fullwidth_Character_Width,
	effective_fullwidth_character_width: Fullwidth_Character_Width,
	// Control whether line cursors have square or rounded corners. Defaults to 'square'.
	cursor_shape: Cursor_Shape,
}

EDITOR_OPTION_DEFAULTS := Computed_Editor_Options {
	accept_suggestion_on_commit_character = true,
	accept_suggestion_on_enter = .On,
	accessibility_support = .Unknown,
	accessibility_page_size = 500,
	allow_overflow = true,
	allow_variable_line_heights = true,
	allow_variable_fonts = true,
	allow_variable_fonts_in_accessibility_mode = false,
	aria_label = "Editor content",
	aria_required = false,
	auto_closing_brackets = .Language_Defined,
	auto_closing_comments = .Language_Defined,
	screen_reader_announce_inline_suggestion = true,
	auto_closing_delete = .Auto,
	auto_closing_overtype = .Auto,
	auto_closing_quotes = .Language_Defined,
	auto_indent = .Full,
	auto_indent_on_paste = false,
	auto_indent_on_paste_within_string = true,
	automatic_layout = false,
	auto_surround = .Language_Defined,
	bracket_pair_colorization = {enabled = true},
	guides = {bracket_pairs_horizontal = .Active, highlight_active_bracket_pair = true, indentation = true, highlight_active_indentation = .True},
	code_lens = true,
	code_lens_font_family = "",
	code_lens_font_size = 0,
	color_decorators = true,
	color_decorators_limit = 500,
	column_selection = false,
	comments = {true, true},
	contextmenu = true,
	copy_with_syntax_highlighting = true,
	cursor_blinking = .Blink,
	cursor_smooth_caret_animation = .Off,
	cursor_style = .Line,
	cursor_surrounding_lines = 0,
	cursor_surrounding_lines_style = .Default,
	cursor_width = 0,
	cursor_height = 0,
	disable_layer_hinting = false,
	disable_monospace_optimizations = false,
	dom_read_only = false,
	drag_and_drop = true,
	drop_into_editor = {true, .After_Drop},
	edit_context = true,
	empty_selection_clipboard = true,
	experimental_gpu_acceleration = .Off,
	experimental_whitespace_rendering = .Svg,
	extra_editor_class_name = "",
	fast_scroll_sensitivity = 5,
	find = {cursor_move_on_type = true, find_on_type = true, seed_search_string_from_selection = .Always, add_extra_space_on_top = true, loop = true, history = .Workspace, replace_history = .Workspace},
	fixed_overflow_widgets = false,
	folding = true,
	folding_strategy = .Auto,
	folding_highlight = true,
	folding_imports_by_default = false,
	folding_maximum_regions = 5000,
	unfold_on_click_after_end_of_line = false,
	font_family = EDITOR_FONT_DEFAULT_FAMILY,
	font_info = {version = SERIALIZED_FONT_INFO_VERSION},
	font_ligatures = FONT_LIGATURES_OFF,
	font_size = EDITOR_FONT_DEFAULT_SIZE,
	font_weight = EDITOR_FONT_DEFAULT_WEIGHT,
	font_variations = FONT_VARIATION_OFF,
	format_on_paste = false,
	format_on_type = false,
	glyph_margin = true,
	goto_location = {alternative_definition_command = "editor.action.goToReferences", alternative_type_definition_command = "editor.action.goToReferences", alternative_declaration_command = "editor.action.goToReferences"},
	hide_cursor_in_overview_ruler = false,
	hover = {enabled = .On, delay = 300, hiding_delay = 300, sticky = true, above = true, show_long_line_warning = true},
	in_diff_editor = false,
	inline_suggest = {enabled = true, mode = .Subword_Smart, show_toolbar = .On_Hover, font_family = "default", syntax_highlighting_enabled = true, suppress_in_snippet_mode = true, edits = {enabled = true, render_side_by_side = .Auto, allow_code_shifting = .Always, show_long_distance_hint = true}, experimental = {show_on_suggest_conflict = .Never, empty_response_information = true}},
	letter_spacing = EDITOR_FONT_DEFAULT_LETTER_SPACING,
	lightbulb = {enabled = .On_Code},
	line_decorations_width = 10,
	line_height = EDITOR_FONT_DEFAULT_LINE_HEIGHT,
	line_numbers = {render_type = .On},
	line_numbers_min_chars = 5,
	linked_editing = false,
	links = true,
	markdown_images = {allow_all_origins = true},
	match_brackets = .Always,
	minimap = {enabled = true, size = .Proportional, side = .Right, show_slider = .Mouseover, autohide = .None, render_characters = true, max_column = 120, scale = 1, show_region_section_headers = true, show_mark_section_headers = true, mark_section_header_regex = `\bMARK:\s*(?<separator>-?)\s*(?<label>.*)$`, section_header_font_size = 9, section_header_letter_spacing = 1},
	mouse_style = .Text,
	mouse_wheel_scroll_sensitivity = 1,
	mouse_wheel_zoom = false,
	multi_cursor_merge_overlapping = true,
	multi_cursor_modifier = .Alt_Key,
	mouse_middle_click_action = .Default,
	multi_cursor_paste = .Spread,
	multi_cursor_limit = 10000,
	occurrences_highlight = .Single_File,
	occurrences_highlight_delay = 0,
	occurrences_highlight_from_all_providers = false,
	overtype_cursor_style = .Block,
	overtype_on_paste = true,
	overview_ruler_border = true,
	overview_ruler_lanes = 3,
	padding = {},
	paste_as = {true, .After_Paste},
	parameter_hints = {true, true},
	peek_widget_default_focus = .Tree,
	placeholder = nil,
	definition_link_opens_in_peek = false,
	quick_suggestions = {other = .Off_When_Inline_Completions, comments = .Off, strings = .Off},
	quick_suggestions_delay = 10,
	read_only = false,
	read_only_message = nil,
	rename_on_type = false,
	render_rich_screen_reader_content = false,
	render_control_characters = true,
	render_final_newline = .Dimmed when base.IS_LINUX else .On,
	render_line_highlight = .Line,
	render_line_highlight_only_when_focus = false,
	render_validation_decorations = .Editable,
	render_whitespace = .Selection,
	reveal_horizontal_right_padding = 15,
	rounded_selection = true,
	rulers = nil,
	scrollbar = {vertical = .Auto, horizontal = .Auto, arrow_size = 11, use_shadows = true, horizontal_scrollbar_size = 12, horizontal_slider_size = 12, vertical_scrollbar_size = 14, vertical_slider_size = 14, handle_mouse_wheel = true, always_consume_mouse_wheel = true},
	scroll_beyond_last_column = 4,
	scroll_beyond_last_line = true,
	scroll_predominant_axis = true,
	selection_clipboard = true,
	selection_highlight = true,
	selection_highlight_max_length = 200,
	selection_highlight_multiline = false,
	selected_text_match_mode = .Find_Options,
	select_on_line_numbers = true,
	show_folding_controls = .Mouseover,
	show_unused = true,
	snippet_suggestions = .Inline,
	smart_select = {true, true},
	smooth_scrolling = false,
	sticky_scroll = {enabled = true, max_line_count = 5, default_model = .Outline_Model, scroll_with_editor = true},
	sticky_tab_stops = false,
	stop_rendering_line_after = 10000,
	suggest = SUGGEST_DEFAULTS,
	suggest_font_size = 0,
	suggest_line_height = 0,
	suggest_on_trigger_characters = true,
	suggest_selection = .First,
	tab_completion = .Off,
	tab_index = 0,
	trim_whitespace_on_delete = false,
	unicode_highlighting = UNICODE_HIGHLIGHT_DEFAULTS,
	unusual_line_terminators = .Prompt,
	use_shadow_dom = true,
	use_tab_stops = true,
	word_break = .Normal,
	word_segmenter_locales = nil,
	word_separators = USUAL_WORD_SEPARATORS,
	word_wrap = .Off,
	word_wrap_break_after_characters = WORD_WRAP_BREAK_AFTER_CHARACTERS,
	word_wrap_break_before_characters = WORD_WRAP_BREAK_BEFORE_CHARACTERS,
	word_wrap_column = 80,
	word_wrap_override1 = .Inherit,
	word_wrap_override2 = .Inherit,
	wrapping_indent = .Same,
	wrapping_strategy = .Simple,
	show_deprecated = true,
	inertial_scroll = false,
	inlay_hints = {enabled = .On, maximum_length = 43},
	wrap_on_escaped_line_feeds = false,
	word_wrap_indicator = false,
	effective_cursor_style = .Line,
	editor_class_name = "",
	pixel_ratio = 1,
	tab_focus_mode = false,
	layout_info = {minimap = {minimap_scale = 1, minimap_line_height = 1}, wrapping_column = -1},
	wrapping_info = {wrapping_column = -1},
	default_color_decorators = .Auto,
	color_decorators_activated_on = .Click_And_Hover,
	inline_completions_accessibility_verbose = false,
	effective_edit_context = false,
	scroll_on_middle_click = false,
	effective_allow_variable_fonts = false,
	double_click_selects_block = true,
	fullwidth_character_width = .Font,
	effective_fullwidth_character_width = .Font,
	cursor_shape = .Square,
}

// The name of the option in the settings (without `editor.`) and in IEditorOptions; "" for computed options.
EDITOR_OPTION_NAMES := [Editor_Option]string {
	.Accept_Suggestion_On_Commit_Character = "acceptSuggestionOnCommitCharacter",
	.Accept_Suggestion_On_Enter = "acceptSuggestionOnEnter",
	.Accessibility_Support = "accessibilitySupport",
	.Accessibility_Page_Size = "accessibilityPageSize",
	.Allow_Overflow = "allowOverflow",
	.Allow_Variable_Line_Heights = "allowVariableLineHeights",
	.Allow_Variable_Fonts = "allowVariableFonts",
	.Allow_Variable_Fonts_In_Accessibility_Mode = "allowVariableFontsInAccessibilityMode",
	.Aria_Label = "ariaLabel",
	.Aria_Required = "ariaRequired",
	.Auto_Closing_Brackets = "autoClosingBrackets",
	.Auto_Closing_Comments = "autoClosingComments",
	.Screen_Reader_Announce_Inline_Suggestion = "screenReaderAnnounceInlineSuggestion",
	.Auto_Closing_Delete = "autoClosingDelete",
	.Auto_Closing_Overtype = "autoClosingOvertype",
	.Auto_Closing_Quotes = "autoClosingQuotes",
	.Auto_Indent = "autoIndent",
	.Auto_Indent_On_Paste = "autoIndentOnPaste",
	.Auto_Indent_On_Paste_Within_String = "autoIndentOnPasteWithinString",
	.Automatic_Layout = "automaticLayout",
	.Auto_Surround = "autoSurround",
	.Bracket_Pair_Colorization = "bracketPairColorization",
	.Guides = "guides",
	.Code_Lens = "codeLens",
	.Code_Lens_Font_Family = "codeLensFontFamily",
	.Code_Lens_Font_Size = "codeLensFontSize",
	.Color_Decorators = "colorDecorators",
	.Color_Decorators_Limit = "colorDecoratorsLimit",
	.Column_Selection = "columnSelection",
	.Comments = "comments",
	.Contextmenu = "contextmenu",
	.Copy_With_Syntax_Highlighting = "copyWithSyntaxHighlighting",
	.Cursor_Blinking = "cursorBlinking",
	.Cursor_Smooth_Caret_Animation = "cursorSmoothCaretAnimation",
	.Cursor_Style = "cursorStyle",
	.Cursor_Surrounding_Lines = "cursorSurroundingLines",
	.Cursor_Surrounding_Lines_Style = "cursorSurroundingLinesStyle",
	.Cursor_Width = "cursorWidth",
	.Cursor_Height = "cursorHeight",
	.Disable_Layer_Hinting = "disableLayerHinting",
	.Disable_Monospace_Optimizations = "disableMonospaceOptimizations",
	.Dom_Read_Only = "domReadOnly",
	.Drag_And_Drop = "dragAndDrop",
	.Drop_Into_Editor = "dropIntoEditor",
	.Edit_Context = "editContext",
	.Empty_Selection_Clipboard = "emptySelectionClipboard",
	.Experimental_Gpu_Acceleration = "experimentalGpuAcceleration",
	.Experimental_Whitespace_Rendering = "experimentalWhitespaceRendering",
	.Extra_Editor_Class_Name = "extraEditorClassName",
	.Fast_Scroll_Sensitivity = "fastScrollSensitivity",
	.Find = "find",
	.Fixed_Overflow_Widgets = "fixedOverflowWidgets",
	.Folding = "folding",
	.Folding_Strategy = "foldingStrategy",
	.Folding_Highlight = "foldingHighlight",
	.Folding_Imports_By_Default = "foldingImportsByDefault",
	.Folding_Maximum_Regions = "foldingMaximumRegions",
	.Unfold_On_Click_After_End_Of_Line = "unfoldOnClickAfterEndOfLine",
	.Font_Family = "fontFamily",
	.Font_Info = "",
	.Font_Ligatures = "fontLigatures",
	.Font_Size = "fontSize",
	.Font_Weight = "fontWeight",
	.Font_Variations = "fontVariations",
	.Format_On_Paste = "formatOnPaste",
	.Format_On_Type = "formatOnType",
	.Glyph_Margin = "glyphMargin",
	.Goto_Location = "gotoLocation",
	.Hide_Cursor_In_Overview_Ruler = "hideCursorInOverviewRuler",
	.Hover = "hover",
	.In_Diff_Editor = "inDiffEditor",
	.Inline_Suggest = "inlineSuggest",
	.Letter_Spacing = "letterSpacing",
	.Lightbulb = "lightbulb",
	.Line_Decorations_Width = "lineDecorationsWidth",
	.Line_Height = "lineHeight",
	.Line_Numbers = "lineNumbers",
	.Line_Numbers_Min_Chars = "lineNumbersMinChars",
	.Linked_Editing = "linkedEditing",
	.Links = "links",
	.Markdown_Images = "markdownImages",
	.Match_Brackets = "matchBrackets",
	.Minimap = "minimap",
	.Mouse_Style = "mouseStyle",
	.Mouse_Wheel_Scroll_Sensitivity = "mouseWheelScrollSensitivity",
	.Mouse_Wheel_Zoom = "mouseWheelZoom",
	.Multi_Cursor_Merge_Overlapping = "multiCursorMergeOverlapping",
	.Multi_Cursor_Modifier = "multiCursorModifier",
	.Mouse_Middle_Click_Action = "mouseMiddleClickAction",
	.Multi_Cursor_Paste = "multiCursorPaste",
	.Multi_Cursor_Limit = "multiCursorLimit",
	.Occurrences_Highlight = "occurrencesHighlight",
	.Occurrences_Highlight_Delay = "occurrencesHighlightDelay",
	.Occurrences_Highlight_From_All_Providers = "occurrencesHighlightFromAllProviders",
	.Overtype_Cursor_Style = "overtypeCursorStyle",
	.Overtype_On_Paste = "overtypeOnPaste",
	.Overview_Ruler_Border = "overviewRulerBorder",
	.Overview_Ruler_Lanes = "overviewRulerLanes",
	.Padding = "padding",
	.Paste_As = "pasteAs",
	.Parameter_Hints = "parameterHints",
	.Peek_Widget_Default_Focus = "peekWidgetDefaultFocus",
	.Placeholder = "placeholder",
	.Definition_Link_Opens_In_Peek = "definitionLinkOpensInPeek",
	.Quick_Suggestions = "quickSuggestions",
	.Quick_Suggestions_Delay = "quickSuggestionsDelay",
	.Read_Only = "readOnly",
	.Read_Only_Message = "readOnlyMessage",
	.Rename_On_Type = "renameOnType",
	.Render_Rich_Screen_Reader_Content = "renderRichScreenReaderContent",
	.Render_Control_Characters = "renderControlCharacters",
	.Render_Final_Newline = "renderFinalNewline",
	.Render_Line_Highlight = "renderLineHighlight",
	.Render_Line_Highlight_Only_When_Focus = "renderLineHighlightOnlyWhenFocus",
	.Render_Validation_Decorations = "renderValidationDecorations",
	.Render_Whitespace = "renderWhitespace",
	.Reveal_Horizontal_Right_Padding = "revealHorizontalRightPadding",
	.Rounded_Selection = "roundedSelection",
	.Rulers = "rulers",
	.Scrollbar = "scrollbar",
	.Scroll_Beyond_Last_Column = "scrollBeyondLastColumn",
	.Scroll_Beyond_Last_Line = "scrollBeyondLastLine",
	.Scroll_Predominant_Axis = "scrollPredominantAxis",
	.Selection_Clipboard = "selectionClipboard",
	.Selection_Highlight = "selectionHighlight",
	.Selection_Highlight_Max_Length = "selectionHighlightMaxLength",
	.Selection_Highlight_Multiline = "selectionHighlightMultiline",
	.Selected_Text_Match_Mode = "selectedTextMatchMode",
	.Select_On_Line_Numbers = "selectOnLineNumbers",
	.Show_Folding_Controls = "showFoldingControls",
	.Show_Unused = "showUnused",
	.Snippet_Suggestions = "snippetSuggestions",
	.Smart_Select = "smartSelect",
	.Smooth_Scrolling = "smoothScrolling",
	.Sticky_Scroll = "stickyScroll",
	.Sticky_Tab_Stops = "stickyTabStops",
	.Stop_Rendering_Line_After = "stopRenderingLineAfter",
	.Suggest = "suggest",
	.Suggest_Font_Size = "suggestFontSize",
	.Suggest_Line_Height = "suggestLineHeight",
	.Suggest_On_Trigger_Characters = "suggestOnTriggerCharacters",
	.Suggest_Selection = "suggestSelection",
	.Tab_Completion = "tabCompletion",
	.Tab_Index = "tabIndex",
	.Trim_Whitespace_On_Delete = "trimWhitespaceOnDelete",
	.Unicode_Highlighting = "unicodeHighlight",
	.Unusual_Line_Terminators = "unusualLineTerminators",
	.Use_Shadow_DOM = "useShadowDOM",
	.Use_Tab_Stops = "useTabStops",
	.Word_Break = "wordBreak",
	.Word_Segmenter_Locales = "wordSegmenterLocales",
	.Word_Separators = "wordSeparators",
	.Word_Wrap = "wordWrap",
	.Word_Wrap_Break_After_Characters = "wordWrapBreakAfterCharacters",
	.Word_Wrap_Break_Before_Characters = "wordWrapBreakBeforeCharacters",
	.Word_Wrap_Column = "wordWrapColumn",
	.Word_Wrap_Override1 = "wordWrapOverride1",
	.Word_Wrap_Override2 = "wordWrapOverride2",
	.Wrapping_Indent = "wrappingIndent",
	.Wrapping_Strategy = "wrappingStrategy",
	.Show_Deprecated = "showDeprecated",
	.Inertial_Scroll = "inertialScroll",
	.Inlay_Hints = "inlayHints",
	.Wrap_On_Escaped_Line_Feeds = "wrapOnEscapedLineFeeds",
	.Word_Wrap_Indicator = "wordWrapIndicator",
	.Effective_Cursor_Style = "",
	.Editor_Class_Name = "",
	.Pixel_Ratio = "",
	.Tab_Focus_Mode = "tabFocusMode",
	.Layout_Info = "",
	.Wrapping_Info = "",
	.Default_Color_Decorators = "defaultColorDecorators",
	.Color_Decorators_Activated_On = "colorDecoratorsActivatedOn",
	.Inline_Completions_Accessibility_Verbose = "inlineCompletionsAccessibilityVerbose",
	.Effective_Edit_Context = "",
	.Scroll_On_Middle_Click = "scrollOnMiddleClick",
	.Effective_Allow_Variable_Fonts = "",
	.Double_Click_Selects_Block = "doubleClickSelectsBlock",
	.Fullwidth_Character_Width = "fullwidthCharacterWidth",
	.Effective_Fullwidth_Character_Width = "",
	.Cursor_Shape = "cursorShape",
}

// Validates every option. All variable-size values are allocated from `allocator`: use an arena and drop it as a whole.
// Strings are copied, `read_only_message` stays borrowed from `raw`.
editor_options_validate :: proc(raw: ^Editor_Options, allocator := context.allocator) -> Computed_Editor_Options {
	d := &EDITOR_OPTION_DEFAULTS
	r := &raw.values
	v: Computed_Editor_Options
	v.accept_suggestion_on_commit_character = boolean(r[.Accept_Suggestion_On_Commit_Character], d.accept_suggestion_on_commit_character)
	v.accept_suggestion_on_enter = string_enum(r[.Accept_Suggestion_On_Enter], d.accept_suggestion_on_enter)
	v.accessibility_support = validate_accessibility_support(r[.Accessibility_Support])
	v.accessibility_page_size = clamped_int(r[.Accessibility_Page_Size], d.accessibility_page_size, 1, base.MAX_SAFE_SMALL_INTEGER)
	v.allow_overflow = boolean(r[.Allow_Overflow], d.allow_overflow)
	v.allow_variable_line_heights = boolean(r[.Allow_Variable_Line_Heights], d.allow_variable_line_heights)
	v.allow_variable_fonts = boolean(r[.Allow_Variable_Fonts], d.allow_variable_fonts)
	v.allow_variable_fonts_in_accessibility_mode = boolean(r[.Allow_Variable_Fonts_In_Accessibility_Mode], d.allow_variable_fonts_in_accessibility_mode)
	v.aria_label = string_option(r[.Aria_Label], d.aria_label, allocator)
	v.aria_required = boolean(r[.Aria_Required], d.aria_required)
	v.auto_closing_brackets = string_enum(r[.Auto_Closing_Brackets], d.auto_closing_brackets)
	v.auto_closing_comments = string_enum(r[.Auto_Closing_Comments], d.auto_closing_comments)
	v.screen_reader_announce_inline_suggestion = boolean(r[.Screen_Reader_Announce_Inline_Suggestion], d.screen_reader_announce_inline_suggestion)
	v.auto_closing_delete = string_enum(r[.Auto_Closing_Delete], d.auto_closing_delete)
	v.auto_closing_overtype = string_enum(r[.Auto_Closing_Overtype], d.auto_closing_overtype)
	v.auto_closing_quotes = string_enum(r[.Auto_Closing_Quotes], d.auto_closing_quotes)
	v.auto_indent = string_enum(r[.Auto_Indent], d.auto_indent)
	v.auto_indent_on_paste = boolean(r[.Auto_Indent_On_Paste], d.auto_indent_on_paste)
	v.auto_indent_on_paste_within_string = boolean(r[.Auto_Indent_On_Paste_Within_String], d.auto_indent_on_paste_within_string)
	v.automatic_layout = boolean(r[.Automatic_Layout], d.automatic_layout)
	v.auto_surround = string_enum(r[.Auto_Surround], d.auto_surround)
	v.bracket_pair_colorization = validate_bracket_pair_colorization(r[.Bracket_Pair_Colorization])
	v.guides = validate_guides(r[.Guides])
	v.code_lens = boolean(r[.Code_Lens], d.code_lens)
	v.code_lens_font_family = string_option(r[.Code_Lens_Font_Family], d.code_lens_font_family, allocator)
	v.code_lens_font_size = clamped_int(r[.Code_Lens_Font_Size], d.code_lens_font_size, 0, 100)
	v.color_decorators = boolean(r[.Color_Decorators], d.color_decorators)
	v.color_decorators_limit = clamped_int(r[.Color_Decorators_Limit], d.color_decorators_limit, 1, 1000000)
	v.column_selection = boolean(r[.Column_Selection], d.column_selection)
	v.comments = validate_comments(r[.Comments])
	v.contextmenu = boolean(r[.Contextmenu], d.contextmenu)
	v.copy_with_syntax_highlighting = boolean(r[.Copy_With_Syntax_Highlighting], d.copy_with_syntax_highlighting)
	v.cursor_blinking = validate_cursor_blinking(r[.Cursor_Blinking])
	v.cursor_smooth_caret_animation = string_enum(r[.Cursor_Smooth_Caret_Animation], d.cursor_smooth_caret_animation)
	v.cursor_style = validate_cursor_style(r[.Cursor_Style])
	v.cursor_surrounding_lines = clamped_int(r[.Cursor_Surrounding_Lines], d.cursor_surrounding_lines, 0, base.MAX_SAFE_SMALL_INTEGER)
	v.cursor_surrounding_lines_style = string_enum(r[.Cursor_Surrounding_Lines_Style], d.cursor_surrounding_lines_style)
	v.cursor_width = clamped_int(r[.Cursor_Width], d.cursor_width, 0, base.MAX_SAFE_SMALL_INTEGER)
	v.cursor_height = clamped_int(r[.Cursor_Height], d.cursor_height, 0, base.MAX_SAFE_SMALL_INTEGER)
	v.disable_layer_hinting = boolean(r[.Disable_Layer_Hinting], d.disable_layer_hinting)
	v.disable_monospace_optimizations = boolean(r[.Disable_Monospace_Optimizations], d.disable_monospace_optimizations)
	v.dom_read_only = boolean(r[.Dom_Read_Only], d.dom_read_only)
	v.drag_and_drop = boolean(r[.Drag_And_Drop], d.drag_and_drop)
	v.drop_into_editor = validate_drop_into_editor(r[.Drop_Into_Editor])
	v.edit_context = boolean(r[.Edit_Context], d.edit_context)
	v.empty_selection_clipboard = boolean(r[.Empty_Selection_Clipboard], d.empty_selection_clipboard)
	v.experimental_gpu_acceleration = validate_gpu_acceleration(r[.Experimental_Gpu_Acceleration])
	v.experimental_whitespace_rendering = string_enum(r[.Experimental_Whitespace_Rendering], d.experimental_whitespace_rendering)
	v.extra_editor_class_name = string_option(r[.Extra_Editor_Class_Name], d.extra_editor_class_name, allocator)
	{
		x := to_float(r[.Fast_Scroll_Sensitivity], d.fast_scroll_sensitivity)
		v.fast_scroll_sensitivity = 5 if x <= 0 else x
	}
	v.find = validate_find(r[.Find])
	v.fixed_overflow_widgets = boolean(r[.Fixed_Overflow_Widgets], d.fixed_overflow_widgets)
	v.folding = boolean(r[.Folding], d.folding)
	v.folding_strategy = string_enum(r[.Folding_Strategy], d.folding_strategy)
	v.folding_highlight = boolean(r[.Folding_Highlight], d.folding_highlight)
	v.folding_imports_by_default = boolean(r[.Folding_Imports_By_Default], d.folding_imports_by_default)
	v.folding_maximum_regions = clamped_int(r[.Folding_Maximum_Regions], d.folding_maximum_regions, 10, 65000)
	v.unfold_on_click_after_end_of_line = boolean(r[.Unfold_On_Click_After_End_Of_Line], d.unfold_on_click_after_end_of_line)
	v.font_family = string_option(r[.Font_Family], d.font_family, allocator)
	v.font_info = d.font_info
	v.font_ligatures = editor_option_validate_font_ligatures(r[.Font_Ligatures], allocator)
	v.font_size = editor_option_validate_font_size(r[.Font_Size])
	v.font_weight = editor_option_validate_font_weight(r[.Font_Weight], allocator)
	v.font_variations = editor_option_validate_font_variations(r[.Font_Variations], allocator)
	v.format_on_paste = boolean(r[.Format_On_Paste], d.format_on_paste)
	v.format_on_type = boolean(r[.Format_On_Type], d.format_on_type)
	v.glyph_margin = boolean(r[.Glyph_Margin], d.glyph_margin)
	v.goto_location = validate_goto_location(r[.Goto_Location], allocator)
	v.hide_cursor_in_overview_ruler = boolean(r[.Hide_Cursor_In_Overview_Ruler], d.hide_cursor_in_overview_ruler)
	v.hover = validate_hover(r[.Hover])
	v.in_diff_editor = boolean(r[.In_Diff_Editor], d.in_diff_editor)
	v.inline_suggest = validate_inline_suggest(r[.Inline_Suggest], allocator)
	v.letter_spacing = editor_option_validate_letter_spacing(r[.Letter_Spacing])
	v.lightbulb = validate_lightbulb(r[.Lightbulb])
	v.line_decorations_width = validate_line_decorations_width(r[.Line_Decorations_Width])
	v.line_height = editor_option_validate_line_height(r[.Line_Height])
	v.line_numbers = validate_line_numbers(raw)
	v.line_numbers_min_chars = clamped_int(r[.Line_Numbers_Min_Chars], d.line_numbers_min_chars, 1, 300)
	v.linked_editing = boolean(r[.Linked_Editing], d.linked_editing)
	v.links = boolean(r[.Links], d.links)
	v.markdown_images = validate_markdown_images(r[.Markdown_Images], allocator)
	v.match_brackets = string_enum(r[.Match_Brackets], d.match_brackets)
	v.minimap = validate_minimap(r[.Minimap], allocator)
	v.mouse_style = string_enum(r[.Mouse_Style], d.mouse_style)
	{
		x := to_float(r[.Mouse_Wheel_Scroll_Sensitivity], d.mouse_wheel_scroll_sensitivity)
		v.mouse_wheel_scroll_sensitivity = 1 if x == 0 else x
	}
	v.mouse_wheel_zoom = boolean(r[.Mouse_Wheel_Zoom], d.mouse_wheel_zoom)
	v.multi_cursor_merge_overlapping = boolean(r[.Multi_Cursor_Merge_Overlapping], d.multi_cursor_merge_overlapping)
	v.multi_cursor_modifier = validate_multi_cursor_modifier(r[.Multi_Cursor_Modifier])
	v.mouse_middle_click_action = string_enum(r[.Mouse_Middle_Click_Action], d.mouse_middle_click_action)
	v.multi_cursor_paste = string_enum(r[.Multi_Cursor_Paste], d.multi_cursor_paste)
	v.multi_cursor_limit = clamped_int(r[.Multi_Cursor_Limit], d.multi_cursor_limit, 1, 100000)
	v.occurrences_highlight = string_enum(r[.Occurrences_Highlight], d.occurrences_highlight)
	v.occurrences_highlight_delay = clamped_int(r[.Occurrences_Highlight_Delay], d.occurrences_highlight_delay, 0, 2000)
	v.occurrences_highlight_from_all_providers = boolean(r[.Occurrences_Highlight_From_All_Providers], d.occurrences_highlight_from_all_providers)
	v.overtype_cursor_style = validate_overtype_cursor_style(r[.Overtype_Cursor_Style])
	v.overtype_on_paste = boolean(r[.Overtype_On_Paste], d.overtype_on_paste)
	v.overview_ruler_border = boolean(r[.Overview_Ruler_Border], d.overview_ruler_border)
	v.overview_ruler_lanes = clamped_int(r[.Overview_Ruler_Lanes], d.overview_ruler_lanes, 0, 3)
	v.padding = validate_padding(r[.Padding])
	v.paste_as = validate_paste_as(r[.Paste_As])
	v.parameter_hints = validate_parameter_hints(r[.Parameter_Hints])
	v.peek_widget_default_focus = string_enum(r[.Peek_Widget_Default_Focus], d.peek_widget_default_focus)
	v.placeholder = validate_placeholder(r[.Placeholder], allocator)
	v.definition_link_opens_in_peek = boolean(r[.Definition_Link_Opens_In_Peek], d.definition_link_opens_in_peek)
	v.quick_suggestions = validate_quick_suggestions(r[.Quick_Suggestions])
	v.quick_suggestions_delay = clamped_int(r[.Quick_Suggestions_Delay], d.quick_suggestions_delay, 0, base.MAX_SAFE_SMALL_INTEGER)
	v.read_only = boolean(r[.Read_Only], d.read_only)
	v.read_only_message = validate_read_only_message(raw)
	v.rename_on_type = boolean(r[.Rename_On_Type], d.rename_on_type)
	v.render_rich_screen_reader_content = boolean(r[.Render_Rich_Screen_Reader_Content], d.render_rich_screen_reader_content)
	v.render_control_characters = boolean(r[.Render_Control_Characters], d.render_control_characters)
	v.render_final_newline = string_enum(r[.Render_Final_Newline], d.render_final_newline)
	v.render_line_highlight = string_enum(r[.Render_Line_Highlight], d.render_line_highlight)
	v.render_line_highlight_only_when_focus = boolean(r[.Render_Line_Highlight_Only_When_Focus], d.render_line_highlight_only_when_focus)
	v.render_validation_decorations = string_enum(r[.Render_Validation_Decorations], d.render_validation_decorations)
	v.render_whitespace = string_enum(r[.Render_Whitespace], d.render_whitespace)
	v.reveal_horizontal_right_padding = clamped_int(r[.Reveal_Horizontal_Right_Padding], d.reveal_horizontal_right_padding, 0, 1000)
	v.rounded_selection = boolean(r[.Rounded_Selection], d.rounded_selection)
	v.rulers = validate_rulers(r[.Rulers], allocator)
	v.scrollbar = validate_scrollbar(r[.Scrollbar])
	v.scroll_beyond_last_column = clamped_int(r[.Scroll_Beyond_Last_Column], d.scroll_beyond_last_column, 0, base.MAX_SAFE_SMALL_INTEGER)
	v.scroll_beyond_last_line = boolean(r[.Scroll_Beyond_Last_Line], d.scroll_beyond_last_line)
	v.scroll_predominant_axis = boolean(r[.Scroll_Predominant_Axis], d.scroll_predominant_axis)
	v.selection_clipboard = boolean(r[.Selection_Clipboard], d.selection_clipboard)
	v.selection_highlight = boolean(r[.Selection_Highlight], d.selection_highlight)
	v.selection_highlight_max_length = clamped_int(r[.Selection_Highlight_Max_Length], d.selection_highlight_max_length, 0, base.MAX_SAFE_SMALL_INTEGER)
	v.selection_highlight_multiline = boolean(r[.Selection_Highlight_Multiline], d.selection_highlight_multiline)
	v.selected_text_match_mode = string_enum(r[.Selected_Text_Match_Mode], d.selected_text_match_mode)
	v.select_on_line_numbers = boolean(r[.Select_On_Line_Numbers], d.select_on_line_numbers)
	v.show_folding_controls = string_enum(r[.Show_Folding_Controls], d.show_folding_controls)
	v.show_unused = boolean(r[.Show_Unused], d.show_unused)
	v.snippet_suggestions = string_enum(r[.Snippet_Suggestions], d.snippet_suggestions)
	v.smart_select = validate_smart_select(r[.Smart_Select])
	v.smooth_scrolling = boolean(r[.Smooth_Scrolling], d.smooth_scrolling)
	v.sticky_scroll = validate_sticky_scroll(r[.Sticky_Scroll])
	v.sticky_tab_stops = boolean(r[.Sticky_Tab_Stops], d.sticky_tab_stops)
	v.stop_rendering_line_after = clamped_int(r[.Stop_Rendering_Line_After], d.stop_rendering_line_after, -1, base.MAX_SAFE_SMALL_INTEGER)
	v.suggest = validate_suggest(r[.Suggest])
	v.suggest_font_size = clamped_int(r[.Suggest_Font_Size], d.suggest_font_size, 0, 1000)
	v.suggest_line_height = clamped_int(r[.Suggest_Line_Height], d.suggest_line_height, 0, 1000)
	v.suggest_on_trigger_characters = boolean(r[.Suggest_On_Trigger_Characters], d.suggest_on_trigger_characters)
	v.suggest_selection = string_enum(r[.Suggest_Selection], d.suggest_selection)
	v.tab_completion = string_enum(r[.Tab_Completion], d.tab_completion)
	v.tab_index = clamped_int(r[.Tab_Index], d.tab_index, -1, base.MAX_SAFE_SMALL_INTEGER)
	v.trim_whitespace_on_delete = boolean(r[.Trim_Whitespace_On_Delete], d.trim_whitespace_on_delete)
	v.unicode_highlighting = validate_unicode_highlight(r[.Unicode_Highlighting], allocator)
	v.unusual_line_terminators = string_enum(r[.Unusual_Line_Terminators], d.unusual_line_terminators)
	v.use_shadow_dom = boolean(r[.Use_Shadow_DOM], d.use_shadow_dom)
	v.use_tab_stops = boolean(r[.Use_Tab_Stops], d.use_tab_stops)
	v.word_break = string_enum(r[.Word_Break], d.word_break)
	v.word_segmenter_locales = validate_word_segmenter_locales(r[.Word_Segmenter_Locales], allocator)
	v.word_separators = string_option(r[.Word_Separators], d.word_separators, allocator)
	v.word_wrap = string_enum(r[.Word_Wrap], d.word_wrap)
	v.word_wrap_break_after_characters = string_option(r[.Word_Wrap_Break_After_Characters], d.word_wrap_break_after_characters, allocator)
	v.word_wrap_break_before_characters = string_option(r[.Word_Wrap_Break_Before_Characters], d.word_wrap_break_before_characters, allocator)
	v.word_wrap_column = clamped_int(r[.Word_Wrap_Column], d.word_wrap_column, 1, base.MAX_SAFE_SMALL_INTEGER)
	v.word_wrap_override1 = string_enum(r[.Word_Wrap_Override1], d.word_wrap_override1)
	v.word_wrap_override2 = string_enum(r[.Word_Wrap_Override2], d.word_wrap_override2)
	v.wrapping_indent = validate_wrapping_indent(r[.Wrapping_Indent])
	v.wrapping_strategy = string_enum(r[.Wrapping_Strategy], d.wrapping_strategy)
	v.show_deprecated = boolean(r[.Show_Deprecated], d.show_deprecated)
	v.inertial_scroll = boolean(r[.Inertial_Scroll], d.inertial_scroll)
	v.inlay_hints = validate_inlay_hints(r[.Inlay_Hints], allocator)
	v.wrap_on_escaped_line_feeds = boolean(r[.Wrap_On_Escaped_Line_Feeds], d.wrap_on_escaped_line_feeds)
	v.word_wrap_indicator = boolean(r[.Word_Wrap_Indicator], d.word_wrap_indicator)
	v.effective_cursor_style = d.effective_cursor_style
	v.editor_class_name = d.editor_class_name
	v.pixel_ratio = d.pixel_ratio
	v.tab_focus_mode = boolean(r[.Tab_Focus_Mode], d.tab_focus_mode)
	v.layout_info = d.layout_info
	v.wrapping_info = d.wrapping_info
	v.default_color_decorators = string_enum(r[.Default_Color_Decorators], d.default_color_decorators)
	v.color_decorators_activated_on = string_enum(r[.Color_Decorators_Activated_On], d.color_decorators_activated_on)
	v.inline_completions_accessibility_verbose = boolean(r[.Inline_Completions_Accessibility_Verbose], d.inline_completions_accessibility_verbose)
	v.effective_edit_context = d.effective_edit_context
	v.scroll_on_middle_click = boolean(r[.Scroll_On_Middle_Click], d.scroll_on_middle_click)
	v.effective_allow_variable_fonts = d.effective_allow_variable_fonts
	v.double_click_selects_block = boolean(r[.Double_Click_Selects_Block], d.double_click_selects_block)
	v.fullwidth_character_width = string_enum(r[.Fullwidth_Character_Width], d.fullwidth_character_width)
	v.effective_fullwidth_character_width = d.effective_fullwidth_character_width
	v.cursor_shape = string_enum(r[.Cursor_Shape], d.cursor_shape)
	return v
}

// `checkEquals` of the editor configuration: which options differ, by value.
editor_options_compare :: proc(a, b: ^Computed_Editor_Options) -> (event: Configuration_Changed_Event, any_changed: bool) {
	c := &event.values
	c[.Accept_Suggestion_On_Commit_Character] = a.accept_suggestion_on_commit_character != b.accept_suggestion_on_commit_character
	c[.Accept_Suggestion_On_Enter] = a.accept_suggestion_on_enter != b.accept_suggestion_on_enter
	c[.Accessibility_Support] = a.accessibility_support != b.accessibility_support
	c[.Accessibility_Page_Size] = a.accessibility_page_size != b.accessibility_page_size
	c[.Allow_Overflow] = a.allow_overflow != b.allow_overflow
	c[.Allow_Variable_Line_Heights] = a.allow_variable_line_heights != b.allow_variable_line_heights
	c[.Allow_Variable_Fonts] = a.allow_variable_fonts != b.allow_variable_fonts
	c[.Allow_Variable_Fonts_In_Accessibility_Mode] = a.allow_variable_fonts_in_accessibility_mode != b.allow_variable_fonts_in_accessibility_mode
	c[.Aria_Label] = a.aria_label != b.aria_label
	c[.Aria_Required] = a.aria_required != b.aria_required
	c[.Auto_Closing_Brackets] = a.auto_closing_brackets != b.auto_closing_brackets
	c[.Auto_Closing_Comments] = a.auto_closing_comments != b.auto_closing_comments
	c[.Screen_Reader_Announce_Inline_Suggestion] = a.screen_reader_announce_inline_suggestion != b.screen_reader_announce_inline_suggestion
	c[.Auto_Closing_Delete] = a.auto_closing_delete != b.auto_closing_delete
	c[.Auto_Closing_Overtype] = a.auto_closing_overtype != b.auto_closing_overtype
	c[.Auto_Closing_Quotes] = a.auto_closing_quotes != b.auto_closing_quotes
	c[.Auto_Indent] = a.auto_indent != b.auto_indent
	c[.Auto_Indent_On_Paste] = a.auto_indent_on_paste != b.auto_indent_on_paste
	c[.Auto_Indent_On_Paste_Within_String] = a.auto_indent_on_paste_within_string != b.auto_indent_on_paste_within_string
	c[.Automatic_Layout] = a.automatic_layout != b.automatic_layout
	c[.Auto_Surround] = a.auto_surround != b.auto_surround
	c[.Bracket_Pair_Colorization] = a.bracket_pair_colorization != b.bracket_pair_colorization
	c[.Guides] = a.guides != b.guides
	c[.Code_Lens] = a.code_lens != b.code_lens
	c[.Code_Lens_Font_Family] = a.code_lens_font_family != b.code_lens_font_family
	c[.Code_Lens_Font_Size] = a.code_lens_font_size != b.code_lens_font_size
	c[.Color_Decorators] = a.color_decorators != b.color_decorators
	c[.Color_Decorators_Limit] = a.color_decorators_limit != b.color_decorators_limit
	c[.Column_Selection] = a.column_selection != b.column_selection
	c[.Comments] = a.comments != b.comments
	c[.Contextmenu] = a.contextmenu != b.contextmenu
	c[.Copy_With_Syntax_Highlighting] = a.copy_with_syntax_highlighting != b.copy_with_syntax_highlighting
	c[.Cursor_Blinking] = a.cursor_blinking != b.cursor_blinking
	c[.Cursor_Smooth_Caret_Animation] = a.cursor_smooth_caret_animation != b.cursor_smooth_caret_animation
	c[.Cursor_Style] = a.cursor_style != b.cursor_style
	c[.Cursor_Surrounding_Lines] = a.cursor_surrounding_lines != b.cursor_surrounding_lines
	c[.Cursor_Surrounding_Lines_Style] = a.cursor_surrounding_lines_style != b.cursor_surrounding_lines_style
	c[.Cursor_Width] = a.cursor_width != b.cursor_width
	c[.Cursor_Height] = a.cursor_height != b.cursor_height
	c[.Disable_Layer_Hinting] = a.disable_layer_hinting != b.disable_layer_hinting
	c[.Disable_Monospace_Optimizations] = a.disable_monospace_optimizations != b.disable_monospace_optimizations
	c[.Dom_Read_Only] = a.dom_read_only != b.dom_read_only
	c[.Drag_And_Drop] = a.drag_and_drop != b.drag_and_drop
	c[.Drop_Into_Editor] = a.drop_into_editor != b.drop_into_editor
	c[.Edit_Context] = a.edit_context != b.edit_context
	c[.Empty_Selection_Clipboard] = a.empty_selection_clipboard != b.empty_selection_clipboard
	c[.Experimental_Gpu_Acceleration] = a.experimental_gpu_acceleration != b.experimental_gpu_acceleration
	c[.Experimental_Whitespace_Rendering] = a.experimental_whitespace_rendering != b.experimental_whitespace_rendering
	c[.Extra_Editor_Class_Name] = a.extra_editor_class_name != b.extra_editor_class_name
	c[.Fast_Scroll_Sensitivity] = a.fast_scroll_sensitivity != b.fast_scroll_sensitivity
	c[.Find] = a.find != b.find
	c[.Fixed_Overflow_Widgets] = a.fixed_overflow_widgets != b.fixed_overflow_widgets
	c[.Folding] = a.folding != b.folding
	c[.Folding_Strategy] = a.folding_strategy != b.folding_strategy
	c[.Folding_Highlight] = a.folding_highlight != b.folding_highlight
	c[.Folding_Imports_By_Default] = a.folding_imports_by_default != b.folding_imports_by_default
	c[.Folding_Maximum_Regions] = a.folding_maximum_regions != b.folding_maximum_regions
	c[.Unfold_On_Click_After_End_Of_Line] = a.unfold_on_click_after_end_of_line != b.unfold_on_click_after_end_of_line
	c[.Font_Family] = a.font_family != b.font_family
	c[.Font_Info] = a.font_info != b.font_info
	c[.Font_Ligatures] = a.font_ligatures != b.font_ligatures
	c[.Font_Size] = a.font_size != b.font_size
	c[.Font_Weight] = a.font_weight != b.font_weight
	c[.Font_Variations] = a.font_variations != b.font_variations
	c[.Format_On_Paste] = a.format_on_paste != b.format_on_paste
	c[.Format_On_Type] = a.format_on_type != b.format_on_type
	c[.Glyph_Margin] = a.glyph_margin != b.glyph_margin
	c[.Goto_Location] = a.goto_location != b.goto_location
	c[.Hide_Cursor_In_Overview_Ruler] = a.hide_cursor_in_overview_ruler != b.hide_cursor_in_overview_ruler
	c[.Hover] = a.hover != b.hover
	c[.In_Diff_Editor] = a.in_diff_editor != b.in_diff_editor
	c[.Inline_Suggest] = a.inline_suggest != b.inline_suggest
	c[.Letter_Spacing] = a.letter_spacing != b.letter_spacing
	c[.Lightbulb] = a.lightbulb != b.lightbulb
	c[.Line_Decorations_Width] = a.line_decorations_width != b.line_decorations_width
	c[.Line_Height] = a.line_height != b.line_height
	c[.Line_Numbers] = a.line_numbers != b.line_numbers
	c[.Line_Numbers_Min_Chars] = a.line_numbers_min_chars != b.line_numbers_min_chars
	c[.Linked_Editing] = a.linked_editing != b.linked_editing
	c[.Links] = a.links != b.links
	c[.Markdown_Images] = !markdown_images_equal(a.markdown_images, b.markdown_images)
	c[.Match_Brackets] = a.match_brackets != b.match_brackets
	c[.Minimap] = a.minimap != b.minimap
	c[.Mouse_Style] = a.mouse_style != b.mouse_style
	c[.Mouse_Wheel_Scroll_Sensitivity] = a.mouse_wheel_scroll_sensitivity != b.mouse_wheel_scroll_sensitivity
	c[.Mouse_Wheel_Zoom] = a.mouse_wheel_zoom != b.mouse_wheel_zoom
	c[.Multi_Cursor_Merge_Overlapping] = a.multi_cursor_merge_overlapping != b.multi_cursor_merge_overlapping
	c[.Multi_Cursor_Modifier] = a.multi_cursor_modifier != b.multi_cursor_modifier
	c[.Mouse_Middle_Click_Action] = a.mouse_middle_click_action != b.mouse_middle_click_action
	c[.Multi_Cursor_Paste] = a.multi_cursor_paste != b.multi_cursor_paste
	c[.Multi_Cursor_Limit] = a.multi_cursor_limit != b.multi_cursor_limit
	c[.Occurrences_Highlight] = a.occurrences_highlight != b.occurrences_highlight
	c[.Occurrences_Highlight_Delay] = a.occurrences_highlight_delay != b.occurrences_highlight_delay
	c[.Occurrences_Highlight_From_All_Providers] = a.occurrences_highlight_from_all_providers != b.occurrences_highlight_from_all_providers
	c[.Overtype_Cursor_Style] = a.overtype_cursor_style != b.overtype_cursor_style
	c[.Overtype_On_Paste] = a.overtype_on_paste != b.overtype_on_paste
	c[.Overview_Ruler_Border] = a.overview_ruler_border != b.overview_ruler_border
	c[.Overview_Ruler_Lanes] = a.overview_ruler_lanes != b.overview_ruler_lanes
	c[.Padding] = a.padding != b.padding
	c[.Paste_As] = a.paste_as != b.paste_as
	c[.Parameter_Hints] = a.parameter_hints != b.parameter_hints
	c[.Peek_Widget_Default_Focus] = a.peek_widget_default_focus != b.peek_widget_default_focus
	c[.Placeholder] = a.placeholder != b.placeholder
	c[.Definition_Link_Opens_In_Peek] = a.definition_link_opens_in_peek != b.definition_link_opens_in_peek
	c[.Quick_Suggestions] = a.quick_suggestions != b.quick_suggestions
	c[.Quick_Suggestions_Delay] = a.quick_suggestions_delay != b.quick_suggestions_delay
	c[.Read_Only] = a.read_only != b.read_only
	c[.Read_Only_Message] = !read_only_message_equal(a.read_only_message, b.read_only_message)
	c[.Rename_On_Type] = a.rename_on_type != b.rename_on_type
	c[.Render_Rich_Screen_Reader_Content] = a.render_rich_screen_reader_content != b.render_rich_screen_reader_content
	c[.Render_Control_Characters] = a.render_control_characters != b.render_control_characters
	c[.Render_Final_Newline] = a.render_final_newline != b.render_final_newline
	c[.Render_Line_Highlight] = a.render_line_highlight != b.render_line_highlight
	c[.Render_Line_Highlight_Only_When_Focus] = a.render_line_highlight_only_when_focus != b.render_line_highlight_only_when_focus
	c[.Render_Validation_Decorations] = a.render_validation_decorations != b.render_validation_decorations
	c[.Render_Whitespace] = a.render_whitespace != b.render_whitespace
	c[.Reveal_Horizontal_Right_Padding] = a.reveal_horizontal_right_padding != b.reveal_horizontal_right_padding
	c[.Rounded_Selection] = a.rounded_selection != b.rounded_selection
	c[.Rulers] = !slice.equal(a.rulers, b.rulers)
	c[.Scrollbar] = a.scrollbar != b.scrollbar
	c[.Scroll_Beyond_Last_Column] = a.scroll_beyond_last_column != b.scroll_beyond_last_column
	c[.Scroll_Beyond_Last_Line] = a.scroll_beyond_last_line != b.scroll_beyond_last_line
	c[.Scroll_Predominant_Axis] = a.scroll_predominant_axis != b.scroll_predominant_axis
	c[.Selection_Clipboard] = a.selection_clipboard != b.selection_clipboard
	c[.Selection_Highlight] = a.selection_highlight != b.selection_highlight
	c[.Selection_Highlight_Max_Length] = a.selection_highlight_max_length != b.selection_highlight_max_length
	c[.Selection_Highlight_Multiline] = a.selection_highlight_multiline != b.selection_highlight_multiline
	c[.Selected_Text_Match_Mode] = a.selected_text_match_mode != b.selected_text_match_mode
	c[.Select_On_Line_Numbers] = a.select_on_line_numbers != b.select_on_line_numbers
	c[.Show_Folding_Controls] = a.show_folding_controls != b.show_folding_controls
	c[.Show_Unused] = a.show_unused != b.show_unused
	c[.Snippet_Suggestions] = a.snippet_suggestions != b.snippet_suggestions
	c[.Smart_Select] = a.smart_select != b.smart_select
	c[.Smooth_Scrolling] = a.smooth_scrolling != b.smooth_scrolling
	c[.Sticky_Scroll] = a.sticky_scroll != b.sticky_scroll
	c[.Sticky_Tab_Stops] = a.sticky_tab_stops != b.sticky_tab_stops
	c[.Stop_Rendering_Line_After] = a.stop_rendering_line_after != b.stop_rendering_line_after
	c[.Suggest] = a.suggest != b.suggest
	c[.Suggest_Font_Size] = a.suggest_font_size != b.suggest_font_size
	c[.Suggest_Line_Height] = a.suggest_line_height != b.suggest_line_height
	c[.Suggest_On_Trigger_Characters] = a.suggest_on_trigger_characters != b.suggest_on_trigger_characters
	c[.Suggest_Selection] = a.suggest_selection != b.suggest_selection
	c[.Tab_Completion] = a.tab_completion != b.tab_completion
	c[.Tab_Index] = a.tab_index != b.tab_index
	c[.Trim_Whitespace_On_Delete] = a.trim_whitespace_on_delete != b.trim_whitespace_on_delete
	c[.Unicode_Highlighting] = !unicode_highlight_equal(&a.unicode_highlighting, &b.unicode_highlighting)
	c[.Unusual_Line_Terminators] = a.unusual_line_terminators != b.unusual_line_terminators
	c[.Use_Shadow_DOM] = a.use_shadow_dom != b.use_shadow_dom
	c[.Use_Tab_Stops] = a.use_tab_stops != b.use_tab_stops
	c[.Word_Break] = a.word_break != b.word_break
	c[.Word_Segmenter_Locales] = !slice.equal(a.word_segmenter_locales, b.word_segmenter_locales)
	c[.Word_Separators] = a.word_separators != b.word_separators
	c[.Word_Wrap] = a.word_wrap != b.word_wrap
	c[.Word_Wrap_Break_After_Characters] = a.word_wrap_break_after_characters != b.word_wrap_break_after_characters
	c[.Word_Wrap_Break_Before_Characters] = a.word_wrap_break_before_characters != b.word_wrap_break_before_characters
	c[.Word_Wrap_Column] = a.word_wrap_column != b.word_wrap_column
	c[.Word_Wrap_Override1] = a.word_wrap_override1 != b.word_wrap_override1
	c[.Word_Wrap_Override2] = a.word_wrap_override2 != b.word_wrap_override2
	c[.Wrapping_Indent] = a.wrapping_indent != b.wrapping_indent
	c[.Wrapping_Strategy] = a.wrapping_strategy != b.wrapping_strategy
	c[.Show_Deprecated] = a.show_deprecated != b.show_deprecated
	c[.Inertial_Scroll] = a.inertial_scroll != b.inertial_scroll
	c[.Inlay_Hints] = a.inlay_hints != b.inlay_hints
	c[.Wrap_On_Escaped_Line_Feeds] = a.wrap_on_escaped_line_feeds != b.wrap_on_escaped_line_feeds
	c[.Word_Wrap_Indicator] = a.word_wrap_indicator != b.word_wrap_indicator
	c[.Effective_Cursor_Style] = a.effective_cursor_style != b.effective_cursor_style
	c[.Editor_Class_Name] = a.editor_class_name != b.editor_class_name
	c[.Pixel_Ratio] = a.pixel_ratio != b.pixel_ratio
	c[.Tab_Focus_Mode] = a.tab_focus_mode != b.tab_focus_mode
	c[.Layout_Info] = a.layout_info != b.layout_info
	c[.Wrapping_Info] = a.wrapping_info != b.wrapping_info
	c[.Default_Color_Decorators] = a.default_color_decorators != b.default_color_decorators
	c[.Color_Decorators_Activated_On] = a.color_decorators_activated_on != b.color_decorators_activated_on
	c[.Inline_Completions_Accessibility_Verbose] = a.inline_completions_accessibility_verbose != b.inline_completions_accessibility_verbose
	c[.Effective_Edit_Context] = a.effective_edit_context != b.effective_edit_context
	c[.Scroll_On_Middle_Click] = a.scroll_on_middle_click != b.scroll_on_middle_click
	c[.Effective_Allow_Variable_Fonts] = a.effective_allow_variable_fonts != b.effective_allow_variable_fonts
	c[.Double_Click_Selects_Block] = a.double_click_selects_block != b.double_click_selects_block
	c[.Fullwidth_Character_Width] = a.fullwidth_character_width != b.fullwidth_character_width
	c[.Effective_Fullwidth_Character_Width] = a.effective_fullwidth_character_width != b.effective_fullwidth_character_width
	c[.Cursor_Shape] = a.cursor_shape != b.cursor_shape
	for changed in c do if changed do any_changed = true
	return
}


@(private = "file")
UNICODE_HIGHLIGHT_DEFAULTS :: Internal_Unicode_Highlight_Options {
	non_basic_ascii      = .In_Untrusted_Workspace,
	invisible_characters = true,
	ambiguous_characters = true,
	include_comments     = .In_Untrusted_Workspace,
	include_strings      = .True,
}

@(init, private = "file")
init_defaults :: proc "contextless" () {
	EDITOR_OPTION_DEFAULTS.unicode_highlighting.allowed_locales = default_allowed_locales[:]
}

@(private = "file")
markdown_images_equal :: proc(a, b: Editor_Markdown_Images_Options) -> bool {
	return a.allow_all_origins == b.allow_all_origins && slice.equal(a.allowed_origins, b.allowed_origins)
}

@(private = "file")
read_only_message_equal :: proc(a, b: ^base.Markdown_String) -> bool {
	if a == b do return true
	if a == nil || b == nil do return false
	return base.markdown_string_equal(a^, b^)
}

@(private = "file")
unicode_highlight_equal :: proc(a, b: ^Internal_Unicode_Highlight_Options) -> bool {
	same_keys :: proc(x, y: []string) -> bool {
		if len(x) != len(y) do return false
		for key in x do if !slice.contains(y, key) do return false
		return true
	}
	return(
		a.non_basic_ascii == b.non_basic_ascii &&
		a.invisible_characters == b.invisible_characters &&
		a.ambiguous_characters == b.ambiguous_characters &&
		a.include_comments == b.include_comments &&
		a.include_strings == b.include_strings &&
		same_keys(a.allowed_characters, b.allowed_characters) &&
		same_keys(a.allowed_locales, b.allowed_locales) \
	)
}

// ---- validation of simple values

// The string of a value of one of the enums above, allocated from `allocator`: 'wordWrapColumn' for .Word_Wrap_Column.
editor_option_enum_string :: proc(value: $E, allocator := context.allocator) -> string where intrinsics.type_is_enum(E) {
	name, ok := reflect.enum_name_from_value(value)
	if !ok do return ""
	when E == Text_Editor_Cursor_Style {
		return cursor_style_to_string(value)
	} else {
		out := strings.builder_make(0, len(name), allocator)
		upper := false
		for i in 0 ..< len(name) {
			c := name[i]
			if c == '_' {
				upper = true
				continue
			}
			if !upper && c >= 'A' && c <= 'Z' do c += 'a' - 'A'
			upper = false
			strings.write_byte(&out, c)
		}
		return strings.to_string(out)
	}
}

// 'wordWrapColumn' matches Word_Wrap_Column.
@(private = "file")
matches_enum_name :: proc(value, name: string) -> bool {
	i := 0
	upper := false
	for k in 0 ..< len(name) {
		c := name[k]
		if c == '_' {
			upper = true
			continue
		}
		if !upper && c >= 'A' && c <= 'Z' do c += 'a' - 'A'
		upper = false
		if i >= len(value) || value[i] != c do return false
		i += 1
	}
	return i == len(value)
}

// `stringSet`: every value of E is allowed.
@(private = "file")
string_enum :: proc(value: base.Js_Value, default: $E) -> E {
	s, ok := value.(string)
	if !ok do return default
	for field in reflect.enum_fields_zipped(E) do if matches_enum_name(s, field.name) do return E(field.value)
	return default
}

// `primitiveSet`: for enums whose first two values are False and True.
@(private = "file")
primitive_set :: proc(value: base.Js_Value, default: $E) -> E {
	if b, ok := value.(bool); ok do return .True if b else .False
	if s, ok := value.(string); ok && s != "true" && s != "false" do return string_enum(value, default)
	return default
}

@(private = "file")
boolean :: proc(value: base.Js_Value, default: bool) -> bool {
	if value == nil do return default
	if s, ok := value.(string); ok && s == "false" do return false // treat the string 'false' as false
	return !base.js_value_is_falsy(value)
}

// `parseInt(s, 10)`
@(private = "file")
parse_int :: proc(s: string) -> f64 {
	t := base.text_trim_start(s)
	end := 0
	if end < len(t) && (t[end] == '-' || t[end] == '+') do end += 1
	digits := end
	for end < len(t) && t[end] >= '0' && t[end] <= '9' do end += 1
	if end == digits do return math.nan_f64()
	return strconv.parse_f64(t[:end]) or_else math.nan_f64()
}

// `parseFloat(s)`
@(private = "file")
parse_float :: proc(s: string) -> f64 {
	t := base.text_trim_start(s)
	i := 0
	negative := false
	if i < len(t) && (t[i] == '-' || t[i] == '+') {
		negative = t[i] == '-'
		i += 1
	}
	if strings.has_prefix(t[i:], "Infinity") do return math.inf_f64(-1 if negative else 1)
	digits := 0
	for i < len(t) && t[i] >= '0' && t[i] <= '9' {i += 1; digits += 1}
	if i < len(t) && t[i] == '.' {
		i += 1
		for i < len(t) && t[i] >= '0' && t[i] <= '9' {i += 1; digits += 1}
	}
	if digits == 0 do return math.nan_f64()
	if i < len(t) && (t[i] == 'e' || t[i] == 'E') {
		k := i + 1
		if k < len(t) && (t[k] == '-' || t[k] == '+') do k += 1
		first := k
		for k < len(t) && t[k] >= '0' && t[k] <= '9' do k += 1
		if k > first do i = k
	}
	return strconv.parse_f64(t[:i]) or_else math.nan_f64()
}

// The result wraps to 32 bits like upstream's `| 0`.
@(private)
clamped_int :: proc(value: base.Js_Value, default, minimum, maximum: int) -> int {
	v: f64
	#partial switch x in value {
	case f64: v = x
	case string: v = parse_int(x)
	case: return default
	}
	if math.is_nan(v) do return default
	return int(i32(i64(clamp(v, f64(minimum), f64(maximum))) & 0xFFFFFFFF))
}

@(private = "file")
to_float :: proc(value: base.Js_Value, default: f64) -> f64 {
	v: f64
	#partial switch x in value {
	case f64: v = x
	case string: v = parse_float(x)
	case: return default
	}
	return default if math.is_nan(v) else v
}

@(private = "file")
string_option :: proc(value: base.Js_Value, default: string, allocator: runtime.Allocator) -> string {
	s, ok := value.(string)
	return strings.clone(s, allocator) if ok else default
}

// The fields of an option that must be an object. `typeof [] === 'object'`: an array has none of them.
@(private = "file")
Fields :: struct {
	object: ^base.Js_Object,
}

@(private = "file")
fields_of :: proc(value: base.Js_Value) -> (fields: Fields, ok: bool) {
	#partial switch x in value {
	case ^base.Js_Object: return {x}, true
	case ^base.Js_Array: return {}, true
	}
	return
}

@(private = "file")
get :: proc(f: Fields, key: string) -> base.Js_Value {
	return base.js_object_get(f.object, key) if f.object != nil else nil
}

// ---- validation of single options

@(private = "file")
validate_accessibility_support :: proc(input: base.Js_Value) -> platform.Accessibility_Support {
	switch s := input.(string) or_else ""; s {
	case "auto": return .Unknown
	case "off": return .Disabled
	case "on": return .Enabled
	}
	return EDITOR_OPTION_DEFAULTS.accessibility_support
}

@(private = "file")
validate_comments :: proc(input: base.Js_Value) -> Editor_Comments_Options {
	d := EDITOR_OPTION_DEFAULTS.comments
	f, ok := fields_of(input)
	if !ok do return d
	return {
		insert_space = boolean(get(f, "insertSpace"), d.insert_space),
		ignore_empty_lines = boolean(get(f, "ignoreEmptyLines"), d.ignore_empty_lines),
	}
}

@(private = "file")
validate_cursor_blinking :: proc(input: base.Js_Value) -> Text_Editor_Cursor_Blinking_Style {
	if s, ok := input.(string); ok && s == "hidden" do return EDITOR_OPTION_DEFAULTS.cursor_blinking // not a setting
	return string_enum(input, EDITOR_OPTION_DEFAULTS.cursor_blinking)
}

cursor_blinking_style_from_string :: proc(style: string) -> Text_Editor_Cursor_Blinking_Style {
	return validate_cursor_blinking(style)
}

cursor_style_to_string :: proc(style: Text_Editor_Cursor_Style) -> string {
	switch style {
	case .Line: return "line"
	case .Block: return "block"
	case .Underline: return "underline"
	case .Line_Thin: return "line-thin"
	case .Block_Outline: return "block-outline"
	case .Underline_Thin: return "underline-thin"
	}
	return ""
}

cursor_style_from_string :: proc(style: string) -> (value: Text_Editor_Cursor_Style, ok: bool) #optional_ok {
	for v in Text_Editor_Cursor_Style do if cursor_style_to_string(v) == style do return v, true
	return .Line, false
}

@(private = "file")
validate_cursor_style :: proc(input: base.Js_Value) -> Text_Editor_Cursor_Style {
	return cursor_style_from_string(input.(string) or_else "") or_else EDITOR_OPTION_DEFAULTS.cursor_style
}

@(private = "file")
validate_overtype_cursor_style :: proc(input: base.Js_Value) -> Text_Editor_Cursor_Style {
	return cursor_style_from_string(input.(string) or_else "") or_else EDITOR_OPTION_DEFAULTS.overtype_cursor_style
}

// `editorGpuAcceleration`: the state behind disableEditorView.
editor_gpu_acceleration_on_did_change_availability: base.Emitter(struct{})
@(private = "file")
editor_view_disabled: bool

@(private = "file")
validate_gpu_acceleration :: proc(input: base.Js_Value) -> Experimental_Gpu_Acceleration {
	value := string_enum(input, EDITOR_OPTION_DEFAULTS.experimental_gpu_acceleration)
	// `on` renders with `editorView` too.
	if value == .On do value = .Editor_View
	return .Off if editor_view_disabled else value
}

editor_gpu_acceleration_disable_editor_view :: proc() {
	if editor_view_disabled do return
	editor_view_disabled = true
	base.fire(&editor_gpu_acceleration_on_did_change_availability, struct{}{})
}

@(private = "file")
validate_find :: proc(input: base.Js_Value) -> Editor_Find_Options {
	d := EDITOR_OPTION_DEFAULTS.find
	f, ok := fields_of(input)
	if !ok do return d
	seed := string_enum(get(f, "seedSearchStringFromSelection"), d.seed_search_string_from_selection)
	if b, is_bool := get(f, "seedSearchStringFromSelection").(bool); is_bool do seed = .Always if b else .Never
	auto := string_enum(get(f, "autoFindInSelection"), d.auto_find_in_selection)
	if b, is_bool := get(f, "autoFindInSelection").(bool); is_bool do auto = .Always if b else .Never
	return {
		cursor_move_on_type = boolean(get(f, "cursorMoveOnType"), d.cursor_move_on_type),
		find_on_type = boolean(get(f, "findOnType"), d.find_on_type),
		seed_search_string_from_selection = seed,
		auto_find_in_selection = auto,
		global_find_clipboard = boolean(get(f, "globalFindClipboard"), d.global_find_clipboard),
		add_extra_space_on_top = boolean(get(f, "addExtraSpaceOnTop"), d.add_extra_space_on_top),
		loop = boolean(get(f, "loop"), d.loop),
		close_on_result = boolean(get(f, "closeOnResult"), d.close_on_result),
		history = string_enum(get(f, "history"), d.history),
		replace_history = string_enum(get(f, "replaceHistory"), d.replace_history),
	}
}

editor_option_validate_font_family :: proc(input: base.Js_Value, allocator := context.allocator) -> string {
	return string_option(input, EDITOR_FONT_DEFAULT_FAMILY, allocator)
}

editor_option_validate_font_ligatures :: proc(input: base.Js_Value, allocator := context.allocator) -> string {
	if input == nil do return FONT_LIGATURES_OFF
	if s, ok := input.(string); ok {
		if s == "false" || s == "" do return FONT_LIGATURES_OFF
		if s == "true" do return FONT_LIGATURES_ON
		return strings.clone(s, allocator)
	}
	return FONT_LIGATURES_OFF if base.js_value_is_falsy(input) else FONT_LIGATURES_ON
}

editor_option_validate_font_variations :: proc(input: base.Js_Value, allocator := context.allocator) -> string {
	if input == nil do return FONT_VARIATION_OFF
	if s, ok := input.(string); ok {
		if s == "false" do return FONT_VARIATION_OFF
		if s == "true" do return FONT_VARIATION_TRANSLATE
		return strings.clone(s, allocator)
	}
	return FONT_VARIATION_OFF if base.js_value_is_falsy(input) else FONT_VARIATION_TRANSLATE
}

editor_option_validate_font_size :: proc(input: base.Js_Value) -> f64 {
	r := to_float(input, EDITOR_FONT_DEFAULT_SIZE)
	return EDITOR_FONT_DEFAULT_SIZE if r == 0 else clamp(r, 6, 100)
}

editor_option_validate_font_weight :: proc(input: base.Js_Value, allocator := context.allocator) -> string {
	if s, ok := input.(string); ok {
		if s == "normal" do return "normal"
		if s == "bold" do return "bold"
	}
	weight := clamped_int(input, 0, 1, 1000)
	if weight == 0 do return EDITOR_FONT_DEFAULT_WEIGHT
	buf: [8]u8
	return strings.clone(strconv.write_int(buf[:], i64(weight), 10), allocator)
}

editor_option_validate_line_height :: proc(input: base.Js_Value) -> f64 {
	return clamp(to_float(input, EDITOR_FONT_DEFAULT_LINE_HEIGHT), 0, 150)
}

editor_option_validate_letter_spacing :: proc(input: base.Js_Value) -> f64 {
	return clamp(to_float(input, EDITOR_FONT_DEFAULT_LETTER_SPACING), -5, 20)
}

@(private = "file")
validate_goto_location :: proc(input: base.Js_Value, allocator: runtime.Allocator) -> Go_To_Location_Options {
	d := EDITOR_OPTION_DEFAULTS.goto_location
	f, ok := fields_of(input)
	if !ok do return d
	P :: Go_To_Location_Values.Peek
	return {
		multiple = string_enum(get(f, "multiple"), d.multiple),
		multiple_definitions = string_enum(get(f, "multipleDefinitions"), P),
		multiple_type_definitions = string_enum(get(f, "multipleTypeDefinitions"), P),
		multiple_declarations = string_enum(get(f, "multipleDeclarations"), P),
		multiple_implementations = string_enum(get(f, "multipleImplementations"), P),
		multiple_references = string_enum(get(f, "multipleReferences"), P),
		multiple_tests = string_enum(get(f, "multipleTests"), P),
		alternative_definition_command = string_option(get(f, "alternativeDefinitionCommand"), d.alternative_definition_command, allocator),
		alternative_type_definition_command = string_option(get(f, "alternativeTypeDefinitionCommand"), d.alternative_type_definition_command, allocator),
		alternative_declaration_command = string_option(get(f, "alternativeDeclarationCommand"), d.alternative_declaration_command, allocator),
		alternative_implementation_command = string_option(get(f, "alternativeImplementationCommand"), d.alternative_implementation_command, allocator),
		alternative_reference_command = string_option(get(f, "alternativeReferenceCommand"), d.alternative_reference_command, allocator),
		alternative_tests_command = string_option(get(f, "alternativeTestsCommand"), d.alternative_tests_command, allocator),
	}
}

@(private = "file")
validate_hover :: proc(input: base.Js_Value) -> Editor_Hover_Options {
	d := EDITOR_OPTION_DEFAULTS.hover
	f, ok := fields_of(input)
	if !ok do return d
	return {
		enabled = string_enum(get(f, "enabled"), d.enabled),
		delay = clamped_int(get(f, "delay"), d.delay, 0, 10000),
		sticky = boolean(get(f, "sticky"), d.sticky),
		hiding_delay = clamped_int(get(f, "hidingDelay"), d.hiding_delay, 0, 600000),
		above = boolean(get(f, "above"), d.above),
		show_long_line_warning = boolean(get(f, "showLongLineWarning"), d.show_long_line_warning),
	}
}

// The origin of an absolute URL (`https://example.com:8080`), not ok if it has none, as `data:` URLs.
get_url_origin :: proc(url: string, allocator := context.allocator) -> (origin: string, ok: bool) {
	// The URL parser drops surrounding controls and spaces, and tabs and line breaks everywhere.
	is_c0_or_space :: proc(r: rune) -> bool {return r <= ' '}
	s := strings.trim_right_proc(strings.trim_left_proc(url, is_c0_or_space), is_c0_or_space)
	clean := make([dynamic]u8, 0, len(s), context.temp_allocator)
	for c in transmute([]u8)s do if c != '\t' && c != '\n' && c != '\r' do append(&clean, c)
	s = string(clean[:])

	colon := strings.index_byte(s, ':')
	if colon <= 0 do return
	for c, i in transmute([]u8)s[:colon] {
		letter := c | 0x20 >= 'a' && c | 0x20 <= 'z'
		if !letter && (i == 0 || !(c >= '0' && c <= '9' || c == '+' || c == '-' || c == '.')) do return
	}
	scheme := strings.to_lower(s[:colon], context.temp_allocator)
	default_port := 0
	switch scheme {
	case "http", "ws": default_port = 80
	case "https", "wss": default_port = 443
	case "ftp": default_port = 21
	case "blob": return get_url_origin(s[colon + 1:], allocator)
	case: return // an opaque origin, 'null'
	}
	rest := strings.trim_left(s[colon + 1:], "/\\")
	if end := strings.index_any(rest, "/\\?#"); end >= 0 do rest = rest[:end]
	if at := strings.last_index_byte(rest, '@'); at >= 0 do rest = rest[at + 1:]

	host := rest
	port := default_port
	bracket := strings.last_index_byte(rest, ']')
	if k := strings.last_index_byte(rest, ':'); k > bracket {
		host = rest[:k]
		if text := rest[k + 1:]; text != "" {
			port = 0
			for c in transmute([]u8)text {
				if c < '0' || c > '9' do return
				port = port * 10 + int(c - '0')
				if port > 65535 do return
			}
		}
	}
	if strings.contains(host, "%") {
		host = net.percent_decode(host, context.temp_allocator) or_return
	}
	if host == "" || strings.index_any(host, " #/<>?@\\^|%") >= 0 || (bracket < 0 && strings.index_any(host, ":[]") >= 0) do return
	host = base.text_to_lower_case(host, context.temp_allocator)
	if port == default_port do return strings.concatenate({scheme, "://", host}, allocator), true
	buf: [8]u8
	return strings.concatenate({scheme, "://", host, ":", strconv.write_int(buf[:], i64(port), 10)}, allocator), true
}

is_markdown_image_allowed :: proc(options: Editor_Markdown_Images_Options, url: string) -> bool {
	if options.allow_all_origins do return true
	origin, ok := get_url_origin(url, context.temp_allocator)
	return ok && slice.contains(options.allowed_origins, origin)
}

@(private = "file")
validate_markdown_images :: proc(input: base.Js_Value, allocator: runtime.Allocator) -> Editor_Markdown_Images_Options {
	d := EDITOR_OPTION_DEFAULTS.markdown_images
	f, ok := fields_of(input)
	if !ok do return d
	if all, is_bool := get(f, "allowedOrigins").(bool); is_bool && all do return {allow_all_origins = true}
	list, is_list := get(f, "allowedOrigins").(^base.Js_Array)
	if !is_list do return d
	origins := make([dynamic]string, allocator)
	for item in list.items {
		s := item.(string) or_continue
		origin := get_url_origin(s, allocator) or_continue
		if slice.contains(origins[:], origin) do delete(origin, allocator)
		else do append(&origins, origin)
	}
	return {allowed_origins = origins[:]}
}

@(private = "file")
validate_lightbulb :: proc(input: base.Js_Value) -> Editor_Lightbulb_Options {
	d := EDITOR_OPTION_DEFAULTS.lightbulb
	f, ok := fields_of(input)
	return {string_enum(get(f, "enabled"), d.enabled)} if ok else d
}

@(private = "file")
validate_sticky_scroll :: proc(input: base.Js_Value) -> Editor_Sticky_Scroll_Options {
	d := EDITOR_OPTION_DEFAULTS.sticky_scroll
	f, ok := fields_of(input)
	if !ok do return d
	return {
		enabled = boolean(get(f, "enabled"), d.enabled),
		max_line_count = clamped_int(get(f, "maxLineCount"), d.max_line_count, 1, 20),
		default_model = string_enum(get(f, "defaultModel"), d.default_model),
		scroll_with_editor = boolean(get(f, "scrollWithEditor"), d.scroll_with_editor),
	}
}

@(private = "file")
validate_inlay_hints :: proc(input: base.Js_Value, allocator: runtime.Allocator) -> Editor_Inlay_Hints_Options {
	d := EDITOR_OPTION_DEFAULTS.inlay_hints
	f, ok := fields_of(input)
	if !ok do return d
	enabled := string_enum(get(f, "enabled"), d.enabled)
	if b, is_bool := get(f, "enabled").(bool); is_bool do enabled = .On if b else .Off
	return {
		enabled = enabled,
		font_size = clamped_int(get(f, "fontSize"), d.font_size, 0, 100),
		font_family = string_option(get(f, "fontFamily"), d.font_family, allocator),
		padding = boolean(get(f, "padding"), d.padding),
		maximum_length = clamped_int(get(f, "maximumLength"), d.maximum_length, 0, 1 << 53 - 1),
	}
}

@(private = "file")
validate_line_decorations_width :: proc(input: base.Js_Value) -> f64 {
	if s, ok := input.(string); ok && strings.has_suffix(s, "ch") {
		// /^\d+(\.\d+)?ch$/
		number := s[:len(s) - 2]
		dot := strings.index_byte(number, '.')
		all_digits :: proc(t: string) -> bool {
			for c in transmute([]u8)t do if c < '0' || c > '9' do return false
			return t != ""
		}
		if all_digits(number) || (dot >= 0 && all_digits(number[:dot]) && all_digits(number[dot + 1:])) {
			return -parse_float(number) // negative numbers signal a multiple
		}
	}
	return f64(clamped_int(input, int(EDITOR_OPTION_DEFAULTS.line_decorations_width), 0, 1000))
}

@(private = "file")
validate_minimap :: proc(input: base.Js_Value, allocator: runtime.Allocator) -> Editor_Minimap_Options {
	d := EDITOR_OPTION_DEFAULTS.minimap
	f, ok := fields_of(input)
	if !ok do return d
	header_regex := d.mark_section_header_regex
	if s, is_string := get(f, "markSectionHeaderRegex").(string); is_string {
		if program, err := regex.compile(s, {}, context.temp_allocator); err.kind == .None {
			regex.program_destroy(program)
			header_regex = strings.clone(s, allocator)
		}
	}
	return {
		enabled = boolean(get(f, "enabled"), d.enabled),
		autohide = string_enum(get(f, "autohide"), d.autohide),
		size = string_enum(get(f, "size"), d.size),
		side = string_enum(get(f, "side"), d.side),
		show_slider = string_enum(get(f, "showSlider"), d.show_slider),
		render_characters = boolean(get(f, "renderCharacters"), d.render_characters),
		scale = clamped_int(get(f, "scale"), 1, 1, 3),
		max_column = clamped_int(get(f, "maxColumn"), d.max_column, 1, 10000),
		show_region_section_headers = boolean(get(f, "showRegionSectionHeaders"), d.show_region_section_headers),
		show_mark_section_headers = boolean(get(f, "showMarkSectionHeaders"), d.show_mark_section_headers),
		mark_section_header_regex = header_regex,
		section_header_font_size = clamp(to_float(get(f, "sectionHeaderFontSize"), d.section_header_font_size), 4, 32),
		section_header_letter_spacing = clamp(to_float(get(f, "sectionHeaderLetterSpacing"), d.section_header_letter_spacing), 0, 5),
	}
}

@(private = "file")
validate_multi_cursor_modifier :: proc(input: base.Js_Value) -> Multi_Cursor_Modifier {
	switch s := input.(string) or_else ""; s {
	case "ctrlCmd": return .Meta_Key when base.IS_MACINTOSH else .Ctrl_Key
	case "alt": return .Alt_Key
	}
	return EDITOR_OPTION_DEFAULTS.multi_cursor_modifier
}

@(private = "file")
validate_padding :: proc(input: base.Js_Value) -> Internal_Editor_Padding_Options {
	f, ok := fields_of(input)
	if !ok do return EDITOR_OPTION_DEFAULTS.padding
	return {clamped_int(get(f, "top"), 0, 0, 1000), clamped_int(get(f, "bottom"), 0, 0, 1000)}
}

@(private = "file")
validate_parameter_hints :: proc(input: base.Js_Value) -> Internal_Parameter_Hint_Options {
	d := EDITOR_OPTION_DEFAULTS.parameter_hints
	f, ok := fields_of(input)
	if !ok do return d
	return {enabled = boolean(get(f, "enabled"), d.enabled), cycle = boolean(get(f, "cycle"), d.cycle)}
}

@(private = "file")
validate_placeholder :: proc(input: base.Js_Value, allocator: runtime.Allocator) -> Maybe(string) {
	if s, ok := input.(string); ok do return strings.clone(s, allocator)
	return EDITOR_OPTION_DEFAULTS.placeholder
}

@(private = "file")
validate_quick_suggestions :: proc(input: base.Js_Value) -> Internal_Quick_Suggestions_Options {
	d := EDITOR_OPTION_DEFAULTS.quick_suggestions
	one :: proc(value: base.Js_Value, default: Quick_Suggestions_Value) -> Quick_Suggestions_Value {
		if b, ok := value.(bool); ok do return .On if b else .Off
		return string_enum(value, default)
	}
	#partial switch _ in input {
	case bool, string:
		// one value for all token types
		value := one(input, d.other)
		return {value, value, value}
	}
	f, ok := fields_of(input)
	if !ok do return d
	return {
		other = one(get(f, "other"), d.other),
		comments = one(get(f, "comments"), d.comments),
		strings = one(get(f, "strings"), d.strings),
	}
}

@(private = "file")
validate_line_numbers :: proc(raw: ^Editor_Options) -> Internal_Editor_Render_Line_Numbers_Options {
	if raw.line_numbers_fn.call != nil do return {.Custom, raw.line_numbers_fn}
	input := raw.values[.Line_Numbers]
	if input == nil do return EDITOR_OPTION_DEFAULTS.line_numbers
	switch s := input.(string) or_else ""; s {
	case "interval": return {render_type = .Interval}
	case "relative": return {render_type = .Relative}
	case "on": return {render_type = .On}
	}
	return {render_type = .Off}
}

@(private = "file")
validate_read_only_message :: proc(raw: ^Editor_Options) -> ^base.Markdown_String {return raw.read_only_message}

@(private = "file")
validate_rulers :: proc(input: base.Js_Value, allocator: runtime.Allocator) -> []Ruler_Option {
	list, ok := input.(^base.Js_Array)
	if !ok do return EDITOR_OPTION_DEFAULTS.rulers
	rulers := make([dynamic]Ruler_Option, 0, len(list.items), allocator)
	for item in list.items {
		if _, is_number := item.(f64); is_number {
			append(&rulers, Ruler_Option{column = clamped_int(item, 0, 0, 10000)})
		} else if f, is_object := fields_of(item); is_object {
			ruler := Ruler_Option{column = clamped_int(get(f, "column"), 0, 0, 10000)}
			if color, has_color := get(f, "color").(string); has_color do ruler.color = strings.clone(color, allocator)
			append(&rulers, ruler)
		}
	}
	slice.stable_sort_by(rulers[:], proc(a, b: Ruler_Option) -> bool {return a.column < b.column})
	return rulers[:]
}

@(private = "file")
validate_scrollbar :: proc(input: base.Js_Value) -> Internal_Editor_Scrollbar_Options {
	d := EDITOR_OPTION_DEFAULTS.scrollbar
	f, ok := fields_of(input)
	if !ok do return d
	visibility :: proc(value: base.Js_Value, default: base.Scrollbar_Visibility) -> base.Scrollbar_Visibility {
		s, is_string := value.(string)
		if !is_string do return default
		switch s {
		case "hidden": return .Hidden
		case "visible": return .Visible
		}
		return .Auto
	}
	horizontal_size := clamped_int(get(f, "horizontalScrollbarSize"), d.horizontal_scrollbar_size, 0, 1000)
	vertical_size := clamped_int(get(f, "verticalScrollbarSize"), d.vertical_scrollbar_size, 0, 1000)
	return {
		arrow_size = clamped_int(get(f, "arrowSize"), d.arrow_size, 0, 1000),
		vertical = visibility(get(f, "vertical"), d.vertical),
		horizontal = visibility(get(f, "horizontal"), d.horizontal),
		use_shadows = boolean(get(f, "useShadows"), d.use_shadows),
		vertical_has_arrows = boolean(get(f, "verticalHasArrows"), d.vertical_has_arrows),
		horizontal_has_arrows = boolean(get(f, "horizontalHasArrows"), d.horizontal_has_arrows),
		handle_mouse_wheel = boolean(get(f, "handleMouseWheel"), d.handle_mouse_wheel),
		always_consume_mouse_wheel = boolean(get(f, "alwaysConsumeMouseWheel"), d.always_consume_mouse_wheel),
		horizontal_scrollbar_size = horizontal_size,
		horizontal_slider_size = clamped_int(get(f, "horizontalSliderSize"), horizontal_size, 0, 1000),
		vertical_scrollbar_size = vertical_size,
		vertical_slider_size = clamped_int(get(f, "verticalSliderSize"), vertical_size, 0, 1000),
		scroll_by_page = boolean(get(f, "scrollByPage"), d.scroll_by_page),
		ignore_horizontal_scrollbar_in_content_height = boolean(
			get(f, "ignoreHorizontalScrollbarInContentHeight"),
			d.ignore_horizontal_scrollbar_in_content_height,
		),
	}
}

@(private = "file")
validate_unicode_highlight :: proc(input: base.Js_Value, allocator: runtime.Allocator) -> Internal_Unicode_Highlight_Options {
	d := EDITOR_OPTION_DEFAULTS.unicode_highlighting
	f, ok := fields_of(input)
	if !ok do return d
	boolean_map :: proc(value: base.Js_Value, default: []string, allocator: runtime.Allocator) -> []string {
		m, is_object := fields_of(value)
		if !is_object do return default
		if m.object == nil do return nil
		keys := make([dynamic]string, allocator)
		cursor: base.Js_Map_Cursor
		for key, v in base.js_map_next(&m.object.props, &cursor) {
			if b, is_bool := v.(bool); is_bool && b do append(&keys, strings.clone(key, allocator))
		}
		return keys[:]
	}
	U :: Unicode_Highlight_Setting.In_Untrusted_Workspace
	return {
		non_basic_ascii = primitive_set(get(f, "nonBasicASCII"), U),
		invisible_characters = boolean(get(f, "invisibleCharacters"), d.invisible_characters),
		ambiguous_characters = boolean(get(f, "ambiguousCharacters"), d.ambiguous_characters),
		include_comments = primitive_set(get(f, "includeComments"), U),
		include_strings = primitive_set(get(f, "includeStrings"), U),
		allowed_characters = boolean_map(get(f, "allowedCharacters"), d.allowed_characters, allocator),
		allowed_locales = boolean_map(get(f, "allowedLocales"), d.allowed_locales, allocator),
	}
}

@(private = "file")
validate_inline_suggest :: proc(input: base.Js_Value, allocator: runtime.Allocator) -> Internal_Inline_Suggest_Options {
	d := EDITOR_OPTION_DEFAULTS.inline_suggest
	f, ok := fields_of(input)
	if !ok do return d
	edits := d.edits
	if e, has_edits := fields_of(get(f, "edits")); has_edits do edits = {
		enabled = boolean(get(e, "enabled"), d.edits.enabled),
		show_collapsed = boolean(get(e, "showCollapsed"), d.edits.show_collapsed),
		allow_code_shifting = string_enum(get(e, "allowCodeShifting"), d.edits.allow_code_shifting),
		show_long_distance_hint = boolean(get(e, "showLongDistanceHint"), d.edits.show_long_distance_hint),
		long_distance_hint_context_line_count = clamped_int(get(e, "longDistanceHintContextLineCount"), d.edits.long_distance_hint_context_line_count, 0, 10),
		render_side_by_side = string_enum(get(e, "renderSideBySide"), d.edits.render_side_by_side),
	}
	experimental := d.experimental
	if e, has_experimental := fields_of(get(f, "experimental")); has_experimental do experimental = {
		suppress_inline_suggestions = string_option(get(e, "suppressInlineSuggestions"), d.experimental.suppress_inline_suggestions, allocator),
		show_on_suggest_conflict = string_enum(get(e, "showOnSuggestConflict"), d.experimental.show_on_suggest_conflict),
		empty_response_information = boolean(get(e, "emptyResponseInformation"), d.experimental.empty_response_information),
	}
	return {
		enabled = boolean(get(f, "enabled"), d.enabled),
		mode = string_enum(get(f, "mode"), d.mode),
		show_toolbar = string_enum(get(f, "showToolbar"), d.show_toolbar),
		suppress_suggestions = boolean(get(f, "suppressSuggestions"), d.suppress_suggestions),
		keep_on_blur = boolean(get(f, "keepOnBlur"), d.keep_on_blur),
		font_family = string_option(get(f, "fontFamily"), d.font_family, allocator),
		syntax_highlighting_enabled = boolean(get(f, "syntaxHighlightingEnabled"), d.syntax_highlighting_enabled),
		min_show_delay = clamped_int(get(f, "minShowDelay"), 0, 0, 10000),
		suppress_in_snippet_mode = boolean(get(f, "suppressInSnippetMode"), d.suppress_in_snippet_mode),
		edits = edits,
		trigger_command_on_provider_change = boolean(get(f, "triggerCommandOnProviderChange"), d.trigger_command_on_provider_change),
		experimental = experimental,
	}
}

@(private = "file")
validate_bracket_pair_colorization :: proc(input: base.Js_Value) -> Internal_Bracket_Pair_Colorization_Options {
	d := EDITOR_OPTION_DEFAULTS.bracket_pair_colorization
	f, ok := fields_of(input)
	if !ok do return d
	return {
		enabled = boolean(get(f, "enabled"), d.enabled),
		independent_color_pool_per_bracket_type = boolean(get(f, "independentColorPoolPerBracketType"), d.independent_color_pool_per_bracket_type),
	}
}

@(private = "file")
validate_guides :: proc(input: base.Js_Value) -> Internal_Guides_Options {
	d := EDITOR_OPTION_DEFAULTS.guides
	f, ok := fields_of(input)
	if !ok do return d
	return {
		bracket_pairs = primitive_set(get(f, "bracketPairs"), d.bracket_pairs),
		bracket_pairs_horizontal = primitive_set(get(f, "bracketPairsHorizontal"), d.bracket_pairs_horizontal),
		highlight_active_bracket_pair = boolean(get(f, "highlightActiveBracketPair"), d.highlight_active_bracket_pair),
		indentation = boolean(get(f, "indentation"), d.indentation),
		highlight_active_indentation = primitive_set(get(f, "highlightActiveIndentation"), d.highlight_active_indentation),
	}
}

@(private = "file")
validate_suggest :: proc(input: base.Js_Value) -> Internal_Suggest_Options {
	d := EDITOR_OPTION_DEFAULTS.suggest
	f, ok := fields_of(input)
	if !ok do return d
	return {
		insert_mode = string_enum(get(f, "insertMode"), d.insert_mode),
		filter_graceful = boolean(get(f, "filterGraceful"), d.filter_graceful),
		snippets_prevent_quick_suggestions = boolean(get(f, "snippetsPreventQuickSuggestions"), d.filter_graceful), // sic
		locality_bonus = boolean(get(f, "localityBonus"), d.locality_bonus),
		share_suggest_selections = boolean(get(f, "shareSuggestSelections"), d.share_suggest_selections),
		selection_mode = string_enum(get(f, "selectionMode"), d.selection_mode),
		reopen_on_delete = boolean(get(f, "reopenOnDelete"), d.reopen_on_delete),
		show_icons = boolean(get(f, "showIcons"), d.show_icons),
		show_status_bar = boolean(get(f, "showStatusBar"), d.show_status_bar),
		preview = boolean(get(f, "preview"), d.preview),
		preview_mode = string_enum(get(f, "previewMode"), d.preview_mode),
		show_inline_details = boolean(get(f, "showInlineDetails"), d.show_inline_details),
		fit_width_to_details = boolean(get(f, "fitWidthToDetails"), d.fit_width_to_details),
		show_methods = boolean(get(f, "showMethods"), d.show_methods),
		show_functions = boolean(get(f, "showFunctions"), d.show_functions),
		show_constructors = boolean(get(f, "showConstructors"), d.show_constructors),
		show_deprecated = boolean(get(f, "showDeprecated"), d.show_deprecated),
		match_on_word_start_only = boolean(get(f, "matchOnWordStartOnly"), d.match_on_word_start_only),
		show_fields = boolean(get(f, "showFields"), d.show_fields),
		show_variables = boolean(get(f, "showVariables"), d.show_variables),
		show_classes = boolean(get(f, "showClasses"), d.show_classes),
		show_structs = boolean(get(f, "showStructs"), d.show_structs),
		show_interfaces = boolean(get(f, "showInterfaces"), d.show_interfaces),
		show_modules = boolean(get(f, "showModules"), d.show_modules),
		show_properties = boolean(get(f, "showProperties"), d.show_properties),
		show_events = boolean(get(f, "showEvents"), d.show_events),
		show_operators = boolean(get(f, "showOperators"), d.show_operators),
		show_units = boolean(get(f, "showUnits"), d.show_units),
		show_values = boolean(get(f, "showValues"), d.show_values),
		show_constants = boolean(get(f, "showConstants"), d.show_constants),
		show_enums = boolean(get(f, "showEnums"), d.show_enums),
		show_enum_members = boolean(get(f, "showEnumMembers"), d.show_enum_members),
		show_keywords = boolean(get(f, "showKeywords"), d.show_keywords),
		show_words = boolean(get(f, "showWords"), d.show_words),
		show_colors = boolean(get(f, "showColors"), d.show_colors),
		show_files = boolean(get(f, "showFiles"), d.show_files),
		show_references = boolean(get(f, "showReferences"), d.show_references),
		show_folders = boolean(get(f, "showFolders"), d.show_folders),
		show_type_parameters = boolean(get(f, "showTypeParameters"), d.show_type_parameters),
		show_snippets = boolean(get(f, "showSnippets"), d.show_snippets),
		show_users = boolean(get(f, "showUsers"), d.show_users),
		show_issues = boolean(get(f, "showIssues"), d.show_issues),
	}
}

@(private = "file")
validate_smart_select :: proc(input: base.Js_Value) -> Smart_Select_Options {
	d := EDITOR_OPTION_DEFAULTS.smart_select
	f, ok := fields_of(input)
	if !ok do return d
	return {
		select_leading_and_trailing_whitespace = boolean(get(f, "selectLeadingAndTrailingWhitespace"), d.select_leading_and_trailing_whitespace),
		select_subwords = boolean(get(f, "selectSubwords"), d.select_subwords),
	}
}

@(private = "file")
validate_word_segmenter_locales :: proc(input: base.Js_Value, allocator: runtime.Allocator) -> []string {
	locales := make([dynamic]string, allocator)
	#partial switch x in input {
	case string:
		if base.intl_segmenter_supports_locale(x) do append(&locales, strings.clone(x, allocator))
	case ^base.Js_Array:
		for item in x.items do if s, ok := item.(string); ok && base.intl_segmenter_supports_locale(s) {
			append(&locales, strings.clone(s, allocator))
		}
	case:
		return EDITOR_OPTION_DEFAULTS.word_segmenter_locales
	}
	return locales[:]
}

@(private = "file")
validate_wrapping_indent :: proc(input: base.Js_Value) -> Wrapping_Indent {
	return string_enum(input, Wrapping_Indent.Same)
}

@(private = "file")
validate_drop_into_editor :: proc(input: base.Js_Value) -> Editor_Drop_Into_Editor_Options {
	d := EDITOR_OPTION_DEFAULTS.drop_into_editor
	f, ok := fields_of(input)
	if !ok do return d
	return {boolean(get(f, "enabled"), d.enabled), string_enum(get(f, "showDropSelector"), d.show_drop_selector)}
}

@(private = "file")
validate_paste_as :: proc(input: base.Js_Value) -> Editor_Paste_As_Options {
	d := EDITOR_OPTION_DEFAULTS.paste_as
	f, ok := fields_of(input)
	if !ok do return d
	return {boolean(get(f, "enabled"), d.enabled), string_enum(get(f, "showPasteSelector"), d.show_paste_selector)}
}

filter_validation_decorations :: proc(options: ^Computed_Editor_Options) -> bool {
	if options.render_validation_decorations == .Editable do return options.read_only
	return options.render_validation_decorations != .On
}

filter_font_decorations :: proc(options: ^Computed_Editor_Options) -> bool {
	return !options.effective_allow_variable_fonts
}

// ---- computation

Input_Mode_Kind :: enum u8 {Insert, Overtype}

// IEnvironmentalOptions
Environmental_Options :: struct {
	memory:                             ^Compute_Options_Memory,
	outer_width:                        f64,
	outer_height:                       f64,
	font_info:                          Font_Info,
	extra_editor_class_name:            string,
	is_dominated_by_long_lines:         bool,
	view_line_count:                    int,
	line_numbers_digit_count:           int,
	empty_selection_clipboard:          bool,
	pixel_ratio:                        f64,
	tab_focus_mode:                     bool,
	input_mode:                         Input_Mode_Kind,
	accessibility_support:              platform.Accessibility_Support,
	glyph_margin_decoration_lane_count: int,
	edit_context_supported:             bool,
}

// The zero value is a fresh memory.
Compute_Options_Memory :: struct {
	stable_minimap_layout_input:  Maybe(Minimap_Layout_Input),
	stable_fit_max_minimap_scale: int,
	stable_fit_remaining_width:   int,
}

// Computes the final values in the order of Editor_Option. The result shares all data of `validated` and `env`; only the
// class name comes from `allocator`.
editor_options_compute :: proc(validated: ^Computed_Editor_Options, env: ^Environmental_Options, allocator := context.allocator) -> Computed_Editor_Options {
	o := validated^
	if o.accessibility_support == .Unknown do o.accessibility_support = env.accessibility_support // read from the environment
	o.empty_selection_clipboard = o.empty_selection_clipboard && env.empty_selection_clipboard
	o.font_info = env.font_info
	// These respect the editor zoom level or depend on each other, so the font info has the final values.
	o.font_size = env.font_info.font_size
	o.font_variations = env.font_info.font_variation_settings
	if o.line_decorations_width < 0 {
		// negative numbers signal a multiple
		px := -o.line_decorations_width * env.font_info.typical_halfwidth_character_width
		o.line_decorations_width = f64(clamped_int(px, int(EDITOR_OPTION_DEFAULTS.line_decorations_width), 0, 1000))
	}
	o.line_height = f64(env.font_info.line_height)
	if o.accessibility_support == .Enabled {
		// With a screen reader, the wrapping points of the editor must match those of the text area.
		o.wrapping_indent = .None
		o.wrapping_strategy = .Advanced
	}
	o.effective_cursor_style = o.overtype_cursor_style if env.input_mode == .Overtype else o.cursor_style
	o.editor_class_name = editor_class_name(&o, env, allocator)
	o.pixel_ratio = env.pixel_ratio
	o.tab_focus_mode = env.tab_focus_mode
	o.layout_info = editor_layout_info_computer_compute_layout(&o, {
		memory = env.memory,
		outer_width = env.outer_width,
		outer_height = env.outer_height,
		is_dominated_by_long_lines = env.is_dominated_by_long_lines,
		line_height = f64(env.font_info.line_height),
		view_line_count = env.view_line_count,
		line_numbers_digit_count = env.line_numbers_digit_count,
		typical_halfwidth_character_width = env.font_info.typical_halfwidth_character_width,
		max_digit_width = env.font_info.max_digit_width,
		pixel_ratio = env.pixel_ratio,
		glyph_margin_decoration_lane_count = env.glyph_margin_decoration_lane_count,
	})
	o.wrapping_info = {
		is_dominated_by_long_lines = env.is_dominated_by_long_lines,
		is_word_wrap_minified = o.layout_info.is_word_wrap_minified,
		is_viewport_wrapping = o.layout_info.is_viewport_wrapping,
		wrapping_column = o.layout_info.wrapping_column,
	}
	o.effective_edit_context = env.edit_context_supported && o.edit_context
	o.effective_allow_variable_fonts = o.allow_variable_fonts_in_accessibility_mode if env.accessibility_support == .Enabled else o.allow_variable_fonts
	o.effective_fullwidth_character_width = .Two_Cells if o.fullwidth_character_width == .Two_Cells && env.font_info.is_monospace else .Font
	return o
}

@(private = "file")
editor_class_name :: proc(o: ^Computed_Editor_Options, env: ^Environmental_Options, allocator: runtime.Allocator) -> string {
	names := make([dynamic]string, context.temp_allocator)
	append(&names, "monaco-editor")
	if o.extra_editor_class_name != "" do append(&names, o.extra_editor_class_name)
	if env.extra_editor_class_name != "" do append(&names, env.extra_editor_class_name)
	if o.mouse_style == .Default do append(&names, "mouse-default")
	else if o.mouse_style == .Copy do append(&names, "mouse-copy")
	if o.show_unused do append(&names, "showUnused")
	if o.show_deprecated do append(&names, "showDeprecated")
	return strings.join(names[:], " ", allocator)
}

Editor_Layout_Info_Computer_Env :: struct {
	memory:                             ^Compute_Options_Memory,
	outer_width:                        f64,
	outer_height:                       f64,
	is_dominated_by_long_lines:         bool,
	line_height:                        f64,
	view_line_count:                    int,
	line_numbers_digit_count:           int,
	typical_halfwidth_character_width:  f64,
	max_digit_width:                    f64,
	pixel_ratio:                        f64,
	glyph_margin_decoration_lane_count: int,
}

Minimap_Layout_Input :: struct {
	outer_width:                       int,
	outer_height:                      int,
	line_height:                       int,
	typical_halfwidth_character_width: f64,
	pixel_ratio:                       f64,
	scroll_beyond_last_line:           bool,
	padding_top:                       int,
	padding_bottom:                    int,
	minimap:                           Editor_Minimap_Options,
	vertical_scrollbar_width:          int,
	view_line_count:                   int,
	remaining_width:                   int,
	is_viewport_wrapping:              bool,
}

Contained_Minimap_Line_Count :: struct {
	typical_viewport_line_count:  f64,
	extra_lines_before_first_line: int,
	extra_lines_beyond_last_line: f64,
	desired_ratio:                f64,
	minimap_line_count:           f64,
}

editor_layout_info_computer_compute_contained_minimap_line_count :: proc(
	view_line_count: int,
	scroll_beyond_last_line: bool,
	padding_top, padding_bottom: int,
	height: int,
	line_height: int,
	pixel_ratio: f64,
) -> Contained_Minimap_Line_Count {
	typical := f64(height) / f64(line_height)
	before := math.floor(f64(padding_top) / f64(line_height))
	beyond := math.floor(f64(padding_bottom) / f64(line_height))
	if scroll_beyond_last_line do beyond = max(beyond, typical - 1)
	desired := (before + f64(view_line_count) + beyond) / (pixel_ratio * f64(height))
	return {typical, whole(before), beyond, desired, math.floor(f64(view_line_count) / desired)}
}

// A JS number that is an integer, unless the font has no size yet: then upstream carries NaN or Infinity on.
@(private = "file")
whole :: proc(v: f64) -> int {
	if math.is_nan(v) do return 0
	return int(clamp(v, -(1 << 53), 1 << 53))
}

// The configured scale is doubled on high DPI screens. Between a pixel ratio of 1 and 2 it grows with the ratio. The
// tolerance keeps a ratio slightly below a whole step at that step, instead of shrinking the minimap abruptly.
@(private = "file")
compute_minimap_scale :: proc(configured_scale: int, pixel_ratio: f64) -> int {
	if pixel_ratio >= 2 do return configured_scale * 2
	return max(configured_scale, whole(math.floor(f64(configured_scale) * pixel_ratio + 0.125)))
}

@(private = "file")
could_use_memory :: proc(input: ^Minimap_Layout_Input, memory: ^Compute_Options_Memory) -> bool {
	stable, ok := memory.stable_minimap_layout_input.?
	// The outer width, view line count and remaining width may differ. INTENTIONAL
	return(
		ok &&
		input.outer_height == stable.outer_height &&
		input.line_height == stable.line_height &&
		input.typical_halfwidth_character_width == stable.typical_halfwidth_character_width &&
		input.pixel_ratio == stable.pixel_ratio &&
		input.scroll_beyond_last_line == stable.scroll_beyond_last_line &&
		input.padding_top == stable.padding_top &&
		input.padding_bottom == stable.padding_bottom &&
		input.minimap.enabled == stable.minimap.enabled &&
		input.minimap.side == stable.minimap.side &&
		input.minimap.size == stable.minimap.size &&
		input.minimap.show_slider == stable.minimap.show_slider &&
		input.minimap.render_characters == stable.minimap.render_characters &&
		input.minimap.max_column == stable.minimap.max_column &&
		input.minimap.scale == stable.minimap.scale &&
		input.vertical_scrollbar_width == stable.vertical_scrollbar_width &&
		input.is_viewport_wrapping == stable.is_viewport_wrapping \
	)
}

@(private = "file")
compute_minimap_layout :: proc(input: ^Minimap_Layout_Input, memory: ^Compute_Options_Memory) -> Editor_Minimap_Layout_Info {
	pixel_ratio := input.pixel_ratio
	inner_height := math.floor(pixel_ratio * f64(input.outer_height))
	if !input.minimap.enabled do return {
		minimap_scale = 1,
		minimap_line_height = 1,
		minimap_canvas_inner_height = whole(inner_height),
		minimap_canvas_outer_height = f64(input.outer_height),
	}

	// The memory can be used if only the view line count and the remaining width have changed.
	from_memory := could_use_memory(input, memory)
	scale := compute_minimap_scale(input.minimap.scale, pixel_ratio)
	view_line_count := f64(input.view_line_count)
	base_char_height := 2 if input.minimap.render_characters else 3
	outer_height := inner_height / pixel_ratio
	height_is_editor_height := false
	is_sampling := false
	minimap_line_height := f64(base_char_height * scale)
	char_width := f64(scale) / pixel_ratio
	width_multiplier: f64 = 1

	if input.minimap.size == .Fill || input.minimap.size == .Fit {
		c := editor_layout_info_computer_compute_contained_minimap_line_count(
			input.view_line_count,
			input.scroll_beyond_last_line,
			input.padding_top,
			input.padding_bottom,
			input.outer_height,
			input.line_height,
			pixel_ratio,
		)
		all_lines := f64(c.extra_lines_before_first_line) + view_line_count + c.extra_lines_beyond_last_line
		// The ratio is intentionally not part of the layout, to avoid the layout changing all the time when sampling.
		ratio := view_line_count / c.minimap_line_count
		if ratio > 1 {
			height_is_editor_height = true
			is_sampling = true
			scale = 1
			minimap_line_height = 1
			char_width = f64(scale) / pixel_ratio
		} else {
			// With `fit` or `fill` and viewport wrapping there is a loop: the view line count impacts the minimap layout,
			// which impacts the viewport width, which impacts the view line count. To break it, once we go to a smaller
			// minimap scale, we try to stick with it.
			stick := input.is_viewport_wrapping && from_memory && input.remaining_width <= memory.stable_fit_remaining_width
			fit_becomes_fill := false
			max_scale := scale + 1
			if input.minimap.size == .Fit {
				if stick {
					fit_becomes_fill = true
					max_scale = memory.stable_fit_max_minimap_scale
				} else {
					fit_becomes_fill = math.ceil(all_lines * minimap_line_height) > inner_height
				}
			}
			if input.minimap.size == .Fill || fit_becomes_fill {
				height_is_editor_height = true
				configured_scale := scale
				minimap_line_height = min(f64(input.line_height) * pixel_ratio, max(1, math.floor(1 / c.desired_ratio)))
				if stick do max_scale = memory.stable_fit_max_minimap_scale
				scale = min(max_scale, max(1, whole(math.floor(minimap_line_height / f64(base_char_height)))))
				if scale > configured_scale do width_multiplier = min(2, f64(scale) / f64(configured_scale))
				char_width = f64(scale) / pixel_ratio / width_multiplier
				inner_height = math.ceil(max(c.typical_viewport_line_count, all_lines) * minimap_line_height)
				if input.is_viewport_wrapping {
					// remember for next time
					memory.stable_minimap_layout_input = input^
					memory.stable_fit_remaining_width = input.remaining_width
					memory.stable_fit_max_minimap_scale = scale
				} else {
					memory.stable_minimap_layout_input = nil
					memory.stable_fit_remaining_width = 0
				}
			}
		}
	}

	// Given (leaving 2px for the cursor to have space after the last character):
	//   viewportColumn = (contentWidth - verticalScrollbarWidth - 2) / typicalHalfwidthCharacterWidth
	//   minimapWidth = viewportColumn * minimapCharWidth
	//   contentWidth = remainingWidth - minimapWidth
	// it follows that
	//   minimapWidth = ((remainingWidth - verticalScrollbarWidth - 2) * minimapCharWidth) / (typicalHalfwidthCharacterWidth + minimapCharWidth)
	max_width := math.floor(f64(input.minimap.max_column) * char_width)
	space := f64(input.remaining_width - input.vertical_scrollbar_width - 2)
	width := min(max_width, max(0, math.floor(space * char_width / (input.typical_halfwidth_character_width + char_width))) + MINIMAP_GUTTER_WIDTH)
	inner_width := math.floor(pixel_ratio * width)
	outer_canvas_width := inner_width / pixel_ratio
	inner_width = math.floor(inner_width * width_multiplier)
	w := whole(width)
	return {
		render_minimap = .Text if input.minimap.render_characters else .Blocks,
		minimap_left = 0 if input.minimap.side == .Left else input.outer_width - w - input.vertical_scrollbar_width,
		minimap_width = w,
		minimap_height_is_editor_height = height_is_editor_height,
		minimap_is_sampling = is_sampling,
		minimap_scale = scale,
		minimap_line_height = minimap_line_height,
		minimap_canvas_inner_width = whole(inner_width),
		minimap_canvas_inner_height = whole(inner_height),
		minimap_canvas_outer_width = outer_canvas_width,
		minimap_canvas_outer_height = outer_height,
	}
}

editor_layout_info_computer_compute_layout :: proc(options: ^Computed_Editor_Options, env: Editor_Layout_Info_Computer_Env) -> Editor_Layout_Info {
	outer_width := whole(env.outer_width)
	outer_height := whole(env.outer_height)
	line_height := whole(env.line_height)

	override := options.word_wrap_override2
	if override == .Inherit do override = options.word_wrap_override1
	word_wrap := options.word_wrap
	if override != .Inherit do word_wrap = .On if override == .On else .Off

	scrollbar := options.scrollbar
	decorations_width := whole(options.line_decorations_width)
	if options.folding && options.show_folding_controls != .Never do decorations_width += 16

	line_numbers_width := 0
	if options.line_numbers.render_type != .Off {
		digits := max(env.line_numbers_digit_count, options.line_numbers_min_chars)
		line_numbers_width = whole(math.floor(f64(digits) * env.max_digit_width + 0.5))
	}
	glyph_margin_width := line_height * env.glyph_margin_decoration_lane_count if options.glyph_margin else 0

	glyph_margin_left := 0
	line_numbers_left := glyph_margin_left + glyph_margin_width
	decorations_left := line_numbers_left + line_numbers_width
	content_left := decorations_left + decorations_width
	remaining_width := outer_width - glyph_margin_width - line_numbers_width - decorations_width

	is_word_wrap_minified := false
	is_viewport_wrapping := false
	wrapping_column := -1
	if options.accessibility_support == .Enabled && override == .Inherit && env.is_dominated_by_long_lines {
		// Force viewport width wrapping if the model is dominated by long lines.
		is_word_wrap_minified = true
		is_viewport_wrapping = true
	} else if word_wrap == .On || word_wrap == .Bounded {
		is_viewport_wrapping = true
	} else if word_wrap == .Word_Wrap_Column {
		wrapping_column = options.word_wrap_column
	}

	scratch: Compute_Options_Memory
	minimap_input := Minimap_Layout_Input {
		outer_width                       = outer_width,
		outer_height                      = outer_height,
		line_height                       = line_height,
		typical_halfwidth_character_width = env.typical_halfwidth_character_width,
		pixel_ratio                       = env.pixel_ratio,
		scroll_beyond_last_line           = options.scroll_beyond_last_line,
		padding_top                       = options.padding.top,
		padding_bottom                    = options.padding.bottom,
		minimap                           = options.minimap,
		vertical_scrollbar_width          = scrollbar.vertical_scrollbar_size,
		view_line_count                   = env.view_line_count,
		remaining_width                   = remaining_width,
		is_viewport_wrapping              = is_viewport_wrapping,
	}
	minimap_input.minimap.mark_section_header_regex = "" // not compared; the memory outlives the options
	minimap := compute_minimap_layout(&minimap_input, env.memory if env.memory != nil else &scratch)

	if minimap.render_minimap != .None && minimap.minimap_left == 0 {
		// the minimap is rendered to the left, so move everything to the right
		glyph_margin_left += minimap.minimap_width
		line_numbers_left += minimap.minimap_width
		decorations_left += minimap.minimap_width
		content_left += minimap.minimap_width
	}
	content_width := remaining_width - minimap.minimap_width

	// (leaving 2px for the cursor to have space after the last character)
	columns := f64(content_width - scrollbar.vertical_scrollbar_size - 2) / env.typical_halfwidth_character_width
	viewport_column := max(1, whole(math.floor(columns)))
	arrow_size := scrollbar.arrow_size if scrollbar.vertical_has_arrows else 0

	if is_viewport_wrapping {
		// Leave the rightmost column for the word wrap indicator, so that it does not overlap the wrapped text or end up
		// underneath the vertical scrollbar.
		wrapping_column = max(1, viewport_column - (1 if options.word_wrap_indicator else 0))
		if word_wrap == .Bounded do wrapping_column = min(wrapping_column, options.word_wrap_column)
	}

	return {
		width = outer_width,
		height = outer_height,
		glyph_margin_left = glyph_margin_left,
		glyph_margin_width = glyph_margin_width,
		glyph_margin_decoration_lane_count = env.glyph_margin_decoration_lane_count,
		line_numbers_left = line_numbers_left,
		line_numbers_width = line_numbers_width,
		decorations_left = decorations_left,
		decorations_width = decorations_width,
		content_left = content_left,
		content_width = content_width,
		minimap = minimap,
		viewport_column = viewport_column,
		is_word_wrap_minified = is_word_wrap_minified,
		is_viewport_wrapping = is_viewport_wrapping,
		wrapping_column = wrapping_column,
		vertical_scrollbar_width = scrollbar.vertical_scrollbar_size,
		horizontal_scrollbar_height = scrollbar.horizontal_scrollbar_size,
		overview_ruler = {top = arrow_size, width = scrollbar.vertical_scrollbar_size, height = outer_height - 2 * arrow_size, right = 0},
	}
}
