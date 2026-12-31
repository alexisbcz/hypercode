// Shared primitives for every ported package: Disposable, Listener, Event, Emitter.
// Semantics follow vscode/src/vs/base/common/{lifecycle,event}.ts (MIT). Main thread only.
package base

import "base:runtime"

// A plain value; the zero value disposes to nothing.
Disposable :: struct {
	data:    rawptr,
	id:      u64,
	dispose: proc(data: rawptr, id: u64),
}

// Safe to call twice: clears the value first.
dispose :: proc(d: ^Disposable) {
	v := d^
	d^ = {}
	if v.dispose != nil do v.dispose(v.data, v.id)
}

Disposable_Store :: struct {
	items:    [dynamic]Disposable,
	disposed: bool,
}

// Do not add the same item twice: upstream's Set ignores that, this list would dispose it twice.
// Adding to a disposed store disposes the item at once (upstream only warns and leaks it).
store_add :: proc(s: ^Disposable_Store, d: Disposable) {
	if s.disposed {
		v := d
		dispose(&v)
		return
	}
	append(&s.items, d)
}

// Disposes the items in insertion order; the store stays usable.
store_clear :: proc(s: ^Disposable_Store) {
	items := s.items
	s.items = {}
	for &d in items do dispose(&d)
	delete(items)
}

store_destroy :: proc(s: ^Disposable_Store) {
	s.disposed = true
	store_clear(s)
}

// Pointers inside the event value are borrowed for the duration of the call.
Listener :: struct($T: typeid) {
	data: rawptr,
	call: proc(data: rawptr, event: T),
}

// Something that can be subscribed to without owning the emitter.
Event :: struct($T: typeid) {
	data:      rawptr,
	subscribe: proc(data: rawptr, listener: Listener(T)) -> Disposable,
}

event_subscribe :: proc(e: Event($T), data: rawptr, call: proc(data: rawptr, event: T)) -> Disposable {
	if e.subscribe == nil do return {}
	return e.subscribe(e.data, Listener(T){data, call})
}

@(private = "file")
Entry :: struct($T: typeid) {
	id:       u64, // 0 = removed while firing
	listener: Listener(T),
}

@(private = "file")
Delivery :: struct($T: typeid) {
	event:     T,
	next, end: int,
}

// Heap state outlives the emitter while subscriptions exist, so late disposal is safe.
Emitter_State :: struct($T: typeid) {
	entries:   [dynamic]Entry(T),
	next_id:   u64,
	refs:      int, // 1 for the emitter, 1 for each live subscription, 1 for each running fire
	firing:    int,
	current:   ^Delivery(T), // the running fire, on its caller's stack
	disposed:  bool,
	allocator: runtime.Allocator,
}

// The zero value is ready to use.
Emitter :: struct($T: typeid) {
	state: ^Emitter_State(T),
}

@(private = "file")
state_release :: proc(s: ^Emitter_State($T)) {
	s.refs -= 1
	if s.refs == 0 {
		delete(s.entries)
		free(s, s.allocator)
	}
}

@(private = "file")
state_get :: proc(e: ^Emitter($T)) -> ^Emitter_State(T) {
	if e.state == nil {
		s := new(Emitter_State(T))
		s.allocator = context.allocator
		s.entries.allocator = context.allocator
		s.refs = 1
		e.state = s
	}
	return e.state
}

@(private = "file")
state_subscribe :: proc(s: ^Emitter_State($T), listener: Listener(T)) -> Disposable {
	if s.disposed do return {}
	s.next_id += 1
	s.refs += 1
	append(&s.entries, Entry(T){s.next_id, listener})
	return Disposable{s, s.next_id, proc(data: rawptr, id: u64) {
		st := cast(^Emitter_State(T))data
		for &entry, i in st.entries {
			if entry.id != id do continue
			if st.firing > 0 do entry.id = 0
			else do ordered_remove(&st.entries, i)
			break
		}
		state_release(st)
	}}
}

subscribe :: proc(e: ^Emitter($T), data: rawptr, call: proc(data: rawptr, event: T)) -> Disposable {
	return state_subscribe(state_get(e), Listener(T){data, call})
}

// The returned Event is valid while the emitter is alive.
emitter_event :: proc(e: ^Emitter($T)) -> Event(T) {
	return Event(T){state_get(e), proc(data: rawptr, listener: Listener(T)) -> Disposable {
		return state_subscribe(cast(^Emitter_State(T))data, listener)
	}}
}

emitter_has_listeners :: proc(e: ^Emitter($T)) -> bool {
	if e.state == nil do return false
	for entry in e.state.entries do if entry.id != 0 do return true
	return false
}

@(private = "file")
deliver :: proc(s: ^Emitter_State($T), d: ^Delivery(T)) {
	for d.next < d.end && !s.disposed {
		entry := s.entries[d.next]
		d.next += 1
		if entry.id != 0 && entry.listener.call != nil do entry.listener.call(entry.listener.data, d.event)
	}
}

// Listeners added during a fire are not called by it; removed ones are skipped.
// Re-entrant like upstream: a nested fire first finishes delivering the running event, then delivers its own.
fire :: proc(e: ^Emitter($T), event: T) {
	s := e.state
	if s == nil || s.disposed do return
	s.refs += 1
	s.firing += 1
	if s.current != nil do deliver(s, s.current)
	d := Delivery(T){event = event, end = len(s.entries)}
	s.current = &d
	deliver(s, &d)
	s.current = nil
	s.firing -= 1
	if s.firing == 0 {
		kept := 0
		for entry in s.entries do if entry.id != 0 {
			s.entries[kept] = entry
			kept += 1
		}
		resize(&s.entries, kept)
	}
	state_release(s)
}

emitter_destroy :: proc(e: ^Emitter($T)) {
	s := e.state
	if s == nil do return
	e.state = nil
	s.disposed = true
	if s.firing == 0 do clear(&s.entries)
	else do for &entry in s.entries do entry.id = 0
	state_release(s)
}
