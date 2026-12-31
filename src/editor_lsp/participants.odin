// Ported from vscode/src/vs/workbench/api/browser/mainThreadSaveParticipant.ts and mainThreadFileSystemEventService.ts (MIT)
// Lets the language servers take part in saving documents and in operations on files. A server that fails or takes too long never
// stops the user: it is only logged.
package editor_lsp

import "base:runtime"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"
import "hc:platform"

@(private = "file")
SAVE_TIMEOUT_MS :: 1750
@(private = "file")
FILES_PARTICIPANTS_TIMEOUT :: "files.participants.timeout"
@(private = "file")
DEFAULT_FILE_TIMEOUT_MS :: 60_000

@(private = "file")
Participation :: struct {
	using queue: Step_Queue,
	life:        ^Pool_Life,
	arena:       runtime.Arena,
	token:       base.Cancellation_Token,
	out:         ^base.Promise(struct{}),
	// Saving
	uri:         base.Uri,
	// File operations
	group_id:    int,
	kind:        Disk_Operation_Kind,
	operations:  []lsp.File_Operation,
	asked:  []Server_Key,
}

// A server may be gone, and its memory used again, before its turn comes.
@(private = "file")
Server_Key :: struct {
	server: ^Pool_Server,
	client: ^lsp.Client,
}

@(private = "file")
participation_create :: proc(p: ^Server_Pool, token: base.Cancellation_Token) -> ^Participation {
	r := new(Participation, heap())
	steps_init(r, participation_finish)
	r.life = pool_life_retain(p.life)
	r.arena.backing_allocator = heap()
	r.token = base.cancellation_token_retain(token)
	r.out = base.promise_create(struct{})
	return r
}

@(private = "file")
participation_finish :: proc(q: ^Step_Queue) {
	r := cast(^Participation)q
	if p := r.life.pool; p != nil && r.group_id != 0 {
		for id, i in p.asking do if id == r.group_id {
			unordered_remove(&p.asking, i)
			break
		}
	}
	base.promise_resolve(r.out, struct{}{})
	base.promise_release(r.out)
	base.cancellation_token_release(r.token)
	pool_life_release(r.life)
	runtime.arena_destroy(&r.arena)
	steps_destroy(r)
	free(r, heap())
}

@(private = "file")
is_over :: proc(r: ^Participation) -> bool {
	return r.life.pool == nil || base.cancellation_token_is_cancellation_requested(r.token)
}

@(private = "file")
log_failure :: proc(waited: ^base.Promise_Header) -> bool {
	if waited == nil || waited.status != .Rejected do return false
	if !base.is_cancellation_error(waited.error) do base.on_unexpected_error(waited.error)
	return true
}

// Ends a chain of steps whose errors do not matter.
@(private = "file")
step_ignore :: proc(_: ^Step_Queue, _: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	log_failure(waited)
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Saving

// Call it before a document is written and wait for the promise: the server may change the text first, for example to format it.
// It never rejects. nil: there is nothing to wait for.
server_pool_will_save :: proc(p: ^Server_Pool, model: ^ec.Text_Model, reason: lsp.Text_Document_Save_Reason, token: base.Cancellation_Token = nil) -> ^base.Promise(struct{}) {
	d := p.documents[model]
	if d == nil || d.server == nil do return nil
	document := pool_document_get(d)
	if document == nil || !document.is_open do return nil
	lsp.document_will_save(document, reason)
	answer := lsp.document_will_save_wait_until(document, reason, {token = token, timeout_ms = SAVE_TIMEOUT_MS})
	if answer == nil do return nil

	r := participation_create(p, token)
	r.uri = base.uri_clone(model.uri, runtime.arena_allocator(&r.arena))
	out := base.promise_retain(r.out)
	q := query_create(d.server.features.own, document, token)
	converted := query_convert(q, answer, Converted_Edit, proc(q: ^Query, edits: Maybe([]lsp.Text_Edit)) -> Converted_Edit {
		current := query_model(q)
		// The user went on typing: the edits are about another text.
		if current == nil || ec.text_model_get_version_id(current) != q.version do return {}
		list := text_edits_from_lsp(q, edits)
		entries := make([]ec.Workspace_Edit_Entry, len(list), q.allocator)
		for edit, i in list do entries[i] = ec.Workspace_Text_Edit{resource = q.resource, text_edit = edit, version_id = q.version}
		return {entries, false}
	}, .Empty_If_Modified)
	steps_push(r, step_ignore, nil, true)
	steps_push(r, step_apply_save_edits, nil, true)
	steps_push(r, step_wait_for, converted)
	steps_start(r)
	return out
}

@(private = "file")
step_wait_for :: proc(_: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	return cast(^base.Promise_Header)data
}

@(private = "file")
step_apply_save_edits :: proc(q: ^Step_Queue, _: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := cast(^Participation)q
	if log_failure(waited) || is_over(r) do return nil
	converted := waited_value(waited, Converted_Edit)
	if len(converted.edits) == 0 do return nil
	return workspace_edit_service_apply(r.life.pool.edits, converted.edits, {origin = r.uri, label = "Save", token = r.token})
}

// Call it after a document was written.
server_pool_did_save :: proc(p: ^Server_Pool, model: ^ec.Text_Model) {
	d := p.documents[model]
	if d == nil do return
	if document := pool_document_get(d); document != nil do lsp.document_did_save(document)
}

// ---------------------------------------------------------------------------------------------------------------------
// File operations

// For Edit_Hooks.files. The application uses them for its own file operations as well: `will_change` before it touches the disk,
// `did_change` after.
server_pool_file_hooks :: proc(p: ^Server_Pool) -> Disk_Operation_Hooks {
	return {p, will_change_files, did_change_files}
}

@(private = "file")
file_operations :: proc(event: Disk_Operations_Event, allocator: runtime.Allocator) -> []lsp.File_Operation {
	result := make([]lsp.File_Operation, len(event.operations), allocator)
	for operation, i in event.operations {
		// For a server, a copy is a new file.
		uri := operation.new_uri if operation.kind == .Copy else operation.uri
		result[i] = {uri = base.uri_clone(uri, allocator), is_folder = operation.is_folder}
		if operation.kind == .Rename do result[i].new_uri = base.uri_clone(operation.new_uri, allocator)
	}
	return result
}

@(private = "file")
will_change_files :: proc(data: rawptr, event: Disk_Operations_Event) -> ^base.Promise(struct{}) {
	p := cast(^Server_Pool)data
	// The undo step already contains what the servers changed.
	if event.is_undoing || len(p.servers) == 0 || len(event.operations) == 0 do return nil
	// An answer may move files too. Servers are not asked about those, or it might never end.
	for id in p.asking do if id == event.undo_redo_group_id do return nil

	r := participation_create(p, event.token)
	allocator := runtime.arena_allocator(&r.arena)
	r.kind = event.kind
	r.operations = file_operations(event, allocator)
	r.group_id = event.undo_redo_group_id
	if r.group_id != 0 do append(&p.asking, r.group_id)
	r.asked = make([]Server_Key, len(p.servers), allocator)
	for s, i in p.servers do r.asked[i] = {s, s.client}
	out := base.promise_retain(r.out)
	for i := len(r.asked) - 1; i >= 0; i -= 1 do steps_push(r, step_ask_server, &r.asked[i], true)
	steps_start(r)
	return out
}

@(private = "file")
find_pool_server :: proc(r: ^Participation, key: ^Server_Key) -> ^Pool_Server {
	for s in r.life.pool.servers do if s == key.server && s.client == key.client do return s
	return nil
}

@(private = "file")
step_ask_server :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := cast(^Participation)q
	log_failure(waited)
	if is_over(r) do return nil
	key := cast(^Server_Key)data
	s := find_pool_server(r, key)
	if s == nil do return nil
	configuration := r.life.pool.to.services.configuration
	timeout: f64 = DEFAULT_FILE_TIMEOUT_MS
	if configuration != nil do timeout = platform.configuration_service_get_number(configuration, FILES_PARTICIPANTS_TIMEOUT, DEFAULT_FILE_TIMEOUT_MS)
	if timeout <= 0 do return nil // the user has turned it off
	options := lsp.Request_Options{r.token, timeout}
	answer: ^base.Promise(Maybe(lsp.Workspace_Edit))
	switch r.kind {
	case .Create, .Copy: answer = lsp.client_will_create_files(s.client, r.operations, options)
	case .Rename: answer = lsp.client_will_rename_files(s.client, r.operations, options)
	case .Delete: answer = lsp.client_will_delete_files(s.client, r.operations, options)
	}
	if answer == nil do return nil
	steps_push(q, step_ignore, nil, true)
	steps_push(q, step_apply_file_edits, nil, true)
	steps_push(q, step_convert_file_edits, key, true)
	return answer
}

@(private = "file")
step_convert_file_edits :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := cast(^Participation)q
	if log_failure(waited) || is_over(r) do return nil
	edit, ok := waited_value(waited, Maybe(lsp.Workspace_Edit)).?
	s := find_pool_server(r, cast(^Server_Key)data)
	if !ok || s == nil do return nil
	return convert_workspace_edit(s.features, edit, r.token)
}

@(private = "file")
step_apply_file_edits :: proc(q: ^Step_Queue, _: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := cast(^Participation)q
	if log_failure(waited) || waited == nil || is_over(r) do return nil
	converted := waited_value(waited, Converted_Edit)
	if converted.is_malformed {
		base.on_unexpected_error(base.error_create(MALFORMED_EDIT))
		return nil
	}
	if len(converted.edits) == 0 do return nil
	return workspace_edit_service_apply(r.life.pool.edits, converted.edits, {
		undo_redo_group_id       = r.group_id,
		token                    = r.token,
		respect_auto_save_config = true,
	})
}

@(private = "file")
did_change_files :: proc(data: rawptr, event: Disk_Operations_Event) {
	p := cast(^Server_Pool)data
	arena := runtime.Arena{backing_allocator = heap()}
	defer runtime.arena_destroy(&arena)
	operations := file_operations(event, runtime.arena_allocator(&arena))
	for s in p.servers do switch event.kind {
	case .Create, .Copy: lsp.client_did_create_files(s.client, operations)
	case .Rename: lsp.client_did_rename_files(s.client, operations)
	case .Delete: lsp.client_did_delete_files(s.client, operations)
	}
}
