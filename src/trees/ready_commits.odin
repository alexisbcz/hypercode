// Ported from pierrecomputer/pierre/packages/trees/src/model/readyCommits.ts (Apache-2.0)
// Shares the main thread between streams and folder pages that are ready to be written into the tree.
package trees

import "base:runtime"
import "core:time"
import "hc:base"

@(private = "file")
FOREGROUND_LIMIT :: 4

@(private)
Turn :: struct {
	id:       u64,
	path:     string, // borrowed until the turn is granted or cancelled; "" = background work
	data:     rawptr,
	call:     proc(data: rawptr),
}

// One turn runs per task of the main queue, so input and frames are handled between commits.
@(private)
Ready_Commits :: struct {
	data:       rawptr,
	is_open:    proc(data: rawptr, path: string) -> bool, // whether the folder is visible and expanded
	waiting:    [dynamic]Turn,
	last_id:    u64,
	scheduled:  bool,
	destroyed:  bool,
	foreground: int,
	allocator:  runtime.Allocator,
}

@(private)
ready_commits_create :: proc(data: rawptr, is_open: proc(data: rawptr, path: string) -> bool, allocator: runtime.Allocator) -> ^Ready_Commits {
	r := new(Ready_Commits, allocator)
	r^ = {data = data, is_open = is_open, allocator = allocator}
	r.waiting.allocator = allocator
	return r
}

// Waiting turns are dropped without a call.
@(private)
ready_commits_destroy :: proc(r: ^Ready_Commits) {
	clear(&r.waiting)
	r.destroyed = true
	if !r.scheduled do ready_commits_free(r) // else the posted task does it
}

@(private = "file")
ready_commits_free :: proc(r: ^Ready_Commits) {
	delete(r.waiting)
	free(r, r.allocator)
}

// Calls back once from a later task, unless the turn is cancelled.
@(private)
ready_commits_wait :: proc(r: ^Ready_Commits, path: string, data: rawptr, call: proc(data: rawptr)) -> (id: u64) {
	r.last_id += 1
	append(&r.waiting, Turn{r.last_id, path, data, call})
	ready_commits_schedule(r)
	return r.last_id
}

// Without effect for 0 and turns that have been granted. Clears the id.
@(private)
ready_commits_cancel :: proc(r: ^Ready_Commits, id: ^u64) {
	if id^ == 0 do return
	for turn, i in r.waiting do if turn.id == id^ {
		ordered_remove(&r.waiting, i)
		break
	}
	id^ = 0
}

@(private = "file")
ready_commits_schedule :: proc(r: ^Ready_Commits) {
	if r.scheduled do return
	r.scheduled = true
	base.main_queue_post(r, ready_commits_dispatch)
}

// Visible open folders go first; after four of them the oldest background job gets a turn. First come, first served otherwise.
@(private = "file")
ready_commits_dispatch :: proc(data: rawptr) {
	r := cast(^Ready_Commits)data
	if r.destroyed {
		ready_commits_free(r)
		return
	}
	prefer_open := r.foreground < FOREGROUND_LIMIT
	chosen := -1
	open := false
	for turn, i in r.waiting {
		foreground := turn.path != "" && r.is_open(r.data, turn.path)
		if chosen < 0 || foreground == prefer_open {
			chosen = i
			open = foreground
		}
		if foreground == prefer_open do break
	}
	r.foreground = r.foreground + 1 if open else 0
	if chosen >= 0 {
		turn := r.waiting[chosen]
		ordered_remove(&r.waiting, chosen)
		turn.call(turn.data) // may destroy `r`; `scheduled` is still set, so it stays allocated
	}
	r.scheduled = false
	if r.destroyed do ready_commits_free(r)
	else if len(r.waiting) > 0 do ready_commits_schedule(r)
	else do r.foreground = 0
}

@(private = "file")
SCROLL_BURST :: 2 * time.Millisecond
@(private = "file")
SCROLL_IDLE :: 32 * time.Millisecond

// Scroll events arrive with the frame cadence. A stream gets a short burst between two of them while a few viewports of rows
// are ready. The timeout releases a tree that stands still.
@(private)
Stream_Scroll_Budget :: struct {
	has_deadline:  bool,
	deadline:      time.Tick,
	has_burst_end: bool,
	burst_end:     time.Tick,
	timer:         base.Timer,
	data:          rawptr,
	wake:          proc(data: rawptr), // set while the stream waits
}

@(private)
stream_scroll_budget_scroll :: proc(b: ^Stream_Scroll_Budget, ahead: bool) {
	now := time.tick_now()
	b.has_deadline = ahead
	b.deadline = time.tick_add(now, SCROLL_IDLE)
	b.has_burst_end = b.wake != nil
	b.burst_end = time.tick_add(now, SCROLL_BURST)
	stream_scroll_budget_wake(b)
}

@(private = "file")
stream_scroll_budget_wake :: proc(b: ^Stream_Scroll_Budget) {
	wake := b.wake
	if wake == nil do return
	stream_scroll_budget_cancel(b)
	wake(b.data)
}

@(private)
stream_scroll_budget_cancel :: proc(b: ^Stream_Scroll_Budget) {
	base.clear_timeout(b.timer)
	b.timer = 0
	b.wake = nil
}

// Returns false when the stream may go on at once; else `wake` is called later. Only one waiter at a time.
@(private)
stream_scroll_budget_wait :: proc(b: ^Stream_Scroll_Budget, data: rawptr, wake: proc(data: rawptr)) -> bool {
	if !b.has_deadline do return false
	now := time.tick_now()
	remaining := time.tick_diff(now, b.deadline)
	if remaining <= 0 {
		b.has_deadline = false
		return false
	}
	if !b.has_burst_end {
		b.has_burst_end = true
		b.burst_end = time.tick_add(now, SCROLL_BURST)
	}
	if time.tick_diff(now, b.burst_end) > 0 do return false
	b.data = data
	b.wake = wake
	b.timer = base.set_timeout(time.duration_milliseconds(remaining), b, proc(data: rawptr) {
		stream_scroll_budget_wake(cast(^Stream_Scroll_Budget)data)
	})
	return true
}
