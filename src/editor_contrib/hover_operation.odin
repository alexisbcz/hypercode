// Ported from vscode/src/vs/editor/contrib/hover/browser/hoverOperation.ts (MIT)
//
// Computes a hover in two steps. Depending on the hover delay D:
//   mouse stops --- D/2 ---> compute_async --- D/2 ---> compute_sync and the first result
//   mouse stops ---------------- 3 * D ---------------> a loading message, if the async part still runs
package editor_contrib

import "core:slice"
import "hc:base"
import eb "hc:editor_browser"

Hover_Start_Mode :: enum u8 {
	Delayed,
	Immediate,
}

Hover_Start_Source :: enum u8 {
	Mouse,
	Click,
	Keyboard,
}

@(private)
Hover_Operation_State :: enum u8 {
	Idle,
	First_Wait,
	Second_Wait,
	Waiting_For_Async,
	Waiting_For_Async_Showing_Loading,
}

// `value` is borrowed for the call.
Hover_Result :: struct($A: typeid) {
	value:               []^Hover_Part,
	is_complete:         bool,
	has_loading_message: bool,
	options:             A,
}

// The callbacks get `data`. Must not move after hover_operation_init.
Hover_Operation :: struct($A: typeid) {
	editor:            ^eb.Code_Editor,
	data:              rawptr,
	compute_async:     proc(data: rawptr, options: A, stream: ^Hover_Stream), // may be nil; raises stream.pending by one for each participant
	compute_sync:      proc(data: rawptr, options: A, result: ^[dynamic]^Hover_Part),
	on_result:         proc(data: rawptr, result: Hover_Result(A)),

	// The rest is private.
	async_scheduler:   base.Run_Once_Scheduler,
	sync_scheduler:    base.Run_Once_Scheduler,
	loading_scheduler: base.Run_Once_Scheduler,
	async_options:     A,
	sync_options:      A,
	loading_options:   A,
	state:             Hover_Operation_State,
	stream:            ^Hover_Stream,
	stream_options:    A,
	is_async_done:     bool,
	result:            [dynamic]^Hover_Part,
	options:           Maybe(A), // of the running or last operation
	runs:              int, // changes with each cancellation
}

hover_operation_init :: proc(o: ^Hover_Operation($A)) {
	o.result.allocator = p2_heap()
	base.run_once_scheduler_init(&o.async_scheduler, o, proc(data: rawptr) {
		self := cast(^Hover_Operation(A))data
		hover_operation_trigger_async(self, self.async_options)
	}, 0)
	base.run_once_scheduler_init(&o.sync_scheduler, o, proc(data: rawptr) {
		self := cast(^Hover_Operation(A))data
		hover_operation_trigger_sync(self, self.sync_options)
	}, 0)
	base.run_once_scheduler_init(&o.loading_scheduler, o, proc(data: rawptr) {
		self := cast(^Hover_Operation(A))data
		if self.state == .Waiting_For_Async do hover_operation_set_state(self, .Waiting_For_Async_Showing_Loading, self.loading_options)
	}, 0)
}

hover_operation_destroy :: proc(o: ^Hover_Operation($A)) {
	hover_operation_cancel(o)
	base.run_once_scheduler_destroy(&o.async_scheduler)
	base.run_once_scheduler_destroy(&o.sync_scheduler)
	base.run_once_scheduler_destroy(&o.loading_scheduler)
	delete(o.result)
	o.result = {}
}

hover_operation_start :: proc(o: ^Hover_Operation($A), mode: Hover_Start_Mode, options: A) {
	switch mode {
	case .Delayed:
		if o.state != .Idle do return
		hover_time := f64(eb.code_editor_get_options(o.editor).hover.delay)
		first_wait := hover_time / 2
		hover_operation_set_state(o, .First_Wait, options)
		o.async_options, o.loading_options = options, options
		base.run_once_scheduler_schedule(&o.async_scheduler, first_wait)
		base.run_once_scheduler_schedule(&o.loading_scheduler, 3 * hover_time)
	case .Immediate:
		#partial switch o.state {
		case .Idle:
			runs := o.runs
			hover_operation_trigger_async(o, options)
			if o.runs != runs do return
			base.run_once_scheduler_cancel(&o.sync_scheduler)
			hover_operation_trigger_sync(o, options)
		case .Second_Wait:
			base.run_once_scheduler_cancel(&o.sync_scheduler)
			hover_operation_trigger_sync(o, options)
		}
	}
}

hover_operation_cancel :: proc(o: ^Hover_Operation($A)) {
	o.runs += 1
	base.run_once_scheduler_cancel(&o.async_scheduler)
	base.run_once_scheduler_cancel(&o.sync_scheduler)
	base.run_once_scheduler_cancel(&o.loading_scheduler)
	o.options = nil
	o.state = .Idle
	stream := o.stream
	o.stream = nil
	for part in o.result do hover_part_release(part)
	clear(&o.result)
	if stream != nil do hover_stream_cancel(stream)
}

@(private)
hover_operation_set_state :: proc(o: ^Hover_Operation($A), state: Hover_Operation_State, options: A) {
	o.options = options
	o.state = state
	hover_operation_fire_result(o, options)
}

@(private)
hover_operation_trigger_async :: proc(o: ^Hover_Operation($A), options: A) {
	hover_operation_set_state(o, .Second_Wait, options)
	hover_time := f64(eb.code_editor_get_options(o.editor).hover.delay)
	o.sync_options = options
	base.run_once_scheduler_schedule(&o.sync_scheduler, hover_time - hover_time / 2)

	if o.compute_async == nil {
		o.is_async_done = true
		return
	}
	o.is_async_done = false
	o.stream_options = options
	stream := hover_stream_create(o, proc(data: rawptr, part: ^Hover_Part) {
		self := cast(^Hover_Operation(A))data
		append(&self.result, part)
		hover_operation_fire_result(self, self.stream_options)
	}, proc(data: rawptr) {
		self := cast(^Hover_Operation(A))data
		self.stream = nil
		self.is_async_done = true
		if self.state == .Waiting_For_Async || self.state == .Waiting_For_Async_Showing_Loading {
			hover_operation_set_state(self, .Idle, self.stream_options)
		}
	})
	o.stream = stream
	o.compute_async(o.data, options, stream)
	hover_stream_done(stream)
}

@(private)
hover_operation_trigger_sync :: proc(o: ^Hover_Operation($A), options: A) {
	if o.compute_sync != nil do o.compute_sync(o.data, options, &o.result)
	hover_operation_set_state(o, .Idle if o.is_async_done else .Waiting_For_Async, options)
}

@(private)
hover_operation_fire_result :: proc(o: ^Hover_Operation($A), options: A) {
	// Do not send out results before the hover time
	if o.state == .First_Wait || o.state == .Second_Wait do return
	parts := slice.clone(o.result[:], p2_heap())
	for part in parts do hover_part_retain(part)
	defer {
		for part in parts do hover_part_release(part)
		delete(parts, p2_heap())
	}
	o.on_result(o.data, Hover_Result(A){parts, o.state == .Idle, o.state == .Waiting_For_Async_Showing_Loading, options})
}
