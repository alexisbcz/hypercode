// Ported from vscode/src/vs/editor/common/config/diffEditor.ts and editorOptions.ts (MIT)
package editor_common

Diff_Word_Wrap :: enum u8 {
	Off,
	On,
	Inherit, // the setting `editor.wordWrap`
}

// `ValidDiffEditorBaseOptions`. There is one diff algorithm (package `patches`), so there is no option for it or for moved code.
Diff_Editor_Options :: struct {
	enable_split_view_resizing:             bool,
	split_view_default_ratio:               f64,
	render_side_by_side:                    bool,
	render_margin_revert_icon:              bool,
	render_gutter_menu:                     bool,
	max_computation_time:                   int, // ms; 0 = no limit
	max_file_size:                          int, // MB; 0 = no limit
	ignore_trim_whitespace:                 bool,
	render_indicators:                      bool, // + and -
	original_editable:                      bool,
	diff_code_lens:                         bool,
	render_overview_ruler:                  bool,
	diff_word_wrap:                         Diff_Word_Wrap,
	accessibility_verbose:                  bool,
	show_empty_decorations:                 bool, // experimental.showEmptyDecorations
	use_true_inline_view:                   bool, // experimental.useTrueInlineView
	hide_unchanged_regions:                 Hide_Unchanged_Regions_Options,
	is_in_embedded_editor:                  bool,
	only_show_accessible_diff_viewer:       bool,
	render_side_by_side_inline_breakpoint:  int, // narrower than this: the inline view
	use_inline_view_when_space_is_limited:  bool,
	compact_mode:                           bool,
	hide_original_line_numbers:             bool,
}

Hide_Unchanged_Regions_Options :: struct {
	enabled:            bool,
	context_line_count: int,
	minimum_line_count: int,
	reveal_line_count:  int,
}

DIFF_EDITOR_DEFAULT_OPTIONS :: Diff_Editor_Options {
	enable_split_view_resizing            = true,
	split_view_default_ratio              = 0.5,
	render_side_by_side                   = true,
	render_margin_revert_icon             = true,
	render_gutter_menu                    = true,
	max_computation_time                  = 5000,
	max_file_size                         = 50,
	ignore_trim_whitespace                = true,
	render_indicators                     = true,
	render_overview_ruler                 = true,
	diff_word_wrap                        = .Inherit,
	show_empty_decorations                = true,
	hide_unchanged_regions                = {enabled = false, context_line_count = 3, minimum_line_count = 3, reveal_line_count = 20},
	render_side_by_side_inline_breakpoint = 900,
	use_inline_view_when_space_is_limited = true,
}
