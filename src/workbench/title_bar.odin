// The title bar with the command centre, and the title of the native window. The window has no native title bar: this one moves it.
// Behaviour follows vscode/src/vs/workbench/browser/parts/titlebar/{titlebarPart,windowTitle}.ts (MIT).
package workbench

import "core:math"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:gfx"
import "hc:platform"
import "hc:platform_ui"

DEFAULT_WINDOW_TITLE :: "${activeEditorShort}${separator}${rootName}" when ODIN_OS == .Darwin else "${dirty}${activeEditorShort}${separator}${rootName}${separator}${appName}"
DEFAULT_WINDOW_TITLE_SEPARATOR :: " \u2014 " when ODIN_OS == .Darwin else " - "

@(private)
Title_Bar :: struct {
	w:              ^Workbench,
	element:        ^dom.Element, // .part.titlebar, retained
	container:      ^dom.Element,
	left, center, right: ^dom.Element,
	window_title:   ^dom.Element,
	command_center: ^dom.Element,
	search_label:   ^dom.Element,
	navigation:     ^platform_ui.Menu_Workbench_Tool_Bar,
	layout_actions: ^platform_ui.Menu_Workbench_Tool_Bar,
	title_actions:  ^platform_ui.Menu_Workbench_Tool_Bar,
	manage:         ^dom.Element, // the gear, while there is no activity bar
	hover:          base_ui.Managed_Hover,
	title:          string, // owned
	updater:        base.Run_Once_Scheduler,
	menus:          ^Title_Menus, // and the buttons of the window; nil on macOS, which has its own
	editor_store:   base.Disposable_Store,
	store:          base.Disposable_Store,
}

@(private)
title_bar_create :: proc(w: ^Workbench) -> ^Title_Bar {
	t := sh_new(Title_Bar)
	w.title_bar = t
	t.w = w
	t.element = sh_element(w.doc, "part titlebar")
	dom.set_attribute(t.element, "role", "none")
	t.container = sh_append(t.element, "titlebar-container has-center")
	t.left = sh_append(t.container, "titlebar-left")
	t.center = sh_append(t.container, "titlebar-center")
	t.right = sh_append(t.container, "titlebar-right")
	t.window_title = sh_append(t.center, "window-title")

	t.command_center = sh_append(t.center, "command-center")
	t.navigation = platform_ui.menu_workbench_tool_bar_create(sh_append(t.command_center, "no-drag"), platform.MENU_COMMAND_CENTER, w.services)
	box := sh_append(t.command_center, "command-center-center no-drag")
	dom.set_attribute(box, "role", "button")
	dom.set_attribute(box, "tabindex", "0")
	dom.add_class(sh_icon(box, base.CODICON_SEARCH), "search-icon")
	t.search_label = sh_append(box, "search-label", "span")
	open :: proc(data: rawptr) {run_command_by_id((^Title_Bar)(data).w, "workbench.action.quickOpenWithModes")}
	sh_listen(&t.store, box, .Click, t, proc(data: rawptr, _: ^dom.Event) {open(data)})
	sh_listen(&t.store, box, .Key_Down, t, proc(data: rawptr, e: ^dom.Event) {
		if e.key != "Enter" && e.key != " " do return
		base_ui.event_helper_stop(e, true)
		open(data)
	})
	hover := base_ui.get_base_layer_hover_delegate()
	t.hover = hover.setup_managed_hover(hover.data, base_ui.get_default_hover_delegate(.Mouse), box, "Search", {})

	t.title_actions = platform_ui.menu_workbench_tool_bar_create(sh_append(t.right, "action-toolbar-container no-drag"), platform.MENU_TITLE_BAR, w.services)
	t.layout_actions = platform_ui.menu_workbench_tool_bar_create(sh_append(t.right, "action-toolbar-container layout-controls no-drag"), platform.MENU_LAYOUT_CONTROL_MENU, w.services)
	t.manage = sh_append(t.right, "manage-button no-drag")
	sh_icon(t.manage, base.CODICON_SETTINGS_GEAR)
	dom.set_attribute(t.manage, "role", "button")
	dom.set_attribute(t.manage, "tabindex", "0")
	dom.set_attribute(t.manage, "aria-label", "Manage")
	sh_listen(&t.store, t.manage, .Click, t, proc(data: rawptr, _: ^dom.Event) {
		t := (^Title_Bar)(data)
		popup_menu_show(t.w, {menu = platform.MENU_GLOBAL_ACTIVITY, anchor = t.manage})
	})

	when !base.IS_MACINTOSH do t.menus = title_menus_create(w, t.left, t.right)

	sh_listen(&t.store, t.element, .Mouse_Down, t, proc(data: rawptr, e: ^dom.Event) {
		t := (^Title_Bar)(data)
		if e.button != 0 || base_ui.has_parent_with_class(e.target, "no-drag", stop_at_node = t.element) do return
		if e.detail == 2 do gfx.window_title_double_click(t.w.window)
		else do gfx.window_begin_drag(t.w.window)
	})
	sh_listen(&t.store, t.element, .Contextmenu, t, proc(data: rawptr, e: ^dom.Event) {
		t := (^Title_Bar)(data)
		base_ui.event_helper_stop(e, true)
		popup_menu_show(t.w, {menu = platform.MENU_TITLE_BAR_CONTEXT, anchor = base_ui.standard_mouse_event(e)})
	})

	base.run_once_scheduler_init(&t.updater, t, proc(data: rawptr) {update_title((^Title_Bar)(data))}, 0)
	schedule :: proc(data: rawptr, _: struct{}) {base.run_once_scheduler_schedule(&(^Title_Bar)(data).updater)}
	base.store_add(&t.store, base.subscribe(&w.services.configuration.on_did_change_configuration, t, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		t := (^Title_Bar)(data)
		if sh_affects(e, "window.title", "window.titleSeparator", "window.commandCenter", "workbench.layoutControl.enabled") {
			schedule(t, {})
			title_bar_update_visibility(t)
		}
	}))
	base.store_add(&t.store, base.subscribe(&w.services.workspace.on_did_change_workspace_name, t, schedule))
	base.store_add(&t.store, base.subscribe(&w.services.workspace.on_did_change_workspace_folders, t, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {schedule(data, {})}))
	base.store_add(&t.store, base.subscribe(&w.on_did_change_focus, t, proc(data: rawptr, focused: bool) {dom.toggle_class((^Title_Bar)(data).element, "inactive", !focused)}))
	title_bar_update_visibility(t)
	return t
}

// The editor area exists: follow the active editor.
@(private)
title_bar_connect_editors :: proc(w: ^Workbench) {
	t := w.title_bar
	changed :: proc(data: rawptr, _: struct{}) {
		t := (^Title_Bar)(data)
		base.store_clear(&t.editor_store)
		base.run_once_scheduler_schedule(&t.updater)
		if t.w.editors.active_input == nil do return
		input := t.w.editors.active_input(t.w.editors.data)
		if input == nil do return
		update :: proc(data: rawptr, _: struct{}) {base.run_once_scheduler_schedule(&(^Title_Bar)(data).updater)}
		base.store_add(&t.editor_store, base.subscribe(&input.on_did_change_label, t, update))
		base.store_add(&t.editor_store, base.subscribe(&input.on_did_change_dirty, t, update))
	}
	base.store_add(&t.store, base.subscribe(&w.editors.on_did_active_editor_change, t, changed))
	changed(t, {})
}

@(private)
title_bar_destroy :: proc(t: ^Title_Bar) {
	if t == nil do return
	title_menus_destroy(t.menus)
	base_ui.managed_hover_dispose(&t.hover)
	base.run_once_scheduler_destroy(&t.updater)
	base.store_destroy(&t.editor_store)
	base.store_destroy(&t.store)
	platform_ui.menu_workbench_tool_bar_destroy(t.navigation)
	platform_ui.menu_workbench_tool_bar_destroy(t.layout_actions)
	platform_ui.menu_workbench_tool_bar_destroy(t.title_actions)
	sh_release(&t.element)
	sh_drop(t.title)
	t.w.title_bar = nil
	sh_free_later(t)
}

@(private)
title_bar_update_visibility :: proc(t: ^Title_Bar) {
	center := sh_bool(t.w, "window.commandCenter", true)
	sh_show(t.command_center, center)
	sh_show(t.window_title, !center)
	sh_show(t.layout_actions.container, sh_bool(t.w, "workbench.layoutControl.enabled", true))
}

// The traffic lights keep their size when the content is made smaller.
@(private)
title_bar_height :: proc(w: ^Workbench) -> f64 {
	zoom := window_zoom_factor(w)
	return TITLE_BAR_HEIGHT / zoom if zoom < 1 else TITLE_BAR_HEIGHT
}

@(private)
title_bar_layout :: proc(w: ^Workbench, width: f64) {
	t := w.title_bar
	zoom := window_zoom_factor(w)
	controls := gfx.window_controls_rect(w.window)
	when ODIN_OS == .Darwin do if controls.h > 0 {
		// On the middle line of the title bar, as far from the side as from the top
		top := math.floor((f32(title_bar_height(w) * zoom) - controls.h) / 2)
		gfx.window_set_controls_position(w.window, gfx.Vec2{top + 1, top})
		controls = gfx.window_controls_rect(w.window)
	}
	space := f64(controls.w) / zoom
	if space > 0 do space += f64(controls.x) / zoom + 8 / zoom
	if t.menus == nil do dom.style_set_px(t.left, .Min_Width, space)
	sh_show(t.manage, !layout_is_visible(w, .Activity_Bar) && !layout_is_zen_mode(w))
	dom.toggle_class(t.element, "narrow", width < 640)
	if t.menus != nil do title_menus_layout(t.menus, width)
}

@(private)
title_bar_focus :: proc(w: ^Workbench) {
	for el in dom.tabbable_elements(w.title_bar.element) {
		dom.focus(el)
		return
	}
}

@(private = "file")
update_title :: proc(t: ^Title_Bar) {
	w := t.w
	title := window_title_expand(w, sh_string(w, "window.title", DEFAULT_WINDOW_TITLE), context.temp_allocator)
	if strings.trim_space(title) == "" do title = APPLICATION_NAME
	if title != t.title {
		sh_assign(&t.title, title)
		gfx.window_set_title(w.window, title)
		dom.set_text_utf8(t.window_title, title)
	}
	label := workspace_label(w, context.temp_allocator)
	if label == "" do label = "Search"
	dom.set_text_utf8(t.search_label, label)
	tooltip := sh_with_keybinding(w, joined("Search ", label if label != "Search" else ""), "workbench.action.quickOpen")
	base_ui.managed_hover_update(t.hover, tooltip)
	dom.set_attribute(t.search_label.parent, "aria-label", tooltip)
	path := ""
	if w.editors.active_input != nil {
		input := w.editors.active_input(w.editors.data)
		if input != nil do if uri, ok := input.resource.?; ok && uri.scheme == base.SCHEMAS_FILE do path = base.uri_fs_path(uri, allocator = context.temp_allocator)
	}
	gfx.window_set_document_path(w.window, path)
	gfx.window_set_edited(w.window, w.editors.dirty_count != nil && w.editors.dirty_count(w.editors.data) > 0)
}

// Resolves the variables of the setting window.title. A ${separator} only shows between two parts that are not empty.
@(private)
window_title_expand :: proc(w: ^Workbench, template: string, allocator := context.allocator) -> string {
	Segment :: struct {
		text:      string,
		separator: bool,
	}
	segments := make([dynamic]Segment, context.temp_allocator)
	rest := template
	for rest != "" {
		start := strings.index(rest, "${")
		if start < 0 {
			append(&segments, Segment{rest, false})
			break
		}
		if start > 0 do append(&segments, Segment{rest[:start], false})
		end := strings.index_byte(rest[start:], '}')
		if end < 0 {
			append(&segments, Segment{rest[start:], false})
			break
		}
		name := rest[start + 2:start + end]
		if name == "separator" do append(&segments, Segment{sh_string(w, "window.titleSeparator", DEFAULT_WINDOW_TITLE_SEPARATOR), true})
		else do append(&segments, Segment{title_variable(w, name), false})
		rest = rest[start + end + 1:]
	}
	b := strings.builder_make(allocator)
	pending := ""
	written := false
	for s in segments {
		if s.separator {
			if written do pending = s.text
			continue
		}
		if s.text == "" do continue
		strings.write_string(&b, pending)
		pending, written = "", true
		for r in s.text do strings.write_rune(&b, ' ' if r == '\n' || r == '\r' || r == '\t' else r)
	}
	return strings.to_string(b)
}

@(private = "file")
title_variable :: proc(w: ^Workbench, name: string) -> string {
	a := context.temp_allocator
	input: ^Editor_Input
	if w.editors.active_input != nil do input = w.editors.active_input(w.editors.data)
	editor_title :: proc(input: ^Editor_Input, v: Editor_Title_Verbosity) -> string {
		if input == nil do return ""
		if input.get_title != nil do return input.get_title(input, v, context.temp_allocator)
		return input.get_name(input, context.temp_allocator)
	}
	resource: Maybe(base.Uri)
	if input != nil do resource = input.resource
	folder: ^platform.Workspace_Folder
	if uri, ok := resource.?; ok do folder = platform.workspace_get_folder(w.workspace, uri)
	if folder == nil && len(w.workspace.folders) == 1 do folder = w.workspace.folders[0]
	directory :: proc(w: ^Workbench, resource: Maybe(base.Uri), relative: bool) -> string {
		uri, ok := resource.?
		if !ok do return ""
		dir := base.resources_dirname(uri, context.temp_allocator)
		return platform.label_service_get_uri_label(w.services.labels, dir, {relative = relative}, context.temp_allocator)
	}
	switch name {
	case "activeEditorShort": return editor_title(input, .Short)
	case "activeEditorMedium": return editor_title(input, .Medium)
	case "activeEditorLong": return editor_title(input, .Long)
	case "activeEditorLanguageId":
		if w.editors.active_code_editor == nil do return ""
		editor := w.editors.active_code_editor(w.editors.data)
		if editor == nil do return ""
		model := eb.code_editor_get_model(editor)
		return ec.text_model_get_language_id(model) if model != nil else ""
	case "activeFolderShort":
		uri, ok := resource.?
		if !ok do return ""
		return base.resources_basename(base.resources_dirname(uri, a))
	case "activeFolderMedium": return directory(w, resource, true)
	case "activeFolderLong": return directory(w, resource, false)
	case "rootName": return workspace_label(w, a)
	case "rootNameShort": return workspace_label(w, a)
	case "rootPath":
		uri, ok := w.workspace.uri.?
		if !ok do return ""
		return platform.label_service_get_uri_label(w.services.labels, uri, {}, a)
	case "folderName": return folder.name if folder != nil else ""
	case "folderPath": return platform.label_service_get_uri_label(w.services.labels, folder.uri, {}, a) if folder != nil else ""
	case "dirty":
		return "\u25cf " if input != nil && editor_input_is_dirty(input) && input.capabilities & {.Scratchpad} == {} else ""
	case "appName": return APPLICATION_NAME
	case "focusedView":
		id := sh_text(platform.context_key_get(w.views.focused_view))
		if view := views_get_view(w, id); view != nil do return view.title
	}
	return ""
}
