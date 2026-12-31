// Ported from vscode/src/vs/editor/contrib/clipboard/browser/clipboard.ts (MIT)
//
// The document runs the clipboard commands itself, and the editor writes text, HTML and metadata while it handles the copy event. So
// the workarounds of upstream for execCommand in browsers and Electron have no counterpart.
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
CONTEXT_MENU_GROUP :: "9_cutcopypaste"

@(private = "file")
focused_editor :: proc(services: ^platform.Services) -> ^eb.Code_Editor {
	s := platform.services_get(services, eb.Code_Editor_Service)
	if s == nil do return nil
	// Only if editor text focus (i.e. not if editor has widget focus).
	editor := eb.code_editor_service_get_focused_code_editor(s)
	return editor if editor != nil && eb.code_editor_has_text_focus(editor) && editing_has_model(editor) else nil
}

@(private = "file")
is_copying_nothing :: proc(editor: ^eb.Code_Editor) -> bool {
	selection, ok := eb.code_editor_get_selection(editor).?
	return ok && ec.range_is_empty(selection.range) && !eb.code_editor_get_options(editor).empty_selection_clipboard
}

// `data` is not nil for a cut.
@(private = "file")
copy_or_cut_in_editor :: proc(data: rawptr, services: ^platform.Services, _: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{})) {
	editor := focused_editor(services)
	if editor == nil do return
	// Do not execute if there is no selection and empty selection clipboard is off
	if !is_copying_nothing(editor) do dom.exec_command(editor.dom_element.doc, .Cut if data != nil else .Copy)
	return true, nil
}

@(private = "file")
copy_or_cut_elsewhere :: proc(data: rawptr, _: ^platform.Services, _: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{})) {
	if doc := ui.get_active_document(); doc != nil do dom.exec_command(doc, .Cut if data != nil else .Copy)
	return true, nil
}

@(private = "file")
paste_in_editor :: proc(_: rawptr, services: ^platform.Services, _: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{})) {
	editor := focused_editor(services)
	if editor == nil do return
	dom.exec_command(editor.dom_element.doc, .Paste)
	return true, copy_paste_controller_finished_paste(editor)
}

@(private = "file")
paste_elsewhere :: proc(_: rawptr, _: ^platform.Services, _: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{})) {
	doc := ui.get_active_document()
	return doc != nil && dom.exec_command(doc, .Paste), nil
}

register_clipboard :: proc() {
	is_writable := ec.editor_context_writable()
	menus_for :: proc(title, mnemonic_title: string, menubar_order, context_order: f64, when_: ^platform.Context_Key_Expression) -> [4]eb.Command_Menu_Options {
		return {
			{menu_id = platform.MENU_MENUBAR_EDIT_MENU, group = "2_ccp", title = title, mnemonic_title = mnemonic_title, order = menubar_order},
			{menu_id = platform.MENU_EDITOR_CONTEXT, group = CONTEXT_MENU_GROUP, title = title, when_ = when_, order = context_order},
			{menu_id = platform.MENU_COMMAND_PALETTE, title = title, order = 1},
			{menu_id = platform.MENU_SIMPLE_EDITOR_CONTEXT, group = CONTEXT_MENU_GROUP, title = title, when_ = when_, order = context_order},
		}
	}

	cut_menus := menus_for("Cut", "Cu&&t", 1, 1, is_writable)
	cut_key := editing_key({.Ctrl_Cmd}, .Key_X)
	cut := eb.register_multi_command({
		id        = "editor.action.clipboardCutAction",
		kb_opts   = {{
			primary = cut_key,
			win     = platform.Platform_Keys{primary = cut_key, secondary = {editing_key({.Shift}, .Delete)}},
			weight  = EDITING_WEIGHT,
		}},
		menu_opts = cut_menus[:],
	})
	eb.multi_command_add_implementation(cut, 10000, "code-editor", rawptr(uintptr(1)), copy_or_cut_in_editor)
	eb.multi_command_add_implementation(cut, 0, "generic-dom", rawptr(uintptr(1)), copy_or_cut_elsewhere)

	copy_menus := menus_for("Copy", "&&Copy", 2, 2, nil)
	copy_key := editing_key({.Ctrl_Cmd}, .Key_C)
	copy := eb.register_multi_command({
		id        = "editor.action.clipboardCopyAction",
		kb_opts   = {{
			primary = copy_key,
			win     = platform.Platform_Keys{primary = copy_key, secondary = {editing_key({.Ctrl_Cmd}, .Insert)}},
			weight  = EDITING_WEIGHT,
		}},
		menu_opts = copy_menus[:],
	})
	eb.multi_command_add_implementation(copy, 10000, "code-editor", nil, copy_or_cut_in_editor)
	eb.multi_command_add_implementation(copy, 0, "generic-dom", nil, copy_or_cut_elsewhere)

	copy_as := platform.Command_Action_Title{text = {value = "Copy As"}}
	share := platform.Command_Action_Title{text = {value = "Share"}}
	platform.menu_registry_append_submenu_item(platform.MENU_MENUBAR_EDIT_MENU, {submenu = platform.MENU_MENUBAR_COPY, title = copy_as, group = "2_ccp", order = 3})
	platform.menu_registry_append_submenu_item(platform.MENU_EDITOR_CONTEXT, {submenu = platform.MENU_EDITOR_CONTEXT_COPY, title = copy_as, group = CONTEXT_MENU_GROUP, order = 3})
	platform.menu_registry_append_submenu_item(platform.MENU_EDITOR_CONTEXT, {
		submenu = platform.MENU_EDITOR_CONTEXT_SHARE,
		title   = share,
		group   = "11_share",
		order   = -1,
		when_   = platform.context_key_expr_and(platform.context_key_expr_not_equals("resourceScheme", "output"), editing_editor_text_focus()),
	})
	platform.menu_registry_append_submenu_item(platform.MENU_EXPLORER_CONTEXT, {submenu = platform.MENU_EXPLORER_CONTEXT_SHARE, title = share, group = "11_share", order = -1})

	paste_menus := menus_for("Paste", "&&Paste", 4, 4, is_writable)
	paste_key := editing_key({.Ctrl_Cmd}, .Key_V)
	paste_keys := platform.Platform_Keys{primary = paste_key, secondary = {editing_key({.Shift}, .Insert)}}
	paste := eb.register_multi_command({
		id        = "editor.action.clipboardPasteAction",
		kb_opts   = {{primary = paste_key, win = paste_keys, linux = paste_keys, weight = EDITING_WEIGHT}},
		menu_opts = paste_menus[:],
	})
	eb.multi_command_add_implementation(paste, 10000, "code-editor", nil, paste_in_editor)
	eb.multi_command_add_implementation(paste, 0, "generic-dom", nil, paste_elsewhere)

	eb.register_editor_action({
		id    = "editor.action.clipboardCopyWithSyntaxHighlightingAction",
		label = "Copy with Syntax Highlighting",
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if !editing_has_model(editor) || is_copying_nothing(editor) do return nil
		eb.copy_options_force_copy_with_syntax_highlighting = true
		eb.code_editor_focus(editor)
		dom.exec_command(editor.dom_element.doc, .Copy)
		eb.copy_options_force_copy_with_syntax_highlighting = false
		return nil
	})
}
