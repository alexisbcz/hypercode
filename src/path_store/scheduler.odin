// Ported from pierrecomputer/pierre/packages/path-store/src/scheduler.ts (Apache-2.0)
//
// Loads directories one at a time by priority, in slices that leave the main thread free in between. Main thread only.
package path_store

import "base:runtime"
import "core:strings"
import "core:time"
import "hc:base"

Task_Id :: distinct u64

Task_Status :: enum u8 {
	Queued,
	Running,
	Completed,
	Cancelled,
	Failed,
}

Scheduler_Metrics :: struct {
	active_task_count:    int,
	backlog_depth:        int,
	cancelled_task_count: int,
	completed_task_count: int,
	failed_task_count:    int,
	rejected_task_count:  int,
	running_task_path:    string, // "" = none; borrowed for the duration of the call
	yield_count:          int,
}

Scheduler_Task_Context :: struct {
	scheduler: ^Scheduler,
	id:        Task_Id,
	attempt:   Load_Attempt,
	store:     ^Path_Store,
}

Scheduler_Completion :: struct {
	path:   string, // borrowed for the duration of the call
	status: Task_Status, // Completed, Cancelled or Failed
	error:  Error, // borrowed; Failed
}

Scheduler_Task :: struct {
	path:                string, // copied
	priority:            int, // higher runs first; equal priorities run in order
	complete_on_success: Maybe(bool), // default true: complete the load after the patch
	kind:                string, // free for the caller, not used
	data:                rawptr,
	// Must lead to exactly one call of scheduler_resolve or scheduler_reject on the main thread, at once or later, unless
	// the task is aborted before that.
	create_patch:        proc(data: rawptr, ctx: Scheduler_Task_Context),
	// The running task was cancelled; its result is no longer wanted. Optional.
	on_abort:            proc(data: rawptr, id: Task_Id),
	// The task has ended. Optional. Also called for a task that reused an existing one.
	on_complete:         proc(data: rawptr, completion: Scheduler_Completion),
}

Scheduler_Handle :: struct {
	id:     Task_Id,
	reused: bool, // the path had a task already; only `on_complete` of the new task is used
}

Enqueue_Result :: enum u8 {
	Queued,
	Reused,
	Disposed,
	Queue_Overflow,
}

Scheduler_Options :: struct {
	store:               ^Path_Store, // must outlive the scheduler
	chunk_budget_ms:     Maybe(f64), // default 8: time per slice, waiting for patches included
	max_queue_size:      Maybe(int), // default 256
	max_tasks_per_slice: Maybe(int), // default 1
	yield_delay_ms:      f64, // pause between slices
}

@(private = "file")
Waiter :: struct {
	data: rawptr,
	call: proc(data: rawptr, completion: Scheduler_Completion),
}

@(private = "file")
Internal_Task :: struct {
	using task: Scheduler_Task,
	id:         Task_Id,
	attempt:    Load_Attempt,
	waiters:    [dynamic]Waiter,
}

@(private = "file")
Idle_Waiter :: struct {
	data: rawptr,
	call: proc(data: rawptr),
}

Scheduler :: struct {
	options:          Scheduler_Options,
	allocator:        runtime.Allocator,
	metrics:          Scheduler_Metrics,
	on_metrics:       base.Emitter(Scheduler_Metrics),
	queue:            [dynamic]^Internal_Task, // sorted, next task first
	running:          ^Internal_Task,
	idle_waiters:     [dynamic]Idle_Waiter,
	last_id:          Task_Id,
	timer:            base.Timer, // the next slice
	draining:         bool,
	stepping:         bool, // inside the loop of drain_step
	disposed:         bool,
	slice_started_at: time.Tick,
	slice_tasks:      int,
}

// Owned by the caller: scheduler_destroy.
scheduler_create :: proc(options: Scheduler_Options, allocator := context.allocator) -> ^Scheduler {
	assert(options.store != nil)
	s := new(Scheduler, allocator)
	s.options = options
	s.allocator = allocator
	s.queue.allocator = allocator
	s.idle_waiters.allocator = allocator
	return s
}

// Cancels all tasks. Must not be called from a callback of this scheduler; use scheduler_dispose there.
scheduler_destroy :: proc(s: ^Scheduler) {
	if s == nil do return
	scheduler_dispose(s)
	base.emitter_destroy(&s.on_metrics)
	delete(s.queue)
	delete(s.idle_waiters)
	free(s, s.allocator)
}

// Cancels all tasks and rejects new ones.
scheduler_dispose :: proc(s: ^Scheduler) {
	if s.disposed do return
	s.disposed = true
	base.clear_timeout(s.timer)
	if s.running != nil do abort_running(s)
	for len(s.queue) > 0 do settle(s, pop_front(&s.queue), .Cancelled, nil)
	s.draining = false
	notify(s)
}

scheduler_get_metrics :: proc(s: ^Scheduler) -> Scheduler_Metrics {
	m := s.metrics
	m.backlog_depth = len(s.queue)
	m.active_task_count = int(s.running != nil)
	m.running_task_path = s.running.path if s.running != nil else ""
	return m
}

// Calls the listener at once and after every change.
scheduler_subscribe :: proc(s: ^Scheduler, data: rawptr, call: proc(data: rawptr, metrics: Scheduler_Metrics)) -> base.Disposable {
	subscription := base.subscribe(&s.on_metrics, data, call)
	call(data, scheduler_get_metrics(s))
	return subscription
}

// Calls back once when nothing is queued or running; at once if that is so already.
scheduler_when_idle :: proc(s: ^Scheduler, data: rawptr, call: proc(data: rawptr)) {
	if is_idle(s) do call(data)
	else do append(&s.idle_waiters, Idle_Waiter{data, call})
}

@(private = "file")
is_idle :: proc(s: ^Scheduler) -> bool {return !s.draining && len(s.queue) == 0 && s.running == nil}

@(private = "file")
notify :: proc(s: ^Scheduler) {
	base.fire(&s.on_metrics, scheduler_get_metrics(s))
	if !is_idle(s) || len(s.idle_waiters) == 0 do return
	waiters := s.idle_waiters
	s.idle_waiters = make([dynamic]Idle_Waiter, s.allocator)
	defer delete(waiters)
	for waiter in waiters do waiter.call(waiter.data)
}

// Status of a task that has not ended yet.
scheduler_get_status :: proc(s: ^Scheduler, id: Task_Id) -> (status: Task_Status, ok: bool) {
	if s.running != nil && s.running.id == id do return .Running, true
	for task in s.queue do if task.id == id do return .Queued, true
	return .Completed, false
}

// A path has at most one task at a time.
scheduler_enqueue :: proc(s: ^Scheduler, task: Scheduler_Task) -> (handle: Scheduler_Handle, result: Enqueue_Result) {
	if s.disposed {
		s.metrics.rejected_task_count += 1
		notify(s)
		return {}, .Disposed
	}
	existing := s.running if s.running != nil && s.running.path == task.path else nil
	for queued in s.queue do if queued.path == task.path do existing = queued
	if existing != nil {
		if task.on_complete != nil do append(&existing.waiters, Waiter{task.data, task.on_complete})
		return {existing.id, true}, .Reused
	}
	if len(s.queue) >= (s.options.max_queue_size.? or_else 256) {
		s.metrics.rejected_task_count += 1
		notify(s)
		return {}, .Queue_Overflow
	}
	s.last_id += 1
	t := new(Internal_Task, s.allocator)
	t.task = task
	t.path = strings.clone(task.path, s.allocator)
	t.id = s.last_id
	t.waiters.allocator = s.allocator
	if task.on_complete != nil do append(&t.waiters, Waiter{task.data, task.on_complete})
	at := len(s.queue)
	for at > 0 && s.queue[at - 1].priority < task.priority do at -= 1
	inject_at(&s.queue, at, t)
	if !s.draining {
		s.draining = true
		schedule_slice(s, 0)
	}
	notify(s)
	return {t.id, false}, .Queued
}

// False when the task has ended or does not exist.
scheduler_cancel :: proc(s: ^Scheduler, id: Task_Id) -> bool {
	if s.running != nil && s.running.id == id {
		abort_running(s)
		return true
	}
	for task, i in s.queue do if task.id == id {
		ordered_remove(&s.queue, i)
		settle(s, task, .Cancelled, nil)
		return true
	}
	return false
}

scheduler_cancel_path :: proc(s: ^Scheduler, path: string) -> bool {
	if s.running != nil && s.running.path == path do return scheduler_cancel(s, s.running.id)
	for task in s.queue do if task.path == path do return scheduler_cancel(s, task.id)
	return false
}

@(private = "file")
settle :: proc(s: ^Scheduler, task: ^Internal_Task, status: Task_Status, err: Error) {
	#partial switch status {
	case .Cancelled: s.metrics.cancelled_task_count += 1
	case .Completed: s.metrics.completed_task_count += 1
	case .Failed: s.metrics.failed_task_count += 1
	}
	for waiter in task.waiters do waiter.call(waiter.data, {task.path, status, err})
	delete(task.waiters)
	delete(task.path, s.allocator)
	free(task, s.allocator)
	notify(s)
}

@(private = "file")
schedule_slice :: proc(s: ^Scheduler, delay: f64) {
	s.timer = base.set_timeout(delay, s, proc(data: rawptr) {
		s := cast(^Scheduler)data
		s.timer = 0
		s.slice_started_at = time.tick_now()
		s.slice_tasks = 0
		drain_step(s)
	})
}

// Starts tasks until the slice is used up or a task has to wait for its patch.
@(private = "file")
drain_step :: proc(s: ^Scheduler) {
	if s.stepping || s.disposed do return
	s.stepping = true
	budget := time.Duration((s.options.chunk_budget_ms.? or_else 8) * f64(time.Millisecond))
	for !s.disposed && s.running == nil && len(s.queue) > 0 {
		if s.slice_tasks >= (s.options.max_tasks_per_slice.? or_else 1) || s.slice_tasks > 0 && time.tick_since(s.slice_started_at) >= budget {
			s.stepping = false
			s.metrics.yield_count += 1
			schedule_slice(s, s.options.yield_delay_ms)
			notify(s)
			return
		}
		s.slice_tasks += 1
		start_task(s, pop_front(&s.queue))
	}
	s.stepping = false
	if s.running != nil || s.disposed do return
	s.draining = false
	notify(s)
}

@(private = "file")
start_task :: proc(s: ^Scheduler, task: ^Internal_Task) {
	s.running = task
	id := task.id
	notify(s)
	if s.running == nil || s.running.id != id do return // cancelled by a listener
	attempt, err := path_store_begin_child_load(s.options.store, task.path)
	if s.running == nil || s.running.id != id {
		if err == nil do path_store_fail_child_load(s.options.store, attempt, "cancelled")
		base.error_destroy(err)
		return
	}
	if err != nil {
		finish_running(s, .Failed, err)
		base.error_destroy(err)
		return
	}
	task.attempt = attempt
	task.create_patch(task.data, {s, id, attempt, s.options.store})
}

// Ends the running task and goes on with the queue.
@(private = "file")
finish_running :: proc(s: ^Scheduler, status: Task_Status, err: Error) {
	task := s.running
	s.running = nil
	settle(s, task, status, err)
	drain_step(s)
}

@(private = "file")
abort_running :: proc(s: ^Scheduler) {
	task := s.running
	if task.attempt.attempt_id != 0 {
		if task.on_abort != nil do task.on_abort(task.data, task.id)
		path_store_fail_child_load(s.options.store, task.attempt, "cancelled")
	}
	finish_running(s, .Cancelled, nil)
}

// The patch of a running task; it is copied into the store. No effect when the task has ended.
scheduler_resolve :: proc(s: ^Scheduler, id: Task_Id, patch: Child_Patch) {
	if s.running == nil || s.running.id != id do return
	store, attempt := s.options.store, s.running.attempt
	complete := s.running.complete_on_success.? or_else true
	_, err := path_store_apply_child_patch(store, attempt, patch)
	if s.running == nil || s.running.id != id do return // cancelled by a listener of the store
	if err != nil {
		scheduler_reject(s, id, err)
		base.error_destroy(err)
		return
	}
	if complete do path_store_complete_child_load(store, attempt)
	if s.running != nil && s.running.id == id do finish_running(s, .Completed, nil)
}

// The running task could not create its patch. `err` is borrowed.
scheduler_reject :: proc(s: ^Scheduler, id: Task_Id, err: Error) {
	if s.running == nil || s.running.id != id do return
	path_store_fail_child_load(s.options.store, s.running.attempt, base.get_error_message(err))
	if s.running != nil && s.running.id == id do finish_running(s, .Failed, err)
}
