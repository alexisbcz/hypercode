// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{variablesView,watchExpressionsView,baseDebugView}.ts
// (MIT).
// The views "Variables" and "Watch": trees of expressions that load their children when a row opens.
package wb_debug

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dap"
import "hc:dom"
import "hc:platform"
import "hc:trees"
import wb "hc:workbench"

@(private)
VARIABLES_VIEW :: "workbench.debug.variablesView"
@(private)
WATCH_VIEW :: "workbench.debug.watchExpressionsView"
@(private = "file")
WATCH_KEY :: "debug.watchexpressions"

// What the views of a window point to. nil while a view does not exist.
@(private)
Views :: struct {
	console:     ^Console_View,
	variables:   ^Values_View,
	watch:       ^Values_View,
	call_stack:  ^Call_Stack_View,
	breakpoints: ^Breakpoints_View,
	loaded:      ^Loaded_View,
}

@(private)
Values_View :: struct {
	d:       ^Debug,
	view:    ^wb.View,
	is_watch: bool,
	host:    ^dom.Element, // retained
	tree:    ^Debug_Tree,
	items:   [dynamic]Handle, // by the item of a node; 0 = the row for a new expression
	timer:   base.Timer,
	visible: bool,
	stale:   bool,
	adding:  bool, // a new watch expression
	focus:   base_ui.Focus_Tracker,
	store:   base.Disposable_Store,
}

@(private)
variables_view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {return create(w, view, false)}

@(private)
watch_view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {return create(w, view, true)}

@(private = "file")
create :: proc(w: ^wb.Workbench, view: ^wb.View, is_watch: bool) -> wb.View_Content {
	d := debug_of(w)
	v := wb.sh_new(Values_View)
	v.d, v.view, v.is_watch, v.stale = d, view, is_watch, true
	v.items.allocator, v.store.items.allocator = heap(), heap()
	if is_watch do d.views.watch = v
	else do d.views.variables = v
	v.host = wb.sh_element(w.doc, "debug-pane")
	dom.append_child(view.body, v.host)
	v.tree = debug_tree_create(w, v.host, {
		label = "Debug Watch Expressions" if is_watch else "Debug Variables",
		data = v,
		fill = fill,
		tooltip = proc(data: rawptr, node: int) -> string {
			e := expression_at((^Values_View)(data), node)
			return expression_tooltip(e) if e != nil else ""
		},
		actions = actions,
		on_action = on_action,
		on_activate = on_activate,
		on_menu = on_menu,
		on_toggle = proc(data: rawptr, node: int, open: bool) {
			v := (^Values_View)(data)
			if !open do return
			if e := expression_at(v, node); e != nil do expression_load(e)
			schedule(v, 0)
		},
	})
	base_ui.focus_tracker_init(&v.focus, v.host)
	base.store_add(&v.store, base.subscribe(&v.focus.on_did_focus, v, proc(data: rawptr, _: struct{}) {
		v := (^Values_View)(data)
		put(v.d, .Watch_Focused if v.is_watch else .Variables_Focused, true)
	}))
	base.store_add(&v.store, base.subscribe(&v.focus.on_did_blur, v, proc(data: rawptr, _: struct{}) {
		v := (^Values_View)(data)
		put(v.d, .Watch_Focused if v.is_watch else .Variables_Focused, false)
	}))
	base.store_add(&v.store, base.subscribe(&d.on_did_change, v, proc(data: rawptr, c: Change) {
		v := (^Values_View)(data)
		if .Focus in c.kinds {
			// Stepping fast must not ask for the values of every stop
			f := focused_frame(v.d)
			schedule(v, 0 if f == nil || v.d.explicit else 50)
		} else if c.kinds & {.Variables, .Watches} != {} do schedule(v, 0)
	}))
	base.store_add(&v.store, base.subscribe(&w.services.configuration.on_did_change_configuration, v, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		v := (^Values_View)(data)
		if wb.sh_affects(e, "debug.showVariableTypes") do debug_tree_refresh(v.tree)
	}))
	if is_watch do wb.sh_listen(&v.store, v.host, .Dblclick, v, proc(data: rawptr, e: ^dom.Event) {
		// On the empty space below the rows
		v := (^Values_View)(data)
		if len(v.d.watches) == 0 do watch_add_prompt(v.d)
	})
	return {data = v, focus = proc(data: rawptr) {debug_tree_focus((^Values_View)(data).tree)}, set_visible = set_visible, destroy = destroy}
}

@(private = "file")
destroy :: proc(data: rawptr) {
	v := (^Values_View)(data)
	if v.is_watch do v.d.views.watch = nil
	else do v.d.views.variables = nil
	put(v.d, .Watch_Focused if v.is_watch else .Variables_Focused, false)
	wb.sh_clear_timer(&v.timer)
	base.store_destroy(&v.store)
	base_ui.focus_tracker_destroy(&v.focus)
	debug_tree_destroy(v.tree)
	delete(v.items)
	wb.sh_release(cast(^^dom.Node)&v.host)
	wb.sh_free_later(v)
}

@(private = "file")
set_visible :: proc(data: rawptr, visible: bool) {
	v := (^Values_View)(data)
	v.visible = visible
	if visible && v.stale do refresh(v)
}

@(private = "file")
schedule :: proc(v: ^Values_View, ms: f64) {
	if !v.visible {
		v.stale = true
		return
	}
	if v.timer != {} do return
	v.timer = base.set_timeout(ms, v, proc(data: rawptr) {
		v := (^Values_View)(data)
		v.timer = {}
		refresh(v)
	})
}

@(private = "file")
expression_at :: proc(v: ^Values_View, node: int) -> ^Expression {
	if node < 0 || node >= len(v.tree.nodes) do return nil
	return get_expression(v.items[v.tree.nodes[node].item])
}

@(private = "file")
refresh :: proc(v: ^Values_View) {
	if v.tree.edit != nil {
		// Not under the hands of the user
		schedule(v, 300)
		return
	}
	v.stale = false
	d := v.d
	nodes := make([dynamic]Tree_Node, context.temp_allocator)
	items := make([dynamic]Handle, context.temp_allocator)
	if v.is_watch {
		for e in d.watches {
			watch_evaluate(d, e)
			at := len(nodes)
			has := expression_has_children(e)
			append(&nodes, Tree_Node{id = e.id, parent = -1, item = len(items), expandable = has})
			append(&items, e.handle)
			if !has || !debug_tree_would_open(v.tree, nodes[at]) do continue
			expression_load(e)
			expression_nodes(v.tree, &nodes, &items, e, at)
		}
		if v.adding {
			append(&nodes, Tree_Node{id = "new", parent = -1, item = len(items)})
			append(&items, 0)
		}
	} else if f := focused_frame(d); f != nil {
		scopes := frame_scopes(f)
		// The old values stay until the new ones are here
		if scopes.load == .Loading && len(v.items) > 0 && get_expression(v.items[0]) != nil do return
		expression_nodes(v.tree, &nodes, &items, scopes, -1)
	}
	clear(&v.items)
	append(&v.items, ..items[:])
	debug_tree_set(v.tree, nodes[:])
	debug_tree_refresh(v.tree)
	wb.view_set_message(v.view, "")
}

@(private = "file")
fill :: proc(data: rawptr, node: int, content: ^dom.Element) {
	v := (^Values_View)(data)
	e := expression_at(v, node)
	if e == nil do return
	if e.kind == .Scope {
		el := wb.sh_append(content, "debug-scope")
		dom.set_text_utf8(el, one_line(e.name, 300))
		return
	}
	expression_fill(content, e)
}

@(private = "file")
ROW_REMOVE := []trees.Row_Action{{id = "remove", label = "Remove Expression", icon = {codicon = "close"}}}
@(private = "file")
ROW_LAZY := []trees.Row_Action{{id = "lazy", label = "Click to expand", icon = {codicon = "eye"}}}
@(private = "file")
ROW_MEMORY := []trees.Row_Action{{id = "memory", label = "View Binary Data", icon = {codicon = "file-binary"}}}

@(private = "file")
actions :: proc(data: rawptr, node: int) -> []trees.Row_Action {
	v := (^Values_View)(data)
	e := expression_at(v, node)
	if e == nil do return nil
	s := get_session(e.session)
	memory := e.memory_reference != "" && s != nil && s.caps.supports_read_memory_request && !s.ended
	out := make([dynamic]trees.Row_Action, context.temp_allocator)
	if e.lazy do append(&out, ..ROW_LAZY)
	if memory do append(&out, ..ROW_MEMORY)
	if e.kind == .Watch do append(&out, ..ROW_REMOVE)
	return out[:]
}

@(private = "file")
on_action :: proc(data: rawptr, node: int, action: string) {
	v := (^Values_View)(data)
	e := expression_at(v, node)
	if e == nil do return
	switch action {
	case "remove": watch_remove(v.d, e)
	case "lazy": expression_evaluate_lazy(e)
	case "memory": memory_open(v.d, e)
	}
}

@(private = "file")
on_activate :: proc(data: rawptr, node: int, event: trees.Activation_Event) {
	v := (^Values_View)(data)
	e := expression_at(v, node)
	if e == nil do return
	#partial switch event.kind {
	case .Double_Click, .Enter:
		if e.kind == .Watch do watch_rename_prompt(v.d, e)
		else do value_edit_prompt(v.d, e)
	case .Click:
		if e.lazy do expression_evaluate_lazy(e)
	}
}

// The expression that a command of a view means: that of the open menu, or the selected one.
@(private)
target_expression :: proc(d: ^Debug) -> ^Expression {
	if e := get_expression(d.target); e != nil do return e
	for v in ([?]^Values_View{d.views.watch, d.views.variables}) do if v != nil {
		focused := d.keys.flags[.Watch_Focused if v.is_watch else .Variables_Focused].? or_else false
		if focused do if e := expression_at(v, debug_tree_focused(v.tree)); e != nil do return e
	}
	return nil
}

@(private = "file")
node_of :: proc(v: ^Values_View, e: ^Expression) -> int {
	if v != nil do for n, i in v.tree.nodes do if v.items[n.item] == e.handle do return i
	return -1
}

// Lets the user write a new value in the row of a variable or watch expression.
@(private)
value_edit_prompt :: proc(d: ^Debug, e: ^Expression) {
	if !expression_can_edit(e) do return
	v := d.views.variables
	node := node_of(v, e)
	if node < 0 {
		v = d.views.watch
		node = node_of(v, e)
	}
	if node < 0 do return
	put(d, .Expression_Selected, true)
	debug_tree_edit(v.tree, node, e.value, "Type new value", to_data(e.handle), proc(data: rawptr, value: string, ok: bool) {
		e := get_expression(to_handle(data))
		if e == nil do return
		put(e.d, .Expression_Selected, false)
		if ok && value != e.value do expression_set(e, value)
	})
}

// ---- Menus

@(private = "file")
on_menu :: proc(data: rawptr, node: int, anchor: base_ui.Context_Menu_Anchor) {
	v := (^Values_View)(data)
	e := expression_at(v, node)
	if e == nil && v.is_watch {
		// Below the rows, or on the message of the empty view: only what is about the whole list
		d := v.d
		d.target = 0
		put(d, .Watch_Item_Type, "")
		for key in ([?]Key{.Can_View_Memory, .Break_On_Change, .Break_On_Access, .Break_On_Read}) do put(d, key, false)
		wb.popup_menu_show(d.w, {menu = platform.MENU_DEBUG_WATCH_CONTEXT, context_keys = v.view.context_keys, anchor = anchor, data = to_data(d.handle), on_hide = proc(data: rawptr) {
			if d := get_debug(to_handle(data)); d != nil && d.views.watch != nil do debug_tree_close_menu(d.views.watch.tree)
		}})
		return
	}
	if e == nil || e.kind == .Problem || e.kind == .Range || (e.kind == .Scope && !v.is_watch) {
		debug_tree_close_menu(v.tree)
		return
	}
	value_menu(v.d, e, platform.MENU_DEBUG_WATCH_CONTEXT if v.is_watch else platform.MENU_DEBUG_VARIABLES_CONTEXT, v.view.context_keys, anchor, v.is_watch)
}

@(private)
Data_Info :: struct {
	id, description: string, // owned
	accesses:        bit_set[dap.Data_Breakpoint_Access_Type],
	can_persist:     bool,
}

@(private)
data_info_clear :: proc(i: ^Data_Info) {
	wb.sh_drop(i.id)
	wb.sh_drop(i.description)
	i^ = {}
}

// Shows the menu of an expression. The adapter tells first whether the program can stop when the value changes.
@(private)
value_menu :: proc(d: ^Debug, e: ^Expression, menu: platform.Menu_Id, keys: ^platform.Context_Key_Service, anchor: base_ui.Context_Menu_Anchor, is_watch := false) {
	d.target = e.handle
	keys_of_expression(d, e)
	data_info_clear(&d.data_info)
	Open :: struct {
		d, e:   Handle,
		menu:   platform.Menu_Id,
		keys:   ^platform.Context_Key_Service,
		anchor: base_ui.Context_Menu_Anchor,
		watch:  bool,
	}
	o := wb.sh_new(Open)
	o^ = {d.handle, e.handle, menu, keys, anchor, is_watch}
	show :: proc(o: ^Open) {
		d := get_debug(o.d)
		if d != nil do wb.popup_menu_show(d.w, {menu = o.menu, context_keys = o.keys, anchor = o.anchor, data = to_data(o.d), on_hide = proc(data: rawptr) {
			// The command of the menu runs after it went away
			base.set_timeout(100, data, proc(data: rawptr) {
				d := get_debug(to_handle(data))
				if d == nil do return
				d.target = 0
				for v in ([?]^Values_View{d.views.watch, d.views.variables}) do if v != nil do debug_tree_close_menu(v.tree)
			})
		}})
		free(o, heap())
	}
	s := get_session(e.session)
	parent := e.parent
	if s == nil || !s.caps.supports_data_breakpoints || (e.kind != .Variable && e.kind != .Watch) || session_state(s) != .Stopped {
		show(o)
		return
	}
	arguments := dap.Data_Breakpoint_Info_Arguments{name = e.name}
	if e.kind == .Variable && parent != nil && parent.reference > 0 do arguments.variables_reference = parent.reference
	else {
		if e.evaluate_name != "" do arguments.name = e.evaluate_name
		if f := focused_frame(d); f != nil do arguments.frame_id = f.id
	}
	ask(s, dap.DATA_BREAKPOINT_INFO, arguments, o, proc(data: rawptr, body: ^dap.Data_Breakpoint_Info_Response_Body, err: base.Error) {
		o := (^Open)(data)
		d := get_debug(o.d)
		if d != nil && err == nil && body.data_id != "" && get_expression(o.e) != nil && d.target == o.e {
			info := &d.data_info
			info.id, info.description, info.can_persist = wb.sh_clone(body.data_id), wb.sh_clone(clipped(body.description, 1000)), body.can_persist.? or_else false
			if len(body.access_types) == 0 do info.accesses = {.Write}
			for a in body.access_types do info.accesses += {a}
			put(d, .Break_On_Change, .Write in info.accesses)
			put(d, .Break_On_Access, .Read_Write in info.accesses)
			put(d, .Break_On_Read, .Read in info.accesses)
		}
		show(o)
	}, {timeout_ms = 1500})
}

@(private)
data_breakpoint_from_menu :: proc(d: ^Debug, access: dap.Data_Breakpoint_Access_Type) {
	if d.data_info.id == "" do return
	breakpoint_add_data(d, {description = d.data_info.description, data_id = d.data_info.id, can_persist = d.data_info.can_persist, access = access})
}

// ---- Watch expressions

@(private)
watches_load :: proc(d: ^Debug) {
	list, ok := platform.storage_service_get_object(d.w.services.storage, WATCH_KEY, .Workspace, context.temp_allocator).(^base.Js_Array)
	if !ok do return
	for item in list.items {
		o := item.(^base.Js_Object) or_continue
		if name := js_text(o, "name"); name != "" do append(&d.watches, expression_create(d, .Watch, name, 0, js_text(o, "id")))
	}
}

@(private = "file")
watches_changed :: proc(d: ^Debug) {
	list := base.js_array_create(context.temp_allocator)
	for e in d.watches {
		o := base.js_object_create(context.temp_allocator)
		base.js_object_set(o, "name", base.js_string(e.name, context.temp_allocator))
		base.js_object_set(o, "id", base.js_string(e.id, context.temp_allocator))
		append(&list.items, o)
	}
	s := d.w.services.storage
	if len(d.watches) > 0 do platform.storage_service_store(s, WATCH_KEY, list, .Workspace, .Machine)
	else do platform.storage_service_remove(s, WATCH_KEY, .Workspace)
	put(d, .Watch_Exist, len(d.watches) > 0)
	changed(d, {.Watches})
}

@(private)
watches_destroy :: proc(d: ^Debug) {
	for e in d.watches do expression_destroy(e)
	delete(d.watches)
	data_info_clear(&d.data_info)
}

// Asks for the value, unless it is that of this stop already.
@(private)
watch_evaluate :: proc(d: ^Debug, e: ^Expression) {
	s, f := focused_session(d), focused_frame(d)
	if e.stamp_frame == d.frame && e.stamp_epoch == d.epoch && e.session == d.session do return
	e.stamp_frame, e.stamp_epoch = d.frame, d.epoch
	expression_evaluate(e, s, f, "watch")
	if s == nil do e.session = 0
}

@(private)
watch_add :: proc(d: ^Debug, name: string) {
	text := strings.trim_space(name)
	if text == "" do return
	append(&d.watches, expression_create(d, .Watch, text))
	watches_changed(d)
}

@(private)
watch_remove :: proc(d: ^Debug, e: ^Expression) {
	for other, i in d.watches do if other == e {
		ordered_remove(&d.watches, i)
		expression_destroy(e)
		watches_changed(d)
		return
	}
}

@(private)
watch_remove_all :: proc(d: ^Debug) {
	for e in d.watches do expression_destroy(e)
	clear(&d.watches)
	watches_changed(d)
}

// A new row with an input.
@(private)
watch_add_prompt :: proc(d: ^Debug) {
	wb.views_open_view(d.w, WATCH_VIEW, true)
	v := d.views.watch
	if v == nil || v.tree.edit != nil do return
	v.adding = true
	refresh(v)
	put(d, .Expression_Selected, true)
	debug_tree_edit(v.tree, len(v.tree.nodes) - 1, "", "Type watch expression", to_data(d.handle), proc(data: rawptr, value: string, ok: bool) {
		d := get_debug(to_handle(data))
		if d == nil do return
		put(d, .Expression_Selected, false)
		if d.views.watch != nil {
			d.views.watch.adding = false
			schedule(d.views.watch, 0)
		}
		if ok do watch_add(d, value)
	})
}

@(private)
watch_rename_prompt :: proc(d: ^Debug, e: ^Expression) {
	v := d.views.watch
	node := node_of(v, e)
	if node < 0 do return
	put(d, .Expression_Selected, true)
	debug_tree_edit(v.tree, node, e.name, "Type watch expression", to_data(e.handle), proc(data: rawptr, value: string, ok: bool) {
		e := get_expression(to_handle(data))
		if e == nil do return
		put(e.d, .Expression_Selected, false)
		if !ok || value == e.name do return
		if strings.trim_space(value) == "" {
			watch_remove(e.d, e)
			return
		}
		expression_rename(e, strings.trim_space(value))
		watches_changed(e.d)
	})
}

@(private)
values_collapse :: proc(v: ^Values_View) {
	debug_tree_set_all_open(v.tree, false)
}

// The name that stands for the value in other places.
@(private)
evaluate_name :: proc(e: ^Expression) -> string {return e.name if e.kind == .Watch else e.evaluate_name}

// Copies a value as the adapter writes it for the clipboard, which may be longer than what the row shows.
@(private)
value_copy :: proc(d: ^Debug, e: ^Expression) {
	s := get_session(e.session)
	name := evaluate_name(e)
	f := focused_frame(d)
	if s == nil || f == nil || name == "" || f.thread.session != s {
		copy_text(d.w, e.value)
		return
	}
	Copy :: struct {
		d:    Handle,
		text: string,
	}
	c := wb.sh_new(Copy)
	c^ = {d.handle, wb.sh_clone(e.value)}
	ask(s, dap.EVALUATE, dap.Evaluate_Arguments{expression = name, frame_id = f.id, context_ = "clipboard" if s.caps.supports_clipboard_context else "variables"}, c, proc(data: rawptr, body: ^dap.Evaluate_Response_Body, err: base.Error) {
		c := (^Copy)(data)^
		free(data, heap())
		if d := get_debug(c.d); d != nil do copy_text(d.w, body.result if err == nil else c.text)
		wb.sh_drop(c.text)
	}, {timeout_ms = 10_000})
}

@(private)
watches_copy_all :: proc(d: ^Debug) {
	b := strings.builder_make(context.temp_allocator)
	for e in d.watches do fmt.sbprintf(&b, "%s: %s\n", e.name, e.value)
	copy_text(d.w, strings.trim_suffix(strings.to_string(b), "\n"))
}
