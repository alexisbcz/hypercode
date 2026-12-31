// The title area of a group: one tab per editor, the toolbar for the active one, and dragging editors between tabs, groups and windows.
// Behaviour follows vscode/src/vs/workbench/browser/parts/editor/{multiEditorTabsControl,singleEditorTabsControl,editorDropTarget}.ts (MIT).
package workbench

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:gfx"
import "hc:icons"
import "hc:platform"
import "hc:platform_ui"

Editor_Tabs :: struct {
	group:       ^Editor_Group,
	title:       ^dom.Element, // .title
	bar:         ^dom.Element, // .tabs-and-actions-container
	scroller:    ^dom.Element, // .tabs-container
	actions:     ^dom.Element, // .editor-actions
	tool_bar:    ^platform_ui.Menu_Workbench_Tool_Bar,
	tabs:        [dynamic]^Tab, // as on the screen
	revealed:    ^Open_Editor, // the active one that was last scrolled into view; only compared
	store:       base.Disposable_Store,
}

@(private = "file")
Tab :: struct {
	owner:       ^Editor_Tabs,
	editor:      ^Open_Editor,
	element:     ^dom.Element, // retained
	icon:        File_Icon_View,
	codicon:     ^dom.Element, // for inputs with an icon of their own
	codicon_id:  string, // owned
	name:        ^dom.Element,
	description: ^dom.Element,
	action:      ^dom.Element, // close, or unpin
	hover:       base_ui.Managed_Hover,
	hover_text:  string, // owned
	store:       base.Disposable_Store,
}

// What is being dragged from a tab of this window.
Editor_Drag :: struct {
	active:      bool,
	group:       int,
	input:       ^Editor_Input, // a reference; nil = the whole group
}

@(private)
drag_clear_editor :: proc(d: ^Editor_Drag) {
	editor_input_release(d.input)
	d^ = {}
}

// ---------------------------------------------------------------------------------------------------------------------
// Icons of files

@(private)
File_Icon_View :: struct {
	canvas: ^dom.Element, // our drawings
	themed: ^dom.Element, // the icon of an installed theme
	icon:   ^icons.File_Icon,
}

@(private = "file")
shapes: map[^icons.Icon]^icons.Icon_Shape // for 16 pixels; as many as there are icons

@(private)
file_icon_view_init :: proc(v: ^File_Icon_View, parent: ^dom.Element) {
	v.canvas = dom.create_element(parent.doc, "canvas")
	dom.set_class_name(v.canvas, "editor-file-icon")
	dom.set_attribute(v.canvas, "aria-hidden", "true")
	dom.canvas_set_painter(v.canvas, v, proc(data: rawptr, c: ^dom.Canvas_Context) {
		v := cast(^File_Icon_View)data
		style := c.el.style
		if v.icon == nil || style == nil do return
		drawing := icons.icon_get(v.icon.icon)
		if drawing == nil do return
		if shapes.allocator.procedure == nil do shapes.allocator = sh_heap()
		shape, known := shapes[drawing]
		if !known {
			shape = sh_new(icons.Icon_Shape)
			shape^ = icons.icon_flatten(drawing, 16, allocator = sh_heap())
			shapes[drawing] = shape
		}
		dark := style.scheme_dark && (!style.scheme_light || c.el.doc.dark)
		append(c.out, gfx.Cmd_Push_Transform{{1, 0, 0, 1, c.x, c.y}})
		for path in shape.paths {
			append(c.out, gfx.Cmd_Path{points = path.points, contours = path.contours, color = gfx.Color(icons.file_icon_path_color(v.icon, path, dark)), even_odd = path.even_odd})
		}
		append(c.out, gfx.Cmd_Pop_Transform{})
	})
	dom.append_child(parent, v.canvas)
	v.themed = sh_append(parent, "editor-file-icon", "span")
	dom.set_attribute(v.themed, "aria-hidden", "true")
}

@(private)
file_icon_view_set :: proc(v: ^File_Icon_View, w: ^Workbench, resource: base.Uri) {
	theme := application_icon_theme()
	sh_show(v.canvas, theme.built_in)
	sh_show(v.themed, !theme.built_in && theme.has_file_icons)
	if !theme.built_in {
		icon, ok := application_file_icon(resource.path, language = ec.detect_language_id(w.editor_services.models, w.editor_services.languages, resource))
		themed_icon_apply(v.themed, icon if ok else nil)
		return
	}
	icon := ec.get_file_icon(w.editor_services.models, w.editor_services.languages, resource)
	if v.icon == icon do return
	v.icon = icon
	dom.canvas_commit(v.canvas)
}

@(private)
file_icon_view_hide :: proc(v: ^File_Icon_View) {
	sh_show(v.canvas, false)
	sh_show(v.themed, false)
}

// ---------------------------------------------------------------------------------------------------------------------
// The title area

// "multiple", "single" or "none".
@(private)
tabs_visible_mode :: proc(w: ^Workbench) -> string {
	if mode, ok := editors_of(w).show_tabs.?; ok do return mode
	return sh_string(w, "workbench.editor.showTabs", "multiple")
}

@(private)
tabs_create :: proc(g: ^Editor_Group) -> ^Editor_Tabs {
	t := sh_new(Editor_Tabs)
	t.group = g
	t.tabs.allocator, t.store.items.allocator = sh_heap(), sh_heap()
	t.title = sh_append(g.element, "title")
	t.bar = sh_append(t.title, "tabs-and-actions-container")
	t.scroller = sh_append(t.bar, "tabs-container")
	dom.set_attribute(t.scroller, "role", "tablist")
	dom.set_attribute(t.scroller, "draggable", "true")
	t.actions = sh_append(t.bar, "editor-actions")
	t.tool_bar = platform_ui.menu_workbench_tool_bar_create(t.actions, platform.MENU_EDITOR_TITLE, g.area.w.services, {workbench = {context_keys = g.keys, tool_bar = {aria_label = "Editor actions"}}})

	sh_listen(&t.store, t.scroller, .Wheel, t, on_wheel)
	sh_listen(&t.store, t.scroller, .Dblclick, t, proc(data: rawptr, e: ^dom.Event) {
		t := cast(^Editor_Tabs)data
		if e.target != t.scroller || tabs_visible_mode(t.group.area.w) != "multiple" do return
		area_activate(t.group.area, t.group)
		run_command_by_id(t.group.area.w, "workbench.action.files.newUntitledFile")
	})
	sh_listen(&t.store, t.scroller, .Contextmenu, t, proc(data: rawptr, e: ^dom.Event) {
		t := cast(^Editor_Tabs)data
		if e.target != t.scroller do return
		dom.prevent_default(e)
		popup_menu_show(t.group.area.w, {menu = platform.MENU_EDITOR_TABS_BAR_CONTEXT, context_keys = t.group.keys, anchor = base.Anchor{x = e.client_x, y = e.client_y}})
	})
	// The empty part of the bar drags the whole group
	sh_listen(&t.store, t.scroller, .Drag_Start, t, proc(data: rawptr, e: ^dom.Event) {
		t := cast(^Editor_Tabs)data
		if e.target != t.scroller do return
		if len(t.group.list) == 0 {
			dom.prevent_default(e)
			return
		}
		s := t.group.area
		drag_clear_editor(&s.drag)
		s.drag = {active = true, group = t.group.id}
		inputs := make([dynamic]platform.Dragged_Resource_Editor_Input, context.temp_allocator)
		for o in t.group.list do if uri, ok := o.input.resource.?; ok do append(&inputs, platform.Dragged_Resource_Editor_Input{resource = uri})
		platform_ui.fill_in_editors_drag_data(inputs[:], e)
		name := t.group.active.input.get_name(t.group.active.input, context.temp_allocator)
		base_ui.apply_drag_image(e, name if len(t.group.list) == 1 else fmt.tprintf("%s + %d", name, len(t.group.list) - 1))
	})
	sh_listen(&t.store, t.scroller, .Drag_End, t, proc(data: rawptr, _: ^dom.Event) {drag_ended((cast(^Editor_Tabs)data).group.area)})
	sh_listen(&t.store, t.scroller, .Drag_Over, t, proc(data: rawptr, e: ^dom.Event) {
		t := cast(^Editor_Tabs)data
		if !accepts_drag(t.group.area, e) do return
		base_ui.event_helper_stop(e, true)
		e.transfer.drop_effect = .Copy if is_copy(e) || !t.group.area.drag.active else .Move
		index := drop_index(t, e.client_x, e.client_y)
		for tab, i in t.tabs {
			dom.toggle_class(tab.element, "drop-target-left", i == index)
			dom.toggle_class(tab.element, "drop-target-right", i == index - 1 && index == len(t.tabs))
		}
	})
	sh_listen(&t.store, t.scroller, .Drag_Leave, t, proc(data: rawptr, e: ^dom.Event) {
		t := cast(^Editor_Tabs)data
		if e.related_target == nil || !dom.contains(t.scroller, e.related_target) do clear_drop_marks(t)
	})
	sh_listen(&t.store, t.scroller, .Drop, t, proc(data: rawptr, e: ^dom.Event) {
		t := cast(^Editor_Tabs)data
		base_ui.event_helper_stop(e, true)
		clear_drop_marks(t)
		index: Maybe(int)
		if tabs_visible_mode(t.group.area.w) == "multiple" do index = drop_index(t, e.client_x, e.client_y)
		drop_into_group(t.group, e, index)
	})
	tabs_configuration_changed(t)
	return t
}

@(private)
tabs_destroy :: proc(t: ^Editor_Tabs) {
	platform_ui.menu_workbench_tool_bar_destroy(t.tool_bar)
	base.store_destroy(&t.store)
	for tab in t.tabs do tab_destroy(tab)
	delete(t.tabs)
	sh_free_later(t)
}

@(private)
tabs_configuration_changed :: proc(t: ^Editor_Tabs) {
	w := t.group.area.w
	bar := t.bar
	sizing := sh_string(w, "workbench.editor.tabSizing", "fit")
	pinned := sh_string(w, "workbench.editor.pinnedTabSizing", "normal")
	dom.toggle_class(bar, "wrapping", sh_bool(w, "workbench.editor.wrapTabs"))
	dom.toggle_class(bar, "sizing-shrink", sizing == "shrink")
	dom.toggle_class(bar, "sizing-fixed", sizing == "fixed")
	dom.toggle_class(bar, "pinned-compact", pinned == "compact")
	dom.toggle_class(bar, "pinned-shrink", pinned == "shrink")
	dom.toggle_class(bar, "actions-left", sh_string(w, "workbench.editor.tabActionLocation", "right") == "left")
	dom.toggle_class(bar, "no-close", !sh_bool(w, "workbench.editor.tabActionCloseVisibility", true))
	dom.toggle_class(bar, "no-unpin", !sh_bool(w, "workbench.editor.tabActionUnpinVisibility", true))
	dom.toggle_class(bar, "no-icons", !sh_bool(w, "workbench.editor.showIcons", true))
	dom.toggle_class(bar, "highlight-modified", sh_bool(w, "workbench.editor.highlightModifiedTabs"))
	dom.toggle_class(bar, "always-actions", sh_bool(w, "workbench.editor.alwaysShowEditorActions"))
	dom.toggle_class(bar, "no-actions", sh_string(w, "workbench.editor.editorActionsLocation", "default") == "hidden")
	dom.style_set_property(bar, "--editor-group-tab-height", "22px" if sh_string(w, "workbench.editor.tabHeight", "default") == "compact" else "35px")
	dom.style_set_property(bar, "--tab-min-width", fmt.tprintf("%gpx", max(38, sh_number(w, "workbench.editor.tabSizingFixedMinWidth", 50))))
	dom.style_set_property(bar, "--tab-max-width", fmt.tprintf("%gpx", max(38, sh_number(w, "workbench.editor.tabSizingFixedMaxWidth", 160))))
	tabs_update(t)
}

// Returns the height.
@(private)
tabs_layout :: proc(t: ^Editor_Tabs, width: f64) -> f64 {
	w := t.group.area.w
	if tabs_visible_mode(w) == "none" || len(t.group.list) == 0 do return 0
	dom.style_set_px(t.title, .Width, width)
	height := 22.0 if sh_string(w, "workbench.editor.tabHeight", "default") == "compact" else 35.0
	if sh_bool(w, "workbench.editor.wrapTabs") do height = max(height, dom.offset_height(t.bar))
	reveal_active(t)
	return height
}

@(private = "file")
reveal_active :: proc(t: ^Editor_Tabs) {
	g := t.group
	if t.revealed == g.active && t.revealed != nil {
		if dom.offset_width(t.scroller) > 0 && dom.scroll_width(t.scroller) <= dom.offset_width(t.scroller) do return
	}
	for tab, i in t.tabs do if tab.editor == g.active {
		t.revealed = g.active
		// Pinned tabs of a fixed size stay in place and cover the start
		covered := 0.0
		mode := sh_string(g.area.w, "workbench.editor.pinnedTabSizing", "normal")
		if mode != "normal" {
			if i < g.sticky do return
			covered = f64(g.sticky) * (38 if mode == "compact" else 80)
		}
		visible := dom.offset_width(t.scroller)
		start := dom.offset_left(tab.element) - dom.offset_left(t.scroller)
		size := dom.offset_width(tab.element)
		at := dom.scroll_left(t.scroller)
		if start - covered < at || size > visible - covered do dom.set_scroll_left(t.scroller, max(0, start - covered))
		else if start + size > at + visible do dom.set_scroll_left(t.scroller, start + size - visible)
		return
	}
}

@(private = "file")
on_wheel :: proc(data: rawptr, e: ^dom.Event) {
	t := cast(^Editor_Tabs)data
	g := t.group
	switches := sh_bool(g.area.w, "workbench.editor.scrollToSwitchTabs") != e.shift_key
	delta := e.delta_y if abs(e.delta_y) > abs(e.delta_x) else e.delta_x
	if switches && !e.precise && delta != 0 && g.active != nil {
		next := group_index_of(g, g.active) + (1 if delta > 0 else -1)
		if next >= 0 && next < len(g.list) do base.promise_release(group_show(g, g.list[next]))
		base_ui.event_helper_stop(e, true)
		return
	}
	if dom.scroll_width(t.scroller) <= dom.offset_width(t.scroller) || abs(e.delta_y) <= abs(e.delta_x) do return
	dom.set_scroll_left(t.scroller, dom.scroll_left(t.scroller) + e.delta_y)
	base_ui.event_helper_stop(e, true)
}

// ---------------------------------------------------------------------------------------------------------------------
// Tabs

// Brings the tabs in line with the list of the group.
@(private)
tabs_update :: proc(t: ^Editor_Tabs) {
	g := t.group
	if t.scroller == nil || g.closing do return
	w := g.area.w
	mode := tabs_visible_mode(w)
	shown := g.list[:]
	if mode != "multiple" {
		shown = nil
		if g.active != nil && mode == "single" {
			one := make([]^Open_Editor, 1, context.temp_allocator)
			one[0] = g.active
			shown = one
		}
	}
	sh_show(t.title, mode != "none" && len(g.list) > 0)
	dom.toggle_class(t.bar, "single", mode == "single")

	old := slice.clone(t.tabs[:], context.temp_allocator)
	clear(&t.tabs)
	for e in shown {
		found: ^Tab
		for tab, i in old do if tab != nil && tab.editor == e {
			found = tab
			old[i] = nil
			break
		}
		if found == nil do found = tab_create(t, e)
		append(&t.tabs, found)
	}
	for tab in old do if tab != nil do tab_destroy(tab)
	next := t.scroller.first
	for tab in t.tabs {
		if tab.element == next do next = next.next
		else do dom.insert_before(t.scroller, tab.element, next)
	}
	descriptions := describe_editors(w, shown)
	for tab, i in t.tabs do tab_update(tab, i, descriptions[i])
	if g.active != t.revealed && g.width > 0 do group_relayout(g)
}

// What tells editors with the same name apart, "" for all others.
@(private = "file")
describe_editors :: proc(w: ^Workbench, editors: []^Open_Editor) -> []string {
	a := context.temp_allocator
	out := make([]string, len(editors), a)
	format := sh_string(w, "workbench.editor.labelFormat", "default")
	verbosity: Editor_Title_Verbosity
	switch format {
	case "short", "medium", "long":
		verbosity = .Short if format == "short" else .Medium if format == "medium" else .Long
		for e, i in editors do if e.input.get_description != nil do out[i] = e.input.get_description(e.input, verbosity, a)
		return out
	}
	names := make([]string, len(editors), a)
	for e, i in editors do names[i] = e.input.get_name(e.input, a)
	done := make([]bool, len(editors), a)
	for i in 0 ..< len(editors) {
		if done[i] do continue
		same := make([dynamic]int, a)
		for j in i ..< len(editors) do if names[j] == names[i] {
			append(&same, j)
			done[j] = true
		}
		if len(same) < 2 do continue
		for v in Editor_Title_Verbosity {
			all_differ := true
			for index, k in same {
				input := editors[index].input
				out[index] = input.get_description(input, v, a) if input.get_description != nil else ""
				for other in same[:k] do if out[other] == out[index] do all_differ = false
			}
			if all_differ do break
		}
	}
	return out
}

@(private = "file")
tab_create :: proc(t: ^Editor_Tabs, e: ^Open_Editor) -> ^Tab {
	doc := t.scroller.doc
	tab := sh_new(Tab)
	tab.owner, tab.editor = t, e
	tab.store.items.allocator = sh_heap()
	tab.element = sh_element(doc, "tab")
	el := tab.element
	dom.set_attribute(el, "draggable", "true")
	dom.set_attribute(el, "role", "tab")
	sh_append(el, "tab-border-top-container")
	label := sh_append(el, "tab-label")
	file_icon_view_init(&tab.icon, label)
	tab.codicon = sh_append(label, "tab-codicon", "span")
	tab.name = sh_append(label, "tab-name", "span")
	tab.description = sh_append(label, "tab-description", "span")
	tab.action = sh_append(sh_append(el, "tab-actions"), "action-label", "a")
	dom.set_attribute(tab.action, "role", "button")
	dom.set_attribute(tab.action, "draggable", "false")
	sh_append(el, "tab-border-bottom-container")
	hover := base_ui.get_base_layer_hover_delegate()
	tab.hover = hover.setup_managed_hover(hover.data, base_ui.get_default_hover_delegate(.Mouse), el, "", {})

	sh_listen(&tab.store, el, .Pointer_Down, tab, proc(data: rawptr, e: ^dom.Event) {
		tab := cast(^Tab)data
		if e.button != 0 || dom.contains(tab.action, e.target) do return
		base.promise_release(group_show(tab.owner.group, tab.editor))
	})
	sh_listen(&tab.store, el, .Click, tab, proc(data: rawptr, e: ^dom.Event) {
		tab := cast(^Tab)data
		if dom.contains(tab.action, e.target) do tab_run_action(tab)
		else if tab.owner.group.active == tab.editor do group_focus(tab.owner.group)
	})
	sh_listen(&tab.store, el, .Auxclick, tab, proc(data: rawptr, e: ^dom.Event) {
		tab := cast(^Tab)data
		if e.button != 1 do return
		base_ui.event_helper_stop(e, true)
		g := tab.owner.group
		if group_is_sticky(g, tab.editor) {
			switch sh_string(g.area.w, "workbench.editor.preventPinnedEditorClose", "keyboardAndMouse") {
			case "mouse", "keyboardAndMouse":
				base.promise_release(group_show(g, tab.editor))
				return
			}
		}
		base.promise_release(area_close(g.area, {tab.editor}))
	})
	sh_listen(&tab.store, el, .Dblclick, tab, proc(data: rawptr, e: ^dom.Event) {
		tab := cast(^Tab)data
		if dom.contains(tab.action, e.target) do return
		g := tab.owner.group
		if group_is_pinned(g, tab.editor) {
			switch sh_string(g.area.w, "workbench.editor.doubleClickTabToToggleEditorGroupSizes", "expand") {
			case "maximize": run_command_by_id(g.area.w, "workbench.action.toggleMaximizeEditorGroup")
			case "expand": run_command_by_id(g.area.w, "workbench.action.toggleEditorWidths")
			}
		} else {
			group_pin(g, tab.editor)
		}
	})
	sh_listen(&tab.store, el, .Contextmenu, tab, proc(data: rawptr, e: ^dom.Event) {
		tab := cast(^Tab)data
		base_ui.event_helper_stop(e, true)
		show_context_menu(tab, base.Anchor{x = e.client_x, y = e.client_y})
	})
	sh_listen(&tab.store, el, .Key_Down, tab, on_tab_key)
	sh_listen(&tab.store, el, .Drag_Start, tab, proc(data: rawptr, e: ^dom.Event) {
		tab := cast(^Tab)data
		g := tab.owner.group
		s := g.area
		dom.stop_propagation(e)
		drag_clear_editor(&s.drag)
		s.drag = {active = true, group = g.id, input = editor_input_retain(tab.editor.input)}
		if uri, ok := tab.editor.input.resource.?; ok {
			inputs := [?]platform.Dragged_Resource_Editor_Input{{resource = uri}}
			platform_ui.fill_in_editors_drag_data(inputs[:], e)
			if uri.scheme == base.SCHEMAS_FILE do dom.transfer_set_data(e.transfer, "text/plain", base.uri_fs_path(uri, context.temp_allocator))
		}
		base_ui.apply_drag_image(e, tab.editor.input.get_name(tab.editor.input, context.temp_allocator))
	})
	return tab
}

@(private = "file")
tab_destroy :: proc(tab: ^Tab) {
	base_ui.managed_hover_dispose(&tab.hover)
	base.store_destroy(&tab.store)
	if tab.owner.revealed == tab.editor do tab.owner.revealed = nil
	sh_release(&tab.element)
	sh_drop(tab.codicon_id)
	sh_drop(tab.hover_text)
	sh_free_later(tab)
}

@(private = "file")
tab_update :: proc(tab: ^Tab, index: int, description: string) {
	g := tab.owner.group
	w := g.area.w
	e := tab.editor
	input := e.input
	a := context.temp_allocator
	el := tab.element
	sticky := index < g.sticky && tabs_visible_mode(w) == "multiple"
	active := g.active == e
	dirty := editor_input_is_dirty(input) && .Scratchpad not_in input.capabilities
	if dirty && auto_saves_soon(input) do dirty = false
	file := text_file_of_input(input)

	dom.toggle_class(el, "active", active)
	dom.toggle_class(el, "sticky", sticky)
	dom.toggle_class(el, "dirty", dirty)
	dom.toggle_class(el, "first-loose", index == g.sticky && index > 0)
	dom.toggle_class(el, "deleted", file != nil && file.orphaned)
	dom.toggle_class(el, "italic", !group_is_pinned(g, e) && sh_bool(w, "workbench.editor.showPreviewAsItalic", true))
	dom.set_attribute(el, "aria-selected", "true" if active else "false")
	dom.set_attribute(el, "tabindex", "0" if active else "-1")
	switch mode := sh_string(w, "workbench.editor.pinnedTabSizing", "normal"); {
	case sticky && mode != "normal": dom.style_set_px(el, .Left, f64(index) * (38 if mode == "compact" else 80))
	case: dom.style_remove(el, .Left)
	}

	icon: base.Theme_Icon
	if input.get_icon != nil do icon = input.get_icon(input)
	uri, has_uri := input.resource.?
	if icon.id != "" || !has_uri do file_icon_view_hide(&tab.icon)
	dom.toggle_class(tab.codicon, "hidden", icon.id == "")
	if icon.id != "" {
		if icon.id != tab.codicon_id {
			sh_assign(&tab.codicon_id, icon.id)
			dom.set_class_name(tab.codicon, strings.concatenate({"tab-codicon ", base.theme_icon_as_class_name(icon, a)}, a))
		}
	} else if has_uri {
		file_icon_view_set(&tab.icon, w, uri)
	}

	name := input.get_name(input, a)
	text := name
	if sh_bool(w, "workbench.editor.showTabIndex") && tabs_visible_mode(w) == "multiple" do text = fmt.tprintf("%d: %s", index + 1, name)
	dom.set_text_utf8(tab.name, text)
	dom.set_text_utf8(tab.description, description)
	dom.toggle_class(tab.description, "hidden", description == "")

	title := name
	if input.get_title != nil do title = input.get_title(input, .Long, a)
	suffix := ""
	switch {
	case file != nil && file.orphaned: suffix = " \u2022 Deleted"
	case .Readonly in input.capabilities && input.type_id != DIFF_INPUT: suffix = " \u2022 Read-only"
	}
	title = strings.concatenate({title, suffix}, a)
	if title != tab.hover_text {
		sh_assign(&tab.hover_text, title)
		base_ui.managed_hover_update(tab.hover, tab.hover_text)
	}
	state := ", unsaved" if dirty else ""
	dom.set_attribute(el, "aria-label", fmt.tprintf("%s%s%s%s", name, suffix, ", pinned" if sticky else "", state))
	dom.set_class_name(tab.action, strings.concatenate({"action-label ", base.theme_icon_as_class_name({id = "pinned" if sticky else "close"}, a)}, a))
	dom.set_attribute(tab.action, "aria-label", "Unpin" if sticky else "Close")
}

// The dot would only flicker.
@(private = "file")
auto_saves_soon :: proc(input: ^Editor_Input) -> bool {
	f := text_file_of_input(input)
	return f != nil && f.kind == .File && !f.in_error && !f.in_conflict && !f.orphaned && auto_save_mode(f) == .After_Delay && text_file_setting_number(f, "files.autoSaveDelay", 1000) <= 1000
}

@(private = "file")
tab_run_action :: proc(tab: ^Tab) {
	g := tab.owner.group
	if group_is_sticky(g, tab.editor) do group_set_sticky(g, tab.editor, false)
	else do base.promise_release(area_close(g.area, {tab.editor}))
}

@(private = "file")
on_tab_key :: proc(data: rawptr, e: ^dom.Event) {
	tab := cast(^Tab)data
	t := tab.owner
	index := 0
	for other, i in t.tabs do if other == tab do index = i
	switch e.key {
	case "Enter", " ":
		base_ui.event_helper_stop(e, true)
		base.promise_release(group_show(t.group, tab.editor))
		return
	case "ArrowLeft": index -= 1
	case "ArrowRight": index += 1
	case "Home": index = 0
	case "End": index = len(t.tabs) - 1
	case "ContextMenu":
		base_ui.event_helper_stop(e, true)
		show_context_menu(tab, tab.element)
		return
	case: return
	}
	if e.meta_key || e.ctrl_key || e.alt_key do return
	base_ui.event_helper_stop(e, true)
	if index >= 0 && index < len(t.tabs) do dom.focus(t.tabs[index].element)
}

// Tells a command of the tab menu which editor it is about: the second argument, after the uri of its resource.
Editor_Reference :: struct {
	group: int, // the id
	input: ^Editor_Input,
}

@(private = "file")
show_context_menu :: proc(tab: ^Tab, anchor: base_ui.Context_Menu_Anchor) {
	Menu :: struct {
		window:    int,
		keys:      ^platform.Context_Key_Service,
		uri:       string, // owned
		reference: Editor_Reference, // the input is retained
		args:      [2]any,
	}
	g := tab.owner.group
	s := g.area
	m := sh_new(Menu)
	// The keys of this editor rather than those of the active one. Not below the keys of the group, which "Close" can remove
	m.window, m.keys = s.w.id, platform.context_key_service_create_scoped(s.w.services.context_keys)
	append(&s.menu_keys, m.keys) // the end of the area destroys what is left
	apply_editor_keys(g, m.keys, tab.editor)
	if uri, ok := tab.editor.input.resource.?; ok do m.uri = sh_clone(base.uri_to_string(uri, false, context.temp_allocator))
	m.reference = {g.id, editor_input_retain(tab.editor.input)}
	m.args = {any{&m.uri, typeid_of(string)}, any{&m.reference, typeid_of(Editor_Reference)}}
	dom.add_class(tab.element, "menu-open")
	popup_menu_show(s.w, {
		menu = platform.MENU_EDITOR_TITLE_CONTEXT, context_keys = m.keys, args = m.args[:], anchor = anchor, data = m,
		on_hide = proc(data: rawptr) {
			m := cast(^Menu)data
			if s := editors_in(m.window); s != nil do for g in s.groups do for t in g.tabs.tabs do dom.remove_class(t.element, "menu-open")
			// The chosen command still runs after the menu has gone
			base.set_timeout(0, m, proc(data: rawptr) {
				m := cast(^Menu)data
				if s := editors_in(m.window); s != nil do for keys, i in s.menu_keys do if keys == m.keys {
					unordered_remove(&s.menu_keys, i)
					platform.context_key_service_destroy(keys)
					break
				}
				editor_input_release(m.reference.input)
				sh_drop(m.uri)
				free(m, sh_heap())
			})
		},
	})
}

// The editor that a command is about: that of the tab menu, or the active one. `e` is nil in an empty group.
@(private)
command_editor :: proc(s: ^Editors, args: []any) -> (g: ^Editor_Group, e: ^Open_Editor) {
	if len(args) > 1 do if r, ok := args[1].(Editor_Reference); ok {
		if group := area_group_by_id(s, r.group); group != nil do for o in group.list do if o.input == r.input do return group, o
	}
	return s.active, s.active.active
}

// ---------------------------------------------------------------------------------------------------------------------
// Dropping

@(private = "file")
is_copy :: proc(e: ^dom.Event) -> bool {
	when ODIN_OS == .Darwin do return e.alt_key
	else do return e.ctrl_key
}

@(private = "file")
accepts_drag :: proc(s: ^Editors, e: ^dom.Event) -> bool {
	if e.transfer == nil do return false
	return s.drag.active || platform_ui.event_contains_drag_type(e, platform.CODE_DATA_TRANSFER_EDITORS, platform.CODE_DATA_TRANSFER_FILES, platform.DATA_TRANSFER_RESOURCES, base_ui.DATA_TRANSFERS_FILES)
}

@(private = "file")
drag_ended :: proc(s: ^Editors) {
	drag_clear_editor(&s.drag)
	for g in s.groups {
		clear_drop_marks(g.tabs)
		hide_overlay(g)
	}
}

@(private = "file")
clear_drop_marks :: proc(t: ^Editor_Tabs) {
	for tab in t.tabs {
		dom.remove_class(tab.element, "drop-target-left")
		dom.remove_class(tab.element, "drop-target-right")
	}
}

@(private = "file")
drop_index :: proc(t: ^Editor_Tabs, x, y: f64) -> int {
	for tab, i in t.tabs {
		box := dom.get_bounding_client_rect(tab.element)
		if y < box.y || y >= box.y + box.h || x < box.x || x >= box.x + box.w do continue
		return i if x < box.x + box.w / 2 else i + 1
	}
	return len(t.tabs)
}

@(private = "file")
drop_into_group :: proc(g: ^Editor_Group, e: ^dom.Event, index: Maybe(int)) {
	s := g.area
	area_activate(s, g)
	if s.drag.active {
		source := area_group_by_id(s, s.drag.group)
		input := s.drag.input
		if input != nil do editor_input_retain(input)
		defer editor_input_release(input)
		copy := is_copy(e)
		drag_ended(s)
		if source == nil do return
		if input == nil {
			if source == g do return
			if copy do for o in slice.clone(source.list[:], context.temp_allocator) do area_transfer(s, o, g, true, focus = o == source.active)
			else do area_merge(s, source, g)
			group_focus(g)
			return
		}
		for o in source.list do if o.input == input {
			at := index
			if i, ok := index.?; ok && source == g && group_index_of(g, o) < i do at = i - 1
			area_transfer(s, o, g, copy, at)
			break
		}
		return
	}
	at := index
	folders := make([dynamic]Open_Path, context.temp_allocator)
	inputs := platform.extract_editors_drop_data(platform_ui.get_drag_data(e), context.temp_allocator)
	for dropped, i in inputs {
		if uri, ok := dropped.resource.?; ok && uri.scheme == base.SCHEMAS_FILE && dropped.is_external {
			if path := base.uri_fs_path(uri, context.temp_allocator); os.is_dir(path) {
				append(&folders, Open_Path{path = path})
				continue
			}
		}
		untyped := platform.Untyped_Editor_Input{resource = dropped.resource, label = dropped.label}
		if dropped.contents != "" do untyped.contents = dropped.contents
		input := input_for_untyped(s.w, untyped)
		if input == nil do continue
		base.promise_release(group_open(g, input, {pinned = true, index = at, selection = dropped.selection, inactive = i < len(inputs) - 1, preserve_focus = i < len(inputs) - 1}))
		editor_input_release(input)
		if n, ok := at.?; ok do at = n + 1
	}
	if len(folders) > 0 do application_open_paths(folders[:], {window = s.w.id})
}

// ---- onto the editor: into the group, or into a new one at a side ----

@(private = "file")
Drop_Zone :: struct {
	split:     bool,
	direction: Grid_Direction,
}

@(private = "file")
drop_zone :: proc(g: ^Editor_Group, client_x, client_y: f64) -> (zone: Drop_Zone) {
	s := g.area
	if s.drag.active {
		source := area_group_by_id(s, s.drag.group)
		// Splitting off everything that a group has gives the same group again
		if source == g && (s.drag.input == nil || len(g.list) == 1) do return
	}
	if !sh_bool(s.w, "workbench.editor.splitOnDragAndDrop", true) do return
	box := dom.get_bounding_client_rect(g.body)
	x, y := client_x - box.x, client_y - box.y
	edge := 0.3 if s.drag.active && s.drag.input == nil else 0.1
	if x > box.w * edge && x < box.w * (1 - edge) && y > box.h * edge && y < box.h * (1 - edge) do return
	zone.split = true
	if area_side_direction(s) == .Right {
		switch {
		case x < box.w / 3: zone.direction = .Left
		case x > box.w * 2 / 3: zone.direction = .Right
		case: zone.direction = .Up if y < box.h / 2 else .Down
		}
	} else {
		switch {
		case y < box.h / 3: zone.direction = .Up
		case y > box.h * 2 / 3: zone.direction = .Down
		case: zone.direction = .Left if x < box.w / 2 else .Right
		}
	}
	return
}

@(private = "file")
show_overlay :: proc(g: ^Editor_Group, zone: Drop_Zone) {
	if g.overlay == nil do g.overlay = sh_append(g.body, "editor-group-overlay-indicator")
	left, top, width, height := "0", "0", "100%", "100%"
	if zone.split do switch zone.direction {
	case .Left: width = "50%"
	case .Right: left, width = "50%", "50%"
	case .Up: height = "50%"
	case .Down: top, height = "50%", "50%"
	}
	dom.style_set(g.overlay, .Left, left)
	dom.style_set(g.overlay, .Top, top)
	dom.style_set(g.overlay, .Width, width)
	dom.style_set(g.overlay, .Height, height)
}

@(private = "file")
hide_overlay :: proc(g: ^Editor_Group) {
	if g.overlay == nil do return
	dom.remove(g.overlay)
	g.overlay = nil
}

// With Shift the editor below gets the drop, for example to insert a path.
@(private = "file")
is_for_editor :: proc(g: ^Editor_Group, e: ^dom.Event) -> bool {
	return e.shift_key && group_code_editor(g) != nil && sh_bool(g.area.w, "editor.dropIntoEditor.enabled", true)
}

@(private)
group_drop_target_init :: proc(g: ^Editor_Group) {
	sh_listen(&g.store, g.body, .Drag_Over, g, proc(data: rawptr, e: ^dom.Event) {
		g := cast(^Editor_Group)data
		if !accepts_drag(g.area, e) do return
		if is_for_editor(g, e) {
			hide_overlay(g)
			return
		}
		base_ui.event_helper_stop(e, true)
		e.transfer.drop_effect = .Copy if is_copy(e) || !g.area.drag.active else .Move
		show_overlay(g, drop_zone(g, e.client_x, e.client_y))
	}, true)
	sh_listen(&g.store, g.body, .Drag_Leave, g, proc(data: rawptr, e: ^dom.Event) {
		g := cast(^Editor_Group)data
		if e.related_target == nil || !dom.contains_composed(g.body, e.related_target) do hide_overlay(g)
	}, true)
	sh_listen(&g.store, g.body, .Drop, g, proc(data: rawptr, e: ^dom.Event) {
		g := cast(^Editor_Group)data
		if g.overlay == nil do return
		hide_overlay(g)
		base_ui.event_helper_stop(e, true)
		zone := drop_zone(g, e.client_x, e.client_y)
		target := g
		if zone.split do target = area_add_group(g.area, g, zone.direction)
		drop_into_group(target, e, nil)
		// Nothing of the drop could be opened
		if zone.split && len(target.list) == 0 do area_remove_group(g.area, target)
	}, true)
}
