// Ported from vscode/src/vs/editor/contrib/longLinesHelper/browser/longLinesHelper.ts (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"

LONG_LINES_HELPER_ID :: "editor.contrib.longLinesHelper"

@(private = "file")
Long_Lines_Helper :: struct {
	editor:        ^eb.Code_Editor,
	on_mouse_down: base.Disposable,
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	h := new(Long_Lines_Helper, editing_heap())
	h.editor = editor
	h.on_mouse_down = base.subscribe(&editor.on_mouse_down, h, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		h := cast(^Long_Lines_Helper)data
		limit := eb.code_editor_get_options(h.editor).stop_rendering_line_after
		position, ok := e.target.position.?
		if limit < 0 || e.target.type != .Content_Text || !ok || position.column < limit do return
		options: ec.Editor_Options
		options.values[.Stop_Rendering_Line_After] = -1
		eb.code_editor_update_options(h.editor, &options)
	})
	return {data = h, dispose = proc(data: rawptr) {
		h := cast(^Long_Lines_Helper)data
		base.dispose(&h.on_mouse_down)
		free(h, editing_heap())
	}}
}

register_long_lines_helper :: proc() {
	eb.register_editor_contribution(LONG_LINES_HELPER_ID, create, .Before_First_Interaction)
}
