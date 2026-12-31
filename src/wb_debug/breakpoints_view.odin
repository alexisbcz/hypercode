// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/breakpointsView.ts (MIT).
// The view "Breakpoints": the exception filters of the adapter, then the breakpoints as a list or below their files.
package wb_debug

import "core:fmt"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dap"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"
import "hc:trees"
import wb "hc:workbench"

@(private)
BREAKPOINTS_VIEW :: "workbench.debug.breakPointsView"

@(private)
Breakpoints_View :: struct {
	d:       ^Debug,
	view:    ^wb.View,
	host:    ^dom.Element, // retained
	tree:    ^Debug_Tree,
	items:   [dynamic]string, // the id of a breakpoint, or "file:" and a uri; owned
	timer:   base.Timer,
	visible: bool,
	stale:   bool,
	focus:   base_ui.Focus_Tracker,
	store:   base.Disposable_Store,
}

@(private)
breakpoints_view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	d := debug_of(w)
	v := wb.sh_new(Breakpoints_View)
	v.d, v.view, v.stale = d, view, true
	v.items.allocator, v.store.items.allocator = heap(), heap()
	d.views.breakpoints = v
	v.host = wb.sh_element(w.doc, "debug-pane")
	dom.append_child(view.body, v.host)
	v.tree = debug_tree_create(w, v.host, {
		label = "Breakpoints",
		data = v, fill = fill, tooltip = tooltip, actions = actions, on_action = on_action, on_activate = on_activate, on_menu = on_menu,
		css = `.debug-check { flex: none; width: 14px; height: 14px; margin-right: 6px; box-sizing: border-box; display: flex; align-items: center; justify-content: center; border-radius: 3px; border: 1px solid var(--vscode-checkbox-border); background-color: var(--vscode-checkbox-background); color: var(--vscode-checkbox-foreground); font: 12px codicon; }
.debug-check.checked::before { content: "\eab2"; }`,
		icon = proc(data: rawptr, node: int) -> trees.Remapped_Icon {
			v := (^Breakpoints_View)(data)
			b := breakpoint_at(v, node)
			if b == nil || b.kind == .Exception do return {}
			icon, _ := breakpoint_look(v.d, b)
			color := "var(--vscode-debugIcon-breakpointForeground)"
			if !b.enabled || !v.d.activated do color = "var(--vscode-debugIcon-breakpointDisabledForeground)"
			else if strings.has_suffix(icon.id, "unverified") do color = "var(--vscode-debugIcon-breakpointUnverifiedForeground)"
			return {codicon = icon.id, color = color}
		},
	})
	base_ui.focus_tracker_init(&v.focus, v.host)
	base.store_add(&v.store, base.subscribe(&v.focus.on_did_focus, v, proc(data: rawptr, _: struct{}) {put((^Breakpoints_View)(data).d, .Breakpoints_Focused, true)}))
	base.store_add(&v.store, base.subscribe(&v.focus.on_did_blur, v, proc(data: rawptr, _: struct{}) {put((^Breakpoints_View)(data).d, .Breakpoints_Focused, false)}))
	put(d, .Breakpoints_Focused, false)
	base.store_add(&v.store, base.subscribe(&d.on_did_change, v, proc(data: rawptr, c: Change) {
		if c.kinds & {.Breakpoints, .State, .Focus} != {} do schedule((^Breakpoints_View)(data))
	}))
	base.store_add(&v.store, base.subscribe(&w.services.configuration.on_did_change_configuration, v, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if wb.sh_affects(e, "debug.breakpointsView.presentation") do schedule((^Breakpoints_View)(data))
	}))
	return {data = v, focus = proc(data: rawptr) {debug_tree_focus((^Breakpoints_View)(data).tree)}, set_visible = set_visible, destroy = destroy}
}

@(private = "file")
destroy :: proc(data: rawptr) {
	v := (^Breakpoints_View)(data)
	v.d.views.breakpoints = nil
	wb.sh_clear_timer(&v.timer)
	base.store_destroy(&v.store)
	base_ui.focus_tracker_destroy(&v.focus)
	debug_tree_destroy(v.tree)
	for id in v.items do wb.sh_drop(id)
	delete(v.items)
	wb.sh_release(cast(^^dom.Node)&v.host)
	wb.sh_free_later(v)
}

@(private = "file")
set_visible :: proc(data: rawptr, visible: bool) {
	v := (^Breakpoints_View)(data)
	v.visible = visible
	if visible && v.stale do refresh(v)
}

@(private = "file")
schedule :: proc(v: ^Breakpoints_View) {
	if !v.visible {
		v.stale = true
		return
	}
	if v.timer != {} do return
	v.timer = base.set_timeout(20, v, proc(data: rawptr) {
		v := (^Breakpoints_View)(data)
		v.timer = {}
		refresh(v)
	})
}

@(private = "file")
breakpoint_at :: proc(v: ^Breakpoints_View, node: int) -> ^Breakpoint {
	if node < 0 || node >= len(v.tree.nodes) do return nil
	return breakpoint_by_id(v.d, v.items[v.tree.nodes[node].item])
}

@(private = "file")
refresh :: proc(v: ^Breakpoints_View) {
	if v.tree.edit != nil {
		schedule(v)
		return
	}
	v.stale = false
	d := v.d
	for id in v.items do wb.sh_drop(id)
	clear(&v.items)
	nodes := make([dynamic]Tree_Node, context.temp_allocator)
	add :: proc(v: ^Breakpoints_View, nodes: ^[dynamic]Tree_Node, id: string, parent := -1, open := false) -> int {
		append(nodes, Tree_Node{id = id, parent = parent, item = len(v.items), open = open})
		append(&v.items, wb.sh_clone(id))
		return len(nodes) - 1
	}
	as_tree := wb.sh_string(d.w, "debug.breakpointsView.presentation", "list") == "tree"
	for b in d.breakpoints do if b.kind == .Exception && exception_shown(d, b) do add(v, &nodes, b.id)
	for b in d.breakpoints do if b.kind == .Function || b.kind == .Data do add(v, &nodes, b.id)
	file, file_node := "", -1
	for b in d.breakpoints do if b.kind == .Source && !b.temporary {
		if as_tree && b.key != file {
			file = b.key
			file_node = add(v, &nodes, fmt.tprintf("file:%s", b.key), -1, true)
		}
		add(v, &nodes, b.id, file_node)
	}
	for b in d.breakpoints do if b.kind == .Instruction do add(v, &nodes, b.id)
	debug_tree_set(v.tree, nodes[:])
	debug_tree_refresh(v.tree)
	// Those of the session that did not work out
	problems, shown := 0, 0
	state := debug_state(d)
	for b in d.breakpoints {
		if b.kind != .Exception do shown += 1
		if b.enabled && b.kind == .Source && (state == .Running || state == .Stopped) && !breakpoint_verified(d, b) && breakpoint_message(d, b) != "" do problems += 1
	}
	wb.view_set_description(v.view, fmt.tprintf("%d not verified", problems) if problems > 0 else "")
}

@(private = "file")
hit_text :: proc(b: ^Breakpoint) -> string {
	if b.condition != "" && b.hit_condition != "" do return fmt.tprintf("Expression: %s | Hit Count: %s", b.condition, b.hit_condition)
	if b.condition != "" do return fmt.tprintf("Expression: %s", b.condition)
	if b.hit_condition != "" do return fmt.tprintf("Hit Count: %s", b.hit_condition)
	return ""
}

@(private = "file")
fill :: proc(data: rawptr, node: int, content: ^dom.Element) {
	v := (^Breakpoints_View)(data)
	d := v.d
	row := wb.sh_append(content, "debug-row")
	text :: proc(row: ^dom.Element, class, text: string) {
		if text == "" do return
		el := wb.sh_append(row, class, "span")
		dom.set_text_utf8(el, one_line(text, 500))
	}
	check := wb.sh_append(row, "debug-check")
	dom.set_attribute(check, "role", "checkbox")
	_ = dom.add_listener(check, .Click, v, on_check)
	b := breakpoint_at(v, node)
	if b == nil {
		// A file
		id := v.items[v.tree.nodes[node].item]
		on, count := 0, 0
		key := strings.trim_prefix(id, "file:")
		uri: base.Uri
		for other in d.breakpoints do if other.kind == .Source && other.key == key {
			uri = other.uri
			count += 1
			if other.enabled do on += 1
		}
		dom.toggle_class(check, "checked", on > 0)
		dom.set_attribute(check, "aria-checked", "true" if on == count else "mixed" if on > 0 else "false")
		text(row, "debug-row-name", base_name(uri))
		text(row, "debug-row-detail", base.path_dirname(relative_label(d.w, uri)))
		return
	}
	dom.toggle_class(check, "checked", b.enabled)
	dom.set_attribute(check, "aria-checked", "true" if b.enabled else "false")
	if !b.enabled || (!d.activated && b.kind != .Exception) do dom.add_class(row, "disabled")
	switch b.kind {
	case .Exception:
		text(row, "debug-row-name", b.name if b.name != "" else fmt.tprintf("%s exceptions", b.filter))
		if b.condition != "" do text(row, "debug-row-detail", fmt.tprintf("Expression: %s", b.condition))
	case .Function:
		text(row, "debug-row-name", b.name)
		text(row, "debug-row-detail", hit_text(b))
	case .Data:
		text(row, "debug-row-name", b.name)
		access := "Read" if b.access == .Read else "Write" if b.access == .Write else "Access"
		detail := hit_text(b)
		text(row, "debug-row-detail", fmt.tprintf("%s  %s", access, detail) if detail != "" else access)
	case .Instruction:
		text(row, "debug-row-name", b.reference if b.reference != "" else fmt.tprintf("0x%x", b.resolved))
		text(row, "debug-row-detail", hit_text(b))
	case .Source:
		in_file := v.tree.nodes[node].parent >= 0
		line, column := breakpoint_place(d, b)
		detail := b.log_message if b.log_message != "" else hit_text(b)
		if trigger := breakpoint_by_id(d, b.triggered_by); trigger != nil && detail == "" do detail = fmt.tprintf("after %s:%d", base_name(trigger.uri), trigger.line)
		if in_file {
			text(row, "debug-row-name", detail if detail != "" else source_line(d, b))
		} else {
			text(row, "debug-row-name", base_name(b.uri))
			directory := base.path_dirname(relative_label(d.w, b.uri))
			text(row, "debug-row-detail", detail if detail != "" else "" if directory == "." else directory)
		}
		place := fmt.tprintf("%d:%d", line, column) if column > 0 && b.column > 0 else fmt.tprint(line)
		if b.mode_label != "" do place = fmt.tprintf("%s: %s", b.mode_label, place)
		text(row, "debug-row-place", place)
	}
}

// The text of the line of a breakpoint, when the file is open.
@(private = "file")
source_line :: proc(d: ^Debug, b: ^Breakpoint) -> string {
	line, _ := breakpoint_place(d, b)
	text := text_of_line(d, b.uri, line)
	return strings.trim_space(text) if text != "" else fmt.tprintf("Line %d", line)
}

@(private = "file")
on_check :: proc(data: rawptr, e: ^dom.Event) {
	v := (^Breakpoints_View)(data)
	dom.stop_propagation(e)
	dom.prevent_default(e)
	if v.tree.tree == nil || v.tree.tree.view == nil do return
	node, ok := debug_tree_row(v.tree, trees.file_tree_view_path_of(v.tree.tree.view, e.target))
	if ok do toggle(v, node)
}

@(private = "file")
toggle :: proc(v: ^Breakpoints_View, node: int) {
	d := v.d
	if b := breakpoint_at(v, node); b != nil {
		breakpoint_enable(d, b, !b.enabled)
		return
	}
	key := strings.trim_prefix(v.items[v.tree.nodes[node].item], "file:")
	enable := true
	for b in d.breakpoints do if b.kind == .Source && b.key == key && b.enabled do enable = false
	list := make([dynamic]^Breakpoint, context.temp_allocator)
	for b in d.breakpoints do if b.kind == .Source && b.key == key do append(&list, b)
	for b in list do breakpoint_enable(d, b, enable)
}

@(private = "file")
tooltip :: proc(data: rawptr, node: int) -> string {
	v := (^Breakpoints_View)(data)
	b := breakpoint_at(v, node)
	if b == nil do return ""
	_, message := breakpoint_look(v.d, b)
	return clipped(message, 2000)
}

@(private = "file")
actions :: proc(data: rawptr, node: int) -> []trees.Row_Action {
	v := (^Breakpoints_View)(data)
	b := breakpoint_at(v, node)
	out := make([dynamic]trees.Row_Action, context.temp_allocator)
	if b != nil && (b.kind == .Source || (b.kind == .Exception && b.supports_condition)) do append(&out, trees.Row_Action{id = "debug.editBreakpoint", label = "Edit Condition...", icon = {codicon = "edit"}})
	if b != nil && b.kind == .Function do append(&out, trees.Row_Action{id = "debug.editFunctionBreakpoint", label = "Edit Function Condition...", icon = {codicon = "edit"}})
	if b == nil || b.kind != .Exception do append(&out, trees.Row_Action{id = REMOVE_BREAKPOINT, label = "Remove Breakpoint", icon = {codicon = "close"}})
	return out[:]
}

@(private = "file")
on_action :: proc(data: rawptr, node: int, action: string) {
	v := (^Breakpoints_View)(data)
	d := v.d
	wb.sh_assign(&d.target_breakpoint, v.items[v.tree.nodes[node].item])
	wb.run_command_by_id(d.w, action)
	wb.sh_assign(&d.target_breakpoint, "")
}

@(private = "file")
on_activate :: proc(data: rawptr, node: int, event: trees.Activation_Event) {
	v := (^Breakpoints_View)(data)
	b := breakpoint_at(v, node)
	if b == nil do return
	#partial switch event.kind {
	case .Middle_Click: return
	case .Double_Click:
		if b.kind == .Function {
			breakpoint_edit_in_row(v.d, b, .Name)
			return
		}
	}
	breakpoint_open(v.d, b, {preserve_focus = event.kind == .Click, pinned = event.kind != .Click, to_side = event.meta_key || event.ctrl_key || event.alt_key})
}

// Shows where a breakpoint is.
@(private)
breakpoint_open :: proc(d: ^Debug, b: ^Breakpoint, how: Reveal) {
	#partial switch b.kind {
	case .Source:
		line, column := breakpoint_place(d, b)
		open_at(d.w, b.uri, ec.Range{line, max(column, 1), line, max(column, 1)}, how)
	case .Instruction:
		disassembly_open(d, how.preserve_focus, b.reference, b.offset)
	}
}

@(private = "file")
on_menu :: proc(data: rawptr, node: int, anchor: base_ui.Context_Menu_Anchor) {
	v := (^Breakpoints_View)(data)
	d := v.d
	wb.sh_assign(&d.target_breakpoint, v.items[v.tree.nodes[node].item])
	keys_of_breakpoint(d, breakpoint_at(v, node))
	wb.popup_menu_show(d.w, {menu = platform.MENU_DEBUG_BREAKPOINTS_CONTEXT, context_keys = v.view.context_keys, anchor = anchor, data = to_data(d.handle), on_hide = proc(data: rawptr) {
		base.set_timeout(100, data, proc(data: rawptr) {
			d := get_debug(to_handle(data))
			if d == nil do return
			wb.sh_assign(&d.target_breakpoint, "")
			if d.views.breakpoints != nil do debug_tree_close_menu(d.views.breakpoints.tree)
		})
	}})
}

@(private = "file")
keys_of_breakpoint :: proc(d: ^Debug, b: ^Breakpoint) {
	if b == nil {
		put(d, .Breakpoint_Item_Type, "breakpointsFolder")
		put(d, .Breakpoint_Has_Condition, false)
		put(d, .Breakpoint_Supports_Condition, false)
		put(d, .Breakpoint_Has_Modes, false)
		put(d, .Breakpoint_Item_Bytes, false)
		return
	}
	types := [Breakpoint_Kind]string{.Source = "breakpoint", .Function = "functionBreakpoint", .Data = "dataBreakpoint", .Exception = "exceptionBreakpoint", .Instruction = "instructionBreakpoint"}
	put(d, .Breakpoint_Item_Type, types[b.kind])
	put(d, .Breakpoint_Has_Condition, b.condition != "" || b.hit_condition != "" || b.log_message != "")
	put(d, .Breakpoint_Supports_Condition, b.kind != .Exception || b.supports_condition)
	put(d, .Breakpoint_Has_Modes, len(modes_for(d, b.kind)) > 1)
	put(d, .Breakpoint_Item_Bytes, b.address != "")
}

// The breakpoints that a command of the view means: those of the open menu, or the selected ones.
@(private)
target_breakpoints :: proc(d: ^Debug) -> []^Breakpoint {
	id := d.target_breakpoint
	v := d.views.breakpoints
	if id == "" && v != nil {
		node := debug_tree_focused(v.tree)
		if node >= 0 && node < len(v.tree.nodes) do id = v.items[v.tree.nodes[node].item]
	}
	out := make([dynamic]^Breakpoint, context.temp_allocator)
	key := strings.trim_prefix(id, "file:")
	if id == "" do return nil
	for b in d.breakpoints do if b.id == id || (key != id && b.kind == .Source && b.key == key) do append(&out, b)
	return out[:]
}

// ---- Editing in the row

@(private)
Row_Field :: enum u8 {
	Name,
	Condition,
	Hit_Count,
}

@(private)
breakpoint_edit_in_row :: proc(d: ^Debug, b: ^Breakpoint, field: Row_Field) {
	wb.views_open_view(d.w, BREAKPOINTS_VIEW, true)
	v := d.views.breakpoints
	if v == nil do return
	refresh(v)
	node := -1
	for n, i in v.tree.nodes do if v.items[n.item] == b.id do node = i
	if node < 0 do return
	Edit :: struct {
		d:     Handle,
		id:    string, // owned
		field: Row_Field,
	}
	edit := wb.sh_new(Edit)
	edit^ = {d.handle, wb.sh_clone(b.id), field}
	text, label := b.name, "Type function breakpoint."
	switch field {
	case .Name: if b.name == "" do label = "Function to break on"
	case .Condition: text, label = b.condition, "Type expression. Function breakpoint will break when expression evaluates to true" if b.kind == .Function else "Break when expression evaluates to true"
	case .Hit_Count: text, label = b.hit_condition, "Break when hit count is met"
	}
	put(d, .Breakpoint_Input_Focused, true)
	debug_tree_edit(v.tree, node, text, label, edit, proc(data: rawptr, value: string, ok: bool) {
		edit := (^Edit)(data)^
		free(data, heap())
		defer wb.sh_drop(edit.id)
		d := get_debug(edit.d)
		if d == nil do return
		put(d, .Breakpoint_Input_Focused, false)
		b := breakpoint_by_id(d, edit.id)
		if b == nil do return
		written := strings.trim_space(value)
		if edit.field == .Name && (written == "" || (!ok && b.name == "")) {
			if b.name == "" || ok do breakpoints_remove(d, {b})
			return
		}
		if !ok do return
		switch edit.field {
		case .Name: wb.sh_assign(&b.name, written)
		case .Condition: wb.sh_assign(&b.condition, written)
		case .Hit_Count: wb.sh_assign(&b.hit_condition, written)
		}
		breakpoints_changed(d)
		send_kind(d, b.kind, b.key)
	})
}

// A new row whose name the user writes.
@(private)
function_breakpoint_prompt :: proc(d: ^Debug) {
	wb.views_open_view(d.w, BREAKPOINTS_VIEW, true)
	b := breakpoint_create(.Function)
	append(&d.breakpoints, b)
	breakpoints_changed(d, false)
	breakpoint_edit_in_row(d, b, .Name)
}

@(private)
breakpoint_mode_prompt :: proc(d: ^Debug, b: ^Breakpoint) {
	list := pick_list_create()
	for m in modes_for(d, b.kind) do pick_list_add(list, m.mode, m.label, m.description)
	Mode :: struct {
		d:  Handle,
		id: string,
	}
	m := wb.sh_new(Mode)
	m^ = {d.handle, wb.sh_clone(b.id)}
	pick_show(d.w, list, {placeholder = "Select Breakpoint Mode"}, m, proc(data: rawptr, w: ^wb.Workbench, item: ^Pick_Item) {
		m := (^Mode)(data)
		d := get_debug(m.d)
		b := breakpoint_by_id(d, m.id) if d != nil else nil
		if b == nil || item == nil do return
		wb.sh_assign(&b.mode, item.id)
		for mode in modes_for(d, b.kind) do if mode.mode == item.id do wb.sh_assign(&b.mode_label, mode.label)
		breakpoints_changed(d)
		send_kind(d, b.kind, b.key)
	}, proc(data: rawptr) {
		wb.sh_drop((^Mode)(data).id)
		free(data, heap())
	})
}

// ---- Data breakpoints on an address

// "0x1234 + 0xff", "0x1234 - 0x1300" or a single address.
@(private = "file")
parse_range :: proc(text: string) -> (address: string, bytes: int, problem: string) {
	s := strings.trim_space(text)
	at := strings.index_any(s, "+-")
	start, end, sign := s, "1", u8('+')
	if at > 0 do start, end, sign = strings.trim_space(s[:at]), strings.trim_space(s[at + 1:]), s[at]
	if start == "" do return "", 0, "Address should be a range of numbers the form \"[Start] - [End]\" or \"[Start] + [Bytes]\""
	number :: proc(s: string) -> (u64, bool) {
		if len(s) > 2 && (s[:2] == "0x" || s[:2] == "0X") do return strconv.parse_u64_of_base(s[2:], 16)
		return strconv.parse_u64_of_base(s, 10)
	}
	a, ok := number(start)
	if !ok do return "", 0, fmt.tprintf("Number must be a decimal integer or hex value starting with \"0x\", got %s", start)
	b, ok2 := number(end)
	if !ok2 do return "", 0, fmt.tprintf("Number must be a decimal integer or hex value starting with \"0x\", got %s", end)
	if sign == '-' {
		if a > b do return "", 0, fmt.tprintf("End (%s) should be greater than Start (%s)", end, start)
		b -= a
	}
	return fmt.tprintf("0x%x", a), int(min(b, 1 << 40)), ""
}

@(private)
address_breakpoint_prompt :: proc(d: ^Debug, existing: ^Breakpoint = nil) {
	if focused_session(d) == nil do return
	wb.sh_assign(&d.replaced_breakpoint, existing.id if existing != nil else "")
	input_show(d.w, {
		prompt = "Enter a memory range in which to break",
		placeholder = "Absolute range (0x1234 - 0x1300) or range of bytes after an address (0x1234 + 0xff)",
		value = fmt.tprintf("%s + %d", existing.address, existing.bytes) if existing != nil && existing.address != "" else "",
		ignore_focus_lost = true,
	}, 0, proc(w: ^wb.Workbench, _: int, value: Maybe(string)) {
		d := debug_of(w)
		text, ok := value.?
		s := focused_session(d) if d != nil else nil
		if !ok || s == nil do return
		address, bytes, problem := parse_range(text)
		if problem != "" {
			notify(w, .Error, problem)
			return
		}
		Range :: struct {
			d:       Handle,
			address: string,
			bytes:   int,
			description: string,
		}
		r := wb.sh_new(Range)
		r^ = {d = d.handle, address = wb.sh_clone(address), bytes = bytes}
		drop :: proc(r: ^Range) {
			wb.sh_drop(r.address)
			wb.sh_drop(r.description)
			free(r, heap())
		}
		finish :: proc(d: ^Debug, r: ^Range, access: dap.Data_Breakpoint_Access_Type) {
			if old := breakpoint_by_id(d, d.replaced_breakpoint); old != nil do breakpoints_remove(d, {old})
			breakpoint_add_data(d, {description = r.description, address = r.address, bytes = r.bytes, can_persist = true, access = access})
		}
		ask(s, dap.DATA_BREAKPOINT_INFO, dap.Data_Breakpoint_Info_Arguments{name = address, bytes = bytes, as_address = true}, r, proc(data: rawptr, body: ^dap.Data_Breakpoint_Info_Response_Body, err: base.Error) {
			r := (^Range)(data)
			d := get_debug(r.d)
			if d == nil || err != nil || body.data_id == "" {
				if d != nil do notify(d.w, .Error, fmt.tprintf("Failed to set data breakpoint at %s: %s", r.address, base.get_error_message(err) if err != nil else clipped(body.description, 500)))
				drop(r)
				return
			}
			r.description = wb.sh_clone(clipped(body.description, 500))
			if len(body.access_types) < 2 {
				finish(d, r, body.access_types[0] if len(body.access_types) == 1 else .Write)
				drop(r)
				return
			}
			list := pick_list_create()
			for a in body.access_types do pick_list_add(list, ACCESS_NAMES[a], ACCESS_NAMES[a])
			pick_show(d.w, list, {placeholder = "Select the access type to monitor"}, r, proc(data: rawptr, w: ^wb.Workbench, item: ^Pick_Item) {
				d := debug_of(w)
				if d == nil || item == nil do return
				for name, a in ACCESS_NAMES do if name == item.id do finish(d, (^Range)(data), a)
			}, proc(data: rawptr) {drop((^Range)(data))})
		})
	})
}

@(private = "file")
ACCESS_NAMES := [dap.Data_Breakpoint_Access_Type]string{.Read = "read", .Write = "write", .Read_Write = "readWrite"}
