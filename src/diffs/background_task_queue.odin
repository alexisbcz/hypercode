// Ported from pierre/packages/diffs/src/managers/BackgroundTaskQueue.ts (Apache-2.0)
// Runs callbacks in their own main-thread tasks, for work done a slice at a time so that it does not block the window.
package diffs

import "base:runtime"
import "hc:base"

// How long one background task works before it queues itself again.
BACKGROUND_TASK_BUDGET_MS :: 1

Background_Task :: proc(data: rawptr)

@(private = "file")
Queued_Task :: struct {
	id:   uintptr,
	data: rawptr,
	call: Background_Task,
}

@(private = "file")
state: struct {
	tasks:   [dynamic]Queued_Task,
	last_id: uintptr,
}

// Queues a callback to run once in its own task, with no minimum delay.
queue_background_task :: proc(data: rawptr, call: Background_Task) {
	for t in state.tasks do if t.data == data && t.call == call do return
	if state.tasks.allocator.procedure == nil do state.tasks.allocator = runtime.heap_allocator()
	state.last_id += 1
	append(&state.tasks, Queued_Task{state.last_id, data, call})
	base.main_queue_post(rawptr(state.last_id), run_task)
}

// Takes a queued callback back out before it runs.
dequeue_background_task :: proc(data: rawptr, call: Background_Task) {
	for t, i in state.tasks do if t.data == data && t.call == call {
		ordered_remove(&state.tasks, i)
		return
	}
}

@(private = "file")
run_task :: proc(data: rawptr) {
	id := uintptr(data)
	for t, i in state.tasks do if t.id == id {
		ordered_remove(&state.tasks, i)
		t.call(t.data)
		return
	}
}
