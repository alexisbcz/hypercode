// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{debugQuickAccess,debugSessionPicker,
// debugConsoleQuickAccess}.ts (MIT).
// "debug ": the launch configurations by name. And the lists of the running sessions.
package wb_debug

import "core:fmt"
import "core:mem"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private)
QUICK_ACCESS_PREFIX :: "debug "

@(private = "file")
Provider :: struct {
	using picker: platform_ui.Picker_Quick_Access_Provider, // first field
	w:            ^wb.Workbench,
}

@(private = "file")
Pick :: struct {
	using access: platform_ui.Quick_Access_Item, // first field
	window:       int,
	folder, name: string, // in the arena; name "" = add a configuration
}

@(private = "file")
CONFIGURE := platform_ui.Quick_Input_Button{icon_class = "codicon codicon-gear", tooltip = "Configure Launch Configuration"}
@(private = "file")
BUTTONS := [?]^platform_ui.Quick_Input_Button{&CONFIGURE}
@(private = "file")
HELP := [?]platform_ui.Quick_Access_Help{{description = "Start Debugging", command_id = "workbench.action.debug.selectandstart"}}

@(private)
quick_access_register :: proc() {
	wb.register_disposable(platform_ui.quick_access_register_provider({
		prefix = QUICK_ACCESS_PREFIX, placeholder = "Type the name of a launch configuration to run.", help_entries = HELP[:], context_key = "inLaunchConfigurationsPicker",
		create = proc(services: ^platform.Services) -> platform_ui.Quick_Access_Provider {
			p := wb.sh_new(Provider)
			p.prefix, p.w = QUICK_ACCESS_PREFIX, wb.workbench_of(services)
			p.get_picks = get_picks
			return platform_ui.picker_quick_access_provider(p, proc(data: rawptr) {free(data, heap())})
		},
	}))
}

@(private = "file")
separator :: proc(list: ^[dynamic]^platform_ui.Quick_Pick_Item, label: string) {
	append(list, new_clone(platform_ui.Quick_Access_Item{item = {type = .Separator, label = base.string_to_utf16(label, list.allocator)}}, list.allocator))
}

@(private = "file")
get_picks :: proc(p: ^platform_ui.Picker_Quick_Access_Provider, filter: string, _: ^base.Disposable_Store, _: base.Cancellation_Token, _: ^platform_ui.Quick_Access_Run_Options) -> platform_ui.Picks_Result {
	w := (^Provider)(p).w
	d := debug_of(w)
	h := heap()
	arena := wb.sh_new(mem.Dynamic_Arena)
	mem.dynamic_arena_init(arena, h, h)
	a := mem.dynamic_arena_allocator(arena)
	list := make([dynamic]^platform_ui.Quick_Pick_Item, a)
	filter16 := text16(filter)
	if d != nil {
		several := len(w.workspace.folders) > 1
		chosen := selected_launch(d)
		for e in all_entries(d) do if e.launch == chosen && e.name == d.selected_name {
			at := len(list)
			separator(&list, "Most Recent")
			if !add(&list, w, e.launch, e.name, several, filter16) do resize(&list, at)
			break
		}
		group, first := "", true
		for e in all_entries(d) {
			if e.launch == chosen && e.name == d.selected_name do continue
			at := len(list)
			if first || e.group != group do separator(&list, "launch.json" if first else "")
			if !add(&list, w, e.launch, e.name, several, filter16) {
				resize(&list, at)
				continue
			}
			first, group = false, e.group
		}
		at := len(list)
		separator(&list, "configure")
		found := false
		for l in d.launches do if l.folder != "" || len(d.launches) == 1 do if add(&list, w, l, "", several, filter16) do found = true
		if !found do resize(&list, at)
	}
	if len(list) == 0 do append(&list, new_clone(platform_ui.Quick_Access_Item{item = {label = "No matching launch configurations"}}, a))
	return platform_ui.Picks{items = list[:], data = arena, drop = proc(data: rawptr, _: []^platform_ui.Quick_Pick_Item) {
		arena := (^mem.Dynamic_Arena)(data)
		mem.dynamic_arena_destroy(arena)
		free(arena, heap())
	}}
}

@(private = "file")
add :: proc(list: ^[dynamic]^platform_ui.Quick_Pick_Item, w: ^wb.Workbench, l: ^Launch, name: string, several: bool, filter: string16) -> bool {
	a := list.allocator
	folder := launch_folder(l)
	where_ := folder.name if folder != nil && several else ""
	text := one_line(name, 300)
	if name == "" do text = fmt.tprintf("Add Config (%s)...", where_) if where_ != "" else "Add Configuration..."
	label := base.string_to_utf16(text, a)
	matches, ok := base.matches_fuzzy(filter, label, true, a)
	if !ok && len(filter) > 0 do return false
	pick := new(Pick, a)
	pick.label, pick.highlights.label = label, matches
	pick.description = base.string_to_utf16(where_, a)
	pick.window = w.id
	pick.folder, pick.name = strings.clone(l.folder, a), strings.clone(name, a)
	if name != "" do pick.buttons = BUTTONS[:]
	pick.accept = proc(item: ^platform_ui.Quick_Access_Item, _: platform_ui.Key_Mods, _: platform_ui.Quick_Pick_Accept_Event) {
		p := (^Pick)(item)
		d := debug_of(wb.application_get_window(p.window))
		if d == nil do return
		l := launch_by_folder(d, p.folder)
		if l == nil do return
		if p.name == "" {
			add_configuration(d, l)
			return
		}
		select_configuration(d, l, p.name)
		start_debugging(d, {folder = p.folder, name = p.name, by_user = true})
	}
	pick.trigger = proc(item: ^platform_ui.Quick_Access_Item, _: int, _: platform_ui.Key_Mods) -> platform_ui.Trigger_Result {
		p := (^Pick)(item)
		if d := debug_of(wb.application_get_window(p.window)); d != nil do open_launch_file(d, launch_by_folder(d, p.folder), p.name)
		return platform_ui.Trigger_Action.Close_Picker
	}
	append(list, pick)
	return true
}

// Chooses a session, whose console then shows.
@(private)
session_pick :: proc(d: ^Debug, show_console: bool) {
	list := pick_list_create()
	for s in live_sessions(d) {
		parent := get_session(s.parent)
		if parent == nil do pick_list_separator(list, "")
		// A session that lives in the row of its parent stands for it
		covered := false
		for other in live_sessions(d) do if other.parent == s.handle && other.compact do covered = true
		if covered do continue
		pick_list_add(list, s.id, one_line(session_label(s), 200), one_line(session_label(parent), 200) if parent != nil && !s.compact else "")
	}
	pick_list_separator(list, "")
	pick_list_add(list, "+", "$(plus) Start a New Debug Session")
	pick_show(d.w, list, {placeholder = "Search debug sessions by name"}, rawptr(uintptr(show_console)), proc(data: rawptr, w: ^wb.Workbench, item: ^Pick_Item) {
		d := debug_of(w)
		if d == nil || item == nil do return
		if item.id == "+" {
			wb.quick_access_open(w, QUICK_ACCESS_PREFIX)
			return
		}
		s := session_by_id(d, item.id)
		if s == nil do return
		focus(d, nil, nil, s, {explicit = true})
		if data != nil && !wb.views_is_view_visible(w, REPL_VIEW) do wb.views_open_view(w, REPL_VIEW, true)
	})
}
