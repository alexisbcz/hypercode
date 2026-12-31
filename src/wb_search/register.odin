// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/search/browser/{search.contribution,searchActions*}.ts and
// searchEditor/browser/searchEditor.contribution.ts (MIT)
// Settings, commands, keys and menus of the search.
package wb_search

import "core:os"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:regex"
import wb "hc:workbench"

@(private = "file")
CMD :: base.KEY_MOD_CTRL_CMD
@(private = "file")
CTRL :: base.KEY_MOD_WIN_CTRL
@(private = "file")
SHIFT :: base.KEY_MOD_SHIFT
@(private = "file")
ALT :: base.KEY_MOD_ALT

@(private = "file")
code :: proc(k: base.Key_Code) -> u32 {return u32(k)}
@(private = "file")
has :: proc(key: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_has(key)}
@(private = "file")
not :: proc(key: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_not(key)}
@(private = "file")
both :: proc(parts: ..^platform.Context_Key_Expression) -> ^platform.Context_Key_Expression {return platform.context_key_expr_and(..parts)}
@(private = "file")
either :: proc(parts: ..^platform.Context_Key_Expression) -> ^platform.Context_Key_Expression {return platform.context_key_expr_or(..parts)}

// Once, before the first window opens.
register_search :: proc() {
	register_search_settings()
	wb.register_feature({id = FEATURE_ID, phase = .Starting, create = feature_create, destroy = feature_destroy})
	wb.register_view_container({
		id = VIEW_ID, title = "Search", icon = base.CODICON_SEARCH, order = 1, location = .Side_Bar, merge_single_view = true,
		open_command = wb.View_Open_Command{title = "Show Search", mnemonic_title = "&&Search"},
	})
	wb.register_view({id = VIEW_ID, container_id = VIEW_ID, name = "Search", icon = base.CODICON_SEARCH, cannot_hide = true, create = view_create})
	register_search_editor()
	register_find_commands()
	register_view_commands()
	register_item_commands()
	register_editor_commands()
}

// Settings ------------------------------------------------------------------------------------------------------------

@(private = "file")
MODES := [?]base.Js_Value{"view", "reuseEditor", "newEditor"}
@(private = "file")
MODE_TEXTS := [?]string{"Search in the search view.", "Search in an existing search editor if present, otherwise in a new search editor.", "Search in a new search editor."}
@(private = "file")
SORTS := [?]base.Js_Value{"default", "fileNames", "type", "modified", "countDescending", "countAscending"}
@(private = "file")
SORT_TEXTS := [?]string {
	"Results are sorted by folder and file names, in alphabetical order.",
	"Results are sorted by file names ignoring folder order, in alphabetical order.",
	"Results are sorted by file extensions, in alphabetical order.",
	"Results are sorted by file last modified date, in descending order.",
	"Results are sorted by count per file, in descending order.",
	"Results are sorted by count per file, in ascending order.",
}
@(private = "file")
COLLAPSE := [?]base.Js_Value{"auto", "alwaysCollapse", "alwaysExpand"}
@(private = "file")
COLLAPSE_TEXTS := [?]string{"Files with less than 10 results are expanded. Others are collapsed.", "", ""}
@(private = "file")
VIEW_MODES := [?]base.Js_Value{"tree", "list"}
@(private = "file")
VIEW_MODE_TEXTS := [?]string{"Shows search results as a tree.", "Shows search results as a list."}
@(private = "file")
DOUBLE_CLICK := [?]base.Js_Value{"selectWord", "goToLocation", "openLocationToSide"}
@(private = "file")
DOUBLE_CLICK_TEXTS := [?]string{"Double-clicking selects the word under the cursor.", "Double-clicking opens the result in the active editor group.", "Double-clicking opens the result in the editor group to the side, creating one if it does not yet exist."}
@(private = "file")
exclude_schema := base.Json_Schema{type = {.Boolean}}

@(private = "file")
register_search_settings :: proc() {
	excluded := base.js_object_create(heap())
	for glob in ([?]string{"**/node_modules", "**/bower_components", "**/*.code-search"}) do base.js_object_set(excluded, glob, true)
	exclude := wb.Setting{"search.exclude", {
		type = {.Object}, default = excluded, additional_properties = &exclude_schema, scope = .Resource,
		description = "Configure glob patterns for excluding files and folders in fulltext searches and file search in quick open. Inherits all glob patterns from the files.exclude setting.",
	}}
	resource := platform.Configuration_Scope.Resource
	wb.register_settings("search", "Search", 13, {
		exclude,
		wb.setting_enum("search.mode", "Controls where new Search: Find in Files and Find in Folder operations occur.", "view", MODES[:], MODE_TEXTS[:]),
		wb.setting_bool("search.useIgnoreFiles", "Controls whether to use .gitignore and .ignore files when searching for files.", true, resource),
		wb.setting_bool("search.useGlobalIgnoreFiles", "Controls whether to use your global gitignore file when searching for files. Requires search.useIgnoreFiles to be enabled.", false, resource),
		wb.setting_bool("search.useParentIgnoreFiles", "Controls whether to use .gitignore and .ignore files in parent directories when searching for files. Requires search.useIgnoreFiles to be enabled.", false, resource),
		wb.setting_bool("search.followSymlinks", "Controls whether to follow symlinks while searching.", true, resource),
		wb.setting_bool("search.smartCase", "Search case-insensitively if the pattern is all lowercase, otherwise, search case-sensitively.", false),
		wb.setting_bool("search.globalFindClipboard", "Controls whether the Search view should read or modify the shared find clipboard on macOS.", false, .Application),
		wb.setting_number("search.maxResults", "Controls the maximum number of search results. 0 means the default.", DEFAULT_MAX_RESULTS, 0, 1_000_000),
		wb.setting_number("search.maxFileSize", "Files over this size, in megabytes, are not searched.", DEFAULT_MAX_FILE_SIZE, 1, 1024),
		wb.setting_enum("search.collapseResults", "Controls whether the search results will be collapsed or expanded.", "alwaysExpand", COLLAPSE[:], COLLAPSE_TEXTS[:]),
		wb.setting_bool("search.useReplacePreview", "Controls whether to open Replace Preview when selecting or replacing a match.", true),
		wb.setting_bool("search.showLineNumbers", "Controls whether to show line numbers for search results.", false),
		wb.setting_bool("search.seedWithNearestWord", "Enable seeding search from the word nearest the cursor when the active editor has no selection.", false),
		wb.setting_bool("search.seedOnFocus", "Update the search query to the editor's selected text when focusing the search view.", false),
		wb.setting_bool("search.searchOnType", "Search all files as you type.", true),
		wb.setting_number("search.searchOnTypeDebouncePeriod", "When search.searchOnType is enabled, controls the timeout in milliseconds between a character being typed and the search starting.", 300, 0, 10_000),
		wb.setting_enum("search.sortOrder", "Controls sorting order of search results.", "default", SORTS[:], SORT_TEXTS[:], resource),
		wb.setting_enum("search.defaultViewMode", "Controls the default search result view mode.", "list", VIEW_MODES[:], VIEW_MODE_TEXTS[:]),
		wb.setting_enum("search.searchEditor.doubleClickBehaviour", "Configure effect of double-clicking a result in a search editor.", "goToLocation", DOUBLE_CLICK[:], DOUBLE_CLICK_TEXTS[:]),
		wb.setting_bool("search.searchEditor.reusePriorSearchConfiguration", "When enabled, new Search Editors will reuse the includes, excludes, and flags of the previously opened Search Editor.", false),
		wb.setting_number("search.searchEditor.defaultNumberOfContextLines", "The default number of surrounding context lines to use when creating new Search Editors.", 1, 0, 1000),
	})
}

// Commands ------------------------------------------------------------------------------------------------------------

@(private = "file")
Run :: #type proc(w: ^wb.Workbench, args: []any)

@(private = "file")
Command_Options :: struct {
	category:  string, // "" = "Search"
	hidden:    bool, // not in the command palette
	icon:      base.Theme_Icon,
	key:       u32,
	second:    u32,
	mac:       u32, // instead of `key`
	key_when:  ^platform.Context_Key_Expression,
	when_:     ^platform.Context_Key_Expression, // enabled
	toggled:   ^platform.Context_Key_Expression,
	mnemonic:  string,
	menus:     []platform.Action2_Menu,
}

@(private = "file")
command :: proc(id, title: string, run: Run, o := Command_Options{}) {
	Entry :: struct {run: Run}
	entry := new_clone(Entry{run}, heap())
	rules: [1]platform.Keybinding_Rule
	count := 0
	seconds := [1]u32{o.second}
	if o.key != 0 || o.mac != 0 {
		count = 1
		rules[0].primary, rules[0].when_ = o.key, o.key_when
		if o.second != 0 do rules[0].secondary = seconds[:]
		if o.mac != 0 do rules[0].mac = platform.Platform_Keys{primary = o.mac, secondary = seconds[:] if o.second != 0 else nil}
	}
	wb.register_command({
		id = id, title = title, mnemonic_title = o.mnemonic, category = o.category if o.category != "" else "Search", icon = o.icon,
		palette = !o.hidden, precondition = o.when_, toggled = o.toggled, menus = o.menus, keybindings = rules[:count], data = entry,
		run = proc(data: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
			(cast(^Entry)data).run(w, args)
			return nil
		},
	})
}

@(private = "file")
object_argument :: proc(args: []any, i := 0) -> ^base.Js_Object {
	if i >= len(args) do return nil
	switch v in args[i] {
	case ^base.Js_Object: return v
	case base.Js_Value: return v.(^base.Js_Object) or_else nil
	}
	return nil
}

@(private = "file")
escape_for :: proc(text: string, is_regex: bool) -> string {
	if !is_regex do return text
	t := context.temp_allocator
	return base.utf16_to_string(regex.escape_reg_exp_characters(base.string_to_utf16(text, t), t), t)
}

// Finding -------------------------------------------------------------------------------------------------------------

@(private = "file")
find_in_view :: proc(w: ^wb.Workbench, o: ^base.Js_Object, show_replace: bool) {
	text := editor_seed(w)
	v := view_show(w)
	if v == nil do return
	s := search_widget_state(v.widget)
	old := s
	if o != nil do s = widget_state_from_js(o, s)
	if o == nil || base.js_object_get(o, "query") == nil do if text != "" do s.query = escape_for(text, s.is_regex)
	if show_replace do s.show_replace = true
	search_widget_set_state(v.widget, s)
	search_widget_focus(v.widget)
	changed := s.query != old.query || s.include != old.include || s.exclude != old.exclude || s.is_regex != old.is_regex || s.match_case != old.match_case || s.whole_word != old.whole_word || s.only_open_editors != old.only_open_editors || s.ignore_exclude_settings != old.ignore_exclude_settings
	trigger := changed && wb.sh_bool(w, "search.searchOnType", true)
	if o != nil do trigger = wb.sh_json_bool(o, "triggerSearch", trigger)
	if trigger && s.query != "" do view_search(v, !changed || o == nil)
}

// In a search editor, a new one or the one that is open.
@(private = "file")
find_in_editor :: proc(w: ^wb.Workbench, o: ^base.Js_Object, reuse: bool, target := wb.Open_Editor_Target.Active_Group) {
	s: Widget_State
	existing: ^Search_Editor
	last := feature_of(w).last_editor if feature_of(w) != nil else nil
	if reuse {
		existing = active_search_editor(w)
		if existing == nil do existing = last
	}
	if existing != nil do s = search_editor_state(existing)
	else {
		if last != nil && wb.sh_bool(w, "search.searchEditor.reusePriorSearchConfiguration", false) do s = search_editor_state(last)
		s.query = ""
		s.context_lines = int(clamp(wb.sh_number(w, "search.searchEditor.defaultNumberOfContextLines", 1), 0, 1000))
	}
	text := editor_seed(w) if active_search_editor(w) == nil else ""
	if o != nil do s = widget_state_from_js(o, s)
	if (o == nil || base.js_object_get(o, "query") == nil) && text != "" do s.query = escape_for(text, s.is_regex)
	trigger := wb.sh_bool(w, "search.searchOnType", true)
	if o != nil do trigger = wb.sh_json_bool(o, "triggerSearch", trigger)
	if existing == nil {
		search_editor_open(w, s, trigger, target)
		return
	}
	// The state may borrow from the boxes; they copy it before anything changes
	search_editor_set_state(existing, s, trigger && s.query != "")
	opened := w.editors.open_input(w.editors.data, existing, {pinned = true}, target)
	base.promise_release(opened)
	if existing.pane != nil do search_widget_focus(existing.pane.widget)
}

@(private = "file")
find_by_mode :: proc(w: ^wb.Workbench, o: ^base.Js_Object) {
	mode := wb.sh_string(w, "search.mode", "view")
	if mode == "view" do find_in_view(w, o, false)
	else do find_in_editor(w, o, mode == "reuseEditor")
}

// The folders among the arguments, as the box for files to include wants them. Uris or paths.
@(private = "file")
folders_of :: proc(w: ^wb.Workbench, args: []any) -> []string {
	t := context.temp_allocator
	out := make([dynamic]string, t)
	for i in 0 ..< len(args) {
		text := wb.sh_arg_string(args, i)
		if text == "" do continue
		uri := base.uri_file(text, t) if base.path_is_absolute(text) else base.uri_parse(text, allocator = t)
		if uri.scheme != "file" do continue
		if !os.is_dir(base.uri_fs_path(uri, t)) do uri = base.resources_dirname(uri, t)
		append(&out, box_path(w, uri))
	}
	return out[:]
}

@(private = "file")
register_find_commands :: proc() {
	command("workbench.action.findInFiles", "Find in Files", proc(w: ^wb.Workbench, args: []any) {find_by_mode(w, object_argument(args))}, {
		mnemonic = "Find &&in Files", key = CMD | SHIFT | code(.Key_F),
		menus = {{id = platform.MENU_MENUBAR_EDIT_MENU, group = "4_find_global", order = 1}},
	})
	command("workbench.action.replaceInFiles", "Replace in Files", proc(w: ^wb.Workbench, args: []any) {find_in_view(w, object_argument(args), true)}, {
		mnemonic = "Replace in Files", key = CMD | SHIFT | code(.Key_H),
		menus = {{id = platform.MENU_MENUBAR_EDIT_MENU, group = "4_find_global", order = 2}},
	})
	command("filesExplorer.findInFolder", "Find in Folder...", proc(w: ^wb.Workbench, args: []any) {
		o := base.js_object_create(context.temp_allocator)
		base.js_object_set(o, "filesToInclude", strings.join(folders_of(w, args), ", ", context.temp_allocator))
		base.js_object_set(o, "showIncludesExcludes", true)
		find_by_mode(w, o)
	}, {
		hidden = true, key = SHIFT | ALT | code(.Key_F), key_when = both(has("filesExplorerFocus"), has("explorerResourceIsFolder"), not("inputFocus")),
		menus = {{id = platform.MENU_EXPLORER_CONTEXT, group = "4_search", order = 10, when_ = has("explorerResourceIsFolder")}},
	})
	command("filesExplorer.findInWorkspace", "Find in Workspace...", proc(w: ^wb.Workbench, args: []any) {
		o := base.js_object_create(context.temp_allocator)
		base.js_object_set(o, "filesToInclude", "")
		find_by_mode(w, o)
	}, {hidden = true, menus = {{id = platform.MENU_EXPLORER_CONTEXT, group = "4_search", order = 10, when_ = both(has("explorerResourceIsRoot"), not("explorerResourceIsFolder"))}}})

	step :: proc(w: ^wb.Workbench, forward: bool) {
		if s := active_search_editor(w); s != nil do search_editor_step(s, forward)
		else if v := view_of(w); v != nil do view_step(v, forward)
	}
	can_step := either(has("hasSearchResult"), has("inSearchEditor"))
	command("search.action.focusNextSearchResult", "Focus Next Search Result", proc(w: ^wb.Workbench, _: []any) {step(w, true)}, {key = code(.F4), when_ = can_step})
	command("search.action.focusPreviousSearchResult", "Focus Previous Search Result", proc(w: ^wb.Workbench, _: []any) {step(w, false)}, {key = SHIFT | code(.F4), when_ = can_step})
}

// The view ------------------------------------------------------------------------------------------------------------

// Changes what is searched for, in the search editor in front or in the view.
@(private = "file")
change_state :: proc(w: ^wb.Workbench, change: proc(s: ^Widget_State)) {
	if e := active_search_editor(w); e != nil {
		s := search_editor_state(e)
		change(&s)
		search_editor_set_state(e, s, s.query != "")
		return
	}
	v := view_of(w)
	if v == nil do return
	s := search_widget_state(v.widget)
	change(&s)
	search_widget_set_state(v.widget, s)
	if s.query != "" do view_search(v)
}

@(private = "file")
widget_of :: proc(w: ^wb.Workbench) -> ^Search_Widget {
	if e := active_search_editor(w); e != nil && e.pane != nil do return e.pane.widget
	v := view_of(w)
	return v.widget if v != nil else nil
}

@(private = "file")
register_view_commands :: proc() {
	in_title := platform.context_key_expr_equals("view", VIEW_ID)
	title := platform.MENU_VIEW_TITLE

	command("search.action.refreshSearchResults", "Refresh", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_search(v)}, {
		icon = base.CODICON_REFRESH, when_ = has("viewHasSearchPattern"), menus = {{id = title, group = "navigation", order = 0, when_ = in_title}},
	})
	command("search.action.cancel", "Cancel Search", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_cancel(v)}, {
		icon = base.CODICON_SEARCH_STOP, key = code(.Escape), key_when = both(has("searchViewletVisible"), has("searchResultListFocused")),
	})
	command("search.action.clearSearchResults", "Clear Search Results", proc(w: ^wb.Workbench, _: []any) {
		v := view_of(w)
		if v == nil do return
		s := search_widget_state(v.widget)
		s.query, s.replace, s.include, s.exclude = "", "", "", ""
		search_widget_set_state(v.widget, s)
		search_widget_set_error(v.widget, "")
		view_clear_results(v)
		search_widget_focus(v.widget)
	}, {
		icon = base.CODICON_CLEAR_ALL, when_ = either(has("hasSearchResult"), has("viewHasSearchPattern"), has("viewHasReplacePattern"), has("viewHasFilePattern")),
		menus = {{id = title, group = "navigation", order = 1, when_ = in_title}},
	})
	command("search.action.openNewEditorFromView", "New Search Editor", proc(w: ^wb.Workbench, _: []any) {find_in_editor(w, nil, false)}, {
		hidden = true, icon = base.CODICON_NEW_FILE, menus = {{id = title, group = "navigation", order = 2, when_ = in_title}},
	})
	command("search.action.viewAsTree", "View as Tree", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_set_tree_mode(v, true)}, {
		icon = base.CODICON_LIST_FLAT, when_ = not("inTreeView"), menus = {{id = title, group = "navigation", order = 3, when_ = both(in_title, not("inTreeView"))}},
	})
	command("search.action.viewAsList", "View as List", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_set_tree_mode(v, false)}, {
		icon = base.CODICON_LIST_TREE, when_ = has("inTreeView"), menus = {{id = title, group = "navigation", order = 3, when_ = both(in_title, has("inTreeView"))}},
	})
	command("search.action.collapseSearchResults", "Collapse All", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do results_tree_collapse(v.tree)}, {
		icon = base.CODICON_COLLAPSE_ALL, when_ = has("hasSearchResult"), menus = {{id = title, group = "navigation", order = 4, when_ = in_title}},
	})
	command("search.action.expandSearchResults", "Expand All", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do results_tree_set_all_expanded(v.tree, true)}, {
		icon = base.CODICON_EXPAND_ALL, when_ = has("hasSearchResult"), menus = {{id = title, group = "9_expand", order = 1, when_ = in_title}},
	})
	command("search.action.openInEditor", "Open Results in Editor", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_open_in_editor(v)}, {
		icon = base.CODICON_GO_TO_FILE, when_ = has("hasSearchResult"), key = ALT | code(.Enter), mac = CMD | code(.Enter),
		key_when = both(has("hasSearchResult"), has("searchViewletFocus")),
	})
	command("search.action.clearHistory", "Clear Search History", proc(w: ^wb.Workbench, _: []any) {if widget := widget_of(w); widget != nil do search_widget_clear_history(widget)})
	command("search.action.focusSearchList", "Focus List", proc(w: ^wb.Workbench, _: []any) {
		v := view_show(w)
		if v == nil do return
		results_tree_flush(v.tree)
		focus_list(v)
	}, {when_ = has("hasSearchResult")})
	command("workbench.action.toggleSearchOnType", "Toggle Search on Type", proc(w: ^wb.Workbench, _: []any) {
		wb.setting_update(w, "search.searchOnType", !wb.sh_bool(w, "search.searchOnType", true))
	}, {toggled = has("config.search.searchOnType")})

	in_boxes := either(both(has("inSearchEditor"), has("inputBoxFocus")), both(has("searchViewletVisible"), has("inputBoxFocus")))
	command("search.focus.nextInputBox", "Focus Next Input", proc(w: ^wb.Workbench, _: []any) {
		widget := widget_of(w)
		if widget == nil || search_widget_focus_neighbour(widget, true) do return
		if e := active_search_editor(w); e != nil && e.pane != nil && e.pane.widget == widget do e.pane.focus(e.pane)
		else if v := view_of(w); v != nil && v.results.match_count > 0 do focus_list(v)
	}, {hidden = true, key = CMD | code(.Down_Arrow), key_when = in_boxes})
	command("search.focus.previousInputBox", "Focus Previous Input", proc(w: ^wb.Workbench, _: []any) {
		if widget := widget_of(w); widget != nil do search_widget_focus_neighbour(widget, false)
	}, {hidden = true, key = CMD | code(.Up_Arrow), key_when = both(in_boxes, not("searchInputBoxFocus"))})
	command("search.action.focusSearchFromResults", "Focus Search From Results", proc(w: ^wb.Workbench, _: []any) {
		if v := view_of(w); v != nil do search_widget_focus_last(v.widget)
	}, {hidden = true, key = CMD | code(.Up_Arrow), key_when = both(has("searchViewletVisible"), has("searchResultListFocused"), has("firstMatchFocus"))})
	command("search.focusActiveEditor", "Focus Active Editor", proc(w: ^wb.Workbench, _: []any) {w.editors.focus(w.editors.data)}, {hidden = true})
	command("closeReplaceInFilesWidget", "Close Replace Widget", proc(w: ^wb.Workbench, _: []any) {
		v := view_of(w)
		if v == nil do return
		search_widget_set_replace_visible(v.widget, false)
		search_widget_focus(v.widget)
	}, {hidden = true, key = code(.Escape), key_when = both(has("searchViewletVisible"), has("replaceInputBoxFocus"))})
	command("workbench.action.search.toggleQueryDetails", "Toggle Query Details", proc(w: ^wb.Workbench, _: []any) {
		widget := widget_of(w)
		if widget == nil do return
		search_widget_set_details_visible(widget, !widget.show_details)
		if widget.show_details do search_widget_focus_last(widget)
		else do search_widget_focus(widget)
	}, {key = CMD | SHIFT | code(.Key_J), key_when = either(has("searchViewletFocus"), has("inSearchEditor"))})

	in_search := either(both(has("searchViewletFocus"), not("fileMatchOrFolderMatchFocus")), has("inSearchEditor"))
	command("toggleSearchCaseSensitive", "Toggle Case Sensitive", proc(w: ^wb.Workbench, _: []any) {change_state(w, proc(s: ^Widget_State) {s.match_case = !s.match_case})}, {hidden = true, key = ALT | code(.Key_C), mac = CMD | ALT | code(.Key_C), key_when = in_search})
	command("toggleSearchWholeWord", "Toggle Whole Word", proc(w: ^wb.Workbench, _: []any) {change_state(w, proc(s: ^Widget_State) {s.whole_word = !s.whole_word})}, {hidden = true, key = ALT | code(.Key_W), mac = CMD | ALT | code(.Key_W), key_when = in_search})
	command("toggleSearchRegex", "Toggle Regex", proc(w: ^wb.Workbench, _: []any) {change_state(w, proc(s: ^Widget_State) {s.is_regex = !s.is_regex})}, {hidden = true, key = ALT | code(.Key_R), mac = CMD | ALT | code(.Key_R), key_when = in_search})
	command("toggleSearchPreserveCase", "Toggle Preserve Case", proc(w: ^wb.Workbench, _: []any) {
		v := view_of(w)
		if v == nil do return
		s := search_widget_state(v.widget)
		s.preserve_case = !s.preserve_case
		search_widget_set_state(v.widget, s)
	}, {hidden = true, key = ALT | code(.Key_P), mac = CMD | ALT | code(.Key_P), key_when = has("searchViewletFocus")})
}

@(private = "file")
focus_list :: proc(v: ^Search_View) {
	item := results_tree_focused(v.tree)
	if item.kind == .None && len(v.tree.order) > 0 do if file := results_find_id(v.results, v.tree.order[0]); file != nil do item = {kind = .File, file = file}
	if item.kind != .None do results_tree_reveal(v.tree, item, true)
}

// The items of the tree -----------------------------------------------------------------------------------------------

@(private = "file")
file_type_of :: proc(item: Tree_Item) -> string {
	name := base.resources_basename(item.file.uri)
	at := strings.index_byte(name, '.')
	if at < 0 do return escape_glob(name)
	return strings.concatenate({"*", escape_glob(name[at:])}, context.temp_allocator)
}

@(private = "file")
limit_to_items :: proc(w: ^wb.Workbench, exclude, by_type: bool) {
	v := view_of(w)
	if v == nil do return
	parts := make([dynamic]string, context.temp_allocator)
	for item in view_targets(v) {
		if by_type {
			if item.kind == .File || item.kind == .Match do append(&parts, file_type_of(item))
		} else if uri, ok := item_uri(item); ok && uri.scheme == "file" {
			append(&parts, box_path(w, uri))
		}
	}
	if by_type && !exclude do view_limit_to_types(v, parts[:])
	else do view_limit_to(v, parts[:], exclude)
}

@(private = "file")
view_limit_to_types :: proc(v: ^Search_View, parts: []string) {
	s := search_widget_state(v.widget)
	view_limit_to(v, {add_to_box(s.include, parts)} if len(parts) > 0 else nil, false)
}

@(private = "file")
open_items :: proc(w: ^wb.Workbench, kind: Open_Kind) {
	v := view_of(w)
	if v == nil do return
	item := results_tree_focused(v.tree)
	if item.kind != .None do view_open(v, item, kind)
}

@(private = "file")
register_item_commands :: proc() {
	menu := platform.MENU_SEARCH_CONTEXT
	in_list := both(has("searchViewletVisible"), has("searchResultListFocused"))
	on_file_or_match := both(in_list, has("fileMatchOrMatchFocus"))

	// The rows open with Enter by themselves
	command("search.action.openResult", "Open Match", proc(w: ^wb.Workbench, _: []any) {open_items(w, .Focus)}, {hidden = true, key = CMD | code(.Down_Arrow), key_when = on_file_or_match})
	command("search.action.openResultToSide", "Open Match to Side", proc(w: ^wb.Workbench, _: []any) {open_items(w, .Side)}, {hidden = true, key = CMD | code(.Enter), mac = CTRL | code(.Enter), key_when = on_file_or_match})
	command("addCursorsAtSearchResults", "Add Cursors at Search Results", proc(w: ^wb.Workbench, _: []any) {
		if v := view_of(w); v != nil do view_add_cursors(v, results_tree_focused(v.tree))
	}, {hidden = true, key = CMD | SHIFT | code(.Key_L), key_when = on_file_or_match})

	replacing := both(has("replaceActive"), has("isEditableItem"))
	replace :: proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_replace(v, view_targets(v))}
	replace_key := CMD | SHIFT | code(.Digit1)
	command("search.action.replace", "Replace", replace, {
		hidden = true, icon = base.CODICON_REPLACE, key = replace_key, key_when = both(in_list, replacing, has("matchFocus")),
		menus = {{id = menu, group = "search", order = 1, when_ = both(replacing, has("matchFocus"))}},
	})
	command("search.action.replaceAllInFile", "Replace All", replace, {
		hidden = true, icon = base.CODICON_REPLACE_ALL, key = replace_key, second = CMD | SHIFT | code(.Enter), key_when = both(in_list, replacing, has("fileMatchFocus")),
		menus = {{id = menu, group = "search", order = 1, when_ = both(replacing, has("fileMatchFocus"))}},
	})
	command("search.action.replaceAllInFolder", "Replace All", replace, {
		hidden = true, icon = base.CODICON_REPLACE_ALL, key = replace_key, second = CMD | SHIFT | code(.Enter), key_when = both(in_list, replacing, has("folderMatchFocus")),
		menus = {{id = menu, group = "search", order = 1, when_ = both(replacing, has("folderMatchFocus"))}},
	})
	command("search.action.replaceAll", "Replace All", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_replace_all(v)}, {
		hidden = true, key = CMD | ALT | code(.Enter), key_when = both(has("searchViewletFocus"), has("replaceActive"), has("hasSearchResult"), not("searchResultListFocused")),
	})
	command("search.action.remove", "Dismiss", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_dismiss(v, view_targets(v))}, {
		hidden = true, icon = base.CODICON_CLOSE, key = code(.Delete), mac = CMD | code(.Backspace), key_when = both(in_list, has("isEditableItem")),
		menus = {{id = menu, group = "search", order = 2}},
	})
	command("search.action.restrictSearchToFolder", "Restrict Search to Folder", proc(w: ^wb.Workbench, _: []any) {limit_to_items(w, false, false)}, {
		hidden = true, key = SHIFT | ALT | code(.Key_F), key_when = both(in_list, has("folderMatchWithResourceFocus")),
		menus = {{id = menu, group = "search", order = 3, when_ = has("folderMatchWithResourceFocus")}},
	})
	command("search.action.expandRecursively", "Expand Recursively", proc(w: ^wb.Workbench, _: []any) {
		v := view_of(w)
		if v == nil do return
		item := results_tree_focused(v.tree)
		if item.kind == .Folder do results_tree_expand_folder(v.tree, item.folder)
	}, {hidden = true, menus = {{id = menu, group = "search", order = 4, when_ = has("folderMatchFocus")}}})
	command("search.action.excludeFromSearch", "Exclude Folder from Search", proc(w: ^wb.Workbench, _: []any) {limit_to_items(w, true, false)}, {
		hidden = true, menus = {{id = menu, group = "search", order = 5, when_ = has("folderMatchWithResourceFocus")}},
	})
	command("search.action.excludeFileTypeFromSearch", "Exclude File Type from Search", proc(w: ^wb.Workbench, _: []any) {limit_to_items(w, true, true)}, {
		hidden = true, menus = {{id = menu, group = "search", order = 6, when_ = has("fileMatchFocus")}},
	})
	command("search.action.includeFileTypeInSearch", "Include File Type in Search", proc(w: ^wb.Workbench, _: []any) {limit_to_items(w, false, true)}, {
		hidden = true, menus = {{id = menu, group = "search", order = 7, when_ = has("fileMatchFocus")}},
	})

	command("search.action.copyMatch", "Copy", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_copy_items(v, view_targets(v))}, {
		hidden = true, key = CMD | code(.Key_C), key_when = both(in_list, has("isEditableItem")), menus = {{id = menu, group = "search_2", order = 1}},
	})
	command("search.action.copyPath", "Copy Path", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_copy_paths(v, view_targets(v))}, {
		hidden = true, key = SHIFT | ALT | code(.Key_C), mac = CMD | ALT | code(.Key_C), key_when = both(in_list, has("fileMatchOrFolderMatchFocus")),
		menus = {{id = menu, group = "search_2", order = 2, when_ = either(has("fileMatchFocus"), has("folderMatchWithResourceFocus"))}},
	})
	command("search.action.copyAll", "Copy All", proc(w: ^wb.Workbench, _: []any) {if v := view_of(w); v != nil do view_copy_all(v)}, {hidden = true, menus = {{id = menu, group = "search_2", order = 3}}})
	command("search.action.revealInSideBar", "Reveal in Explorer View", proc(w: ^wb.Workbench, _: []any) {
		v := view_of(w)
		if v == nil do return
		if uri, ok := item_uri(results_tree_focused(v.tree)); ok do wb.run_command_by_id(w, "revealInExplorer", base.uri_to_string(uri, allocator = context.temp_allocator))
	}, {hidden = true, menus = {{id = menu, group = "search_3", order = 1, when_ = either(has("fileMatchFocus"), has("folderMatchWithResourceFocus"))}}})
}

// Search editors ------------------------------------------------------------------------------------------------------

@(private = "file")
register_editor_commands :: proc() {
	CATEGORY :: "Search Editor"
	inside := has("inSearchEditor")
	in_text := both(inside, has("editorTextFocus"))
	command("search.action.openNewEditor", "New Search Editor", proc(w: ^wb.Workbench, args: []any) {find_in_editor(w, object_argument(args), false)}, {category = CATEGORY})
	command("search.action.openEditor", "Open Search Editor", proc(w: ^wb.Workbench, args: []any) {find_in_editor(w, object_argument(args), true)}, {category = CATEGORY})
	command("search.action.openNewEditorToSide", "Open New Search Editor to the Side", proc(w: ^wb.Workbench, args: []any) {find_in_editor(w, object_argument(args), false, .Side_Group)}, {category = CATEGORY})
	command("rerunSearchEditorSearch", "Search Again", proc(w: ^wb.Workbench, _: []any) {if s := active_search_editor(w); s != nil do search_editor_run(s)}, {
		category = CATEGORY, icon = base.CODICON_REFRESH, when_ = inside, key = CMD | SHIFT | code(.Key_R), key_when = inside,
	})
	command("search.action.focusQueryEditorWidget", "Focus Search Editor Input", proc(w: ^wb.Workbench, _: []any) {
		if s := active_search_editor(w); s != nil && s.pane != nil do search_widget_focus(s.pane.widget)
	}, {category = CATEGORY, when_ = inside, key = code(.Escape), key_when = both(in_text, not("findWidgetVisible"), not("editorHasSelection"), not("editorHasMultipleSelections"))})
	command("search.searchEditor.action.goToLocation", "Go to Location", proc(w: ^wb.Workbench, _: []any) {if s := active_search_editor(w); s != nil do search_editor_go_to_cursor(s, false)}, {
		category = CATEGORY, when_ = inside, key = code(.F12), second = CMD | code(.Enter), key_when = in_text,
	})
	command("search.searchEditor.action.goToLocationToSide", "Go to Location to the Side", proc(w: ^wb.Workbench, _: []any) {if s := active_search_editor(w); s != nil do search_editor_go_to_cursor(s, true)}, {
		category = CATEGORY, when_ = inside, key = CMD | ALT | code(.Enter), key_when = in_text,
	})
	command("search.searchEditor.action.deleteFileResults", "Delete File Results", proc(w: ^wb.Workbench, _: []any) {if s := active_search_editor(w); s != nil do search_editor_delete_file(s)}, {
		category = CATEGORY, when_ = inside, key = CMD | SHIFT | code(.Backspace), key_when = in_text,
	})
	command("selectAllSearchEditorMatches", "Select All Matches", proc(w: ^wb.Workbench, _: []any) {if s := active_search_editor(w); s != nil do search_editor_select_all(s)}, {
		category = CATEGORY, when_ = inside, key = CMD | SHIFT | code(.Key_L), key_when = inside,
	})
	command("increaseSearchEditorContextLines", "Increase Context Lines", proc(w: ^wb.Workbench, _: []any) {
		if active_search_editor(w) != nil do change_state(w, proc(s: ^Widget_State) {s.context_lines = min(s.context_lines + 1, 1000)})
	}, {category = CATEGORY, when_ = inside, key = ALT | code(.Equal), key_when = inside})
	command("decreaseSearchEditorContextLines", "Decrease Context Lines", proc(w: ^wb.Workbench, _: []any) {
		if active_search_editor(w) != nil do change_state(w, proc(s: ^Widget_State) {s.context_lines = max(s.context_lines - 1, 0)})
	}, {category = CATEGORY, when_ = inside, key = ALT | code(.Minus), key_when = inside})
	command("toggleSearchEditorContextLines", "Toggle Context Lines", proc(w: ^wb.Workbench, _: []any) {
		if active_search_editor(w) != nil do change_state(w, proc(s: ^Widget_State) {s.context_lines = 1 if s.context_lines == 0 else 0})
	}, {category = CATEGORY, when_ = inside, key = ALT | code(.Key_L), mac = CMD | ALT | code(.Key_L), key_when = inside})
}
