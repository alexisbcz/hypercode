// The Outline view: the symbols of the active editor. It follows the cursor, sorts, filters and shows problems.
// Behaviour follows vscode/src/vs/workbench/contrib/outline/browser/{outlinePane,outlineActions,outline.contribution}.ts and
// contrib/codeEditor/browser/outline/{documentSymbolsOutline,documentSymbolsTree}.ts (MIT).
package wb_language

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import contrib "hc:editor_contrib"
import "hc:platform"
import "hc:platform_ui"
import "hc:trees"
import wb "hc:workbench"

@(private = "file")
OUTLINE_VIEW :: "outline"
@(private = "file")
OUTLINE_STATE :: "outline.state"

@(private = "file")
Sort_Order :: enum u8 {
	Position,
	Name,
	Kind,
}

@(private = "file")
Item :: struct {
	id:       string, // of the element in the model; owned
	label:    string, // owned
	detail:   string, // owned
	kind:     ec.Symbol_Kind,
	range:    ec.Range, // the whole symbol
	target:   ec.Range, // its name
	marker:   Maybe(contrib.Outline_Element_Marker),
	deprecated: bool,
}

@(private = "file")
Outline :: struct {
	w:             ^wb.Workbench,
	view:          ^wb.View,
	root:          ^dom.Element,
	header:        ^dom.Element,
	message:       ^dom.Element,
	body:          ^dom.Element,
	input:         ^base_ui.Input_Box,
	tree:          ^Key_Tree,
	items:         [dynamic]Item,

	model:         ^contrib.Outline_Model, // a reference; what shows
	editor:        ^eb.Code_Editor, // of the listeners; only compared after it could have ended
	text:          ^ec.Text_Model,
	watch:         base.Disposable_Store, // of the editor and its text
	request:       ^base.Cancellation_Token_Source,
	generation:    int,

	follow_cursor: bool,
	sort:          Sort_Order,
	filtering:     bool, // the input shows
	busy:          bool, // the progress bar runs
	timer:         base.Timer, // for new symbols
	cursor_timer:  base.Timer,
	marker_timer:  base.Timer,
	editor_timer:  base.Timer,
	filter_timer:  base.Timer,
	store:         base.Disposable_Store,
}

@(private = "file")
CSS :: `
.outline-view { display: flex; flex-direction: column; width: 100%; height: 100%; overflow: hidden; }
.outline-view > .outline-filter { flex: none; padding: 4px 12px; }
.outline-view > .outline-message { flex: none; padding: 10px 22px 0 22px; opacity: 0.5; }
.outline-view > .outline-list { flex: 1; min-height: 0; overflow: hidden; }
`

@(init, private = "file")
register_css :: proc "contextless" () {base_ui.register_widget_css("~outline-view", CSS)}

@(private = "file")
Kind_Setting :: struct {
	kind:        ec.Symbol_Kind,
	key:         string,
	description: string,
}

@(private = "file", rodata)
KIND_SETTINGS := [?]Kind_Setting {
	{.File, "outline.showFiles", "When enabled, Outline shows file symbols."},
	{.Module, "outline.showModules", "When enabled, Outline shows module symbols."},
	{.Namespace, "outline.showNamespaces", "When enabled, Outline shows namespace symbols."},
	{.Package, "outline.showPackages", "When enabled, Outline shows package symbols."},
	{.Class, "outline.showClasses", "When enabled, Outline shows class symbols."},
	{.Method, "outline.showMethods", "When enabled, Outline shows method symbols."},
	{.Property, "outline.showProperties", "When enabled, Outline shows property symbols."},
	{.Field, "outline.showFields", "When enabled, Outline shows field symbols."},
	{.Constructor, "outline.showConstructors", "When enabled, Outline shows constructor symbols."},
	{.Enum, "outline.showEnums", "When enabled, Outline shows enum symbols."},
	{.Interface, "outline.showInterfaces", "When enabled, Outline shows interface symbols."},
	{.Function, "outline.showFunctions", "When enabled, Outline shows function symbols."},
	{.Variable, "outline.showVariables", "When enabled, Outline shows variable symbols."},
	{.Constant, "outline.showConstants", "When enabled, Outline shows constant symbols."},
	{.String, "outline.showStrings", "When enabled, Outline shows string symbols."},
	{.Number, "outline.showNumbers", "When enabled, Outline shows number symbols."},
	{.Boolean, "outline.showBooleans", "When enabled, Outline shows boolean symbols."},
	{.Array, "outline.showArrays", "When enabled, Outline shows array symbols."},
	{.Object, "outline.showObjects", "When enabled, Outline shows object symbols."},
	{.Key, "outline.showKeys", "When enabled, Outline shows key symbols."},
	{.Null, "outline.showNull", "When enabled, Outline shows null symbols."},
	{.Enum_Member, "outline.showEnumMembers", "When enabled, Outline shows enum member symbols."},
	{.Struct, "outline.showStructs", "When enabled, Outline shows struct symbols."},
	{.Event, "outline.showEvents", "When enabled, Outline shows event symbols."},
	{.Operator, "outline.showOperators", "When enabled, Outline shows operator symbols."},
	{.Type_Parameter, "outline.showTypeParameters", "When enabled, Outline shows type parameter symbols."},
}

@(private = "file")
STATES := [?]base.Js_Value{"alwaysCollapse", "alwaysExpand"}
@(private = "file")
STATE_TEXTS := [?]string{"Collapse all items.", "Expand all items."}

@(private)
register_outline :: proc() {
	settings := make([dynamic]wb.Setting, context.temp_allocator)
	append(&settings,
		wb.setting_bool("outline.icons", "Render Outline elements with icons.", true),
		wb.setting_enum("outline.collapseItems", "Controls whether Outline items are collapsed or expanded.", "alwaysExpand", STATES[:], STATE_TEXTS[:], .Language_Overridable),
		wb.setting_bool("outline.problems.enabled", "Show errors and warnings on Outline elements.", true),
		wb.setting_bool("outline.problems.colors", "Use colors for errors and warnings on Outline elements.", true),
		wb.setting_bool("outline.problems.badges", "Use badges for errors and warnings on Outline elements.", true),
	)
	for s in KIND_SETTINGS do append(&settings, wb.setting_bool(s.key, s.description, true, .Language_Overridable))
	wb.register_settings("outline", "Outline", 117, settings[:])

	wb.register_view({
		id = OUTLINE_VIEW, container_id = "workbench.view.explorer", name = "Outline", icon = {id = "symbol-class"}, order = 2, weight = 30, collapsed = true,
		create = view_create,
	})

	only := platform.context_key_expr_equals("view", OUTLINE_VIEW)
	title := platform.MENU_VIEW_TITLE
	command("outline.collapse", "Collapse All", "Outline", outline_command(proc(o: ^Outline) {key_tree_set_all_open(o.tree, false)}), {
		hidden = true, icon = "collapse-all", menus = {{id = title, group = "navigation", when_ = only, order = 2}},
	})
	command("outline.expand", "Expand All", "Outline", outline_command(proc(o: ^Outline) {key_tree_set_all_open(o.tree, true)}), {
		hidden = true, menus = {{id = title, group = "3_tree", when_ = only, order = 1}},
	})
	command("outline.filterOnType", "Filter", "Outline", outline_command(proc(o: ^Outline) {
		o.filtering = !o.filtering
		if !o.filtering do base_ui.input_box_set_value(o.input, "")
		wb.sh_show(o.header, o.filtering)
		apply_context_keys(o)
		if o.filtering do base_ui.input_box_focus(o.input)
	}), {hidden = true, icon = "filter", toggled = platform.context_key_expr_has("outline.filtering"), menus = {{id = title, group = "navigation", when_ = only, order = 1}}})
	command("outline.followCursor", "Follow Cursor", "Outline", outline_command(proc(o: ^Outline) {
		o.follow_cursor = !o.follow_cursor
		state_changed(o)
		if o.follow_cursor do follow(o)
	}), {hidden = true, toggled = platform.context_key_expr_has("outline.followsCursor"), menus = {{id = title, group = "1_config", when_ = only, order = 1}}})
	command("outline.sortByPosition", "Sort By: Position", "Outline", outline_command(proc(o: ^Outline) {set_sort(o, .Position)}), {
		hidden = true, toggled = platform.context_key_expr_equals("outline.sortMode", "position"), menus = {{id = title, group = "2_sort", when_ = only, order = 1}},
	})
	command("outline.sortByName", "Sort By: Name", "Outline", outline_command(proc(o: ^Outline) {set_sort(o, .Name)}), {
		hidden = true, toggled = platform.context_key_expr_equals("outline.sortMode", "name"), menus = {{id = title, group = "2_sort", when_ = only, order = 2}},
	})
	command("outline.sortByKind", "Sort By: Category", "Outline", outline_command(proc(o: ^Outline) {set_sort(o, .Kind)}), {
		hidden = true, toggled = platform.context_key_expr_equals("outline.sortMode", "kind"), menus = {{id = title, group = "2_sort", when_ = only, order = 3}},
	})
}

@(private = "file")
outline_command :: proc($call: proc(o: ^Outline)) -> Run {
	return proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		view := wb.views_get_view(w, OUTLINE_VIEW)
		if view != nil && view.content.data != nil do call(cast(^Outline)view.content.data)
		return nil
	}
}

// ---- State

@(private = "file")
SORT_NAMES := [Sort_Order]string{.Position = "position", .Name = "name", .Kind = "kind"}

@(private = "file")
apply_context_keys :: proc(o: ^Outline) {
	keys := o.view.context_keys
	set_key(keys, "outline.followsCursor", o.follow_cursor)
	set_key(keys, "outline.filtering", o.filtering)
	set_key(keys, "outline.sortMode", SORT_NAMES[o.sort])
}

@(private = "file")
state_changed :: proc(o: ^Outline) {
	apply_context_keys(o)
	a := context.temp_allocator
	object := base.js_object_create(a)
	base.js_object_set(object, "followCursor", o.follow_cursor)
	base.js_object_set(object, "sortBy", base.js_string(SORT_NAMES[o.sort], a))
	platform.storage_service_store(o.w.services.storage, OUTLINE_STATE, object, .Workspace, .Machine)
}

@(private = "file")
set_sort :: proc(o: ^Outline, sort: Sort_Order) {
	if o.sort == sort do return
	o.sort = sort
	state_changed(o)
	update_rows(o)
}

// ---- The view

@(private = "file")
view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	context.allocator = heap()
	o := new(Outline)
	o.w, o.view = w, view
	o.items.allocator, o.store.items.allocator, o.watch.items.allocator = heap(), heap(), heap()
	if object, ok := platform.storage_service_get_object(w.services.storage, OUTLINE_STATE, .Workspace, context.temp_allocator).(^base.Js_Object); ok {
		o.follow_cursor = wb.sh_json_bool(object, "followCursor")
		for name, sort in SORT_NAMES do if name == wb.sh_text(base.js_object_get(object, "sortBy")) do o.sort = sort
	}
	o.root = dom.node_retain(wb.sh_append(view.body, "outline-view"))
	o.header = wb.sh_append(o.root, "outline-filter")
	o.message = wb.sh_append(o.root, "outline-message")
	o.body = wb.sh_append(o.root, "outline-list")
	wb.sh_show(o.header, false)
	o.input = base_ui.input_box_create(o.header, platform_ui.context_view_provider(w.services), {placeholder = "Filter", aria_label = "Filter symbols", input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES})
	base.store_add(&o.store, base.subscribe(&o.input.on_did_change, o, proc(data: rawptr, _: string) {
		o := cast(^Outline)data
		if o.filter_timer == 0 do o.filter_timer = base.set_timeout(100, o, proc(data: rawptr) {
			o := cast(^Outline)data
			o.filter_timer = 0
			update_rows(o)
		})
	}))
	wb.sh_listen(&o.store, o.header, .Key_Down, o, proc(data: rawptr, e: ^dom.Event) {
		o := cast(^Outline)data
		if e.key == "ArrowDown" || e.key == "Enter" {
			key_tree_focus(o.tree)
			dom.prevent_default(e)
		}
	})

	hooks := trees.Row_Hooks {
		data = o,
		label = proc(data: rawptr, row: ^trees.Visible_Row) -> (string, bool) {
			item := row_item(data, row)
			return item.label if item != nil else "", item != nil
		},
		detail = proc(data: rawptr, row: ^trees.Visible_Row) -> string {
			item := row_item(data, row)
			return item.detail if item != nil else ""
		},
		icon = proc(data: rawptr, row: ^trees.Visible_Row) -> (trees.Remapped_Icon, bool) {
			o := cast(^Outline)data
			item := row_item(data, row)
			if item == nil || !wb.sh_bool(o.w, "outline.icons", true) do return {}, true
			icon := ec.symbol_kind_to_icon(item.kind)
			return {codicon = icon.id, color = fmt.tprintf("var(--vscode-symbolIcon-%sForeground)", symbol_color(item.kind))}, true
		},
		decoration = row_decoration,
		attributes = proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Attribute {
			item := row_item(data, row)
			if item == nil || !item.deprecated do return nil
			out := make([]trees.Row_Attribute, 1, context.temp_allocator)
			out[0] = {"data-deprecated", "true"}
			return out
		},
		highlights = proc(data: rawptr, row: ^trees.Visible_Row, label: string) -> [][2]int {
			o := cast(^Outline)data
			words := strings.to_lower(strings.trim_space(base_ui.input_box_value(o.input)), context.temp_allocator)
			at := index_ignoring_case(label, words)
			if at < 0 do return nil
			out := make([][2]int, 1, context.temp_allocator)
			out[0] = {at, at + len(words)}
			return out
		},
		on_activate = proc(data: rawptr, row: ^trees.Visible_Row, event: trees.Activation_Event) {
			o := cast(^Outline)data
			item := row_item(data, row)
			if item == nil || o.text == nil do return
			open_at(o.w, o.text.uri, item.target, {preserve_focus = event.kind == .Click, pinned = event.kind != .Click, to_side = event.alt_key || event.meta_key || event.kind == .Middle_Click})
		},
	}
	o.tree = key_tree_create(w, o.body, {data = o, label = "Outline", hooks = hooks})

	base.store_add(&o.store, base.subscribe(&w.editors.on_did_active_editor_change, o, proc(data: rawptr, _: struct{}) {schedule_editor(cast(^Outline)data)}))
	base.store_add(&o.store, base.subscribe(&w.editor_services.language_features.document_symbol_provider.on_did_change, o, proc(data: rawptr, _: int) {schedule_symbols(cast(^Outline)data)}))
	base.store_add(&o.store, platform.marker_service_on_marker_changed(w.services.markers, o, proc(data: rawptr, _: []base.Uri) {
		o := cast(^Outline)data
		if o.marker_timer == 0 && o.model != nil do o.marker_timer = base.set_timeout(300, o, proc(data: rawptr) {
			o := cast(^Outline)data
			o.marker_timer = 0
			if o.model == nil do return
			update_markers(o)
			update_rows(o)
		})
	}))
	base.store_add(&o.store, base.subscribe(&w.services.configuration.on_did_change_configuration, o, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if wb.sh_affects(e, "outline") do update_rows(cast(^Outline)data)
	}))
	apply_context_keys(o)
	show_message(o, "The active editor cannot provide outline information.")
	return {
		data = o,
		focus = proc(data: rawptr) {key_tree_focus((cast(^Outline)data).tree)},
		set_visible = proc(data: rawptr, visible: bool) {
			o := cast(^Outline)data
			if visible do schedule_editor(o)
			else do leave_editor(o)
		},
		destroy = view_destroy,
	}
}

@(private = "file")
view_destroy :: proc(data: rawptr) {
	o := cast(^Outline)data
	context.allocator = heap()
	leave_editor(o)
	wb.sh_clear_timer(&o.editor_timer)
	wb.sh_clear_timer(&o.filter_timer)
	base.store_destroy(&o.watch)
	base.store_destroy(&o.store)
	base_ui.input_box_destroy(o.input)
	key_tree_destroy(o.tree)
	clear_items(o)
	delete(o.items)
	wb.sh_release(&o.root)
	wb.sh_free_later(o)
}

@(private = "file")
row_item :: proc(data: rawptr, row: ^trees.Visible_Row) -> ^Item {
	o := cast(^Outline)data
	if o.tree == nil do return nil
	node, ok := key_tree_row(o.tree, row.path)
	if !ok do return nil
	at := o.tree.nodes[node].item
	return &o.items[at] if at < len(o.items) else nil
}

// The names of the colors in symbolIcons.ts.
@(private = "file")
symbol_color :: proc(kind: ec.Symbol_Kind) -> string {
	#partial switch kind {
	case .Enum_Member: return "enumeratorMember"
	case .Enum: return "enumerator"
	case .Type_Parameter: return "typeParameter"
	}
	name := fmt.tprint(kind)
	return strings.to_lower(name, context.temp_allocator)
}

@(private = "file")
row_decoration :: proc(data: rawptr, row: ^trees.Visible_Row) -> (trees.Row_Decoration, bool) {
	o := cast(^Outline)data
	item := row_item(data, row)
	if item == nil || !wb.sh_bool(o.w, "outline.problems.enabled", true) || !wb.sh_bool(o.w, "problems.visibility", true) do return {}, false
	marker, ok := item.marker.?
	if !ok do return {}, false
	color := ""
	if wb.sh_bool(o.w, "outline.problems.colors", true) do color = "var(--vscode-list-errorForeground)" if marker.top_sev == .Error else "var(--vscode-list-warningForeground)"
	badges := wb.sh_bool(o.w, "outline.problems.badges", true)
	if !badges && color == "" do return {}, false
	parts := make([]trees.Row_Decoration_Part, 1, context.temp_allocator)
	d := trees.Row_Decoration{title = count_text(marker.count, "problem in this element", "problems in this element")}
	if marker.count > 0 && badges {
		parts[0] = {"9+" if marker.count > 9 else fmt.tprint(marker.count), color}
	} else {
		parts[0] = {"•", color}
		d.title = "Contains elements with problems"
	}
	d.text, d.parts = parts[0].text, parts
	return d, true
}

@(private = "file")
show_message :: proc(o: ^Outline, message: string) {
	dom.set_text_utf8(o.message, message)
	wb.sh_show(o.message, message != "")
	wb.sh_show(o.body, message == "")
}

@(private = "file")
set_busy :: proc(o: ^Outline, busy: bool) {
	if o.busy == busy do return
	o.busy = busy
	if busy do wb.view_progress_begin(o.view)
	else do wb.view_progress_end(o.view)
}

// ---- Editor and symbols

@(private = "file")
cancel_request :: proc(o: ^Outline) {
	o.generation += 1
	if o.request != nil do base.cancellation_token_source_destroy(o.request, true)
	o.request = nil
	set_busy(o, false)
}

@(private = "file")
leave_editor :: proc(o: ^Outline) {
	cancel_request(o)
	wb.sh_clear_timer(&o.timer)
	wb.sh_clear_timer(&o.cursor_timer)
	wb.sh_clear_timer(&o.marker_timer)
	base.store_clear(&o.watch)
	o.editor, o.text = nil, nil
	if o.model != nil do contrib.outline_model_release(o.model)
	o.model = nil
}

// Switching editors fires more than once.
@(private = "file")
schedule_editor :: proc(o: ^Outline) {
	if !o.view.visible || o.editor_timer != 0 do return
	o.editor_timer = base.set_timeout(0, o, proc(data: rawptr) {
		o := cast(^Outline)data
		o.editor_timer = 0
		if o.view.visible do enter_editor(o)
	})
}

@(private = "file")
enter_editor :: proc(o: ^Outline) {
	editor: ^eb.Code_Editor
	if o.w.editors.active_code_editor != nil do editor = o.w.editors.active_code_editor(o.w.editors.data)
	model := code_editor_model(editor)
	if editor == o.editor && model == o.text && model != nil do return
	leave_editor(o)
	if model == nil {
		clear_items(o)
		key_tree_set(o.tree, nil)
		show_message(o, "The active editor cannot provide outline information.")
		return
	}
	o.editor, o.text = editor, model
	base.store_add(&o.watch, base.subscribe(&editor.on_did_change_model, o, proc(data: rawptr, _: ec.Model_Changed_Event) {
		o := cast(^Outline)data
		leave_editor(o)
		schedule_editor(o)
	}))
	base.store_add(&o.watch, base.subscribe(&editor.on_did_dispose, o, proc(data: rawptr, _: struct{}) {
		o := cast(^Outline)data
		leave_editor(o)
		schedule_editor(o)
	}))
	base.store_add(&o.watch, base.subscribe(&editor.on_did_change_model_content, o, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {schedule_symbols(cast(^Outline)data)}))
	base.store_add(&o.watch, base.subscribe(&editor.on_did_change_model_language, o, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {schedule_symbols(cast(^Outline)data)}))
	base.store_add(&o.watch, base.subscribe(&editor.on_did_change_cursor_position, o, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		o := cast(^Outline)data
		if o.follow_cursor && o.cursor_timer == 0 do o.cursor_timer = base.set_timeout(150, o, proc(data: rawptr) {
			o := cast(^Outline)data
			o.cursor_timer = 0
			follow(o)
		})
	}))
	ask(o)
}

@(private = "file")
schedule_symbols :: proc(o: ^Outline) {
	if o.text == nil do return
	wb.sh_clear_timer(&o.timer)
	delay := contrib.outline_model_service_get_debounce_value(contrib.outline_model_service_get(o.w.services), o.text)
	o.timer = base.set_timeout(f64(delay), o, proc(data: rawptr) {
		o := cast(^Outline)data
		o.timer = 0
		if o.text != nil do ask(o)
	})
}

@(private = "file")
ask :: proc(o: ^Outline) {
	cancel_request(o)
	registry := &o.w.editor_services.language_features.document_symbol_provider
	if !ec.language_feature_registry_has(registry, o.text) {
		if o.model != nil do contrib.outline_model_release(o.model)
		o.model = nil
		update_rows(o)
		return
	}
	if o.model == nil {
		show_message(o, fmt.tprintf("Loading document symbols for '%s'...", base_name(o.text.uri)))
		set_busy(o, true)
	}
	Answer :: struct {
		window, generation: int,
	}
	answer := wb.sh_new(Answer)
	answer^ = {o.w.id, o.generation}
	o.request = base.cancellation_token_source_create()
	p := contrib.outline_model_service_get_or_create(contrib.outline_model_service_get(o.w.services), o.text, base.cancellation_token_source_token(o.request))
	defer base.promise_release(p)
	_ = base.promise_then(p, answer, proc(data: rawptr, model: ^contrib.Outline_Model, err: base.Error) {
		answer := cast(^Answer)data
		defer free(answer, heap())
		w := wb.application_get_window(answer.window)
		if w == nil || w.closing do return
		view := wb.views_get_view(w, OUTLINE_VIEW)
		if view == nil || view.content.data == nil do return
		o := cast(^Outline)view.content.data
		if o.generation != answer.generation do return
		set_busy(o, false)
		if err != nil || model == nil {
			if o.model == nil do show_message(o, fmt.tprintf("No symbols found in document '%s'", base_name(o.text.uri)))
			return
		}
		old := o.model
		o.model = contrib.outline_model_retain(model)
		if old != nil do contrib.outline_model_release(old)
		update_markers(o)
		update_rows(o)
		if o.follow_cursor do follow(o)
	}, proc(data: rawptr) {free(data, heap())})
}

@(private = "file")
update_markers :: proc(o: ^Outline) {
	markers := make([dynamic]contrib.Outline_Marker, context.temp_allocator)
	if wb.sh_bool(o.w, "outline.problems.enabled", true) {
		for m in platform.marker_service_read(o.w.services.markers, {resource = o.model.uri, severities = int(platform.Marker_Severity.Error) | int(platform.Marker_Severity.Warning)}, context.temp_allocator) {
			append(&markers, contrib.Outline_Marker{{m.start_line_number, m.start_column, m.end_line_number, m.end_column}, m.severity})
		}
	}
	contrib.outline_model_update_marker(o.model, markers[:])
}

// ---- Rows

@(private = "file")
clear_items :: proc(o: ^Outline) {
	for item in o.items {
		wb.sh_drop(item.id)
		wb.sh_drop(item.label)
		wb.sh_drop(item.detail)
	}
	clear(&o.items)
}

@(private = "file")
Rows :: struct {
	o:       ^Outline,
	nodes:   [dynamic]Key_Node,
	hidden:  bit_set[ec.Symbol_Kind],
	filter:  string, // lowercase
}

@(private = "file")
update_rows :: proc(o: ^Outline) {
	clear_items(o)
	rows := Rows{o = o, filter = strings.to_lower(strings.trim_space(base_ui.input_box_value(o.input)), context.temp_allocator)}
	rows.nodes.allocator = context.temp_allocator
	collapse := false
	if o.text != nil {
		overrides := platform.Configuration_Overrides{resource = o.text.uri, override_identifier = ec.text_model_get_language_id(o.text)}
		configuration := o.w.services.configuration
		for s in KIND_SETTINGS do if !(platform.configuration_service_get_value(configuration, s.key, overrides).(bool) or_else true) do rows.hidden += {s.kind}
		collapse = wb.sh_text(platform.configuration_service_get_value(configuration, "outline.collapseItems", overrides)) == "alwaysCollapse"
	}
	if o.model != nil {
		cursor: base.Js_Map_Cursor
		for _, child in base.js_map_next(&o.model.children, &cursor) {
			// More than one provider: their groups follow each other
			if child.kind == .Group do add_children(&rows, child, -1)
		}
		add_elements(&rows, &o.model.tree, -1)
	}
	key_tree_set(o.tree, rows.nodes[:], collapse && rows.filter == "")
	if o.text == nil do return
	if len(rows.nodes) > 0 do show_message(o, "")
	else if !o.busy do show_message(o, "No results found." if rows.filter != "" else fmt.tprintf("No symbols found in document '%s'", base_name(o.text.uri)))
}

@(private = "file")
add_children :: proc(rows: ^Rows, parent: ^contrib.Outline_Tree_Element, at: int) {add_elements(rows, parent, at)}

@(private = "file")
add_elements :: proc(rows: ^Rows, parent: ^contrib.Outline_Tree_Element, at: int) -> (added: bool) {
	elements := make([dynamic]^contrib.Outline_Element, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for _, child in base.js_map_next(&parent.children, &cursor) {
		if child.kind == .Element do append(&elements, cast(^contrib.Outline_Element)child)
	}
	o := rows.o
	switch o.sort {
	case .Position: slice.stable_sort_by(elements[:], by_position)
	case .Name: slice.stable_sort_by(elements[:], proc(a, b: ^contrib.Outline_Element) -> bool {
		if order := base.compare_ignore_case(a.symbol.name, b.symbol.name); order != 0 do return order < 0
		return by_position(a, b)
	})
	case .Kind: slice.stable_sort_by(elements[:], proc(a, b: ^contrib.Outline_Element) -> bool {
		if a.symbol.kind != b.symbol.kind do return a.symbol.kind < b.symbol.kind
		return by_position(a, b)
	})
	}
	for e in elements {
		s := e.symbol
		if s.kind in rows.hidden do continue
		node, item := len(rows.nodes), len(o.items)
		append(&rows.nodes, Key_Node{e.id, at, item})
		append(&o.items, Item {
			id = wb.sh_clone(e.id), label = strings.concatenate({one_line(s.name)}, heap()), detail = strings.concatenate({one_line(s.detail)}, heap()), kind = s.kind,
			range = s.range, target = s.selection_range, marker = e.marker, deprecated = .Deprecated in s.tags,
		})
		inside := add_elements(rows, &e.tree, node)
		if !inside && rows.filter != "" && !contains_ignoring_case(s.name, rows.filter) {
			// Without a match in it: nothing was added after it
			pop(&rows.nodes)
			last := pop(&o.items)
			wb.sh_drop(last.id)
			wb.sh_drop(last.label)
			wb.sh_drop(last.detail)
			continue
		}
		added = true
	}
	return
}

@(private = "file")
one_line :: proc(text: string) -> string {
	if !strings.contains_any(text, "\r\n") do return text
	out, _ := strings.replace_all(text, "\n", " ", context.temp_allocator)
	out, _ = strings.replace_all(out, "\r", "", context.temp_allocator)
	return out
}

@(private = "file")
by_position :: proc(a, b: ^contrib.Outline_Element) -> bool {
	if order := ec.range_compare_ranges_using_starts(a.symbol.range, b.symbol.range); order != 0 do return order < 0
	return a.symbol.kind < b.symbol.kind
}

// Selects the symbol around the cursor.
@(private = "file")
follow :: proc(o: ^Outline) {
	if o.model == nil || o.editor == nil || !o.view.visible do return
	position, ok := eb.code_editor_get_position(o.editor).?
	if !ok do return
	element := contrib.outline_model_get_item_enclosing_position(o.model, position)
	// Kinds that are hidden: the closest parent that shows
	for at: ^contrib.Outline_Tree_Element = &element.tree if element != nil else nil; at != nil; at = at.parent {
		for n, i in o.tree.nodes do if n.id == at.id {
			key_tree_reveal(o.tree, i, true)
			return
		}
	}
	key_tree_reveal(o.tree, -1)
}
