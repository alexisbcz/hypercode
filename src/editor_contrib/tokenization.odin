// Ported from vscode/src/vs/editor/contrib/tokenization/browser/tokenization.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

register_tokenization :: proc() {
	eb.register_editor_action({
		id    = "editor.action.forceRetokenize",
		label = "Developer: Force Retokenize",
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		model := eb.code_editor_get_model(editor)
		if model == nil do return nil
		ec.tokenization_text_model_part_reset_tokenization(model.tokenization)
		sw := base.stop_watch_create()
		ec.tokenization_text_model_part_force_tokenization(model.tokenization, ec.text_model_get_line_count(model))
		base.stop_watch_stop(&sw)
		fmt.eprintfln("tokenization took %v", base.stop_watch_elapsed(sw))
		return nil
	})
}
