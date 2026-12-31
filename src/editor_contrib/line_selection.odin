// Ported from vscode/src/vs/editor/contrib/lineSelection/browser/lineSelection.ts (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

register_line_selection :: proc() {
	eb.register_editor_action({
		id      = "expandLineSelection",
		label   = "Expand Line Selection",
		kb_opts = {{
			weight  = int(platform.Keybinding_Weight.Editor_Core),
			kb_expr = editing_text_input_focus(),
			primary = editing_key({.Ctrl_Cmd}, .Key_L),
		}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
		view_model := eb.code_editor_get_view_model(editor)
		if view_model == nil do return nil
		source := editing_args_string(args, "source")
		ec.text_model_push_stack_element(view_model.model)
		states := ec.view_model_get_cursor_states(view_model, context.temp_allocator)
		ec.view_model_set_cursor_states(view_model, source, .Explicit, ec.cursor_move_commands_expand_line_selection(view_model, states, context.temp_allocator))
		ec.view_model_reveal_all_cursors(view_model, source, true)
		return nil
	})
}
