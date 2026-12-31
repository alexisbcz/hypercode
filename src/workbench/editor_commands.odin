// The commands, menus and keybindings of the editor area. Ids, titles and keys follow vscode/src/vs/workbench/{browser/parts/editor/
// editorActions.ts,browser/parts/editor/editorCommands.ts,contrib/files/browser/fileActions.contribution.ts} (MIT).
package workbench

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:gfx"
import "hc:platform"
import "hc:platform_ui"

@(private = "file")
CMD :: base.KEY_MOD_CTRL_CMD
@(private = "file")
SHIFT :: base.KEY_MOD_SHIFT
@(private = "file")
ALT :: base.KEY_MOD_ALT
@(private = "file")
CTRL :: base.KEY_MOD_WIN_CTRL

// What a command works on. `e` is nil in an empty group.
@(private = "file")
Call :: struct {
	s:    ^Editors,
	w:    ^Workbench,
	g:    ^Editor_Group,
	e:    ^Open_Editor,
	arg:  int, // of the table
	args: []any,
}

@(private = "file")
Run :: proc(c: Call) -> ^base.Promise(base.Js_Value) // nil = done

@(private = "file")
Registered :: struct {
	run: Run,
	arg: int,
}

@(private = "file")
Extra :: struct {
	arg:      int,
	category: string, // default: View
	mnemonic: string,
	key:      u32,
	mac:      u32, // instead of `key`
	mac_too:  u32, // another one on macOS
	key_when: ^platform.Context_Key_Expression,
	when_:    ^platform.Context_Key_Expression, // precondition
	toggled:  ^platform.Context_Key_Expression,
	icon:     base.Theme_Icon,
	menus:    []platform.Action2_Menu,
	hidden:   bool, // not in the palette
	weight:   int,
}

@(private = "file")
command :: proc(id, title: string, run: Run, x := Extra{}) {
	r := sh_new(Registered)
	r^ = {run, x.arg}
	register_disposable(base.to_disposable(r, proc(data: rawptr) {free(data, sh_heap())}))
	rule := platform.Keybinding_Rule{when_ = x.key_when, weight = x.weight if x.weight != 0 else int(platform.Keybinding_Weight.Workbench_Contrib)}
	rule.keys.primary = x.key
	second := [1]u32{x.mac_too}
	if x.mac != 0 || x.mac_too != 0 do rule.keys.mac = platform.Platform_Keys{x.mac if x.mac != 0 else x.key, second[:] if x.mac_too != 0 else nil}
	rules := [1]platform.Keybinding_Rule{rule}
	register_command({
		id = id, title = title, mnemonic_title = x.mnemonic, category = x.category if x.category != "" else "View", icon = x.icon,
		precondition = x.when_, toggled = x.toggled, palette = !x.hidden, menus = x.menus,
		keybindings = rules[:] if x.key != 0 || x.mac != 0 else nil, data = r,
		run = proc(data: rawptr, w: ^Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
			r := cast(^Registered)data
			s := editors_of(w)
			if s == nil || s.active == nil do return nil
			c := Call{s = s, w = w, arg = r.arg, args = args}
			c.g, c.e = command_editor(s, args)
			return r.run(c)
		},
	})
}

@(private = "file")
code :: proc(c: base.Key_Code) -> u32 {return u32(c)}
@(private = "file")
k_then :: proc(second: u32) -> u32 {return base.key_chord(CMD | u32(base.Key_Code.Key_K), second)}
@(private = "file")
has :: proc(name: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_has(name)}
@(private = "file")
no :: proc(name: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_not(name)}
@(private = "file")
all_of :: proc(list: ..^platform.Context_Key_Expression) -> ^platform.Context_Key_Expression {return platform.context_key_expr_and(..list)}

// The command ends when the promise does, and reports its error.
@(private = "file")
until :: proc(p: ^base.Promise($T)) -> ^base.Promise(base.Js_Value) {
	defer base.promise_release(p)
	out := base.promise_create(base.Js_Value)
	_ = base.promise_then(p, base.promise_retain(out), proc(data: rawptr, _: T, err: base.Error) {
		out := cast(^base.Promise(base.Js_Value))data
		if err != nil do base.promise_reject(out, err)
		else do base.promise_resolve(out, base.Js_Value(nil))
		base.promise_release(out)
	}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(base.Js_Value))data)})
	return out
}

@(private = "file")
show :: proc(g: ^Editor_Group, e: ^Open_Editor) -> ^base.Promise(base.Js_Value) {
	area_activate(g.area, g)
	return until(group_show(g, e))
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
register_editor_commands :: proc() {
	register_editor_menus()
	register_close_commands()
	register_group_commands()
	register_move_commands()
	register_tab_commands()
	register_navigation_commands()
	register_save_commands()
	register_resource_commands()
	register_document_commands()
	register_view_setting_commands()
}

@(private = "file")
register_editor_menus :: proc() {
	register_submenu(platform.MENU_MENUBAR_VIEW_MENU, platform.MENU_MENUBAR_LAYOUT_MENU, "Editor Layout", "2_appearance", 2, "Editor &&Layout")
	register_submenu(platform.MENU_MENUBAR_GO_MENU, platform.MENU_MENUBAR_SWITCH_EDITOR_MENU, "Switch Editor", "2_editor_nav", 1, "Switch &&Editor")
	register_submenu(platform.MENU_MENUBAR_GO_MENU, platform.MENU_MENUBAR_SWITCH_GROUP_MENU, "Switch Group", "2_editor_nav", 2, "Switch &&Group")
	register_submenu(platform.MENU_EDITOR_TITLE_CONTEXT, platform.MENU_EDITOR_SPLIT_MOVE_SUBMENU, "Split & Move", "5_split", 15)
	register_submenu(platform.MENU_EDITOR_TABS_BAR_CONTEXT, platform.MENU_EDITOR_TABS_BAR_SHOW_TABS_SUBMENU, "Tab Bar", "4_config", 10)
	register_submenu(platform.MENU_EDITOR_TABS_BAR_CONTEXT, platform.MENU_EDITOR_ACTIONS_POSITION_SUBMENU, "Editor Actions Position", "4_config", 20)

	// Shorter titles than those of the palette
	Item :: struct {
		menu:      platform.Menu_Id,
		id, title: string,
		group:     string,
		order:     f64,
		when_:     ^platform.Context_Key_Expression,
	}
	title, tab, bar, empty, move := platform.MENU_EDITOR_TITLE, platform.MENU_EDITOR_TITLE_CONTEXT, platform.MENU_EDITOR_TABS_BAR_CONTEXT, platform.MENU_EMPTY_EDITOR_GROUP_CONTEXT, platform.MENU_EDITOR_SPLIT_MOVE_SUBMENU
	file, layout, switch_editor, switch_group := platform.MENU_MENUBAR_FILE_MENU, platform.MENU_MENUBAR_LAYOUT_MENU, platform.MENU_MENUBAR_SWITCH_EDITOR_MENU, platform.MENU_MENUBAR_SWITCH_GROUP_MENU
	text := has("textCompareEditorVisible")
	items := [?]Item {
		{tab, "workbench.action.closeActiveEditor", "Close", "1_close", 10, nil},
		{tab, "workbench.action.closeOtherEditors", "Close Others", "1_close", 20, nil},
		{tab, "workbench.action.closeEditorsToTheRight", "Close to the Right", "1_close", 30, nil},
		{tab, "workbench.action.closeUnmodifiedEditors", "Close Saved", "1_close", 40, nil},
		{tab, "workbench.action.closeEditorsInGroup", "Close All", "1_close", 50, nil},
		{tab, "workbench.action.reopenWithEditor", "Reopen Editor With...", "1_open", 10, has("activeEditorCanToggle")},
		{tab, "copyFilePath", "Copy Path", "1_cutcopypaste", 10, has("isFileSystemResource")},
		{tab, "copyRelativeFilePath", "Copy Relative Path", "1_cutcopypaste", 20, has("isFileSystemResource")},
		{tab, "revealFileInOS", "Reveal in Finder", "2_files", 20, all_of(has("isFileSystemResource"), has("isMac"))},
		{tab, "workbench.action.keepEditor", "Keep Open", "3_preview", 10, no("activeEditorIsNotPreview")},
		{tab, "workbench.action.pinEditor", "Pin", "3_preview", 20, no("activeEditorIsPinned")},
		{tab, "workbench.action.unpinEditor", "Unpin", "3_preview", 20, has("activeEditorIsPinned")},
		{tab, "selectForCompare", "Select for Compare", "3_compare", 30, has("isFileSystemResource")},
		{tab, "compareFiles", "Compare with Selected", "3_compare", 20, all_of(has("resourceSelectedForCompare"), has("isFileSystemResource"))},
		{tab, "workbench.files.action.compareWithSaved", "Compare with Saved", "3_compare", 10, all_of(has("isFileSystemResource"), has("activeEditorIsDirty"))},
		{tab, "workbench.action.splitEditor", "Split Editor", "5_split", 10, nil},
		{move, "workbench.action.splitEditorUp", "Split Up", "1_split", 10, nil},
		{move, "workbench.action.splitEditorDown", "Split Down", "1_split", 20, nil},
		{move, "workbench.action.splitEditorLeft", "Split Left", "1_split", 30, nil},
		{move, "workbench.action.splitEditorRight", "Split Right", "1_split", 40, nil},
		{move, "workbench.action.moveEditorToAboveGroup", "Move Above", "2_move", 10, nil},
		{move, "workbench.action.moveEditorToBelowGroup", "Move Below", "2_move", 20, nil},
		{move, "workbench.action.moveEditorToLeftGroup", "Move Left", "2_move", 30, nil},
		{move, "workbench.action.moveEditorToRightGroup", "Move Right", "2_move", 40, nil},
		{title, "workbench.action.showEditorsInActiveGroup", "Show Opened Editors", "3_open", 10, nil},
		{title, "workbench.action.closeEditorsInGroup", "Close All", "5_close", 10, nil},
		{title, "workbench.action.closeUnmodifiedEditors", "Close Saved", "5_close", 20, nil},
		{title, "workbench.action.toggleMaximizeEditorGroup", "Maximize Group", "8_group_operations", 5, has("multipleEditorGroups")},
		{title, "workbench.action.toggleEditorGroupLock", "Lock Group", "8_group_operations", 10, has("multipleEditorGroups")},
		{title, "toggle.diff.renderSideBySide", "Inline View", "1_diff", 10, text},
		{title, "diffEditor.toggleCollapseUnchangedRegions", "Show All Lines", "1_diff", 20, text},
		{title, "toggle.diff.ignoreTrimWhitespace", "Show Leading/Trailing Whitespace Differences", "1_diff", 30, text},
		{title, "workbench.action.compareEditor.swapSides", "Swap Left and Right Side", "1_diff", 40, text},
		{empty, "workbench.action.splitEditorUp", "Split Up", "2_split", 10, nil},
		{empty, "workbench.action.splitEditorDown", "Split Down", "2_split", 20, nil},
		{empty, "workbench.action.splitEditorLeft", "Split Left", "2_split", 30, nil},
		{empty, "workbench.action.splitEditorRight", "Split Right", "2_split", 40, nil},
		{empty, "workbench.action.toggleEditorGroupLock", "Lock Group", "4_lock", 10, has("multipleEditorGroups")},
		{empty, "workbench.action.closeGroup", "Close", "5_close", 10, has("multipleEditorGroups")},
		{bar, "workbench.action.splitEditorUp", "Split Up", "2_split", 10, nil},
		{bar, "workbench.action.splitEditorDown", "Split Down", "2_split", 20, nil},
		{bar, "workbench.action.splitEditorLeft", "Split Left", "2_split", 30, nil},
		{bar, "workbench.action.splitEditorRight", "Split Right", "2_split", 40, nil},
		{file, "workbench.action.files.newUntitledFile", "&&New Text File", "1_new", 1, nil},
		{file, "workbench.action.files.save", "&&Save", "4_save", 1, nil},
		{file, "workbench.action.files.saveAs", "Save &&As...", "4_save", 2, nil},
		{file, "workbench.action.files.saveAll", "Save A&&ll", "4_save", 3, nil},
		{file, "workbench.action.toggleAutoSave", "A&&uto Save", "5_autosave", 1, nil},
		{file, "workbench.action.files.revert", "Re&&vert File", "6_close", 1, nil},
		{file, "workbench.action.closeActiveEditor", "&&Close Editor", "6_close", 2, nil},
		{layout, "workbench.action.splitEditorUp", "Split &&Up", "1_split", 1, nil},
		{layout, "workbench.action.splitEditorDown", "Split &&Down", "1_split", 2, nil},
		{layout, "workbench.action.splitEditorLeft", "Split &&Left", "1_split", 3, nil},
		{layout, "workbench.action.splitEditorRight", "Split &&Right", "1_split", 4, nil},
		{layout, "workbench.action.editorLayoutSingle", "&&Single", "4_layouts", 1, nil},
		{layout, "workbench.action.editorLayoutTwoColumns", "&&Two Columns", "4_layouts", 3, nil},
		{layout, "workbench.action.editorLayoutThreeColumns", "T&&hree Columns", "4_layouts", 4, nil},
		{layout, "workbench.action.editorLayoutTwoRows", "T&&wo Rows", "4_layouts", 5, nil},
		{layout, "workbench.action.editorLayoutThreeRows", "Three &&Rows", "4_layouts", 6, nil},
		{layout, "workbench.action.editorLayoutTwoByTwoGrid", "&&Grid (2x2)", "4_layouts", 7, nil},
		{layout, "workbench.action.editorLayoutTwoRowsRight", "Two R&&ows Right", "4_layouts", 8, nil},
		{layout, "workbench.action.editorLayoutTwoColumnsBottom", "Two &&Columns Bottom", "4_layouts", 9, nil},
		{layout, "workbench.action.toggleEditorGroupLayout", "&&Flip Layout", "5_flip", 1, nil},
		{switch_editor, "workbench.action.nextEditor", "&&Next Editor", "2_any", 1, nil},
		{switch_editor, "workbench.action.previousEditor", "&&Previous Editor", "2_any", 2, nil},
		{switch_editor, "workbench.action.nextEditorInGroup", "Next Editor in Group", "4_group", 1, nil},
		{switch_editor, "workbench.action.previousEditorInGroup", "Previous Editor in Group", "4_group", 2, nil},
		{switch_group, "workbench.action.focusFirstEditorGroup", "Group &&1", "1_focus_index", 1, nil},
		{switch_group, "workbench.action.focusSecondEditorGroup", "Group &&2", "1_focus_index", 2, nil},
		{switch_group, "workbench.action.focusThirdEditorGroup", "Group &&3", "1_focus_index", 3, nil},
		{switch_group, "workbench.action.focusFourthEditorGroup", "Group &&4", "1_focus_index", 4, nil},
		{switch_group, "workbench.action.focusFifthEditorGroup", "Group &&5", "1_focus_index", 5, nil},
		{switch_group, "workbench.action.focusNextGroup", "&&Next Group", "2_next_prev", 1, nil},
		{switch_group, "workbench.action.focusPreviousGroup", "&&Previous Group", "2_next_prev", 2, nil},
		{switch_group, "workbench.action.focusLeftGroup", "Group &&Left", "3_directional", 1, nil},
		{switch_group, "workbench.action.focusRightGroup", "Group &&Right", "3_directional", 2, nil},
		{switch_group, "workbench.action.focusAboveGroup", "Group &&Above", "3_directional", 3, nil},
		{switch_group, "workbench.action.focusBelowGroup", "Group &&Below", "3_directional", 4, nil},
		{platform.MENU_MENUBAR_RECENT_MENU, "workbench.action.reopenClosedEditor", "&&Reopen Closed Editor", "1_editor", 1, nil},
		{platform.MENU_MENUBAR_GO_MENU, "workbench.action.navigateBack", "&&Back", "1_history_nav", 1, nil},
		{platform.MENU_MENUBAR_GO_MENU, "workbench.action.navigateForward", "&&Forward", "1_history_nav", 2, nil},
		{platform.MENU_MENUBAR_GO_MENU, "workbench.action.navigateToLastEditLocation", "&&Last Edit Location", "1_history_nav", 3, nil},
	}
	for i in items {
		plain, _ := strings.remove_all(i.title, "&&", context.temp_allocator)
		register_menu_item(i.menu, i.id, sh_intern(plain), i.group, i.order, i.when_, i.title if strings.contains(i.title, "&&") else "")
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Closing

@(private = "file")
Close :: enum {
	Active,
	Pinned,
	Others,
	Group,
	Saved,
	Right,
	Left,
	Other_Groups,
	All,
	All_Groups,
	Group_And_Editors,
	Everywhere,
	Empty_Group,
}

@(private = "file")
register_close_commands :: proc() {
	several := has("multipleEditorGroups")
	command("workbench.action.closeActiveEditor", "Close Editor", close, {arg = int(Close.Active), key = CMD | code(.Key_W)})
	command("workbench.action.closeActivePinnedEditor", "Close Pinned Editor", close, {arg = int(Close.Pinned), when_ = has("activeEditorIsPinned")})
	command("workbench.action.closeOtherEditors", "Close Other Editors in Group", close, {arg = int(Close.Others), mac = CMD | ALT | code(.Key_T)})
	command("workbench.action.closeEditorsInGroup", "Close All Editors in Group", close, {arg = int(Close.Group), key = k_then(code(.Key_W))})
	command("workbench.action.closeUnmodifiedEditors", "Close Saved Editors in Group", close, {arg = int(Close.Saved), key = k_then(code(.Key_U))})
	command("workbench.action.closeEditorsToTheRight", "Close Editors to the Right in Group", close, {arg = int(Close.Right), when_ = no("activeEditorIsLastInGroup")})
	command("workbench.action.closeEditorsToTheLeft", "Close Editors to the Left in Group", close, {arg = int(Close.Left)})
	command("workbench.action.closeEditorsInOtherGroups", "Close Editors in Other Groups", close, {arg = int(Close.Other_Groups)})
	command("workbench.action.closeEditorInAllGroups", "Close Editor in All Groups", close, {arg = int(Close.Everywhere)})
	command("workbench.action.closeAllEditors", "Close All Editors", close, {arg = int(Close.All), key = k_then(CMD | code(.Key_W))})
	command("workbench.action.closeAllGroups", "Close All Editor Groups", close, {arg = int(Close.All_Groups), key = k_then(CMD | SHIFT | code(.Key_W))})
	command("workbench.action.closeEditorsAndGroup", "Close Editor Group", close, {arg = int(Close.Group_And_Editors), when_ = several})
	command("workbench.action.closeGroup", "Close Empty Editor Group", close, {
		arg = int(Close.Empty_Group), hidden = true, key = CMD | code(.Key_W), key_when = all_of(has("activeEditorGroupEmpty"), several), weight = int(platform.Keybinding_Weight.Workbench_Contrib) + 1,
	})
	command("workbench.action.reopenClosedEditor", "Reopen Closed Editor", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		reopen_closed_editor(c.s)
		return nil
	}, {key = CMD | SHIFT | code(.Key_T)})
	command("workbench.action.clearEditorHistory", "Clear Editor History", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		ed_ask(c.w, .Warning, "Do you want to clear the history of recently opened editors?", "This action is irreversible!", {"&&Clear"}, true, rawptr(uintptr(c.w.id)), proc(data: rawptr, choice: int) {
			w := application_get_window(int(uintptr(data)))
			if choice == 0 && w != nil do clear_editor_history(editors_of(w))
		})
		return nil
	})
}

@(private = "file")
close :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
	s, g, e := c.s, c.g, c.e
	what := Close(c.arg)
	list := make([dynamic]^Open_Editor, context.temp_allocator)
	switch what {
	case .Active, .Pinned:
		if e == nil do return nil
		if what == .Active && len(c.args) == 0 && group_is_sticky(g, e) {
			switch sh_string(c.w, "workbench.editor.preventPinnedEditorClose", "keyboardAndMouse") {
			case "keyboard", "keyboardAndMouse":
				// Goes to the next one that is not pinned, as upstream does
				for other in g.mru do if !group_is_sticky(g, other) do return show(g, other)
				return nil
			}
		}
		append(&list, e)
	case .Others: for o in g.list do if o != e && !group_is_sticky(g, o) do append(&list, o)
	case .Group: for o in g.list do if !group_is_sticky(g, o) do append(&list, o)
	case .Saved: for o in g.list do if !group_is_sticky(g, o) && !editor_input_is_dirty(o.input) do append(&list, o)
	case .Right:
		if e == nil do return nil
		for o in g.list[group_index_of(g, e) + 1:] do if !group_is_sticky(g, o) do append(&list, o)
	case .Left:
		if e == nil do return nil
		for o in g.list[:group_index_of(g, e)] do if !group_is_sticky(g, o) do append(&list, o)
	case .Other_Groups: for other in s.groups do if other != g do for o in other.list do if !group_is_sticky(other, o) do append(&list, o)
	case .All: for other in s.groups do for o in other.list do if !group_is_sticky(other, o) do append(&list, o)
	case .Everywhere:
		if e == nil do return nil
		for other in s.groups do if o := group_find(other, e.input); o != nil do append(&list, o)
	case .Empty_Group:
		if len(g.list) == 0 do area_remove_group(s, g)
		return nil
	case .All_Groups: for other in s.groups do append(&list, ..other.list[:])
	case .Group_And_Editors: append(&list, ..g.list[:])
	}
	p := area_close(s, list[:])
	if what != .All_Groups && what != .Group_And_Editors do return until(p)

	// The groups go as well, also when the setting keeps empty ones
	Then :: struct {
		window, group: int,
	}
	then := sh_new(Then)
	then^ = {c.w.id, g.id if what == .Group_And_Editors else 0}
	_ = sh_then(p, then, proc(data: rawptr, result: Editor_Close_Result, _: base.Error) {
		then := cast(^Then)data
		s := editors_in(then.window)
		if s == nil || result != .Closed do return
		for g in slice.clone(s.groups[:], context.temp_allocator) do if (then.group == 0 || g.id == then.group) && len(g.list) == 0 do area_remove_group(s, g)
	}, proc(data: rawptr) {free(data, sh_heap())})
	return until(p)
}

// ---------------------------------------------------------------------------------------------------------------------
// Groups

@(private = "file")
FIRST_OR_SIDE :: -1

@(private = "file")
register_group_commands :: proc() {
	several := has("multipleEditorGroups")
	command("workbench.action.splitEditor", "Split Editor", split, {
		arg = FIRST_OR_SIDE, key = CMD | code(.Backslash), icon = base.CODICON_SPLIT_HORIZONTAL, menus = {{id = platform.MENU_EDITOR_TITLE, group = "navigation", order = 100}},
	})
	command("workbench.action.splitEditorOrthogonal", "Split Editor Orthogonal", split, {arg = FIRST_OR_SIDE - 1, key = k_then(CMD | code(.Backslash))})
	command("workbench.action.splitEditorLeft", "Split Editor Left", split, {arg = int(Grid_Direction.Left)})
	command("workbench.action.splitEditorRight", "Split Editor Right", split, {arg = int(Grid_Direction.Right)})
	command("workbench.action.splitEditorUp", "Split Editor Up", split, {arg = int(Grid_Direction.Up)})
	command("workbench.action.splitEditorDown", "Split Editor Down", split, {arg = int(Grid_Direction.Down)})
	new_group :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		group_focus(area_add_group(c.s, c.g, Grid_Direction(c.arg), true))
		return nil
	}
	command("workbench.action.newGroupLeft", "New Editor Group to the Left", new_group, {arg = int(Grid_Direction.Left)})
	command("workbench.action.newGroupRight", "New Editor Group to the Right", new_group, {arg = int(Grid_Direction.Right)})
	command("workbench.action.newGroupAbove", "New Editor Group Above", new_group, {arg = int(Grid_Direction.Up)})
	command("workbench.action.newGroupBelow", "New Editor Group Below", new_group, {arg = int(Grid_Direction.Down)})
	command("workbench.action.joinTwoGroups", "Join Editor Group with Next Group", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		groups := area_groups_in_order(c.s)
		if len(groups) < 2 do return nil
		i := position_of(groups, c.g)
		target := groups[(i + 1) % len(groups)]
		area_merge(c.s, c.g, target)
		area_activate(c.s, target)
		group_focus(target)
		return nil
	})
	command("workbench.action.joinAllGroups", "Join All Editor Groups", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		for g in area_groups_in_order(c.s) do if g != c.g do area_merge(c.s, g, c.g)
		group_focus(c.g)
		return nil
	})

	// Focus
	names := [?]string{"First", "Second", "Third", "Fourth", "Fifth", "Sixth", "Seventh", "Eighth"}
	for name, i in names {
		command(sh_intern(fmt.tprintf("workbench.action.focus%sEditorGroup", name)), sh_intern(fmt.tprintf("Focus %s Editor Group", name)), proc(c: Call) -> ^base.Promise(base.Js_Value) {
			groups := area_groups_in_order(c.s)
			g: ^Editor_Group
			if c.arg < len(groups) do g = groups[c.arg]
			else if c.arg == len(groups) do g = area_add_group(c.s, groups[len(groups) - 1], area_side_direction(c.s)) // the next number makes one
			else do return nil
			area_activate(c.s, g)
			group_focus(g)
			return nil
		}, {arg = i, key = CMD | (code(.Digit1) + u32(i))})
	}
	step :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		groups := area_groups_in_order(c.s)
		g := groups[(position_of(groups, c.g) + c.arg + len(groups)) % len(groups)]
		area_activate(c.s, g)
		group_focus(g)
		return nil
	}
	command("workbench.action.focusNextGroup", "Focus Next Editor Group", step, {arg = 1})
	command("workbench.action.focusPreviousGroup", "Focus Previous Editor Group", step, {arg = -1})
	command("workbench.action.navigateEditorGroups", "Navigate Between Editor Groups", step, {arg = 1})
	focus_last :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		groups := area_groups_in_order(c.s)
		area_activate(c.s, groups[len(groups) - 1])
		group_focus(c.s.active)
		return nil
	}
	command("workbench.action.focusLastEditorGroup", "Focus Last Editor Group", focus_last)
	command("workbench.action.focusActiveEditorGroup", "Focus Active Editor Group", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		group_focus(c.g)
		return nil
	})
	beside :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if g := area_neighbor(c.s, c.g, Grid_Direction(c.arg)); g != nil {
			area_activate(c.s, g)
			group_focus(g)
		}
		return nil
	}
	command("workbench.action.focusLeftGroup", "Focus Left Editor Group", beside, {arg = int(Grid_Direction.Left), key = k_then(CMD | code(.Left_Arrow))})
	command("workbench.action.focusRightGroup", "Focus Right Editor Group", beside, {arg = int(Grid_Direction.Right), key = k_then(CMD | code(.Right_Arrow))})
	command("workbench.action.focusAboveGroup", "Focus Editor Group Above", beside, {arg = int(Grid_Direction.Up), key = k_then(CMD | code(.Up_Arrow))})
	command("workbench.action.focusBelowGroup", "Focus Editor Group Below", beside, {arg = int(Grid_Direction.Down), key = k_then(CMD | code(.Down_Arrow))})

	// Moving a group
	move :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		direction := Grid_Direction(c.arg)
		target := area_neighbor(c.s, c.g, direction)
		if target == nil do return nil
		grid_move_view(c.s.grid, &c.g.item, Grid_Sizing_Distribute{}, &target.item, direction)
		group_focus(c.g)
		area_schedule_save(c.s)
		return nil
	}
	command("workbench.action.moveActiveEditorGroupLeft", "Move Editor Group Left", move, {arg = int(Grid_Direction.Left), key = k_then(code(.Left_Arrow)), when_ = several})
	command("workbench.action.moveActiveEditorGroupRight", "Move Editor Group Right", move, {arg = int(Grid_Direction.Right), key = k_then(code(.Right_Arrow)), when_ = several})
	command("workbench.action.moveActiveEditorGroupUp", "Move Editor Group Up", move, {arg = int(Grid_Direction.Up), key = k_then(code(.Up_Arrow)), when_ = several})
	command("workbench.action.moveActiveEditorGroupDown", "Move Editor Group Down", move, {arg = int(Grid_Direction.Down), key = k_then(code(.Down_Arrow)), when_ = several})
	duplicate :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		list := slice.clone(c.g.list[:], context.temp_allocator)
		active := c.g.active
		g := area_add_group(c.s, c.g, Grid_Direction(c.arg), true)
		for e in list do if e != active do area_transfer(c.s, e, g, true, focus = false)
		if active != nil do area_transfer(c.s, active, g, true, index = position_in(list, active))
		return nil
	}
	command("workbench.action.duplicateActiveEditorGroupLeft", "Duplicate Editor Group Left", duplicate, {arg = int(Grid_Direction.Left)})
	command("workbench.action.duplicateActiveEditorGroupRight", "Duplicate Editor Group Right", duplicate, {arg = int(Grid_Direction.Right)})
	command("workbench.action.duplicateActiveEditorGroupUp", "Duplicate Editor Group Up", duplicate, {arg = int(Grid_Direction.Up)})
	command("workbench.action.duplicateActiveEditorGroupDown", "Duplicate Editor Group Down", duplicate, {arg = int(Grid_Direction.Down)})

	// Sizes
	command("workbench.action.evenEditorWidths", "Reset Editor Group Sizes", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		grid_exit_maximized(c.s.grid)
		grid_distribute_view_sizes(c.s.grid)
		return nil
	})
	command("workbench.action.toggleEditorWidths", "Toggle Editor Group Sizes", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if grid_is_view_expanded(c.s.grid, &c.g.item) do grid_distribute_view_sizes(c.s.grid)
		else do grid_expand_view(c.s.grid, &c.g.item)
		return nil
	})
	command("workbench.action.minimizeOtherEditors", "Expand Editor Group", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		grid_expand_view(c.s.grid, &c.g.item)
		return nil
	}, {when_ = several})
	command("workbench.action.minimizeOtherEditorsHideSidebar", "Expand Editor Group and Hide Side Bars", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		layout_set_visible(c.w, .Side_Bar, false)
		layout_set_visible(c.w, .Auxiliary_Bar, false)
		grid_expand_view(c.s.grid, &c.g.item)
		return nil
	})
	command("workbench.action.toggleMaximizeEditorGroup", "Toggle Maximize Editor Group", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if grid_has_maximized_view(c.s.grid) do grid_exit_maximized(c.s.grid)
		else if len(c.s.groups) > 1 {
			area_activate(c.s, c.g)
			grid_maximize_view(c.s.grid, &c.g.item)
		}
		return nil
	}, {key = k_then(CMD | code(.Key_M)), when_ = several})
	command("workbench.action.toggleEditorGroupLock", "Toggle Editor Group Lock", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		c.g.locked = !c.g.locked
		dom_locked(c.g)
		return nil
	}, {toggled = has("activeEditorGroupLocked")})

	// Arrangements
	arrange :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		switch c.arg {
		case 0: area_arrange(c.s, false, {1})
		case 1: area_arrange(c.s, false, {1, 1})
		case 2: area_arrange(c.s, false, {1, 1, 1})
		case 3: area_arrange(c.s, true, {1, 1})
		case 4: area_arrange(c.s, true, {1, 1, 1})
		case 5: area_arrange(c.s, true, {2, 2})
		case 6: area_arrange(c.s, false, {1, 2})
		case 7: area_arrange(c.s, true, {1, 2})
		}
		return nil
	}
	command("workbench.action.editorLayoutSingle", "Single Column Editor Layout", arrange, {arg = 0})
	command("workbench.action.editorLayoutTwoColumns", "Two Columns Editor Layout", arrange, {arg = 1})
	command("workbench.action.editorLayoutThreeColumns", "Three Columns Editor Layout", arrange, {arg = 2})
	command("workbench.action.editorLayoutTwoRows", "Two Rows Editor Layout", arrange, {arg = 3})
	command("workbench.action.editorLayoutThreeRows", "Three Rows Editor Layout", arrange, {arg = 4})
	command("workbench.action.editorLayoutTwoByTwoGrid", "Grid Editor Layout (2x2)", arrange, {arg = 5})
	command("workbench.action.editorLayoutTwoRowsRight", "Two Rows Right Editor Layout", arrange, {arg = 6})
	command("workbench.action.editorLayoutTwoColumnsBottom", "Two Columns Bottom Editor Layout", arrange, {arg = 7})
	command("workbench.action.toggleEditorGroupLayout", "Toggle Vertical/Horizontal Editor Layout", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		grid_set_orientation(c.s.grid, .Vertical if grid_orientation(c.s.grid) == .Horizontal else .Horizontal)
		area_schedule_save(c.s)
		return nil
	}, {mac = CMD | ALT | code(.Digit0), key = SHIFT | ALT | code(.Digit0)})
}

@(private = "file")
dom_locked :: proc(g: ^Editor_Group) {
	group_update_keys(g)
	tabs_update(g.tabs)
	area_schedule_save(g.area)
}

@(private = "file")
position_of :: proc(groups: []^Editor_Group, g: ^Editor_Group) -> int {
	for other, i in groups do if other == g do return i
	return 0
}

@(private = "file")
position_in :: proc(list: []^Open_Editor, e: ^Open_Editor) -> int {
	for other, i in list do if other == e do return i
	return 0
}

@(private = "file")
split :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
	direction := area_side_direction(c.s)
	if c.arg >= 0 do direction = Grid_Direction(c.arg)
	else if c.arg != FIRST_OR_SIDE do direction = .Right if direction == .Down else .Down
	g := area_add_group(c.s, c.g, direction, true)
	if c.e != nil do area_transfer(c.s, c.e, g, .Singleton not_in c.e.input.capabilities)
	else do group_focus(g)
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Moving editors

@(private = "file")
Target :: enum {
	Next,
	Previous,
	First,
	Last,
	Left,
	Right,
	Above,
	Below,
}

@(private = "file")
register_move_commands :: proc() {
	Entry :: struct {
		target:   Target,
		id, name: string,
		mac:      u32,
	}
	entries := [?]Entry {
		{.Next, "Next", "Next", CMD | CTRL | code(.Right_Arrow)},
		{.Previous, "Previous", "Previous", CMD | CTRL | code(.Left_Arrow)},
		{.First, "First", "First", CMD | CTRL | code(.Digit1)},
		{.Last, "Last", "Last", CMD | CTRL | code(.Digit9)},
		{.Left, "Left", "Left", 0},
		{.Right, "Right", "Right", 0},
		{.Above, "Above", "Above", 0},
		{.Below, "Below", "Below", 0},
	}
	for e in entries {
		command(sh_intern(fmt.tprintf("workbench.action.moveEditorTo%sGroup", e.id)), sh_intern(fmt.tprintf("Move Editor into %s Group", e.name)), proc(c: Call) -> ^base.Promise(base.Js_Value) {
			return to_group(c, false)
		}, {arg = int(e.target), mac = e.mac})
		command(sh_intern(fmt.tprintf("workbench.action.splitEditorTo%sGroup", e.id)), sh_intern(fmt.tprintf("Split Editor into %s Group", e.name)), proc(c: Call) -> ^base.Promise(base.Js_Value) {
			return to_group(c, true)
		}, {arg = int(e.target)})
	}
	within :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if c.e == nil do return nil
		i := group_index_of(c.g, c.e) + c.arg
		if i >= 0 && i < len(c.g.list) do group_move_within(c.g, c.e, i)
		return nil
	}
	command("workbench.action.moveEditorLeftInGroup", "Move Editor Left", within, {arg = -1, key = CMD | SHIFT | code(.Page_Up), mac = k_then(CMD | SHIFT | code(.Left_Arrow))})
	command("workbench.action.moveEditorRightInGroup", "Move Editor Right", within, {arg = 1, key = CMD | SHIFT | code(.Page_Down), mac = k_then(CMD | SHIFT | code(.Right_Arrow))})
}

@(private = "file")
to_group :: proc(c: Call, copy: bool) -> ^base.Promise(base.Js_Value) {
	if c.e == nil do return nil
	groups := area_groups_in_order(c.s)
	i := position_of(groups, c.g)
	target: ^Editor_Group
	directions := #partial [Target]Grid_Direction{.Left = .Left, .Right = .Right, .Above = .Up, .Below = .Down}
	what := Target(c.arg)
	switch what {
	case .Next:
		if i + 1 < len(groups) do target = groups[i + 1]
		else if len(c.g.list) > 1 || copy do target = area_add_group(c.s, c.g, area_side_direction(c.s))
	case .Previous: if i > 0 do target = groups[i - 1]
	case .First: target = groups[0]
	case .Last: target = groups[len(groups) - 1]
	case .Left, .Right, .Above, .Below:
		target = area_neighbor(c.s, c.g, directions[what])
		// Alone in its group, a new one would only take the place of the old one
		if target == nil && (len(c.g.list) > 1 || copy) do target = area_add_group(c.s, c.g, directions[what])
	}
	if target == nil || target == c.g do return nil
	area_activate(c.s, target)
	area_transfer(c.s, c.e, target, copy && .Singleton not_in c.e.input.capabilities)
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Tabs

@(private = "file")
Editors_Of :: enum {
	All,
	All_By_Use,
	Group,
	Group_By_Use,
}

@(private = "file")
register_tab_commands :: proc() {
	mode := [?][3]string {
		{"workbench.action.showMultipleEditorTabs", "Show Multiple Editor Tabs", "multiple"},
		{"workbench.action.showEditorTab", "Show Single Editor Tab", "single"},
		{"workbench.action.hideEditorTabs", "Hide Editor Tabs", "none"},
	}
	short := [?]string{"Multiple Tabs", "Single Tab", "Hidden"}
	for m, i in mode {
		command(m[0], m[1], proc(c: Call) -> ^base.Promise(base.Js_Value) {
			values := [?]string{"multiple", "single", "none"}
			setting_update(c.w, "workbench.editor.showTabs", values[c.arg])
			return nil
		}, {arg = i, toggled = platform.context_key_expr_equals("config.workbench.editor.showTabs", m[2])})
		register_menu_item(platform.MENU_EDITOR_TABS_BAR_SHOW_TABS_SUBMENU, m[0], short[i], "1_config", f64(i))
	}
	position := [?][3]string{{"workbench.action.editorActionsDefault", "Move Editor Actions to Tab Bar", "default"}, {"workbench.action.hideEditorActions", "Hide Editor Actions", "hidden"}}
	short_position := [?]string{"Tab Bar", "Hidden"}
	for p, i in position {
		command(p[0], p[1], proc(c: Call) -> ^base.Promise(base.Js_Value) {
			setting_update(c.w, "workbench.editor.editorActionsLocation", "hidden" if c.arg == 1 else "default")
			return nil
		}, {arg = i, toggled = platform.context_key_expr_equals("config.workbench.editor.editorActionsLocation", p[2])})
		register_menu_item(platform.MENU_EDITOR_ACTIONS_POSITION_SUBMENU, p[0], short_position[i], "1_config", f64(i))
	}

	command("workbench.action.pinEditor", "Pin Editor", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if c.e != nil do group_set_sticky(c.g, c.e, true)
		return nil
	}, {key = k_then(SHIFT | code(.Enter)), key_when = no("activeEditorIsPinned")})
	command("workbench.action.unpinEditor", "Unpin Editor", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if c.e != nil do group_set_sticky(c.g, c.e, false)
		return nil
	}, {key = k_then(SHIFT | code(.Enter)), key_when = has("activeEditorIsPinned")})
	command("workbench.action.keepEditor", "Keep Editor", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if c.e != nil do group_pin(c.g, c.e)
		return nil
	}, {key = k_then(code(.Enter))})
	command("workbench.action.toggleKeepEditors", "Toggle Keep Editors", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		setting_update(c.w, "workbench.editor.enablePreview", !sh_bool(c.w, "workbench.editor.enablePreview", true))
		return nil
	})

	// Going from tab to tab
	any_group :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		list := make([dynamic]^Open_Editor, context.temp_allocator)
		for g in area_groups_in_order(c.s) do append(&list, ..g.list[:])
		if len(list) == 0 do return nil
		e := list[(position_in(list[:], c.e) + c.arg + len(list)) % len(list)]
		return show(e.group, e)
	}
	command("workbench.action.nextEditor", "Open Next Editor", any_group, {arg = 1, key = CMD | code(.Page_Down), mac = CMD | ALT | code(.Right_Arrow), mac_too = CMD | SHIFT | code(.Bracket_Right)})
	command("workbench.action.previousEditor", "Open Previous Editor", any_group, {arg = -1, key = CMD | code(.Page_Up), mac = CMD | ALT | code(.Left_Arrow), mac_too = CMD | SHIFT | code(.Bracket_Left)})
	in_group :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if c.e == nil do return nil
		return show(c.g, c.g.list[(group_index_of(c.g, c.e) + c.arg + len(c.g.list)) % len(c.g.list)])
	}
	command("workbench.action.nextEditorInGroup", "Open Next Editor in Group", in_group, {arg = 1, key = k_then(CMD | code(.Page_Down)), mac = k_then(CMD | ALT | code(.Right_Arrow))})
	command("workbench.action.previousEditorInGroup", "Open Previous Editor in Group", in_group, {arg = -1, key = k_then(CMD | code(.Page_Up)), mac = k_then(CMD | ALT | code(.Left_Arrow))})
	at_index :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		i := c.arg if c.arg >= 0 else len(c.g.list) - 1
		if i < 0 || i >= len(c.g.list) do return nil
		return show(c.g, c.g.list[i])
	}
	for i in 0 ..< 9 {
		digit := code(.Digit1) + u32(i)
		command(sh_intern(fmt.tprintf("workbench.action.openEditorAtIndex%d", i + 1)), sh_intern(fmt.tprintf("Open Editor at Index %d", i + 1)), at_index, {arg = i, key = ALT | digit, mac = CTRL | digit, hidden = true})
	}
	command("workbench.action.firstEditorInGroup", "Open First Editor in Group", at_index, {arg = 0})
	command("workbench.action.lastEditorInGroup", "Open Last Editor in Group", at_index, {arg = -1, key = ALT | code(.Digit0), mac = CTRL | code(.Digit0)})
	recent :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if len(c.g.mru) < 2 do return nil
		return show(c.g, c.g.mru[1] if c.arg < 0 else c.g.mru[len(c.g.mru) - 1])
	}
	command("workbench.action.openPreviousRecentlyUsedEditorInGroup", "Open Previous Recently Used Editor in Group", recent, {arg = -1})
	command("workbench.action.openNextRecentlyUsedEditorInGroup", "Open Next Recently Used Editor in Group", recent, {arg = 1})

	// Lists
	command("workbench.action.showAllEditors", "Show All Editors By Appearance", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		pick_editor(c, .All)
		return nil
	}, {key = k_then(CMD | code(.Key_P)), mac = CMD | ALT | code(.Tab)})
	command("workbench.action.showAllEditorsByMostRecentlyUsed", "Show All Editors By Most Recently Used", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		pick_editor(c, .All_By_Use)
		return nil
	})
	command("workbench.action.showEditorsInActiveGroup", "Show Editors in Active Group By Most Recently Used", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		pick_editor(c, .Group_By_Use)
		return nil
	})
	// The key goes through the list while it is held, and letting go of Ctrl opens the editor
	in_picker := has(EDITORS_PICKER)
	command(MRU_PREVIOUS, "Quick Open Previous Recently Used Editor in Group", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		pick_editor(c, .Group_By_Use, MRU_PREVIOUS, 1)
		return nil
	}, {key = CMD | code(.Tab), mac = CTRL | code(.Tab), key_when = platform.context_key_expr_not(EDITORS_PICKER)})
	command(MRU_LEAST, "Quick Open Least Recently Used Editor in Group", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		pick_editor(c, .Group_By_Use, MRU_LEAST, -1)
		return nil
	}, {key = CMD | SHIFT | code(.Tab), mac = CTRL | SHIFT | code(.Tab), key_when = platform.context_key_expr_not(EDITORS_PICKER)})
	navigate :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		platform_ui.quick_input_service_navigate(c.w.ui.quick_input, c.arg > 0)
		return nil
	}
	command("workbench.action.quickOpenNavigateNextInEditorPicker", "Navigate Next in Quick Open", navigate, {arg = 1, hidden = true, key = CMD | code(.Tab), mac = CTRL | code(.Tab), key_when = in_picker, weight = 250})
	command("workbench.action.quickOpenNavigatePreviousInEditorPicker", "Navigate Previous in Quick Open", navigate, {arg = -1, hidden = true, key = CMD | SHIFT | code(.Tab), mac = CTRL | SHIFT | code(.Tab), key_when = in_picker, weight = 250})
}

@(private = "file")
EDITORS_PICKER :: "inEditorsPicker"
@(private = "file")
MRU_PREVIOUS :: "workbench.action.quickOpenPreviousRecentlyUsedEditorInGroup"
@(private = "file")
MRU_LEAST :: "workbench.action.quickOpenLeastRecentlyUsedEditorInGroup"

// `first`: which entry has the focus, from the end when negative.
@(private = "file")
pick_editor :: proc(c: Call, which: Editors_Of, navigate := "", first := 0) {
	Pick :: struct {
		window: int,
		list:   [dynamic]Editor_Reference, // the inputs are retained
	}
	p := sh_new(Pick)
	p.window, p.list.allocator = c.w.id, sh_heap()
	entries := make([dynamic]Pick_Entry, context.temp_allocator)
	add :: proc(c: Call, p: ^Pick, entries: ^[dynamic]Pick_Entry, e: ^Open_Editor) {
		a := context.temp_allocator
		label := e.input.get_name(e.input, a)
		if editor_input_is_dirty(e.input) do label = strings.concatenate({label, " \u25CF"}, a)
		append(entries, Pick_Entry{label = label, description = e.input.get_description(e.input, .Medium, a) if e.input.get_description != nil else "", icon_class = "codicon codicon-file"})
		append(&p.list, Editor_Reference{e.group.id, editor_input_retain(e.input)})
	}
	groups := area_groups_in_order(c.s)
	switch which {
	case .Group: for e in c.g.list do add(c, p, &entries, e)
	case .Group_By_Use: for e in c.g.mru do add(c, p, &entries, e)
	case .All, .All_By_Use:
		order := c.s.mru[:] if which == .All_By_Use else groups
		for g in order {
			if len(groups) > 1 && len(g.list) > 0 {
				append(&entries, Pick_Entry{label = fmt.tprintf("Group %d", position_of(groups, g) + 1), separator = true})
				append(&p.list, Editor_Reference{})
			}
			for e in (g.mru if which == .All_By_Use else g.list) do add(c, p, &entries, e)
		}
	}
	active := 0
	if n := len(entries); n > 0 do active = clamp(first if first >= 0 else n + first, 0, n - 1)
	if which == .All do for r, i in p.list do if c.e != nil && r.group == c.g.id && r.input == c.e.input do active = i
	ed_pick(c.w, entries[:], "Search editors to open", active, p, proc(data: rawptr, index: int) {
		p := cast(^Pick)data
		if w := application_get_window(p.window); index >= 0 && w != nil {
			r := p.list[index]
			if g := area_group_by_id(editors_of(w), r.group); g != nil do if e := group_find(g, r.input); e != nil {
				area_activate(g.area, g)
				base.promise_release(group_show(g, e))
			}
		}
		for r in p.list do if r.input != nil do editor_input_release(r.input)
		delete(p.list)
		free(p, sh_heap())
	}, navigate, EDITORS_PICKER)
}

// ---------------------------------------------------------------------------------------------------------------------
// History

@(private = "file")
register_navigation_commands :: proc() {
	go :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		history_go(c.s, c.arg)
		return nil
	}
	command("workbench.action.navigateBack", "Go Back", go, {arg = -1, category = "Go", key = ALT | code(.Left_Arrow), mac = CTRL | code(.Minus), when_ = has("canNavigateBack")})
	command("workbench.action.navigateForward", "Go Forward", go, {arg = 1, category = "Go", key = ALT | code(.Right_Arrow), mac = CTRL | SHIFT | code(.Minus), when_ = has("canNavigateForward")})
	command("workbench.action.navigateLast", "Go Previous", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		history_go_last(c.s)
		return nil
	}, {category = "Go"})
	command("workbench.action.navigateToLastEditLocation", "Go to Last Edit Location", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		history_go_to_last_edit(c.s)
		return nil
	}, {category = "Go", key = k_then(CMD | code(.Key_Q)), when_ = has("canNavigateToLastEditLocation")})
	focus_crumbs :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		breadcrumbs_focus(c.g.crumbs, c.arg == 1)
		return nil
	}
	crumbs := has("config.breadcrumbs.enabled")
	command("breadcrumbs.focus", "Focus Breadcrumbs", focus_crumbs, {key = CMD | SHIFT | code(.Semicolon), when_ = crumbs})
	command("breadcrumbs.focusAndSelect", "Focus and Select Breadcrumbs", focus_crumbs, {arg = 1, key = CMD | SHIFT | code(.Period), when_ = crumbs})
	command("breadcrumbs.toggle", "Toggle Breadcrumbs", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		setting_update(c.w, "breadcrumbs.enabled", !sh_bool(c.w, "breadcrumbs.enabled", true))
		return nil
	}, {mnemonic = "&&Breadcrumbs", toggled = crumbs, menus = {{id = platform.MENU_MENUBAR_APPEARANCE_MENU, group = "4_editor", order = 2}}})
}

// ---------------------------------------------------------------------------------------------------------------------
// Saving

@(private = "file")
Save :: enum {
	Active,
	As,
	Unformatted,
	All,
	In_Group,
	Files, // no untitled ones
}

@(private = "file")
register_save_commands :: proc() {
	save :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		what := Save(c.arg)
		switch what {
		case .Active, .As, .Unformatted:
			if c.e == nil do return nil
			group_pin(c.g, c.e) // who saves a file wants to keep it
			return until(save_inputs(c.s, {c.e.input}, {force = true, skip_participants = what == .Unformatted}, what == .As))
		case .All, .In_Group, .Files:
			list := make([dynamic]^Editor_Input, context.temp_allocator)
			for input in dirty_inputs(c.s) {
				if what == .In_Group && group_find(c.g, input) == nil do continue
				if what == .Files && .Untitled in input.capabilities do continue
				append(&list, input)
			}
			return until(save_inputs(c.s, list[:], {}, false))
		}
		return nil
	}
	command("workbench.action.files.save", "Save", save, {arg = int(Save.Active), category = "File", key = CMD | code(.Key_S)})
	command("workbench.action.files.saveAs", "Save As...", save, {arg = int(Save.As), category = "File", key = CMD | SHIFT | code(.Key_S)})
	command("workbench.action.files.saveWithoutFormatting", "Save without Formatting", save, {arg = int(Save.Unformatted), category = "File", key = k_then(code(.Key_S))})
	command("workbench.action.files.saveAll", "Save All", save, {arg = int(Save.All), category = "File", mac = CMD | ALT | code(.Key_S)})
	command("workbench.action.files.saveAllInGroup", "Save All in Group", save, {arg = int(Save.In_Group), category = "File"})
	command("workbench.action.files.saveFiles", "Save All Files", save, {arg = int(Save.Files), category = "File"})
	command("workbench.action.files.revert", "Revert File", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if c.e == nil || c.e.input.revert == nil do return nil
		return until(c.e.input.revert(c.e.input, {force = true}))
	}, {category = "File", when_ = has("activeEditorCanRevert")})
	command("workbench.action.files.newUntitledFile", "New Untitled Text File", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		input := untitled_input_create(c.w, language_id = sh_arg_string(c.args, 0))
		defer editor_input_release(input)
		return until(c.w.editors.open_input(c.w.editors.data, input, {pinned = true}, .Active_Group))
	}, {category = "File", key = CMD | code(.Key_N)})
	command("workbench.action.toggleAutoSave", "Toggle Auto Save", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		setting_update(c.w, "files.autoSave", "afterDelay" if sh_string(c.w, "files.autoSave", "off") == "off" else "off")
		return nil
	}, {category = "File", toggled = platform.context_key_expr_not_equals("config.files.autoSave", "off")})

	readonly :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if c.e == nil do return nil
		f := text_file_of_input(c.e.input)
		if f == nil || f.kind != .File do return nil
		switch c.arg {
		case 0: text_file_set_session_readonly(f, true)
		case 1: text_file_set_session_readonly(f, false)
		case 2: text_file_set_session_readonly(f, !text_file_is_readonly(f))
		case 3: text_file_set_session_readonly(f, nil)
		}
		if c.arg != 0 && c.arg != 3 do text_file_allow_editing(f) // asks when the file has bytes that saving would lose
		return nil
	}
	on_disk := has("isFileSystemResource")
	command("workbench.action.files.setActiveEditorReadonlyInSession", "Set Active Editor Read-only in Session", readonly, {arg = 0, category = "File", when_ = on_disk})
	command("workbench.action.files.setActiveEditorWriteableInSession", "Set Active Editor Writeable in Session", readonly, {arg = 1, category = "File", when_ = on_disk})
	command("workbench.action.files.toggleActiveEditorReadonlyInSession", "Toggle Active Editor Read-only in Session", readonly, {arg = 2, category = "File", when_ = on_disk})
	command("workbench.action.files.resetActiveEditorReadonlyInSession", "Reset Active Editor Read-only in Session", readonly, {arg = 3, category = "File", when_ = on_disk})
}

// ---------------------------------------------------------------------------------------------------------------------
// The file of an editor, or the uri in the first argument, for the explorer and others

@(private = "file")
resource_of :: proc(c: Call) -> (uri: base.Uri, ok: bool) {
	if text := sh_arg_string(c.args, 0); text != "" do return base.uri_parse(text, allocator = context.temp_allocator), true
	if c.e == nil do return
	return c.e.input.resource.?
}

@(private = "file")
register_resource_commands :: proc() {
	copy_path :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		uri, ok := resource_of(c)
		if !ok do return nil
		label := platform.label_service_get_uri_label(c.w.services.labels, uri, {relative = c.arg == 1, no_prefix = true}, context.temp_allocator) if c.arg == 1 else base.uri_fs_path(uri, context.temp_allocator)
		platform.clipboard_service_write_text(c.w.services.clipboard, base.string_to_utf16(label, context.temp_allocator))
		return nil
	}
	command("copyFilePath", "Copy Path of Active File", copy_path, {category = "File", key = SHIFT | ALT | code(.Key_C), mac = CMD | ALT | code(.Key_C)})
	command("copyRelativeFilePath", "Copy Relative Path of Active File", copy_path, {arg = 1, category = "File", key = k_then(CMD | SHIFT | code(.Key_C)), mac = CMD | SHIFT | ALT | code(.Key_C)})
	command("revealFileInOS", "Reveal in Finder", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if uri, ok := resource_of(c); ok && uri.scheme == base.SCHEMAS_FILE do gfx.shell_reveal({base.uri_fs_path(uri, context.temp_allocator)})
		return nil
	}, {category = "File", key = SHIFT | ALT | code(.Key_R), mac = CMD | ALT | code(.Key_R)})
	command("workbench.action.files.showOpenedFileInNewWindow", "Open Active File in New Window", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if uri, ok := resource_of(c); ok && uri.scheme == base.SCHEMAS_FILE do application_open_paths({{path = base.uri_fs_path(uri, context.temp_allocator)}}, {window = c.w.id, new_window = true})
		return nil
	}, {category = "File", key = k_then(code(.Key_O))})

	// Comparing
	command("workbench.files.action.compareWithSaved", "Compare Active File with Saved", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if c.e != nil do if f := text_file_of_input(c.e.input); f != nil do text_file_compare_with_disk(f)
		return nil
	}, {category = "File", key = k_then(code(.Key_D))})
	command("selectForCompare", "Select for Compare", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		uri, ok := resource_of(c)
		if !ok do return nil
		if old, had := c.s.compare_with.?; had do base.uri_destroy(old, sh_heap())
		c.s.compare_with = base.uri_clone(uri, sh_heap())
		set_context(c.w.services.context_keys, "resourceSelectedForCompare", true)
		return nil
	}, {category = "File", hidden = true})
	command("compareFiles", "Compare with Selected", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		uri, ok := resource_of(c)
		other, selected := c.s.compare_with.?
		if !ok || !selected do return nil
		return until(open_diff_editor(c.w, other, uri, options = {pinned = true}))
	}, {category = "File", hidden = true})
	command("workbench.action.compareEditor.swapSides", "Swap Left and Right Editor Side", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if c.e == nil || c.e.input.type_id != DIFF_INPUT do return nil
		d := cast(^Diff_Input)c.e.input
		if d.original == nil || d.modified == nil do return nil
		return until(open_diff_editor(c.w, d.modified.resource, d.original.resource, options = {pinned = true}))
	}, {when_ = has("textCompareEditorVisible")})
	go :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if p := diff_pane_of(c.g); p != nil do diff_go_to_change(p, c.arg)
		return nil
	}
	diff := has("textCompareEditorVisible")
	command("workbench.action.compareEditor.nextChange", "Go to Next Change", go, {
		arg = 1, key = ALT | code(.F5), when_ = diff, key_when = diff, icon = base.CODICON_ARROW_DOWN, menus = {{id = platform.MENU_EDITOR_TITLE, group = "navigation", order = 11, when_ = diff}},
	})
	command("workbench.action.compareEditor.previousChange", "Go to Previous Change", go, {
		arg = -1, key = SHIFT | ALT | code(.F5), when_ = diff, key_when = diff, icon = base.CODICON_ARROW_UP, menus = {{id = platform.MENU_EDITOR_TITLE, group = "navigation", order = 10, when_ = diff}},
	})
	command("diffEditor.toggleCollapseUnchangedRegions", "Toggle Collapse Unchanged Regions", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if p := diff_pane_of(c.g); p != nil do diff_toggle_unchanged(p)
		return nil
	}, {when_ = diff})
	toggle :: proc(c: Call) -> ^base.Promise(base.Js_Value) {
		key := "diffEditor.renderSideBySide" if c.arg == 0 else "diffEditor.ignoreTrimWhitespace"
		setting_update(c.w, key, !sh_bool(c.w, key, true))
		return nil
	}
	command("toggle.diff.renderSideBySide", "Toggle Inline View", toggle, {arg = 0, when_ = diff, toggled = no("config.diffEditor.renderSideBySide")})
	command("toggle.diff.ignoreTrimWhitespace", "Show Leading/Trailing Whitespace Differences", toggle, {arg = 1, when_ = diff, toggled = no("config.diffEditor.ignoreTrimWhitespace")})
	command("workbench.action.reopenWithEditor", "Reopen Editor With...", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		reopen_with(c)
		return nil
	}, {when_ = has("activeEditorCanToggle")})
}

@(private = "file")
diff_pane_of :: proc(g: ^Editor_Group) -> ^Diff_Pane {
	if g.active == nil || g.pane == nil || g.active.input.type_id != DIFF_INPUT || g.pane.descriptor.id != DIFF_PANE do return nil
	return cast(^Diff_Pane)g.pane
}

@(private = "file")
reopen_with :: proc(c: Call) {
	uri, ok := resource_of(c)
	if !ok || c.e == nil do return
	Choice :: struct {
		window:    int,
		reference: Editor_Reference, // the input is retained
		uri:       base.Uri, // owned
		ids:       [dynamic]string, // of registered openers
		set:       bool, // chooses the default for these files
	}
	p := sh_new(Choice)
	p.window, p.reference, p.uri, p.ids.allocator = c.w.id, {c.g.id, editor_input_retain(c.e.input)}, base.uri_clone(uri, sh_heap()), sh_heap()
	ask :: proc(w: ^Workbench, p: ^Choice) {
		entries := make([dynamic]Pick_Entry, context.temp_allocator)
		clear(&p.ids)
		for opener, i in editors_for_resource(w, p.uri) {
			append(&entries, Pick_Entry{label = opener.label, description = "Default" if i == 0 else ""})
			append(&p.ids, opener.id)
		}
		name := base.resources_basename(p.uri)
		extension := name[max(strings.last_index_byte(name, '.'), 0):]
		if !p.set {
			append(&entries, Pick_Entry{separator = true}, Pick_Entry{label = fmt.tprintf("Configure default editor for '*%s'...", extension)})
			append(&p.ids, "", "")
		}
		ed_pick(w, entries[:], fmt.tprintf("Select new default editor for '*%s'" if p.set else "Select editor for '%s'", extension if p.set else name), 0, p, proc(data: rawptr, index: int) {
			p := cast(^Choice)data
			w := application_get_window(p.window)
			if w != nil && index >= 0 && !p.set && p.ids[index] == "" {
				p.set = true
				ask(w, p)
				return
			}
			if w != nil && index >= 0 do chosen(w, p, p.ids[index])
			editor_input_release(p.reference.input)
			base.uri_destroy(p.uri, sh_heap())
			delete(p.ids)
			free(p, sh_heap())
		})
	}
	chosen :: proc(w: ^Workbench, p: ^Choice, id: string) {
		if p.set {
			name := base.resources_basename(p.uri)
			update_setting_entry(w, "workbench.editorAssociations", fmt.tprintf("*%s", name[max(strings.last_index_byte(name, '.'), 0):]), id)
		}
		g := area_group_by_id(editors_of(w), p.reference.group)
		if g == nil do return
		e := group_find(g, p.reference.input)
		if e == nil do return
		if editor_input_is_dirty(e.input) {
			sh_report(w, base.error_create("Save or revert the file before opening it with another editor."))
			return
		}
		input := input_for_untyped(w, {resource = p.uri, options = {override = id}})
		if input == nil do return
		defer editor_input_release(input)
		if editor_input_matches(input, e.input) do return
		group_replace(g, e, input)
	}
	ask(c.w, p)
}

// ---------------------------------------------------------------------------------------------------------------------
// The text of the active editor

@(private = "file")
register_document_commands :: proc() {
	command("workbench.action.editor.changeLanguageMode", "Change Language Mode", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		if id := sh_arg_string(c.args, 0); id != "" {
			if f := active_text_file(c.s); f != nil do text_file_set_language(f, id)
			return nil
		}
		pick_language(c.s)
		return nil
	}, {key = k_then(code(.Key_M))})
	command("workbench.action.editor.changeEOL", "Change End of Line Sequence", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		pick_eol(c.s)
		return nil
	})
	command("workbench.action.editor.changeEncoding", "Change File Encoding", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		pick_encoding(c.s)
		return nil
	})
	command("changeEditorIndentation", "Change Editor Indentation", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		pick_indentation(c.s)
		return nil
	})
}

@(private = "file")
register_view_setting_commands :: proc() {
	view := platform.MENU_MENUBAR_VIEW_MENU
	command("editor.action.toggleWordWrap", "Toggle Word Wrap", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		editor := group_code_editor(c.g)
		if editor == nil do return nil
		wraps := eb.code_editor_get_options(editor).word_wrap != .Off
		options: ec.Editor_Options
		options.values[.Word_Wrap] = "off" if wraps else "on"
		eb.code_editor_update_options(editor, &options)
		return nil
	}, {mnemonic = "&&Word Wrap", key = ALT | code(.Key_Z), key_when = has("editorTextFocus"), menus = {{id = view, group = "6_editor", order = 1}}})
	command("editor.action.toggleMinimap", "Toggle Minimap", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		setting_update(c.w, "editor.minimap.enabled", !sh_bool(c.w, "editor.minimap.enabled", true))
		return nil
	}, {mnemonic = "&&Minimap", toggled = has("config.editor.minimap.enabled"), menus = {{id = platform.MENU_MENUBAR_APPEARANCE_MENU, group = "4_editor", order = 1}}})
	command("editor.action.toggleRenderWhitespace", "Toggle Render Whitespace", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		setting_update(c.w, "editor.renderWhitespace", "all" if sh_string(c.w, "editor.renderWhitespace", "selection") != "all" else "none")
		return nil
	}, {mnemonic = "&&Render Whitespace", toggled = platform.context_key_expr_equals("config.editor.renderWhitespace", "all"), menus = {{id = platform.MENU_MENUBAR_APPEARANCE_MENU, group = "4_editor", order = 4}}})
	command("editor.action.toggleRenderControlCharacter", "Toggle Control Characters", proc(c: Call) -> ^base.Promise(base.Js_Value) {
		setting_update(c.w, "editor.renderControlCharacters", !sh_bool(c.w, "editor.renderControlCharacters", true))
		return nil
	}, {mnemonic = "Render &&Control Characters", toggled = has("config.editor.renderControlCharacters"), menus = {{id = platform.MENU_MENUBAR_APPEARANCE_MENU, group = "4_editor", order = 5}}})
}
