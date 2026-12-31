// Ported from vscode/src/vs/workbench/api/browser/{mainThreadDocumentsAndEditors,mainThreadEditor}.ts (MIT)
// Which documents and text editors the extension host knows. It learns the changes in the order in which they happen here: extensions work
// with copies, and their edits carry the version that they saw.
package wb_ext_host

import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import x "hc:ext_host"
import wb "hc:workbench"

@(private)
Documents :: struct {
	list:      map[^ec.Text_Model]^Document,
	editors:   [dynamic]^Text_Editor,
	watched:   map[^eb.Code_Editor]^base.Disposable_Store, // all code editors of the window
	active:    string, // owned id of the editor, "" = none
	positions: map[string]int, // the last columns that were sent; owned keys
	held:      [dynamic]Held, // documents that extensions opened, the oldest first
	hold_timer: base.Timer,
	decorations: map[string]bool, // owned keys of the types
	stamp:     int, // makes keys of decoration types unique per connection
}

@(private)
Document :: struct {
	s:        ^Service,
	model:    ^ec.Text_Model,
	version:  int, // that the host knows
	readonly: bool,
	content:  base.Disposable,
}

// An editor with the model that it had when the host learned about it; another model makes another editor.
@(private)
Text_Editor :: struct {
	s:              ^Service,
	id:             string, // owned: "<editor>,<model>"
	editor:         ^eb.Code_Editor,
	model:          ^ec.Text_Model,
	selections:     []ec.Selection, // what the host knows; owned
	visible:        []ec.Range,
	options:        Editor_State,
	pending_source: string, // static or borrowed until the next change of the text; see changed
	pending:        bool,
	store:          base.Disposable_Store,
}

@(private = "file")
Editor_State :: struct {
	tab_size, indent_size: int,
	indent_is_tab:         bool,
	insert_spaces:         bool,
	cursor_style:          ec.Text_Editor_Cursor_Style,
	line_numbers:          ec.Render_Line_Numbers_Type,
}

@(private)
documents_init :: proc(s: ^Service) {
	d, h := &s.documents, heap()
	d.list.allocator, d.editors.allocator, d.watched.allocator, d.positions.allocator, d.held.allocator, d.decorations.allocator = h, h, h, h, h, h
}

@(private)
documents_destroy :: proc(s: ^Service) {
	documents_disconnect(s)
	d := &s.documents
	delete(d.list)
	delete(d.editors)
	delete(d.watched)
	delete(d.positions)
	delete(d.held)
	delete(d.decorations)
}

@(private)
documents_disconnect :: proc(s: ^Service) {
	d := &s.documents
	for len(d.editors) > 0 do editor_remove(s, len(d.editors) - 1)
	for _, doc in d.list do document_free(doc)
	clear(&d.list)
	for _, store in d.watched {
		base.store_destroy(store)
		free(store, heap())
	}
	clear(&d.watched)
	clear_keys(&d.positions)
	wb.sh_assign(&d.active, "")
	held_clear(s)
	decorations_clear(s)
}

@(private)
documents_connect :: proc(s: ^Service) {
	s.documents.stamp += 1
	models, code_editors := s.w.editor_services.models, s.w.editor_services.code_editors
	listen(s, &models.on_model_added, proc(data: rawptr, m: ^ec.Text_Model) {
		if is_shared(m) do update((^Service)(data))
	})
	listen(s, &models.on_model_removed, proc(data: rawptr, m: ^ec.Text_Model) {
		s := (^Service)(data)
		if m in s.documents.list do update(s, gone = m)
	})
	listen(s, &models.on_model_language_changed, proc(data: rawptr, e: ec.Model_Language_Changed) {
		s := (^Service)(data)
		if e.model in s.documents.list do notify(s, .Ext_Documents, "$acceptModelLanguageChanged", x.js_uri(e.model.uri), ec.text_model_get_language_id(e.model))
	})
	listen(s, &code_editors.on_code_editor_add, proc(data: rawptr, e: ^eb.Code_Editor) {
		watch_editor((^Service)(data), e)
		update((^Service)(data))
	})
	listen(s, &code_editors.on_code_editor_remove, proc(data: rawptr, e: ^eb.Code_Editor) {
		s := (^Service)(data)
		key, store := delete_key(&s.documents.watched, e)
		if key == nil do return
		base.store_destroy(store)
		free(store, heap())
		update(s, gone_editor = e)
	})
	for e in eb.code_editor_service_list_code_editors(code_editors) do watch_editor(s, e)
	listen(s, &s.w.editors.on_did_active_editor_change, proc(data: rawptr, _: struct{}) {update((^Service)(data))})
	listen(s, &s.w.editors.on_did_visible_editors_change, proc(data: rawptr, _: struct{}) {
		update((^Service)(data))
		send_positions((^Service)(data))
	})
	// The first message must come, even when nothing is open: the host waits for it
	notify(s, .Ext_Documents_And_Editors, "$acceptDocumentsAndEditorsDelta", x.js_object())
	update(s)
	send_positions(s)
	document_events_connect(s)
}

@(private = "file")
watch_editor :: proc(s: ^Service, e: ^eb.Code_Editor) {
	if e.is_simple_widget || e in s.documents.watched do return
	store := wb.sh_new(base.Disposable_Store)
	store.items.allocator = heap()
	s.documents.watched[e] = store
	base.store_add(store, base.subscribe(&e.on_did_change_model, s, proc(data: rawptr, _: ec.Model_Changed_Event) {update((^Service)(data))}))
	base.store_add(store, base.subscribe(eb.code_editor_on_did_focus_editor_text(e), s, proc(data: rawptr, _: struct{}) {update((^Service)(data))}))
	base.store_add(store, base.subscribe(eb.code_editor_on_did_focus_editor_widget(e), s, proc(data: rawptr, _: struct{}) {update((^Service)(data))}))
}

// Upstream's shouldSynchronizeModel.
@(private)
is_shared :: proc(m: ^ec.Text_Model) -> bool {
	return m != nil && !ec.text_model_is_too_large_for_syncing(m) && !m.is_for_simple_widget
}

// Compares what is open with what the host knows, and tells it the difference.
@(private = "file")
update :: proc(s: ^Service, gone: ^ec.Text_Model = nil, gone_editor: ^eb.Code_Editor = nil) {
	if s.rpc == nil do return
	d := &s.documents
	removed_documents, added_documents, removed_editors, added_editors := x.js_array(), x.js_array(), x.js_array(), x.js_array()

	models := make(map[^ec.Text_Model]bool, context.temp_allocator)
	for m in ec.model_service_get_models(s.w.editor_services.models, context.temp_allocator) do if m != gone && is_shared(m) do models[m] = true

	// Editors
	focused, focused_widget: ^eb.Code_Editor
	present := make(map[string]bool, context.temp_allocator)
	fresh := make([dynamic]^eb.Code_Editor, context.temp_allocator)
	for e in eb.code_editor_service_list_code_editors(s.w.editor_services.code_editors) {
		if e.is_simple_widget || e == gone_editor do continue
		m := eb.code_editor_get_model(e)
		if m == nil || m not_in models do continue
		id := editor_id(e, m)
		present[id] = true
		if eb.code_editor_has_text_focus(e) do focused = e
		else if eb.code_editor_has_widget_focus(e) do focused_widget = e
		if text_editor(s, id) == nil do append(&fresh, e)
	}
	for i := len(d.editors) - 1; i >= 0; i -= 1 do if d.editors[i].id not_in present {
		append(&removed_editors.(^base.Js_Array).items, base.js_string(d.editors[i].id, context.temp_allocator))
		editor_remove(s, i)
	}

	// Documents
	old := make([dynamic]^Document, context.temp_allocator)
	for m, doc in d.list do if m not_in models do append(&old, doc)
	for doc in old {
		append(&removed_documents.(^base.Js_Array).items, x.js_uri(doc.model.uri, context.temp_allocator))
		delete_key(&d.list, doc.model)
	}
	for m in models do if m not_in d.list {
		doc := document_add(s, m)
		append(&added_documents.(^base.Js_Array).items, document_to_js(doc))
	}
	for e in fresh {
		t := editor_add(s, e)
		append(&added_editors.(^base.Js_Array).items, editor_to_js(t))
	}

	active := focused if focused != nil else focused_widget
	if active == nil do active = s.w.editors.active_code_editor(s.w.editors.data)
	active_id := ""
	if active != nil do if m := eb.code_editor_get_model(active); m != nil do if id := editor_id(active, m); id in present do active_id = id

	delta := x.js_object()
	o := delta.(^base.Js_Object)
	set_list :: proc(o: ^base.Js_Object, key: string, v: base.Js_Value) {
		if len(v.(^base.Js_Array).items) > 0 do base.js_object_set(o, key, v)
	}
	if active_id != d.active {
		base.js_object_set(o, "newActiveEditor", active_id if active_id != "" else NULL)
		wb.sh_assign(&d.active, active_id)
	}
	set_list(o, "removedDocuments", removed_documents)
	set_list(o, "removedEditors", removed_editors)
	set_list(o, "addedDocuments", added_documents)
	set_list(o, "addedEditors", added_editors)
	if base.js_map_len(&o.props) > 0 do notify(s, .Ext_Documents_And_Editors, "$acceptDocumentsAndEditorsDelta", delta)
	for doc in old do document_free(doc)
	for e in fresh do diff_information(s, editor_id(e, eb.code_editor_get_model(e)))
}

// ---- Documents

@(private = "file")
document_free :: proc(doc: ^Document) {
	base.dispose(&doc.content)
	free(doc, heap())
}

@(private = "file")
document_add :: proc(s: ^Service, m: ^ec.Text_Model) -> ^Document {
	doc := wb.sh_new(Document)
	doc^ = {s = s, model = m, version = ec.text_model_get_version_id(m), readonly = document_is_readonly(s, m)}
	doc.content = base.subscribe(&m.on_did_change_content, doc, proc(data: rawptr, e: ec.Model_Content_Changed_Event) {
		doc := (^Document)(data)
		s := doc.s
		doc.version = e.version_id
		changes := x.js_array()
		for c in e.changes {
			append(&changes.(^base.Js_Array).items, x.js_object({"range", range_to_js(c.range)}, {"rangeOffset", num(c.range_offset)}, {"rangeLength", num(c.range_length)}, {"text", utf8(c.text)}))
		}
		event := x.js_object(
			{"changes", changes}, {"eol", utf8(e.eol)}, {"versionId", num(e.version_id)}, {"isUndoing", e.is_undoing}, {"isRedoing", e.is_redoing},
			{"isFlush", e.is_flush}, {"isEolChange", e.is_eol_change},
		)
		notify(s, .Ext_Documents, "$acceptModelChanged", x.js_uri(doc.model.uri), event, document_is_dirty(s, doc.model))
		if ec.text_model_get_version_id(doc.model) != doc.version do return
		for t in s.documents.editors do if t.model == doc.model && t.pending {
			t.pending = false
			send_properties(t, t.pending_source)
		}
	})
	s.documents.list[m] = doc
	return doc
}

@(private = "file")
document_to_js :: proc(doc: ^Document) -> base.Js_Value {
	m := doc.model
	lines := x.js_array()
	for line in ec.text_model_get_lines_content(m, context.temp_allocator) do append(&lines.(^base.Js_Array).items, utf8(line))
	return x.js_object(
		{"uri", x.js_uri(m.uri)}, {"versionId", num(doc.version)}, {"lines", lines}, {"EOL", utf8(ec.text_model_get_eol(m))},
		{"languageId", ec.text_model_get_language_id(m)}, {"isDirty", document_is_dirty(doc.s, m)}, {"isReadonly", doc.readonly}, {"encoding", document_encoding(doc.s, m)},
	)
}

// ---- Editors

@(private = "file")
editor_id :: proc(e: ^eb.Code_Editor, m: ^ec.Text_Model) -> string {
	return strings.concatenate({eb.code_editor_get_id(e), ",", m.id}, context.temp_allocator)
}

@(private)
text_editor :: proc(s: ^Service, id: string) -> ^Text_Editor {
	for t in s.documents.editors do if t.id == id do return t
	return nil
}

@(private)
text_editor_of :: proc(s: ^Service, e: ^eb.Code_Editor) -> ^Text_Editor {
	for t in s.documents.editors do if t.editor == e do return t
	return nil
}

@(private = "file")
editor_remove :: proc(s: ^Service, index: int) {
	t := s.documents.editors[index]
	ordered_remove(&s.documents.editors, index)
	base.store_destroy(&t.store)
	delete(t.selections, heap())
	delete(t.visible, heap())
	wb.sh_drop(t.id)
	wb.sh_free_later(t) // its events may be on the way
}

@(private = "file")
editor_state :: proc(t: ^Text_Editor) -> Editor_State {
	model := ec.text_model_get_options(t.model)
	options := eb.code_editor_get_options(t.editor)
	return {model.tab_size, model.indent_size, model.indent_size_is_tab_size, model.insert_spaces, options.cursor_style, options.line_numbers.render_type}
}

@(private = "file")
state_to_js :: proc(o: Editor_State) -> base.Js_Value {
	return x.js_object(
		{"tabSize", num(o.tab_size)}, {"indentSize", num(o.indent_size)}, {"originalIndentSize", "tabSize" if o.indent_is_tab else num(o.indent_size)},
		{"insertSpaces", o.insert_spaces}, {"cursorStyle", num(int(o.cursor_style))}, {"lineNumbers", num(int(o.line_numbers))},
	)
}

@(private = "file")
selections_to_js :: proc(list: []ec.Selection) -> base.Js_Value {
	out := x.js_array()
	for v in list do append(&out.(^base.Js_Array).items, selection_to_js(v))
	return out
}

@(private = "file")
ranges_to_js :: proc(list: []ec.Range) -> base.Js_Value {
	out := x.js_array()
	for v in list do append(&out.(^base.Js_Array).items, range_to_js(v))
	return out
}

@(private = "file")
editor_add :: proc(s: ^Service, e: ^eb.Code_Editor) -> ^Text_Editor {
	t := wb.sh_new(Text_Editor)
	m := eb.code_editor_get_model(e)
	t^ = {s = s, id = wb.sh_clone(editor_id(e, m)), editor = e, model = m}
	t.store.items.allocator = heap()
	t.selections = eb.code_editor_get_selections(e, heap())
	t.visible = eb.code_editor_get_visible_ranges(e, heap())
	t.options = editor_state(t)
	append(&s.documents.editors, t)
	base.store_add(&t.store, base.subscribe(&m.on_did_change_options, t, proc(data: rawptr, _: ec.Model_Options_Changed_Event) {changed((^Text_Editor)(data), "")}))
	base.store_add(&t.store, base.subscribe(&e.on_did_change_cursor_selection, t, proc(data: rawptr, event: ec.Cursor_Selection_Changed_Event) {changed((^Text_Editor)(data), event.source)}))
	base.store_add(&t.store, base.subscribe(&e.on_did_change_configuration, t, proc(data: rawptr, _: ec.Configuration_Changed_Event) {changed((^Text_Editor)(data), "")}))
	base.store_add(&t.store, base.subscribe(&e.on_did_layout_change, t, proc(data: rawptr, _: ec.Editor_Layout_Info) {changed((^Text_Editor)(data), "")}))
	base.store_add(&t.store, base.subscribe(&e.on_did_scroll_change, t, proc(data: rawptr, _: ec.Scroll_Event) {changed((^Text_Editor)(data), "")}))
	return t
}

@(private = "file")
editor_to_js :: proc(t: ^Text_Editor) -> base.Js_Value {
	column := editor_column(t.s, t.editor)
	return x.js_object(
		{"id", t.id}, {"documentUri", x.js_uri(t.model.uri)}, {"options", state_to_js(t.options)}, {"selections", selections_to_js(t.selections)},
		{"visibleRanges", ranges_to_js(t.visible)}, {"editorPosition", num(column) if column >= 0 else nil},
	)
}

// Some events of the editor come before the change of the text that caused them. The host must get the text first.
@(private = "file")
changed :: proc(t: ^Text_Editor, source: string) {
	if eb.code_editor_get_model(t.editor) != t.model do return
	doc, known := t.s.documents.list[t.model]
	if known && doc.version != ec.text_model_get_version_id(t.model) {
		t.pending, t.pending_source = true, source_name(source)
		return
	}
	t.pending = false
	send_properties(t, source_name(source))
}

// The host only tells these apart.
@(private = "file")
source_name :: proc(source: string) -> string {
	switch source {
	case "keyboard": return "keyboard"
	case "mouse": return "mouse"
	case "api": return "api"
	case "code.navigation": return "code.navigation"
	case "code.jump": return "code.jump"
	}
	return ""
}

@(private = "file")
send_properties :: proc(t: ^Text_Editor, source: string) {
	selections := eb.code_editor_get_selections(t.editor, heap())
	visible := eb.code_editor_get_visible_ranges(t.editor, heap())
	options := editor_state(t)
	props := x.js_object({"options", NULL}, {"selections", NULL}, {"visibleRanges", NULL})
	o := props.(^base.Js_Object)
	any_change := false
	if !slice.equal(selections, t.selections) {
		base.js_object_set(o, "selections", x.js_object({"selections", selections_to_js(selections)}, {"source", source if source != "" else nil}))
		any_change = true
	}
	if options != t.options {
		base.js_object_set(o, "options", state_to_js(options))
		any_change = true
	}
	if !slice.equal(visible, t.visible) {
		base.js_object_set(o, "visibleRanges", ranges_to_js(visible))
		any_change = true
	}
	delete(t.selections, heap())
	delete(t.visible, heap())
	t.selections, t.visible, t.options = selections, visible, options
	if any_change do notify(t.s, .Ext_Editors, "$acceptEditorPropertiesChanged", t.id, props)
}

// ---- Columns

// The index of the group that shows it, or -1.
@(private)
editor_column :: proc(s: ^Service, e: ^eb.Code_Editor) -> int {
	for g, i in wb.area_groups_in_order(wb.editors_of(s.w)) {
		if g.pane != nil && g.pane.get_code_editor != nil && g.pane.get_code_editor(g.pane) == e do return i
	}
	return -1
}

@(private = "file")
send_positions :: proc(s: ^Service) {
	d := &s.documents
	now := make(map[string]int, context.temp_allocator)
	for t in d.editors do if column := editor_column(s, t.editor); column >= 0 do now[t.id] = column
	same := len(now) == len(d.positions)
	if same do for id, column in now do if known, ok := d.positions[id]; !ok || known != column do same = false
	if same do return
	clear_keys(&d.positions)
	out := x.js_object()
	for id, column in now {
		d.positions[wb.sh_clone(id)] = column
		base.js_object_set(out.(^base.Js_Object), id, num(column))
	}
	notify(s, .Ext_Editors, "$acceptEditorPositionData", out)
}
