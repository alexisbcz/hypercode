// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/terminalContrib/links/browser/{terminalLinkManager,terminalLinkOpeners,terminalLinkQuickpick}.ts (MIT)
// What happens with a link of a terminal: files, folders, words to search for and URLs.
package wb_terminal

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:gfx"
import "hc:platform"
import "hc:platform_ui"
import "hc:terminal"
import wb "hc:workbench"

// A word whose file is still being looked up. Tried again when the session checked more paths.
@(private)
Pending_Search :: struct {
	instance: int,
	text:     string, // owned
	context_line: string, // owned
	tries:    int,
}

@(private)
search_link_drop :: proc(t: ^Terminals) {
	if t.search_link == nil do return
	wb.sh_drop(t.search_link.text)
	wb.sh_drop(t.search_link.context_line)
	free(t.search_link, wb.sh_heap())
	t.search_link = nil
}

@(private)
link_open :: proc(i: ^Instance, link: ^terminal.Link, mods: gfx.Modifiers) {
	t := i.t
	w := t.w
	search_link_drop(t)
	switch link.type {
	case .Local_File: open_file(w, link)
	case .Local_Folder_In_Workspace: wb.run_command_by_id(w, "revealInExplorer", base.Js_Value(base.uri_to_string(link.uri, allocator = context.temp_allocator)))
	case .Local_Folder_Outside_Workspace: wb.application_open_paths({{path = base.uri_fs_path(link.uri, context.temp_allocator)}}, {window = w.id, new_window = true})
	case .Search:
		if resolve_search(i, link) do return
		p := wb.sh_new(Pending_Search)
		p^ = {i.id, wb.sh_clone(link.text), wb.sh_clone(link.context_line), 0}
		t.search_link = p
	case .Url: open_url(i, link.text)
	case .External: // no provider is registered
	}
}

@(private = "file")
open_file :: proc(w: ^wb.Workbench, link: ^terminal.Link) {
	options: platform.Text_Editor_Options
	if s, ok := link.selection.?; ok {
		selection := platform.Text_Editor_Selection{start_line_number = s.line, start_column = max(s.column, 1), end_line_number = s.end_line, end_column = s.end_column}
		options.selection = selection
	}
	options.pinned = true
	base.promise_release(w.editors.open(w.editors.data, {resource = link.uri, options = options}, .Active_Group))
}

// False: some paths are not known yet.
@(private = "file")
resolve_search :: proc(i: ^Instance, link: ^terminal.Link) -> bool {
	w := i.t.w
	names := make([]string, len(w.workspace.folders), context.temp_allocator)
	for f, index in w.workspace.folders do names[index] = f.name
	target, query, status := terminal.link_resolve_search(i.session, link, names, context.temp_allocator)
	switch status {
	case .Pending: return false
	case .Found:
		#partial switch target.type {
		case .Local_File: open_file(w, &target)
		case .Local_Folder_In_Workspace, .Local_Folder_Outside_Workspace: link_open(i, &target, {})
		}
	case .Not_Found: wb.quick_access_open(w, query)
	}
	return true
}

@(private)
search_link_checked :: proc(i: ^Instance) {
	p := i.t.search_link
	if p == nil || p.instance != i.id do return
	p.tries += 1
	link := terminal.Link{type = .Search, text = p.text, context_line = p.context_line}
	if resolve_search(i, &link) do search_link_drop(i.t)
	else if p.tries > 20 {
		wb.quick_access_open(i.t.w, p.text)
		search_link_drop(i.t)
	}
}

@(private = "file")
scheme_of :: proc(url: string) -> string {
	colon := strings.index_byte(url, ':')
	if colon <= 0 do return ""
	for c, i in url[:colon] do switch c {
	case 'a' ..= 'z', 'A' ..= 'Z':
	case '0' ..= '9', '+', '-', '.': if i == 0 do return ""
	case: return ""
	}
	return strings.to_lower(url[:colon], context.temp_allocator)
}

// A scheme that is not allowed yet needs the consent of the user: it may start another application.
@(private = "file")
open_url :: proc(i: ^Instance, url: string) {
	w := i.t.w
	KEY :: PREFIX + "allowedLinkSchemes"
	scheme := scheme_of(url)
	allowed := js_strings(platform.configuration_service_get_value(w.services.configuration, KEY))
	if scheme == "" || contains_string(allowed, scheme) {
		open_now(w, url)
		return
	}
	Question :: struct {
		window:      int,
		url, scheme: string, // owned
	}
	q := wb.sh_new(Question)
	q^ = {w.id, wb.sh_clone(url), wb.sh_clone(scheme)}
	choices := [2]platform.Prompt_Choice {
		{label = fmt.tprintf("Allow %s", scheme), data = q, run = proc(data: rawptr) {
			q := (^Question)(data)
			window := wb.application_get_window(q.window)
			if window == nil do return
			schemes := js_strings(platform.configuration_service_get_value(window.services.configuration, KEY))
			list := base.js_array_create(context.temp_allocator)
			for s in schemes do append(&list.items, base.Js_Value(s))
			append(&list.items, base.Js_Value(q.scheme))
			wb.setting_update(window, KEY, list)
			open_now(window, q.url)
		}},
		{label = "Open Once", data = q, run = proc(data: rawptr) {
			q := (^Question)(data)
			if window := wb.application_get_window(q.window); window != nil do open_now(window, q.url)
		}},
	}
	notification := w.services.notification
	_ = notification.prompt(
		notification.data, .Warning, fmt.tprintf("Opening URIs can be insecure, do you want to allow opening links with the scheme %s? The link is: %s", scheme, url),
		choices[:], {}, q, proc(data: rawptr) {
			q := (^Question)(data)
			wb.sh_drop(q.url)
			wb.sh_drop(q.scheme)
			free(q, wb.sh_heap())
		},
	)
}

@(private = "file")
open_now :: proc(w: ^wb.Workbench, url: string) {
	base.promise_release(platform.opener_service_open(w.services.opener, url, {from_user_gesture = true, allow_contributed_openers = true}))
}

// "Open Last Local File Link", "Open Last URL Link".
@(private)
open_recent_link :: proc(i: ^Instance, url: bool) {
	if i.session == nil do return
	types := [?]terminal.Link_Type{.Local_File, .Local_Folder_In_Workspace, .Local_Folder_Outside_Workspace}
	if url {
		if link, ok, _ := terminal.session_recent_link(i.session, .Url); ok do link_open(i, link, {})
		return
	}
	for type in types {
		link, ok, _ := terminal.session_recent_link(i.session, type)
		if !ok do continue
		link_open(i, link, {})
		return
	}
}

@(private = "file")
Detected :: struct {
	instance: int,
	arena:    mem.Dynamic_Arena,
	links:    []terminal.Link,
}

// The picker over everything on the screen and in the last 1000 rows that looks like a link.
@(private)
pick_detected_link :: proc(i: ^Instance) {
	if i.session == nil do return
	d := wb.sh_new(Detected)
	h := wb.sh_heap()
	mem.dynamic_arena_init(&d.arena, h, h)
	d.instance = i.id
	total := terminal.grid_total_rows(i.session)
	d.links, _ = terminal.session_links_in_rows(i.session, max(total - 1000, 0), total - 1, mem.dynamic_arena_allocator(&d.arena))
	l := pick_list_create()
	groups := [?]struct {title: string, types: []terminal.Link_Type}{
		{"url", {.Url}}, {"file", {.Local_File}}, {"folder", {.Local_Folder_In_Workspace, .Local_Folder_Outside_Workspace}}, {"workspace search", {.Search}},
	}
	for g in groups {
		first := true
		seen := make(map[string]struct{}, context.temp_allocator)
		for link, index in d.links {
			if !slice.contains(g.types, link.type) || link.text in seen do continue
			seen[link.text] = {}
			if len(seen) > 100 do break
			if first do pick_list_separator(l, g.title)
			first = false
			pick_list_add(l, wb.sh_int(index), link.text, link.label)
		}
	}
	if len(l.items) == 0 {
		pick_list_destroy(l)
		detected_free(d)
		platform.notification_service_info(i.t.w.services.notification, "No links were found in this terminal.")
		return
	}
	pick_show(i.t.w, l, {placeholder = "Select the link to open, type to filter all links", sort_by_label = false}, d, proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
		d := (^Detected)(data)
		instance := instance_from_id(terminals_of(w), d.instance)
		if item == nil || instance == nil || instance.session == nil do return
		index := parse_id(item.id)
		if index >= 0 && index < len(d.links) do link_open(instance, &d.links[index], {})
	}, proc(data: rawptr) {detected_free((^Detected)(data))})
}

@(private = "file")
detected_free :: proc(d: ^Detected) {
	mem.dynamic_arena_destroy(&d.arena)
	free(d, wb.sh_heap())
}
