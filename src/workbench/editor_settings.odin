// The settings of the editor area and of text files. Names, texts and defaults follow
// vscode/src/vs/workbench/{browser/workbench.contribution.ts,browser/parts/editor/breadcrumbs.ts,contrib/files/browser/files.contribution.ts,
// contrib/format/browser/formatActionsMultiple.ts,contrib/codeEditor/browser/saveParticipants.ts} (MIT).
// `editor.*` and `diffEditor.*` come from editor_common, apart from those below.
package workbench

import "hc:base"
import "hc:platform"

@(private = "file")
SHOW_TABS := [?]base.Js_Value{"multiple", "single", "none"}
@(private = "file")
SHOW_TABS_TEXTS := [?]string{"Each editor is displayed as a tab in the editor title area.", "The active editor is displayed as a single large tab in the editor title area.", "The editor title area is not displayed."}
@(private = "file")
ACTIONS_LOCATION := [?]base.Js_Value{"default", "hidden"}
@(private = "file")
LABEL_FORMAT := [?]base.Js_Value{"default", "short", "medium", "long"}
@(private = "file")
LABEL_FORMAT_TEXTS := [?]string {
	"Show the name of the file. When two editors have the same name, the parts of the path that differ are added.",
	"Show the name of the file followed by its directory name.",
	"Show the name of the file followed by its path relative to the workspace folder.",
	"Show the name of the file followed by its absolute path.",
}
@(private = "file")
SIDES := [?]base.Js_Value{"left", "right"}
@(private = "file")
TAB_SIZING := [?]base.Js_Value{"fit", "shrink", "fixed"}
@(private = "file")
TAB_SIZING_TEXTS := [?]string{"Always keep tabs large enough to show the full editor label.", "Allow tabs to get smaller when the available space is not enough to show all tabs at once.", "Make all tabs the same size, while allowing them to get smaller when the available space is not enough to show all tabs at once."}
@(private = "file")
TAB_HEIGHT := [?]base.Js_Value{"default", "compact"}
@(private = "file")
PINNED_SIZING := [?]base.Js_Value{"normal", "compact", "shrink"}
@(private = "file")
PINNED_SIZING_TEXTS := [?]string{"A pinned tab inherits the look of tabs that are not pinned.", "A pinned tab shows in a compact form with only the icon or the first letter of the editor name.", "A pinned tab shrinks to a compact fixed size showing parts of the editor name."}
@(private = "file")
PREVENT_CLOSE := [?]base.Js_Value{"keyboardAndMouse", "keyboard", "mouse", "never"}
@(private = "file")
SPLIT_SIZING := [?]base.Js_Value{"auto", "distribute", "split"}
@(private = "file")
SPLIT_SIZING_TEXTS := [?]string{"Splits the active group to equal parts, unless all groups are already in equal parts: then splits all of them to equal parts.", "Splits all editor groups to equal parts.", "Splits the active editor group to equal parts."}
@(private = "file")
POSITIONS := [?]base.Js_Value{"left", "right", "first", "last"}
@(private = "file")
SIDE_DIRECTIONS := [?]base.Js_Value{"right", "down"}
@(private = "file")
DOUBLE_CLICK := [?]base.Js_Value{"maximize", "expand", "off"}
@(private = "file")
PATH_MODES := [?]base.Js_Value{"on", "off", "last"}
@(private = "file")
AUTO_SAVE := [?]base.Js_Value{"off", "afterDelay", "onFocusChange", "onWindowChange"}
@(private = "file")
AUTO_SAVE_TEXTS := [?]string {
	"An editor with changes is never automatically saved.",
	"An editor with changes is automatically saved after the time in files.autoSaveDelay.",
	"An editor with changes is automatically saved when it loses the focus.",
	"An editor with changes is automatically saved when the window loses the focus.",
}
@(private = "file")
HOT_EXIT := [?]base.Js_Value{"off", "onExit", "onExitAndWindowClose"}
@(private = "file")
HOT_EXIT_TEXTS := [?]string {
	"Asks about files with unsaved changes when a window closes.",
	"Unsaved changes are kept in a backup and come back at the next start when the application quits. Closing a window asks.",
	"Unsaved changes are also kept when a window with a folder closes, and come back when the folder is opened again.",
}
@(private = "file")
EOLS := [?]base.Js_Value{"\n", "\r\n", "auto"}
@(private = "file")
EOL_TEXTS := [?]string{"LF", "CRLF", "Uses the end of line character of the operating system."}
@(private = "file")
ENCODINGS := [?]base.Js_Value{"utf8", "utf8bom", "utf16le", "utf16be"}
@(private = "file")
ENCODING_TEXTS := [?]string{"UTF-8", "UTF-8 with BOM", "UTF-16 LE", "UTF-16 BE"}
@(private = "file")
text_schema := base.Json_Schema{type = {.String}}
@(private = "file")
flag_schema := base.Json_Schema{type = {.Boolean}}

@(private = "file")
setting_object :: proc(key, description: string, values: ^base.Json_Schema, scope: Maybe(platform.Configuration_Scope) = nil) -> Setting {
	empty := base.js_object_create(sh_heap())
	register_disposable(base.to_disposable(empty, proc(data: rawptr) {base.js_value_destroy(cast(^base.Js_Object)data, sh_heap())}))
	return {key, {type = {.Object}, description = description, default = empty, additional_properties = values, scope = scope}}
}

@(private)
register_editor_settings :: proc() {
	register_settings("workbench.editor", "Editor Management", 7, {
		setting_enum("workbench.editor.showTabs", "Controls whether opened editors should show as individual tabs, one single large tab or if the title area should not be shown.", "multiple", SHOW_TABS[:], SHOW_TABS_TEXTS[:]),
		setting_enum("workbench.editor.editorActionsLocation", "Controls where the editor actions are shown.", "default", ACTIONS_LOCATION[:]),
		setting_bool("workbench.editor.alwaysShowEditorActions", "Controls whether to always show the editor actions, even when the editor group is not active.", false),
		setting_bool("workbench.editor.wrapTabs", "Controls whether tabs should be wrapped over multiple lines when exceeding available space.", false),
		setting_bool("workbench.editor.scrollToSwitchTabs", "Controls whether scrolling over tabs will open them. You can press and hold the Shift key while scrolling to change this behavior for that duration.", false),
		setting_bool("workbench.editor.highlightModifiedTabs", "Controls whether a top border is drawn on tabs for editors that have unsaved changes.", false),
		setting_enum("workbench.editor.labelFormat", "Controls the format of the label for an editor.", "default", LABEL_FORMAT[:], LABEL_FORMAT_TEXTS[:]),
		setting_enum("workbench.editor.tabActionLocation", "Controls the position of the editor's tabs action buttons (close, unpin).", "right", SIDES[:]),
		setting_bool("workbench.editor.tabActionCloseVisibility", "Controls the visibility of the tab close action button.", true),
		setting_bool("workbench.editor.tabActionUnpinVisibility", "Controls the visibility of the tab unpin action button.", true),
		setting_bool("workbench.editor.showTabIndex", "When enabled, will show the tab index.", false),
		setting_enum("workbench.editor.tabSizing", "Controls the size of editor tabs.", "fit", TAB_SIZING[:], TAB_SIZING_TEXTS[:]),
		setting_number("workbench.editor.tabSizingFixedMinWidth", "Controls the minimum width of tabs when workbench.editor.tabSizing is set to fixed.", 50, 38),
		setting_number("workbench.editor.tabSizingFixedMaxWidth", "Controls the maximum width of tabs when workbench.editor.tabSizing is set to fixed.", 160, 38),
		setting_enum("workbench.editor.tabHeight", "Controls the height of editor tabs. Also applies to the title area when tabs are not shown.", "default", TAB_HEIGHT[:]),
		setting_enum("workbench.editor.pinnedTabSizing", "Controls the size of pinned editor tabs. Pinned tabs are sorted to the beginning of all opened tabs.", "normal", PINNED_SIZING[:], PINNED_SIZING_TEXTS[:]),
		setting_enum("workbench.editor.preventPinnedEditorClose", "Controls whether pinned editors should close when the keyboard or a middle mouse click is used.", "keyboardAndMouse", PREVENT_CLOSE[:]),
		setting_enum("workbench.editor.splitSizing", "Controls the size of editor groups when splitting them.", "auto", SPLIT_SIZING[:], SPLIT_SIZING_TEXTS[:]),
		setting_bool("workbench.editor.splitOnDragAndDrop", "Controls if editor groups can be split from drag and drop operations by dropping an editor or file on the edges of the editor area.", true),
		setting_bool("workbench.editor.focusRecentEditorAfterClose", "Controls whether editors are closed in most recently used order or from left to right.", true),
		setting_bool("workbench.editor.showIcons", "Controls whether opened editors should show with an icon or not.", true),
		setting_bool("workbench.editor.enablePreview", "Controls whether preview mode is used when editors open. There is a maximum of one preview mode editor per editor group. It shows with an italic name, and the next preview replaces it.", true),
		setting_bool("workbench.editor.showPreviewAsItalic", "Controls whether the name of a preview editor shows in italics.", true),
		setting_bool("workbench.editor.closeOnFileDelete", "Controls whether editors showing a file that was opened during the session should close automatically when getting deleted or renamed by some other process. Editors with unsaved changes never close.", false),
		setting_enum("workbench.editor.openPositioning", "Controls where editors open, relative to the active one, or at the first or last position.", "right", POSITIONS[:]),
		setting_enum("workbench.editor.openSideBySideDirection", "Controls the default direction of editors that are opened side by side.", "right", SIDE_DIRECTIONS[:]),
		setting_bool("workbench.editor.closeEmptyGroups", "Controls the behavior of empty editor groups when the last tab in the group is closed. When enabled, empty groups will automatically close.", true),
		setting_bool("workbench.editor.revealIfOpen", "Controls whether an editor is revealed in any of the visible groups if opened.", false),
		setting_bool("workbench.editor.sharedViewState", "Preserves the most recent editor view state (such as scroll position) across all editor groups.", false),
		setting_bool("workbench.editor.restoreEditors", "Controls whether editors of the last session come back when a window opens. Unsaved changes come back in any case.", true),
		setting_bool("workbench.editor.centeredLayoutAutoResize", "Controls if the centered layout should automatically resize to maximum width when more than one group is open.", true),
		setting_bool("workbench.editor.centeredLayoutFixedWidth", "Controls whether the centered layout tries to maintain constant width when the window is resized.", false),
		setting_enum("workbench.editor.doubleClickTabToToggleEditorGroupSizes", "Controls how the editor group is resized when double clicking on a tab.", "expand", DOUBLE_CLICK[:]),
		setting_bool("workbench.editor.limit.enabled", "Controls if the number of opened editors should be limited or not. When enabled, less recently used editors will close to make space for newly opening editors.", false),
		setting_number("workbench.editor.limit.value", "Controls the maximum number of opened editors in a group.", 10, 1),
		setting_bool("workbench.editor.limit.excludeDirty", "Controls if the maximum number of opened editors should exclude dirty editors for counting towards the configured limit.", false),
		setting_object("workbench.editorAssociations", "Configure glob patterns to editors, for example \"*.svg\": \"default\".", &text_schema),
		setting_number("workbench.editorLargeFileConfirmation", "Controls the minimum size of a file in MB before asking for confirmation when opening in the editor.", 1024, 1, scope = .Resource),
	})
	register_settings("breadcrumbs", "Breadcrumb Navigation", 101, {
		setting_bool("breadcrumbs.enabled", "Enable/disable navigation breadcrumbs.", true),
		setting_enum("breadcrumbs.filePath", "Controls whether and how file paths are shown in the breadcrumbs view.", "on", PATH_MODES[:]),
		setting_enum("breadcrumbs.symbolPath", "Controls whether and how symbols are shown in the breadcrumbs view.", "on", PATH_MODES[:]),
		setting_bool("breadcrumbs.icons", "Render breadcrumb items with icons.", true),
	})
	language := platform.Configuration_Scope.Language_Overridable
	register_settings("files", "Files", 9, {
		setting_object("files.associations", "Configure glob patterns of file associations to languages, for example \"*.extension\": \"html\".", &text_schema),
		setting_enum("files.encoding", "The default character set encoding to use when reading and writing files.", "utf8", ENCODINGS[:], ENCODING_TEXTS[:], language),
		setting_enum("files.eol", "The default end of line character.", "auto", EOLS[:], EOL_TEXTS[:], language),
		setting_string("files.defaultLanguage", "The default language identifier that is assigned to new files."),
		setting_bool("files.trimTrailingWhitespace", "When enabled, will trim trailing whitespace when saving a file.", false, language),
		setting_bool("files.trimTrailingWhitespaceInRegexAndStrings", "When enabled, trailing whitespace will be removed from multiline strings and regexes when saving.", true, language),
		setting_bool("files.insertFinalNewline", "When enabled, insert a final new line at the end of the file when saving it.", false, language),
		setting_bool("files.trimFinalNewlines", "When enabled, will trim all new lines after the final new line at the end of the file when saving it.", false, language),
		setting_enum("files.autoSave", "Controls auto save of editors that have unsaved changes.", "off", AUTO_SAVE[:], AUTO_SAVE_TEXTS[:], language),
		setting_number("files.autoSaveDelay", "Controls the delay in milliseconds after which an editor with unsaved changes is saved automatically.", 1000, 0, scope = language),
		setting_bool("files.autoSaveWorkspaceFilesOnly", "When enabled, will limit auto save to files that are inside the opened folder.", false, language),
		setting_bool("files.autoSaveWhenNoErrors", "When enabled, will limit auto save to files that have no errors reported in them.", false, language),
		setting_enum("files.hotExit", "Controls whether unsaved files are remembered between sessions.", "onExit", HOT_EXIT[:], HOT_EXIT_TEXTS[:], .Application),
		setting_object("files.readonlyInclude", "Configure paths or glob patterns to mark as read-only.", &flag_schema, .Resource),
		setting_object("files.readonlyExclude", "Configure paths or glob patterns to exclude from being marked as read-only if they match as a result of files.readonlyInclude.", &flag_schema, .Resource),
		setting_bool("files.readonlyFromPermissions", "Marks files as read-only when their file permissions indicate as such.", false, .Resource),
		setting_bool("files.restoreUndoStack", "Restore the undo stack when a file is reopened.", true),
	})
	register_settings("editor.save", "Formatting", 5, {
		setting_bool("editor.formatOnSave", "Format a file on save. A formatter must be available, and the file must not be saved after a delay.", false, language),
		setting_string("editor.defaultFormatter", "Defines a default formatter, which takes precedence over all other formatters.", "", language),
		setting_bool("diffEditor.scrollToFirstChange", "Controls whether the diff editor scrolls to the first change when it opens.", true),
	})
}
