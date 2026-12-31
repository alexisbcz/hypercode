// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/files/browser/explorerViewlet.ts (MIT)
// Everything that this package adds to the workbench, and its styles.
package wb_files

import "hc:base"
import "hc:base_ui"
import "hc:platform"
import wb "hc:workbench"

// Once, before the first window opens.
register_files :: proc() {
	register_files_settings()
	wb.register_feature({id = FEATURE_ID, phase = .Starting, create = files_create, destroy = files_destroy})
	wb.register_disposable(base.to_disposable(nil, proc(_: rawptr) {file_comparers_shutdown()}))
	open := wb.View_Open_Command{title = "Show Explorer", mnemonic_title = "&&Explorer"}
	open.keybinding.primary = CMD | SHIFT | u32(base.Key_Code.Key_E)
	wb.register_view_container({
		id = EXPLORER_CONTAINER_ID, title = "Explorer", icon = base.CODICON_FILES, order = 0, location = .Side_Bar, is_default = true, open_command = open,
	})
	wb.register_view({
		id = OPEN_EDITORS_VIEW_ID, container_id = EXPLORER_CONTAINER_ID, name = "Open Editors", icon = base.CODICON_FILES, order = 0, weight = 30, hide_by_default = true,
		minimum_body_size = 22, create = open_editors_create,
	})
	wb.register_view({
		id = EXPLORER_VIEW_ID, container_id = EXPLORER_CONTAINER_ID, name = "Folders", icon = base.CODICON_FILES, order = 1, weight = 80, cannot_hide = true, create = explorer_create,
	})
	in_workspace := platform.context_key_expr_equals("workbenchState", "workspace")
	wb.register_view_welcome_content({
		view_id = EXPLORER_VIEW_ID, order = 1, when_ = in_workspace,
		content = "You have not yet added a folder to the workspace.\n[Add Folder](command:workbench.action.addRootFolder)",
	})
	wb.register_view_welcome_content({
		view_id = EXPLORER_VIEW_ID, order = 2, when_ = platform.context_key_expr_not_equals("workbenchState", "workspace"),
		content = "You have not yet opened a folder.\n[Open Folder](command:workbench.action.files.openFolder)\n[Open Recent](command:workbench.action.openRecent)",
	})
	register_quick_open()
	register_goto_line()
	register_file_commands()
}

@(init, private = "file")
register_css :: proc "contextless" () {
	base_ui.register_widget_css("~files-explorer", CSS)
}

@(private = "file")
CSS :: `
.explorer-folders-view { height: 100%; overflow: hidden; }
.open-editors { height: 100%; overflow-x: hidden; overflow-y: auto; outline: none; }
.open-editors .open-editor {
	display: flex; align-items: center; height: 22px; line-height: 22px; padding: 0 12px 0 4px; box-sizing: border-box; cursor: pointer; white-space: nowrap; overflow: hidden;
}
.open-editors .open-editor:hover { background-color: var(--vscode-list-hoverBackground); color: var(--vscode-list-hoverForeground); }
.open-editors .open-editor.active { background-color: var(--vscode-list-inactiveSelectionBackground); color: var(--vscode-list-inactiveSelectionForeground); }
.open-editors:focus .open-editor.active { background-color: var(--vscode-list-activeSelectionBackground); color: var(--vscode-list-activeSelectionForeground); }
.open-editors:focus .open-editor.focused { outline: 1px solid var(--vscode-list-focusOutline); outline-offset: -1px; }
.open-editors .open-editor.drop-target { background-color: var(--vscode-list-dropBackground); }
.open-editors .open-editor .action { flex: 0 0 20px; width: 20px; height: 20px; display: flex; align-items: center; justify-content: center; border-radius: 5px; visibility: hidden; }
.open-editors .open-editor .action:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.open-editors .open-editor:hover .action,
.open-editors .open-editor.active .action,
.open-editors .open-editor.focused .action,
.open-editors .open-editor.pinned .action,
.open-editors .open-editor.dirty .action { visibility: visible; }
.open-editors .open-editor .file-icon { flex: 0 0 16px; width: 16px; height: 16px; line-height: 16px; margin: 0 6px 0 2px; text-align: center; }
.open-editors .open-editor .name { flex: 0 1 auto; overflow: hidden; text-overflow: ellipsis; }
.open-editors .open-editor.preview .name { font-style: italic; }
.open-editors .open-editor .description { flex: 1 1 0; min-width: 0; margin-left: 8px; overflow: hidden; text-overflow: ellipsis; font-size: 0.9em; opacity: 0.7; }
.open-editors .open-editor .badge { flex: 0 0 auto; margin-left: 6px; font-size: 0.9em; }
.open-editors .open-editor.editor-group { font-size: 11px; font-weight: bold; text-transform: uppercase; cursor: default; }
`
