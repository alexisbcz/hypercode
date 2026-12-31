// Ported from vscode/src/vs/workbench/contrib/search/browser/anythingQuickAccess.ts and
// vscode/src/vs/workbench/contrib/search/common/search.ts (MIT)
// Quick open without a prefix: recently opened files first, then all files of the workspace. "name:12:5" also goes to a line, and
// "name@symbol" lists the symbols of the file that was active in the list.
package wb_files

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"
import contrib "hc:editor_contrib"
import "hc:platform"
import pui "hc:platform_ui"
import wb "hc:workbench"

@(private = "file")
MAX_RESULTS :: 512
@(private = "file")
MERGE_DELAY :: 200 // ms, for fast and slow results to show together
@(private = "file")
PLACEHOLDER :: "Search files by name (append : to go to line or @ to go to symbol)"

// Of the picker that is open.
Quick_Open_State :: struct {
	provider:        pui.Picker_Quick_Access_Provider, // passed on as its first field
	w:               ^wb.Workbench,
	picker:          ^pui.Quick_Pick,
	scorer:          Item_Scorer,
	has_filter:      bool, // the next fields are valid
	original_filter: string, // owned
	filter:          string, // owned; without the range
	range:           Maybe(platform.Text_Editor_Selection),
	active:          Maybe(base.Uri), // owned; the file that was active last, outside of the symbols
	active_label:    string, // owned
	symbols_of:      ^wb.Text_File, // retained: it stays open for the symbols as long as the picker
	in_symbols:      bool,
}

@(private)
quick_open_init :: proc(s: ^Quick_Open_State, w: ^wb.Workbench) {
	s.w = w
	s.provider.options = {can_accept_in_background = true, no_results_pick = no_results}
	s.provider.get_picks = get_picks
	item_scorer_init(&s.scorer, heap())
}

@(private)
quick_open_destroy :: proc(s: ^Quick_Open_State) {
	session_clear(s)
	item_scorer_destroy(&s.scorer)
}

@(private = "file")
session_clear :: proc(s: ^Quick_Open_State) {
	wb.sh_assign(&s.original_filter, "")
	wb.sh_assign(&s.filter, "")
	wb.sh_assign(&s.active_label, "")
	if uri, ok := s.active.?; ok do base.uri_destroy(uri, heap())
	s.active, s.range, s.has_filter, s.in_symbols, s.picker = nil, nil, false, false, nil
	if s.symbols_of != nil do wb.text_file_release(s.symbols_of)
	s.symbols_of = nil
}

@(private = "file")
state_of :: proc(p: ^pui.Picker_Quick_Access_Provider) -> ^Quick_Open_State {
	return container_of(p, Quick_Open_State, "provider")
}

@(private = "file")
quick_open_help := [?]pui.Quick_Access_Help{{description = "Go to File", command_id = "workbench.action.quickOpen", command_center_order = 10, command_center_label = "Go to File"}}

@(private)
register_quick_open :: proc() {
	wb.register_disposable(pui.quick_access_register_provider({
		prefix = "", placeholder = PLACEHOLDER, help_entries = quick_open_help[:], context_key = "inFilesPicker",
		create = proc(services: ^platform.Services) -> pui.Quick_Access_Provider {
			w := wb.workbench_of(services)
			// The window outlives its pickers, and the state its window's features
			return {data = w, provide = provide}
		},
	}))
}

@(private = "file")
provide :: proc(data: rawptr, picker: ^pui.Quick_Pick, token: base.Cancellation_Token, options: ^pui.Quick_Access_Run_Options) -> base.Disposable {
	f := files_of((^wb.Workbench)(data))
	if f == nil do return {}
	s := &f.quick_open
	session_clear(s)
	s.picker = picker
	Session :: struct {
		state:  ^Quick_Open_State,
		active: base.Disposable,
		inner:  base.Disposable,
	}
	session := new_clone(Session{state = s}, heap())
	session.active = base.subscribe(&picker.on_did_change_active, s, proc(data: rawptr, items: []^pui.Quick_Pick_Item) {
		s := (^Quick_Open_State)(data)
		if s.in_symbols || len(items) == 0 do return
		uri, ok := items[0].resource.?
		if !ok do return
		if old, had := s.active.?; had do base.uri_destroy(old, heap())
		s.active = base.uri_clone(uri, heap())
		wb.sh_assign(&s.active_label, base.utf16_to_string(items[0].label, temp()))
	})
	inner := pui.picker_quick_access_provider(&s.provider)
	session.inner = inner.provide(inner.data, picker, token, options)
	return base.to_disposable(session, proc(data: rawptr) {
		session := (^Session)(data)
		base.dispose(&session.inner)
		base.dispose(&session.active)
		session_clear(session.state)
		free(session, heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// "name:12:5"

// The place at the end of the text: "name:12", "name:12:5", "name#12", "name(12,5)", "name:line 12". `rest` is the text before it.
@(private)
extract_range :: proc(filter: string) -> (rest: string, range: platform.Text_Editor_Selection, ok: bool) {
	digits :: proc(s: string, i: ^int) -> (value: int, found: bool) {
		start := i^
		for i^ < len(s) && s[i^] >= '0' && s[i^] <= '9' {
			value = min(value * 10 + int(s[i^] - '0'), 1 << 30)
			i^ += 1
		}
		return value, i^ > start
	}
	if strings.index_byte(filter, '@') >= 0 do return
	for start in 0 ..< len(filter) {
		i := start
		if filter[i] == ' ' || filter[i] == '\t' do i += 1
		if i >= len(filter) || (filter[i] != '#' && filter[i] != ':' && filter[i] != '(') do continue
		i += 1
		if strings.has_prefix(filter[i:], "line ") do i += len("line ")
		line, has_line := digits(filter, &i)
		column, has_column := 1, false
		if i < len(filter) && (filter[i] == '#' || filter[i] == ':' || filter[i] == ',') {
			i += 1
			column, has_column = digits(filter, &i)
		}
		if i < len(filter) && filter[i] == ')' do i += 1
		if i < len(filter) && filter[i] == ':' do i += 1
		if strings.trim_space(filter[i:]) != "" do continue
		range = {start_line_number = max(line, 1) if has_line else 1, start_column = max(column, 1) if has_line && has_column else 1}
		return filter[:start], range, true
	}
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// The picks

// The items of one answer live in one arena.
@(private)
Pick_Arena :: struct {
	arena:  mem.Dynamic_Arena,
	list:   [dynamic]^pui.Quick_Pick_Item,
	inner:  pui.Picks, // whose strings the items use
}

@(private)
pick_arena_create :: proc() -> ^Pick_Arena {
	a := new(Pick_Arena, heap())
	mem.dynamic_arena_init(&a.arena, heap(), heap())
	a.list.allocator = mem.dynamic_arena_allocator(&a.arena)
	return a
}

@(private)
pick_arena_destroy :: proc(a: ^Pick_Arena) {
	if a.inner.drop != nil do a.inner.drop(a.inner.data, a.inner.items)
	mem.dynamic_arena_destroy(&a.arena)
	free(a, heap())
}

@(private)
pick_arena_picks :: proc(a: ^Pick_Arena) -> pui.Picks {
	return {items = a.list[:], data = a, drop = proc(data: rawptr, _: []^pui.Quick_Pick_Item) {pick_arena_destroy((^Pick_Arena)(data))}}
}

File_Pick :: struct {
	using access: pui.Quick_Access_Item, // first field
	window:       int,
	is_history:   bool,
	symbol:       Maybe(platform.Text_Editor_Selection), // instead of the range that the user typed
}

@(private = "file")
SIDE_BUTTON := pui.Quick_Input_Button{icon_class = "codicon codicon-split-horizontal", tooltip = "Open to the Side"}
@(private = "file")
SIDE_BELOW_BUTTON := pui.Quick_Input_Button{icon_class = "codicon codicon-split-vertical", tooltip = "Open to the Bottom"}
@(private = "file")
REMOVE_BUTTON := pui.Quick_Input_Button{icon_class = "codicon codicon-close", tooltip = "Remove from Recently Opened"}
@(private = "file")
DIRTY_BUTTON := pui.Quick_Input_Button{icon_class = "dirty-anything codicon codicon-circle-filled", tooltip = "Remove from Recently Opened", always_visible = true}
@(private = "file")
file_buttons := [2][1]^pui.Quick_Input_Button{{&SIDE_BUTTON}, {&SIDE_BELOW_BUTTON}}
@(private = "file")
history_buttons := [2][2][2]^pui.Quick_Input_Button {
	{{&SIDE_BUTTON, &REMOVE_BUTTON}, {&SIDE_BUTTON, &DIRTY_BUTTON}},
	{{&SIDE_BELOW_BUTTON, &REMOVE_BUTTON}, {&SIDE_BELOW_BUTTON, &DIRTY_BUTTON}},
}

@(private = "file")
opens_below :: proc(w: ^wb.Workbench) -> int {
	return 1 if wb.sh_string(w, "workbench.editor.openSideBySideDirection", "right") == "down" else 0
}

@(private)
pick_separator :: proc(a: ^Pick_Arena, label: string16) {
	s := new(pui.Quick_Access_Item, a.list.allocator)
	s.type, s.label = .Separator, label
	append(&a.list, s)
}

@(private = "file")
file_pick_create :: proc(a: ^Pick_Arena, w: ^wb.Workbench, uri: base.Uri, label, description: string16, is_history := false) -> ^File_Pick {
	h := a.list.allocator
	p := new(File_Pick, h)
	p.window, p.is_history = w.id, is_history
	p.resource = base.uri_clone(uri, h)
	p.label, p.description = clone16(label, h), clone16(description, h)
	p.ignore_icons = true
	p.draw_icon = proc(item: ^pui.Quick_Pick_Item, el: ^dom.Element) {
		p := (^File_Pick)(item)
		if w := wb.application_get_window(p.window); w != nil do file_icon_draw(el, w, p.resource.? or_else {})
	}
	below := opens_below(w)
	p.buttons = file_buttons[below][:]
	if is_history {
		dirty := 0
		for input in w.editors.all_inputs(w.editors.data, temp()) {
			if other, ok := input.resource.?; ok && wb.editor_input_is_dirty(input) && same_uri(other, uri) do dirty = 1
		}
		p.buttons = history_buttons[below][dirty][:]
	}
	p.accept = proc(item: ^pui.Quick_Access_Item, mods: pui.Key_Mods, e: pui.Quick_Pick_Accept_Event) {accept((^File_Pick)(item), mods, e.in_background, false)}
	p.trigger = proc(item: ^pui.Quick_Access_Item, button: int, mods: pui.Key_Mods) -> pui.Trigger_Result {
		p := (^File_Pick)(item)
		if button == 0 {
			accept(p, mods, false, true)
			return .Close_Picker
		}
		if f := files_of_window(p.window); f != nil do file_history_remove(f.history, p.resource.?)
		return .Remove_Item
	}
	return p
}

@(private)
clone16 :: proc(s: string16, allocator := context.allocator) -> string16 {
	return string16(slice.clone(transmute([]u16)s, allocator))
}

@(private = "file")
accept :: proc(p: ^File_Pick, mods: pui.Key_Mods, in_background, to_side: bool) {
	w := wb.application_get_window(p.window)
	f := files_of(w)
	if f == nil do return
	range := p.symbol
	if range == nil do range = f.quick_open.range
	pinned := !wb.sh_bool(w, "workbench.editor.enablePreviewFromQuickOpen") || !wb.sh_bool(w, "workbench.editor.enablePreview", true)
	target := wb.Open_Editor_Target.Side_Group if to_side || mods.alt || pinned && mods.ctrl_cmd else wb.Open_Editor_Target.Active_Group
	options := platform.Text_Editor_Options{selection = range}
	options.preserve_focus = in_background
	options.pinned = mods.ctrl_cmd || mods.alt || pinned || in_background
	open_resource(w, p.resource.?, options, target)
}

// Opens an editor and reports what goes wrong.
@(private)
open_resource :: proc(w: ^wb.Workbench, uri: base.Uri, options := platform.Text_Editor_Options{}, target := wb.Open_Editor_Target.Active_Group) {
	report(w, w.editors.open(w.editors.data, {resource = uri, options = options}, target))
}

// Takes over the promise; its error becomes a notification.
@(private)
report :: proc(w: ^wb.Workbench, p: ^base.Promise($T)) {
	if p == nil do return
	defer base.promise_release(p)
	_ = base.promise_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, _: T, err: base.Error) {
		if w := wb.application_get_window(int(uintptr(data))); err != nil && w != nil do wb.sh_report(w, err)
	})
}

@(private = "file")
no_results :: proc(_: ^pui.Picker_Quick_Access_Provider, _: string) -> pui.Picks {
	a := pick_arena_create()
	p := new(pui.Quick_Access_Item, a.list.allocator)
	p.label = "No matching results"
	append(&a.list, p)
	return pick_arena_picks(a)
}

@(private = "file")
get_picks :: proc(p: ^pui.Picker_Quick_Access_Provider, original: string, _: ^base.Disposable_Store, token: base.Cancellation_Token, options: ^pui.Quick_Access_Run_Options) -> pui.Picks_Result {
	s := state_of(p)
	filter := original
	range: Maybe(platform.Text_Editor_Selection)
	if rest, place, ok := extract_range(original); ok do filter, range = rest, place
	// Only the place is another: the files stay as they are
	same := s.has_filter && s.original_filter != original && s.filter == filter && !s.in_symbols
	was_filtering := s.has_filter && s.filter != ""
	range_changed := s.range != range
	wb.sh_assign(&s.original_filter, original)
	s.range = range
	if same && range_changed do return nil
	defer {
		wb.sh_assign(&s.filter, filter)
		s.has_filter = true
	}

	if at := strings.last_index_byte(filter, '@'); at >= 0 && was_filtering {
		if uri, ok := s.active.?; ok && strings.index_byte(s.active_label, '@') < 0 {
			s.in_symbols = true
			return symbol_picks(s, uri, strings.trim_space(filter[at + 1:]), token)
		}
	}
	s.in_symbols = false

	w := s.w
	f := files_of(w)
	query := base.prepare_query(u16s(filter), heap())
	a := pick_arena_create()
	history := make([dynamic]base.Uri, temp())
	if wb.sh_bool(w, "search.quickOpen.includeHistory", true) do add_history(s, a, f.history, &query, &history)
	if len(query.normalized) == 0 {
		base.prepared_query_destroy(&query, heap())
		return pick_arena_picks(a)
	}
	additional := file_picks(f, filter, query, history[:], token)
	return pui.Fast_And_Slow_Picks{picks = pick_arena_picks(a), additional_picks = additional, merge_delay = MERGE_DELAY}
}

// "folder" of the resource as the user knows it.
@(private = "file")
folder_label :: proc(w: ^wb.Workbench, uri: base.Uri) -> string {
	if uri.scheme == base.SCHEMAS_UNTITLED do return ""
	folder := base.resources_dirname(uri, temp())
	if len(w.workspace.folders) == 1 && same_uri(folder, w.workspace.folders[0].uri) do return ""
	return platform.label_service_get_uri_label(w.services.labels, folder, {relative = true}, temp())
}

@(private = "file")
add_history :: proc(s: ^Quick_Open_State, a: ^Pick_Arena, history: ^File_History, query: ^base.Prepared_Query, shown: ^[dynamic]base.Uri) {
	w := s.w
	Found :: struct {
		pick: ^File_Pick,
		item: Scorable,
		rank: Item_Rank,
	}
	found := make([dynamic]Found, temp())
	h := a.list.allocator
	for uri in file_history_visible(history, temp()) {
		label, description := u16s(uri_name(uri)), u16s(folder_label(w, uri))
		if len(query.normalized) == 0 {
			append(&found, Found{pick = file_pick_create(a, w, uri, label, description, true)})
			continue
		}
		// The folders only count when the user types some
		item := Scorable{label = label}
		if query.contains_path_separator do item.description, item.path = description, u16s(base.uri_fs_path(uri, temp()))
		score := score_item_fuzzy(&s.scorer, item, query, false, h)
		if score.score == 0 do continue
		pick := file_pick_create(a, w, uri, label, description, true)
		pick.highlights = {label = score.label_match, description = score.description_match}
		append(&found, Found{pick, item, item_rank(item, score)})
	}
	if len(query.normalized) > 0 && wb.sh_string(w, "search.quickOpen.history.filterSortOrder", "default") != "recency" {
		context.user_ptr = query
		slice.stable_sort_by(found[:], proc(a, b: Found) -> bool {
			order := compare_item_ranks(a.rank, b.rank)
			if order == 0 do order = compare_scorables(a.item, b.item, (^base.Prepared_Query)(context.user_ptr))
			return order < 0
		})
	}
	for item, i in found {
		if i == 0 do pick_separator(a, "recently opened")
		append(&a.list, item.pick)
		append(shown, item.pick.resource.?)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// All files

@(private = "file")
Files_Request :: struct {
	window:    int,
	query:     base.Prepared_Query, // owned
	exclude:   []base.Uri, // owned; in the history already
	exact:     []string, // owned paths that the user may have typed
	is_absolute: bool, // only `exact` can be meant
	found:     []bool, // which of `exact` are files
	results:   ^base.Promise(^Index_Results),
	open:      int,
	token:     base.Cancellation_Token,
	out:       ^base.Promise(pui.Picks),
}

// Takes over the query.
@(private = "file")
file_picks :: proc(f: ^Files, filter: string, query: base.Prepared_Query, history: []base.Uri, token: base.Cancellation_Token) -> ^base.Promise(pui.Picks) {
	context.allocator = heap()
	w := f.w
	r := new(Files_Request)
	r.window, r.query, r.token = w.id, query, base.cancellation_token_retain(token)
	r.exclude = make([]base.Uri, len(history))
	for uri, i in history do r.exclude[i] = base.uri_clone(uri)
	r.out = base.promise_create(pui.Picks) // who waits for it takes over the picks
	out := base.promise_retain(r.out)

	exact := make([dynamic]string)
	typed := strings.trim_space(filter)
	if typed == "~" || strings.has_prefix(typed, "~/") do typed = strings.concatenate({base.home_folder(temp()), typed[1:]}, temp())
	if base.IS_WINDOWS do typed, _ = strings.replace_all(typed, "\\", "/", temp())
	if base.path_is_absolute(typed) {
		r.is_absolute = true
		append(&exact, strings.clone(typed))
	} else if strings.index_byte(typed, '/') >= 0 || strings.index_byte(typed, '.') >= 0 {
		// A file that the settings or an ignore file hide opens when its whole path is typed
		for folder in w.workspace.folders do if folder.uri.scheme == base.SCHEMAS_FILE {
			append(&exact, base.path_normalize(strings.concatenate({base.uri_fs_path(folder.uri, temp()), "/", typed}, temp())))
		}
	}
	r.exact = exact[:]
	r.found = make([]bool, len(exact))
	r.open = 1
	if len(r.exact) > 0 {
		r.open += 1
		base.job_run(r, proc(data: rawptr, _: ^base.Job) {
			r := (^Files_Request)(data)
			for path, i in r.exact do r.found[i] = disk_kind_of(path, true) == .File
		}, proc(data: rawptr, _: bool) {request_step((^Files_Request)(data))})
	}
	if !r.is_absolute {
		r.open += 1
		r.results = file_index_query(files_index(f), query.original, MAX_RESULTS, token)
		_ = base.promise_finally(r.results, r, proc(data: rawptr) {request_step((^Files_Request)(data))}, proc(data: rawptr) {request_step((^Files_Request)(data))})
	}
	request_step(r)
	return out
}

@(private = "file")
request_step :: proc(r: ^Files_Request) {
	r.open -= 1
	if r.open > 0 do return
	context.allocator = heap()
	w := wb.application_get_window(r.window)
	if files_of(w) == nil || base.cancellation_token_is_cancellation_requested(r.token) {
		base.promise_reject(r.out, base.cancellation_error())
	} else {
		base.promise_resolve(r.out, request_picks(r, w))
	}
	base.promise_release(r.results)
	base.prepared_query_destroy(&r.query)
	for uri in r.exclude do base.uri_destroy(uri)
	delete(r.exclude)
	for path in r.exact do delete(path)
	delete(r.exact)
	delete(r.found)
	base.cancellation_token_release(r.token)
	base.promise_release(r.out)
	free(r)
}

@(private = "file")
request_picks :: proc(r: ^Files_Request, w: ^wb.Workbench) -> pui.Picks {
	a := pick_arena_create()
	h := a.list.allocator
	s := &files_of(w).quick_open
	seen := make(map[string]struct{}, temp())
	key_of :: proc(uri: base.Uri) -> string {return base.resources_get_comparison_key(uri, allocator = context.temp_allocator)}
	for uri in r.exclude do seen[key_of(uri)] = {}

	results: ^Index_Results
	if r.results != nil && r.results.status == .Resolved do results = r.results.value
	title: string16 = "file results"
	if results != nil && results.incomplete do title = "file results (still looking for files)"
	add :: proc(a: ^Pick_Arena, s: ^Quick_Open_State, seen: ^map[string]struct{}, title: string16, uri: base.Uri, item: Scorable, query: ^base.Prepared_Query) {
		key := key_of(uri)
		if key in seen do return
		seen[key] = {}
		if len(a.list) == 0 do pick_separator(a, title)
		pick := file_pick_create(a, s.w, uri, item.label, item.description)
		score := score_item_fuzzy(&s.scorer, item, query, true, a.list.allocator)
		pick.highlights = {label = score.label_match, description = score.description_match}
		append(&a.list, pick)
	}
	for path, i in r.exact do if r.found[i] {
		uri := base.uri_file(path, h)
		add(a, s, &seen, title, uri, {u16s(uri_name(uri)), u16s(folder_label(w, uri)), u16s(path)}, &r.query)
	}
	if results != nil do for item in results.list do add(a, s, &seen, title, item.resource, {item.label, item.description, item.path}, &r.query)
	return pick_arena_picks(a)
}

// ---------------------------------------------------------------------------------------------------------------------
// "name@symbol"

@(private = "file")
Symbols_Request :: struct {
	window: int,
	filter: string, // owned
	uri:    base.Uri, // owned
	token:  base.Cancellation_Token,
	out:    ^base.Promise(pui.Picks_Answer),
}

@(private = "file")
symbol_picks :: proc(s: ^Quick_Open_State, uri: base.Uri, filter: string, token: base.Cancellation_Token) -> pui.Picks_Result {
	files := wb.editors_of(s.w).files
	r := new(Symbols_Request, heap())
	r^ = {s.w.id, strings.clone(filter, heap()), base.uri_clone(uri, heap()), base.cancellation_token_retain(token), nil}
	r.out = base.promise_create(pui.Picks_Answer)
	out := base.promise_retain(r.out)
	if !wb.text_files_can_open(files, uri) {
		symbols_message(r, "Symbols are only available in text files")
		return out
	}
	if s.symbols_of == nil || !same_uri(s.symbols_of.resource, uri) {
		old := s.symbols_of
		s.symbols_of = wb.text_file_acquire(files, uri)
		if old != nil do wb.text_file_release(old)
	}
	resolved := wb.text_file_resolve(s.symbols_of)
	defer base.promise_release(resolved)
	_ = base.promise_then(resolved, r, proc(data: rawptr, file: ^wb.Text_File, err: base.Error) {
		r := (^Symbols_Request)(data)
		w := wb.application_get_window(r.window)
		if files_of(w) == nil || base.cancellation_token_is_cancellation_requested(r.token) {
			symbols_fail(r)
			return
		}
		if err != nil || file == nil || file.model == nil {
			symbols_message(r, "Unable to open the file for its symbols")
			return
		}
		list := contrib.goto_symbol_quick_access_get_document_symbols(w.services, file.model, r.token)
		defer base.promise_release(list)
		_ = base.promise_then(list, r, symbols_arrived, proc(data: rawptr) {symbols_fail((^Symbols_Request)(data))})
	}, proc(data: rawptr) {symbols_fail((^Symbols_Request)(data))})
	return out
}

@(private = "file")
symbols_end :: proc(r: ^Symbols_Request) {
	delete(r.filter, heap())
	base.uri_destroy(r.uri, heap())
	base.cancellation_token_release(r.token)
	base.promise_release(r.out)
	free(r, heap())
}

@(private = "file")
symbols_fail :: proc(r: ^Symbols_Request) {
	base.promise_reject(r.out, base.cancellation_error())
	symbols_end(r)
}

@(private = "file")
symbols_message :: proc(r: ^Symbols_Request, text: string16) {
	a := pick_arena_create()
	p := new(pui.Quick_Access_Item, a.list.allocator)
	p.label = text
	append(&a.list, p)
	base.promise_resolve(r.out, pui.Picks_Answer(pick_arena_picks(a)))
	symbols_end(r)
}

@(private = "file")
symbols_arrived :: proc(data: rawptr, list: ^contrib.Goto_Symbol_List, err: base.Error) {
	r := (^Symbols_Request)(data)
	w := wb.application_get_window(r.window)
	if err != nil || list == nil || files_of(w) == nil || base.cancellation_token_is_cancellation_requested(r.token) {
		symbols_fail(r)
		return
	}
	if len(list.symbols) == 0 {
		symbols_message(r, "No symbols in this file")
		return
	}
	query := base.prepare_query(u16s(r.filter), temp())
	a := pick_arena_create()
	a.inner = contrib.goto_symbol_quick_access_get_symbol_picks(list.symbols, &query, r.uri, .None, base.resources_basename(r.uri))
	for item in a.inner.items {
		source := (^contrib.Goto_Symbol_Item)(item)
		pick := file_pick_create(a, w, r.uri, "", "")
		buttons, uri := pick.buttons, pick.resource
		pick.item = source.item
		if source.type == .Separator {
			append(&a.list, pick)
			continue
		}
		pick.buttons, pick.resource = buttons, uri
		if range, ok := source.range.?; ok {
			pick.symbol = platform.Text_Editor_Selection{range.selection.start_line_number, range.selection.start_column, nil, nil}
		} else {
			// The message that nothing matches
			pick.accept, pick.trigger, pick.buttons = nil, nil, nil
		}
		append(&a.list, pick)
	}
	base.promise_resolve(r.out, pui.Picks_Answer(pick_arena_picks(a)))
	symbols_end(r)
}
