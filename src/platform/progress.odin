// Ported from vscode/src/vs/platform/progress/common/progress.ts (MIT)
package platform

import "hc:base"

Progress_Location_Kind :: enum u8 {
	Explorer = 1,
	Scm = 3,
	Extensions = 5,
	Window = 10,
	Notification = 15,
	Dialog = 20,
}

// A known place, or the id of a view or view container.
Progress_Location :: union {
	Progress_Location_Kind,
	string,
}

Progress_Type :: enum u8 {
	Default,
	Loading,
	Syncing,
}

// Upstream has one interface per location; fields that a location does not use are ignored. Borrowed until the task settles.
Progress_Options :: struct {
	location:     Progress_Location,
	title:        string,
	source:       Maybe(Notification_Source),
	total:        Maybe(f64),
	cancellable:  bool,
	cancel_label: string, // "" for "Cancel"
	buttons:      []string,
	delay:        Maybe(f64), // milliseconds; not for Window

	// Notification
	primary_actions:   []^base.Action,
	secondary_actions: []^base.Action,
	priority:          Notification_Priority,
	type:              Progress_Type, // also Window

	// Dialog
	detail: string,
	sticky: bool,

	// Window
	command: string,
}

// Strings are borrowed for the call. "" and nil leave a field as it was.
Progress_Step :: struct {
	message:   string,
	increment: Maybe(f64),
	total:     Maybe(f64),
}

// Valid until the task settles.
Progress_Reporter :: struct {
	data:   rawptr,
	report: proc(data: rawptr, step: Progress_Step),
}

progress_reporter_report :: proc(r: Progress_Reporter, step: Progress_Step) {
	if r.report != nil do r.report(r.data, step)
}

// Interface, implemented by the application.
Progress_Service :: struct {
	data:          rawptr,
	// Shows progress until the promise returned by `task` settles, and settles with it. `on_did_cancel` gets the index of
	// the pressed button, or nil for cancel, and may be nil. A task keeps its result in `task_data`.
	with_progress: proc(
		data: rawptr,
		options: Progress_Options,
		task_data: rawptr,
		task: proc(data: rawptr, progress: Progress_Reporter) -> ^base.Promise(struct{}),
		on_did_cancel: proc(data: rawptr, choice: Maybe(int)),
	) -> ^base.Promise(struct{}),
}

// A progress bar. Interface.
Progress_Indicator :: struct {
	data:       rawptr,
	show:       proc(data: rawptr, total: Maybe(f64), delay: Maybe(f64)) -> Progress_Runner, // nil total: infinite
	show_while: proc(data: rawptr, promise: ^base.Promise_Header, delay: Maybe(f64)) -> ^base.Promise(struct{}),
}

// The zero value does nothing (upstream's emptyProgressRunner).
Progress_Runner :: struct {
	data:   rawptr,
	id:     u64, // for the implementer, to ignore a runner that is over
	total:  proc(data: rawptr, id: u64, value: f64),
	worked: proc(data: rawptr, id: u64, value: f64),
	done:   proc(data: rawptr, id: u64),
}

progress_runner_total :: proc(r: Progress_Runner, value: f64) {
	if r.total != nil do r.total(r.data, r.id, value)
}

progress_runner_worked :: proc(r: Progress_Runner, value: f64) {
	if r.worked != nil do r.worked(r.data, r.id, value)
}

progress_runner_done :: proc(r: Progress_Runner) {
	if r.done != nil do r.done(r.data, r.id)
}

// ---------------------------------------------------------------------------------------------------------------------

// Remembers the last reported value and passes it on.
Progress :: struct($T: typeid) {
	value:    Maybe(T),
	data:     rawptr,
	callback: proc(data: rawptr, value: T), // optional
}

progress_report :: proc(p: ^Progress($T), item: T) {
	p.value = item
	if p.callback != nil do p.callback(p.data, item)
}

// Progress that is controlled by its owner instead of a task: it shows until it is destroyed.
Unmanaged_Progress :: struct {
	deferred:    ^base.Promise(struct{}),
	reporter:    Progress_Reporter,
	last_step:   Maybe(Progress_Step),
	last_message: string, // owned; of last_step
}

unmanaged_progress_create :: proc(options: Progress_Options, service: ^Progress_Service) -> ^Unmanaged_Progress {
	p := new(Unmanaged_Progress, heap())
	p.deferred = base.promise_create(struct{})
	shown := service.with_progress(service.data, options, p, proc(data: rawptr, progress: Progress_Reporter) -> ^base.Promise(struct{}) {
		self := cast(^Unmanaged_Progress)data
		self.reporter = progress
		if step, ok := self.last_step.?; ok do progress_reporter_report(progress, step)
		return base.promise_retain(self.deferred)
	}, nil)
	base.promise_release(shown)
	return p
}

unmanaged_progress_report :: proc(p: ^Unmanaged_Progress, step: Progress_Step) {
	if p.reporter.report != nil {
		progress_reporter_report(p.reporter, step)
		return
	}
	delete(p.last_message, heap())
	p.last_message = clone(step.message)
	kept := step
	kept.message = p.last_message
	p.last_step = kept
}

unmanaged_progress_destroy :: proc(p: ^Unmanaged_Progress) {
	base.promise_resolve(p.deferred, struct{}{})
	base.promise_release(p.deferred)
	delete(p.last_message, heap())
	free(p, heap())
}

// ---------------------------------------------------------------------------------------------------------------------

// One operation at a time, with a progress bar when it takes longer than a delay. Must not move while an operation runs.
Long_Running_Operation :: struct {
	indicator:    ^Progress_Indicator,
	operation_id: int,
	source:       ^base.Cancellation_Token_Source,
	runner:       Progress_Runner,
	timer:        base.Timer,
}

// The token is valid until the operation stops; retain it to keep it.
Operation :: struct {
	id:    int,
	token: base.Cancellation_Token,
}

// Stops the previous operation.
long_running_operation_start :: proc(o: ^Long_Running_Operation, progress_delay: f64) -> Operation {
	long_running_operation_stop(o)
	o.operation_id += 1
	o.source = base.cancellation_token_source_create()
	o.timer = base.set_timeout(progress_delay, o, proc(data: rawptr) {
		self := cast(^Long_Running_Operation)data
		self.timer = 0
		self.runner = self.indicator.show(self.indicator.data, nil, nil)
	})
	return {o.operation_id, base.cancellation_token_source_token(o.source)}
}

long_running_operation_is_current :: proc(o: ^Long_Running_Operation, operation: Operation) -> bool {
	return o.operation_id == operation.id
}

// Does nothing when another operation has started since.
long_running_operation_stop_operation :: proc(o: ^Long_Running_Operation, operation: Operation) {
	if o.operation_id == operation.id do long_running_operation_stop(o)
}

long_running_operation_stop :: proc(o: ^Long_Running_Operation) {
	base.clear_timeout(o.timer)
	o.timer = 0
	source, runner := o.source, o.runner
	o.source = nil
	o.runner = {}
	if source != nil do base.cancellation_token_source_destroy(source, true)
	progress_runner_done(runner)
}

long_running_operation_destroy :: long_running_operation_stop
