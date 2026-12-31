// The command palette, the list of views, the help of quick open, and the lists of recent files and open windows.
// Behaviour follows vscode/src/vs/workbench/contrib/quickaccess/browser/{commandsQuickAccess,viewQuickAccess}.ts and
// vscode/src/vs/workbench/browser/actions/windowActions.ts (MIT).
package workbench

import "core:mem"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import "hc:platform"
import "hc:platform_ui"

// Brings up quick open with a text; its prefix decides what it lists.
quick_access_open :: proc(w: ^Workbench, value := "", options := platform_ui.Quick_Access_Options{}) {
	platform_ui.quick_access_show(platform_ui.quick_input_service_quick_access(w.ui.quick_input), value, options)
}

@(private)
register_quick_access :: proc() {
	commands_help := [?]platform_ui.Quick_Access_Help{{description = "Show and Run Commands", command_id = "workbench.action.showCommands", command_center_order = 20}}
	register_disposable(platform_ui.quick_access_register_provider({
		prefix = platform_ui.COMMANDS_QUICK_ACCESS_PREFIX, placeholder = "Type the name of a command to run.", help_entries = commands_help[:], context_key = "inCommandsPicker",
		create = proc(services: ^platform.Services) -> platform_ui.Quick_Access_Provider {
			p := sh_new(platform_ui.Commands_Quick_Access_Provider)
			platform_ui.commands_quick_access_provider_init(p, services)
			p.get_command_picks = command_picks
			return platform_ui.picker_quick_access_provider(p, proc(data: rawptr) {
				p := (^platform_ui.Commands_Quick_Access_Provider)(data)
				platform_ui.commands_quick_access_provider_deinit(p)
				free(p, sh_heap())
			})
		},
	}))
	views_help := [?]platform_ui.Quick_Access_Help{{description = "Open View", command_id = "workbench.action.openView"}}
	register_disposable(platform_ui.quick_access_register_provider({
		prefix = "view ", placeholder = "Type the name of a view to open.", help_entries = views_help[:], context_key = "inViewsPicker",
		create = proc(services: ^platform.Services) -> platform_ui.Quick_Access_Provider {
			p := sh_new(View_Provider)
			p.prefix, p.w = "view ", workbench_of(services)
			p.options.can_accept_in_background = true
			p.get_picks = view_picks
			return platform_ui.picker_quick_access_provider(p, proc(data: rawptr) {free(data, sh_heap())})
		},
	}))
	help := [?]platform_ui.Quick_Access_Help{{description = "Show all Quick Access Providers", command_id = "workbench.action.quickOpen"}}
	register_disposable(platform_ui.quick_access_register_provider({
		prefix = platform_ui.HELP_QUICK_ACCESS_PREFIX, placeholder = "Type '?' to get help on the actions you can take from here.", help_entries = help[:],
		create = platform_ui.help_quick_access_provider_create,
	}))
}

// The items of one answer live in one arena.
@(private = "file")
Picks_Arena :: struct {
	arena: mem.Dynamic_Arena,
	list:  [dynamic]^platform_ui.Quick_Pick_Item,
}

@(private = "file")
arena_create :: proc() -> ^Picks_Arena {
	a := sh_new(Picks_Arena)
	mem.dynamic_arena_init(&a.arena, sh_heap(), sh_heap())
	a.list.allocator = mem.dynamic_arena_allocator(&a.arena)
	return a
}

@(private = "file")
arena_picks :: proc(a: ^Picks_Arena) -> platform_ui.Picks {
	return {items = a.list[:], data = a, drop = proc(data: rawptr, _: []^platform_ui.Quick_Pick_Item) {
		a := (^Picks_Arena)(data)
		mem.dynamic_arena_destroy(&a.arena)
		free(a, sh_heap())
	}}
}

// Every command of the palette that is enabled where the focus was, once.
@(private = "file")
command_picks :: proc(p: ^platform_ui.Commands_Quick_Access_Provider, _: base.Cancellation_Token) -> ^base.Promise(platform_ui.Picks) {
	services := p.services
	a := arena_create()
	h := a.list.allocator
	keys := services.context_keys
	// The commands of an editor depend on the keys of that editor
	if w := workbench_of(services); w != nil && w.editors.active_code_editor != nil {
		if editor := w.editors.active_code_editor(w.editors.data); editor != nil do keys = editor.context_key_service
	}
	seen := make(map[string]bool, context.temp_allocator)
	for item in platform.get_enabled_menu_items(platform.MENU_COMMAND_PALETTE, keys, context.temp_allocator) {
		c := item.command
		if c.id in seen do continue
		seen[c.id] = true
		title := without_mnemonic(c.title.value)
		label := joined(c.category.value, ": ", title) if c.category.value != "" else title
		pick := new(platform_ui.Command_Quick_Pick, h)
		pick.command_id = strings.clone(c.id, h)
		pick.label = base.string_to_utf16(label, h)
		pick.command_category = strings.clone(c.category.value, h)
		if c.metadata != nil do pick.command_description = {value = strings.clone(c.metadata.description, h)}
		append(&a.list, pick)
	}
	return base.promise_resolved(arena_picks(a))
}

// ---------------------------------------------------------------------------------------------------------------------
// Views

@(private = "file")
View_Provider :: struct {
	using picker: platform_ui.Picker_Quick_Access_Provider, // first field
	w:            ^Workbench,
}

@(private = "file")
View_Pick :: struct {
	using access: platform_ui.Quick_Access_Item, // first field
	window:       int,
	view:         string,
	container:    string, // instead of a view
}

@(private = "file")
view_picks :: proc(p: ^platform_ui.Picker_Quick_Access_Provider, filter: string, _: ^base.Disposable_Store, _: base.Cancellation_Token, _: ^platform_ui.Quick_Access_Run_Options) -> platform_ui.Picks_Result {
	w := (^View_Provider)(p).w
	a := arena_create()
	filter16 := base.string_to_utf16(filter, context.temp_allocator)
	titles := [View_Container_Location]string16{.Side_Bar = "Side Bar", .Panel = "Panel", .Auxiliary_Bar = "Secondary Side Bar"}
	for location in View_Container_Location {
		first := true
		for c in w.views.containers do if c.location == location {
			add :: proc(a: ^Picks_Arena, w: ^Workbench, filter: string16, label, description, view, container: string, group: string16, first: ^bool) {
				h := a.list.allocator
				label16 := base.string_to_utf16(label, h)
				matches, ok := base.matches_fuzzy(filter, label16, true, h)
				if !ok && len(filter) > 0 do return
				if first^ {
					separator := new(platform_ui.Quick_Access_Item, h)
					separator.type, separator.label = .Separator, group
					append(&a.list, separator)
					first^ = false
				}
				pick := new(View_Pick, h)
				pick.label, pick.highlights.label = label16, matches
				pick.description = base.string_to_utf16(description, h)
				pick.window, pick.view, pick.container = w.id, strings.clone(view, h), strings.clone(container, h)
				pick.accept = proc(item: ^platform_ui.Quick_Access_Item, _: platform_ui.Key_Mods, _: platform_ui.Quick_Pick_Accept_Event) {
					pick := (^View_Pick)(item)
					w := application_get_window(pick.window)
					if w == nil do return
					if pick.view != "" do views_open_view(w, pick.view, true)
					else do views_open_container(w, pick.container, true)
				}
				append(&a.list, pick)
			}
			shown := 0
			for v in c.views do if v.available && !v.hidden {
				shown += 1
				add(a, w, filter16, v.descriptor.name, "" if v.descriptor.name == container_title(c) else container_title(c), v.descriptor.id, "", titles[location], &first)
			}
			if shown == 0 && !c.descriptor.hide_if_empty do add(a, w, filter16, container_title(c), "", "", c.descriptor.id, titles[location], &first)
		}
	}
	return arena_picks(a)
}

// ---------------------------------------------------------------------------------------------------------------------
// Recent files and folders, open windows

@(private = "file")
List_Pick :: struct {
	using item: platform_ui.Quick_Pick_Item, // first field
	path:       string,
	target:     int, // a window
	is_window:  bool,
	is_folder:  bool, // of the workspace, to remove
}

@(private = "file")
List_Picker :: struct {
	window: int,
	picker: ^platform_ui.Quick_Pick,
	arena:  ^Picks_Arena,
	store:  base.Disposable_Store,
}

@(private = "file")
REMOVE_RECENT := platform_ui.Quick_Input_Button{icon_class = "codicon codicon-close", tooltip = "Remove from Recently Opened"}
@(private = "file")
REMOVE_RECENT_LIST := [?]^platform_ui.Quick_Input_Button{&REMOVE_RECENT}
@(private = "file")
CLOSE_WINDOW := platform_ui.Quick_Input_Button{icon_class = "codicon codicon-close", tooltip = "Close Window"}
@(private = "file")
CLOSE_WINDOW_LIST := [?]^platform_ui.Quick_Input_Button{&CLOSE_WINDOW}

@(private)
show_recents :: proc(w: ^Workbench) {
	l := list_create(w, "Select to open (hold ⌘-key to force new window or ⌥-key for same window)" when ODIN_OS == .Darwin else "Select to open (hold Ctrl-key to force new window or Alt-key for same window)")
	titles := [2]string16{"folders & workspaces", "files"}
	h := l.arena.list.allocator
	for title, part in titles {
		first := true
		for r in w.app.recents.list do if (r.kind == .File) == (part == 1) {
			if first {
				separator := new(List_Pick, h)
				separator.type, separator.label = .Separator, title
				append(&l.arena.list, separator)
				first = false
			}
			pick := new(List_Pick, h)
			pick.path = strings.clone(r.path, h)
			pick.label = base.string_to_utf16(base.path_basename(r.path), h)
			pick.description = base.string_to_utf16(short_path(w.app, base.path_dirname(r.path)), h)
			pick.icon_class = "codicon codicon-file" if r.kind == .File else "codicon codicon-folder"
			pick.buttons, pick.ignore_icons = REMOVE_RECENT_LIST[:], true
			append(&l.arena.list, pick)
		}
	}
	list_show(l)
}

@(private)
show_windows :: proc(w: ^Workbench) {
	l := list_create(w, "Select a window to switch to")
	h := l.arena.list.allocator
	active: ^platform_ui.Quick_Pick_Item
	for x in w.app.windows do if !x.closing && x.window != nil {
		pick := new(List_Pick, h)
		pick.is_window, pick.target = true, x.id
		title := window_title_expand(x, sh_string(x, "window.title", DEFAULT_WINDOW_TITLE), context.temp_allocator)
		pick.label = base.string_to_utf16(title if title != "" else APPLICATION_NAME, h)
		pick.description = "Current Window" if x == w else ""
		pick.buttons, pick.ignore_icons = CLOSE_WINDOW_LIST[:], true
		append(&l.arena.list, pick)
		if x != w && active == nil do active = pick
	}
	list_show(l)
	if active != nil do platform_ui.quick_pick_set_active_items(l.picker, {active})
}

@(private)
pick_folder_to_remove :: proc(w: ^Workbench) {
	l := list_create(w, "Select folder to remove from the workspace")
	h := l.arena.list.allocator
	for f in w.workspace.folders {
		pick := new(List_Pick, h)
		pick.is_folder = true
		pick.path = base.uri_fs_path(f.uri, allocator = h)
		pick.label = base.string_to_utf16(f.name, h)
		pick.description = base.string_to_utf16(short_path(w.app, base.path_dirname(pick.path)), h)
		pick.icon_class, pick.ignore_icons = "codicon codicon-folder", true
		append(&l.arena.list, pick)
	}
	list_show(l)
}

@(private = "file")
list_create :: proc(w: ^Workbench, placeholder: string) -> ^List_Picker {
	l := sh_new(List_Picker)
	l.window, l.arena = w.id, arena_create()
	l.store.items.allocator = sh_heap()
	l.picker = platform_ui.quick_pick_create(w.ui.quick_input)
	l.picker.placeholder, l.picker.match_on_description = placeholder, true
	return l
}

@(private = "file")
list_show :: proc(l: ^List_Picker) {
	platform_ui.quick_pick_set_items(l.picker, l.arena.list[:])
	base.store_add(&l.store, base.subscribe(&l.picker.on_did_accept, l, proc(data: rawptr, _: platform_ui.Quick_Pick_Accept_Event) {
		l := (^List_Picker)(data)
		mods := platform_ui.quick_pick_key_mods(l.picker)
		if len(l.picker.selected_items) > 0 {
			pick := (^List_Pick)(l.picker.selected_items[0])
			if pick.is_folder {
				if w := application_get_window(l.window); w != nil do base.promise_release(workspace_remove_folders(w, {pick.path}))
			} else if pick.is_window {
				if w := application_get_window(pick.target); w != nil do window_focus(w)
			} else do application_open_paths({{path = pick.path}}, {window = l.window, new_window = mods.ctrl_cmd, reuse_window = mods.alt})
		}
		platform_ui.quick_input_hide(l.picker)
	}))
	base.store_add(&l.store, base.subscribe(&l.picker.on_did_trigger_item_button, l, proc(data: rawptr, e: platform_ui.Quick_Pick_Item_Button_Event) {
		l := (^List_Picker)(data)
		pick := (^List_Pick)(e.item)
		if pick.is_window {
			if w := application_get_window(pick.target); w != nil do base.promise_release(workbench_close(w, .Close))
		} else do recents_remove(the_application.recents, pick.path)
		platform_ui.quick_pick_remove_item(l.picker, pick)
	}))
	base.store_add(&l.store, base.subscribe(&l.picker.on_did_hide, l, proc(data: rawptr, _: platform_ui.Quick_Input_Hide_Reason) {
		l := (^List_Picker)(data)
		base.store_destroy(&l.store)
		platform_ui.quick_input_destroy(l.picker)
		picks := arena_picks(l.arena)
		picks.drop(picks.data, picks.items)
		free(l, sh_heap())
	}))
	platform_ui.quick_input_show(l.picker)
}
