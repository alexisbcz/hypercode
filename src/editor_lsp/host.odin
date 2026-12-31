// Ported from vscode/src/vs/workbench/api/browser/mainThreadProgress.ts and mainThreadMessageService.ts (MIT)
// What a language server asks of the editor: messages, progress, showing documents, applying edits, settings. The server is
// untrusted: messages are plain text, and nothing opens outside of the editor without a question.
package editor_lsp

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"
import "hc:platform"

// Work that the server reports. Owned by the host; valid until on_did_change_progress fires without it.
Server_Work :: struct {
	token:       lsp.Int_Or_String, // owned
	title:       string, // owned
	message:     string, // owned
	percentage:  Maybe(int),
	cancellable: bool,
}

@(private = "file")
Work_Item :: struct {
	using work: Server_Work,
	host:       ^Host, // nil once the work has ended
	refs:       int,
	done:       ^base.Promise(struct{}),
	reporter:   Maybe(platform.Progress_Reporter), // until `done` settles
	reported:   int, // percent
}

@(private = "file")
Host_Life :: struct {
	refs: int,
	host: ^Host, // nil = destroyed
}

// The editor's side of one client.
Host :: struct {
	services: ^platform.Services,
	edits:    ^Workspace_Edit_Service,
	client:   ^lsp.Client, // both are set by host_attach
	features: ^Features,
	name:     string, // of the server; owned
	life:     ^Host_Life,
	work:     [dynamic]^Work_Item,
	store:    base.Disposable_Store,
	on_did_change_progress: base.Emitter(struct{}),
}

// `services` and `edits` are borrowed. Of the services, those that are missing are not used. First create the host, then the
// client with host_client_host, then its Features, then call host_attach.
host_create :: proc(name: string, services: ^platform.Services, edits: ^Workspace_Edit_Service) -> ^Host {
	h := new(Host, heap())
	h.services, h.edits = services, edits
	h.name = strings.clone(name, heap())
	h.work.allocator = heap()
	h.life = new(Host_Life, heap())
	h.life^ = {1, h}
	return h
}

host_attach :: proc(h: ^Host, client: ^lsp.Client, features: ^Features) {
	h.client, h.features = client, features
	context.allocator = heap()
	base.store_add(&h.store, base.subscribe(&client.on_did_progress, h, on_did_progress))
	base.store_add(&h.store, base.subscribe(&client.on_did_change_state, h, proc(data: rawptr, state: lsp.Client_State) {
		if state != .Running do end_all_work(cast(^Host)data) // nobody will report the end
	}))
}

// Destroy it before its Features and client. Questions that are still open have no effect any more.
host_destroy :: proc(h: ^Host) {
	if h == nil do return
	base.store_destroy(&h.store)
	h.life.host = nil
	host_life_release(h.life)
	for len(h.work) > 0 do end_work(h, h.work[0], false)
	delete(h.work)
	base.emitter_destroy(&h.on_did_change_progress)
	delete(h.name, heap())
	free(h, heap())
}

host_client_host :: proc(h: ^Host) -> lsp.Client_Host {
	return {
		data                 = h,
		show_message         = show_message,
		show_message_request = show_message_request,
		show_document        = show_document,
		apply_workspace_edit = apply_server_edit,
		telemetry            = proc(_: rawptr, _: ^lsp.Client, _: base.Js_Value) {}, // Hypercode collects none
	}
}

@(private = "file")
host_life_retain :: proc(l: ^Host_Life) -> ^Host_Life {
	l.refs += 1
	return l
}

@(private = "file")
host_life_release :: proc(l: ^Host_Life) {
	l.refs -= 1
	if l.refs == 0 do free(l, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Messages

@(private = "file")
severity_of :: proc(type: lsp.Message_Type) -> base.Severity {
	switch type {
	case .Error: return .Error
	case .Warning: return .Warning
	case .Info, .Log, .Debug: return .Info
	}
	return .Info
}

// The client has logged it already.
@(private = "file")
show_message :: proc(data: rawptr, _: ^lsp.Client, type: lsp.Message_Type, message: string) {
	h := cast(^Host)data
	if service := h.services.notification; service != nil && type != .Log && type != .Debug {
		service.notify(service.data, {
			severity = severity_of(type),
			message  = message,
			source   = platform.Notification_Source{h.name, h.name},
		})
	}
}

@(private = "file")
Message_Question :: struct {
	out:     ^base.Promise(Maybe(lsp.Message_Action_Item)),
	choices: []Message_Choice,
	refs:    int,
}

@(private = "file")
Message_Choice :: struct {
	question: ^Message_Question,
	title:    string, // owned
}

@(private = "file")
question_release :: proc(q: ^Message_Question) {
	q.refs -= 1
	if q.refs > 0 do return
	question_answer(q, nil)
	base.promise_release(q.out)
	for choice in q.choices do delete(choice.title, heap())
	delete(q.choices, heap())
	free(q, heap())
}

@(private = "file")
question_answer :: proc(q: ^Message_Question, choice: ^Message_Choice) {
	if q.out.status != .Pending do return
	if choice == nil {
		base.promise_resolve(q.out, nil)
		return
	}
	base.promise_resolve(q.out, lsp.Message_Action_Item{title = strings.clone(choice.title, heap())})
}

// If the server gives up the question, the notification stays until the user closes it; its answer is then dropped by the client.
@(private = "file")
show_message_request :: proc(data: rawptr, client: ^lsp.Client, params: ^lsp.Show_Message_Request_Params, _: base.Cancellation_Token) -> ^base.Promise(Maybe(lsp.Message_Action_Item)) {
	h := cast(^Host)data
	actions := params.actions.? or_else nil
	service := h.services.notification
	if service == nil || len(actions) == 0 {
		show_message(data, client, params.type, params.message)
		return base.promise_resolved(Maybe(lsp.Message_Action_Item)(nil))
	}
	q := new(Message_Question, heap())
	q.refs = 1
	q.out = base.promise_create(Maybe(lsp.Message_Action_Item), proc(value: Maybe(lsp.Message_Action_Item)) {
		if item, ok := value.?; ok do delete(item.title, heap())
	})
	q.choices = make([]Message_Choice, len(actions), heap())
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	choices := make([]platform.Prompt_Choice, len(actions), context.temp_allocator)
	for action, i in actions {
		q.choices[i] = {q, strings.clone(action.title, heap())}
		choices[i] = {label = q.choices[i].title, data = &q.choices[i], run = proc(choice_data: rawptr) {
			choice := cast(^Message_Choice)choice_data
			question_answer(choice.question, choice)
		}}
	}
	out := base.promise_retain(q.out)
	message := fmt.tprintf("%s: %s", h.name, params.message)
	service.prompt(service.data, severity_of(params.type), message, choices, {sticky = true, data = q, on_cancel = proc(question: rawptr) {
		question_answer(cast(^Message_Question)question, nil)
	}}, q, proc(question: rawptr) {question_release(cast(^Message_Question)question)})
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Showing documents

@(private = "file")
Show_Run :: struct {
	life:       ^Host_Life,
	arena:      runtime.Arena,
	uri:        base.Uri,
	take_focus: bool,
	options:    platform.Text_Editor_Options,
	out:        ^base.Promise(lsp.Show_Document_Result),
}

@(private = "file")
show_finish :: proc(r: ^Show_Run, success: bool) {
	base.promise_resolve(r.out, lsp.Show_Document_Result{success})
	base.promise_release(r.out)
	host_life_release(r.life)
	runtime.arena_destroy(&r.arena)
	free(r, heap())
}

@(private = "file")
show_document :: proc(data: rawptr, _: ^lsp.Client, params: ^lsp.Show_Document_Params, token: base.Cancellation_Token) -> ^base.Promise(lsp.Show_Document_Result) {
	h := cast(^Host)data
	if h.services.opener == nil do return base.promise_resolved(lsp.Show_Document_Result{false})
	r := new(Show_Run, heap())
	r.arena.backing_allocator = heap()
	uri, ok := parse_uri(params.uri, runtime.arena_allocator(&r.arena))
	// Links to commands and to internals of the editor are not for servers.
	if !ok || uri.scheme == "command" || uri.scheme == base.SCHEMAS_INTERNAL {
		runtime.arena_destroy(&r.arena)
		free(r, heap())
		return base.promise_resolved(lsp.Show_Document_Result{false})
	}
	r.uri = uri
	r.life = host_life_retain(h.life)
	r.take_focus = params.take_focus.? or_else false
	r.out = base.promise_create(lsp.Show_Document_Result)
	out := base.promise_retain(r.out)

	is_document := uri.scheme == base.SCHEMAS_FILE || uri.scheme == base.SCHEMAS_UNTITLED
	if h.edits != nil && ec.model_service_get_model(h.edits.models, uri) != nil do is_document = true
	if (params.external.? or_else false) || !is_document {
		show_externally(h, r)
		return out
	}
	range, has_range := params.selection.?
	if !has_range || h.features == nil {
		show_in_editor(h, r, nil)
		return out
	}
	// The server counts in its own encoding.
	q := query_create(h.features.own, nil, token)
	location := lsp.Location{uri = clone_into(params.uri, q.allocator), range = range}
	p := query_convert(q, base.promise_resolved(location), ec.Location, proc(q: ^Query, answer: lsp.Location) -> ec.Location {
		result, _ := location_from_lsp(q, answer)
		return result
	}, .Empty_If_Modified)
	defer base.promise_release(p)
	_ = base.promise_then(p, r, proc(run_data: rawptr, location: ec.Location, err: base.Error) {
		run := cast(^Show_Run)run_data
		if run.life.host == nil do show_finish(run, false)
		else do show_in_editor(run.life.host, run, nil if err != nil || location.range == {} else location.range)
	}, proc(run_data: rawptr) {show_finish(cast(^Show_Run)run_data, false)})
	return out
}

@(private = "file")
clone_into :: proc(text: string, allocator: runtime.Allocator) -> string {
	return strings.clone(text, allocator)
}

@(private = "file")
wait_for_opener :: proc(r: ^Show_Run, opened: ^base.Promise(bool)) {
	defer base.promise_release(opened)
	_ = base.promise_then(opened, r, proc(data: rawptr, success: bool, err: base.Error) {
		if err != nil do base.on_unexpected_error(err)
		show_finish(cast(^Show_Run)data, err == nil && success)
	}, proc(data: rawptr) {show_finish(cast(^Show_Run)data, false)})
}

@(private = "file")
show_in_editor :: proc(h: ^Host, r: ^Show_Run, range: Maybe(ec.Range)) {
	if selection, ok := range.?; ok {
		r.options.selection = platform.Text_Editor_Selection{selection.start_line_number, selection.start_column, selection.end_line_number, selection.end_column}
	}
	r.options.preserve_focus = !r.take_focus
	wait_for_opener(r, platform.opener_service_open(h.services.opener, r.uri, {editor_options = &r.options, allow_commands = false}))
}

@(private = "file")
show_externally :: proc(h: ^Host, r: ^Show_Run) {
	dialog := h.services.dialog
	if dialog == nil {
		show_finish(r, false)
		return
	}
	allocator := runtime.arena_allocator(&r.arena)
	asked := dialog.confirm(dialog.data, {
		base_options = {
			type    = .Warning,
			message = fmt.aprintf("%s wants to open a link outside of the editor", h.name, allocator = allocator),
			detail  = base.uri_to_string(r.uri, allocator = allocator),
		},
		primary_button = "Open",
	})
	defer base.promise_release(asked)
	_ = base.promise_then(asked, r, proc(data: rawptr, result: platform.Confirmation_Result, err: base.Error) {
		run := cast(^Show_Run)data
		if err != nil || !result.confirmed || run.life.host == nil {
			show_finish(run, false)
			return
		}
		opener := run.life.host.services.opener
		wait_for_opener(run, platform.opener_service_open(opener, run.uri, {open_external = true, allow_commands = false, skip_validation = true}))
	}, proc(data: rawptr) {show_finish(cast(^Show_Run)data, false)})
}

// ---------------------------------------------------------------------------------------------------------------------
// Edits

@(private = "file")
Edit_Request :: struct {
	using queue: Step_Queue,
	life:        ^Host_Life,
	token:       base.Cancellation_Token,
	label:       string, // owned
	edit:        lsp.Workspace_Edit, // borrowed until `out` settles
	is_empty:    bool,
	applied:     bool,
	out:         ^base.Promise(lsp.Apply_Workspace_Edit_Result),
}

@(private = "file")
apply_server_edit :: proc(data: rawptr, _: ^lsp.Client, params: ^lsp.Apply_Workspace_Edit_Params, token: base.Cancellation_Token) -> ^base.Promise(lsp.Apply_Workspace_Edit_Result) {
	h := cast(^Host)data
	r := new(Edit_Request, heap())
	steps_init(r, edit_request_finish)
	r.life = host_life_retain(h.life)
	r.token = base.cancellation_token_retain(token)
	r.label = strings.clone(params.label.? or_else "", heap())
	r.edit = params.edit
	r.out = base.promise_create(lsp.Apply_Workspace_Edit_Result, proc(result: lsp.Apply_Workspace_Edit_Result) {
		delete(result.failure_reason.? or_else "", heap())
	})
	out := base.promise_retain(r.out)
	steps_push(r, step_edit_applied)
	steps_push(r, step_edit_converted)
	steps_push(r, step_convert_edit)
	steps_start(r)
	return out
}

@(private = "file")
edit_request_host :: proc(r: ^Edit_Request) -> ^Host {
	h := r.life.host
	if h == nil || h.features == nil || h.edits == nil {
		steps_fail(r, base.error_create("The editor cannot apply edits now"))
		return nil
	}
	return h
}

@(private = "file")
step_convert_edit :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := cast(^Edit_Request)q
	h := edit_request_host(r)
	return convert_workspace_edit(h.features, r.edit, r.token) if h != nil else nil
}

@(private = "file")
step_edit_converted :: proc(q: ^Step_Queue, _: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := cast(^Edit_Request)q
	h := edit_request_host(r)
	if h == nil do return nil
	converted := waited_value(waited, Converted_Edit)
	if converted.is_malformed {
		steps_fail(q, base.error_create(MALFORMED_EDIT))
		return nil
	}
	r.is_empty = len(converted.edits) == 0
	return workspace_edit_service_apply(h.edits, converted.edits, {label = r.label, token = r.token, respect_auto_save_config = true})
}

@(private = "file")
step_edit_applied :: proc(q: ^Step_Queue, _: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := cast(^Edit_Request)q
	if waited != nil do r.applied = r.is_empty || waited_value(waited, Edit_Result).is_applied
	return nil
}

@(private = "file")
edit_request_finish :: proc(q: ^Step_Queue) {
	r := cast(^Edit_Request)q
	result := lsp.Apply_Workspace_Edit_Result{applied = r.applied}
	if err, failed := r.err.?; failed {
		result.applied = false
		message := "The edit was cancelled" if base.is_cancellation_error(r.err) else err.message
		result.failure_reason = strings.clone(message, heap())
	}
	base.promise_resolve(r.out, result)
	base.promise_release(r.out)
	base.cancellation_token_release(r.token)
	host_life_release(r.life)
	delete(r.label, heap())
	steps_destroy(r)
	free(r, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Progress

// Borrowed, in the order in which the work began.
host_get_work :: proc(h: ^Host, allocator := context.allocator) -> []^Server_Work {
	result := make([]^Server_Work, len(h.work), allocator)
	for item, i in h.work do result[i] = &item.work
	return result
}

// Asks the server to stop some work. It tells when it has.
host_cancel_work :: proc(h: ^Host, work: ^Server_Work) {
	if h.client != nil && work.cancellable do lsp.client_cancel_progress(h.client, work.token)
}

@(private = "file")
find_work :: proc(h: ^Host, token: lsp.Int_Or_String) -> ^Work_Item {
	for item in h.work do if item.token == token do return item
	return nil
}

@(private = "file")
on_did_progress :: proc(data: rawptr, event: lsp.Progress_Event) {
	h := cast(^Host)data
	item := find_work(h, event.token)
	switch value in event.value {
	case lsp.Work_Done_Progress_Begin:
		if item != nil do end_work(h, item, false)
		begin_work(h, event.token, value)
	case lsp.Work_Done_Progress_Report:
		if item == nil do return
		if message, ok := value.message.?; ok do set_text(&item.message, message)
		if percentage, ok := value.percentage.?; ok do item.percentage = clamp(percentage, 0, 100)
		if cancellable, ok := value.cancellable.?; ok do item.cancellable = cancellable
		report_work(item)
		base.fire(&h.on_did_change_progress, struct{}{})
	case lsp.Work_Done_Progress_End:
		if item != nil do end_work(h, item, true)
	}
}

@(private = "file")
set_text :: proc(target: ^string, text: string) {
	copied := strings.clone(text, heap())
	delete(target^, heap())
	target^ = copied
}

@(private = "file")
begin_work :: proc(h: ^Host, token: lsp.Int_Or_String, value: lsp.Work_Done_Progress_Begin) {
	item := new(Work_Item, heap())
	item.host = h
	item.refs = 1
	item.token = token
	if s, ok := token.(string); ok do item.token = strings.clone(s, heap())
	item.title = fmt.aprintf("%s: %s", h.name, value.title, allocator = heap())
	item.message = strings.clone(value.message.? or_else "", heap())
	if percentage, ok := value.percentage.?; ok do item.percentage = clamp(percentage, 0, 100)
	item.cancellable = value.cancellable.? or_else false
	item.done = base.promise_create(struct{})
	append(&h.work, item)

	if service := h.services.progress; service != nil {
		item.refs += 1
		shown := service.with_progress(service.data, {location = platform.Progress_Location_Kind.Window, title = item.title}, item, proc(data: rawptr, progress: platform.Progress_Reporter) -> ^base.Promise(struct{}) {
			self := cast(^Work_Item)data
			self.reporter = progress
			report_work(self)
			return base.promise_retain(self.done)
		}, nil)
		if shown == nil {
			work_release(item)
		} else {
			// The options and the item are borrowed until the service is done with them.
			_ = base.promise_finally(shown, item, proc(data: rawptr) {work_release(cast(^Work_Item)data)}, proc(data: rawptr) {work_release(cast(^Work_Item)data)})
			base.promise_release(shown)
		}
	}
	base.fire(&h.on_did_change_progress, struct{}{})
}

@(private = "file")
report_work :: proc(item: ^Work_Item) {
	reporter, ok := item.reporter.?
	if !ok || item.host == nil do return
	step := platform.Progress_Step{message = item.message}
	if percentage, has := item.percentage.?; has && percentage > item.reported {
		step.increment = f64(percentage - item.reported)
		step.total = 100
		item.reported = percentage
	}
	platform.progress_reporter_report(reporter, step)
}

@(private = "file")
end_work :: proc(h: ^Host, item: ^Work_Item, tell: bool) {
	for other, i in h.work do if other == item {
		ordered_remove(&h.work, i)
		break
	}
	item.host = nil
	item.reporter = nil
	base.promise_resolve(item.done, struct{}{})
	work_release(item)
	if tell do base.fire(&h.on_did_change_progress, struct{}{})
}

@(private = "file")
end_all_work :: proc(h: ^Host) {
	if len(h.work) == 0 do return
	for len(h.work) > 0 do end_work(h, h.work[0], false)
	base.fire(&h.on_did_change_progress, struct{}{})
}

@(private = "file")
work_release :: proc(item: ^Work_Item) {
	item.refs -= 1
	if item.refs > 0 do return
	base.promise_release(item.done)
	if s, ok := item.token.(string); ok do delete(s, heap())
	delete(item.title, heap())
	delete(item.message, heap())
	free(item, heap())
}
