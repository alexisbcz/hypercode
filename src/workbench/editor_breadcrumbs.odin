// The line below the tabs: the folders and the file of the active editor, then the symbols around the cursor. Each opens a list of
// what is beside it. Behaviour follows vscode/src/vs/workbench/browser/parts/editor/breadcrumbsControl.ts (MIT).
package workbench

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

@(private = "file")
Crumb_Kind :: enum u8 {
	Folder,
	File,
	Symbol,
}

@(private = "file")
Crumb :: struct {
	kind:  Crumb_Kind,
	owner: ^Editor_Breadcrumbs,
	name:  string, // owned
	uri:   base.Uri, // owned; not for symbols
	id:    string, // owned; of a symbol
	icon:  base.Theme_Icon, // of a symbol
	view:  File_Icon_View,
	icons: int, // Editor_Breadcrumbs.icons when it was made
}

@(private)
Editor_Breadcrumbs :: struct {
	group:      ^Editor_Group,
	element:    ^dom.Element, // .breadcrumbs-below-tabs
	widget:     ^base_ui.Breadcrumbs_Widget,
	visible:    bool,
	width:      f64,
	editor:     ^eb.Code_Editor, // whose symbols show
	outline:    ^contrib.Outline_Model, // a reference
	token:      ^base.Cancellation_Token_Source,
	timer:      base.Timer,
	listeners:  base.Disposable_Store, // of `editor`
	store:      base.Disposable_Store,
	model_path: string, // owned; what the items show, to do nothing when it is the same
	destroyed:  bool,
	icons:      int, // counts changes of the icon theme
}

@(private = "file")
HEIGHT :: 22.0

@(private)
editor_breadcrumbs_create :: proc(g: ^Editor_Group) -> ^Editor_Breadcrumbs {
	b := sh_new(Editor_Breadcrumbs)
	b.group = g
	b.listeners.items.allocator, b.store.items.allocator = sh_heap(), sh_heap()
	b.element = sh_append(g.element, "breadcrumbs-below-tabs")
	b.widget = base_ui.breadcrumbs_widget_create(sh_append(b.element, "breadcrumbs-control"), 3, .Auto, platform.register_icon("breadcrumb-separator", base.CODICON_CHEVRON_RIGHT, "Icon for the separator in the breadcrumbs."), platform_ui.DEFAULT_BREADCRUMBS_WIDGET_STYLES)
	base.store_add(&b.store, base.subscribe(&b.widget.on_did_select_item, b, proc(data: rawptr, e: base_ui.Breadcrumbs_Item_Event) {
		b := cast(^Editor_Breadcrumbs)data
		item, ok := e.item.?
		if !ok do return
		show_picker(cast(^Crumb)item.data, e.node)
		breadcrumbs_deselect(b)
	}))
	sh_listen(&b.store, b.widget.dom_node, .Key_Down, b, proc(data: rawptr, e: ^dom.Event) {
		b := cast(^Editor_Breadcrumbs)data
		switch e.key {
		case "ArrowLeft": base_ui.breadcrumbs_widget_focus_prev(b.widget)
		case "ArrowRight": base_ui.breadcrumbs_widget_focus_next(b.widget)
		case "Enter", " ", "ArrowDown": base_ui.breadcrumbs_widget_set_selection(b.widget, base_ui.breadcrumbs_widget_get_focused(b.widget))
		case "Escape": group_focus(b.group)
		case: return
		}
		base_ui.event_helper_stop(e, true)
	})
	return b
}

@(private = "file")
breadcrumbs_deselect :: proc(b: ^Editor_Breadcrumbs) {
	// Not inside of the event of the widget
	base.store_add(&b.store, dom.request_animation_frame(b.element.doc, b, proc(data: rawptr, _: f64) {
		b := cast(^Editor_Breadcrumbs)data
		base_ui.breadcrumbs_widget_set_selection(b.widget, nil)
	}))
}

@(private)
editor_breadcrumbs_destroy :: proc(b: ^Editor_Breadcrumbs) {
	b.destroyed = true
	disconnect(b)
	base.store_destroy(&b.listeners)
	base.store_destroy(&b.store)
	base_ui.breadcrumbs_widget_destroy(b.widget)
	sh_drop(b.model_path)
	sh_free_later(b)
}

@(private)
editor_breadcrumbs_layout :: proc(b: ^Editor_Breadcrumbs, width: f64) -> f64 {
	if !b.visible do return 0
	b.width = width
	base_ui.breadcrumbs_widget_layout(b.widget, base_ui.Dimension{width, HEIGHT})
	return HEIGHT
}

@(private)
breadcrumbs_focus :: proc(b: ^Editor_Breadcrumbs, select: bool) {
	items := base_ui.breadcrumbs_widget_get_items(b.widget)
	if !b.visible || len(items) == 0 do return
	base_ui.breadcrumbs_widget_dom_focus(b.widget)
	last := items[len(items) - 1]
	base_ui.breadcrumbs_widget_set_focused(b.widget, last)
	if select do base_ui.breadcrumbs_widget_set_selection(b.widget, last)
}

@(private = "file")
disconnect :: proc(b: ^Editor_Breadcrumbs) {
	b.editor = nil
	base.store_clear(&b.listeners)
	sh_clear_timer(&b.timer)
	if b.token != nil {
		base.cancellation_token_source_cancel(b.token)
		base.cancellation_token_source_destroy(b.token)
		b.token = nil
	}
	contrib_release(&b.outline)
}

@(private = "file")
contrib_release :: proc(m: ^^contrib.Outline_Model) {
	if m^ != nil do contrib.outline_model_release(m^)
	m^ = nil
}

// After another editor, file or setting.
@(private)
editor_breadcrumbs_update :: proc(b: ^Editor_Breadcrumbs) {
	g := b.group
	w := g.area.w
	uri: base.Uri
	if g.active != nil do uri = g.active.input.resource.? or_else base.Uri{}
	file := text_file_of_input(g.active.input) if g.active != nil else nil
	visible := sh_bool(w, "breadcrumbs.enabled", true) && uri.scheme != "" && (file == nil || file.kind != .Untitled || file.associated_path)
	if visible != b.visible {
		b.visible = visible
		sh_show(b.element, visible)
		group_relayout(g)
	}
	if !visible {
		disconnect(b)
		return
	}
	editor := group_code_editor(g) if g.token == nil else nil
	if editor != b.editor {
		disconnect(b)
		b.editor = editor
		if editor != nil do connect_editor(b)
	} else if editor != nil && b.outline == nil && b.token == nil && b.timer == 0 {
		request_outline(b)
	}
	render(b)
}

// Another icon theme: all items are made again.
@(private)
editor_breadcrumbs_icons_changed :: proc(b: ^Editor_Breadcrumbs) {
	b.icons += 1
	sh_assign(&b.model_path, "")
	render(b)
}

@(private = "file")
connect_editor :: proc(b: ^Editor_Breadcrumbs) {
	e := b.editor
	base.store_add(&b.listeners, base.subscribe(&e.on_did_change_cursor_position, b, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		if b := cast(^Editor_Breadcrumbs)data; b.outline != nil do render(b)
	}))
	base.store_add(&b.listeners, base.subscribe(&e.on_did_change_model, b, proc(data: rawptr, _: ec.Model_Changed_Event) {
		b := cast(^Editor_Breadcrumbs)data
		contrib_release(&b.outline)
		later(b, 0)
	}))
	base.store_add(&b.listeners, base.subscribe(&e.on_did_change_model_content, b, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {later(cast(^Editor_Breadcrumbs)data, 350)}))
	base.store_add(&b.listeners, base.subscribe(&e.on_did_change_model_language, b, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {later(cast(^Editor_Breadcrumbs)data, 0)}))
	base.store_add(&b.listeners, base.subscribe(&e.on_did_dispose, b, proc(data: rawptr, _: struct{}) {
		b := cast(^Editor_Breadcrumbs)data
		b.editor = nil
	}))
	features := b.group.area.w.editor_services.language_features
	base.store_add(&b.listeners, base.subscribe(&features.document_symbol_provider.on_did_change, b, proc(data: rawptr, _: int) {later(cast(^Editor_Breadcrumbs)data, 100)}))
	request_outline(b)
}

@(private = "file")
later :: proc(b: ^Editor_Breadcrumbs, delay: f64) {
	base.clear_timeout(b.timer)
	b.timer = base.set_timeout(delay, b, proc(data: rawptr) {
		b := cast(^Editor_Breadcrumbs)data
		b.timer = 0
		request_outline(b)
	})
}

@(private = "file")
request_outline :: proc(b: ^Editor_Breadcrumbs) {
	w := b.group.area.w
	if b.token != nil {
		base.cancellation_token_source_cancel(b.token)
		base.cancellation_token_source_destroy(b.token)
		b.token = nil
	}
	model := eb.code_editor_get_model(b.editor) if b.editor != nil else nil
	if model == nil || sh_string(w, "breadcrumbs.symbolPath", "on") == "off" || !ec.language_feature_registry_has(&w.editor_services.language_features.document_symbol_provider, model) {
		contrib_release(&b.outline)
		render(b)
		return
	}
	Request :: struct {
		b:     ^Editor_Breadcrumbs, // valid while not cancelled
		token: base.Cancellation_Token,
	}
	b.token = base.cancellation_token_source_create()
	r := sh_new(Request)
	r.b, r.token = b, base.cancellation_token_retain(base.cancellation_token_source_token(b.token))
	p := contrib.outline_model_service_get_or_create(contrib.outline_model_service_get(w.services), model, r.token)
	defer base.promise_release(p)
	_ = sh_then(p, r, proc(data: rawptr, m: ^contrib.Outline_Model, err: base.Error) {
		r := cast(^Request)data
		if base.cancellation_token_is_cancellation_requested(r.token) do return
		b := r.b
		base.cancellation_token_source_destroy(b.token)
		b.token = nil
		contrib_release(&b.outline)
		if err == nil && m != nil do b.outline = contrib.outline_model_retain(m)
		render(b)
	}, proc(data: rawptr) {
		r := cast(^Request)data
		base.cancellation_token_release(r.token)
		free(r, sh_heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// The items

@(private = "file")
render :: proc(b: ^Editor_Breadcrumbs) {
	g := b.group
	if b.destroyed || !b.visible || g.active == nil do return
	w := g.area.w
	uri, has_uri := g.active.input.resource.?
	if !has_uri do return
	a := context.temp_allocator
	list := make([dynamic]^Crumb, a)

	file_path := sh_string(w, "breadcrumbs.filePath", "on")
	if file_path != "off" {
		path := make([dynamic]base.Uri, a)
		append(&path, uri)
		if file_path == "on" {
			identity := w.services.uri_identity.ext_uri
			root: Maybe(base.Uri)
			for f in w.workspace.folders do if base.ext_uri_is_equal_or_parent(identity, uri, f.uri) do root = f.uri
			many := len(w.workspace.folders) > 1
			at := uri
			for len(path) < 64 {
				parent := base.resources_dirname(at, a)
				if len(parent.path) >= len(at.path) || strings.trim(parent.path, "/") == "" do break
				if r, ok := root.?; ok && base.ext_uri_is_equal(identity, parent, r) {
					if many do append(&path, parent)
					break
				}
				append(&path, parent)
				at = parent
			}
		}
		#reverse for u, i in path {
			crumb := crumb_create(b, .File if i == 0 else .Folder, base.resources_basename(u))
			crumb.uri = base.uri_clone(u, sh_heap())
			append(&list, crumb)
		}
	}
	mode := sh_string(w, "breadcrumbs.symbolPath", "on")
	if b.outline != nil && b.editor != nil && mode != "off" {
		if position, ok := eb.code_editor_get_position(b.editor).?; ok {
			chain := make([dynamic]^contrib.Outline_Element, a)
			for e := cast(^contrib.Outline_Tree_Element)contrib.outline_model_get_item_enclosing_position(b.outline, position); e != nil && e.kind == .Element; e = e.parent {
				append(&chain, cast(^contrib.Outline_Element)e)
				if mode == "last" do break
			}
			#reverse for e in chain {
				crumb := crumb_create(b, .Symbol, e.symbol.name)
				crumb.id = sh_clone(e.id)
				crumb.icon = ec.symbol_kind_to_icon(e.symbol.kind)
				append(&list, crumb)
			}
		}
	}

	// Moving the cursor inside of one symbol changes nothing
	text := strings.builder_make(a)
	for c in list {
		strings.write_string(&text, c.name)
		strings.write_byte(&text, 0)
		strings.write_string(&text, c.id)
		strings.write_byte(&text, 0)
	}
	strings.write_string(&text, base.uri_to_string(uri, false, a))
	if strings.to_string(text) == b.model_path {
		for c in list do crumb_destroy(c)
		return
	}
	sh_assign(&b.model_path, strings.to_string(text))
	items := make([]base_ui.Breadcrumbs_Item, len(list), a)
	for c, i in list do items[i] = {
		data    = c,
		destroy = crumb_destroy,
		equals  = proc(data: rawptr, other: base_ui.Breadcrumbs_Item) -> bool {
			x, y := cast(^Crumb)data, cast(^Crumb)other.data
			return x == y || (x.kind == y.kind && x.name == y.name && x.id == y.id && x.uri.path == y.uri.path && x.uri.scheme == y.uri.scheme && x.icon == y.icon && x.icons == y.icons)
		},
		render  = crumb_render,
	}
	base_ui.breadcrumbs_widget_set_items(b.widget, items)
	base_ui.breadcrumbs_widget_reveal_last(b.widget)
}

@(private = "file")
crumb_create :: proc(b: ^Editor_Breadcrumbs, kind: Crumb_Kind, name: string) -> ^Crumb {
	c := sh_new(Crumb)
	c.owner, c.kind, c.name, c.icons = b, kind, sh_clone(name), b.icons
	return c
}

@(private = "file")
crumb_destroy :: proc(data: rawptr) {
	c := cast(^Crumb)data
	if c.view.canvas != nil do dom.canvas_set_painter(c.view.canvas, nil, nil)
	sh_drop(c.name)
	sh_drop(c.id)
	if c.kind != .Symbol do base.uri_destroy(c.uri, sh_heap())
	sh_free_later(c)
}

@(private = "file")
crumb_render :: proc(data: rawptr, container: ^dom.Element) {
	c := cast(^Crumb)data
	w := c.owner.group.area.w
	dom.add_class(container, "workbench-breadcrumb")
	if sh_bool(w, "breadcrumbs.icons", true) {
		#partial switch c.kind {
		case .File:
			file_icon_view_init(&c.view, container)
			file_icon_view_set(&c.view, w, c.uri)
		case .Symbol: sh_icon(container, c.icon)
		}
	}
	dom.set_text_utf8(sh_append(container, "breadcrumb-name", "span"), c.name)
}

// ---------------------------------------------------------------------------------------------------------------------
// What is beside an item

@(private = "file")
show_picker :: proc(c: ^Crumb, node: ^dom.Element) {
	if c.kind == .Symbol do pick_symbol(c, node)
	else do pick_file(c.owner.group.area.w, base.resources_dirname(c.uri, context.temp_allocator), base.resources_basename(c.uri), node)
}

@(private = "file")
File_Pick :: struct {
	window: int,
	folder: base.Uri, // owned
	active: string, // owned; the name to select first
	names:  [dynamic]string, // owned, the folders first
	is_dir: [dynamic]bool,
	anchor: ^dom.Element, // retained
}

@(private = "file")
file_pick_free :: proc(p: ^File_Pick) {
	base.uri_destroy(p.folder, sh_heap())
	sh_drop(p.active)
	for n in p.names do sh_drop(n)
	delete(p.names)
	delete(p.is_dir)
	dom.node_release(p.anchor)
	free(p, sh_heap())
}

// The files of a folder; choosing a folder goes on inside of it.
@(private = "file")
pick_file :: proc(w: ^Workbench, folder: base.Uri, active: string, anchor: ^dom.Element) {
	p := sh_new(File_Pick)
	p.window, p.folder, p.active, p.anchor = w.id, base.uri_clone(folder, sh_heap()), sh_clone(active), dom.node_retain(anchor)
	p.names.allocator, p.is_dir.allocator = sh_heap(), sh_heap()
	stat := platform.file_service_resolve(w.services.files, folder)
	defer base.promise_release(stat)
	_ = base.promise_then(stat, p, proc(data: rawptr, stat: platform.File_Stat, err: base.Error) {
		p := cast(^File_Pick)data
		s := editors_in(p.window)
		if s == nil || err != nil {
			if s != nil do sh_report(s.w, err)
			file_pick_free(p)
			return
		}
		sorted := slice.clone(stat.children, context.temp_allocator)
		slice.sort_by(sorted, proc(a, b: platform.File_Stat) -> bool {
			if a.is_directory != b.is_directory do return a.is_directory
			return strings.to_lower(a.name, context.temp_allocator) < strings.to_lower(b.name, context.temp_allocator)
		})
		entries := make([dynamic]Pick_Entry, context.temp_allocator)
		selected := -1
		for child in sorted {
			if child.name == p.active do selected = len(entries)
			append(&entries, Pick_Entry{label = child.name, icon_class = "codicon codicon-folder" if child.is_directory else "codicon codicon-file"})
			append(&p.names, sh_clone(child.name))
			append(&p.is_dir, child.is_directory)
		}
		label := platform.label_service_get_uri_label(s.w.services.labels, p.folder, {relative = true}, context.temp_allocator)
		ed_pick(s.w, entries[:], label, selected, p, proc(data: rawptr, index: int) {
			p := cast(^File_Pick)data
			defer file_pick_free(p)
			s := editors_in(p.window)
			if index < 0 || s == nil do return
			uri := base.resources_join_path(p.folder, p.names[index], allocator = context.temp_allocator)
			if p.is_dir[index] do pick_file(s.w, uri, "", p.anchor)
			else do base.promise_release(s.w.editors.open(s, {resource = uri}, .Active_Group))
		})
	}, proc(data: rawptr) {file_pick_free(cast(^File_Pick)data)})
}

@(private = "file")
pick_symbol :: proc(c: ^Crumb, _: ^dom.Element) {
	b := c.owner
	if b.outline == nil || b.editor == nil do return
	at := contrib.outline_model_get_item_by_id(b.outline, c.id)
	if at == nil || at.parent == nil do return
	Pick :: struct {
		window: int,
		model:  ^contrib.Outline_Model, // a reference
		uri:    base.Uri, // owned
		ranges: [dynamic]ec.Range,
	}
	p := sh_new(Pick)
	w := b.group.area.w
	p.window, p.model, p.ranges.allocator = w.id, contrib.outline_model_retain(b.outline), sh_heap()
	p.uri = base.uri_clone(eb.code_editor_get_model(b.editor).uri, sh_heap())
	entries := make([dynamic]Pick_Entry, context.temp_allocator)
	selected := -1
	cursor: base.Js_Map_Cursor
	for _, child in base.js_map_next(&at.parent.children, &cursor) {
		if child.kind != .Element do continue
		symbol := (cast(^contrib.Outline_Element)child).symbol
		if child == at do selected = len(entries)
		append(&entries, Pick_Entry{label = symbol.name, description = symbol.detail, icon_class = base.theme_icon_as_class_name(ec.symbol_kind_to_icon(symbol.kind), context.temp_allocator)})
		append(&p.ranges, symbol.selection_range)
	}
	ed_pick(w, entries[:], "Go to symbol", selected, p, proc(data: rawptr, index: int) {
		p := cast(^Pick)data
		if s := editors_in(p.window); s != nil && index >= 0 {
			r := p.ranges[index]
			options := platform.Text_Editor_Options{selection = platform.Text_Editor_Selection{start_line_number = r.start_line_number, start_column = r.start_column}, selection_source = platform.TEXT_EDITOR_SELECTION_SOURCE_JUMP}
			base.promise_release(s.w.editors.open(s, {resource = p.uri, options = options}, .Active_Group))
		}
		contrib.outline_model_release(p.model)
		base.uri_destroy(p.uri, sh_heap())
		delete(p.ranges)
		free(p, sh_heap())
	})
}
