// Written for Hypercode; the settings are those of vscode/src/vs/workbench/contrib/files/browser/files.contribution.ts (MIT)
// The settings of the explorer and of the watching and hiding of files.
package wb_files

import "hc:base"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
SORT_ORDERS := [?]base.Js_Value{"default", "mixed", "filesFirst", "type", "modified", "foldersNestsFiles"}
@(private = "file")
SORT_ORDER_TEXTS := [?]string {
	"Files and folders are sorted by their names. Folders are displayed before files.",
	"Files and folders are sorted by their names. Files are interwoven with folders.",
	"Files and folders are sorted by their names. Files are displayed before folders.",
	"Files and folders are grouped by extension type then sorted by their names. Folders are displayed before files.",
	"Files and folders are sorted by last modified date in descending order. Folders are displayed before files.",
	"Files and folders are sorted by their names. Folders are displayed before files. Files with nested children are displayed before other files.",
}
@(private = "file")
LEXICOGRAPHIC := [?]base.Js_Value{"default", "upper", "lower", "unicode"}
@(private = "file")
LEXICOGRAPHIC_TEXTS := [?]string {
	"Uppercase and lowercase names are mixed together.",
	"Uppercase names are grouped together before lowercase names.",
	"Lowercase names are grouped together before uppercase names.",
	"Names are sorted in Unicode order.",
}
@(private = "file")
REVEAL := [?]base.Js_Value{true, false, "focusNoScroll"}
@(private = "file")
REVEAL_TEXTS := [?]string{"Files will be revealed and selected.", "Files will not be revealed and selected.", "Files will not be scrolled into view, but will still be focused."}
@(private = "file")
EDITOR_ORDERS := [?]base.Js_Value{"editorOrder", "alphabetical", "fullPath"}
@(private = "file")
EDITOR_ORDER_TEXTS := [?]string {
	"Editors are ordered in the same order editor tabs are shown.",
	"Editors are ordered alphabetically by tab name inside each editor group.",
	"Editors are ordered alphabetically by full path inside each editor group.",
}
@(private = "file")
UNDO := [?]base.Js_Value{"verbose", "default", "light"}
@(private = "file")
UNDO_TEXTS := [?]string {
	"Explorer will prompt before all undo operations.",
	"Explorer will prompt before destructive undo operations.",
	"Explorer will not prompt before undo operations when focused.",
}
@(private = "file")
NAMING := [?]base.Js_Value{"simple", "smart", "disabled"}
@(private = "file")
NAMING_TEXTS := [?]string {
	"Appends the word \"copy\" at the end of the duplicated name potentially followed by a number.",
	"Adds a number at the end of the duplicated name. If some number is already part of the name, tries to increase that number.",
	"Disables incremental naming. If two files with the same name exist you will be prompted to overwrite the existing file.",
}
@(private = "file")
SEPARATORS := [?]base.Js_Value{"/", "\\", "auto"}
@(private = "file")
SEPARATOR_TEXTS := [?]string{"Use slash as path separation character.", "Use backslash as path separation character.", "Uses operating system specific path separation character."}

@(private = "file")
boolean := base.Json_Schema{type = {.Boolean}}
@(private = "file")
text := base.Json_Schema{type = {.String}}
@(private = "file")
auto_reveal := base.Json_Schema{type = {.Boolean, .String}}

@(private = "file")
glob_setting :: proc(key, description: string, globs: []string, scope: platform.Configuration_Scope) -> wb.Setting {
	object := owned_object()
	for glob in globs do base.js_object_set(object, glob, true)
	return {key, {type = {.Object}, description = description, default = object, additional_properties = &boolean, scope = scope}}
}

@(private = "file")
owned_object :: proc() -> ^base.Js_Object {
	object := base.js_object_create(heap())
	wb.register_disposable(base.to_disposable(object, proc(data: rawptr) {base.js_value_destroy((^base.Js_Object)(data), heap())}))
	return object
}

@(private)
register_files_settings :: proc() {
	resource := platform.Configuration_Scope.Resource
	include := base.js_array_create(heap())
	wb.register_disposable(base.to_disposable(include, proc(data: rawptr) {base.js_value_destroy((^base.Js_Array)(data), heap())}))
	wb.register_settings("files-explorer", "Files", 9, {
		glob_setting(
			"files.exclude", "Configure glob patterns for excluding files and folders. For example, the File Explorer decides which files and folders to show or hide based on this setting. Set a pattern to false to disable it.",
			{"**/.git", "**/.svn", "**/.hg", "**/.jj", "**/.DS_Store", "**/Thumbs.db"}, resource,
		),
		glob_setting(
			"files.watcherExclude", "Configure paths or glob patterns to exclude from file watching. Large folders that change often should be excluded.",
			{"**/.git/objects/**", "**/.git/subtree-cache/**", "**/.hg/store/**"}, resource,
		),
		{"files.watcherInclude", {
			type = {.Array}, items = &text, default = include, scope = resource,
			description = "Configure extra paths to watch for changes inside the workspace. By default, all workspace folders are watched recursively, except for folders that are symbolic links.",
		}},
		wb.setting_bool("files.enableTrash", "Moves files/folders to the Trash when deleting. Disabling this will delete files/folders permanently.", true),
	})

	patterns := owned_object()
	default_patterns := [?][2]string {
		{"*.ts", "${capture}.js"},
		{"*.js", "${capture}.js.map, ${capture}.min.js, ${capture}.d.ts"},
		{"*.jsx", "${capture}.js"},
		{"*.tsx", "${capture}.ts"},
		{"tsconfig.json", "tsconfig.*.json"},
		{"package.json", "package-lock.json, yarn.lock, pnpm-lock.yaml, bun.lockb, bun.lock"},
	}
	for p in default_patterns do base.js_object_set(patterns, p[0], base.js_string(p[1], heap()))
	wb.register_settings("explorer", "File Explorer", 10, {
		wb.setting_number("explorer.openEditors.visible", "The initial maximum number of editors shown in the Open Editors pane. Exceeding this limit will show a scroll bar and allow resizing the pane to display more items.", 9, 1),
		wb.setting_number("explorer.openEditors.minVisible", "The minimum number of editor slots pre-allocated in the Open Editors pane. If set to 0 the Open Editors pane will dynamically resize based on the number of editors.", 0, 0),
		wb.setting_enum("explorer.openEditors.sortOrder", "Controls the sorting order of editors in the Open Editors pane.", "editorOrder", EDITOR_ORDERS[:], EDITOR_ORDER_TEXTS[:]),
		{"explorer.autoReveal", {
			type = auto_reveal.type, default = true, enum_ = REVEAL[:], enum_descriptions = REVEAL_TEXTS[:],
			description = "Controls whether the Explorer should automatically reveal and select files when opening them.",
		}},
		glob_setting("explorer.autoRevealExclude", "Configure paths or glob patterns for excluding files and folders from being revealed and selected in the Explorer when they are opened.", {"**/node_modules", "**/bower_components"}, resource),
		wb.setting_bool("explorer.focusEditorOnSingleClick", "Controls whether a single click on a file moves the keyboard focus to the editor.", false),
		wb.setting_bool("explorer.enableDragAndDrop", "Controls whether the Explorer should allow to move files and folders via drag and drop. This setting only effects drag and drop from inside the Explorer.", true),
		wb.setting_bool("explorer.confirmDragAndDrop", "Controls whether the Explorer should ask for confirmation to move files and folders via drag and drop.", true),
		wb.setting_bool("explorer.confirmPasteNative", "Controls whether the Explorer should ask for confirmation when pasting native files and folders.", true),
		wb.setting_bool("explorer.confirmDelete", "Controls whether the Explorer should ask for confirmation when deleting files and folders.", true),
		wb.setting_bool("explorer.enableUndo", "Controls whether the Explorer should support undoing file and folder operations.", true),
		wb.setting_enum("explorer.confirmUndo", "Controls whether the Explorer should ask for confirmation when undoing.", "default", UNDO[:], UNDO_TEXTS[:]),
		wb.setting_bool("explorer.expandSingleFolderWorkspaces", "Controls whether the Explorer should expand multi-root workspaces containing only one folder during initialization.", true),
		wb.setting_enum("explorer.sortOrder", "Controls the property-based sorting of files and folders in the Explorer.", "default", SORT_ORDERS[:], SORT_ORDER_TEXTS[:], resource),
		wb.setting_enum("explorer.sortOrderLexicographicOptions", "Controls the lexicographic sorting of file and folder names in the Explorer.", "default", LEXICOGRAPHIC[:], LEXICOGRAPHIC_TEXTS[:], resource),
		wb.setting_bool("explorer.sortOrderReverse", "Controls whether the file and folder sort order should be reversed.", false, resource),
		wb.setting_bool("explorer.decorations.colors", "Controls whether file decorations should use colors.", true),
		wb.setting_bool("explorer.decorations.badges", "Controls whether file decorations should use badges.", true),
		wb.setting_enum("explorer.incrementalNaming", "Controls which naming strategy to use when giving a new name to a duplicated Explorer item on paste.", "simple", NAMING[:], NAMING_TEXTS[:]),
		wb.setting_bool("explorer.autoOpenDroppedFile", "Controls whether the Explorer should automatically open a file when it is dropped into the Explorer.", true),
		wb.setting_bool("explorer.compactFolders", "Controls whether the Explorer should render folders in a compact form. In such a form, single child folders will be compressed in a combined tree element.", true),
		wb.setting_enum("explorer.copyRelativePathSeparator", "The path separation character used when copying relative file paths.", "auto", SEPARATORS[:], SEPARATOR_TEXTS[:]),
		wb.setting_enum("explorer.copyPathSeparator", "The path separation character used when copying file paths.", "auto", SEPARATORS[:], SEPARATOR_TEXTS[:]),
		wb.setting_bool("explorer.excludeGitIgnore", "Controls whether entries in .gitignore should be parsed and excluded from the Explorer. Similar to files.exclude.", false, resource),
		wb.setting_bool("explorer.fileNesting.enabled", "Controls whether file nesting is enabled in the Explorer. File nesting allows for related files in a directory to be visually grouped together under a single parent file.", false, resource),
		wb.setting_bool("explorer.fileNesting.expand", "Controls whether file nests are automatically expanded. explorer.fileNesting.enabled must be set for this to take effect.", true, resource),
		{"explorer.fileNesting.patterns", {
			type = {.Object}, default = patterns, additional_properties = &text, scope = resource,
			description = "Controls nesting of files in the Explorer. Each item represents a parent pattern and may contain a single * character that matches any string. Each value is a comma separated list of the child patterns that should be shown nested under a given parent. Child patterns may contain ${capture}, ${basename}, ${extname}, ${dirname} and *.",
		}},
	})
}
