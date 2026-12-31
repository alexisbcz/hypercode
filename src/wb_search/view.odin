// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/search/browser/searchView.ts (MIT)
// The search view: the boxes, what the search has to say, and the results. One per window; it exists once it was open.
package wb_search

import "core:fmt"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import contrib "hc:editor_contrib"
import ec "hc:editor_common"
import "hc:platform"
import "hc:regex"
import "hc:trees"
import wb "hc:workbench"

VIEW_ID :: "workbench.view.search"
FEATURE_ID :: "wb_search"

// The part that lives as long as the window.
@(private)
Search_Feature :: struct {
	w:           ^wb.Workbench,
	view:        ^Search_View, // nil until it was open
	last_editor: ^Search_Editor, // the last active search editor, or nil
	editors:     [dynamic]^Search_Editor, // all that exist
	store:       base.Disposable_Store,
	// Context keys of the window
	visible, has_result, has_query, has_replace, has_files, in_tree_view: platform.Context_Key,
}

@(private)
Search_View :: struct {
	w:            ^wb.Workbench,
	feature:      ^Search_Feature,
	view:         ^wb.View,
	element:      ^dom.Element, // owned
	message:      ^dom.Element,
	list:         ^dom.Element,
	widget:       ^Search_Widget,
	results:      ^Search_Results,
	tree:         ^Results_Tree,
	replacement:  ^Replacement, // owned; nil while nothing is to be replaced
	run:          ^Search_Run,
	next_pattern: ^Compiled_Pattern, // retained: of the running search until its first results replace the old ones
	outcome:      Search_Outcome,
	has_searched: bool,
	was_cancelled: bool,
	is_replacing: bool,
	notice:       string, // owned: about the last replacement
	after:        Place, // where the focus goes
	refresh_timer: base.Timer, // of open previews
	store:        base.Disposable_Store,
	provider:     base.Disposable,
	focused, list_focused, first_match, file_or_match, file_or_folder, file, folder, folder_real, match, editable, collapsible: platform.Context_Key,
}

// An item that may be gone later.
@(private)
Place :: struct {
	file:  int, // the id; 0 = nothing
	index: int, // -1 = the file
}

@(private)
feature_of :: proc(w: ^wb.Workbench) -> ^Search_Feature {
	return cast(^Search_Feature)wb.feature_instance(w, FEATURE_ID)
}

// The view, when it was open before.
@(private)
view_of :: proc(w: ^wb.Workbench) -> ^Search_View {
	f := feature_of(w)
	return f.view if f != nil else nil
}

// Opens it. nil when it cannot be shown.
@(private)
view_show :: proc(w: ^wb.Workbench, focus := false) -> ^Search_View {
	if wb.views_open_view(w, VIEW_ID, false) == nil do return nil
	v := view_of(w)
	if v != nil && focus do search_widget_focus(v.widget)
	return v
}

@(private)
feature_create :: proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
	f := new(Search_Feature, heap())
	f.w = w
	f.store.items.allocator, f.editors.allocator = heap(), heap()
	bind :: proc(f: ^Search_Feature, key: string, value: bool = false) -> platform.Context_Key {return platform.context_key_service_create_key(f.w.services.context_keys, key, value)}
	f.visible, f.has_result, f.has_query = bind(f, "searchViewletVisible"), bind(f, "hasSearchResult"), bind(f, "viewHasSearchPattern")
	f.has_replace, f.has_files, f.in_tree_view = bind(f, "viewHasReplacePattern"), bind(f, "viewHasFilePattern"), bind(f, "inTreeView")
	return f
}

@(private)
feature_destroy :: proc(instance: rawptr) {
	f := cast(^Search_Feature)instance
	// A save that still runs may keep some of them longer than the window
	for s in f.editors do search_editor_detach(s)
	if f.view != nil do f.view.feature = nil // the views go later
	delete(f.editors)
	base.store_destroy(&f.store)
	free(f, heap())
}

@(private)
view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	h := heap()
	v := new(Search_View, h)
	v.w, v.view, v.feature = w, view, feature_of(w)
	v.store.items.allocator = h
	keys := view.context_keys
	bind :: proc(keys: ^platform.Context_Key_Service, key: string) -> platform.Context_Key {return platform.context_key_service_create_key(keys, key, false)}
	v.focused, v.list_focused, v.first_match = bind(keys, "searchViewletFocus"), bind(keys, "searchResultListFocused"), bind(keys, "firstMatchFocus")
	v.file_or_match, v.file_or_folder, v.file = bind(keys, "fileMatchOrMatchFocus"), bind(keys, "fileMatchOrFolderMatchFocus"), bind(keys, "fileMatchFocus")
	v.folder, v.folder_real, v.match = bind(keys, "folderMatchFocus"), bind(keys, "folderMatchWithResourceFocus"), bind(keys, "matchFocus")
	v.editable, v.collapsible = bind(keys, "isEditableItem"), bind(keys, "viewHasSomeCollapsibleResult")

	v.element = wb.sh_append(view.body, "search-view")
	v.widget = search_widget_create(w, v.element, keys, {}, v)
	v.widget.on_search = proc(data: rawptr, typing: bool) {view_search(cast(^Search_View)data, typing)}
	v.widget.on_replace_changed = proc(data: rawptr) {update_replacement(cast(^Search_View)data)}
	v.widget.on_replace_all = proc(data: rawptr) {view_replace_all(cast(^Search_View)data)}
	v.widget.on_cancel = proc(data: rawptr) {view_cancel(cast(^Search_View)data)}
	v.message = wb.sh_append(v.element, "messages")
	dom.set_attribute(v.message, "role", "status")
	dom.set_attribute(v.message, "aria-live", "polite")
	wb.sh_listen(&v.store, v.message, .Click, v, on_message_click)
	wb.sh_listen(&v.store, v.message, .Key_Down, v, proc(data: rawptr, e: ^dom.Event) {
		if e.key == "Enter" || e.key == " " do on_message_click(data, e)
	})
	v.list = wb.sh_append(v.element, "results")

	v.results = results_create(w, v, on_results_changed)
	v.tree = results_tree_create(w, v.results, keys, v.list, v)
	v.tree.on_open = proc(data: rawptr, item: Tree_Item, kind: Open_Kind) {view_open(cast(^Search_View)data, item, kind)}
	v.tree.on_dismiss = proc(data: rawptr, items: []Tree_Item) {view_dismiss(cast(^Search_View)data, items)}
	v.tree.on_replace = proc(data: rawptr, items: []Tree_Item) {view_replace(cast(^Search_View)data, items)}
	v.tree.on_focus = proc(data: rawptr, item: Tree_Item) {update_item_keys(cast(^Search_View)data, item)}
	v.tree.on_menu = on_menu

	wb.sh_listen(&v.store, v.element, .Focusin, v, proc(data: rawptr, _: ^dom.Event) {platform.context_key_set((cast(^Search_View)data).focused, true)})
	wb.sh_listen(&v.store, v.element, .Focusout, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^Search_View)data
		if e.related_target == nil || !dom.contains_composed(v.element, e.related_target) do platform.context_key_set(v.focused, false)
	})
	wb.sh_listen(&v.store, v.list, .Focusin, v, proc(data: rawptr, _: ^dom.Event) {
		v := cast(^Search_View)data
		platform.context_key_set(v.list_focused, true)
		update_item_keys(v, results_tree_focused(v.tree))
	})
	wb.sh_listen(&v.store, v.list, .Focusout, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^Search_View)data
		if e.related_target == nil || !dom.contains_composed(v.list, e.related_target) do platform.context_key_set(v.list_focused, false)
	})
	base.store_add(&v.store, base.subscribe(&w.services.configuration.on_did_change_configuration, v, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		v := cast(^Search_View)data
		if wb.sh_affects(e, "search.sortOrder", "search.collapseResults", "search.showLineNumbers") do results_tree_rebuild(v.tree)
		if wb.sh_affects(e, "search.exclude", "files.exclude", "search.useIgnoreFiles", "search.useGlobalIgnoreFiles", "search.useParentIgnoreFiles", "search.followSymlinks", "search.maxResults", "search.smartCase", "search.maxFileSize") {
			if v.has_searched && !v.is_replacing do view_search(v, true)
		}
	}))
	base.store_add(&v.store, base.subscribe(&w.workspace_info.service.on_did_change_workspace_folders, v, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {
		v := cast(^Search_View)data
		if v.has_searched do view_search(v, true)
		else do update_message(v)
	}))
	v.provider = wb.text_files_register_content_provider(wb.editors_of(w).files, PREVIEW_SCHEME, {data = v, provide = proc(data: rawptr, _: ^wb.Workbench, resource: base.Uri) -> ^base.Promise(string16) {
		v := cast(^Search_View)data
		return replace_preview_text(v.results, v.replacement, resource)
	}})

	search_widget_load_history(v.widget)
	load_state(v)
	if v.feature != nil do v.feature.view = v
	update_message(v)
	update_state_keys(v)
	return {
		data = v,
		layout = proc(data: rawptr, _, _: f64) {search_widget_layout((cast(^Search_View)data).widget)},
		focus = proc(data: rawptr) {
			v := cast(^Search_View)data
			if wb.sh_bool(v.w, "search.seedOnFocus", false) do seed(v, true)
			search_widget_focus(v.widget)
		},
		set_visible = proc(data: rawptr, visible: bool) {
			v := cast(^Search_View)data
			if v.feature != nil do platform.context_key_set(v.feature.visible, visible)
			results_set_highlight(v.results, visible)
		},
		save_state = proc(data: rawptr) {save_state(cast(^Search_View)data)},
		destroy = view_destroy,
	}
}

@(private = "file")
view_destroy :: proc(data: rawptr) {
	v := cast(^Search_View)data
	if v.feature != nil do v.feature.view = nil
	run_cancel(v.run)
	base.clear_timeout(v.refresh_timer)
	base.dispose(&v.provider)
	base.store_destroy(&v.store)
	results_tree_destroy(v.tree)
	results_destroy(v.results)
	replacement_destroy(v.replacement)
	pattern_release(v.next_pattern)
	search_widget_destroy(v.widget)
	delete(v.notice, heap())
	node := cast(^dom.Node)v.element
	wb.sh_release(&node)
	wb.sh_free_later(v)
}

// State ---------------------------------------------------------------------------------------------------------------

@(private = "file")
STATE_KEY :: "workbench.search.view"

@(private = "file")
save_state :: proc(v: ^Search_View) {
	o := base.js_object_create(context.temp_allocator)
	s := search_widget_state(v.widget)
	widget_state_to_js(o, s)
	base.js_object_set(o, "tree", v.tree.as_tree)
	platform.storage_service_store(v.w.services.storage, STATE_KEY, o, .Workspace, .Machine)
	search_widget_save_history(v.widget)
}

@(private = "file")
load_state :: proc(v: ^Search_View) {
	stored, ok := platform.storage_service_get_object(v.w.services.storage, STATE_KEY, .Workspace, context.temp_allocator).(^base.Js_Object)
	v.tree.as_tree = wb.sh_string(v.w, "search.defaultViewMode", "list") == "tree"
	if ok && stored != nil {
		search_widget_set_state(v.widget, widget_state_from_js(stored, {}))
		v.tree.as_tree = wb.sh_json_bool(stored, "tree", v.tree.as_tree)
	}
}

// The names are those of the arguments of the command "Find in Files".
@(private)
widget_state_to_js :: proc(o: ^base.Js_Object, s: Widget_State) {
	base.js_object_set(o, "query", s.query)
	base.js_object_set(o, "replace", s.replace)
	base.js_object_set(o, "filesToInclude", s.include)
	base.js_object_set(o, "filesToExclude", s.exclude)
	base.js_object_set(o, "isRegex", s.is_regex)
	base.js_object_set(o, "isCaseSensitive", s.match_case)
	base.js_object_set(o, "matchWholeWord", s.whole_word)
	base.js_object_set(o, "preserveCase", s.preserve_case)
	base.js_object_set(o, "onlyOpenEditors", s.only_open_editors)
	base.js_object_set(o, "useExcludeSettingsAndIgnoreFiles", !s.ignore_exclude_settings)
	base.js_object_set(o, "contextLines", f64(s.context_lines))
	base.js_object_set(o, "showReplace", s.show_replace)
	base.js_object_set(o, "showIncludesExcludes", s.show_details)
}

// What the object does not say comes from `s`. Borrows from the object.
@(private)
widget_state_from_js :: proc(o: ^base.Js_Object, s: Widget_State) -> Widget_State {
	s := s
	text :: proc(o: ^base.Js_Object, key, default: string) -> string {return base.js_object_get(o, key).(string) or_else default}
	s.query, s.replace = text(o, "query", s.query), text(o, "replace", s.replace)
	s.include, s.exclude = text(o, "filesToInclude", s.include), text(o, "filesToExclude", s.exclude)
	s.is_regex = wb.sh_json_bool(o, "isRegex", s.is_regex)
	s.match_case = wb.sh_json_bool(o, "isCaseSensitive", s.match_case)
	s.whole_word = wb.sh_json_bool(o, "matchWholeWord", s.whole_word)
	s.preserve_case = wb.sh_json_bool(o, "preserveCase", s.preserve_case)
	s.only_open_editors = wb.sh_json_bool(o, "onlyOpenEditors", s.only_open_editors)
	s.ignore_exclude_settings = !wb.sh_json_bool(o, "useExcludeSettingsAndIgnoreFiles", !s.ignore_exclude_settings)
	s.context_lines = int(clamp(wb.sh_json_number(o, "contextLines", f64(s.context_lines)), 0, 1000))
	s.show_replace = wb.sh_json_bool(o, "showReplace", s.show_replace || base.js_object_get(o, "replace") != nil && s.replace != "")
	s.show_details = wb.sh_json_bool(o, "showIncludesExcludes", s.show_details || s.include != "" || s.exclude != "")
	return s
}

// Searching -----------------------------------------------------------------------------------------------------------

@(private)
view_search :: proc(v: ^Search_View, typing := false) {
	request := search_widget_request(v.widget)
	stop_run(v)
	v.was_cancelled = false
	wb.sh_assign(&v.notice, "")
	update_state_keys(v)
	if request.text == "" {
		search_widget_set_error(v.widget, "")
		view_clear_results(v)
		return
	}
	query, error := query_create(v.w, request)
	if error != "" {
		// Is it the query, or the paths?
		pattern, about_query := pattern_compile(request.pattern)
		pattern_release(pattern)
		search_widget_set_error(v.widget, error, about_query == "")
		view_clear_results(v)
		return
	}
	search_widget_set_error(v.widget, "")
	if !typing && wb.sh_bool(v.w, "search.globalFindClipboard", false) {
		platform.clipboard_service_write_find_text(v.w.services.clipboard, base.string_to_utf16(request.text, context.temp_allocator))
	}
	v.has_searched = true
	v.outcome = {}
	v.next_pattern = pattern_retain(query.pattern)
	wb.view_progress_begin(v.view)
	v.run = run_start(query, {v, on_run_results, on_run_done})
	update_message(v)
	update_state_keys(v)
}

@(private = "file")
stop_run :: proc(v: ^Search_View) {
	if v.run == nil do return
	run_cancel(v.run)
	v.run = nil
	pattern_release(v.next_pattern)
	v.next_pattern = nil
	wb.view_progress_end(v.view)
}

// The old results stay until there are new ones, so that nothing flickers while the user types.
@(private = "file")
drop_old :: proc(v: ^Search_View) {
	if v.next_pattern == nil do return
	pattern := v.next_pattern
	v.next_pattern = nil
	v.after = {}
	results_tree_forget(v.tree)
	results_clear(v.results, pattern)
	pattern_release(pattern)
	update_replacement(v)
}

@(private = "file")
on_run_results :: proc(data: rawptr, files: []^File_Matches) {
	v := cast(^Search_View)data
	drop_old(v)
	results_add(v.results, files)
}

@(private = "file")
on_run_done :: proc(data: rawptr, outcome: Search_Outcome) {
	v := cast(^Search_View)data
	drop_old(v)
	v.run = nil
	v.outcome = outcome
	wb.view_progress_end(v.view)
	update_message(v)
	update_state_keys(v)
	results_tree_schedule(v.tree)
}

// By the user: what was found so far stays.
@(private)
view_cancel :: proc(v: ^Search_View) {
	if v.run == nil do return
	drop_old(v)
	stop_run(v)
	v.was_cancelled = true
	update_message(v)
	update_state_keys(v)
}

@(private)
view_clear_results :: proc(v: ^Search_View) {
	stop_run(v)
	v.has_searched, v.was_cancelled, v.outcome = false, false, {}
	wb.sh_assign(&v.notice, "")
	results_tree_forget(v.tree)
	results_clear(v.results)
	update_replacement(v)
	update_message(v)
	update_state_keys(v)
}

@(private = "file")
on_results_changed :: proc(data: rawptr) {
	v := cast(^Search_View)data
	if v.tree == nil do return
	results_tree_schedule(v.tree)
	update_message(v)
	update_state_keys(v)
	schedule_previews(v)
}

@(private)
update_state_keys :: proc(v: ^Search_View) {
	has_result := v.results.match_count > 0
	search_widget_set_replace_all_enabled(v.widget, has_result && v.run == nil && !v.is_replacing && v.replacement != nil)
	wb.view_set_badge(v.view, wb.View_Badge{kind = .Number, count = v.results.match_count, tooltip = fmt.tprintf("%d results", v.results.match_count)} if has_result else nil)
	platform.context_key_set(v.collapsible, len(v.results.files) > 0)
	f := v.feature
	if f == nil do return
	s := search_widget_state(v.widget)
	platform.context_key_set(f.has_result, has_result)
	platform.context_key_set(f.has_query, s.query != "")
	platform.context_key_set(f.has_replace, s.replace != "")
	platform.context_key_set(f.has_files, s.include != "" || s.exclude != "")
	platform.context_key_set(f.in_tree_view, v.tree.as_tree)
}

@(private)
view_set_tree_mode :: proc(v: ^Search_View, as_tree: bool) {
	if v.tree.as_tree == as_tree do return
	item := results_tree_focused(v.tree)
	place := Place{item.file.id, item.index if item.kind == .Match else -1} if item.file != nil else Place{}
	v.tree.as_tree = as_tree
	results_tree_rebuild(v.tree)
	if found := place_item(v, place); found.kind != .None do results_tree_reveal(v.tree, found)
	update_state_keys(v)
}

// Messages ------------------------------------------------------------------------------------------------------------

@(private = "file")
Message_Action :: enum u8 {
	None,
	Open_In_Editor,
	Search_Everywhere,
	Search_Again,
	All_Files, // drops the boxes for files
	Settings,
	Open_Folder,
}

@(private = "file")
add_text :: proc(parent: ^dom.Element, text: string) {
	dom.append_child(parent, dom.create_text(parent.doc, base.string_to_utf16(text, context.temp_allocator)))
}

@(private = "file")
add_link :: proc(parent: ^dom.Element, text: string, action: Message_Action) {
	link := wb.sh_append(parent, "message-link", "a")
	dom.set_attribute(link, "role", "button")
	dom.set_attribute(link, "tabindex", "0")
	dom.set_attribute(link, "data-action", wb.sh_int(int(action)))
	dom.set_text_utf8(link, text)
}

@(private)
results_summary :: proc(matches, files: int) -> string {
	return fmt.tprintf("%d result%s in %d file%s", matches, "" if matches == 1 else "s", files, "" if files == 1 else "s")
}

// What is missing from the results, in sentences; "" when nothing is.
@(private)
outcome_notice :: proc(o: Search_Outcome) -> string {
	b := strings.builder_make(context.temp_allocator)
	files :: proc(count: int) -> string {return "1 file" if count == 1 else fmt.tprintf("%d files", count)}
	if o.limit_hit do strings.write_string(&b, "The result set only contains a subset of all matches. Be more specific in your search to narrow down the results. ")
	if o.gave_up {
		fmt.sbprintf(&b, "The search was stopped, because the regular expression is too expensive: it was given up in %s. Results are incomplete. ", files(o.too_expensive))
	} else if o.too_expensive > 0 {
		fmt.sbprintf(&b, "The regular expression is too expensive for %s; results there are incomplete. ", files(o.too_expensive))
	}
	if o.too_large > 0 do fmt.sbprintf(&b, "Skipped %s over the size limit (search.maxFileSize). ", files(o.too_large))
	if o.unreadable > 0 do fmt.sbprintf(&b, "%d file%s or folder%s could not be read. ", o.unreadable, "" if o.unreadable == 1 else "s", "" if o.unreadable == 1 else "s")
	return strings.trim_space(strings.to_string(b))
}

@(private = "file")
update_message :: proc(v: ^Search_View) {
	if v.message == nil do return
	dom.clear_children(v.message)
	line := wb.sh_append(v.message, "message")
	matches, files := v.results.match_count, len(v.results.files)
	state := search_widget_state(v.widget)
	is_limited := state.include != "" || state.exclude != "" || state.only_open_editors
	switch {
	case v.notice != "":
		add_text(line, v.notice)
		if matches > 0 do add_text(line, fmt.tprintf(" %s left.", results_summary(matches, files)))
	case matches > 0:
		add_text(line, results_summary(matches, files))
		add_text(line, " - ")
		add_link(line, "Open in editor", .Open_In_Editor)
	case v.run != nil:
		add_text(line, "Searching...")
	case v.was_cancelled:
		add_text(line, "Search was canceled before any results could be found - ")
		add_link(line, "Search again", .Search_Again)
	case v.has_searched:
		switch {
		case state.only_open_editors: add_text(line, "No results found in open editors. ")
		case state.include != "" && state.exclude != "": add_text(line, fmt.tprintf("No results found in '%s' excluding '%s'. ", state.include, state.exclude))
		case state.include != "": add_text(line, fmt.tprintf("No results found in '%s'. ", state.include))
		case state.exclude != "": add_text(line, fmt.tprintf("No results found excluding '%s'. ", state.exclude))
		case: add_text(line, "No results found. ")
		}
		if !state.ignore_exclude_settings do add_text(line, "Review your configured exclusions and ignore files. ")
		if is_limited do add_link(line, "Search again in all files", .All_Files)
		else if !state.ignore_exclude_settings do add_link(line, "Search in excluded files too", .Search_Everywhere)
		else do add_link(line, "Search again", .Search_Again)
		add_text(line, " - ")
		add_link(line, "Open Settings", .Settings)
	}
	if v.run == nil do if text := outcome_notice(v.outcome); text != "" {
		warning := wb.sh_append(v.message, "message warning")
		wb.sh_icon(warning, base.CODICON_WARNING)
		add_text(warning, text)
	}
	if len(v.w.workspace.folders) == 0 {
		note := wb.sh_append(v.message, "message")
		add_text(note, "You have not opened or specified a folder. Only open files are currently searched - ")
		add_link(note, "Open Folder", .Open_Folder)
	}
}

@(private = "file")
on_message_click :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^Search_View)data
	action := Message_Action.None
	for node := e.target; node != nil && node != v.message; node = node.parent do if node.kind == .Element {
		if value, ok := dom.get_attribute(node, "data-action"); ok {
			for a in Message_Action do if wb.sh_int(int(a)) == value do action = a
			break
		}
	}
	if action == .None do return
	dom.prevent_default(e)
	dom.stop_propagation(e)
	switch action {
	case .None:
	case .Open_In_Editor: view_open_in_editor(v)
	case .Search_Again: view_search(v)
	case .Search_Everywhere, .All_Files:
		s := search_widget_state(v.widget)
		if action == .Search_Everywhere do s.ignore_exclude_settings = true
		else do s.include, s.exclude, s.only_open_editors = "", "", false
		search_widget_set_state(v.widget, s)
		view_search(v)
	case .Settings: wb.run_command_by_id(v.w, "workbench.action.openSettings", "search.exclude")
	case .Open_Folder: wb.run_command_by_id(v.w, "workbench.action.files.openFolder")
	}
}

// Items ---------------------------------------------------------------------------------------------------------------

@(private = "file")
update_item_keys :: proc(v: ^Search_View, item: Tree_Item) {
	first := ""
	if v.tree != nil && len(v.tree.order) > 0 do if file := results_find_id(v.results, v.tree.order[0]); file != nil {
		path := results_tree_path(v.tree, {kind = .File, file = file})
		if at := strings.index_byte(path, '/'); at >= 0 do first = path[:at + 1]
	}
	platform.context_key_set(v.first_match, item.kind != .None && first != "" && results_tree_path(v.tree, item) == first)
	platform.context_key_set(v.match, item.kind == .Match)
	platform.context_key_set(v.file, item.kind == .File)
	platform.context_key_set(v.folder, item.kind == .Folder)
	platform.context_key_set(v.folder_real, item.kind == .Folder && item.folder.is_real)
	platform.context_key_set(v.file_or_match, item.kind == .Match || item.kind == .File)
	platform.context_key_set(v.file_or_folder, item.kind == .Folder || item.kind == .File)
	platform.context_key_set(v.editable, item.kind != .None)
}

@(private = "file")
on_menu :: proc(data: rawptr, item: Tree_Item, x, y: f64) {
	v := cast(^Search_View)data
	if item.kind == .None do return
	// The commands of the menu work on the focused item and the selection
	targets := results_tree_targets(v.tree, item)
	focused := results_tree_focused(v.tree)
	in_selection := false
	for t in targets do if t == focused && len(targets) > 1 do in_selection = true
	if in_selection do update_item_keys(v, item)
	else {
		results_tree_reveal(v.tree, item, true)
		update_item_keys(v, results_tree_focused(v.tree))
	}
	wb.popup_menu_show(v.w, {menu = platform.MENU_SEARCH_CONTEXT, context_keys = v.view.context_keys, anchor = ui.Context_Menu_Anchor(base.Anchor{x = x, y = y})})
}

// What a command without arguments works on. Temp allocator.
@(private)
view_targets :: proc(v: ^Search_View) -> []Tree_Item {
	item := results_tree_focused(v.tree)
	return results_tree_targets(v.tree, item) if item.kind != .None else nil
}

@(private)
place_item :: proc(v: ^Search_View, place: Place) -> Tree_Item {
	file := results_find_id(v.results, place.file)
	if file == nil do return {}
	if place.index >= 0 {
		for i in min(place.index, len(file.dismissed)) ..< len(file.dismissed) do if !file.dismissed[i] do return {kind = .Match, file = file, index = i}
		for i := min(place.index, len(file.dismissed) - 1); i >= 0; i -= 1 do if !file.dismissed[i] do return {kind = .Match, file = file, index = i}
	}
	return {kind = .File, file = file}
}

@(private = "file")
is_among :: proc(items: []Tree_Item, file: ^Result_File, index: int) -> bool {
	for item in items do switch item.kind {
	case .None:
	case .Match: if item.file == file && item.index == index do return true
	case .File: if item.file == file do return true
	case .Folder: for id in item.folder.files do if id == file.id do return true
	}
	return false
}

// Files instead of folders, which are gone after the next change of the tree. Temp allocator.
@(private = "file")
without_folders :: proc(v: ^Search_View, items: []Tree_Item) -> []Tree_Item {
	out := make([dynamic]Tree_Item, context.temp_allocator)
	for item in items {
		if item.kind == .Folder {
			for id in item.folder.files do if file := results_find_id(v.results, id); file != nil do append(&out, Tree_Item{kind = .File, file = file})
		} else if item.kind != .None do append(&out, item)
	}
	return out[:]
}

// The item that gets the focus when these ones go. No folders.
@(private = "file")
place_after :: proc(v: ^Search_View, items: []Tree_Item) -> Place {
	if len(items) == 0 do return {}
	results_tree_flush(v.tree)
	last := items[len(items) - 1]
	if last.kind == .Match {
		first := last
		for {
			next, ok := results_tree_neighbour(v.tree, last, true)
			if !ok || next == first do break
			if !is_among(items, next.file, next.index) do return {next.file.id, next.index}
			last = next
		}
		return {}
	}
	order := v.tree.order
	at := -1
	for id, i in order do if file := results_find_id(v.results, id); file != nil && is_among(items, file, -1) do at = i
	for i in at + 1 ..< len(order) do if file := results_find_id(v.results, order[i]); file != nil do return {file.id, -1}
	for i := at - 1; i >= 0; i -= 1 do if file := results_find_id(v.results, order[i]); file != nil && !is_among(items, file, -1) do return {file.id, -1}
	return {}
}

@(private = "file")
list_has_focus :: proc(v: ^Search_View) -> bool {
	return dom.contains_composed(v.list, dom.active_element(v.w.doc))
}

@(private)
view_dismiss :: proc(v: ^Search_View, targets: []Tree_Item) {
	items := without_folders(v, targets)
	if len(items) == 0 do return
	had_focus := list_has_focus(v)
	place := place_after(v, items)
	// The items point to files that go away
	Gone :: struct {file, index: int}
	gone := make([dynamic]Gone, context.temp_allocator)
	for item in items do switch item.kind {
	case .None, .Folder:
	case .Match: append(&gone, Gone{item.file.id, item.index})
	case .File: append(&gone, Gone{item.file.id, -1})
	}
	for g in gone do if file := results_find_id(v.results, g.file); file != nil {
		if g.index >= 0 do results_dismiss(v.results, file, g.index)
		else do results_remove_file(v.results, file)
	}
	results_tree_flush(v.tree)
	if item := place_item(v, place); item.kind != .None do results_tree_reveal(v.tree, item, had_focus)
	else if had_focus && v.results.match_count == 0 do search_widget_focus(v.widget)
}

@(private)
view_open :: proc(v: ^Search_View, item: Tree_Item, kind: Open_Kind) {
	if item.kind != .Match && item.kind != .File do return
	options: platform.Text_Editor_Options
	options.preserve_focus = kind == .Preview
	if kind == .Pinned do options.pinned = true
	options.selection_reveal_type = .Center_If_Outside_Viewport
	target := wb.Open_Editor_Target.Side_Group if kind == .Side else .Active_Group
	file := item.file
	if item.kind == .Match {
		r := result_match_range(file, item.index)
		options.selection = platform.Text_Editor_Selection{r.start_line_number, r.start_column, r.end_line_number, r.end_column}
	}
	opened: ^base.Promise(^wb.Editor_Pane)
	if v.replacement != nil && wb.sh_bool(v.w, "search.useReplacePreview", true) {
		name := base.resources_basename(file.uri)
		opened = wb.open_diff_editor(v.w, file.uri, replace_preview_uri(file), fmt.tprintf("%s \u2194 %s (Replace Preview)", name, name), options, target)
	} else {
		opened = v.w.editors.open(v.w.editors.data, {resource = file.uri, options = options}, target)
	}
	if opened == nil do return
	defer base.promise_release(opened)
	_ = wb.sh_then(opened, new_clone(v.w.id, heap()), proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		w := wb.application_get_window((cast(^int)data)^)
		if err != nil && w != nil && !base.is_cancellation_error(err) do wb.sh_report(w, err)
	}, proc(data: rawptr) {free(data, heap())})
}

// Opens the match after or before the focused one.
@(private)
view_step :: proc(v: ^Search_View, forward: bool) {
	results_tree_flush(v.tree)
	item, ok := results_tree_neighbour(v.tree, results_tree_focused(v.tree), forward)
	if !ok do return
	results_tree_reveal(v.tree, item)
	view_open(v, item, .Focus)
}

// Puts a cursor at each match of a file.
@(private)
view_add_cursors :: proc(v: ^Search_View, item: Tree_Item) {
	if item.kind != .File && item.kind != .Match do return
	Cursors :: struct {window, file: int}
	c := new_clone(Cursors{v.w.id, item.file.id}, heap())
	opened := v.w.editors.open(v.w.editors.data, {resource = item.file.uri, options = {pinned = true}}, .Active_Group)
	defer base.promise_release(opened)
	_ = wb.sh_then(opened, c, proc(data: rawptr, pane: ^wb.Editor_Pane, _: base.Error) {
		c := cast(^Cursors)data
		w := wb.application_get_window(c.window)
		if w == nil || pane == nil || pane.get_code_editor == nil do return
		v := view_of(w)
		if v == nil do return
		file := results_find_id(v.results, c.file)
		editor := pane.get_code_editor(pane)
		if file == nil || editor == nil do return
		selections := make([dynamic]ec.Selection, context.temp_allocator)
		for is_dismissed, i in file.dismissed do if !is_dismissed {
			r := result_match_range(file, i)
			append(&selections, ec.selection_create(r.start_line_number, r.start_column, r.end_line_number, r.end_column))
		}
		if len(selections) > 0 {
			eb.code_editor_set_selections(editor, selections[:], "search")
			eb.code_editor_focus(editor)
		}
	}, proc(data: rawptr) {free(data, heap())})
}

// Replacing -----------------------------------------------------------------------------------------------------------

@(private = "file")
update_replacement :: proc(v: ^Search_View) {
	if v.tree == nil do return
	s := search_widget_state(v.widget)
	old := v.replacement
	v.replacement = nil
	if s.show_replace && v.results.pattern != nil do v.replacement = replacement_create(s.replace, v.results.pattern, s.preserve_case)
	v.tree.replacement = v.replacement
	replacement_destroy(old)
	if v.tree.tree != nil do trees.file_tree_refresh_rows(v.tree.tree)
	update_state_keys(v)
	schedule_previews(v)
}

// Open previews show the new text.
@(private = "file")
schedule_previews :: proc(v: ^Search_View) {
	if v.refresh_timer != 0 do return
	v.refresh_timer = base.set_timeout(200, v, proc(data: rawptr) {
		v := cast(^Search_View)data
		v.refresh_timer = 0
		files := wb.editors_of(v.w).files
		uris := make([dynamic]base.Uri, context.temp_allocator)
		for f in files.list do if f.resource.scheme == PREVIEW_SCHEME do append(&uris, base.uri_clone(f.resource, context.temp_allocator))
		for uri in uris do wb.text_files_refresh_virtual(files, uri)
	})
}

@(private)
view_replace :: proc(v: ^Search_View, targets: []Tree_Item, ask := false) {
	items := without_folders(v, targets)
	if len(items) == 0 || v.replacement == nil || v.is_replacing do return
	// Results that still arrive would not be replaced
	if v.run != nil {
		view_note(v, "Wait until the search has ended before you replace.")
		return
	}
	v.is_replacing = true
	v.after = place_after(v, items) if list_has_focus(v) else {}
	search_widget_remember(v.widget)
	update_state_keys(v)
	replace_items(v.results, items, v.replacement, ask, v, proc(data: rawptr, _: ^Search_Results, s: Replace_Summary) {
		v := cast(^Search_View)data
		v.is_replacing = false
		place := v.after
		v.after = {}
		if s.replaced > 0 {
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, "Replaced %d occurrence%s across %d file%s.", s.replaced, "" if s.replaced == 1 else "s", s.files, "" if s.files == 1 else "s")
			if s.kept_dirty > 0 do fmt.sbprintf(&b, " %d file%s had unsaved changes before and %s not saved.", s.kept_dirty, "" if s.kept_dirty == 1 else "s", "was" if s.kept_dirty == 1 else "were")
			if s.not_saved > 0 do fmt.sbprintf(&b, " %d file%s could not be saved.", s.not_saved, "" if s.not_saved == 1 else "s")
			wb.sh_assign(&v.notice, strings.to_string(b))
		}
		update_message(v)
		update_state_keys(v)
		if place.file != 0 && !s.was_refused {
			if item := place_item(v, place); item.kind != .None do results_tree_reveal(v.tree, item, true)
		}
	})
}

@(private)
view_replace_all :: proc(v: ^Search_View) {
	items := make([]Tree_Item, len(v.results.files), context.temp_allocator)
	for f, i in v.results.files do items[i] = {kind = .File, file = f}
	view_replace(v, items, true)
}

@(private)
view_note :: proc(v: ^Search_View, text: string) {
	if s := v.w.services.notification; s != nil do platform.notification_service_info(s, text)
}

// Copying -------------------------------------------------------------------------------------------------------------

@(private = "file")
write_match :: proc(b: ^strings.Builder, file: ^Result_File, index: int, indent: string) {
	m := &file.data.matches[index]
	r := result_match_range(file, index)
	fmt.sbprintf(b, "%s%d,%d: %s", indent, r.start_line_number, r.start_column, strings.trim_right_space(m.preview))
}

@(private = "file")
write_file :: proc(b: ^strings.Builder, v: ^Search_View, file: ^Result_File) {
	strings.write_string(b, platform.label_service_get_uri_label(v.w.services.labels, file.uri, {no_prefix = true}, context.temp_allocator))
	for is_dismissed, i in file.dismissed do if !is_dismissed {
		strings.write_byte(b, '\n')
		write_match(b, file, i, "  ")
	}
}

@(private = "file")
copy_text :: proc(v: ^Search_View, text: string) {
	if text != "" do platform.clipboard_service_write_text(v.w.services.clipboard, base.string_to_utf16(text, context.temp_allocator))
}

@(private)
view_copy_items :: proc(v: ^Search_View, items: []Tree_Item) {
	b := strings.builder_make(context.temp_allocator)
	for item, n in items {
		if n > 0 do strings.write_string(&b, "\n" if item.kind == .Match else "\n\n")
		switch item.kind {
		case .None:
		case .Match: write_match(&b, item.file, item.index, "")
		case .File: write_file(&b, v, item.file)
		case .Folder:
			first := true
			for id in item.folder.files do if file := results_find_id(v.results, id); file != nil {
				if !first do strings.write_string(&b, "\n\n")
				first = false
				write_file(&b, v, file)
			}
		}
	}
	copy_text(v, strings.to_string(b))
}

@(private)
view_copy_all :: proc(v: ^Search_View) {
	b := strings.builder_make(context.temp_allocator)
	results_tree_flush(v.tree)
	for id, i in v.tree.order do if file := results_find_id(v.results, id); file != nil {
		if i > 0 do strings.write_string(&b, "\n\n")
		write_file(&b, v, file)
	}
	copy_text(v, strings.to_string(b))
}

// The file or folder of an item.
@(private)
item_uri :: proc(item: Tree_Item) -> (uri: base.Uri, ok: bool) {
	switch item.kind {
	case .None:
	case .Folder: if item.folder.is_real do return base.uri_file(item.folder.path, context.temp_allocator), true
	case .File, .Match: return item.file.uri, true
	}
	return
}

@(private)
view_copy_paths :: proc(v: ^Search_View, items: []Tree_Item) {
	b := strings.builder_make(context.temp_allocator)
	for item in items do if uri, ok := item_uri(item); ok {
		if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
		strings.write_string(&b, base.uri_fs_path(uri, context.temp_allocator) if uri.scheme == "file" else base.uri_to_string(uri, allocator = context.temp_allocator))
	}
	copy_text(v, strings.to_string(b))
}

// Where to search -----------------------------------------------------------------------------------------------------

// How the boxes name a file or folder: "./src", "./folder/src" with several folders, or the whole path. Temp allocator.
@(private)
box_path :: proc(w: ^wb.Workbench, uri: base.Uri) -> string {
	t := context.temp_allocator
	path := trim_slash(base.uri_fs_path(uri, t))
	folders := w.workspace.folders
	best := -1
	for folder, i in folders {
		root := trim_slash(base.uri_fs_path(folder.uri, t))
		if (path == root || is_below(path, root)) && (best < 0 || len(root) > len(trim_slash(base.uri_fs_path(folders[best].uri, t)))) do best = i
	}
	if best < 0 do return escape_glob(path)
	rest := strings.trim_prefix(path[len(trim_slash(base.uri_fs_path(folders[best].uri, t))):], "/")
	if len(folders) == 1 do return strings.concatenate({"./", escape_glob(rest)}, t)
	name := folders[best].name
	return strings.concatenate({"./", name, "/" if rest != "" else "", escape_glob(rest)}, t)
}

// Adds paths or globs to one of the boxes, or replaces what is in it.
@(private)
add_to_box :: proc(old: string, parts: []string) -> string {
	out := make([dynamic]string, context.temp_allocator)
	for part in strings.split(old, ",", context.temp_allocator) do if s := strings.trim_space(part); s != "" do append(&out, s)
	next: for part in parts {
		for have in out do if have == part do continue next
		append(&out, part)
	}
	return strings.join(out[:], ", ", context.temp_allocator)
}

@(private)
view_limit_to :: proc(v: ^Search_View, parts: []string, exclude: bool) {
	if len(parts) == 0 do return
	s := search_widget_state(v.widget)
	if exclude do s.exclude = add_to_box(s.exclude, parts)
	else do s.include = strings.join(parts, ", ", context.temp_allocator)
	s.show_details = true
	search_widget_set_state(v.widget, s)
	if s.query != "" do view_search(v)
}

// The selected text, or the word at the cursor, of the active editor. "" = none. Temp allocator.
@(private)
editor_seed :: proc(w: ^wb.Workbench, only_focused := false) -> string {
	editor := w.editors.active_code_editor(w.editors.data)
	if editor == nil do return ""
	return base.utf16_to_string(contrib.find_get_selection_search_string(editor, .Single, !wb.sh_bool(w, "search.seedWithNearestWord", false)), context.temp_allocator)
}

// Takes the query from the editor. true: it is another one now.
@(private)
seed :: proc(v: ^Search_View, search: bool) -> bool {
	text := editor_seed(v.w)
	if text == "" do return false
	s := search_widget_state(v.widget)
	if s.is_regex do text = base.utf16_to_string(regex.escape_reg_exp_characters(base.string_to_utf16(text, context.temp_allocator), context.temp_allocator), context.temp_allocator)
	if text == s.query do return false
	s.query = text
	search_widget_set_state(v.widget, s)
	if search && wb.sh_bool(v.w, "search.searchOnType", true) do view_search(v, true)
	return true
}

@(private)
view_open_in_editor :: proc(v: ^Search_View) {
	if v.run != nil || v.results.match_count == 0 do return
	s := search_widget_state(v.widget)
	s.context_lines = 0
	results_tree_flush(v.tree)
	files := make([dynamic]^Result_File, context.temp_allocator)
	for id in v.tree.order do if f := results_find_id(v.results, id); f != nil do append(&files, f)
	search_editor_open_results(v.w, s, v.results, files[:], v.outcome)
}
