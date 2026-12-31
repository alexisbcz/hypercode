// Ported from vscode/src/vs/editor/contrib/readOnlyMessage/browser/contribution.ts (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"

READ_ONLY_MESSAGE_CONTROLLER_ID :: "editor.contrib.readOnlyMessageController"

@(private = "file")
Read_Only_Message_Controller :: struct {
	editor:       ^eb.Code_Editor,
	subscription: base.Disposable,
}

register_read_only_message :: proc() {
	eb.register_editor_contribution(READ_ONLY_MESSAGE_CONTROLLER_ID, proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
		c := p2_new(Read_Only_Message_Controller)
		c.editor = editor
		c.subscription = base.subscribe(&editor.on_did_attempt_read_only_edit, c, proc(data: rawptr, _: struct{}) {
			self := cast(^Read_Only_Message_Controller)data
			messages := message_controller_get(self.editor)
			position, has_model := eb.code_editor_get_position(self.editor).?
			if messages == nil || !has_model do return
			message := base.Markdown_String{value = "Cannot edit in read-only editor"}
			if custom := eb.code_editor_get_options(self.editor).read_only_message; custom != nil do message = custom^
			else if self.editor.is_simple_widget do message.value = "Cannot edit in read-only input"
			message_controller_show_message(messages, message, position)
		})
		return {data = c, dispose = proc(data: rawptr) {
			self := cast(^Read_Only_Message_Controller)data
			base.dispose(&self.subscription)
			p2_free_later(self)
		}}
	}, .Before_First_Interaction)
}
