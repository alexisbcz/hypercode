// The commands, menus and context keys of the shell. Names, titles and keybindings follow
// vscode/src/vs/workbench/browser/actions/*.ts and browser/parts/*/ *Actions.ts (MIT).
package workbench

import "hc:base"
import "hc:base_ui"
import "hc:gfx"
import "hc:platform"
import "hc:platform_ui"
import "hc:theming"

@(private = "file")
CMD :: base.KEY_MOD_CTRL_CMD
@(private = "file")
SHIFT :: base.KEY_MOD_SHIFT
@(private = "file")
ALT :: base.KEY_MOD_ALT
@(private = "file")
CTRL :: base.KEY_MOD_WIN_CTRL

@(private = "file")
Run :: proc(data: rawptr, w: ^Workbench, args: []any) -> ^base.Promise(base.Js_Value)

@(private = "file")
Extra :: struct {
	mnemonic: string,
	keys:     platform.Keybindings,
	key_when: ^platform.Context_Key_Expression,
	when_:    ^platform.Context_Key_Expression, // precondition
	toggled:  ^platform.Context_Key_Expression,
	icon:     base.Theme_Icon,
	menus:    []platform.Action2_Menu,
	hidden:   bool, // not in the palette
	weight:   int,
	data:     rawptr,
}

@(private = "file")
command :: proc(id, title, category: string, run: Run, x := Extra{}) {
	rules := [?]platform.Keybinding_Rule{{keys = x.keys, when_ = x.key_when, weight = x.weight}}
	bound := x.keys.primary != 0 || x.keys.mac != nil || x.keys.win != nil || x.keys.linux != nil
	register_command({
		id = id, title = title, mnemonic_title = x.mnemonic, category = category, icon = x.icon, precondition = x.when_, toggled = x.toggled,
		palette = !x.hidden, menus = x.menus, keybindings = rules[:] if bound else nil, data = x.data, run = run,
	})
}

@(private = "file")
key :: proc(primary: u32) -> platform.Keybindings {return {primary = primary}}

@(private = "file")
chord :: proc(first, second: u32) -> platform.Keybindings {return {primary = base.key_chord(first, second)}}

@(private = "file")
has :: proc(name: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_has(name)}

@(private = "file")
code :: proc(c: base.Key_Code) -> u32 {return u32(c)}

// The id of the command that a key would run now.
@(private)
keybinding_command_of :: proc(w: ^Workbench, e: ^base_ui.Standard_Keyboard_Event) -> (id: string, found: bool) {
	r := platform.keybinding_service_soft_dispatch(w.services.keybindings, platform_ui.to_keyboard_event(e), e.target)
	return r.command_id, r.kind == .Kb_Found && r.command_id != ""
}

// Everything that the shell itself brings: settings, menus, commands and quick access. Before the features register theirs.
@(private)
register_workbench :: proc() {
	register_shell_settings()
	register_menus()
	register_quick_access()
	register_window_commands()
	register_file_commands()
	when ODIN_OS == .Darwin do register_shell_command()
	register_workspace_commands()
	register_layout_commands()
	register_view_commands()
	register_notification_commands()
	register_editors()
}

@(private = "file")
register_menus :: proc() {
	main := platform.MENU_MENUBAR_MAIN_MENU
	register_submenu(main, platform.MENU_MENUBAR_FILE_MENU, "File", order = 1, mnemonic_title = "&&File")
	register_submenu(main, platform.MENU_MENUBAR_EDIT_MENU, "Edit", order = 2, mnemonic_title = "&&Edit")
	register_submenu(main, platform.MENU_MENUBAR_SELECTION_MENU, "Selection", order = 3, mnemonic_title = "&&Selection")
	register_submenu(main, platform.MENU_MENUBAR_VIEW_MENU, "View", order = 4, mnemonic_title = "&&View")
	register_submenu(main, platform.MENU_MENUBAR_GO_MENU, "Go", order = 5, mnemonic_title = "&&Go")
	register_submenu(main, platform.MENU_MENUBAR_DEBUG_MENU, "Run", order = 6, mnemonic_title = "&&Run")
	register_submenu(main, platform.MENU_MENUBAR_TERMINAL_MENU, "Terminal", order = 7, mnemonic_title = "&&Terminal")
	register_submenu(main, platform.MENU_MENUBAR_HELP_MENU, "Help", order = 8, mnemonic_title = "&&Help")
	register_submenu(platform.MENU_MENUBAR_FILE_MENU, platform.MENU_MENUBAR_RECENT_MENU, "Open Recent", "2_open", 4, "Open &&Recent")
	register_submenu(platform.MENU_MENUBAR_VIEW_MENU, platform.MENU_MENUBAR_APPEARANCE_MENU, "Appearance", "2_appearance", 1, "&&Appearance")
	appearance := platform.MENU_MENUBAR_APPEARANCE_MENU
	register_submenu(appearance, platform.MENU_PANEL_POSITION_MENU, "Panel Position", "3_workbench_layout_move", 4)
	register_submenu(appearance, platform.MENU_PANEL_ALIGNMENT_MENU, "Align Panel", "3_workbench_layout_move", 5)
	register_submenu(platform.MENU_PANEL_TITLE, platform.MENU_PANEL_POSITION_MENU, "Panel Position", "3_workbench_layout_move", 1)
	register_submenu(platform.MENU_PANEL_TITLE, platform.MENU_PANEL_ALIGNMENT_MENU, "Align Panel", "3_workbench_layout_move", 2)
}

@(private = "file")
register_window_commands :: proc() {
	file := platform.MENU_MENUBAR_FILE_MENU
	view := platform.MENU_MENUBAR_VIEW_MENU
	global := platform.MENU_GLOBAL_ACTIVITY

	command("workbench.action.showCommands", "Show All Commands", "", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		quick_access_open(w, platform_ui.COMMANDS_QUICK_ACCESS_PREFIX)
		return nil
	}, {mnemonic = "&&Command Palette...", keys = {primary = CMD | SHIFT | code(.Key_P), secondary = {code(.F1)}}, menus = {{id = view, group = "1_open", order = 1}, {id = global, group = "1_command", order = 1}}})
	command("workbench.action.quickOpen", "Go to File...", "", proc(_: rawptr, w: ^Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
		quick_access_open(w, sh_arg_string(args, 0))
		return nil
	}, {mnemonic = "Go to &&File...", keys = {primary = CMD | code(.Key_P), secondary = {CMD | code(.Key_E)}, mac = platform.Platform_Keys{primary = CMD | code(.Key_P)}}, menus = {{id = platform.MENU_MENUBAR_GO_MENU, group = "3_global_nav", order = 1}}})
	command("workbench.action.quickOpenWithModes", "Quick Open", "", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		options := platform_ui.Quick_Access_Options{}
		options.provider_options.include_help = true
		quick_access_open(w, "", options)
		return nil
	}, {hidden = true})
	command("workbench.action.closeQuickOpen", "Close Quick Open", "", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		platform_ui.quick_input_service_hide(w.ui.quick_input)
		return nil
	}, {hidden = true, keys = {primary = code(.Escape), secondary = {SHIFT | code(.Escape)}}, key_when = platform_ui.in_quick_input_context()})
	command("workbench.action.quickOpenNavigateNext", "Navigate Next in Quick Open", "", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		platform_ui.quick_input_service_navigate(w.ui.quick_input, true)
		return nil
	}, {hidden = true})
	command("workbench.action.quickOpenNavigatePrevious", "Navigate Previous in Quick Open", "", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		platform_ui.quick_input_service_navigate(w.ui.quick_input, false)
		return nil
	}, {hidden = true})
	command("workbench.action.openView", "Open View...", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		quick_access_open(w, "view ")
		return nil
	}, {mnemonic = "&&Open View...", menus = {{id = view, group = "1_open", order = 2}}})

	command("workbench.action.newWindow", "New Window", "", proc(_: rawptr, _: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		_ = application_open_window({})
		return nil
	}, {mnemonic = "New &&Window", keys = key(CMD | SHIFT | code(.Key_N)), menus = {{id = file, group = "1_new", order = 3}}})
	command("workbench.action.closeWindow", "Close Window", "", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if len(w.app.windows) == 1 do sessions_save(w.app)
		base.promise_release(workbench_close(w, .Close))
		return nil
	}, {mnemonic = "Clos&&e Window", keys = {primary = CMD | SHIFT | code(.Key_W), win = platform.Platform_Keys{primary = ALT | code(.F4), secondary = {CMD | SHIFT | code(.Key_W)}}, linux = platform.Platform_Keys{primary = ALT | code(.F4), secondary = {CMD | SHIFT | code(.Key_W)}}}, menus = {{id = file, group = "6_close", order = 4}}})
	command("workbench.action.quit", "Quit", "", proc(_: rawptr, _: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		application_quit()
		return nil
	}, {keys = {primary = CMD | code(.Key_Q)}, menus = {{id = file, group = "z_exit", order = 1, when_ = platform.context_key_expr_not("isMac")}}})
	command("workbench.action.reloadWindow", "Reload Window", "Developer", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		application_reload_window(w)
		return nil
	})
	command("workbench.action.switchWindow", "Switch Window...", "", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		show_windows(w)
		return nil
	}, {keys = {mac = platform.Platform_Keys{primary = CTRL | code(.Key_W)}}})
	command("workbench.action.toggleFullScreen", "Toggle Full Screen", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		gfx.window_set_fullscreen(w.window, !gfx.window_state(w.window).fullscreen)
		return nil
	}, {mnemonic = "&&Full Screen", toggled = has("isFullscreen"), keys = {primary = code(.F11), mac = platform.Platform_Keys{primary = CMD | CTRL | code(.Key_F)}}, menus = {{id = platform.MENU_MENUBAR_APPEARANCE_MENU, group = "1_toggle_view", order = 1}}})

	zoom :: proc(w: ^Workbench, level: f64) {setting_update(w, "window.zoomLevel", clamp(level, -8, 8), .User)}
	command("workbench.action.zoomIn", "Zoom In", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		zoom(w, sh_number(w, "window.zoomLevel") + 1)
		return nil
	}, {mnemonic = "&&Zoom In", keys = {primary = CMD | code(.Equal), secondary = {CMD | SHIFT | code(.Equal), CMD | code(.Numpad_Add)}}, menus = {{id = platform.MENU_MENUBAR_APPEARANCE_MENU, group = "5_zoom", order = 1}}})
	command("workbench.action.zoomOut", "Zoom Out", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		zoom(w, sh_number(w, "window.zoomLevel") - 1)
		return nil
	}, {mnemonic = "&&Zoom Out", keys = {primary = CMD | code(.Minus), secondary = {CMD | SHIFT | code(.Minus), CMD | code(.Numpad_Subtract)}}, menus = {{id = platform.MENU_MENUBAR_APPEARANCE_MENU, group = "5_zoom", order = 2}}})
	command("workbench.action.zoomReset", "Reset Zoom", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		zoom(w, 0)
		return nil
	}, {mnemonic = "&&Reset Zoom", keys = key(CMD | code(.Numpad0)), menus = {{id = platform.MENU_MENUBAR_APPEARANCE_MENU, group = "5_zoom", order = 3}}})

	command("workbench.action.selectTheme", "Color Theme", "Preferences", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		theme_choose(w)
		return nil
	}, {keys = chord(CMD | code(.Key_K), CMD | code(.Key_T)), menus = {{id = platform.MENU_MENUBAR_PREFERENCES_MENU, group = "7_themes", order = 1}, {id = global, group = "2_configuration", order = 7}}})
	command("workbench.action.selectPreferredDarkTheme", "Color Theme for the Dark Mode of the System", "Preferences", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		theme_choose(w, theming.Color_Scheme.Dark)
		return nil
	})
	command("workbench.action.selectPreferredLightTheme", "Color Theme for the Light Mode of the System", "Preferences", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		theme_choose(w, theming.Color_Scheme.Light)
		return nil
	})
	command("workbench.action.selectIconTheme", "File Icon Theme", "Preferences", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		theme_choose(w, file_icons = true)
		return nil
	}, {menus = {{id = platform.MENU_MENUBAR_PREFERENCES_MENU, group = "7_themes", order = 2}, {id = global, group = "2_configuration", order = 8}}})
	command("workbench.action.reloadThemes", "Reload Installed Themes", "Preferences", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		base.promise_release(application_reload_themes())
		return nil
	})
	command("workbench.action.toggleLightDarkThemes", "Toggle between Light/Dark Themes", "Preferences", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		theme_toggle(w)
		return nil
	})
	command("workbench.trust.manage", "Manage Workspace Trust", "Workspaces", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		trust_manage(w)
		return nil
	}, {when_ = has("isWorkspaceTrustEnabled"), menus = {{id = global, group = "6_workspace_trust", order = 1}}})
	command("workbench.action.showAboutDialog", "About", "Help", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		p := w.services.dialog.about(w.services.dialog.data)
		base.promise_release(p)
		return nil
	}, {mnemonic = "&&About", menus = {{id = platform.MENU_MENUBAR_HELP_MENU, group = "z_about", order = 1, when_ = platform.context_key_expr_not("isMac")}}})
}

@(private = "file")
register_file_commands :: proc() {
	file := platform.MENU_MENUBAR_FILE_MENU
	pick :: proc(w: ^Workbench, which: enum {Any, File, Folder}) {
		f := &w.dialogs.files
		p: ^base.Promise(struct{})
		switch which {
		case .Any: p = f.pick_file_folder_and_open(f.data, {})
		case .File: p = f.pick_file_and_open(f.data, {})
		case .Folder: p = f.pick_folder_and_open(f.data, {})
		}
		base.promise_release(p)
	}
	mac := platform.context_key_expr_has("isMac")
	other := platform.context_key_expr_not("isMac")
	command("workbench.action.files.openFileFolder", "Open...", "File", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		pick(w, .Any)
		return nil
	}, {mnemonic = "&&Open...", keys = {mac = platform.Platform_Keys{primary = CMD | code(.Key_O)}}, menus = {{id = file, group = "2_open", order = 1, when_ = mac}}})
	command("workbench.action.files.openFile", "Open File...", "File", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		pick(w, .File)
		return nil
	}, {mnemonic = "&&Open File...", keys = {win = platform.Platform_Keys{primary = CMD | code(.Key_O)}, linux = platform.Platform_Keys{primary = CMD | code(.Key_O)}}, menus = {{id = file, group = "2_open", order = 1, when_ = other}}})
	command("workbench.action.files.openFolder", "Open Folder...", "File", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		pick(w, .Folder)
		return nil
	}, {mnemonic = "Open &&Folder...", keys = {win = platform.Platform_Keys{primary = base.key_chord(CMD | code(.Key_K), CMD | code(.Key_O))}, linux = platform.Platform_Keys{primary = base.key_chord(CMD | code(.Key_K), CMD | code(.Key_O))}}, menus = {{id = file, group = "2_open", order = 2}}})
	command("workbench.action.openRecent", "Open Recent...", "File", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		show_recents(w)
		return nil
	}, {mnemonic = "&&More...", keys = {primary = CMD | code(.Key_R), mac = platform.Platform_Keys{primary = CTRL | code(.Key_R)}}, menus = {{id = platform.MENU_MENUBAR_RECENT_MENU, group = "y_more", order = 1}}})
	command("workbench.action.clearRecentFiles", "Clear Recently Opened...", "File", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		recents_clear(w.app.recents)
		return nil
	}, {mnemonic = "&&Clear Recently Opened...", menus = {{id = platform.MENU_MENUBAR_RECENT_MENU, group = "z_clear", order = 1}}})
	command("workbench.action.closeFolder", "Close Folder", "Workspaces", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		application_close_folder(w)
		return nil
	}, {mnemonic = "Close &&Folder", when_ = platform.context_key_expr_not_equals("workbenchState", "empty"), keys = chord(CMD | code(.Key_K), code(.Key_F)), menus = {{id = file, group = "6_close", order = 3}}})
}

@(private = "file")
register_layout_commands :: proc() {
	appearance := platform.MENU_MENUBAR_APPEARANCE_MENU
	control := platform.MENU_LAYOUT_CONTROL_MENU
	title := platform.MENU_TITLE_BAR_CONTEXT
	toggle :: proc(data: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		layout_toggle(w, Part(uintptr(data)))
		return nil
	}
	hide :: proc(data: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		layout_set_visible(w, Part(uintptr(data)), false)
		return nil
	}
	focus :: proc(data: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		layout_focus_part(w, Part(uintptr(data)))
		return nil
	}
	part :: proc(p: Part) -> rawptr {return rawptr(uintptr(p))}

	command("workbench.action.toggleSidebarVisibility", "Toggle Primary Side Bar Visibility", "View", toggle, {
		mnemonic = "&&Primary Side Bar", data = part(.Side_Bar), toggled = has("sideBarVisible"), keys = key(CMD | code(.Key_B)), icon = base.CODICON_LAYOUT_SIDEBAR_LEFT,
		menus = {{id = appearance, group = "2_workbench_layout", order = 1}, {id = control, group = "2_pane_toggles", order = 0}},
	})
	command("workbench.action.togglePanel", "Toggle Panel Visibility", "View", toggle, {
		mnemonic = "&&Panel", data = part(.Panel), toggled = has("panelVisible"), keys = key(CMD | code(.Key_J)), icon = base.CODICON_LAYOUT_PANEL,
		menus = {{id = appearance, group = "2_workbench_layout", order = 5}, {id = control, group = "2_pane_toggles", order = 1}},
	})
	command("workbench.action.toggleAuxiliaryBar", "Toggle Secondary Side Bar Visibility", "View", toggle, {
		mnemonic = "Secondary Si&&de Bar", data = part(.Auxiliary_Bar), toggled = has("auxiliaryBarVisible"), keys = key(CMD | ALT | code(.Key_B)), icon = base.CODICON_LAYOUT_SIDEBAR_RIGHT,
		menus = {{id = appearance, group = "2_workbench_layout", order = 2}, {id = control, group = "2_pane_toggles", order = 2}},
	})
	command("workbench.action.toggleActivityBarVisibility", "Toggle Activity Bar Visibility", "View", toggle, {
		mnemonic = "&&Activity Bar", data = part(.Activity_Bar), toggled = has("activityBarVisible"), menus = {{id = appearance, group = "2_workbench_layout", order = 4}},
	})
	command("workbench.action.toggleStatusbarVisibility", "Toggle Status Bar Visibility", "View", toggle, {
		mnemonic = "S&&tatus Bar", data = part(.Status_Bar), toggled = has("statusBarVisible"), menus = {{id = appearance, group = "2_workbench_layout", order = 3}},
	})
	command("workbench.action.closeSidebar", "Close Primary Side Bar", "View", hide, {data = part(.Side_Bar), when_ = has("sideBarVisible")})
	command("workbench.action.closePanel", "Hide Panel", "View", hide, {data = part(.Panel), when_ = has("panelVisible"), icon = base.CODICON_CLOSE, menus = {{id = platform.MENU_PANEL_TITLE, group = "navigation", order = 2}}})
	command("workbench.action.closeAuxiliaryBar", "Hide Secondary Side Bar", "View", hide, {data = part(.Auxiliary_Bar), when_ = has("auxiliaryBarVisible"), icon = base.CODICON_CLOSE, menus = {{id = platform.MENU_AUXILIARY_BAR_TITLE, group = "navigation", order = 2}}})

	command("workbench.action.focusSideBar", "Focus into Primary Side Bar", "View", focus, {data = part(.Side_Bar), keys = key(CMD | code(.Digit0)), key_when = platform.context_key_expr_not("sideBarFocus")})
	command("workbench.action.focusPanel", "Focus into Panel", "View", focus, {data = part(.Panel)})
	command("workbench.action.focusAuxiliaryBar", "Focus into Secondary Side Bar", "View", focus, {data = part(.Auxiliary_Bar)})
	command("workbench.action.focusActivityBar", "Focus Activity Bar", "View", focus, {data = part(.Activity_Bar)})
	command("workbench.action.focusStatusBar", "Focus Status Bar", "View", focus, {data = part(.Status_Bar)})
	command("workbench.action.focusTitleBar", "Focus Title Bar", "View", focus, {data = part(.Title_Bar)})
	command("workbench.action.focusNextPart", "Focus Next Part", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		layout_focus_next_part(w, 1)
		return nil
	}, {keys = key(code(.F6))})
	command("workbench.action.focusPreviousPart", "Focus Previous Part", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		layout_focus_next_part(w, -1)
		return nil
	}, {keys = key(SHIFT | code(.F6))})

	command("workbench.action.toggleSidebarPosition", "Toggle Primary Side Bar Position", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		setting_update(w, "workbench.sideBar.location", "right" if layout_side_bar_position(w) == .Left else "left")
		return nil
	}, {mnemonic = "&&Move Primary Side Bar to the Other Side", menus = {{id = appearance, group = "3_workbench_layout_move", order = 2}}})
	command("workbench.action.toggleMaximizedPanel", "Toggle Maximized Panel", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if !layout_is_visible(w, .Panel) do layout_set_visible(w, .Panel, true)
		layout_set_panel_maximized(w, !layout_is_panel_maximized(w))
		return nil
	}, {toggled = has("panelMaximized"), icon = base.CODICON_SCREEN_FULL, menus = {{id = platform.MENU_PANEL_TITLE, group = "navigation", order = 1}}})

	Position :: struct {
		id, title, name: string,
		value:           Panel_Position,
	}
	positions := [?]Position {
		{"workbench.action.positionPanelTop", "Move Panel To Top", "top", .Top},
		{"workbench.action.positionPanelLeft", "Move Panel Left", "left", .Left},
		{"workbench.action.positionPanelRight", "Move Panel Right", "right", .Right},
		{"workbench.action.positionPanelBottom", "Move Panel To Bottom", "bottom", .Bottom},
	}
	for p, i in positions do command(p.id, p.title, "View", proc(data: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		layout_set_panel_position(w, Panel_Position(uintptr(data)))
		return nil
	}, {data = rawptr(uintptr(p.value)), toggled = platform.context_key_expr_equals("panelPosition", p.name), menus = {{id = platform.MENU_PANEL_POSITION_MENU, group = "1_position", order = f64(i)}}})
	Alignment :: struct {
		id, title, name: string,
		value:           Panel_Alignment,
	}
	alignments := [?]Alignment {
		{"workbench.action.alignPanelCenter", "Set Panel Alignment to Center", "center", .Center},
		{"workbench.action.alignPanelJustify", "Set Panel Alignment to Justify", "justify", .Justify},
		{"workbench.action.alignPanelLeft", "Set Panel Alignment to Left", "left", .Left},
		{"workbench.action.alignPanelRight", "Set Panel Alignment to Right", "right", .Right},
	}
	for p, i in alignments do command(p.id, p.title, "View", proc(data: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		layout_set_panel_alignment(w, Panel_Alignment(uintptr(data)))
		return nil
	}, {data = rawptr(uintptr(p.value)), toggled = platform.context_key_expr_equals("panelAlignment", p.name), menus = {{id = platform.MENU_PANEL_ALIGNMENT_MENU, group = "1_alignment", order = f64(i)}}})

	command("workbench.action.toggleZenMode", "Toggle Zen Mode", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		layout_set_zen_mode(w, !layout_is_zen_mode(w))
		return nil
	}, {mnemonic = "Zen Mode", toggled = has("inZenMode"), keys = chord(CMD | code(.Key_K), code(.Key_Z)), menus = {{id = appearance, group = "1_toggle_view", order = 2}}})
	command("workbench.action.exitZenMode", "Exit Zen Mode", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		layout_set_zen_mode(w, false)
		return nil
	}, {hidden = true, keys = chord(code(.Escape), code(.Escape)), key_when = has("inZenMode"), weight = int(platform.Keybinding_Weight.Editor_Contrib) - 1000})
	command("workbench.action.toggleCenteredLayout", "Toggle Centered Layout", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		if w.editors.is_centered != nil do layout_set_centered(w, !w.editors.is_centered(w.editors.data))
		return nil
	}, {mnemonic = "&&Centered Layout", toggled = has("isCenteredLayout"), menus = {{id = appearance, group = "1_toggle_view", order = 3}}})

	Step :: struct {
		id, title: string,
		delta:     [2]f64,
	}
	@(static) steps := [?]Step {
		{"workbench.action.increaseViewSize", "Increase Current View Size", {60, 60}},
		{"workbench.action.increaseViewWidth", "Increase Editor Width", {60, 0}},
		{"workbench.action.increaseViewHeight", "Increase Editor Height", {0, 60}},
		{"workbench.action.decreaseViewSize", "Decrease Current View Size", {-60, -60}},
		{"workbench.action.decreaseViewWidth", "Decrease Editor Width", {-60, 0}},
		{"workbench.action.decreaseViewHeight", "Decrease Editor Height", {0, -60}},
	}
	for &s in steps do command(s.id, s.title, "View", proc(data: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		s := (^Step)(data)
		layout_resize_focused(w, s.delta.x, s.delta.y)
		return nil
	}, {data = &s})

	// The context menu of the title bar
	command("workbench.action.toggleCommandCenter", "Command Center", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		setting_update(w, "window.commandCenter", !sh_bool(w, "window.commandCenter", true))
		return nil
	}, {hidden = true, toggled = has("config.window.commandCenter"), menus = {{id = title, group = "2_config", order = 0}}})
	command("workbench.action.toggleLayoutControl", "Layout Controls", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		setting_update(w, "workbench.layoutControl.enabled", !sh_bool(w, "workbench.layoutControl.enabled", true))
		return nil
	}, {hidden = true, toggled = has("config.workbench.layoutControl.enabled"), menus = {{id = title, group = "2_config", order = 1}}})
}

@(private = "file")
register_view_commands :: proc() {
	command("workbench.action.resetViewLocations", "Reset View Locations", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		views_reset_locations(w)
		return nil
	})
	cycle :: proc(w: ^Workbench, location: View_Container_Location, delta: int) {
		list := make([dynamic]^View_Container, context.temp_allocator)
		at := -1
		for c in w.views.containers do if c.location == location && !c.hidden && container_exists(c) {
			if c == w.views.active[location] do at = len(list)
			append(&list, c)
		}
		if len(list) == 0 do return
		next := (at + delta + len(list)) %% len(list) if at >= 0 else 0
		views_open_container(w, list[next].descriptor.id, true)
	}
	command("workbench.action.previousSideBarView", "Previous Primary Side Bar View", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		cycle(w, .Side_Bar, -1)
		return nil
	})
	command("workbench.action.nextSideBarView", "Next Primary Side Bar View", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		cycle(w, .Side_Bar, 1)
		return nil
	})
	command("workbench.action.previousPanelView", "Previous Panel View", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		cycle(w, .Panel, -1)
		return nil
	})
	command("workbench.action.nextPanelView", "Next Panel View", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		cycle(w, .Panel, 1)
		return nil
	})
	focused :: proc(w: ^Workbench) -> ^View {
		for v in w.views.views do if v.visible && view_has_focus(v) do return v
		return nil
	}
	command("workbench.action.moveFocusedView", "Move Focused View", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		v := focused(w)
		if v == nil || v.descriptor.cannot_move do return nil
		Move :: struct {
			window: int,
			view:   string,
		}
		m := sh_new(Move)
		m.window, m.view = w.id, v.descriptor.id
		@(static) names := [?]string16{"Primary Side Bar", "Panel", "Secondary Side Bar"}
		@(static) items: [3]platform_ui.Quick_Pick_Item
		@(static) list: [3]^platform_ui.Quick_Pick_Item
		for &item, i in items {
			item.label = names[i]
			list[i] = &item
		}
		picks := base.promise_resolved(list[:])
		defer base.promise_release(picks)
		p := platform_ui.quick_input_service_pick(w.ui.quick_input, picks, {placeholder = "Select a destination for the view"})
		defer base.promise_release(p)
		_ = sh_then(p, m, proc(data: rawptr, r: platform_ui.Quick_Pick_Result, err: base.Error) {
			m := (^Move)(data)
			w := application_get_window(m.window)
			if err != nil || len(r.items) == 0 || w == nil do return
			v := views_get_view(w, m.view)
			for name, i in names do if r.items[0].label == name && v != nil do views_move_view_to_location(w, v, View_Container_Location(i))
			views_open_view(w, m.view, true)
		}, proc(data: rawptr) {free(data, sh_heap())})
		return nil
	}, {when_ = platform.context_key_expr_not_equals("focusedView", "")})
	command("workbench.action.resetFocusedViewLocation", "Reset Focused View Location", "View", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		v := focused(w)
		if v == nil do return nil
		if home := views_find_container(w, v.descriptor.container_id); home != nil && home != v.container {
			views_move_view(w, v, home)
			views_open_view(w, v.descriptor.id, true)
		}
		return nil
	}, {when_ = platform.context_key_expr_not_equals("focusedView", "")})
}

@(private = "file")
register_notification_commands :: proc() {
	center := has("notificationCenterVisible")
	toasts := has("notificationToastsVisible")
	command("notifications.showList", "Show Notifications", "Notifications", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		notifications_show_center(w, true)
		return nil
	}, {keys = chord(CMD | code(.Key_K), CMD | SHIFT | code(.Key_N))})
	command("notifications.hideList", "Hide Notifications", "Notifications", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		notifications_show_center(w, false)
		return nil
	}, {when_ = center, keys = key(code(.Escape)), key_when = center, weight = int(platform.Keybinding_Weight.Workbench_Contrib) + 50})
	command("notifications.toggleList", "Toggle Notifications", "Notifications", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		notifications_show_center(w, !notifications_is_center_visible(w))
		return nil
	})
	command("notifications.hideToasts", "Hide Notification Toasts", "Notifications", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		notifications_hide_toasts(w)
		return nil
	}, {hidden = true, when_ = toasts, keys = key(code(.Escape)), key_when = toasts, weight = int(platform.Keybinding_Weight.Workbench_Contrib) - 50})
	command("notifications.focusToasts", "Focus Notification Toast", "Notifications", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		notifications_focus_toasts(w)
		return nil
	})
	command("notifications.clearAll", "Clear All Notifications", "Notifications", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		notifications_clear_all(w)
		return nil
	})
	command("notifications.toggleDoNotDisturbMode", "Toggle Do Not Disturb Mode", "Notifications", proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		notifications_toggle_do_not_disturb(w)
		return nil
	})
}
