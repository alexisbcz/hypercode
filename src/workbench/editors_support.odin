// What the files of the editor area share: the question dialog and the text model resolver, bulk edits and save participants that
// the editor needs from the application. Behaviour follows vscode/src/vs/workbench/{services/textmodelResolver,contrib/bulkEdit,
// contrib/codeEditor/browser/saveParticipants.ts} (MIT).
package workbench

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import contrib "hc:editor_contrib"
import "hc:editor_lsp"
import "hc:lsp"
import "hc:platform"

// ---------------------------------------------------------------------------------------------------------------------
// Questions

@(private = "file")
Question :: struct {
	window: int,
	data:   rawptr,
	done:   proc(data: rawptr, choice: int),
}

// Asks and calls back once, later, with the index of the button; -1 = cancelled, or the window has gone. Strings are borrowed for the call.
@(private)
ed_ask :: proc(w: ^Workbench, type: platform.Dialog_Type, message, detail: string, buttons: []string, cancel: bool, data: rawptr, done: proc(data: rawptr, choice: int)) {
	q := new_clone(Question{w.id, data, done}, wb_heap())
	if w.services.dialog == nil {
		base.set_timeout(0, q, proc(data: rawptr) {
			q := cast(^Question)data
			q.done(q.data, -1)
			free(q, wb_heap())
		})
		return
	}
	list := make([]platform.Prompt_Button, len(buttons), context.temp_allocator)
	for label, i in buttons do list[i] = {label, rawptr(uintptr(i)), proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {
		return base.promise_resolved(base.Js_Value(f64(uintptr(data))))
	}}
	prompt := platform.Prompt{buttons = list, cancel_button = cancel}
	prompt.type, prompt.message = type, message
	if detail != "" do prompt.detail = detail
	p := w.services.dialog.prompt(w.services.dialog.data, prompt)
	defer base.promise_release(p)
	_ = base.promise_then(p, q, proc(data: rawptr, result: platform.Prompt_Result, err: base.Error) {
		q := cast(^Question)data
		q.done(q.data, int(result.result.(f64) or_else -1) if err == nil && application_get_window(q.window) != nil else -1)
		free(q, wb_heap())
	}, proc(data: rawptr) {
		q := cast(^Question)data
		q.done(q.data, -1)
		free(q, wb_heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// ec.Text_Model_Service: documents by uri, for references, peek and bulk edits

@(private = "file")
Provided_Model :: struct {
	resolver:   ^Text_Resolver,
	key:        string, // owned
	model:      ^ec.Text_Model,
	refs:       int,
	on_dispose: base.Disposable,
}

@(private = "file")
Provider_Entry :: struct {
	id:       u64,
	scheme:   string, // owned
	provider: ec.Text_Model_Content_Provider,
}

Text_Resolver :: struct {
	using service: ec.Text_Model_Service,
	w:             ^Workbench,
	files:         ^Text_Files,
	providers:     [dynamic]Provider_Entry,
	provided:      map[string]^Provided_Model, // owned by the providers and synthetic documents
	last_id:       u64,
	last_document: int,
}

@(private = "file")
Reference :: struct {
	using resolved: ec.Resolved_Text_Editor_Model, // first: the promise's value points here
	file:           ^Text_File,
	provided:       ^Provided_Model,
	on_dispose:     base.Disposable,
	promise:        ^base.Promise(^ec.Resolved_Text_Editor_Model),
	window:         int,
}

@(private)
text_resolver_create :: proc(w: ^Workbench, files: ^Text_Files) -> ^Text_Resolver {
	s := new(Text_Resolver, wb_heap())
	s.w, s.files = w, files
	s.providers.allocator, s.provided.allocator = wb_heap(), wb_heap()
	s.service = {
		data = s,
		create_model_reference = create_model_reference,
		create_synthetic_document = create_synthetic_document,
		register_text_model_content_provider = proc(data: rawptr, scheme: string, provider: ec.Text_Model_Content_Provider) -> base.Disposable {
			s := cast(^Text_Resolver)data
			s.last_id += 1
			append(&s.providers, Provider_Entry{s.last_id, strings.clone(scheme, wb_heap()), provider})
			return {s, s.last_id, proc(data: rawptr, id: u64) {
				s := cast(^Text_Resolver)data
				for p, i in s.providers do if p.id == id {
					delete(p.scheme, wb_heap())
					ordered_remove(&s.providers, i)
					return
				}
			}}
		},
		can_handle_resource = proc(data: rawptr, resource: base.Uri) -> bool {
			s := cast(^Text_Resolver)data
			if text_files_can_open(s.files, resource) do return true
			for p in s.providers do if p.scheme == resource.scheme do return true
			return ec.model_service_get_model(s.w.editor_services.models, resource) != nil
		},
	}
	platform.services_set(w.services, &s.service)
	return s
}

@(private)
text_resolver_destroy :: proc(s: ^Text_Resolver) {
	platform.services_set(s.w.services, (^ec.Text_Model_Service)(nil))
	for p in s.providers do delete(p.scheme, wb_heap())
	delete(s.providers)
	for _, p in s.provided {
		p.resolver = nil
		if p.refs == 0 do provided_free(p)
	}
	delete(s.provided)
	free(s, wb_heap())
}

@(private = "file")
provided_free :: proc(p: ^Provided_Model) {
	if s := p.resolver; s != nil do delete_key(&s.provided, p.key)
	base.dispose(&p.on_dispose)
	if p.model != nil do ec.text_model_destroy(p.model)
	delete(p.key, wb_heap())
	free(p, wb_heap())
}

@(private = "file")
provided_create :: proc(s: ^Text_Resolver, model: ^ec.Text_Model) -> ^Provided_Model {
	p := new(Provided_Model, wb_heap())
	p.resolver, p.model = s, model
	p.key = base.uri_to_string(model.uri, false, wb_heap())
	p.on_dispose = base.subscribe(&model.on_will_dispose, p, proc(data: rawptr, _: struct{}) {(cast(^Provided_Model)data).model = nil})
	s.provided[p.key] = p
	return p
}

@(private = "file")
reference_destroy :: proc(value: ^ec.Resolved_Text_Editor_Model) {
	r := cast(^Reference)value
	if r == nil do return
	base.dispose(&r.on_dispose)
	base.emitter_destroy(&r.on_will_dispose)
	if r.file != nil do text_file_release(r.file)
	if p := r.provided; p != nil {
		p.refs -= 1
		if p.refs == 0 do base.set_timeout(0, p, proc(data: rawptr) {
			p := cast(^Provided_Model)data
			if p.refs == 0 do provided_free(p)
		})
	}
	free(r, wb_heap())
}

@(private = "file")
reference_ready :: proc(r: ^Reference, model: ^ec.Text_Model, readonly: bool) {
	r.text_editor_model, r.readonly = model, readonly
	r.on_dispose = base.subscribe(&model.on_will_dispose, r, proc(data: rawptr, _: struct{}) {
		r := cast(^Reference)data
		r.text_editor_model = nil
		base.fire(&r.on_will_dispose, struct{}{})
	})
	p := r.promise
	r.promise = nil
	base.promise_resolve(p, &r.resolved)
	base.promise_release(p)
}

@(private = "file")
reference_failed :: proc(r: ^Reference, err: base.Error) {
	p := r.promise
	r.promise = nil
	base.promise_reject(p, err)
	base.promise_release(p)
	reference_destroy(&r.resolved)
}

@(private = "file")
create_model_reference :: proc(data: rawptr, resource: base.Uri) -> ^base.Promise(^ec.Resolved_Text_Editor_Model) {
	s := cast(^Text_Resolver)data
	r := new(Reference, wb_heap())
	r.window = s.w.id
	r.promise = base.promise_create(^ec.Resolved_Text_Editor_Model, reference_destroy)
	result := base.promise_retain(r.promise)
	if text_files_can_open(s.files, resource) {
		r.file = text_file_acquire(s.files, resource)
		p := text_file_resolve(r.file)
		defer base.promise_release(p)
		_ = base.promise_then(p, r, proc(data: rawptr, f: ^Text_File, err: base.Error) {
			r := cast(^Reference)data
			if err != nil do reference_failed(r, err)
			else if f.model == nil do reference_failed(r, base.cancellation_error())
			else do reference_ready(r, f.model, text_file_is_readonly(f))
		}, proc(data: rawptr) {reference_failed(cast(^Reference)data, base.cancellation_error())})
		return result
	}
	if p := s.provided[base.uri_to_string(resource, false, context.temp_allocator)] or_else nil; p != nil && p.model != nil {
		p.refs += 1
		r.provided = p
		reference_ready(r, p.model, true)
		return result
	}
	if model := ec.model_service_get_model(s.w.editor_services.models, resource); model != nil {
		reference_ready(r, model, true) // somebody else's
		return result
	}
	#reverse for entry in s.providers {
		if entry.scheme != resource.scheme do continue
		p := entry.provider.provide_text_content(entry.provider.data, resource)
		if p == nil do continue
		defer base.promise_release(p)
		_ = base.promise_then(p, r, proc(data: rawptr, model: ^ec.Text_Model, err: base.Error) {
			r := cast(^Reference)data
			if err != nil || model == nil {
				reference_failed(r, err if err != nil else base.error_create("Unable to resolve the text of the document"))
				return
			}
			s := editors_in(r.window)
			if s == nil { // the model went with its service
				reference_failed(r, base.cancellation_error())
				return
			}
			provided := s.resolver.provided[base.uri_to_string(model.uri, false, context.temp_allocator)] or_else nil
			if provided == nil do provided = provided_create(s.resolver, model)
			provided.refs += 1
			r.provided = provided
			reference_ready(r, model, true)
		}, proc(data: rawptr) {reference_failed(cast(^Reference)data, base.cancellation_error())})
		return result
	}
	reference_failed(r, base.error_format(.Error, "Unable to resolve '%s'", base.uri_to_string(resource, true, context.temp_allocator), allocator = context.temp_allocator))
	return result
}

@(private = "file")
create_synthetic_document :: proc(data: rawptr, value: ec.Text_Model_Source, language_selection: ec.Language_Id_Or_Selection) -> ^base.Promise(^ec.Resolved_Text_Editor_Model) {
	s := cast(^Text_Resolver)data
	s.last_document += 1
	uri := base.Uri{scheme = base.SCHEMAS_IN_MEMORY, path = fmt.tprintf("/document-%d", s.last_document)}
	model := ec.model_service_create_model(s.w.editor_services.models, value, language_selection, uri)
	r := new(Reference, wb_heap())
	r.window = s.w.id
	r.promise = base.promise_create(^ec.Resolved_Text_Editor_Model, reference_destroy)
	result := base.promise_retain(r.promise)
	r.provided = provided_create(s, model)
	r.provided.refs = 1
	reference_ready(r, model, false)
	return result
}

// ---------------------------------------------------------------------------------------------------------------------
// eb.Bulk_Edit_Service. Rename and code actions carry edits of language servers, which are untrusted, so nothing is applied here:
// editor_lsp checks the targets against the folders of the workspace, asks, and applies. This part only connects it to the documents
// and editors of the window.

Bulk_Edits :: struct {
	using service: eb.Bulk_Edit_Service,
	w:             ^Workbench,
	files:         ^Text_Files,
	resolver:      ^Text_Resolver,
	documents:     ^editor_lsp.Closed_Documents,
	edits:         ^editor_lsp.Workspace_Edit_Service,
	preview:       eb.Bulk_Edit_Preview_Handler,
}

// For the server pool of the window, which must use the same one. See connect_language_servers.
workspace_edit_service_of :: proc(w: ^Workbench) -> ^editor_lsp.Workspace_Edit_Service {return editors_of(w).bulk_edits.edits}

@(private)
bulk_edits_create :: proc(w: ^Workbench, files: ^Text_Files, resolver: ^Text_Resolver) -> ^Bulk_Edits {
	s := new(Bulk_Edits, wb_heap())
	s.w, s.files, s.resolver = w, files, resolver
	s.documents = editor_lsp.closed_documents_create(w.editor_services.models, w.services.files)
	s.documents.save_open = {data = s, save = save_edited_document}
	access := editor_lsp.Document_Access {
		data = s,
		open = open_for_edit,
		save = proc(data: rawptr, model: ^ec.Text_Model) -> ^base.Promise(struct{}) {
			return editor_lsp.closed_documents_save((cast(^Bulk_Edits)data).documents, model)
		},
	}
	s.edits = editor_lsp.workspace_edit_service_create(w.services, w.editor_services.models, access, {
		confirm         = editor_lsp.edit_confirm_with_dialog(w.services), // without a dialog service it refuses
		data            = s,
		apply_in_editor = apply_in_editor,
		get_selections  = proc(data: rawptr, model: ^ec.Text_Model, allocator: runtime.Allocator) -> []ec.Selection {
			return slice.clone(cursors_of((cast(^Bulk_Edits)data).w, model), allocator)
		},
		snippet_to_text = proc(_: rawptr, snippet: string16, allocator: runtime.Allocator) -> string16 {
			return contrib.snippet_marker_to_string(contrib.snippet_parser_parse(snippet, allocator = context.temp_allocator), allocator)
		},
	})
	s.service = {
		data = s,
		has_preview_handler = proc(data: rawptr) -> bool {return editor_lsp.workspace_edit_service_has_preview_handler((cast(^Bulk_Edits)data).edits)},
		set_preview_handler = proc(data: rawptr, handler: eb.Bulk_Edit_Preview_Handler) -> base.Disposable {
			s := cast(^Bulk_Edits)data
			s.preview = handler
			return editor_lsp.workspace_edit_service_set_preview_handler(s.edits, {s, proc(data: rawptr, edits: []ec.Workspace_Edit_Entry, o: editor_lsp.Edit_Options) -> ^base.Promise([]ec.Workspace_Edit_Entry) {
				s := cast(^Bulk_Edits)data
				return s.preview.call(s.preview.data, edits, {
					progress = o.progress, token = o.token, show_preview = o.show_preview, label = o.label, code = o.code, quotable_label = o.quotable_label,
					undo_redo_source = o.undo_redo_source, undo_redo_group_id = o.undo_redo_group_id, undo_stop_before = o.undo_stop_before,
					undo_stop_after = o.undo_stop_after, confirm_before_undo = o.confirm_before_undo, respect_auto_save_config = o.respect_auto_save_config, reason = o.reason,
				})
			}})
		},
		apply = proc(data: rawptr, edits: []ec.Workspace_Edit_Entry, options: eb.Bulk_Edit_Options) -> ^base.Promise(eb.Bulk_Edit_Result) {
			return bulk_result(editor_lsp.workspace_edit_service_apply((cast(^Bulk_Edits)data).edits, edits, edit_options(options)))
		},
		apply_sequence = proc(data: rawptr, steps: []eb.Bulk_Edit_Step, options: eb.Bulk_Edit_Options) -> ^base.Promise(eb.Bulk_Edit_Result) {
			list := make([]editor_lsp.Edit_Step, len(steps), context.temp_allocator)
			for step, i in steps {
				list[i] = {step.edits, step.undo_stop_before, step.undo_stop_after}
				// Sequences are applied without that question, so such an edit is refused
				for entry in step.edits do if e, ok := entry.(ec.Workspace_Text_Edit); ok && (e.metadata.? or_else {}).needs_confirmation {
					return base.promise_rejected(eb.Bulk_Edit_Result, base.error_create("The edit needs to be confirmed and cannot be applied in steps"))
				}
			}
			return bulk_result(editor_lsp.workspace_edit_service_apply_sequence((cast(^Bulk_Edits)data).edits, list, edit_options(options)))
		},
	}
	platform.services_set(w.services, &s.service)
	platform.services_set(w.services, s.edits)
	return s
}

@(private)
bulk_edits_destroy :: proc(s: ^Bulk_Edits) {
	platform.services_set(s.w.services, (^eb.Bulk_Edit_Service)(nil))
	platform.services_set(s.w.services, (^editor_lsp.Workspace_Edit_Service)(nil))
	editor_lsp.workspace_edit_service_destroy(s.edits)
	editor_lsp.closed_documents_destroy(s.documents)
	free(s, wb_heap())
}

// Lets the servers of the pool take part in saving, and in file operations. Create the pool with workspace_edit_service_of(w). It starts
// no server in an untrusted folder, which it learns from the trust service: without that service it would trust everything.
connect_language_servers :: proc(w: ^Workbench, pool: ^editor_lsp.Server_Pool) -> base.Disposable {
	Connection :: struct {
		pool:  ^editor_lsp.Server_Pool,
		store: base.Disposable_Store,
	}
	assert(w.services.workspace_trust != nil && pool.to.services == w.services, "Language servers need the trust service of the window")
	assert(pool.edits == workspace_edit_service_of(w), "Language servers must use the edit service of the window")
	pool.edits.hooks.files = editor_lsp.server_pool_file_hooks(pool)
	files := editors_of(w).files
	c := new(Connection, wb_heap())
	c.pool, c.store.items.allocator = pool, wb_heap()
	base.store_add(&c.store, text_files_register_save_participant(files, {
		id = "languageServers", order = 400, data = c,
		participate = proc(data: rawptr, _: ^Workbench, file: ^Text_File, reason: Editor_Save_Reason) -> ^base.Promise(struct{}) {
			reasons := [Editor_Save_Reason]lsp.Text_Document_Save_Reason{.Explicit = .Manual, .Auto = .After_Delay, .Focus_Change = .Focus_Out, .Window_Change = .Focus_Out}
			return editor_lsp.server_pool_will_save((cast(^Connection)data).pool, file.model, reasons[reason])
		},
	}))
	base.store_add(&c.store, base.subscribe(&files.on_did_save, c, proc(data: rawptr, e: Text_File_Save_Event) {
		if e.file.model != nil do editor_lsp.server_pool_did_save((cast(^Connection)data).pool, e.file.model)
	}))
	return base.to_disposable(c, proc(data: rawptr) {
		c := cast(^Connection)data
		base.store_destroy(&c.store)
		if c.pool.edits.hooks.files.data == c.pool do c.pool.edits.hooks.files = {}
		free(c, wb_heap())
	})
}

@(private = "file")
edit_options :: proc(o: eb.Bulk_Edit_Options) -> (out: editor_lsp.Edit_Options) {
	out = {
		progress = o.progress, token = o.token, show_preview = o.show_preview, label = o.label, code = o.code, quotable_label = o.quotable_label,
		undo_redo_source = o.undo_redo_source, undo_redo_group_id = o.undo_redo_group_id, undo_stop_before = o.undo_stop_before,
		undo_stop_after = o.undo_stop_after, confirm_before_undo = o.confirm_before_undo, respect_auto_save_config = o.respect_auto_save_config, reason = o.reason,
	}
	if o.editor != nil do if model := eb.code_editor_get_model(o.editor); model != nil do out.origin = model.uri
	return
}

@(private = "file")
bulk_result :: proc(p: ^base.Promise(editor_lsp.Edit_Result)) -> ^base.Promise(eb.Bulk_Edit_Result) {
	defer base.promise_release(p)
	result := base.promise_create(eb.Bulk_Edit_Result, proc(r: eb.Bulk_Edit_Result) {delete(r.aria_summary, wb_heap())})
	_ = base.promise_then(p, base.promise_retain(result), proc(data: rawptr, value: editor_lsp.Edit_Result, err: base.Error) {
		r := cast(^base.Promise(eb.Bulk_Edit_Result))data
		if err != nil do base.promise_reject(r, err)
		else do base.promise_resolve(r, eb.Bulk_Edit_Result{strings.clone(value.aria_summary, wb_heap()), value.is_applied})
		base.promise_release(r)
	}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(eb.Bulk_Edit_Result))data)})
	return result
}

// Files go through Text_Files also when no editor shows them. So the edit sees a file that is read-only or cannot be written without
// loss, and saving it follows the same rules as everywhere.
@(private = "file")
open_for_edit :: proc(data: rawptr, resource: base.Uri) -> ^base.Promise(^ec.Resolved_Text_Editor_Model) {
	s := cast(^Bulk_Edits)data
	if !text_files_can_open(s.files, resource) do return editor_lsp.closed_documents_open(s.documents, resource)
	if resource.scheme == base.SCHEMAS_FILE && text_files_get(s.files, resource) == nil {
		// Without a language no server starts because of the edit. The reference below keeps the document
		f := text_file_acquire(s.files, resource)
		defer text_file_release(f)
		f.for_edit = true
		text_file_set_initial_language(f, ec.PLAINTEXT_LANGUAGE_ID)
		return s.resolver.create_model_reference(s.resolver.service.data, resource)
	}
	return s.resolver.create_model_reference(s.resolver.service.data, resource)
}

@(private = "file")
save_edited_document :: proc(data: rawptr, model: ^ec.Text_Model) -> ^base.Promise(struct{}) {
	s := cast(^Bulk_Edits)data
	f := text_files_get_by_model(s.files, model)
	if f == nil do return base.promise_rejected(struct{}, base.error_create("The document has no file"))
	p := text_file_save(f, {skip_participants = f.for_edit})
	defer base.promise_release(p)
	result := base.promise_create(struct{})
	Saving :: struct {
		file:    ^Text_File,
		promise: ^base.Promise(struct{}),
	}
	_ = base.promise_then(p, new_clone(Saving{text_file_retain(f), base.promise_retain(result)}, wb_heap()), proc(data: rawptr, ok: bool, err: base.Error) {
		self := cast(^Saving)data
		if ok do base.promise_resolve(self.promise, struct{}{})
		else do base.promise_reject(self.promise, err if err != nil else base.error_format(.Error, "'%s' was changed but could not be saved", text_file_name(self.file), allocator = context.temp_allocator))
		base.promise_release(self.promise)
		text_file_release(self.file)
		free(self, wb_heap())
	}, proc(data: rawptr) {
		self := cast(^Saving)data
		base.promise_release(self.promise)
		text_file_release(self.file)
		free(self, wb_heap())
	})
	return result
}

@(private = "file")
apply_in_editor :: proc(data: rawptr, model: ^ec.Text_Model, edits: []ec.Workspace_Text_Edit, reason: ^ec.Text_Model_Edit_Source) -> bool {
	editor := editor_of((cast(^Bulk_Edits)data).w, model)
	if editor == nil || eb.code_editor_get_options(editor).read_only do return false
	has_snippets := false
	for e in edits do has_snippets |= e.insert_as_snippet
	if controller := contrib.snippet_controller2_get(editor); has_snippets && controller != nil {
		list := make([]contrib.Snippet_Edit, len(edits), context.temp_allocator)
		for e, i in edits {
			if e.insert_as_snippet do list[i] = {e.text_edit.range, e.text_edit.text, e.keep_whitespace}
			else do list[i] = {e.text_edit.range, contrib.snippet_parser_escape(e.text_edit.text, context.temp_allocator), true}
		}
		contrib.snippet_controller2_apply(controller, list, {session = {adjust_whitespace = true}, reason = reason})
		return true
	}
	ops := make([dynamic]ec.Identified_Single_Edit_Operation, context.temp_allocator)
	for e in edits {
		text := e.text_edit.text
		if e.insert_as_snippet do text = contrib.snippet_marker_to_string(contrib.snippet_parser_parse(text, allocator = context.temp_allocator), context.temp_allocator)
		if ec.range_is_empty(e.text_edit.range) && len(text) == 0 do continue
		append(&ops, ec.Identified_Single_Edit_Operation{operation = ec.edit_operation_replace_move(e.text_edit.range, text)})
	}
	return len(ops) == 0 || eb.code_editor_execute_edits(editor, reason if reason != nil else ec.edit_sources_unknown("bulkEdit"), ops[:])
}

@(private = "file")
overlaps :: proc(ops: []ec.Identified_Single_Edit_Operation) -> bool {
	before :: proc(a, b: ec.Range) -> bool {
		return a.end_line_number < b.start_line_number || a.end_line_number == b.start_line_number && a.end_column <= b.start_column
	}
	if len(ops) > 2000 do return false // the model checks again
	for a, i in ops do for b in ops[i + 1:] do if !before(a.range, b.range) && !before(b.range, a.range) do return true
	return false
}

// The selections of an editor that shows the model, in the temp allocator.
@(private = "file")
cursors_of :: proc(w: ^Workbench, model: ^ec.Text_Model) -> []ec.Selection {
	for editor in eb.code_editor_service_list_code_editors(w.editor_services.code_editors) {
		if eb.code_editor_get_model(editor) == model do return eb.code_editor_get_selections(editor, context.temp_allocator)
	}
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// What happens to a document before it is saved

@(private)
register_builtin_save_participants :: proc(files: ^Text_Files, store: ^base.Disposable_Store) {
	base.store_add(store, text_files_register_save_participant(files, {id = "format", order = 100, participate = format_on_save}))
	base.store_add(store, text_files_register_save_participant(files, {id = "trimTrailingWhitespace", order = 200, participate = trim_on_save}))
	base.store_add(store, text_files_register_save_participant(files, {id = "finalNewline", order = 300, participate = newlines_on_save}))
}

@(private = "file")
editor_of :: proc(w: ^Workbench, model: ^ec.Text_Model) -> ^eb.Code_Editor {
	found: ^eb.Code_Editor
	for editor in eb.code_editor_service_list_code_editors(w.editor_services.code_editors) {
		if eb.code_editor_get_model(editor) != model || editor.is_simple_widget do continue
		if eb.code_editor_has_text_focus(editor) do return editor
		found = editor
	}
	return found
}

@(private = "file")
Format_On_Save :: struct {
	file:    ^Text_File,
	version: int,
	promise: ^base.Promise(struct{}),
	source:  ^base.Cancellation_Token_Source,
}

@(private = "file")
format_end :: proc(f: ^Format_On_Save) {
	base.promise_resolve(f.promise, struct{}{})
	f.promise.cancel = nil
	base.promise_release(f.promise)
	base.cancellation_token_source_destroy(f.source)
	text_file_release(f.file)
	free(f, wb_heap())
}

// Uses the first formatter of the language, or the one that `editor.defaultFormatter` names. Not for auto save after a delay, which
// would change the text under the user's hands.
@(private = "file")
format_on_save :: proc(_: rawptr, w: ^Workbench, file: ^Text_File, reason: Editor_Save_Reason) -> ^base.Promise(struct{}) {
	if reason == .Auto || !text_file_setting_bool(file, "editor.formatOnSave") do return nil
	model := file.model
	providers := ec.language_feature_registry_ordered(&w.editor_services.language_features.document_formatting_edit_provider, model, false, context.temp_allocator)
	if len(providers) == 0 do return nil
	provider := providers[0]
	if wanted := text_file_setting_string(file, "editor.defaultFormatter"); wanted != "" {
		for p in providers do if p.extension_id == wanted do provider = p
	}
	f := new(Format_On_Save, wb_heap())
	f.file, f.version, f.promise = text_file_retain(file), ec.text_model_get_version_id(model), base.promise_create(struct{})
	f.source = base.cancellation_token_source_create()
	f.promise.cancel_data, f.promise.cancel = f, proc(data: rawptr) {
		base.cancellation_token_source_cancel((cast(^Format_On_Save)data).source)
	}
	result := base.promise_retain(f.promise)
	p := provider.provide_document_formatting_edits(provider.data, model, ec.text_model_get_formatting_options(model), base.cancellation_token_source_token(f.source))
	if p == nil {
		format_end(f)
		return result
	}
	defer base.promise_release(p)
	_ = base.promise_then(p, f, proc(data: rawptr, edits: []ec.Languages_Text_Edit, err: base.Error) {
		f := cast(^Format_On_Save)data
		model := f.file.model
		cancelled := base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(f.source))
		if err != nil || cancelled || model == nil || len(edits) == 0 || ec.text_model_get_version_id(model) != f.version {
			format_end(f)
			return
		}
		minimal := ec.editor_worker_compute_more_minimal_edits(model, edits)
		defer base.promise_release(minimal)
		_ = base.promise_then(minimal, f, proc(data: rawptr, edits: []ec.Languages_Text_Edit, err: base.Error) {
			f := cast(^Format_On_Save)data
			defer format_end(f)
			model := f.file.model
			cancelled := base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(f.source))
			if err != nil || cancelled || model == nil || ec.text_model_get_version_id(model) != f.version do return
			ops := make([dynamic]ec.Identified_Single_Edit_Operation, context.temp_allocator)
			eol: Maybe(ec.End_Of_Line_Sequence)
			for e in edits {
				if e.eol != nil do eol = e.eol
				if ec.range_is_empty(e.range) && len(e.text) == 0 do continue
				append(&ops, ec.Identified_Single_Edit_Operation{operation = ec.languages_text_edit_as_edit_operation(e)})
			}
			if overlaps(ops[:]) do return
			ec.text_model_push_stack_element(model)
			if len(ops) > 0 do delete(ec.text_model_push_edit_operations(model, cursors_of(f.file.files.w, model), ops[:], {}, nil, ec.edit_sources_unknown("formatOnSave")))
			if e, ok := eol.?; ok do ec.text_model_push_eol(model, e)
			ec.text_model_push_stack_element(model)
		}, proc(data: rawptr) {format_end(cast(^Format_On_Save)data)})
	}, proc(data: rawptr) {format_end(cast(^Format_On_Save)data)})
	return result
}

@(private = "file")
trim_on_save :: proc(_: rawptr, w: ^Workbench, file: ^Text_File, reason: Editor_Save_Reason) -> ^base.Promise(struct{}) {
	if !text_file_setting_bool(file, "files.trimTrailingWhitespace") do return nil
	model := file.model
	selections := cursors_of(w, model)
	cursors := make([dynamic]ec.Position, context.temp_allocator)
	// If this is auto save, whitespace before a cursor stays, because the user is still typing there
	if editor := editor_of(w, model); editor != nil && reason == .Auto {
		for s in selections do append(&cursors, ec.Position{s.position_line_number, s.position_column})
	}
	ops := ec.trim_trailing_whitespace(model, cursors[:], text_file_setting_bool(file, "files.trimTrailingWhitespaceInRegexAndStrings", true), context.temp_allocator)
	apply_save_edits(model, selections, ops)
	return nil
}

@(private = "file")
newlines_on_save :: proc(_: rawptr, w: ^Workbench, file: ^Text_File, reason: Editor_Save_Reason) -> ^base.Promise(struct{}) {
	model := file.model
	lines := ec.text_model_get_line_count(model)
	last_is_empty := ec.text_model_get_line_length(model, lines) == 0
	selections := cursors_of(w, model)
	if text_file_setting_bool(file, "files.insertFinalNewline") && !last_is_empty {
		op := ec.edit_operation_insert({lines, ec.text_model_get_line_max_column(model, lines)}, ec.text_model_get_eol(model))
		apply_save_edits(model, selections, {op})
		return nil
	}
	if text_file_setting_bool(file, "files.trimFinalNewlines") && lines > 2 && last_is_empty {
		first := lines // of the empty lines at the end
		for first > 1 && ec.text_model_get_line_length(model, first - 1) == 0 do first -= 1
		if reason == .Auto do for s in selections do first = max(first, min(s.position_line_number, lines))
		if first < lines do apply_save_edits(model, selections, {ec.edit_operation_delete({first, 1, lines, 1})})
	}
	return nil
}

@(private = "file")
apply_save_edits :: proc(model: ^ec.Text_Model, selections: []ec.Selection, edits: []ec.Single_Edit_Operation) {
	if len(edits) == 0 do return
	ops := make([]ec.Identified_Single_Edit_Operation, len(edits), context.temp_allocator)
	for e, i in edits do ops[i] = {operation = e}
	delete(ec.text_model_push_edit_operations(model, selections, ops, {}))
}
