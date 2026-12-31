// Ported from pierre/packages/diffs/src/managers/UniversalRenderingManager.ts (Apache-2.0)
// Runs queued callbacks once in the next animation frame of their document. Main thread only.
package diffs

import "base:runtime"
import "hc:base"
import "hc:dom"

Render_Proc :: proc(data: rawptr, time: f64)

@(private = "file")
Queued_Render :: struct {
	doc:  ^dom.Document,
	data: rawptr,
	call: Render_Proc, // nil = taken out while its frame runs
}

@(private = "file")
Frame :: struct {
	doc:     ^dom.Document,
	request: base.Disposable,
	running: []Queued_Render, // while the frame runs
}

@(private = "file")
state: struct {
	queued: [dynamic]Queued_Render, // in insertion order
	frames: [dynamic]Frame, // one for each document with a requested or running frame
}

// A callback is identified by `data` and `call`; queueing it twice runs it once.
queue_render :: proc(doc: ^dom.Document, data: rawptr, call: Render_Proc) {
	for q in state.queued do if q.data == data && q.call == call && q.doc == doc do return
	if state.queued.allocator.procedure == nil do state.queued.allocator = runtime.heap_allocator()
	append(&state.queued, Queued_Render{doc, data, call})
	for f in state.frames do if f.doc == doc do return
	if state.frames.allocator.procedure == nil do state.frames.allocator = runtime.heap_allocator()
	append(&state.frames, Frame{doc = doc, request = dom.request_animation_frame(doc, doc, run_frame)})
}

// Unlike upstream this also stops a callback that waits in the running frame, since its owner may be freed.
dequeue_render :: proc(data: rawptr, call: Render_Proc) {
	for f in state.frames do for &q in f.running do if q.data == data && q.call == call do q.call = nil
	for q, i in state.queued do if q.data == data && q.call == call {
		ordered_remove(&state.queued, i)
		if !has_queued(q.doc) do cancel_frame(q.doc)
		return
	}
}

// Drops every queued callback of a document. Call it before the document is destroyed.
clear_render_queue :: proc(doc: ^dom.Document) {
	for i := len(state.queued) - 1; i >= 0; i -= 1 do if state.queued[i].doc == doc do ordered_remove(&state.queued, i)
	for f in state.frames do if f.doc == doc do for &q in f.running do q.call = nil
	cancel_frame(doc)
}

@(private = "file")
has_queued :: proc(doc: ^dom.Document) -> bool {
	for q in state.queued do if q.doc == doc do return true
	return false
}

@(private = "file")
cancel_frame :: proc(doc: ^dom.Document) {
	for &f, i in state.frames do if f.doc == doc && f.running == nil {
		base.dispose(&f.request)
		unordered_remove(&state.frames, i)
		return
	}
}

@(private = "file")
run_frame :: proc(data: rawptr, time: f64) {
	doc := (^dom.Document)(data)
	running := make([dynamic]Queued_Render, runtime.heap_allocator())
	defer delete(running)
	kept := 0
	for q in state.queued {
		if q.doc == doc do append(&running, q)
		else {
			state.queued[kept] = q
			kept += 1
		}
	}
	resize(&state.queued, kept)
	for &f in state.frames do if f.doc == doc do f.request, f.running = {}, running[:]

	for i in 0 ..< len(running) do if q := running[i]; q.call != nil do q.call(q.data, time)

	for &f, i in state.frames do if f.doc == doc {
		f.running = nil
		if has_queued(doc) do f.request = dom.request_animation_frame(doc, doc, run_frame)
		else do unordered_remove(&state.frames, i)
		break
	}
}
