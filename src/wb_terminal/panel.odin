// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/terminal/browser/{terminalView,terminalTabbedView,terminalTabsList}.ts (MIT)
// The view of the panel: the terminals of the active tab and beside them the list of tabs.
package wb_terminal

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import tui "hc:terminal_ui"
import wb "hc:workbench"

@(private = "file")
NARROW_WIDTH :: 46.0
@(private = "file")
WIDE_MINIMUM :: 80.0
@(private = "file")
MIDPOINT :: 63.0
@(private = "file")
ACTIONS_MINIMUM :: 105.0
@(private = "file")
MAXIMUM_WIDTH :: 500.0
@(private = "file")
WIDTH_KEY :: "tabs-list-width-horizontal"
@(private = "file")
DRAG_FORMAT :: "application/x-hypercode-terminals"

@(private)
Tab_Row :: struct {
	id:      int, // of the instance
	element: ^dom.Element, // owned by the list
	hover:   base.Disposable,
}

@(private)
Rename :: struct {
	id:    int, // 0 = nobody renames
	input: ^dom.Element,
	old:   string, // static title before, owned
}

@(private)
Panel :: struct {
	t:             ^Terminals,
	view:          ^wb.View,
	element:       ^dom.Element, // .integrated-terminal
	terminals:     ^dom.Element, // .terminal-groups
	tabs:          ^dom.Element, // .terminal-tabs-container
	list:          ^dom.Element,
	sash:          ^base_ui.Sash,
	sash_width:    f64, // of the list when the drag started
	list_width:    f64,
	width, height: f64,
	tabs_shown:    bool,
	rows:          [dynamic]Tab_Row,
	selected:      [dynamic]int,
	focus_id:      int, // the row of the keyboard
	active_id:     int, // the terminal that was active at the last update
	mouse:         bool,
	list_focused:  bool,
	signature:     string, // what the rows show, owned
	rename:        Rename,
	update:        base.Run_Once_Scheduler,
	drag_timer:    base.Timer, // opens the tab under a dragged file
	drag_id:       int,
	store:         base.Disposable_Store,
}

@(private)
register_panel :: proc() {
	wb.register_view_container({
		id = "terminal", title = "Terminal", icon = base.CODICON_TERMINAL, order = 3, location = .Panel, is_default = false, merge_single_view = true,
	})
	wb.register_view({id = VIEW_ID, container_id = "terminal", name = "Terminal", icon = base.CODICON_TERMINAL, create = panel_create})
}

@(private = "file")
panel_create :: proc(data: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	t := terminals_of(w)
	h := wb.sh_heap()
	p := wb.sh_new(Panel)
	p.t, p.view = t, view
	p.rows.allocator, p.selected.allocator, p.store.items.allocator = h, h, h
	p.element = wb.sh_append(view.body, "integrated-terminal")
	p.terminals = wb.sh_append(p.element, "terminal-groups")
	p.tabs = wb.sh_append(p.element, "terminal-tabs-container")
	p.list = wb.sh_append(p.tabs, "terminal-tabs-list")
	dom.set_attribute(p.list, "tabindex", "0")
	dom.set_attribute(p.list, "role", "listbox")
	dom.set_attribute(p.list, "aria-label", "Terminal tabs")
	dom.set_attribute(p.list, "aria-multiselectable", "true")
	p.list_width = platform.storage_service_get_number(w.services.storage, WIDTH_KEY, .Profile, 120)
	base.run_once_scheduler_init(&p.update, p, proc(data: rawptr) {panel_refresh((^Panel)(data))}, 0)
	p.sash = base_ui.sash_create(p.element, {
		data = p,
		get_position = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {
			p := (^Panel)(data)
			return p.list_width if tabs_left(p) else p.width - p.list_width
		},
		get_start = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {return 0},
		get_length = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {return (^Panel)(data).height},
	}, {orientation = .Vertical})
	base.subscribe(&p.sash.on_did_start, p, proc(data: rawptr, _: base_ui.Sash_Event) {
		p := (^Panel)(data)
		p.sash_width = p.list_width
	})
	base.subscribe(&p.sash.on_did_change, p, proc(data: rawptr, e: base_ui.Sash_Event) {
		p := (^Panel)(data)
		moved := e.current_x - e.start_x
		set_list_width(p, p.sash_width + (moved if tabs_left(p) else -moved))
	})
	base.subscribe(&p.sash.on_did_reset, p, proc(data: rawptr, _: struct{}) {
		p := (^Panel)(data)
		set_list_width(p, NARROW_WIDTH if p.list_width >= MIDPOINT else ideal_width(p))
	})
	base.subscribe(&p.sash.on_did_end, p, proc(data: rawptr, _: struct{}) {
		p := (^Panel)(data)
		platform.storage_service_store(p.t.w.services.storage, WIDTH_KEY, p.list_width, .Profile, .User)
	})
	listen :: proc(p: ^Panel, el: ^dom.Element, type: dom.Event_Type, call: proc(data: rawptr, e: ^dom.Event), capture := false) {
		wb.sh_listen(&p.store, el, type, p, call, capture)
	}
	listen(p, p.list, .Mouse_Down, on_mouse_down)
	listen(p, p.list, .Click, on_click)
	listen(p, p.list, .Key_Down, on_key_down)
	listen(p, p.tabs, .Contextmenu, on_context_menu)
	listen(p, p.tabs, .Dblclick, proc(data: rawptr, e: ^dom.Event) {
		p := (^Panel)(data)
		if row_at(p, e.target) == nil do new_terminal(p.t, default_launch(p.t), .Panel)
	})
	listen(p, p.list, .Focus, proc(data: rawptr, e: ^dom.Event) {list_focus_changed((^Panel)(data), true)})
	listen(p, p.list, .Blur, proc(data: rawptr, e: ^dom.Event) {list_focus_changed((^Panel)(data), false)})
	listen(p, p.tabs, .Mouse_Enter, proc(data: rawptr, e: ^dom.Event) {
		p := (^Panel)(data)
		p.mouse = true
		tab_keys(p)
	})
	listen(p, p.tabs, .Mouse_Leave, proc(data: rawptr, e: ^dom.Event) {
		p := (^Panel)(data)
		p.mouse = false
		tab_keys(p)
	})
	listen(p, p.list, .Drag_Start, on_drag_start)
	listen(p, p.tabs, .Drag_Over, on_drag_over)
	listen(p, p.tabs, .Drag_Leave, proc(data: rawptr, e: ^dom.Event) {drop_mark((^Panel)(data), nil, "")})
	listen(p, p.tabs, .Drop, on_drop)
	// A tab that is dropped on the terminals joins them
	listen(p, p.terminals, .Drag_Over, proc(data: rawptr, e: ^dom.Event) {
		if e.transfer == nil || !dom.transfer_has(e.transfer, DRAG_FORMAT) do return
		e.transfer.drop_effect = .Move
		dom.prevent_default(e)
		dom.stop_propagation(e)
	}, true)
	listen(p, p.terminals, .Drop, proc(data: rawptr, e: ^dom.Event) {
		p := (^Panel)(data)
		if e.transfer == nil || !dom.transfer_has(e.transfer, DRAG_FORMAT) do return
		dom.prevent_default(e)
		dom.stop_propagation(e)
		g := p.t.active_group
		list := dragged(p, e.transfer)
		if g == nil || len(list) == 0 do return
		index := len(g.instances)
		for i, at in g.instances {
			box := dom.get_bounding_client_rect(i.element)
			middle := box.y + box.h / 2 if g.vertical else box.x + box.w / 2
			if (e.client_y if g.vertical else e.client_x) < middle {
				index = at
				break
			}
		}
		join_terminals(g, list, index)
	}, true)
	base.store_add(&p.store, platform.context_key_service_subscribe(t.w.services.context_keys, p, proc(data: rawptr, e: platform.Context_Key_Change_Event) {
		if contains_string(e.keys, "panelPosition") do panel_layout((^Panel)(data))
	}))
	t.panel = p
	for g in t.groups do panel_adopt_group(p, g)
	panel_refresh(p)
	return {
		data = p,
		layout = proc(data: rawptr, width, height: f64) {
			p := (^Panel)(data)
			p.width, p.height = width, height
			panel_layout(p)
		},
		focus = proc(data: rawptr) {
			p := (^Panel)(data)
			panel_ensure_terminal(p)
			if g := p.t.active_group; g != nil && g.active != nil do tui.view_focus(g.active.view)
			else do dom.focus(p.list)
		},
		set_visible = proc(data: rawptr, visible: bool) {
			p := (^Panel)(data)
			if visible {
				for i in p.t.instances do instance_apply_theme(i)
				base.set_timeout(0, nil if p.t == nil else rawptr(uintptr(p.t.w.id)), proc(data: rawptr) {
					w := wb.application_get_window(int(uintptr(data)))
					if w == nil do return
					if terminals := terminals_of(w); terminals != nil && terminals.panel != nil do panel_ensure_terminal(terminals.panel)
				})
			}
			context_keys_update(p.t)
		},
		destroy = proc(data: rawptr) {
			p := (^Panel)(data)
			p.t.panel = nil
			base.store_destroy(&p.store)
			base.run_once_scheduler_destroy(&p.update)
			base.clear_timeout(p.drag_timer)
			base_ui.sash_destroy(p.sash)
			for g in p.t.groups do if g.element.parent != nil do dom.remove(g.element)
			clear_rows(p)
			delete(p.rows)
			delete(p.selected)
			wb.sh_drop(p.signature)
			wb.sh_drop(p.rename.old)
			wb.sh_release(&p.element)
			wb.sh_release(&p.terminals)
			wb.sh_release(&p.tabs)
			wb.sh_release(&p.list)
			free(p, wb.sh_heap())
		},
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Terminals

@(private)
panel_adopt_group :: proc(p: ^Panel, g: ^Group) {
	dom.append_child(p.terminals, g.element)
	panel_show_group(p)
}

@(private)
panel_show_group :: proc(p: ^Panel) {
	for g in p.t.groups do wb.sh_show(g.element, g == p.t.active_group)
	panel_layout(p)
}

// Makes the first terminal when the view shows without one.
@(private)
panel_ensure_terminal :: proc(p: ^Panel) {
	t := p.t
	if t.closing || t.w.phase < .Restored || !p.view.visible do return
	panel_trust_changed(p)
	if !may_start(t) do return
	restore_layout(t)
	if len(t.groups) > 0 do return
	i := terminal_create(t.w, default_launch(t), .Panel)
	if i != nil && wb.view_has_focus(p.view) do tui.view_focus(i.view)
}

@(private)
panel_trust_changed :: proc(p: ^Panel) {
	off := !may_start(p.t) && len(p.t.groups) == 0
	wb.view_set_message(p.view, "Terminals do not start by themselves in Restricted Mode, because a shell can run code of this folder. Create a terminal to trust the folder." if off else "")
	if !off && wb.workspace_is_trusted(p.t.w) && p.view.visible && len(p.t.groups) == 0 && p.t.w.phase >= .Restored {
		restore_layout(p.t)
		if len(p.t.groups) == 0 do terminal_create(p.t.w, default_launch(p.t), .Panel)
	}
}

@(private = "file")
tabs_left :: proc(p: ^Panel) -> bool {return wb.sh_string(p.t.w, PREFIX + "tabs.location", "right") == "left"}

@(private = "file")
narrow :: proc(p: ^Panel) -> bool {return p.list_width < MIDPOINT}

@(private = "file")
set_list_width :: proc(p: ^Panel, wanted: f64) {
	width := wanted
	if width < MIDPOINT do width = NARROW_WIDTH
	else do width = clamp(width, WIDE_MINIMUM, MAXIMUM_WIDTH)
	if width == p.list_width do return
	p.list_width = width
	panel_layout(p)
	panel_update(p)
}

@(private = "file")
ideal_width :: proc(p: ^Panel) -> f64 {
	longest := 0
	for i in p.t.instances do if i.group != nil do longest = max(longest, strings.rune_count(i.title) + strings.rune_count(i.description) + 1)
	return clamp(f64(longest) * 7 + 60, WIDE_MINIMUM, 300)
}

@(private)
panel_layout :: proc(p: ^Panel) {
	if p.width <= 0 || p.height <= 0 do return
	left := tabs_left(p)
	dom.toggle_class(p.element, "tabs-left", left)
	wb.sh_show(p.tabs, p.tabs_shown)
	width := p.width
	if p.tabs_shown {
		p.list_width = min(p.list_width, max(NARROW_WIDTH, p.width - 80))
		width -= p.list_width
		dom.style_set_px(p.tabs, .Width, p.list_width)
	}
	base_ui.sash_set_state(p.sash, .Enabled if p.tabs_shown else .Disabled)
	base_ui.sash_layout(p.sash)
	dom.style_set_px(p.terminals, .Width, width)
	dom.style_set_px(p.terminals, .Height, p.height)
	if p.t.active_group != nil do group_layout(p.t.active_group, width, p.height)
}

// ---------------------------------------------------------------------------------------------------------------------
// Tabs

@(private)
panel_update :: proc(p: ^Panel) {base.run_once_scheduler_schedule(&p.update)}

@(private = "file")
count_condition :: proc(p: ^Panel, key: string) -> bool {
	t := p.t
	count := 0
	for g in t.groups do count += len(g.instances)
	switch wb.sh_string(t.w, key, "singleTerminalOrNarrow") {
	case "always": return true
	case "never": return false
	case "singleTerminal": return count == 1
	}
	return count == 1 || narrow(p)
}

@(private = "file")
tabs_should_show :: proc(p: ^Panel) -> bool {
	t := p.t
	if !t.settings.tabs_enabled do return false
	switch wb.sh_string(t.w, PREFIX + "tabs.hideCondition", "singleTerminal") {
	case "never": return true
	case "singleGroup": return len(t.groups) > 1
	}
	return len(t.groups) > 1 || len(t.groups) == 1 && len(t.groups[0].instances) > 1
}

@(private = "file")
panel_refresh :: proc(p: ^Panel) {
	t := p.t
	if t.closing do return
	shown := tabs_should_show(p)
	if shown != p.tabs_shown {
		p.tabs_shown = shown
		panel_layout(p)
	}
	hidden := !shown
	enabled := t.settings.tabs_enabled
	context_keys_layout(t, narrow(p), hidden, !enabled || count_condition(p, PREFIX + "tabs.showActions"))

	// With the tabs hidden, or too narrow, the title of the view tells which terminal shows
	title := ""
	if g := t.active_group; g != nil && g.active != nil && (!enabled || count_condition(p, PREFIX + "tabs.showActiveTerminal")) {
		title = g.active.title
		if len(g.instances) > 1 do title = fmt.tprintf("%s (%d of %d)", title, slice.linear_search(g.instances[:], g.active) or_else 0 + 1, len(g.instances))
		if s := status_primary(g.active); s != nil && s.severity >= .Warning do title = fmt.tprintf("%s · %s", title, s.tooltip)
	}
	if p.view.description != title do wb.view_set_description(p.view, title)

	for index := len(p.selected) - 1; index >= 0; index -= 1 {
		if i := instance_from_id(t, p.selected[index]); i == nil || i.group == nil do ordered_remove(&p.selected, index)
	}
	// The selection follows the active terminal, but one of several rows keeps the others
	if t.active_group != nil && t.active_group.active != nil {
		id := t.active_group.active.id
		if len(p.selected) == 0 || id != p.active_id && !slice.contains(p.selected[:], id) {
			clear(&p.selected)
			append(&p.selected, id)
			p.focus_id = id
		}
		p.active_id = id
	}
	if instance_from_id(t, p.focus_id) == nil do p.focus_id = p.selected[0] if len(p.selected) > 0 else 0

	if p.rename.id == 0 {
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "%v %v ", narrow(p), p.list_width >= ACTIONS_MINIMUM)
		for g in t.groups {
			strings.write_string(&b, "\n")
			for i in g.instances {
				fmt.sbprintf(&b, "%d|%s|%s|%s|%s|", i.id, i.title, i.description, instance_icon(i).id, instance_color(i))
				for s in i.statuses do fmt.sbprintf(&b, "%s%s%v%s,", s.id, s.icon.id, s.severity, s.tooltip)
			}
		}
		signature := strings.to_string(b)
		if signature != p.signature || len(p.rows) == 0 {
			wb.sh_assign(&p.signature, signature)
			build_rows(p)
		}
	}
	mark_rows(p)
	tab_keys(p)
}

@(private = "file")
clear_rows :: proc(p: ^Panel) {
	for &row in p.rows do base.dispose(&row.hover)
	clear(&p.rows)
}

// "terminal.ansiRed" as a CSS value.
@(private)
color_value :: proc(id: string, allocator := context.temp_allocator) -> string {
	for c in id do switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '-', '_':
	case: return ""
	}
	name, _ := strings.replace_all(id, ".", "-", context.temp_allocator)
	return strings.concatenate({"var(--vscode-", name, ")"}, allocator)
}

@(private = "file")
build_rows :: proc(p: ^Panel) {
	doc := p.t.w.doc
	clear_rows(p)
	dom.clear_children(p.list)
	is_narrow := narrow(p)
	animate := wb.sh_bool(p.t.w, PREFIX + "tabs.enableAnimation", true)
	child :: proc(parent: ^dom.Node, classes: string, text := "") -> ^dom.Element {
		el := dom.create_element(parent.doc, "div")
		dom.set_class_name(el, classes)
		if text != "" do dom.set_text_utf8(el, text)
		dom.append_child(parent, el)
		return el
	}
	for g in p.t.groups do for i, index in g.instances {
		row := child(p.list, "terminal-tabs-entry")
		dom.set_attribute(row, "role", "option")
		dom.set_attribute(row, "draggable", "true")
		dom.dataset_set(row, "id", wb.sh_int(i.id))
		dom.set_attribute(row, "aria-label", fmt.tprintf("Terminal %d %s%s", i.id, i.title, fmt.tprintf(", split %d of %d", index + 1, len(g.instances)) if len(g.instances) > 1 else ""))
		if len(g.instances) > 1 do child(row, "tab-prefix", "┌" if index == 0 else "└" if index == len(g.instances) - 1 else "├")

		primary := status_primary(i)
		icon := instance_icon(i)
		if is_narrow && primary != nil && primary.severity > .None do icon = primary.icon
		if !animate do icon.id = strings.trim_suffix(icon.id, "~spin")
		glyph := base_ui.render_icon(doc, icon)
		dom.add_class(glyph, "tab-icon")
		if color := color_value(instance_color(i)); instance_color(i) != "" && color != "" do dom.style_set(glyph, .Color, color)
		dom.append_child(row, glyph)
		if !is_narrow {
			child(row, "tab-name", i.title)
			child(row, "tab-description", i.description)
			for s in i.statuses {
				status_icon := s.icon
				if !animate do status_icon.id = strings.trim_suffix(status_icon.id, "~spin")
				el := base_ui.render_icon(doc, status_icon)
				dom.add_class(el, "tab-status")
				if s.severity == .Error do dom.add_class(el, "error")
				else if s.severity == .Warning do dom.add_class(el, "warning")
				dom.append_child(row, el)
			}
			if p.list_width >= ACTIONS_MINIMUM {
				actions := child(row, "tab-actions")
				for action in ([2]struct {icon: base.Theme_Icon, name, label: string}{{base.CODICON_SPLIT_HORIZONTAL, "split", "Split Terminal"}, {base.CODICON_TRASH, "kill", "Kill Terminal"}}) {
					button := base_ui.render_icon(doc, action.icon)
					dom.add_class(button, "tab-action")
					dom.dataset_set(button, "action", action.name)
					dom.set_attribute(button, "role", "button")
					dom.set_attribute(button, "aria-label", action.label)
					dom.append_child(actions, button)
				}
			}
		}
		delegate := base_ui.get_base_layer_hover_delegate()
		r := Tab_Row{id = i.id, element = row}
		if delegate.setup_managed_hover != nil {
			hover := delegate.setup_managed_hover(delegate.data, base_ui.get_default_hover_delegate(.Element), row, hover_text(i), {})
			box := wb.sh_new(base_ui.Managed_Hover)
			box^ = hover
			r.hover = base.to_disposable(box, proc(data: rawptr) {
				base_ui.managed_hover_dispose((^base_ui.Managed_Hover)(data))
				free(data, wb.sh_heap())
			})
		}
		append(&p.rows, r)
	}
}

@(private = "file")
hover_text :: proc(i: ^Instance) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, i.title)
	if i.description != "" do fmt.sbprintf(&b, "  %s", i.description)
	if i.shell_pid > 0 do fmt.sbprintf(&b, "\nProcess ID (PID): %d", i.shell_pid)
	if i.session != nil && i.session.shell_path != "" {
		fmt.sbprintf(&b, "\nCommand line: %s", i.session.shell_path)
		for a in i.launch.args do fmt.sbprintf(&b, " %s", a)
	}
	if i.session != nil && i.launch.kind == .Shell do strings.write_string(&b, "\nShell integration: On" if i.session.shell_type != .Unknown && !i.launch.no_shell_integration && wb.sh_bool(i.t.w, PREFIX + "shellIntegration.enabled", true) else "\nShell integration: Off")
	for s in i.statuses do if s.tooltip != "" do fmt.sbprintf(&b, "\n%s", s.tooltip)
	return strings.to_string(b)
}

@(private = "file")
mark_rows :: proc(p: ^Panel) {
	active := p.t.active_group
	for row in p.rows {
		selected := slice.contains(p.selected[:], row.id)
		i := instance_from_id(p.t, row.id)
		dom.toggle_class(row.element, "selected", selected)
		dom.toggle_class(row.element, "focused", row.id == p.focus_id && p.list_focused)
		dom.toggle_class(row.element, "is-active", i != nil && i.group == active && active != nil && active.active == i)
		dom.set_attribute(row.element, "aria-selected", "true" if selected else "false")
	}
	dom.toggle_class(p.list, "has-focus", p.list_focused)
}

@(private = "file")
tab_keys :: proc(p: ^Panel) {
	i := instance_from_id(p.t, p.focus_id)
	context_keys_tabs(p.t, p.list_focused, p.mouse, len(p.selected), i != nil && i.group != nil && len(i.group.instances) > 1)
}

@(private = "file")
list_focus_changed :: proc(p: ^Panel, focused: bool) {
	p.list_focused = focused
	mark_rows(p)
	tab_keys(p)
	context_keys_update(p.t)
}

@(private = "file")
row_at :: proc(p: ^Panel, target: ^dom.Node) -> ^Tab_Row {
	for n := target; n != nil; n = n.parent do for &row in p.rows do if row.element == n do return &row
	return nil
}

// The terminals that a command of the tabs is about: the selected ones, or the one in focus. Temp allocator.
@(private)
tabs_selection :: proc(t: ^Terminals) -> []^Instance {
	out := make([dynamic]^Instance, context.temp_allocator)
	if p := t.panel; p != nil {
		for g in t.groups do for i in g.instances do if slice.contains(p.selected[:], i.id) do append(&out, i)
	}
	if len(out) == 0 && t.active_group != nil && t.active_group.active != nil do append(&out, t.active_group.active)
	return out[:]
}

@(private)
tabs_focused_instance :: proc(t: ^Terminals) -> ^Instance {
	if t.panel != nil do if i := instance_from_id(t, t.panel.focus_id); i != nil do return i
	return t.active_group.active if t.active_group != nil else nil
}

@(private)
tabs_focus :: proc(t: ^Terminals) {
	wb.views_open_view(t.w, VIEW_ID, false)
	p := t.panel
	if p == nil do return
	if t.active_group != nil && t.active_group.active != nil do select_only(p, t.active_group.active.id)
	if p.tabs_shown do dom.focus(p.list)
}

@(private = "file")
select_only :: proc(p: ^Panel, id: int) {
	clear(&p.selected)
	append(&p.selected, id)
	p.focus_id = id
	mark_rows(p)
	tab_keys(p)
}

@(private = "file")
row_index :: proc(p: ^Panel, id: int) -> int {
	for row, i in p.rows do if row.id == id do return i
	return -1
}

@(private = "file")
extend_to :: proc(p: ^Panel, id: int) {
	anchor := row_index(p, p.selected[0]) if len(p.selected) > 0 else 0
	to := row_index(p, id)
	if anchor < 0 || to < 0 do return
	first := p.rows[anchor].id
	clear(&p.selected)
	append(&p.selected, first) // stays the anchor
	for index in min(anchor, to) ..= max(anchor, to) do if index != anchor do append(&p.selected, p.rows[index].id)
	p.focus_id = id
	mark_rows(p)
	tab_keys(p)
}

@(private = "file")
on_mouse_down :: proc(data: rawptr, e: ^dom.Event) {
	p := (^Panel)(data)
	row := row_at(p, e.target)
	if row == nil || p.rename.id != 0 && row.id == p.rename.id do return
	i := instance_from_id(p.t, row.id)
	if i == nil do return
	if e.button == 1 { // the middle button closes a tab
		kill_terminals(p.t, {i})
	}
}

// Not when the button goes down: a tab that is dragged must not become the terminal that it is dropped on.
@(private = "file")
on_click :: proc(data: rawptr, e: ^dom.Event) {
	p := (^Panel)(data)
	row := row_at(p, e.target)
	if row == nil || e.button != 0 || p.rename.id != 0 && row.id == p.rename.id do return
	i := instance_from_id(p.t, row.id)
	if i == nil do return
	for n := e.target; n != nil && n != row.element; n = n.parent {
		switch dom.dataset_get(n, "action") {
		case "split":
			dom.prevent_default(e)
			split_terminal(i)
			return
		case "kill":
			dom.prevent_default(e)
			kill_terminals(p.t, tabs_selection(p.t) if slice.contains(p.selected[:], i.id) else {i})
			return
		}
	}
	if e.shift_key {
		extend_to(p, row.id)
		return
	}
	if e.meta_key {
		if index, ok := slice.linear_search(p.selected[:], row.id); ok && len(p.selected) > 1 do ordered_remove(&p.selected, index)
		else if !ok do append(&p.selected, row.id)
		p.focus_id = row.id
		mark_rows(p)
		tab_keys(p)
		return
	}
	select_only(p, row.id)
	single := wb.sh_string(p.t.w, PREFIX + "tabs.focusMode", "doubleClick") == "singleClick"
	set_active(i)
	group_activate(i.group)
	if single || e.detail >= 2 {
		dom.prevent_default(e)
		tui.view_focus(i.view)
	}
}

@(private = "file")
on_key_down :: proc(data: rawptr, e: ^dom.Event) {
	p := (^Panel)(data)
	if p.rename.id != 0 || len(p.rows) == 0 do return
	index := max(row_index(p, p.focus_id), 0)
	next := index
	switch e.key {
	case "ArrowUp": next = max(index - 1, 0)
	case "ArrowDown": next = min(index + 1, len(p.rows) - 1)
	case "Home": next = 0
	case "End": next = len(p.rows) - 1
	case " ":
		if i := instance_from_id(p.t, p.focus_id); i != nil do instance_show(i)
		dom.prevent_default(e)
		return
	case "a":
		if !e.meta_key do return
		clear(&p.selected)
		for row in p.rows do append(&p.selected, row.id)
		mark_rows(p)
		tab_keys(p)
		dom.prevent_default(e)
		dom.stop_propagation(e)
		return
	case: return
	}
	if e.meta_key || e.ctrl_key || e.alt_key do return
	dom.prevent_default(e)
	id := p.rows[next].id
	if e.shift_key do extend_to(p, id)
	else {
		select_only(p, id)
		if i := instance_from_id(p.t, id); i != nil do set_active(i)
	}
	dom.scroll_into_view(p.rows[next].element, .Nearest)
}

@(private = "file")
on_context_menu :: proc(data: rawptr, e: ^dom.Event) {
	p := (^Panel)(data)
	dom.prevent_default(e)
	dom.stop_propagation(e)
	row := row_at(p, e.target)
	if row == nil && e.target == p.list && p.list_focused && e.detail == 0 && len(p.rows) > 0 && e.client_x == 0 && e.client_y == 0 {
		row = &p.rows[max(row_index(p, p.focus_id), 0)] // from the keyboard
	}
	if row != nil && !slice.contains(p.selected[:], row.id) do select_only(p, row.id)
	if row != nil do p.focus_id = row.id
	tab_keys(p)
	anchor: base_ui.Context_Menu_Anchor = base.Anchor{x = e.client_x, y = e.client_y}
	if e.client_x == 0 && e.client_y == 0 && row != nil do anchor = row.element
	wb.popup_menu_show(p.t.w, {menu = platform.MENU_TERMINAL_TAB_CONTEXT if row != nil else platform.MENU_TERMINAL_TAB_EMPTY_AREA_CONTEXT, context_keys = p.t.w.services.context_keys, anchor = anchor})
}

// ---------------------------------------------------------------------------------------------------------------------
// Rename in place

// False when the tab is not on the screen; the caller then asks in a box.
@(private)
tabs_rename :: proc(t: ^Terminals, i: ^Instance) -> bool {
	p := t.panel
	if p == nil || !p.tabs_shown || !p.view.visible || narrow(p) do return false
	index := row_index(p, i.id)
	if index < 0 do return false
	rename_end(p, false)
	row := p.rows[index].element
	p.rename.id = i.id
	wb.sh_assign(&p.rename.old, i.static_title)
	dom.add_class(row, "renaming")
	dom.set_attribute(row, "draggable", "false")
	input := dom.create_element(p.t.w.doc, "input")
	dom.set_class_name(input, "tab-rename")
	dom.set_attribute(input, "aria-label", "Type terminal name. Press Enter to confirm or Escape to cancel.")
	dom.append_child(row, input)
	dom.control_set_value(input, text16(i.title))
	p.rename.input = input
	_ = dom.add_listener(input, .Key_Down, p, proc(data: rawptr, e: ^dom.Event) {
		p := (^Panel)(data)
		dom.stop_propagation(e)
		if e.is_composing do return
		if e.key == "Enter" || e.key == "Escape" {
			dom.prevent_default(e)
			rename_end(p, e.key == "Enter")
			dom.focus(p.list)
		}
	})
	_ = dom.add_listener(input, .Blur, p, proc(data: rawptr, e: ^dom.Event) {rename_end((^Panel)(data), true)})
	dom.focus(input)
	dom.control_select_all(input)
	return true
}

@(private = "file")
rename_end :: proc(p: ^Panel, accept: bool) {
	if p.rename.id == 0 do return
	id := p.rename.id
	p.rename.id = 0
	value := base.utf16_to_string(dom.control_value(p.rename.input), context.temp_allocator)
	p.rename.input = nil
	wb.sh_assign(&p.signature, "")
	if i := instance_from_id(p.t, id); i != nil && accept && strings.trim_space(value) != i.title do instance_rename(i, strings.trim_space(value))
	panel_update(p)
}

// ---------------------------------------------------------------------------------------------------------------------
// Drag and drop

@(private = "file")
on_drag_start :: proc(data: rawptr, e: ^dom.Event) {
	p := (^Panel)(data)
	row := row_at(p, e.target)
	if row == nil || e.transfer == nil || p.rename.id != 0 do return
	i := instance_from_id(p.t, row.id)
	if i == nil do return
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d", p.t.w.id)
	list := tabs_selection(p.t) if slice.contains(p.selected[:], row.id) else []^Instance{i}
	for item in list do fmt.sbprintf(&b, ",%d", item.id)
	dom.transfer_set_data(e.transfer, DRAG_FORMAT, strings.to_string(b))
	dom.transfer_set_drag_label(e.transfer, text16(list[0].title if len(list) == 1 else fmt.tprintf("%d", len(list))))
}

// Terminals of this window only: a process can not change its window.
@(private = "file")
dragged :: proc(p: ^Panel, transfer: ^dom.Data_Transfer) -> []^Instance {
	out := make([dynamic]^Instance, context.temp_allocator)
	text := dom.transfer_get_data(transfer, DRAG_FORMAT)
	first := true
	for part in strings.split_iterator(&text, ",") {
		id := strconv.parse_int(part, 10) or_continue
		if first && id != p.t.w.id do return nil
		if !first do if i := instance_from_id(p.t, id); i != nil do append(&out, i)
		first = false
	}
	return out[:]
}

@(private = "file")
Drop_Place :: enum u8 {
	Before,
	Into,
	After,
}

@(private = "file")
drop_place :: proc(p: ^Panel, row: ^Tab_Row, y: f64) -> Drop_Place {
	box := dom.get_bounding_client_rect(row.element)
	i := instance_from_id(p.t, row.id)
	at := (y - box.y) / max(box.h, 1)
	if i == nil do return .Into
	// Inside of a group there is no place for another tab
	if at < 0.25 && i.group != nil && i.group.instances[0] == i do return .Before
	if at > 0.75 && i.group != nil && i.group.instances[len(i.group.instances) - 1] == i do return .After
	return .Into
}

@(private = "file")
drop_mark :: proc(p: ^Panel, target: ^Tab_Row, class: string) {
	for &row in p.rows do for name in ([3]string{"drop-before", "drop-into", "drop-after"}) do dom.toggle_class(row.element, name, &row == target && name == class)
	if target == nil {
		base.clear_timeout(p.drag_timer)
		p.drag_timer, p.drag_id = 0, 0
	}
}

@(private = "file")
on_drag_over :: proc(data: rawptr, e: ^dom.Event) {
	p := (^Panel)(data)
	if e.transfer == nil do return
	row := row_at(p, e.target)
	if dom.transfer_has(e.transfer, DRAG_FORMAT) {
		dom.prevent_default(e)
		e.transfer.drop_effect = .Move
		if row == nil {
			drop_mark(p, nil, "")
			return
		}
		switch drop_place(p, row, e.client_y) {
		case .Before: drop_mark(p, row, "drop-before")
		case .Into: drop_mark(p, row, "drop-into")
		case .After: drop_mark(p, row, "drop-after")
		}
		return
	}
	if row == nil || len(dom.transfer_files(e.transfer)) == 0 do return
	dom.prevent_default(e)
	e.transfer.drop_effect = .Copy
	drop_mark(p, row, "drop-into")
	if p.drag_id != row.id {
		base.clear_timeout(p.drag_timer)
		p.drag_id = row.id
		p.drag_timer = base.set_timeout(500, p, proc(data: rawptr) {
			p := (^Panel)(data)
			p.drag_timer = 0
			if i := instance_from_id(p.t, p.drag_id); i != nil do set_active(i)
		})
	}
}

@(private = "file")
on_drop :: proc(data: rawptr, e: ^dom.Event) {
	p := (^Panel)(data)
	row := row_at(p, e.target)
	defer drop_mark(p, nil, "")
	if e.transfer == nil do return
	target := instance_from_id(p.t, row.id) if row != nil else nil
	if !dom.transfer_has(e.transfer, DRAG_FORMAT) {
		files := dom.transfer_files(e.transfer)
		if target == nil || len(files) == 0 do return
		dom.prevent_default(e)
		instance_show(target)
		tui.view_paste_files(target.view, files)
		return
	}
	dom.prevent_default(e)
	list := dragged(p, e.transfer)
	if len(list) == 0 || target != nil && len(list) == 1 && list[0] == target do return
	place_ := drop_place(p, row, e.client_y) if row != nil else .After
	if place_ == .Into {
		g := target.group
		index, _ := slice.linear_search(g.instances[:], target)
		join_terminals(g, list, index + 1)
		return
	}
	// Whole groups move; a single pane of a group leaves it
	whole := list[0].group != nil
	if whole do for i in list[0].group.instances do if !slice.contains(list, i) do whole = false
	for i in list do if i.group != list[0].group do whole = whole && i.group != nil
	if whole {
		moved := make([dynamic]^Group, context.temp_allocator)
		for i in list do if !slice.contains(moved[:], i.group) do append(&moved, i.group)
		for g in moved {
			if target != nil && target.group == g do continue
			at := len(p.t.groups)
			if target != nil do at = group_index(target.group) + (0 if place_ == .Before else 1)
			group_move(g, at)
		}
		return
	}
	at := len(p.t.groups)
	if target != nil do at = group_index(target.group) + (0 if place_ == .Before else 1)
	for i in list {
		if i.group == nil do continue
		group_remove(i.group, i)
		group_add(group_create(p.t, min(at, len(p.t.groups))), i)
		at += 1
	}
	set_active(list[0])
	fire_change(p.t)
}
