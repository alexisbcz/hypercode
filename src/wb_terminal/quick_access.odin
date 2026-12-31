// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/terminalContrib/quickAccess/browser/terminalQuickAccess.ts (MIT)
// "term ": all terminals by name.
package wb_terminal

import "core:fmt"
import "core:mem"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private)
QUICK_ACCESS_PREFIX :: "term "

@(private = "file")
Provider :: struct {
	using picker: platform_ui.Picker_Quick_Access_Provider, // first field
	w:            ^wb.Workbench,
}

@(private = "file")
Terminal_Pick :: struct {
	using access: platform_ui.Quick_Access_Item, // first field
	window:       int,
	terminal:     int, // id of the instance
	profile:      bool, // of "Create New Terminal With Profile..."
}

@(private = "file")
RENAME := platform_ui.Quick_Input_Button{icon_class = "codicon codicon-gear", tooltip = "Rename Terminal"}
@(private = "file")
KILL := platform_ui.Quick_Input_Button{icon_class = "codicon codicon-trash", tooltip = "Kill Terminal"}
@(private = "file")
BUTTONS := [?]^platform_ui.Quick_Input_Button{&RENAME, &KILL}
@(private = "file")
HELP := [?]platform_ui.Quick_Access_Help{{description = "Show All Opened Terminals", command_id = A + "quickOpenTerm"}}

@(private)
register_terminal_quick_access :: proc() {
	wb.register_disposable(platform_ui.quick_access_register_provider({
		prefix = QUICK_ACCESS_PREFIX, placeholder = "Type the name of a terminal to open.", help_entries = HELP[:], context_key = "inTerminalPicker",
		create = proc(services: ^platform.Services) -> platform_ui.Quick_Access_Provider {
			p := wb.sh_new(Provider)
			p.prefix, p.w = QUICK_ACCESS_PREFIX, wb.workbench_of(services)
			p.options.can_accept_in_background = true
			p.get_picks = get_picks
			return platform_ui.picker_quick_access_provider(p, proc(data: rawptr) {free(data, wb.sh_heap())})
		},
	}))
}

@(private = "file")
get_picks :: proc(p: ^platform_ui.Picker_Quick_Access_Provider, filter: string, _: ^base.Disposable_Store, _: base.Cancellation_Token, _: ^platform_ui.Quick_Access_Run_Options) -> platform_ui.Picks_Result {
	w := (^Provider)(p).w
	t := terminals_of(w)
	h := wb.sh_heap()
	arena := wb.sh_new(mem.Dynamic_Arena)
	mem.dynamic_arena_init(arena, h, h)
	a := mem.dynamic_arena_allocator(arena)
	list := make([dynamic]^platform_ui.Quick_Pick_Item, a)
	filter16 := text16(filter)
	if t != nil {
		restore_layout(t)
		for g, index in t.groups do for i, pane in g.instances {
			add(&list, i, fmt.tprintf("%d.%d: ", index + 1, pane + 1) if len(g.instances) > 1 else fmt.tprintf("%d: ", index + 1), filter16)
		}
		for i in t.instances do if i.editor != nil do add(&list, i, "", filter16)
	}
	if len(list) > 0 do append(&list, new_clone(platform_ui.Quick_Access_Item{item = {type = .Separator}}, a))
	for title, index in ([2]string{"$(plus) Create New Terminal", "$(plus) Create New Terminal With Profile..."}) {
		item := new(Terminal_Pick, a)
		item.window, item.profile = w.id, index == 1
		item.label = base.string_to_utf16(title, a)
		item.accept = proc(item: ^platform_ui.Quick_Access_Item, _: platform_ui.Key_Mods, _: platform_ui.Quick_Pick_Accept_Event) {
			pick := (^Terminal_Pick)(item)
			if window := wb.application_get_window(pick.window); window != nil do wb.run_command_by_id(window, T + "newWithProfile" if pick.profile else T + "new")
		}
		append(&list, item)
	}
	return platform_ui.Picks{items = list[:], data = arena, drop = proc(data: rawptr, _: []^platform_ui.Quick_Pick_Item) {
		arena := (^mem.Dynamic_Arena)(data)
		mem.dynamic_arena_destroy(arena)
		free(arena, wb.sh_heap())
	}}
}

@(private = "file")
add :: proc(list: ^[dynamic]^platform_ui.Quick_Pick_Item, i: ^Instance, prefix: string, filter: string16) {
	a := list.allocator
	label := base.string_to_utf16(strings.concatenate({"$(", instance_icon(i).id, ") ", prefix, i.title}, context.temp_allocator), a)
	matches, ok := base.matches_fuzzy_icon_aware(filter, base.parse_label_with_icons(label, a), true, a)
	if !ok && len(filter) > 0 do return
	pick := new(Terminal_Pick, a)
	pick.label, pick.highlights.label = label, matches
	pick.description = base.string_to_utf16(i.description, a)
	pick.window, pick.terminal = i.t.w.id, i.id
	pick.buttons = BUTTONS[:]
	pick.accept = proc(item: ^platform_ui.Quick_Access_Item, _: platform_ui.Key_Mods, e: platform_ui.Quick_Pick_Accept_Event) {
		p := (^Terminal_Pick)(item)
		if w := wb.application_get_window(p.window); w != nil do terminal_show(w, p.terminal, !e.in_background)
	}
	pick.trigger = proc(item: ^platform_ui.Quick_Access_Item, button: int, _: platform_ui.Key_Mods) -> platform_ui.Trigger_Result {
		p := (^Terminal_Pick)(item)
		w := wb.application_get_window(p.window)
		instance := instance_from_id(terminals_of(w), p.terminal) if w != nil else nil
		if instance == nil do return platform_ui.Trigger_Action.Remove_Item
		if button == 0 {
			rename_ask(instance)
			return platform_ui.Trigger_Action.Close_Picker
		}
		instance_dispose(instance)
		return platform_ui.Trigger_Action.Remove_Item
	}
	append(list, pick)
}
