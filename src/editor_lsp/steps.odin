// Written for Hypercode: upstream uses async functions
// Runs a list of steps one after the other, where a step may wait for a promise. Main thread only.
package editor_lsp

import "hc:base"

// `waited` is the promise that the step before returned: settled, and valid during the call. Returns a promise reference to wait
// for, or nil to go on at once.
@(private)
Step_Call :: proc(queue: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header

@(private)
Step :: struct {
	call:           Step_Call,
	data:           rawptr,
	handles_errors: bool, // runs although the promise before was rejected, and has to look at it
}

// Embedded by the owner. steps_start may end, and free, the owner before it returns.
@(private)
Step_Queue :: struct {
	steps:    [dynamic]Step, // the next one is the last
	waited:   ^base.Promise_Header,
	err:      base.Error, // owned; once set, no further steps run
	finish:   proc(queue: ^Step_Queue), // called once at the end; frees the owner after steps_destroy
	stopping: bool,
}

@(private)
steps_init :: proc(q: ^Step_Queue, finish: proc(queue: ^Step_Queue)) {
	q.steps.allocator = heap()
	q.finish = finish
}

@(private)
steps_destroy :: proc(q: ^Step_Queue) {
	delete(q.steps)
	base.promise_release(q.waited)
	q.waited = nil
	base.error_destroy(q.err)
	q.err = nil
}

// Runs next, before all steps that are already there: push several in reverse order.
@(private)
steps_push :: proc(q: ^Step_Queue, call: Step_Call, data: rawptr = nil, handles_errors := false) {
	append(&q.steps, Step{call, data, handles_errors})
}

// Copies the error. The first one counts.
@(private)
steps_fail :: proc(q: ^Step_Queue, err: base.Error) {
	if q.err == nil do q.err = base.error_clone(err, heap())
}

// Ends without an error after the running step.
@(private)
steps_stop :: proc(q: ^Step_Queue) {
	q.stopping = true
}

@(private)
steps_start :: proc(q: ^Step_Queue) {
	context.allocator = heap()
	for {
		if waited := q.waited; waited != nil && waited.status == .Rejected {
			handled := len(q.steps) > 0 && q.steps[len(q.steps) - 1].handles_errors
			if !handled do steps_fail(q, waited.error)
		}
		if q.err != nil || q.stopping || len(q.steps) == 0 do break
		step := pop(&q.steps)
		before := q.waited
		q.waited = nil
		next := step.call(q, step.data, before)
		base.promise_release(before)
		if next == nil do continue
		q.waited = next
		_ = base.promise_finally(next, q, proc(data: rawptr) {
			queue := cast(^Step_Queue)data
			queue.waited.handled = true // steps_start looks at the error
			steps_start(queue)
		}, proc(data: rawptr) {
			// Nobody will settle it any more.
			queue := cast(^Step_Queue)data
			queue.waited = nil
			steps_fail(queue, base.cancellation_error())
			steps_start(queue)
		})
		return
	}
	q.finish(q)
}

// The value of the promise that a step waited for.
@(private)
waited_value :: proc(waited: ^base.Promise_Header, $T: typeid) -> T {
	return (cast(^base.Promise(T))waited).value
}
