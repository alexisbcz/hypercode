// Ported from vscode/src/vs/editor/common/config/editorConfiguration.ts (MIT)
package editor_common

import "hc:base"

// `IEditorConfiguration`: the options of one editor and what they are computed from. The editor widget implements it: it embeds
// this struct, points `data` to itself and fills in the procedures.
Editor_Configuration :: struct {
	is_simple_widget:                      bool, // not a real code editor
	context_menu_id:                       string,
	options:                               ^Computed_Editor_Options, // replaced when options change; do not keep it
	on_did_change_fast:                    base.Emitter(Configuration_Changed_Event), // before the view reacts
	on_did_change:                         base.Emitter(Configuration_Changed_Event),

	data:                                  rawptr,
	// The options as they were given to the editor, merged with all updates.
	get_raw_options:                       proc(data: rawptr) -> ^Editor_Options,
	// Overwrites only what `new_options` has. Copies the values.
	update_options:                        proc(data: rawptr, new_options: ^Editor_Options),
	// Computes the options again for a new size of the container; nil measures it.
	observe_container:                     proc(data: rawptr, dimension: Maybe(Dimension)),
	set_is_dominated_by_long_lines:        proc(data: rawptr, is_dominated_by_long_lines: bool),
	set_model_line_count:                  proc(data: rawptr, model_line_count: int),
	set_view_line_count:                   proc(data: rawptr, view_line_count: int),
	set_reserved_height:                   proc(data: rawptr, reserved_height: int), // space above the text
	set_glyph_margin_decoration_lane_count: proc(data: rawptr, decoration_lane_count: int),
}
