// Written for Hypercode; ids, titles and keys follow
// vscode/src/vs/workbench/contrib/terminal/browser/{terminalActions,terminalMenus}.ts and
// vscode/src/vs/workbench/contrib/terminalContrib/*/browser/*.contribution.ts (MIT)
package wb_terminal

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:platform_ui"
import "hc:pty"
import "hc:terminal"
import tui "hc:terminal_ui"
import wb "hc:workbench"

@(private = "file")
CATEGORY :: "Terminal"
@(private)
CMD :: base.KEY_MOD_CTRL_CMD
@(private)
CTRL :: base.KEY_MOD_WIN_CTRL when base.IS_MACINTOSH else base.KEY_MOD_CTRL_CMD
@(private)
SHIFT :: base.KEY_MOD_SHIFT
@(private)
ALT :: base.KEY_MOD_ALT

@(private)
key :: proc(code: base.Key_Code, mods: u32 = 0) -> u32 {return u32(code) | mods}

// A context key expression from text, nil for "".
@(private)
expr :: proc(text: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_deserialize(text) if text != "" else nil}

@(private)
Run :: proc(data: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value)

@(private = "file")
Extra :: struct {
	key:       u32, // on the Mac
	other:     u32, // elsewhere; 0 = the same
	secondary: []u32,
	when_key:  string,
	weight:    int, // added to that of the workbench
	when_:     string, // enabled
	icon:      base.Theme_Icon,
	menus:     []platform.Action2_Menu,
	hidden:    bool, // not in the palette
	mnemonic:  string,
	data:      rawptr,
}

@(private = "file")
command :: proc(id, title: string, run: Run, x := Extra{}) {
	mac := platform.Platform_Keys{x.key, x.secondary}
	primary := x.other if x.other != 0 else x.key
	rules := [1]platform.Keybinding_Rule{{keys = {primary = primary, secondary = x.secondary, mac = mac}, when_ = expr(x.when_key), weight = int(platform.Keybinding_Weight.Workbench_Contrib) + x.weight}}
	wb.register_command({
		id = id, title = title, mnemonic_title = x.mnemonic, category = CATEGORY, icon = x.icon, precondition = expr(x.when_), palette = !x.hidden,
		menus = x.menus, keybindings = rules[:] if x.key != 0 else nil, data = x.data, run = run,
	})
}

// The terminal that commands are about: the one with the focus, else the last one.
@(private)
current :: proc(w: ^wb.Workbench) -> ^Instance {
	t := terminals_of(w)
	if t == nil do return nil
	for i in t.instances do if i.view.focused do return i
	return t.active
}

@(private = "file")
menu :: proc(id: platform.Menu_Id, group: string, order: f64, when_ := "") -> platform.Action2_Menu {
	return {id = id, group = group, order = order, when_ = expr(when_)}
}

@(private = "file")
IN_VIEW :: "view == 'terminal'"

@(private = "file")
view_action :: proc(id, title: string, action: tui.Action, x := Extra{}) {
	y := x
	y.data = rawptr(uintptr(action))
	command(id, title, proc(data: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil {
			tui.view_run_action(i.view, tui.Action(uintptr(data)))
			context_keys_update(i.t)
		}
		return nil
	}, y)
}

// An argument as an object, or nil.
@(private)
arg_object :: proc(args: []any, index := 0) -> ^base.Js_Object {
	if index >= len(args) do return nil
	switch v in args[index] {
	case base.Js_Value: return v.(^base.Js_Object) or_else nil
	case ^base.Js_Object: return v
	}
	return nil
}

// A string argument, or that member of an object argument.
@(private)
arg_text :: proc(args: []any, key: string) -> string {
	if len(args) == 0 do return ""
	if o := arg_object(args); o != nil do return js_text(o, key)
	return wb.sh_arg_string(args, 0)
}

@(private)
rename_ask :: proc(i: ^Instance) {
	input_show(i.t.w, {value = i.title, prompt = "Enter terminal name"}, i.id, proc(w: ^wb.Workbench, id: int, value: Maybe(string)) {
		instance := instance_from_id(terminals_of(w), id)
		if text, ok := value.?; ok && instance != nil do instance_rename(instance, strings.trim_space(text))
	})
}

@(private = "file")
ANSI_COLORS := [?]string{"Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White"}

@(private = "file")
Look :: struct {ids: []int}

@(private = "file")
look_create :: proc(list: []^Instance) -> ^Look {
	l := wb.sh_new(Look)
	l.ids = make([]int, len(list), wb.sh_heap())
	for i, index in list do l.ids[index] = i.id
	return l
}

@(private = "file")
look_free :: proc(data: rawptr) {
	delete((^Look)(data).ids, wb.sh_heap())
	free(data, wb.sh_heap())
}

@(private = "file")
change_icon :: proc(t: ^Terminals, list: []^Instance) {
	if len(list) == 0 do return
	l := pick_list_create()
	for icon in base.ALL_CODICONS do pick_list_add(l, icon.id, strings.concatenate({"$(", icon.id, ") ", icon.id}, context.temp_allocator))
	pick_show(t.w, l, {placeholder = "Select an icon for the terminal"}, look_create(list), proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
		terminals := terminals_of(w)
		if item == nil do return
		for id in (^Look)(data).ids do if i := instance_from_id(terminals, id); i != nil {
			wb.sh_assign(&i.icon, item.id)
			look_changed(i)
		}
	}, look_free)
}

@(private = "file")
change_color :: proc(t: ^Terminals, list: []^Instance) {
	if len(list) == 0 do return
	l := pick_list_create()
	for bright in ([2]string{"", "Bright"}) do for name in ANSI_COLORS {
		id := strings.concatenate({"terminal.ansi", bright, name}, context.temp_allocator)
		pick_list_add(l, id, strings.concatenate({"$(circle-filled) ", bright, " " if bright != "" else "", name}, context.temp_allocator), id)
	}
	pick_list_separator(l, "")
	pick_list_add(l, "", "Reset to default")
	pick_show(t.w, l, {placeholder = "Select a color for the terminal", sort_by_label = false}, look_create(list), proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
		terminals := terminals_of(w)
		if item == nil do return
		for id in (^Look)(data).ids do if i := instance_from_id(terminals, id); i != nil {
			wb.sh_assign(&i.color, item.id)
			if item.id == "" do wb.sh_assign(&i.launch.color, "")
			look_changed(i)
		}
	}, look_free)
}

@(private = "file")
look_changed :: proc(i: ^Instance) {
	if i.editor != nil do base.fire(&i.editor.on_did_change_label, struct{}{})
	fire_change(i.t)
}

@(private = "file")
toggle_fixed_width :: proc(i: ^Instance) {
	if i.fixed_cols > 0 {
		instance_set_fixed_size(i, 0, 0)
		return
	}
	now, _, _ := tui.view_grid_size(i.view)
	columns := instance_content_columns(i) + 1
	if columns > now do instance_set_fixed_size(i, min(columns, 5000), 0)
}

@(private = "file")
SIGNALS := [?]struct {name: string, signal: pty.Signal, detail: string}{
	{"SIGHUP", .Hangup, "Terminal line hangup"}, {"SIGINT", .Interrupt, "Interrupt program (Ctrl+C)"}, {"SIGQUIT", .Quit, "Quit program"},
	{"SIGKILL", .Kill, "Kill program"}, {"SIGTERM", .Terminate, "Software termination signal"}, {"SIGCONT", .Continue, "Continue after stop"},
	{"SIGUSR1", .User_1, "User-defined signal 1"}, {"SIGUSR2", .User_2, "User-defined signal 2"},
}

@(private = "file")
send_signal :: proc(i: ^Instance, name: string) -> bool {
	for s in SIGNALS do if s.name == name || s.name[3:] == name {
		if i.process != nil do pty.signal(i.process.pty, s.signal)
		else if i.session != nil do terminal.session_signal(i.session, s.signal)
		return true
	}
	return false
}

@(private)
instance_menu :: proc(i: ^Instance, x, y: f64, sticky: bool) {
	set_active(i)
	id := platform.MENU_TERMINAL_STICKY_SCROLL_CONTEXT if sticky else platform.MENU_TERMINAL_EDITOR_INSTANCE_CONTEXT if i.editor != nil else platform.MENU_TERMINAL_INSTANCE_CONTEXT
	context_keys_update(i.t)
	wb.popup_menu_show(i.t.w, {menu = id, context_keys = i.t.w.services.context_keys, anchor = base.Anchor{x = x, y = y}})
}

@(private = "file")
focus_index :: proc(data: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
	t := terminals_of(w)
	restore_layout(t)
	index := int(uintptr(data))
	if index < len(t.groups) && t.groups[index].active != nil do instance_show(t.groups[index].active)
	return nil
}

@(private = "file")
focus_terminal :: proc(w: ^wb.Workbench) {
	t := terminals_of(w)
	restore_layout(t)
	if len(t.groups) == 0 {
		if i := terminal_create(w, default_launch(t), .Panel); i != nil do instance_show(i)
		return
	}
	g := t.active_group if t.active_group != nil else t.groups[0]
	instance_show(g.active)
}

@(private = "file")
run_in_active :: proc(t: ^Terminals, text: string) {
	i := active_or_new(t)
	if i == nil do return
	instance_send_text(i, text, true)
	instance_show(i, false)
}

@(private = "file")
send_sequence :: proc(w: ^wb.Workbench, id: int, text: string) {
	if i := instance_from_id(terminals_of(w), id); i != nil do instance_send_raw(i, variables_resolve_sync(w, nil, text))
}

@(private)
register_terminal_actions :: proc() {
	CONTEXT :: platform.MENU_TERMINAL_INSTANCE_CONTEXT
	EDITOR :: platform.MENU_TERMINAL_EDITOR_INSTANCE_CONTEXT
	TAB :: platform.MENU_TERMINAL_TAB_CONTEXT
	EMPTY :: platform.MENU_TERMINAL_TAB_EMPTY_AREA_CONTEXT
	VIEW :: platform.MENU_VIEW_TITLE
	BAR :: platform.MENU_MENUBAR_TERMINAL_MENU
	STICKY :: platform.MENU_TERMINAL_STICKY_SCROLL_CONTEXT

	// New
	command(T + "new", "Create New Terminal", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		l := default_launch(t)
		l.cwd = arg_directory(args)
		new_terminal(t, l)
		return nil
	}, {key = key(.Backquote, CTRL | SHIFT), icon = base.CODICON_PLUS, mnemonic = "&&New Terminal", menus = {
		menu(VIEW, "navigation", 0, IN_VIEW), menu(CONTEXT, "1_create", 2), menu(EDITOR, "1_create", 2), menu(EMPTY, "0_new", 2), menu(BAR, "1_create", 1),
	}})
	command(T + "newWithCwd", "Create New Terminal Starting in a Custom Working Directory", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		l := default_launch(t)
		l.cwd = arg_directory(args)
		new_terminal(t, l, ask_folder = l.cwd == "")
		return nil
	}, {hidden = true})
	command(T + "newLocal", "Create New Integrated Terminal (Local)", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		new_terminal(terminals_of(w), default_launch(terminals_of(w)))
		return nil
	})
	command(T + "newInActiveWorkspace", "Create New Terminal (In Active Workspace)", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		new_terminal(terminals_of(w), default_launch(terminals_of(w)), ask_folder = false)
		return nil
	})
	command(T + "newWithProfile", "Create New Terminal (With Profile)", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		if name := arg_text(args, "profileName"); name != "" {
			for p in profiles_list(t) do if p.name == name {
				location := Terminal_Location.Default
				if o := arg_object(args); o != nil do switch js_text(o, "location") {
				case "editor": location = .Editor
				case "view": location = .Panel
				}
				new_terminal(t, profile_launch(p), location)
				return nil
			}
			platform.notification_service_warn(w.services.notification, fmt.tprintf("No terminal profile is called \"%s\".", name))
			return nil
		}
		profile_pick(t, "Select the terminal profile to create", proc(t: ^Terminals, launch: Launch, _: string) {new_terminal(t, launch)})
		return nil
	}, {menus = {menu(EMPTY, "0_new", 1), menu(VIEW, "0_new", 1, IN_VIEW)}})
	command(A + "createTerminalEditor", "Create New Terminal in Editor Area", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		new_terminal(terminals_of(w), default_launch(terminals_of(w)), .Editor)
		return nil
	})
	command(A + "createTerminalEditorSameGroup", "Create New Terminal in Editor Area", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		new_terminal(terminals_of(w), default_launch(terminals_of(w)), .Editor)
		return nil
	}, {hidden = true})
	command(A + "createTerminalEditorSide", "Create New Terminal in Editor Area to the Side", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		new_terminal(terminals_of(w), default_launch(terminals_of(w)), .Editor_Side)
		return nil
	})
	split_run: Run : proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil do split_terminal(i)
		else do new_terminal(terminals_of(w), default_launch(terminals_of(w)))
		return nil
	}
	command(T + "split", "Split Terminal", split_run, {
		key = key(.Backslash, CMD), other = key(.Digit5, CMD | SHIFT), secondary = {key(.Digit5, CTRL | SHIFT)}, when_key = "terminalFocus", icon = base.CODICON_SPLIT_HORIZONTAL, mnemonic = "&&Split Terminal",
		menus = {menu(VIEW, "navigation", 2, IN_VIEW + " && terminalShowActions"), menu(CONTEXT, "1_create", 1), menu(EDITOR, "1_create", 1), menu(BAR, "1_create", 2, "terminalIsOpen")},
	})
	command(T + "splitActiveTab", "Split Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		for i in tabs_selection(terminals_of(w)) do split_terminal(i)
		return nil
	}, {hidden = true, key = key(.Backslash, CMD), other = key(.Digit5, CMD | SHIFT), secondary = {key(.Digit5, CTRL | SHIFT)}, when_key = "terminalTabsFocus", icon = base.CODICON_SPLIT_HORIZONTAL, menus = {menu(TAB, "1_create", 1)}})
	command(T + "splitInActiveWorkspace", "Split Terminal (In Active Workspace)", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		i := current(w)
		if i == nil do return nil
		l := launch_for_split(i)
		l.cwd = initial_directory(i.t, active_folder(w))
		split_terminal(i, &l)
		return nil
	})
	command(T + "unsplit", "Unsplit Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		i := tabs_focused_instance(terminals_of(w))
		if i != nil && i.group != nil do unsplit_group(i.group)
		return nil
	}, {when_ = "terminalIsOpen", menus = {menu(TAB, "3_configure", 2, "terminalTabsSingularSelection && terminalSplitTerminal")}})
	command(T + "joinActiveTab", "Join Terminals", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		list := tabs_selection(terminals_of(w))
		if len(list) > 1 && list[0].group != nil do join_terminals(list[0].group, list[1:])
		return nil
	}, {hidden = true, menus = {menu(TAB, "3_configure", 1, "!terminalTabsSingularSelection")}})
	command(T + "join", "Join Terminals...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		target := t.active_group
		l := pick_list_create()
		for i in t.instances do if i.group != nil && i.group != target || i.editor != nil do pick_list_add(l, wb.sh_int(i.id), strings.concatenate({"$(", instance_icon(i).id, ") ", i.title}, context.temp_allocator), i.description)
		if target == nil || len(l.items) == 0 {
			pick_list_destroy(l)
			platform.notification_service_warn(w.services.notification, "Insufficient terminals for the join action")
			return nil
		}
		pick_show(w, l, {placeholder = "Select a terminal to join"}, nil, proc(_: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
			terminals := terminals_of(w)
			if item == nil || terminals.active_group == nil do return
			i := instance_from_id(terminals, parse_id(item.id))
			if i == nil do return
			join_terminals(terminals.active_group, {i})
			instance_show(i)
		})
		return nil
	}, {when_ = "terminalIsOpen"})

	// End
	kill_run: Run : proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		i := current(w)
		if i == nil do i = t.active
		if i != nil do kill_terminals(t, {i})
		return nil
	}
	command(T + "kill", "Kill the Active Terminal Instance", kill_run, {when_ = "terminalIsOpen", icon = base.CODICON_TRASH, menus = {
		menu(VIEW, "navigation", 3, IN_VIEW + " && terminalShowActions"), menu(CONTEXT, "9_kill", 1),
	}})
	command(T + "killViewOrEditor", "Kill the Active Terminal in View or Editor", kill_run, {hidden = true})
	command(T + "killEditor", "Kill the Active Terminal in Editor Area", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := terminal_editor_active(terminals_of(w)); i != nil do kill_terminals(i.t, {i})
		return nil
	}, {key = key(.Key_W, CMD), when_key = "terminalFocus && terminalEditorFocus", weight = 1, when_ = "terminalEditorActive", menus = {menu(EDITOR, "9_kill", 1)}})
	command(T + "killActiveTab", "Kill Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		kill_terminals(t, tabs_selection(t))
		return nil
	}, {hidden = true, key = key(.Backspace, CMD), other = key(.Delete), secondary = {key(.Delete)}, when_key = "terminalTabsFocus", icon = base.CODICON_TRASH, menus = {menu(TAB, "4_kill", 1)}})
	command(T + "killAll", "Kill All Terminals", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		kill_terminals(t, t.instances[:])
		return nil
	}, {when_ = "terminalIsOpen", icon = base.CODICON_TRASH})
	command(T + "quickKill", "Kill Terminal...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		l := pick_list_create()
		for i in t.instances do pick_list_add(l, wb.sh_int(i.id), strings.concatenate({"$(", instance_icon(i).id, ") ", i.title}, context.temp_allocator), i.description)
		pick_show(w, l, {placeholder = "Select a terminal to kill"}, nil, proc(_: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
			terminals := terminals_of(w)
			if item == nil do return
			if i := instance_from_id(terminals, parse_id(item.id)); i != nil do kill_terminals(terminals, {i})
		})
		return nil
	}, {when_ = "terminalIsOpen"})
	command(T + "relaunch", "Relaunch Active Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil && i.launch.kind == .Shell do instance_restart(i)
		return nil
	}, {when_ = "terminalIsOpen && !taskTerminalActive"})

	// Focus
	command(T + "toggleTerminal", "Toggle Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		view := wb.views_get_view(w, VIEW_ID)
		if view != nil && wb.views_is_view_visible(w, VIEW_ID) && wb.view_has_focus(view) do hide_view(t)
		else do focus_terminal(w)
		return nil
	}, {key = key(.Backquote, CTRL), icon = base.CODICON_TERMINAL, mnemonic = "&&Terminal", menus = {menu(platform.MENU_MENUBAR_VIEW_MENU, "4_panels", 3)}})
	command(T + "focus", "Focus Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		focus_terminal(w)
		return nil
	})
	command(T + "focusInstance", "Focus Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := terminals_of(w).active; i != nil do instance_show(i)
		return nil
	}, {hidden = true})
	command(T + "focusTabs", "Focus Terminal Tabs View", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		tabs_focus(terminals_of(w))
		return nil
	}, {key = key(.Backslash, CMD | SHIFT), when_key = "terminalFocus || terminalTabsFocus"})
	command(T + "focusPreviousPane", "Focus Previous Terminal in Terminal Group", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		focus_pane(terminals_of(w), -1)
		return nil
	}, {key = key(.Left_Arrow, CMD | ALT), other = key(.Left_Arrow, ALT), secondary = {key(.Up_Arrow, CMD | ALT)}, when_key = "terminalFocus && terminalSplitPaneActive", weight = 1, when_ = "terminalIsOpen"})
	command(T + "focusNextPane", "Focus Next Terminal in Terminal Group", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		focus_pane(terminals_of(w), 1)
		return nil
	}, {key = key(.Right_Arrow, CMD | ALT), other = key(.Right_Arrow, ALT), secondary = {key(.Down_Arrow, CMD | ALT)}, when_key = "terminalFocus && terminalSplitPaneActive", weight = 1, when_ = "terminalIsOpen"})
	command(T + "focusNext", "Focus Next Terminal Group", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		focus_group(terminals_of(w), 1)
		return nil
	}, {key = key(.Bracket_Right, CMD | SHIFT), other = key(.Page_Down, CMD), when_key = "terminalFocus && !terminalEditorFocus", when_ = "terminalIsOpen"})
	command(T + "focusPrevious", "Focus Previous Terminal Group", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		focus_group(terminals_of(w), -1)
		return nil
	}, {key = key(.Bracket_Left, CMD | SHIFT), other = key(.Page_Up, CMD), when_key = "terminalFocus && !terminalEditorFocus", when_ = "terminalIsOpen"})
	INDEXES := [?]string{"1", "2", "3", "4", "5", "6", "7", "8", "9"}
	for number, index in INDEXES {
		command(wb.sh_intern(strings.concatenate({T + "focusAtIndex", number}, context.temp_allocator)), wb.sh_intern(strings.concatenate({"Focus Terminal ", number}, context.temp_allocator)), focus_index, {hidden = true, data = rawptr(uintptr(index))})
	}
	resize: Run : proc(data: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		g := terminals_of(w).active_group
		if g == nil do return nil
		switch uintptr(data) {
		case 0: group_resize_pane(g, .Left)
		case 1: group_resize_pane(g, .Right)
		case 2: group_resize_pane(g, .Up)
		case 3: group_resize_pane(g, .Down)
		}
		return nil
	}
	command(T + "resizePaneLeft", "Resize Terminal Left", resize, {key = key(.Left_Arrow, CMD | CTRL), other = key(.Left_Arrow, CMD | ALT | SHIFT), when_key = "terminalFocus", when_ = "terminalIsOpen", data = rawptr(uintptr(0))})
	command(T + "resizePaneRight", "Resize Terminal Right", resize, {key = key(.Right_Arrow, CMD | CTRL), other = key(.Right_Arrow, CMD | ALT | SHIFT), when_key = "terminalFocus", when_ = "terminalIsOpen", data = rawptr(uintptr(1))})
	command(T + "resizePaneUp", "Resize Terminal Up", resize, {key = key(.Up_Arrow, CMD | CTRL), other = key(.Up_Arrow, CMD | ALT | SHIFT), when_key = "terminalFocus", when_ = "terminalIsOpen", data = rawptr(uintptr(2))})
	command(T + "resizePaneDown", "Resize Terminal Down", resize, {key = key(.Down_Arrow, CMD | CTRL), other = key(.Down_Arrow, CMD | ALT | SHIFT), when_key = "terminalFocus", when_ = "terminalIsOpen", data = rawptr(uintptr(3))})
	command(T + "switchTerminal", "Switch Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		wb.quick_access_open(w, QUICK_ACCESS_PREFIX)
		return nil
	}, {when_ = "terminalIsOpen", icon = {id = "list-unordered"}, menus = {menu(VIEW, "navigation", 1, IN_VIEW + " && terminalTabsHidden && terminalGroupCount > 1")}})
	command(A + "quickOpenTerm", "Switch Active Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		wb.quick_access_open(w, QUICK_ACCESS_PREFIX)
		return nil
	})
	command(T + "moveToEditor", "Move Terminal into Editor Area", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		if t.panel != nil && t.panel.list_focused {
			for i in tabs_selection(t) do move_to_editor(i)
		} else if i := current(w); i != nil do move_to_editor(i)
		return nil
	}, {when_ = "terminalIsOpen", menus = {menu(TAB, "1_create", 2), menu(VIEW, "2_move", 1, IN_VIEW)}})
	command(T + "moveToTerminalPanel", "Move Terminal into Panel", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := terminal_editor_active(terminals_of(w)); i != nil do move_to_panel(i)
		return nil
	}, {when_ = "terminalEditorActive", menus = {menu(EDITOR, "1_create", 3)}})

	// Look
	command(T + "rename", "Rename...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil do rename_ask(i)
		return nil
	}, {when_ = "terminalIsOpen", menus = {menu(EDITOR, "3_configure", 1)}})
	command(T + "renameActiveTab", "Rename...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		t := terminals_of(w)
		if i := tabs_focused_instance(t); i != nil && !tabs_rename(t, i) do rename_ask(i)
		return nil
	}, {hidden = true, key = key(.Enter), other = key(.F2), when_key = "terminalTabsFocus", menus = {menu(TAB, "2_edit", 1)}})
	command(T + "renameWithArg", "Rename the Currently Active Terminal", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		name := arg_text(args, "name")
		if name == "" do platform.notification_service_warn(w.services.notification, "No name argument provided")
		else if i := current(w); i != nil do instance_rename(i, name)
		return nil
	}, {hidden = true})
	command(T + "changeIcon", "Change Icon...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil do change_icon(i.t, {i})
		return nil
	}, {when_ = "terminalIsOpen"})
	command(T + "changeIconActiveTab", "Change Icon...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		change_icon(terminals_of(w), tabs_selection(terminals_of(w)))
		return nil
	}, {hidden = true, menus = {menu(TAB, "2_edit", 2)}})
	command(T + "changeColor", "Change Color...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil do change_color(i.t, {i})
		return nil
	}, {when_ = "terminalIsOpen"})
	command(T + "changeColorActiveTab", "Change Color...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		change_color(terminals_of(w), tabs_selection(terminals_of(w)))
		return nil
	}, {hidden = true, menus = {menu(TAB, "2_edit", 3)}})
	command(T + "sizeToContentWidth", "Toggle Size to Content Width", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil do toggle_fixed_width(i)
		return nil
	}, {key = key(.Key_Z, ALT), when_key = "terminalFocus", when_ = "terminalIsOpen", menus = {menu(CONTEXT, "7_config", 1), menu(EDITOR, "7_config", 1)}})
	command(T + "sizeToContentWidthActiveTab", "Toggle Size to Content Width", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		for i in tabs_selection(terminals_of(w)) do toggle_fixed_width(i)
		return nil
	}, {hidden = true, menus = {menu(TAB, "2_edit", 4)}})
	command(T + "setDimensions", "Set Fixed Dimensions", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		i := current(w)
		if i == nil do return nil
		input_show(w, {
			prompt = "Columns and rows, for example 80x24. Leave one empty to fit it to the pane.",
			value = fmt.tprintf("%sx%s", wb.sh_int(i.fixed_cols) if i.fixed_cols > 0 else "", wb.sh_int(i.fixed_rows) if i.fixed_rows > 0 else ""),
		}, i.id, proc(w: ^wb.Workbench, id: int, value: Maybe(string)) {
			instance := instance_from_id(terminals_of(w), id)
			text, ok := value.?
			if !ok || instance == nil do return
			cross := strings.index_any(text, "xX,")
			cols := text if cross < 0 else text[:cross]
			rows := "" if cross < 0 else text[cross + 1:]
			size :: proc(text: string, limit: int) -> int {return clamp(parse_id(strings.trim_space(text)), 0, limit)}
			instance_set_fixed_size(instance, size(cols, 5000), size(rows, 1000))
		})
		return nil
	}, {when_ = "terminalIsOpen"})

	// Edit
	FOCUS_ANY :: "terminalFocusInAny && !terminalAltBufferActive"
	view_action(T + "copySelection", "Copy Selection", .Copy, {key = key(.Key_C, CMD), other = key(.Key_C, CMD | SHIFT), when_key = "terminalTextSelected && terminalFocus || terminalTextSelectedInFocused", when_ = "terminalTextSelected || terminalTextSelectedInFocused", menus = {menu(CONTEXT, "3_edit", 1), menu(EDITOR, "3_edit", 1)}})
	view_action(T + "copySelectionAsHtml", "Copy Selection as HTML", .Copy_As_Html, {when_ = "terminalTextSelected || terminalTextSelectedInFocused", menus = {menu(CONTEXT, "3_edit", 2), menu(EDITOR, "3_edit", 2)}})
	command(T + "copyAndClearSelection", "Copy and Clear Selection", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil {
			tui.view_run_action(i.view, .Copy)
			tui.view_run_action(i.view, .Clear_Selection)
		}
		return nil
	}, {when_ = "terminalTextSelected"})
	view_action(T + "copyLastCommand", "Copy Last Command", .Copy_Last_Command, {when_ = "terminalIsOpen"})
	view_action(T + "copyLastCommandOutput", "Copy Last Command Output", .Copy_Last_Command_Output, {when_ = "terminalIsOpen"})
	view_action(T + "copyLastCommandAndLastCommandOutput", "Copy Last Command and Output", .Copy_Last_Command_And_Output, {when_ = "terminalIsOpen"})
	view_action(T + "paste", "Paste into Active Terminal", .Paste, {key = key(.Key_V, CMD), other = key(.Key_V, CMD | SHIFT), when_key = "terminalFocus", menus = {menu(CONTEXT, "3_edit", 3), menu(EDITOR, "3_edit", 3)}})
	command(T + "pasteSelection", "Paste Selection into Active Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil && i.session != nil && terminal.session_has_selection(i.session) do tui.view_paste(i.view, terminal.session_selected_text(i.session, allocator = context.temp_allocator))
		return nil
	}, {when_ = "terminalTextSelected"})
	view_action(T + "selectAll", "Select All", .Select_All, {key = key(.Key_A, CMD), other = key(.Key_A, CMD | SHIFT), when_key = "terminalFocusInAny && !terminalFindFocused", menus = {menu(CONTEXT, "3_edit", 4), menu(EDITOR, "3_edit", 4)}})
	view_action(T + "clearSelection", "Clear Selection", .Clear_Selection, {key = key(.Escape), when_key = "terminalFocusInAny && terminalTextSelected && !terminalFindVisible", when_ = "terminalIsOpen"})
	view_action(T + "clear", "Clear", .Clear, {key = key(.Key_K, CMD), other = key(.Key_K, CMD | SHIFT), when_key = "terminalFocus", weight = 1, when_ = "terminalIsOpen", menus = {menu(CONTEXT, "5_clear", 1), menu(EDITOR, "5_clear", 1), menu(VIEW, "6_clear", 1, IN_VIEW)}})

	// Scroll
	view_action(T + "scrollDown", "Scroll Down (Line)", .Scroll_Down_Line, {key = key(.Page_Down, CMD | ALT), other = key(.Page_Down, CMD | ALT | SHIFT), when_key = FOCUS_ANY, when_ = "terminalIsOpen"})
	view_action(T + "scrollDownPage", "Scroll Down (Page)", .Scroll_Down_Page, {key = key(.Page_Down), other = key(.Page_Down, SHIFT), when_key = FOCUS_ANY, when_ = "terminalIsOpen"})
	view_action(T + "scrollToBottom", "Scroll to Bottom", .Scroll_To_Bottom, {key = key(.End, CMD), when_key = FOCUS_ANY, when_ = "terminalIsOpen"})
	view_action(T + "scrollUp", "Scroll Up (Line)", .Scroll_Up_Line, {key = key(.Page_Up, CMD | ALT), other = key(.Page_Up, CMD | ALT | SHIFT), when_key = FOCUS_ANY, when_ = "terminalIsOpen"})
	view_action(T + "scrollUpPage", "Scroll Up (Page)", .Scroll_Up_Page, {key = key(.Page_Up), other = key(.Page_Up, SHIFT), when_key = FOCUS_ANY, when_ = "terminalIsOpen"})
	view_action(T + "scrollToTop", "Scroll to Top", .Scroll_To_Top, {key = key(.Home, CMD), when_key = FOCUS_ANY, when_ = "terminalIsOpen"})
	view_action(T + "scrollToPreviousCommand", "Scroll to Previous Command", .Scroll_To_Previous_Command, {key = key(.Up_Arrow, CMD), when_key = "terminalFocus", when_ = "terminalIsOpen", menus = {menu(CONTEXT, "7_config", 3), menu(EDITOR, "7_config", 3)}})
	view_action(T + "scrollToNextCommand", "Scroll to Next Command", .Scroll_To_Next_Command, {key = key(.Down_Arrow, CMD), when_key = "terminalFocus", when_ = "terminalIsOpen"})
	view_action(T + "selectToPreviousCommand", "Select to Previous Command", .Select_To_Previous_Command, {key = key(.Up_Arrow, CMD | SHIFT), when_key = "terminalFocus", when_ = "terminalIsOpen"})
	view_action(T + "selectToNextCommand", "Select to Next Command", .Select_To_Next_Command, {key = key(.Down_Arrow, CMD | SHIFT), when_key = "terminalFocus", when_ = "terminalIsOpen"})

	// Find
	command(T + "focusFind", "Focus Find", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil do tui.view_run_action(i.view, .Find)
		return nil
	}, {key = key(.Key_F, CMD), when_key = "terminalFindFocused || terminalFocusInAny", when_ = "terminalIsOpen", menus = {menu(CONTEXT, "5_clear", 2), menu(EDITOR, "5_clear", 2)}})
	view_action(T + "hideFind", "Hide Find", .Hide_Find, {key = key(.Escape), secondary = {key(.Escape, SHIFT)}, when_key = "terminalFocusInAny && terminalFindVisible", when_ = "terminalIsOpen"})
	view_action(T + "toggleFindRegex", "Toggle Find Using Regex", .Toggle_Find_Regex, {key = key(.Key_R, CMD | ALT), other = key(.Key_R, ALT), when_key = "terminalFindVisible && terminalFocusInAny"})
	view_action(T + "toggleFindWholeWord", "Toggle Find Using Whole Word", .Toggle_Find_Whole_Word, {key = key(.Key_W, CMD | ALT), other = key(.Key_W, ALT), when_key = "terminalFindVisible && terminalFocusInAny"})
	view_action(T + "toggleFindCaseSensitive", "Toggle Find Using Case Sensitive", .Toggle_Find_Case_Sensitive, {key = key(.Key_C, CMD | ALT), other = key(.Key_C, ALT), when_key = "terminalFindVisible && terminalFocusInAny"})
	view_action(T + "findNext", "Find Next", .Find_Next, {key = key(.Key_G, CMD), other = key(.F3), secondary = {key(.F3)}, when_key = "terminalFindFocused || terminalFocusInAny && terminalFindVisible", when_ = "terminalIsOpen"})
	view_action(T + "findPrevious", "Find Previous", .Find_Previous, {key = key(.Key_G, CMD | SHIFT), other = key(.F3, SHIFT), secondary = {key(.F3, SHIFT)}, when_key = "terminalFindFocused || terminalFocusInAny && terminalFindVisible", when_ = "terminalIsOpen"})
	command(T + "searchWorkspace", "Search Workspace", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		i := current(w)
		if i == nil || i.session == nil do return nil
		o := base.js_object_create(context.temp_allocator)
		js_put_text(o, "query", terminal.session_selected_text(i.session, allocator = context.temp_allocator), context.temp_allocator)
		wb.run_command_by_id(w, A + "findInFiles", base.Js_Value(o))
		return nil
	}, {key = key(.Key_F, CMD | SHIFT), when_key = "terminalFocus && terminalTextSelected", weight = 50, when_ = "terminalTextSelected"})

	// Links
	command(T + "openDetectedLink", "Open Detected Link...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil do pick_detected_link(i)
		return nil
	}, {key = key(.Key_O, CMD | SHIFT), when_key = "terminalFocus", weight = 1, when_ = "terminalIsOpen"})
	command(T + "openUrlLink", "Open Last URL Link", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil do open_recent_link(i, true)
		return nil
	}, {when_ = "terminalIsOpen"})
	command(T + "openFileLink", "Open Last Local File Link", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := current(w); i != nil do open_recent_link(i, false)
		return nil
	}, {when_ = "terminalIsOpen"})
	command(T + "focusHover", "Focus Hover", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if d := base_ui.get_base_layer_hover_delegate(); d.show_and_focus_last_hover != nil do d.show_and_focus_last_hover(d.data)
		return nil
	}, {key = base.key_chord(key(.Key_K, CMD), key(.Key_I, CMD)), when_key = "terminalTabsFocus"})

	// Input
	command(T + "runSelectedText", "Run Selected Text in Active Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		editor := active_code_editor(w)
		if editor == nil do return nil
		text := active_selection_text(w)
		if text == "" {
			model := eb.code_editor_get_model(editor)
			position, ok := eb.code_editor_get_position(editor).?
			if model == nil || !ok do return nil
			text = strings.trim_space(base.utf16_to_string(ec.text_model_get_line_content(model, position.line_number), context.temp_allocator))
		}
		run_in_active(terminals_of(w), text)
		return nil
	}, {mnemonic = "Run &&Selected Text", menus = {menu(BAR, "2_run", 4), menu(VIEW, "8_run", 2, IN_VIEW)}})
	command(T + "runActiveFile", "Run Active File in Active Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		path := active_file_path(w)
		if path == "" {
			platform.notification_service_warn(w.services.notification, "Only files on disk can be run in the terminal")
			return nil
		}
		when ODIN_OS == .Windows {
			if t := terminals_of(w); t != nil {
				if i := active_or_new(t); i != nil {
					instance_send_text(i, file_command(shell_name(i), path), true)
					instance_show(i, false)
				}
			}
		} else do run_in_active(terminals_of(w), shell_quote(path))
		return nil
	}, {mnemonic = "Run &&Active File", menus = {menu(BAR, "2_run", 3), menu(VIEW, "8_run", 1, IN_VIEW)}})
	sequence: Run : proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		i := current(w)
		if i == nil do return nil
		if text := arg_text(args, "text"); text != "" {
			send_sequence(w, i.id, text)
			return nil
		}
		input_show(w, {prompt = "Enter sequence to send, supports \\n, \\r, \\xAB", placeholder = "Terminal: Send Sequence"}, i.id, proc(w: ^wb.Workbench, id: int, value: Maybe(string)) {
			if text, ok := value.?; ok do send_sequence(w, id, unescape_sequence(text))
		})
		return nil
	}
	SEQUENCES := [?]struct {mac, other: u32, text, when_: string}{
		{key(.Up_Arrow, ALT), 0, "\x1b[1;5A", "terminalFocus"}, {key(.Down_Arrow, ALT), 0, "\x1b[1;5B", "terminalFocus"},
		{key(.Right_Arrow, ALT), 0, "\x1bf", "terminalFocus"}, {key(.Left_Arrow, ALT), 0, "\x1bb", "terminalFocus"},
		{key(.Key_G, CTRL | ALT), 0, "\x07", "terminalFocus"}, {key(.Backspace, ALT), key(.Backspace, CMD), "\x17", "terminalFocus"},
		{key(.Delete, ALT), key(.Delete, CMD), "\x1bd", "terminalFocus"}, {key(.Backspace, CMD), 0, "\x15", "terminalFocus"},
		{key(.Left_Arrow, CMD), 0, "\x01", "terminalFocus"}, {key(.Right_Arrow, CMD), 0, "\x05", "terminalFocus"},
		{key(.Digit2, CTRL | SHIFT), 0, "\x00", "terminalFocus"}, {key(.Digit6, CTRL | SHIFT), 0, "\x1e", "terminalFocus"},
	}
	rules := make([]platform.Keybinding_Rule, len(SEQUENCES), context.temp_allocator)
	for s, index in SEQUENCES {
		o := base.js_object_create(wb.sh_heap())
		base.js_object_set(o, "text", s.text)
		mac := platform.Platform_Keys{primary = s.mac}
		rules[index] = {keys = {primary = s.other, mac = mac}, args = o, when_ = expr(s.when_)}
	}
	wb.register_command({id = T + "sendSequence", title = "Send Sequence", category = CATEGORY, palette = true, keybindings = rules, run = sequence})
	command(T + "sendSignal", "Send Signal", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		i := current(w)
		if i == nil do return nil
		if name := arg_text(args, "signal"); name != "" {
			if !send_signal(i, name) do platform.notification_service_warn(w.services.notification, fmt.tprintf("Unknown signal: %s", name))
			return nil
		}
		l := pick_list_create()
		for s in SIGNALS do pick_list_add(l, s.name, s.name, s.detail)
		pick_show(w, l, {placeholder = "Enter signal to send", sort_by_label = false}, instance_ref(i), proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
			if instance := instance_resolve((^Instance_Ref)(data)); instance != nil && item != nil do send_signal(instance, item.id)
		}, free_ref)
		return nil
	}, {when_ = "terminalIsOpen"})
	command(T + "runRecentCommand", "Run Recent Command...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := active_or_new(terminals_of(w)); i != nil {
			instance_show(i)
			history_pick(i, .Command)
		}
		return nil
	}, {key = key(.Key_R, CTRL | ALT), when_key = "terminalFocus", menus = {menu(CONTEXT, "7_config", 2), menu(EDITOR, "7_config", 2), menu(VIEW, "8_run", 3, IN_VIEW)}})
	command(T + "goToRecentDirectory", "Go to Recent Directory...", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if i := active_or_new(terminals_of(w)); i != nil {
			instance_show(i)
			history_pick(i, .Directory)
		}
		return nil
	}, {key = key(.Key_G, CMD), when_key = "terminalFocus && !terminalFindVisible"})
	command(T + "clearPreviousSessionHistory", "Clear Previous Session History", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		history_clear(terminals_of(w).history)
		return nil
	})

	// Settings
	command(T + "fontZoomIn", "Increase Font Size", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		font_zoom(terminals_of(w), 1)
		return nil
	})
	command(T + "fontZoomOut", "Decrease Font Size", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		font_zoom(terminals_of(w), -1)
		return nil
	})
	command(T + "fontZoomReset", "Reset Font Size", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		font_zoom(terminals_of(w), 0)
		return nil
	})
	command(T + "openSettings", "Configure Terminal Settings", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		wb.run_command_by_id(w, A + "openSettings", base.Js_Value("terminal.integrated"))
		return nil
	}, {icon = base.CODICON_GEAR, menus = {menu(VIEW, "9_configure", 2, IN_VIEW)}})
	command(T + "toggleStickyScroll", "Toggle Sticky Scroll", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		wb.setting_update(w, PREFIX + "stickyScroll.enabled", !wb.sh_bool(w, PREFIX + "stickyScroll.enabled", true))
		return nil
	}, {menus = {menu(STICKY, "1_sticky", 1), menu(CONTEXT, "7_config", 4), menu(EDITOR, "7_config", 4)}})
	command(T + "learnMore", "Learn More About the Terminal", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		base.promise_release(platform.opener_service_open(w.services.opener, "https://code.visualstudio.com/docs/editor/integrated-terminal", {from_user_gesture = true, open_external = true}))
		return nil
	})
	command(T + "selectDefaultShell", "Select Default Profile", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		profile_pick(terminals_of(w), "Select your default terminal profile", proc(t: ^Terminals, launch: Launch, name: string) {
			KEY :: PREFIX + "profiles." + OS_KEY
			profiles, _ := platform.configuration_service_get_value(t.w.services.configuration, KEY).(^base.Js_Object)
			if profiles == nil || !base.js_object_has(profiles, name) {
				// A shell that was only detected becomes a profile of the user
				own := platform.configuration_service_inspect(t.w.services.configuration, KEY).targets[.User].value
				o, ok := base.js_value_clone(own, context.temp_allocator).(^base.Js_Object)
				if !ok do o = base.js_object_create(context.temp_allocator)
				p := base.js_object_create(context.temp_allocator)
				js_put_text(p, "path", launch.shell, context.temp_allocator)
				args := base.js_array_create(context.temp_allocator)
				append(&args.items, base.Js_Value("-l"))
				base.js_object_set(p, "args", args)
				base.js_object_set(o, name, p)
				wb.setting_update(t.w, KEY, o)
			}
			wb.setting_update(t.w, PREFIX + "defaultProfile." + OS_KEY, name)
		})
		return nil
	}, {menus = {menu(VIEW, "9_configure", 1, IN_VIEW)}})
}

// The directory of "newWithCwd" and "new": {cwd}, or a path or uri as text.
@(private = "file")
arg_directory :: proc(args: []any) -> string {
	text := arg_text(args, "cwd")
	if strings.has_prefix(text, "file:") {
		uri, _ := base.uri_parse(text, allocator = context.temp_allocator)
		return base.uri_fs_path(uri, context.temp_allocator)
	}
	return text
}

// The escapes \n, \r, \e, \\ and \xAB that a user types.
@(private)
unescape_sequence :: proc(text: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	hex :: proc(c: u8) -> int {
		switch c {
		case '0' ..= '9': return int(c - '0')
		case 'a' ..= 'f': return int(c - 'a') + 10
		case 'A' ..= 'F': return int(c - 'A') + 10
		}
		return -1
	}
	for i := 0; i < len(text); i += 1 {
		if text[i] != '\\' || i + 1 >= len(text) {
			strings.write_byte(&b, text[i])
			continue
		}
		i += 1
		switch text[i] {
		case 'n': strings.write_byte(&b, '\n')
		case 'r': strings.write_byte(&b, '\r')
		case 't': strings.write_byte(&b, '\t')
		case 'e': strings.write_byte(&b, 0x1b)
		case '\\': strings.write_byte(&b, '\\')
		case 'x':
			if i + 2 < len(text) && hex(text[i + 1]) >= 0 && hex(text[i + 2]) >= 0 {
				strings.write_byte(&b, u8(hex(text[i + 1]) * 16 + hex(text[i + 2])))
				i += 2
			} else do strings.write_string(&b, "\\x")
		case:
			strings.write_byte(&b, '\\')
			strings.write_byte(&b, text[i])
		}
	}
	return strings.to_string(b)
}
