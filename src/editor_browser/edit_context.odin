// Ported from vscode/src/vs/editor/browser/controller/editContext/editContext.ts (MIT)
package editor_browser

import "hc:base"
import "hc:dom"
import ec "hc:editor_common"

// `AbstractEditContext`: the part that has the keyboard focus and turns input into edits. The implementation embeds it, fills in the
// callbacks (all required, all get `data`) and is created by
//
//	edit_context_create :: proc(owner_id: string, ctx: ^ec.View_Context, overflow_guard: ^dom.Element, view_controller: ^View_Controller, visible_range_provider: Visible_Range_Provider) -> ^Edit_Context
//
// which looks at the options effective_edit_context and accessibility_support. The view creates a new one when one of them changes, and
// destroys it with view_part_destroy; then edit_context_dispose_emitters must have been called by `destroy`.
Edit_Context :: struct {
	using part:                   View_Part,
	dom_node:                     ^dom.Element,
	focus:                        proc(data: rawptr),
	is_focused:                   proc(data: rawptr) -> bool,
	refresh_focus_state:          proc(data: rawptr),
	set_aria_options:             proc(data: rawptr, options: Editor_Aria_Options),
	get_last_render_data:         proc(data: rawptr) -> Maybe(ec.Position),
	write_screen_reader_content:  proc(data: rawptr, reason: string),
	// Before the default handling of the clipboard.
	on_will_copy:                 base.Emitter(^Clipboard_Copy_Event),
	on_will_cut:                  base.Emitter(^Clipboard_Copy_Event),
	on_will_paste:                base.Emitter(^Clipboard_Paste_Event),
}

edit_context_dispose_emitters :: proc(e: ^Edit_Context) {
	base.emitter_destroy(&e.on_will_copy)
	base.emitter_destroy(&e.on_will_cut)
	base.emitter_destroy(&e.on_will_paste)
}
