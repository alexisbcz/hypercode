// Ported from vscode/src/vs/editor/contrib/dropOrPasteInto/browser/{edit.ts,pasteEditSession.ts,postEditWidget.ts,postEditWidget.css} (MIT)
//
// Paste and drop edits have one type here. A session has references instead of owners that hand it on.
package editor_contrib

import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

@(private = "file")
CSS :: `
.post-edit-widget {
	box-shadow: var(--vscode-shadow-lg);
	border: 1px solid var(--vscode-widget-border, transparent);
	border-radius: 4px;
	color: var(--vscode-button-foreground);
	background-color: var(--vscode-button-background);
	overflow: hidden;
}
.post-edit-widget .monaco-button {
	padding: 2px;
	border: none;
	border-radius: 0;
}
.post-edit-widget .monaco-button:hover {
	background-color: var(--vscode-button-hoverBackground) !important;
}
.post-edit-widget .monaco-button .codicon {
	margin: 0;
}
`
@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("editor-contrib-post-edit-widget", CSS)}

// `DocumentPasteEdit | DocumentDropEdit`. Borrowed from the session.
Post_Edit :: struct {
	title:             string,
	kind:              Maybe(base.Hierarchical_Kind),
	handled_mime_type: string,
	yield_to:          []ec.Drop_Yield_To,
	insert_text:       ec.Insert_Text,
	additional_edit:   ^ec.Workspace_Edit,
	provider:          ^ec.Document_Paste_Edit_Provider, // nil for drops
	paste_edit:        ^ec.Document_Paste_Edit, // what the provider gave
}

// The edits of all providers, best first. Alive while anybody has a reference.
Post_Edit_Session :: struct {
	refs:      int,
	edits:     []Post_Edit,
	disposers: [dynamic]ec.Result_Disposer,
	promises:  [dynamic]^base.Promise_Header, // own what the edits refer to
}

@(private = "file")
session_retain :: proc(s: ^Post_Edit_Session) -> ^Post_Edit_Session {
	s.refs += 1
	return s
}

post_edit_session_release :: proc(s: ^Post_Edit_Session) {
	s.refs -= 1
	if s.refs > 0 do return
	for d in s.disposers do ec.result_dispose(d)
	for p in s.promises do base.promise_release(p)
	delete(s.disposers)
	delete(s.promises)
	delete(s.edits, editing_heap())
	free(s, editing_heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Asking the providers

Post_Edit_Collector :: struct {
	session: ^Post_Edit_Session,
	slots:   [][]Post_Edit, // by provider
	pending: int,
	only:    Maybe(base.Hierarchical_Kind),
	data:    rawptr,
	done:    proc(data: rawptr, session: ^Post_Edit_Session),
}

@(private = "file")
Answer :: struct {
	collector: ^Post_Edit_Collector,
	index:     int,
	provider:  ^ec.Document_Paste_Edit_Provider,
	promise:   ^base.Promise_Header,
}

// `done` gets a session of its own once all providers of the _add calls have answered; not before post_edit_collector_end.
post_edit_collector_create :: proc(provider_count: int, only: Maybe(base.Hierarchical_Kind), data: rawptr, done: proc(data: rawptr, session: ^Post_Edit_Session)) -> ^Post_Edit_Collector {
	c := new(Post_Edit_Collector, editing_heap())
	c.session = new(Post_Edit_Session, editing_heap())
	c.session.refs = 1
	c.session.disposers.allocator = editing_heap()
	c.session.promises.allocator = editing_heap()
	c.slots = make([][]Post_Edit, provider_count, editing_heap())
	c.pending = 1
	c.only, c.data, c.done = only, data, done
	return c
}

@(private = "file")
answer_begin :: proc(c: ^Post_Edit_Collector, index: int, provider: ^ec.Document_Paste_Edit_Provider, promise: ^base.Promise_Header) -> ^Answer {
	c.pending += 1
	return new_clone(Answer{c, index, provider, promise}, editing_heap())
}

@(private = "file")
answer_drop :: proc(data: rawptr) {
	a := cast(^Answer)data
	c := a.collector
	free(a, editing_heap())
	post_edit_collector_end(c)
}

// Takes over the promise, which may be nil. The provider is alive during the call.
post_edit_collector_add_paste :: proc(c: ^Post_Edit_Collector, index: int, provider: ^ec.Document_Paste_Edit_Provider, promise: ^base.Promise(Maybe(ec.Document_Paste_Edits_Session))) {
	if promise == nil do return
	append(&c.session.promises, promise)
	base.promise_then(promise, answer_begin(c, index, provider, promise), proc(data: rawptr, value: Maybe(ec.Document_Paste_Edits_Session), err: base.Error) {
		a := cast(^Answer)data
		base.on_unexpected_error(err)
		if result, ok := value.?; ok && err == nil {
			append(&a.collector.session.disposers, result.disposer)
			edits := make([]Post_Edit, len(result.edits), editing_heap())
			for &e, i in result.edits {
				edits[i] = {e.title, e.kind, e.handled_mime_type, e.yield_to, e.insert_text, e.additional_edit, a.provider, &e}
			}
			a.collector.slots[a.index] = edits
		}
		answer_drop(a)
	}, answer_drop)
}

// Takes over the promise, which may be nil.
post_edit_collector_add_drop :: proc(c: ^Post_Edit_Collector, index: int, promise: ^base.Promise(Maybe(ec.Document_Drop_Edits_Session))) {
	if promise == nil do return
	append(&c.session.promises, promise)
	base.promise_then(promise, answer_begin(c, index, nil, promise), proc(data: rawptr, value: Maybe(ec.Document_Drop_Edits_Session), err: base.Error) {
		a := cast(^Answer)data
		base.on_unexpected_error(err)
		if result, ok := value.?; ok && err == nil {
			append(&a.collector.session.disposers, result.disposer)
			edits := make([]Post_Edit, len(result.edits), editing_heap())
			for e, i in result.edits do edits[i] = {e.title, e.kind, e.handled_mime_type, e.yield_to, e.insert_text, e.additional_edit, nil, nil}
			a.collector.slots[a.index] = edits
		}
		answer_drop(a)
	}, answer_drop)
}

post_edit_collector_end :: proc(c: ^Post_Edit_Collector) {
	c.pending -= 1
	if c.pending > 0 do return
	all := make([dynamic]Post_Edit, context.temp_allocator)
	for edits in c.slots {
		for e in edits {
			if only, ok := c.only.?; ok {
				kind, has_kind := e.kind.?
				if !has_kind || !base.hierarchical_kind_contains(only, kind) do continue
			}
			append(&all, e)
		}
		delete(edits, editing_heap())
	}
	delete(c.slots, editing_heap())
	c.session.edits = sort_edits_by_yield_to(all[:], editing_heap())
	data, done, session := c.data, c.done, c.session
	free(c, editing_heap())
	done(data, session)
}

@(private = "file")
Sort :: struct {
	yields_to:  [][dynamic]int, // by edit
	visited:    []bool,
	temp_stack: [dynamic]int,
}

sort_edits_by_yield_to :: proc(edits: []Post_Edit, allocator := context.allocator) -> []Post_Edit {
	yields_to :: proc(y: ec.Drop_Yield_To, other: Post_Edit) -> bool {
		switch v in y {
		case string: return v == other.handled_mime_type
		case base.Hierarchical_Kind:
			kind, ok := other.kind.?
			return ok && base.hierarchical_kind_contains(v, kind)
		}
		return false
	}
	// Build list of nodes each node yields to
	s := Sort{make([][dynamic]int, len(edits), context.temp_allocator), make([]bool, len(edits), context.temp_allocator), make([dynamic]int, context.temp_allocator)}
	order := make([]int, len(edits), context.temp_allocator)
	for edit, i in edits {
		order[i] = i
		s.yields_to[i].allocator = context.temp_allocator
		for y in edit.yield_to do for other, j in edits do if i != j && yields_to(y, other) do append(&s.yields_to[i], j)
	}

	// Topological sort
	visit :: proc(s: ^Sort, nodes: []int, out: ^[dynamic]int) {
		for node, i in nodes {
			for n in s.temp_stack do if n == node { // Yield to cycle detected
				append(out, ..nodes[i:])
				return
			}
			if s.visited[node] do continue
			append(&s.temp_stack, node)
			visit(s, s.yields_to[node][:], out)
			pop(&s.temp_stack)
			s.visited[node] = true
			append(out, node)
		}
	}
	sorted := make([dynamic]int, context.temp_allocator)
	visit(&s, order, &sorted)
	result := make([]Post_Edit, len(sorted), allocator)
	for index, i in sorted do result[i] = edits[index]
	return result
}

// The index of the edit of the first kind in the setting that has one; else 0.
post_edit_get_initial_active_index :: proc(services: ^platform.Services, setting: string, model: ^ec.Text_Model, edits: []Post_Edit) -> int {
	preferences, ok := platform.configuration_service_get_value(services.configuration, setting, {resource = model.uri}).(^base.Js_Array)
	if !ok do return 0
	for item in preferences.items {
		value, is_string := item.(string)
		if !is_string do continue
		for edit, i in edits do if kind, has_kind := edit.kind.?; has_kind && base.hierarchical_kind_contains({value}, kind) do return i
	}
	return 0
}

// `createCombinedWorkspaceEdit`. In temporary memory; borrows from the edit.
create_combined_workspace_edit :: proc(uri: base.Uri, ranges: []ec.Range, edit: Post_Edit) -> []ec.Workspace_Edit_Entry {
	entries := make([dynamic]ec.Workspace_Edit_Entry, context.temp_allocator)
	// If the edit insert text is empty, skip applying at each range
	if len(edit.insert_text.text) > 0 {
		text := edit.insert_text.text
		if !edit.insert_text.is_snippet do text = editing_concat(snippet_parser_escape(text, context.temp_allocator), "$0")
		for range in ranges do append(&entries, ec.Workspace_Text_Edit{resource = uri, text_edit = {range = range, text = text}, insert_as_snippet = true})
	}
	if edit.additional_edit != nil do append(&entries, ..edit.additional_edit.edits)
	return entries[:]
}

// Applies the edit through the bulk edit service. nil: there was no service, and the result is `applied`.
@(private = "file")
apply_combined :: proc(editor: ^eb.Code_Editor, ranges: []ec.Range, edit: Post_Edit, token: base.Cancellation_Token) -> (applying: ^base.Promise(eb.Bulk_Edit_Result), applied: bool) {
	entries := create_combined_workspace_edit(eb.code_editor_get_model(editor).uri, ranges, edit)
	if service := platform.services_get(editor.services, eb.Bulk_Edit_Service); service != nil {
		return service.apply(service.data, entries, {editor = editor, token = token}), false
	}
	// Only this editor can be changed
	snippets := make([dynamic]Snippet_Edit, context.temp_allocator)
	for entry in entries {
		e, is_text := entry.(ec.Workspace_Text_Edit)
		if !is_text || !e.insert_as_snippet || len(snippets) >= len(ranges) do return nil, false
		append(&snippets, Snippet_Edit{range = e.text_edit.range, template = e.text_edit.text, keep_whitespace = e.keep_whitespace})
	}
	controller := snippet_controller2_get(editor)
	if controller == nil do return nil, false
	if len(snippets) > 0 do snippet_controller2_apply(controller, snippets[:])
	return nil, true
}

// Applies the edit without a widget. `done` may be called before this returns.
post_edit_apply_once :: proc(editor: ^eb.Code_Editor, ranges: []ec.Range, edit: Post_Edit, data: rawptr, done: proc(data: rawptr, err: base.Error)) {
	applying, applied := apply_combined(editor, ranges, edit, nil)
	if applying == nil {
		done(data, nil if applied else base.error_create(NO_SERVICE))
		return
	}
	Once :: struct {
		data: rawptr,
		done: proc(data: rawptr, err: base.Error),
	}
	base.promise_then(applying, new_clone(Once{data, done}, editing_heap()), proc(data: rawptr, _: eb.Bulk_Edit_Result, err: base.Error) {
		once := cast(^Once)data
		once.done(once.data, err)
		free(once, editing_heap())
	}, proc(data: rawptr) {
		once := cast(^Once)data
		once.done(once.data, nil)
		free(once, editing_heap())
	})
	base.promise_release(applying)
}

@(private = "file")
NO_SERVICE :: "There is no service that applies workspace edits"

// ---------------------------------------------------------------------------------------------------------------------
// The manager applies an edit and lets the user pick another one

Post_Edit_Widget_Manager :: struct {
	id:                     string, // static
	editor:                 ^eb.Code_Editor,
	visible_context:        platform.Raw_Context_Key,
	command_id:             string, // shows the selector; static
	command_label:          string, // static
	get_additional_actions: proc() -> ^base.Action, // borrowed, may be nil
	progress:               ^Inline_Progress_Manager, // for the resolving
	current_widget:         ^Widget,
	choices:                [dynamic]^Choices, // all that are alive
	store:                  base.Disposable_Store,
}

// What one paste or drop can insert. Shared by the operation, the widget and the open selector.
@(private = "file")
Choices :: struct {
	refs:            int,
	manager:         ^Post_Edit_Widget_Manager, // nil once it is gone
	session:         ^Post_Edit_Session,
	ranges:          []ec.Range, // owned
	can_show_widget: bool,
	token:           base.Cancellation_Token, // retained
}

@(private = "file")
Operation :: struct {
	using choices: ^Choices, // a reference
	active:        int,
	model:         ^ec.Text_Model,
	state:         ^Editor_State_Cancellation_Token_Source, // while the edit is resolved
	on_cancel:     base.Disposable,
	progress_id:   int,
	is_resolved:   bool, // the answer of the provider does not matter any more
	refs_to_op:    int,
	tracking:      []string, // decorations; owned
	data:          rawptr,
	done:          proc(data: rawptr, applied: bool), // may be nil
}

@(private = "file")
Widget :: struct {
	using widget: eb.Content_Widget,
	id:           string, // owned
	editor:       ^eb.Code_Editor,
	choices:      ^Choices, // a reference
	active:       int,
	position:     ec.Position,
	dom_node:     ^dom.Element, // retained
	button:       ^ui.Button,
	visible:      platform.Context_Key,
	store:        base.Disposable_Store,
}

@(private = "file")
choices_retain :: proc(c: ^Choices) -> ^Choices {
	c.refs += 1
	return c
}

@(private = "file")
choices_release :: proc(c: ^Choices) {
	c.refs -= 1
	if c.refs > 0 do return
	if m := c.manager; m != nil do for other, i in m.choices do if other == c {
		unordered_remove(&m.choices, i)
		break
	}
	post_edit_session_release(c.session)
	base.cancellation_token_release(c.token)
	delete(c.ranges, editing_heap())
	free(c, editing_heap())
}

post_edit_widget_manager_init :: proc(
	m: ^Post_Edit_Widget_Manager,
	id: string,
	editor: ^eb.Code_Editor,
	visible_context: platform.Raw_Context_Key,
	command_id, command_label: string,
	get_additional_actions: proc() -> ^base.Action,
	progress: ^Inline_Progress_Manager,
) {
	m.id, m.editor, m.visible_context, m.progress = id, editor, visible_context, progress
	m.command_id, m.command_label, m.get_additional_actions = command_id, command_label, get_additional_actions
	m.choices.allocator = editing_heap()
	m.store.items.allocator = editing_heap()
	base.store_add(&m.store, base.subscribe(&editor.on_did_change_model, m, proc(data: rawptr, _: ec.Model_Changed_Event) {post_edit_widget_manager_clear(cast(^Post_Edit_Widget_Manager)data)}))
	base.store_add(&m.store, base.subscribe(&editor.on_did_change_model_content, m, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {post_edit_widget_manager_clear(cast(^Post_Edit_Widget_Manager)data)}))
}

// Operations that still run call `done` later, with false.
post_edit_widget_manager_destroy :: proc(m: ^Post_Edit_Widget_Manager) {
	base.store_destroy(&m.store)
	post_edit_widget_manager_clear(m)
	for c in m.choices do c.manager = nil
	delete(m.choices)
}

post_edit_widget_manager_clear :: proc(m: ^Post_Edit_Widget_Manager) {
	w := m.current_widget
	m.current_widget = nil
	if w != nil do widget_destroy(w)
}

post_edit_widget_manager_try_show_selector :: proc(m: ^Post_Edit_Widget_Manager) {
	if m.current_widget != nil do show_selector(m.current_widget)
}

// Takes over the session. `done` tells whether the edit was applied, maybe before this returns.
post_edit_widget_manager_apply :: proc(
	m: ^Post_Edit_Widget_Manager,
	ranges: []ec.Range,
	session: ^Post_Edit_Session,
	active: int,
	can_show_widget: bool,
	token: base.Cancellation_Token,
	data: rawptr,
	done: proc(data: rawptr, applied: bool),
) {
	if len(ranges) == 0 || !editing_has_model(m.editor) || active < 0 || active >= len(session.edits) {
		post_edit_session_release(session)
		done(data, false)
		return
	}
	c := new(Choices, editing_heap())
	c.refs = 1
	c.manager, c.session, c.can_show_widget = m, session, can_show_widget
	c.ranges = make([]ec.Range, len(ranges), editing_heap())
	copy(c.ranges, ranges)
	c.token = base.cancellation_token_retain(token)
	append(&m.choices, c)
	operation_start(c, active, data, done)
}

// Takes over the reference.
@(private = "file")
operation_start :: proc(c: ^Choices, active: int, data: rawptr, done: proc(data: rawptr, applied: bool)) {
	op := new(Operation, editing_heap())
	op.choices, op.active, op.data, op.done = c, active, data, done
	op.refs_to_op = 1
	editor := c.manager.editor
	op.model = eb.code_editor_get_model(editor)

	edit := &c.session.edits[active]
	p := edit.provider
	if p == nil || p.resolve_document_paste_edit == nil || !is_registered(editor, op.model, p) {
		operation_apply(op)
		return
	}
	op.state = editor_state_cancellation_token_source_create(editor, {.Value, .Selection}, nil, c.token)
	token := editor_state_cancellation_token_source_token(op.state)
	op.on_cancel = base.cancellation_token_on_cancellation_requested(token, op, proc(data: rawptr, _: struct{}) {resolve_end(cast(^Operation)data, nil, true)})
	resolving := p.resolve_document_paste_edit(p.data, edit.paste_edit, token)
	if resolving == nil {
		resolve_end(op, nil, false)
		return
	}
	title := strings.concatenate({"Resolving paste edit for '", edit.title, "'. Click to cancel"}, context.temp_allocator)
	op.progress_id = inline_progress_manager_begin(c.manager.progress, ec.range_get_end_position(c.ranges[0]), title, op, proc(data: rawptr) {resolve_end(cast(^Operation)data, nil, true)}, 0)
	op.refs_to_op += 1
	append(&c.session.promises, resolving)
	base.promise_then(resolving, op, proc(data: rawptr, value: ec.Document_Paste_Edit, err: base.Error) {
		op := cast(^Operation)data
		if err == nil && !op.is_resolved {
			edit := &op.session.edits[op.active]
			edit.insert_text, edit.additional_edit = value.insert_text, value.additional_edit
		}
		resolve_end(op, err, false)
		operation_release(op)
	}, proc(data: rawptr) {
		op := cast(^Operation)data
		resolve_end(op, nil, true)
		operation_release(op)
	})
}

// A provider may have been removed while its edit waited for the user.
@(private = "file")
is_registered :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, provider: ^ec.Document_Paste_Edit_Provider) -> bool {
	features := platform.services_get(editor.services, ec.Language_Features_Service)
	for p in ec.language_feature_registry_ordered(&features.document_paste_edit_provider, model, allocator = context.temp_allocator) do if p == provider do return true
	return false
}

@(private = "file")
operation_release :: proc(op: ^Operation) {
	op.refs_to_op -= 1
	if op.refs_to_op > 0 do return
	choices_release(op.choices)
	delete(op.tracking, editing_heap())
	free(op, editing_heap())
}

@(private = "file")
operation_done :: proc(op: ^Operation, applied: bool) {
	if op.done != nil do op.done(op.data, applied)
	operation_release(op)
}

@(private = "file")
operation_failed :: proc(op: ^Operation, what: string, err: base.Error) {
	if op.manager != nil && !base.is_cancellation_error(err) {
		editor := op.manager.editor
		title := op.session.edits[op.active].title
		message := strings.concatenate({what, " '", title, "':\n", base.to_error_message(err)}, context.temp_allocator)
		platform.notification_service_error(editor.services.notification, message)
		if op.can_show_widget do show_widget(op.manager, op.choices, op.active, op.ranges[0])
	}
	operation_done(op, false)
}

@(private = "file")
resolve_end :: proc(op: ^Operation, err: base.Error, is_cancelled: bool) {
	if op.is_resolved do return
	op.is_resolved = true
	base.dispose(&op.on_cancel)
	if op.manager != nil {
		inline_progress_manager_end(op.manager.progress, op.progress_id)
		editor_state_cancellation_token_source_destroy(op.state)
	}
	op.state = nil // else it went away with the editor
	if err != nil do operation_failed(op, "Error resolving edit", err)
	else if is_cancelled || op.manager == nil do operation_done(op, false)
	else do operation_apply(op)
}

@(private = "file")
operation_apply :: proc(op: ^Operation) {
	editor := op.manager.editor
	if base.cancellation_token_is_cancellation_requested(op.token) || op.model == nil || eb.code_editor_get_model(editor) != op.model {
		operation_done(op, false)
		return
	}
	// Use a decoration to track edits around the trigger range
	options := ec.Model_Decoration_Options{description = "paste-line-suffix", stickiness = .Always_Grows_When_Typing_At_Edges}
	op.tracking = ec.text_model_delta_decorations(op.model, nil, {{op.ranges[0], &options}}, allocator = editing_heap())
	eb.code_editor_focus(editor)
	applying, applied := apply_combined(editor, op.ranges, op.session.edits[op.active], op.token)
	if applying == nil {
		err: base.Error
		if !applied do err = base.error_create(NO_SERVICE)
		apply_end(op, applied, err)
		return
	}
	base.promise_then(applying, op, proc(data: rawptr, result: eb.Bulk_Edit_Result, err: base.Error) {
		apply_end(cast(^Operation)data, result.is_applied && err == nil, err)
	}, proc(data: rawptr) {apply_end(cast(^Operation)data, false, nil)})
	base.promise_release(applying)
}

@(private = "file")
apply_end :: proc(op: ^Operation, applied: bool, err: base.Error) {
	if op.manager == nil {
		operation_done(op, false)
		return
	}
	range := op.ranges[0]
	if eb.code_editor_get_model(op.manager.editor) == op.model {
		if len(op.tracking) > 0 do if tracked, ok := ec.text_model_get_decoration_range(op.model, op.tracking[0]); ok do range = tracked
		ec.text_model_delta_decorations(op.model, op.tracking, nil, allocator = context.temp_allocator)
	}
	if err != nil {
		operation_failed(op, "Error applying edit", err)
		return
	}
	if base.cancellation_token_is_cancellation_requested(op.token) {
		operation_done(op, false)
		return
	}
	if op.can_show_widget && applied && len(op.session.edits) > 1 do show_widget(op.manager, op.choices, op.active, range)
	operation_done(op, applied)
}

// `onDidSelectEdit`
@(private = "file")
select_edit :: proc(c: ^Choices, active: int) {
	m := c.manager
	if m == nil do return
	Selected :: struct {
		choices: ^Choices,
		active:  int,
		model:   ^ec.Text_Model,
	}
	model := eb.code_editor_get_model(m.editor)
	s := new_clone(Selected{choices_retain(c), active, model}, editing_heap())
	post_edit_widget_manager_clear(m)
	go_on :: proc(s: ^Selected) {
		if m := s.choices.manager; m != nil && s.model != nil && eb.code_editor_get_model(m.editor) == s.model do operation_start(s.choices, s.active, nil, nil)
		else do choices_release(s.choices)
		free(s, editing_heap())
	}
	undoing := ec.text_model_undo(model) if model != nil else nil
	if undoing == nil {
		go_on(s)
		return
	}
	base.promise_then(undoing, s, proc(data: rawptr, _: struct{}, err: base.Error) {
		s := cast(^Selected)data
		if err != nil {
			base.on_unexpected_error(err)
			s.model = nil
		}
		go_on(s)
	}, proc(data: rawptr) {
		s := cast(^Selected)data
		s.model = nil
		go_on(s)
	})
	base.promise_release(undoing)
}

// ---------------------------------------------------------------------------------------------------------------------
// The widget: a button at the end of the inserted text

@(private = "file")
show_widget :: proc(m: ^Post_Edit_Widget_Manager, c: ^Choices, active: int, range: ec.Range) {
	post_edit_widget_manager_clear(m)
	if !editing_has_model(m.editor) do return
	w := new(Widget, editing_heap())
	m.current_widget = w
	w.id = strings.concatenate({"editor.widget.postEditWidget.", m.id}, editing_heap())
	w.editor, w.choices, w.active, w.position = m.editor, choices_retain(c), active, ec.range_get_end_position(range)
	w.store.items.allocator = editing_heap()

	w.dom_node = dom.node_retain(dom.create_element(m.editor.dom_element.doc, "div"))
	dom.set_class_name(w.dom_node, "post-edit-widget")
	w.button = ui.button_create(w.dom_node, {support_icons = true})
	ui.button_set_label(w.button, "$(insert)")
	base.store_add(&w.store, dom.add_listener(w.dom_node, .Click, w, proc(data: rawptr, _: ^dom.Event) {show_selector(cast(^Widget)data)}))

	w.visible = platform.raw_context_key_bind_to(m.visible_context, m.editor.context_key_service)
	platform.context_key_set(w.visible, true)

	w.widget = {
		data                  = w,
		allow_editor_overflow = true,
		suppress_mouse_down   = true,
		get_id                = proc(data: rawptr) -> string {return (cast(^Widget)data).id},
		get_dom_node          = proc(data: rawptr) -> ^dom.Element {return (cast(^Widget)data).dom_node},
		get_position          = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			@(static, rodata)
			preference := [?]eb.Content_Widget_Position_Preference{.Below}
			return eb.Content_Widget_Position{position = (cast(^Widget)data).position, preference = preference[:]}
		},
	}
	eb.code_editor_add_content_widget(w.editor, &w.widget)
	eb.code_editor_layout_content_widget(w.editor, &w.widget)

	base.store_add(&w.store, base.subscribe(&w.editor.on_did_change_cursor_position, m, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		post_edit_widget_manager_clear(cast(^Post_Edit_Widget_Manager)data)
	}))
	base.store_add(&w.store, base.subscribe(&w.editor.services.keybindings.on_did_update_keybindings, w, proc(data: rawptr, _: struct{}) {
		update_button_title(cast(^Widget)data)
	}))
	update_button_title(w)
}

@(private = "file")
update_button_title :: proc(w: ^Widget) {
	m := w.choices.manager
	ui.button_set_title(w.button, platform.keybinding_service_append_keybinding(w.editor.services.keybindings, m.command_label, m.command_id, allocator = context.temp_allocator))
}

@(private = "file")
widget_destroy :: proc(w: ^Widget) {
	base.store_destroy(&w.store)
	platform.context_key_reset(w.visible)
	eb.code_editor_remove_content_widget(w.editor, &w.widget)
	ui.button_destroy(w.button)
	dom.remove(w.dom_node)
	dom.node_release(w.dom_node)
	choices_release(w.choices)
	delete(w.id, editing_heap())
	free(w, editing_heap())
}

// An open list, which may outlive the widget.
@(private = "file")
Selector :: struct {
	refs:     int, // of the delegate and of the items
	choices:  ^Choices, // a reference
	services: ^platform.Services,
	active:   int,
	items:    []pui.Action_List_Item, // owned; `item` is the index + 1
}

@(private = "file")
selector_release :: proc(data: rawptr) {
	s := cast(^Selector)data
	s.refs -= 1
	if s.refs > 0 do return
	choices_release(s.choices)
	delete(s.items, editing_heap())
	free(s, editing_heap())
}

@(private = "file")
show_selector :: proc(w: ^Widget) {
	service := platform.services_get(w.editor.services, pui.Action_Widget_Service)
	if service == nil do return
	m, edits := w.choices.manager, w.choices.session.edits
	s := new(Selector, editing_heap())
	s.refs = 2
	s.choices, s.services, s.active = choices_retain(w.choices), w.editor.services, w.active
	s.items = make([]pui.Action_List_Item, len(edits), editing_heap())
	items := make([]^pui.Action_List_Item, len(edits), context.temp_allocator)
	for edit, i in edits {
		s.items[i] = {
			kind        = .Action,
			item        = rawptr(uintptr(i + 1)),
			label       = edit.title,
			can_preview = false,
			group       = pui.Action_List_Group{icon = base.Theme_Icon{id = "check" if i == w.active else "blank"}},
		}
		items[i] = &s.items[i]
	}
	pos := ui.get_dom_node_page_position(w.button.element)
	actions: []^base.Action
	additional := m.get_additional_actions()
	if additional != nil do actions = {additional}
	pui.action_widget_service_show(service, "postEditWidget", false, {items, s, proc(data: rawptr, _: []^pui.Action_List_Item) {selector_release(data)}}, {
		data      = s,
		on_hide   = proc(data: rawptr, _: bool) {
			if m := (cast(^Selector)data).choices.manager; m != nil do eb.code_editor_focus(m.editor)
		},
		on_select = proc(data: rawptr, item: rawptr, _: bool) {
			s := cast(^Selector)data
			// Hiding may dispose of the selector
			c, active, index := choices_retain(s.choices), s.active, int(uintptr(item)) - 1
			defer choices_release(c)
			pui.action_widget_service_hide(platform.services_get(s.services, pui.Action_Widget_Service))
			if index != active do select_edit(c, index)
		},
		dispose   = selector_release,
	}, base.Anchor{x = pos.left + pos.width, y = pos.top + pos.height}, eb.code_editor_get_dom_node(w.editor), actions)
}
