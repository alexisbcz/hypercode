// Ported from vscode/src/vs/base/common/async.ts (MIT)
// Event loop: main-thread task queue, microtasks, timers, idle callbacks and a thread pool. Promises are in async_promise.odin.
//
// Hosting: call main_queue_init(data, wake) once on the main thread. `wake` runs on ANY thread and must arrange one call of
// main_queue_drain on the main thread (gfx: app_post). Call async_shutdown before exit.
// Only main_queue_post may be called from other threads; everything else is main-thread only.
package base

import "base:intrinsics"
import "base:runtime"
import "core:container/queue"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

@(private = "file")
Task_Entry :: struct {
	data: rawptr,
	call: proc(data: rawptr),
}

Timer :: distinct u64 // 0 = no timer

@(private = "file")
Timer_Entry :: struct {
	deadline: time.Tick,
	seq:      u64,
	id:       Timer,
	interval: time.Duration, // < 0 = one shot
	data:     rawptr,
	call:     proc(data: rawptr),
	store:    ^Disposable_Store, // evicts its disposable once done, see disposable_timeout
}

@(private = "file")
Idle_Entry :: struct {
	id:          u64,
	data:        rawptr,
	call:        proc(data: rawptr, deadline: Idle_Deadline),
	has_timeout: bool,
	timeout:     time.Tick,
}

// Shared between threads, guarded by `mutex`.
@(private = "file")
shared: struct {
	mutex:          sync.Mutex,
	posted:         queue.Queue(Task_Entry),
	wake:           Task_Entry,
	wake_pending:   bool,
	quit:           bool,
	timer_cond:     sync.Cond,
	timer_thread:   ^thread.Thread,
	timer_armed:    bool,
	timer_deadline: time.Tick,
	job_cond:       sync.Cond,
	jobs:           queue.Queue(^Job),
	workers:        [dynamic]^thread.Thread,
	idle_workers:   int,
}

// Main thread only.
@(private = "file")
loop: struct {
	microtasks: queue.Queue(Task_Entry),
	timers:     [dynamic]Timer_Entry, // sorted by (deadline, seq)
	timer_seq:  u64,
	last_id:    u64,
	idle:       queue.Queue(Idle_Entry),
	running:    map[Job_Id]^Job,
}

// Every internal allocation uses this one, so that it can be freed under any context and on any thread.
@(private)
async_heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

@(private = "file")
push :: proc(q: ^queue.Queue($T), value: T) {
	if q.data.allocator.procedure == nil do queue.init(q, allocator = async_heap())
	queue.push_back(q, value)
}

// ---------------------------------------------------------------------------------------------------------------------
// Main-thread queue

main_queue_init :: proc(data: rawptr, wake: proc(data: rawptr)) {
	sync.mutex_lock(&shared.mutex)
	shared.wake = {data, wake}
	shared.quit = false
	pending := shared.wake_pending
	sync.mutex_unlock(&shared.mutex)
	if pending && wake != nil do wake(data)
}

@(private = "file")
request_wake :: proc() {
	sync.mutex_lock(&shared.mutex)
	first_request := !shared.wake_pending
	shared.wake_pending = true
	wake := shared.wake
	sync.mutex_unlock(&shared.mutex)
	if first_request && wake.call != nil do wake.call(wake.data)
}

// Runs `call` on the main thread in a later turn. Callable from any thread; tasks run in posting order.
main_queue_post :: proc(data: rawptr, call: proc(data: rawptr)) {
	sync.mutex_lock(&shared.mutex)
	push(&shared.posted, Task_Entry{data, call})
	sync.mutex_unlock(&shared.mutex)
	request_wake()
}

// Runs `call` after the current task, before any timer or posted task (JavaScript's queueMicrotask).
queue_microtask :: proc(data: rawptr, call: proc(data: rawptr)) {
	push(&loop.microtasks, Task_Entry{data, call})
	if queue.len(loop.microtasks) == 1 do request_wake()
}

// The host may call this after dispatching an input event, so that promise callbacks run before the next frame.
run_microtasks :: proc() {
	for {
		task, ok := queue.pop_front_safe(&loop.microtasks)
		if !ok do return
		task.call(task.data)
	}
}

// One turn of the event loop: microtasks, due timers, tasks posted so far, then idle callbacks. Work that is added meanwhile
// waits for the next turn, which this requests through the wake-up hook. Safe to nest (modal native menus).
main_queue_drain :: proc() {
	sync.mutex_lock(&shared.mutex)
	shared.wake_pending = false
	posted := queue.len(shared.posted)
	sync.mutex_unlock(&shared.mutex)
	run_microtasks()

	now := time.tick_now()
	last_seq := loop.timer_seq
	for len(loop.timers) > 0 {
		timer := loop.timers[0]
		if tick_less(now, timer.deadline) || timer.seq > last_seq do break
		ordered_remove(&loop.timers, 0)
		if timer.interval >= 0 {
			again := timer
			again.deadline = time.tick_add(time.tick_now(), timer.interval)
			insert_timer(again)
		} else if timer.store != nil {
			store_delete_and_leak(timer.store, timer_disposable(timer.id))
		}
		timer.call(timer.data)
		run_microtasks()
	}

	for _ in 0 ..< posted {
		sync.mutex_lock(&shared.mutex)
		task, ok := queue.pop_front_safe(&shared.posted)
		sync.mutex_unlock(&shared.mutex)
		if !ok do break
		task.call(task.data)
		run_microtasks()
	}

	run_idle()

	sync.mutex_lock(&shared.mutex)
	more := queue.len(shared.posted) > 0
	sync.mutex_unlock(&shared.mutex)
	if more || queue.len(loop.idle) > 0 || queue.len(loop.microtasks) > 0 do request_wake()
	arm_timer_thread()
}

// Cancels running jobs, waits for the workers, delivers their completions and frees the loop. Pending timers are dropped.
async_shutdown :: proc() {
	for _, job in loop.running do intrinsics.atomic_store(&job.cancelled, true)
	sync.mutex_lock(&shared.mutex)
	shared.quit = true
	shared.wake = {}
	sync.cond_broadcast(&shared.job_cond)
	sync.cond_broadcast(&shared.timer_cond)
	sync.mutex_unlock(&shared.mutex)
	for worker in shared.workers do thread.destroy(worker)
	if shared.timer_thread != nil do thread.destroy(shared.timer_thread)
	for {
		task, ok := queue.pop_front_safe(&shared.posted)
		if !ok do break
		task.call(task.data)
		run_microtasks()
	}
	run_microtasks()
	delete(shared.workers)
	delete(loop.timers)
	delete(loop.running)
	queue.destroy(&shared.posted)
	queue.destroy(&shared.jobs)
	queue.destroy(&loop.microtasks)
	queue.destroy(&loop.idle)
	shared = {}
	loop = {last_id = loop.last_id} // ids stay unique, so old handles stay harmless
}

// ---------------------------------------------------------------------------------------------------------------------
// Timers

@(private = "file")
tick_less :: proc(a, b: time.Tick) -> bool {
	return time.tick_diff(a, b) > 0
}

@(private = "file")
milliseconds :: proc(ms: f64) -> time.Duration {
	if !(ms > 0) do return 0 // negative and NaN
	return time.Duration(min(ms, 1e12) * f64(time.Millisecond))
}

@(private = "file")
insert_timer :: proc(timer: Timer_Entry) {
	entry := timer
	loop.timer_seq += 1
	entry.seq = loop.timer_seq
	if loop.timers.allocator.procedure == nil do loop.timers.allocator = async_heap()
	at := len(loop.timers)
	for at > 0 && tick_less(entry.deadline, loop.timers[at - 1].deadline) do at -= 1
	inject_at(&loop.timers, at, entry)
}

@(private = "file")
add_timer :: proc(delay, interval: time.Duration, data: rawptr, call: proc(data: rawptr), store: ^Disposable_Store) -> Timer {
	loop.last_id += 1
	id := Timer(loop.last_id)
	insert_timer({deadline = time.tick_add(time.tick_now(), delay), id = id, interval = interval, data = data, call = call, store = store})
	if delay == 0 do request_wake()
	else if loop.timers[0].id == id do arm_timer_thread()
	return id
}

// Runs once after `ms` milliseconds, never synchronously.
set_timeout :: proc(ms: f64, data: rawptr, call: proc(data: rawptr)) -> Timer {
	return add_timer(milliseconds(ms), -1, data, call, nil)
}

set_interval :: proc(ms: f64, data: rawptr, call: proc(data: rawptr)) -> Timer {
	interval := max(milliseconds(ms), time.Millisecond)
	return add_timer(interval, interval, data, call, nil)
}

// Works for timeouts and intervals; unknown or finished timers are ignored.
clear_timeout :: proc(timer: Timer) {
	if timer == 0 do return
	for entry, i in loop.timers do if entry.id == timer {
		store := entry.store
		ordered_remove(&loop.timers, i)
		if store != nil do store_delete_and_leak(store, timer_disposable(timer))
		return
	}
}

@(private = "file")
timer_disposable :: proc(timer: Timer) -> Disposable {
	return Disposable{nil, u64(timer), proc(data: rawptr, id: u64) {clear_timeout(Timer(id))}}
}

// With a store, the store owns the timeout until it fires or is disposed.
disposable_timeout :: proc(data: rawptr, handler: proc(data: rawptr), ms: f64 = 0, store: ^Disposable_Store = nil) -> Disposable {
	d := timer_disposable(add_timer(milliseconds(ms), -1, data, handler, store))
	if store != nil do store_add(store, d)
	return d
}

// A thread sleeps until the first deadline and then wakes the main loop.
@(private = "file")
arm_timer_thread :: proc() {
	sync.mutex_lock(&shared.mutex)
	defer sync.mutex_unlock(&shared.mutex)
	shared.timer_armed = len(loop.timers) > 0
	if !shared.timer_armed do return
	shared.timer_deadline = loop.timers[0].deadline
	if shared.timer_thread == nil do shared.timer_thread = thread.create_and_start(timer_thread_main)
	else do sync.cond_signal(&shared.timer_cond)
}

@(private = "file")
timer_thread_main :: proc() {
	sync.mutex_lock(&shared.mutex)
	for !shared.quit {
		if !shared.timer_armed {
			sync.cond_wait(&shared.timer_cond, &shared.mutex)
			continue
		}
		remaining := time.tick_diff(time.tick_now(), shared.timer_deadline)
		if remaining > 0 {
			sync.cond_wait_with_timeout(&shared.timer_cond, &shared.mutex, remaining)
			continue
		}
		shared.timer_armed = false
		sync.mutex_unlock(&shared.mutex)
		request_wake()
		sync.mutex_lock(&shared.mutex)
	}
	sync.mutex_unlock(&shared.mutex)
}

// ---------------------------------------------------------------------------------------------------------------------
// Idle callbacks

Idle_Deadline :: struct {
	did_timeout: bool,
	end:         time.Tick,
}

@(private = "file")
IDLE_BUDGET :: 15 * time.Millisecond // one frame at 64fps

// Milliseconds left in this idle period, never negative.
idle_deadline_time_remaining :: proc(d: Idle_Deadline) -> f64 {
	return max(0, time.duration_milliseconds(time.tick_diff(time.tick_now(), d.end)))
}

@(private = "file")
run_idle :: proc() {
	end := time.tick_add(time.tick_now(), IDLE_BUDGET)
	for _ in 0 ..< queue.len(loop.idle) {
		now := time.tick_now()
		entry := queue.front(&loop.idle)
		expired := entry.has_timeout && !tick_less(now, entry.timeout)
		if !expired {
			sync.mutex_lock(&shared.mutex)
			busy := queue.len(shared.posted) > 0
			sync.mutex_unlock(&shared.mutex)
			if busy || !tick_less(now, end) do return
		}
		queue.pop_front(&loop.idle)
		if entry.call == nil do continue // cancelled
		entry.call(entry.data, Idle_Deadline{expired, end})
		run_microtasks()
		if queue.len(loop.idle) == 0 do return
	}
}

// Runs once when the main loop has nothing else to do, or as soon as possible after `timeout` milliseconds.
run_when_global_idle :: proc(data: rawptr, call: proc(data: rawptr, deadline: Idle_Deadline), timeout_ms: Maybe(f64) = nil) -> Disposable {
	loop.last_id += 1
	entry := Idle_Entry{id = loop.last_id, data = data, call = call}
	if ms, ok := timeout_ms.?; ok {
		entry.has_timeout = true
		entry.timeout = time.tick_add(time.tick_now(), milliseconds(ms))
	}
	push(&loop.idle, entry)
	request_wake()
	return Disposable{nil, entry.id, proc(data: rawptr, id: u64) {
		for i in 0 ..< queue.len(loop.idle) {
			e := queue.get_ptr(&loop.idle, i)
			if e.id == id do e.call = nil
		}
	}}
}

// AbstractIdleValue / GlobalIdleValue: computed while idle, or on first use. Must not move after idle_value_init.
Idle_Value :: struct($T: typeid) {
	data:           rawptr,
	executor:       proc(data: rawptr) -> T,
	handle:         Disposable,
	is_initialized: bool,
	value:          T,
}

idle_value_init :: proc(v: ^Idle_Value($T), data: rawptr, executor: proc(data: rawptr) -> T) {
	v^ = {data = data, executor = executor}
	v.handle = run_when_global_idle(v, proc(data: rawptr, _: Idle_Deadline) {
		idle := cast(^Idle_Value(T))data
		idle.value = idle.executor(idle.data)
		idle.is_initialized = true
	})
}

idle_value_get :: proc(v: ^Idle_Value($T)) -> T {
	if !v.is_initialized {
		dispose(&v.handle)
		v.value = v.executor(v.data)
		v.is_initialized = true
	}
	return v.value
}

// Does not touch a computed value: its owner checks is_initialized.
idle_value_destroy :: proc(v: ^Idle_Value($T)) {
	dispose(&v.handle)
}

// ---------------------------------------------------------------------------------------------------------------------
// Thread pool (replaces web workers)

Job_Id :: distinct u64 // 0 = no job

Job :: struct {
	id:        Job_Id,
	data:      rawptr,
	work:      proc(data: rawptr, job: ^Job),
	done:      proc(data: rawptr, cancelled: bool),
	cancelled: bool, // atomic
}

// Long-running work polls this and returns early.
job_is_cancelled :: proc(job: ^Job) -> bool {
	return intrinsics.atomic_load(&job.cancelled)
}

// Runs `work` on a pool thread and then ALWAYS `done` on the main thread, which is the place to free `data`.
// `work` may only touch data that nobody else mutates meanwhile. A job cancelled before it starts skips `work`.
job_run :: proc(data: rawptr, work: proc(data: rawptr, job: ^Job), done: proc(data: rawptr, cancelled: bool)) -> Job_Id {
	loop.last_id += 1
	job := new(Job, async_heap())
	job^ = {id = Job_Id(loop.last_id), data = data, work = work, done = done}
	if loop.running.allocator.procedure == nil do loop.running.allocator = async_heap()
	loop.running[job.id] = job

	sync.mutex_lock(&shared.mutex)
	defer sync.mutex_unlock(&shared.mutex)
	push(&shared.jobs, job)
	if shared.idle_workers < queue.len(shared.jobs) && len(shared.workers) < max(1, os.get_processor_core_count() - 1) {
		if shared.workers.allocator.procedure == nil do shared.workers.allocator = async_heap()
		append(&shared.workers, thread.create_and_start(worker_main))
	}
	sync.cond_signal(&shared.job_cond)
	return job.id
}

job_cancel :: proc(id: Job_Id) {
	if job, ok := loop.running[id]; ok do intrinsics.atomic_store(&job.cancelled, true)
}

@(private = "file")
worker_main :: proc() {
	sync.mutex_lock(&shared.mutex)
	for {
		job, ok := queue.pop_front_safe(&shared.jobs)
		if !ok {
			if shared.quit do break
			shared.idle_workers += 1
			sync.cond_wait(&shared.job_cond, &shared.mutex)
			shared.idle_workers -= 1
			continue
		}
		sync.mutex_unlock(&shared.mutex)
		if !job_is_cancelled(job) do job.work(job.data, job)
		free_all(context.temp_allocator)
		main_queue_post(job, proc(data: rawptr) {
			finished := cast(^Job)data
			delete_key(&loop.running, finished.id)
			if finished.done != nil do finished.done(finished.data, job_is_cancelled(finished))
			free(finished, async_heap())
		})
		sync.mutex_lock(&shared.mutex)
	}
	sync.mutex_unlock(&shared.mutex)
}

// ---------------------------------------------------------------------------------------------------------------------
// Timer classes. All are plain structs that must not move while a timer is pending.

// The zero value is ready to use.
Timeout_Timer :: struct {
	token:       Timer,
	data:        rawptr,
	runner:      proc(data: rawptr),
	is_disposed: bool,
}

timeout_timer_destroy :: proc(t: ^Timeout_Timer) {
	timeout_timer_cancel(t)
	t.is_disposed = true
}

timeout_timer_cancel :: proc(t: ^Timeout_Timer) {
	clear_timeout(t.token)
	t.token = 0
}

timeout_timer_cancel_and_set :: proc(t: ^Timeout_Timer, data: rawptr, runner: proc(data: rawptr), ms: f64) {
	assert(!t.is_disposed, "Calling 'cancelAndSet' on a disposed TimeoutTimer")
	timeout_timer_cancel(t)
	t.data = data
	t.runner = runner
	t.token = set_timeout(ms, t, proc(data: rawptr) {
		timer := cast(^Timeout_Timer)data
		timer.token = 0
		timer.runner(timer.data)
	})
}

timeout_timer_set_if_not_set :: proc(t: ^Timeout_Timer, data: rawptr, runner: proc(data: rawptr), ms: f64) {
	assert(!t.is_disposed, "Calling 'setIfNotSet' on a disposed TimeoutTimer")
	if t.token == 0 do timeout_timer_cancel_and_set(t, data, runner, ms)
}

// The zero value is ready to use.
Interval_Timer :: struct {
	token:       Timer,
	is_disposed: bool,
}

interval_timer_cancel :: proc(t: ^Interval_Timer) {
	clear_timeout(t.token)
	t.token = 0
}

interval_timer_cancel_and_set :: proc(t: ^Interval_Timer, data: rawptr, runner: proc(data: rawptr), interval_ms: f64) {
	assert(!t.is_disposed, "Calling 'cancelAndSet' on a disposed IntervalTimer")
	interval_timer_cancel(t)
	t.token = set_interval(interval_ms, data, runner)
}

interval_timer_destroy :: proc(t: ^Interval_Timer) {
	interval_timer_cancel(t)
	t.is_disposed = true
}

Run_Once_Scheduler :: struct {
	data:          rawptr,
	runner:        proc(data: rawptr),
	delay:         f64, // milliseconds; may be changed at any time
	timeout_token: Timer,
}

run_once_scheduler_init :: proc(s: ^Run_Once_Scheduler, data: rawptr, runner: proc(data: rawptr), delay: f64) {
	s^ = {data = data, runner = runner, delay = delay}
}

run_once_scheduler_destroy :: proc(s: ^Run_Once_Scheduler) {
	run_once_scheduler_cancel(s)
	s.runner = nil
}

run_once_scheduler_cancel :: proc(s: ^Run_Once_Scheduler) {
	clear_timeout(s.timeout_token)
	s.timeout_token = 0
}

// Cancels the previous run, if any. nil uses the configured delay.
run_once_scheduler_schedule :: proc(s: ^Run_Once_Scheduler, delay: Maybe(f64) = nil) {
	run_once_scheduler_cancel(s)
	s.timeout_token = set_timeout(delay.? or_else s.delay, s, proc(data: rawptr) {
		scheduler := cast(^Run_Once_Scheduler)data
		scheduler.timeout_token = 0
		if scheduler.runner != nil do scheduler.runner(scheduler.data)
	})
}

run_once_scheduler_is_scheduled :: proc(s: ^Run_Once_Scheduler) -> bool {
	return s.timeout_token != 0
}

// Runs now if scheduled.
run_once_scheduler_flush :: proc(s: ^Run_Once_Scheduler) {
	if s.timeout_token == 0 do return
	run_once_scheduler_cancel(s)
	if s.runner != nil do s.runner(s.data)
}
