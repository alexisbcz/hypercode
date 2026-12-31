// The Language Servers view of the panel: the servers of the window with their state and progress, and the log of the selected one.
package wb_language

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:editor_lsp"
import "hc:lsp"
import "hc:platform"
import "hc:trees"
import wb "hc:workbench"

@(private)
SERVER_CONTAINER :: "workbench.panel.languageServers"
@(private)
SERVER_VIEW :: "workbench.panel.languageServers.view"

@(private = "file")
Row_Kind :: enum u8 {
	Server,
	Work,
	Missing,
}

// Texts are owned; the server itself may be gone by the time a row is used.
@(private = "file")
Row :: struct {
	kind:    Row_Kind,
	key:     string, // of the server, see server_key; the id of a missing one
	label:   string,
	detail:  string,
	tooltip: string,
	icon:    string,
	color:   string,
	work:    int, // index in the list of the host
	cancel:  bool,
	page:    string, // home page
	running: bool,
}

@(private)
Server_View :: struct {
	w:           ^wb.Workbench,
	s:           ^Servers, // nil after the feature has ended
	view:        ^wb.View,
	root:        ^dom.Element,
	list:        ^dom.Element,
	output:      ^dom.Element,
	tree:        ^Key_Tree,
	rows:        [dynamic]Row,
	sash:        ^base_ui.Sash,
	fraction:    f64, // of the width that the list has
	start_width: f64,
	editor:      ^eb.Code_Editor,
	model:       ^ec.Text_Model,
	shown:       string, // owned key of the server whose log shows
	client:      ^lsp.Client, // of `shown`, while it exists
	log:         base.Disposable,
	pending:     strings.Builder, // new entries
	log_timer:   base.Timer,
	list_timer:  base.Timer,
	store:       base.Disposable_Store,
}

@(private = "file")
CSS :: `
.language-servers-view { position: relative; display: flex; width: 100%; height: 100%; overflow: hidden; }
.language-servers-view > .server-list { flex: none; height: 100%; overflow: hidden; border-right: 1px solid var(--vscode-panel-border); box-sizing: border-box; }
.language-servers-view > .server-output { flex: 1; min-width: 0; height: 100%; overflow: hidden; }
`

@(init, private = "file")
register_css :: proc "contextless" () {base_ui.register_widget_css("~language-servers-view", CSS)}

@(private)
register_server_view :: proc() {
	wb.register_view_container({id = SERVER_CONTAINER, title = "Language Servers", icon = {id = "server-process"}, order = 6, location = .Panel, hide_if_empty = true, merge_single_view = true})
	wb.register_view({id = SERVER_VIEW, container_id = SERVER_CONTAINER, name = "Language Servers", icon = {id = "server-process"}, order = 1, create = view_create})
	wb.register_view_welcome_content({view_id = SERVER_VIEW, content = "No language server runs. Servers start when a file of their language opens in a trusted folder.\n[Configure Language Servers](command:hypercode.languageServers.configure)"})
	only := platform.context_key_expr_equals("view", SERVER_VIEW)
	title := platform.MENU_VIEW_TITLE
	wb.register_menu_item(title, "hypercode.languageServers.restartAll", "Restart All Language Servers", "1_servers", 1, only)
	wb.register_menu_item(title, "hypercode.languageServers.find", "Look for Installed Language Servers Again", "1_servers", 2, only)
	wb.register_menu_item(title, "hypercode.languageServers.configure", "Configure Language Servers", "1_servers", 3, only)
	command("hypercode.languageServers.clearLog", "Clear Log", "", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if s := servers_of(w); s != nil && s.view != nil {
			strings.builder_reset(&s.view.pending)
			ec.text_model_set_value(s.view.model, string16{})
		}
		return nil
	}, {hidden = true, icon = "clear-all", menus = {{id = title, when_ = only, group = "navigation", order = 1}}})
}

@(private = "file")
view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	context.allocator = heap()
	v := new(Server_View)
	v.w, v.view, v.fraction = w, view, 0.35
	v.rows.allocator, v.store.items.allocator = heap(), heap()
	v.pending = strings.builder_make(heap())
	v.root = dom.node_retain(wb.sh_append(view.body, "language-servers-view"))
	v.list = wb.sh_append(v.root, "server-list")
	v.output = wb.sh_append(v.root, "server-output")
	hooks := trees.Row_Hooks {
		data = v,
		label = proc(data: rawptr, row: ^trees.Visible_Row) -> (string, bool) {
			r := row_of(data, row)
			return r.label if r != nil else "", r != nil
		},
		detail = proc(data: rawptr, row: ^trees.Visible_Row) -> string {
			r := row_of(data, row)
			return r.detail if r != nil else ""
		},
		tooltip = proc(data: rawptr, row: ^trees.Visible_Row) -> string {
			r := row_of(data, row)
			return r.tooltip if r != nil else ""
		},
		icon = proc(data: rawptr, row: ^trees.Visible_Row) -> (trees.Remapped_Icon, bool) {
			r := row_of(data, row)
			return trees.Remapped_Icon{codicon = r.icon, color = r.color} if r != nil else {}, true
		},
		actions = row_actions,
		on_action = proc(data: rawptr, row: ^trees.Visible_Row, action_id: string, button: ^dom.Element) {
			if r := row_of(data, row); r != nil do run_action(cast(^Server_View)data, r, action_id)
		},
		on_activate = proc(data: rawptr, row: ^trees.Visible_Row, event: trees.Activation_Event) {
			r := row_of(data, row)
			if r != nil && r.kind == .Missing && event.kind != .Middle_Click do run_action(cast(^Server_View)data, r, "page")
		},
	}
	v.tree = key_tree_create(w, v.list, {data = v, label = "Language Servers", hooks = hooks, on_select = proc(data: rawptr, node: int) {
		v := cast(^Server_View)data
		if node >= 0 && v.rows[v.tree.nodes[node].item].kind != .Missing do show_log(v, v.rows[v.tree.nodes[node].item].key)
	}})

	// The log
	resource := base.Uri{scheme = "output", path = fmt.tprintf("/language-servers-%d", w.id)}
	v.model = ec.model_service_create_model(w.editor_services.models, string16{}, nil, resource, true)
	options: eb.Editor_Construction_Options
	options.values[.Read_Only] = true
	options.values[.Line_Numbers] = "off"
	options.values[.Folding] = false
	options.values[.Glyph_Margin] = false
	options.values[.Word_Wrap] = "on"
	options.values[.Render_Line_Highlight] = "none"
	options.values[.Scroll_Beyond_Last_Line] = false
	options.values[.Line_Decorations_Width] = 8.0
	options.values[.Aria_Label] = "Log of the language server"
	minimap := base.js_object_create(context.temp_allocator)
	base.js_object_set(minimap, "enabled", false)
	options.values[.Minimap] = minimap
	v.editor = eb.code_editor_create(w.services, v.output, &options, {context_keys = view.context_keys, is_simple_widget = true})
	eb.code_editor_set_model(v.editor, v.model)

	v.sash = base_ui.sash_create(v.root, {
		data = v,
		get_position = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {return list_width(cast(^Server_View)data)},
		get_start = proc(_: rawptr, _: ^base_ui.Sash) -> f64 {return 0},
		get_length = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {return (cast(^Server_View)data).view.height},
	}, {orientation = .Vertical})
	base.store_add(&v.store, base.subscribe(&v.sash.on_did_start, v, proc(data: rawptr, _: base_ui.Sash_Event) {
		v := cast(^Server_View)data
		v.start_width = list_width(v)
	}))
	base.store_add(&v.store, base.subscribe(&v.sash.on_did_change, v, proc(data: rawptr, e: base_ui.Sash_Event) {
		v := cast(^Server_View)data
		if v.view.width <= 0 do return
		v.fraction = clamp((v.start_width + e.current_x - e.start_x) / v.view.width, 0.1, 0.9)
		view_layout(v, v.view.width, v.view.height)
	}))
	base.store_add(&v.store, base.subscribe(&v.sash.on_did_reset, v, proc(data: rawptr, _: struct{}) {
		v := cast(^Server_View)data
		v.fraction = 0.35
		view_layout(v, v.view.width, v.view.height)
	}))

	v.s = servers_of(w)
	if v.s != nil {
		v.s.view = v
		base.store_add(&v.store, base.subscribe(&v.s.on_change, v, proc(data: rawptr, _: struct{}) {
			v := cast(^Server_View)data
			// The client of the log may be on its way out: it is valid for this call only
			if v.client != nil && find_client(v) != v.client do drop_client(v)
			if v.list_timer == 0 do v.list_timer = base.set_timeout(50, v, proc(data: rawptr) {
				v := cast(^Server_View)data
				v.list_timer = 0
				update_rows(v)
			})
		}))
	}
	update_rows(v)
	return {
		data = v,
		layout = view_layout,
		focus = proc(data: rawptr) {key_tree_focus((cast(^Server_View)data).tree)},
		destroy = view_destroy,
	}
}

@(private)
server_view_detach :: proc(v: ^Server_View) {
	drop_client(v)
	wb.sh_clear_timer(&v.list_timer)
	v.s = nil
}

@(private = "file")
view_destroy :: proc(data: rawptr) {
	v := cast(^Server_View)data
	context.allocator = heap()
	if v.s != nil do v.s.view = nil
	drop_client(v)
	wb.sh_clear_timer(&v.list_timer)
	wb.sh_clear_timer(&v.log_timer)
	base.store_destroy(&v.store)
	base_ui.sash_destroy(v.sash)
	key_tree_destroy(v.tree)
	eb.code_editor_destroy(v.editor)
	ec.text_model_destroy(v.model)
	clear_rows(v)
	delete(v.rows)
	strings.builder_destroy(&v.pending)
	wb.sh_drop(v.shown)
	wb.sh_release(&v.root)
	wb.sh_free_later(v)
}

@(private = "file")
list_width :: proc(v: ^Server_View) -> f64 {return clamp(v.view.width * v.fraction, min(120, v.view.width), max(v.view.width - 120, 0))}

@(private = "file")
view_layout :: proc(data: rawptr, width, height: f64) {
	v := cast(^Server_View)data
	list := clamp(width * v.fraction, min(120, width), max(width - 120, 0)) if width > 240 else width / 2
	dom.style_set_px(v.list, .Width, list)
	base_ui.sash_layout(v.sash)
	eb.code_editor_layout(v.editor, ec.Dimension{max(width - list, 0), height})
}

// ---- The list

@(private = "file")
row_of :: proc(data: rawptr, row: ^trees.Visible_Row) -> ^Row {
	v := cast(^Server_View)data
	if v.tree == nil do return nil
	node, ok := key_tree_row(v.tree, row.path)
	if !ok do return nil
	item := v.tree.nodes[node].item
	return &v.rows[item] if item < len(v.rows) else nil
}

@(private = "file")
clear_rows :: proc(v: ^Server_View) {
	for r in v.rows {
		wb.sh_drop(r.key)
		wb.sh_drop(r.label)
		wb.sh_drop(r.detail)
		wb.sh_drop(r.tooltip)
		wb.sh_drop(r.page)
	}
	clear(&v.rows)
}

@(private = "file")
update_rows :: proc(v: ^Server_View) {
	s := v.s
	if s == nil do return
	clear_rows(v)
	nodes := make([dynamic]Key_Node, context.temp_allocator)
	if s.pool != nil {
		for server in editor_lsp.server_pool_get_servers(s.pool, context.temp_allocator) {
			key := server_key(server)
			state := editor_lsp.pool_server_get_state(server)
			r := Row{kind = .Server, key = wb.sh_clone(key), label = wb.sh_clone(server.name)}
			files := count_text(server.documents, "file", "files")
			r.detail = fmt.aprintf("%s, %s, %s", state_text(server), root_label(server), files, allocator = heap())
			r.tooltip = fmt.aprintf("%s\n%s", relative_label(v.w, server.root), state_text(server), allocator = heap())
			switch state {
			case .Running: r.icon, r.color, r.running = "pass", "var(--vscode-testing-iconPassed)", true
			case .Starting, .Restarting: r.icon, r.running = "sync", true
			case .Stopping: r.icon = "sync"
			case .Stopped: r.icon = "circle-slash"
			case .Failed: r.icon, r.color = "error", "var(--vscode-errorForeground)"
			}
			parent := len(nodes)
			append(&nodes, Key_Node{key, -1, len(v.rows)})
			append(&v.rows, r)
			if server.host == nil do continue
			for work, i in editor_lsp.host_get_work(server.host, context.temp_allocator) {
				append(&nodes, Key_Node{fmt.tprintf("%s work %d", key, i), parent, len(v.rows)})
				append(&v.rows, Row{kind = .Work, key = wb.sh_clone(key), label = wb.sh_clone(work_text(work)), icon = "loading", work = i, cancel = work.cancellable})
			}
		}
		for m in s.pool.missing {
			seen := false
			for r in v.rows do if r.kind == .Missing && r.key == m.id do seen = true
			if seen do continue
			program := command_of_missing(s, m.id)
			append(&nodes, Key_Node{fmt.tprintf("missing %s", m.id), -1, len(v.rows)})
			append(&v.rows, Row {
				kind = .Missing, key = wb.sh_clone(m.id), label = wb.sh_clone(m.name), icon = "warning", color = "var(--vscode-list-warningForeground)",
				detail = fmt.aprintf("Not installed: '%s' was not found", program, allocator = heap()),
				tooltip = fmt.aprintf("Install %s so that the command '%s' is on the PATH of your shell.\n%s", m.name, program, m.home_page, allocator = heap()),
				page = wb.sh_clone(m.home_page),
			})
		}
	}
	key_tree_set(v.tree, nodes[:])
	wb.view_set_empty(v.view, len(nodes) == 0)

	// A log is always useful: that of the only or first server, until the user selects one
	if server_by_key(s, v.shown) == nil {
		for r in v.rows do if r.kind == .Server {
			show_log(v, r.key)
			break
		}
	} else if v.client == nil {
		show_log(v, v.shown)
	}
	if key_tree_selected(v.tree) < 0 do for n, i in v.tree.nodes do if v.rows[n.item].kind == .Server && v.rows[n.item].key == v.shown {
		key_tree_reveal(v.tree, i)
		break
	}
}

@(private = "file")
row_actions :: proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Action {
	r := row_of(data, row)
	out := make([dynamic]trees.Row_Action, context.temp_allocator)
	if r == nil do return nil
	switch r.kind {
	case .Server:
		if r.running {
			append(&out, trees.Row_Action{id = "restart", label = "Restart", icon = {codicon = "debug-restart"}})
			append(&out, trees.Row_Action{id = "stop", label = "Stop", icon = {codicon = "debug-stop"}})
		} else {
			append(&out, trees.Row_Action{id = "start", label = "Start", icon = {codicon = "play"}})
		}
	case .Work:
		if r.cancel do append(&out, trees.Row_Action{id = "cancel", label = "Cancel", icon = {codicon = "close"}})
	case .Missing:
		if r.page != "" do append(&out, trees.Row_Action{id = "page", label = "Open Instructions", icon = {codicon = "link-external"}})
		append(&out, trees.Row_Action{id = "find", label = "Look Again", icon = {codicon = "refresh"}})
	}
	return out[:]
}

@(private = "file")
run_action :: proc(v: ^Server_View, r: ^Row, action: string) {
	s := v.s
	if s == nil || s.pool == nil do return
	server := server_by_key(s, r.key) if r.kind != .Missing else nil
	switch action {
	case "restart": if server != nil do editor_lsp.server_pool_restart(s.pool, server)
	case "stop": if server != nil do editor_lsp.server_pool_stop(s.pool, server)
	case "start": if server != nil do editor_lsp.server_pool_start(s.pool, server)
	case "cancel":
		if server == nil || server.host == nil do return
		work := editor_lsp.host_get_work(server.host, context.temp_allocator)
		if r.work < len(work) && work_text(work[r.work]) == r.label do editor_lsp.host_cancel_work(server.host, work[r.work])
	case "page": open_home_page(v.w, r.page)
	case "find": servers_look_again(s)
	}
}

// ---- The log

@(private = "file")
find_client :: proc(v: ^Server_View) -> ^lsp.Client {
	server := server_by_key(v.s, v.shown)
	return server.client if server != nil else nil
}

@(private = "file")
drop_client :: proc(v: ^Server_View) {
	base.dispose(&v.log)
	v.client = nil
}

@(private = "file")
write_entry :: proc(b: ^strings.Builder, e: lsp.Log_Entry) {
	LEVELS := [lsp.Message_Type]string{.Error = "error", .Warning = "warning", .Info = "info", .Log = "log", .Debug = "debug"}
	switch e.kind {
	case .Client, .Log_Message: fmt.sbprintf(b, "[%s] ", LEVELS[e.type])
	case .Error_Output: strings.write_string(b, "[stderr] ")
	case .Trace: strings.write_string(b, "[trace] ")
	}
	strings.write_string(b, strings.trim_right(e.text, "\r\n"))
	strings.write_byte(b, '\n')
}

@(private = "file")
show_log :: proc(v: ^Server_View, key: string) {
	if v.shown != key do wb.sh_assign(&v.shown, key)
	client := find_client(v)
	if client != nil && client == v.client do return
	drop_client(v)
	v.client = client
	strings.builder_reset(&v.pending)
	if client != nil do for entry in client.log do write_entry(&v.pending, entry)
	ec.text_model_set_value(v.model, base.string_to_utf16(strings.to_string(v.pending), context.temp_allocator))
	strings.builder_reset(&v.pending)
	eb.code_editor_reveal_line(v.editor, ec.text_model_get_line_count(v.model), .Immediate)
	if client == nil do return
	v.log = base.subscribe(&client.on_did_log, v, proc(data: rawptr, entry: lsp.Log_Entry) {
		v := cast(^Server_View)data
		write_entry(&v.pending, entry)
		if v.log_timer == 0 do v.log_timer = base.set_timeout(100, v, proc(data: rawptr) {
			v := cast(^Server_View)data
			v.log_timer = 0
			append_log(v)
		})
	})
}

@(private = "file")
append_log :: proc(v: ^Server_View) {
	MAX_LINES :: 20_000
	if strings.builder_len(v.pending) == 0 do return
	defer strings.builder_reset(&v.pending)
	last := ec.text_model_get_line_count(v.model)
	// Follows the end while the end is on the screen
	layout := eb.code_editor_get_layout_info(v.editor)
	follow := eb.code_editor_get_scroll_top(v.editor) + f64(layout.height) >= eb.code_editor_get_scroll_height(v.editor) - 40
	edits := make([dynamic]ec.Identified_Single_Edit_Operation, context.temp_allocator)
	if last > MAX_LINES do append(&edits, ec.Identified_Single_Edit_Operation{operation = {range = {1, 1, last - MAX_LINES * 3 / 4, 1}}})
	column := ec.text_model_get_line_max_column(v.model, last)
	append(&edits, ec.Identified_Single_Edit_Operation{operation = {range = {last, column, last, column}, text = base.string_to_utf16(strings.to_string(v.pending), context.temp_allocator)}})
	_ = ec.text_model_apply_edits(v.model, edits[:], allocator = context.temp_allocator)
	if follow do eb.code_editor_reveal_line(v.editor, ec.text_model_get_line_count(v.model), .Immediate)
}
