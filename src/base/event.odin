// Ported from vscode/src/vs/base/common/event.ts (MIT)
// Completes core.odin (Event, Emitter): an emitter with hooks, event combinators and special emitters.
//
// Combinators return an Event that belongs to `store`: it is valid until the store is cleared, which also unsubscribes it from
// its source. Like upstream they subscribe to the source only while they have listeners, and all listeners share their state.
// Upstream's `Event.chain(e, $ => $.map(..).filter(..))` is written as nested calls: event_filter(event_map(e, ..), ..).
package base

import "base:intrinsics"

// ---------------------------------------------------------------------------------------------------------------------
// Emitter with hooks

// Emitters that share a queue deliver in firing order: an event fired by a listener waits until the current event has reached
// all of its listeners. Must outlive its emitters.
Event_Delivery_Queue :: struct {
	i, end:  int,
	current: rawptr, // emitter state
	value:   rawptr, // points into the running hook_emitter_fire
	deliver: proc(q: ^Event_Delivery_Queue),
}

@(private = "file")
queue_reset :: proc(q: ^Event_Delivery_Queue) {
	q.i = q.end // stops the running delivery
	q.current = nil
	q.value = nil
}

// All fields are optional.
Emitter_Options :: struct {
	data:                        rawptr,
	on_will_add_first_listener:  proc(data: rawptr),
	on_did_add_first_listener:   proc(data: rawptr),
	on_will_remove_listener:     proc(data: rawptr),
	on_did_remove_last_listener: proc(data: rawptr), // also called when the emitter is destroyed
	delivery_queue:              ^Event_Delivery_Queue,
}

@(private = "file")
Hook_Entry :: struct($T: typeid) {
	id:       u64, // 0 = removed during delivery
	listener: Listener(T),
}

Hook_Emitter_State :: struct($T: typeid) {
	refs:      int, // the emitter, each live subscription, each running procedure
	options:   Emitter_Options,
	entries:   [dynamic]Hook_Entry(T),
	next_id:   u64,
	size:      int,
	disposed:  bool,
	own_queue: Event_Delivery_Queue,
}

// Upstream's Emitter with EmitterOptions and its strict delivery order. Use core.odin's Emitter when neither matters.
Hook_Emitter :: struct($T: typeid) {
	state: ^Hook_Emitter_State(T),
}

@(private = "file")
hook_release :: proc(s: ^Hook_Emitter_State($T)) {
	s.refs -= 1
	if s.refs > 0 do return
	delete(s.entries)
	free(s, async_heap())
}

@(private = "file")
hook_queue :: proc(s: ^Hook_Emitter_State($T)) -> ^Event_Delivery_Queue {
	return s.options.delivery_queue if s.options.delivery_queue != nil else &s.own_queue
}

hook_emitter_init :: proc(e: ^Hook_Emitter($T), options: Emitter_Options = {}) {
	e.state = new(Hook_Emitter_State(T), async_heap())
	e.state.refs = 1
	e.state.options = options
	e.state.entries.allocator = async_heap()
}

hook_emitter_destroy :: proc(e: ^Hook_Emitter($T)) {
	s := e.state
	if s == nil do return
	e.state = nil
	s.disposed = true
	if q := hook_queue(s); q.current == s do queue_reset(q)
	clear(&s.entries)
	s.size = 0
	if s.options.on_did_remove_last_listener != nil do s.options.on_did_remove_last_listener(s.options.data)
	s.options = {}
	hook_release(s)
}

@(private = "file")
hook_subscribe :: proc(s: ^Hook_Emitter_State($T), listener: Listener(T)) -> Disposable {
	if s.disposed do return {}
	s.refs += 1 // for the subscription
	is_first := s.size == 0
	if is_first && s.options.on_will_add_first_listener != nil do s.options.on_will_add_first_listener(s.options.data)
	s.next_id += 1
	id := s.next_id
	s.size += 1
	append(&s.entries, Hook_Entry(T){id, listener})
	if is_first && s.options.on_did_add_first_listener != nil do s.options.on_did_add_first_listener(s.options.data)
	return Disposable{s, id, proc(data: rawptr, id: u64) {
		state := cast(^Hook_Emitter_State(T))data
		defer hook_release(state)
		if !state.disposed && state.options.on_will_remove_listener != nil do state.options.on_will_remove_listener(state.options.data)
		for &entry, i in state.entries do if entry.id == id {
			if hook_queue(state).current == state do entry.id = 0
			else do ordered_remove(&state.entries, i)
			state.size -= 1
			if state.size == 0 && state.options.on_did_remove_last_listener != nil {
				state.options.on_did_remove_last_listener(state.options.data)
			}
			return
		}
	}}
}

hook_emitter_subscribe :: proc(e: ^Hook_Emitter($T), data: rawptr, call: proc(data: rawptr, event: T)) -> Disposable {
	return hook_subscribe(e.state, Listener(T){data, call})
}

// Valid while the emitter is alive.
hook_emitter_event :: proc(e: ^Hook_Emitter($T)) -> Event(T) {
	return Event(T){e.state, proc(data: rawptr, listener: Listener(T)) -> Disposable {
		return hook_subscribe(cast(^Hook_Emitter_State(T))data, listener)
	}}
}

hook_emitter_has_listeners :: proc(e: ^Hook_Emitter($T)) -> bool {
	return e.state != nil && e.state.size > 0
}

hook_emitter_fire :: proc(e: ^Hook_Emitter($T), event: T) {
	s := e.state
	if s == nil do return
	s.refs += 1
	defer hook_release(s)
	q := hook_queue(s)
	if q.current != nil do q.deliver(q) // finish the running event first
	if len(s.entries) == 0 do return
	value := event
	q.i = 0
	q.end = len(s.entries)
	q.current = s
	q.value = &value
	q.deliver = proc(q: ^Event_Delivery_Queue) {
		state := cast(^Hook_Emitter_State(T))q.current
		state.refs += 1
		defer hook_release(state)
		for q.i < q.end {
			entry := state.entries[q.i]
			q.i += 1 // before the call, which might reenter
			if entry.id != 0 do entry.listener.call(entry.listener.data, (cast(^T)q.value)^)
		}
		// Only the innermost delivery still owns the queue here; nobody indexes the entries any more.
		if q.current == state do queue_reset(q)
		if len(state.entries) != state.size {
			kept := 0
			for entry in state.entries do if entry.id != 0 {
				state.entries[kept] = entry
				kept += 1
			}
			resize(&state.entries, kept)
		}
	}
	q.deliver(q)
}

// ---------------------------------------------------------------------------------------------------------------------
// Combinators

@(private = "file")
Snapshot :: struct($I, $O, $S: typeid) {
	event:        Event(I),
	out:          Hook_Emitter(O),
	subscription: Disposable,
	step:         proc(n: ^Snapshot(I, O, S), event: I), // must not touch `n` after firing
	data:         rawptr,
	fn:           rawptr,
	state:        S,
}

@(private = "file")
snapshot :: proc(event: Event($I), store: ^Disposable_Store, node: Snapshot(I, $O, $S)) -> Event(O) {
	n := new(Snapshot(I, O, S), async_heap())
	n^ = node
	n.event = event
	hook_emitter_init(&n.out, {
		data = n,
		on_will_add_first_listener = proc(data: rawptr) {
			self := cast(^Snapshot(I, O, S))data
			self.subscription = event_subscribe(self.event, self, proc(data: rawptr, event: I) {
				source := cast(^Snapshot(I, O, S))data
				source.step(source, event)
			})
		},
		on_did_remove_last_listener = proc(data: rawptr) {
			dispose(&(cast(^Snapshot(I, O, S))data).subscription)
		},
	})
	store_add(store, to_disposable(n, proc(data: rawptr) {
		self := cast(^Snapshot(I, O, S))data
		hook_emitter_destroy(&self.out)
		free(self, async_heap())
	}))
	return hook_emitter_event(&n.out)
}

event_map :: proc(event: Event($I), data: rawptr, map_fn: proc(data: rawptr, event: I) -> $O, store: ^Disposable_Store) -> Event(O) {
	N :: Snapshot(I, O, struct{})
	return snapshot(event, store, N{data = data, fn = rawptr(map_fn), step = proc(n: ^N, event: I) {
		fn := cast(proc(data: rawptr, event: I) -> O)n.fn
		hook_emitter_fire(&n.out, fn(n.data, event))
	}})
}

event_filter :: proc(event: Event($T), data: rawptr, filter: proc(data: rawptr, event: T) -> bool, store: ^Disposable_Store) -> Event(T) {
	N :: Snapshot(T, T, struct{})
	return snapshot(event, store, N{data = data, fn = rawptr(filter), step = proc(n: ^N, event: T) {
		fn := cast(proc(data: rawptr, event: T) -> bool)n.fn
		if fn(n.data, event) do hook_emitter_fire(&n.out, event)
	}})
}

// Drops the payload.
event_signal :: proc(event: Event($T), store: ^Disposable_Store) -> Event(struct{}) {
	return event_map(event, nil, proc(data: rawptr, event: T) -> struct{} {return {}}, store)
}

// Fires the accumulated value; `last` is nil at first unless `initial` is given.
event_reduce :: proc(
	event: Event($I),
	data: rawptr,
	merge: proc(data: rawptr, last: Maybe($O), event: I) -> O,
	store: ^Disposable_Store,
	initial: Maybe(O) = nil,
) -> Event(O) {
	N :: Snapshot(I, O, Maybe(O))
	return snapshot(event, store, N{data = data, fn = rawptr(merge), state = initial, step = proc(n: ^N, event: I) {
		fn := cast(proc(data: rawptr, last: Maybe(O), event: I) -> O)n.fn
		output := fn(n.data, n.state, event)
		n.state = output
		hook_emitter_fire(&n.out, output)
	}})
}

// Skips an event that equals the previous one. `equals` may be omitted for comparable types.
event_latch :: proc(event: Event($T), store: ^Disposable_Store, equals: proc(a, b: T) -> bool = nil) -> Event(T) {
	N :: Snapshot(T, T, Maybe(T))
	is_equal := equals
	if is_equal == nil {
		when intrinsics.type_is_comparable(T) {
			is_equal = proc(a, b: T) -> bool {return a == b}
		} else {
			panic("event_latch needs `equals` for this type")
		}
	}
	return snapshot(event, store, N{fn = rawptr(is_equal), step = proc(n: ^N, event: T) {
		fn := cast(proc(a, b: T) -> bool)n.fn
		cache, has_cache := n.state.?
		n.state = event
		if !has_cache || !fn(event, cache) do hook_emitter_fire(&n.out, event)
	}})
}

// Fires for each event of each source. The slice is copied.
event_any :: proc(events: []Event($T), store: ^Disposable_Store) -> Event(T) {
	Any :: struct {
		events: []Event(T),
	}
	n := new(Any, async_heap())
	n.events = make([]Event(T), len(events), async_heap())
	copy(n.events, events)
	store_add(store, to_disposable(n, proc(data: rawptr) {
		self := cast(^Any)data
		delete(self.events, async_heap())
		free(self, async_heap())
	}))
	return Event(T){n, proc(data: rawptr, listener: Listener(T)) -> Disposable {
		self := cast(^Any)data
		subscriptions := make([]Disposable, len(self.events), async_heap())
		defer delete(subscriptions, async_heap())
		for source, i in self.events do subscriptions[i] = event_subscribe(source, listener.data, listener.call)
		return combined_disposable(..subscriptions)
	}}
}

// Calls back for the next event only. Unlike the other combinators this subscribes directly.
event_once :: proc(event: Event($T), data: rawptr, call: proc(data: rawptr, event: T)) -> Disposable {
	Once :: struct {
		listener:     Listener(T),
		handle:       Disposable,
		subscription: Disposable,
		subscribing:  bool,
		did_fire:     bool,
	}
	n := new(Once, async_heap())
	n.listener = {data, call}
	n.subscribing = true
	n.handle = to_disposable(n, proc(data: rawptr) {
		self := cast(^Once)data
		dispose(&self.subscription)
		free(self, async_heap())
	})
	subscription := event_subscribe(event, n, proc(data: rawptr, event: T) {
		self := cast(^Once)data
		if self.did_fire do return
		self.did_fire = true
		listener := self.listener
		if !self.subscribing do dispose(&self.handle) // frees `self`
		listener.call(listener.data, event)
	})
	n.subscribing = false
	n.subscription = subscription
	handle := n.handle
	if n.did_fire do dispose(&handle) // the event fired during the subscription
	return handle
}

// Calls the handler once with `initial`, then for each event.
event_run_and_subscribe :: proc(event: Event($T), data: rawptr, handler: proc(data: rawptr, event: T), initial: T) -> Disposable {
	handler(data, initial)
	return event_subscribe(event, data, handler)
}

@(private = "file")
Debounce :: struct($I, $O: typeid) {
	refs:         int,
	destroyed:    bool,
	event:        Event(I),
	out:          Hook_Emitter(O),
	subscription: Disposable,
	data:         rawptr,
	merge:        proc(data: rawptr, last: Maybe(O), event: I) -> O,
	delay:        f64,
	leading:      bool,
	flush:        bool,
	output:       Maybe(O),
	timer:        Timer,
	calls:        int,
}

@(private = "file")
debounce_release :: proc(n: ^Debounce($I, $O)) {
	n.refs -= 1
	if n.refs == 0 do free(n, async_heap())
}

@(private = "file")
debounce_fire :: proc(n: ^Debounce($I, $O)) {
	output, calls := n.output, n.calls
	clear_timeout(n.timer)
	n.timer = 0
	n.output = nil
	n.calls = 0
	if value, ok := output.?; ok && (!n.leading || calls > 1) do hook_emitter_fire(&n.out, value)
}

// Merges the events of one quiet period of `delay` milliseconds and fires the result at its end. With `leading` the first event
// fires at once. With `flush_on_listener_remove` a pending result fires before a listener leaves.
event_debounce :: proc(
	event: Event($I),
	data: rawptr,
	merge: proc(data: rawptr, last: Maybe($O), event: I) -> O,
	store: ^Disposable_Store,
	delay: f64 = 100,
	leading := false,
	flush_on_listener_remove := false,
) -> Event(O) {
	N :: Debounce(I, O)
	n := new(N, async_heap())
	n^ = {refs = 1, event = event, data = data, merge = merge, delay = delay, leading = leading, flush = flush_on_listener_remove}
	hook_emitter_init(&n.out, {
		data = n,
		on_will_add_first_listener = proc(data: rawptr) {
			self := cast(^N)data
			self.subscription = event_subscribe(self.event, self, proc(data: rawptr, event: I) {
				node := cast(^N)data
				node.refs += 1
				defer debounce_release(node)
				node.calls += 1
				node.output = node.merge(node.data, node.output, event)
				if node.leading && node.timer == 0 {
					value := node.output.? or_else {}
					node.output = nil
					hook_emitter_fire(&node.out, value)
					if node.destroyed do return
				}
				clear_timeout(node.timer)
				node.timer = set_timeout(node.delay, node, proc(data: rawptr) {debounce_fire(cast(^N)data)})
			})
		},
		on_will_remove_listener = proc(data: rawptr) {
			self := cast(^N)data
			if self.flush && self.calls > 0 do debounce_fire(self)
		},
		on_did_remove_last_listener = proc(data: rawptr) {dispose(&(cast(^N)data).subscription)},
	})
	store_add(store, to_disposable(n, proc(data: rawptr) {
		self := cast(^N)data
		self.destroyed = true
		clear_timeout(self.timer)
		hook_emitter_destroy(&self.out)
		debounce_release(self)
	}))
	return hook_emitter_event(&n.out)
}

// ---------------------------------------------------------------------------------------------------------------------
// Special emitters. Subscribe to them through their `emitter` field; fire through their own procedures.

// Queues events while paused. A listener must not destroy the emitter while it resumes. Without `merge` they are fired one by one on resume. The zero value is ready to use.
Pauseable_Emitter :: struct($T: typeid) {
	emitter:     Emitter(T),
	paused:      int,
	event_queue: [dynamic]T,
	data:        rawptr,
	merge:       proc(data: rawptr, events: []T) -> T, // optional
}

pauseable_emitter_is_paused :: proc(e: ^Pauseable_Emitter($T)) -> bool {
	return e.paused != 0
}

pauseable_emitter_pause :: proc(e: ^Pauseable_Emitter($T)) {
	e.paused += 1
}

pauseable_emitter_resume :: proc(e: ^Pauseable_Emitter($T)) {
	if e.paused == 0 do return
	e.paused -= 1
	if e.paused > 0 || len(e.event_queue) == 0 do return
	if e.merge != nil {
		events := e.event_queue // firing may pause this emitter again
		e.event_queue = {}
		defer delete(events)
		fire(&e.emitter, e.merge(e.data, events[:]))
		return
	}
	for e.paused == 0 && len(e.event_queue) > 0 {
		event := e.event_queue[0]
		ordered_remove(&e.event_queue, 0)
		fire(&e.emitter, event)
	}
}

pauseable_emitter_fire :: proc(e: ^Pauseable_Emitter($T), event: T) {
	if !emitter_has_listeners(&e.emitter) do return
	if e.paused == 0 {
		fire(&e.emitter, event)
		return
	}
	if e.event_queue.allocator.procedure == nil do e.event_queue.allocator = async_heap()
	append(&e.event_queue, event)
}

pauseable_emitter_destroy :: proc(e: ^Pauseable_Emitter($T)) {
	emitter_destroy(&e.emitter)
	delete(e.event_queue)
	e.event_queue = {}
}

// Collects events for `delay` milliseconds after the first one and fires them merged. Must not move after init.
Debounce_Emitter :: struct($T: typeid) {
	using pauseable: Pauseable_Emitter(T),
	delay:           f64,
	handle:          Timer,
}

debounce_emitter_init :: proc(e: ^Debounce_Emitter($T), data: rawptr, merge: proc(data: rawptr, events: []T) -> T, delay: f64 = 100) {
	e^ = {}
	e.data = data
	e.merge = merge
	e.delay = delay
}

debounce_emitter_fire :: proc(e: ^Debounce_Emitter($T), event: T) {
	if e.handle == 0 {
		pauseable_emitter_pause(&e.pauseable)
		e.handle = set_timeout(e.delay, e, proc(data: rawptr) {
			self := cast(^Debounce_Emitter(T))data
			self.handle = 0
			pauseable_emitter_resume(&self.pauseable)
		})
	}
	pauseable_emitter_fire(&e.pauseable, event)
}

debounce_emitter_destroy :: proc(e: ^Debounce_Emitter($T)) {
	clear_timeout(e.handle)
	e.handle = 0
	pauseable_emitter_destroy(&e.pauseable)
}

// Fires at the end of the current task, merged when `merge` is set. Must not move while events are pending.
Microtask_Emitter :: struct($T: typeid) {
	emitter:       Emitter(T),
	queued_events: [dynamic]T,
	data:          rawptr,
	merge:         proc(data: rawptr, events: []T) -> T, // optional
	pending:       ^Microtask_Flush(T),
	running:       ^Microtask_Flush(T),
}

@(private = "file")
Microtask_Flush :: struct($T: typeid) {
	emitter: ^Microtask_Emitter(T), // nil once the emitter is destroyed
}

microtask_emitter_fire :: proc(e: ^Microtask_Emitter($T), event: T) {
	if !emitter_has_listeners(&e.emitter) do return
	if e.queued_events.allocator.procedure == nil do e.queued_events.allocator = async_heap()
	append(&e.queued_events, event)
	if e.pending != nil do return
	e.pending = new(Microtask_Flush(T), async_heap())
	e.pending.emitter = e
	queue_microtask(e.pending, proc(data: rawptr) {
		flush := cast(^Microtask_Flush(T))data
		defer free(flush, async_heap())
		self := flush.emitter
		if self == nil do return
		// Upstream loses events fired by listeners meanwhile; here they get their own flush.
		events := self.queued_events
		defer delete(events)
		self.queued_events = {}
		self.pending = nil
		if self.merge != nil {
			fire(&self.emitter, self.merge(self.data, events[:]))
			return
		}
		outer := self.running // nested main_queue_drain
		self.running = flush
		for queued in events {
			fire(&self.emitter, queued)
			if flush.emitter == nil do return // a listener destroyed the emitter
		}
		self.running = outer
	})
}

microtask_emitter_destroy :: proc(e: ^Microtask_Emitter($T)) {
	if e.pending != nil do e.pending.emitter = nil
	if e.running != nil do e.running.emitter = nil
	e.pending = nil
	e.running = nil
	emitter_destroy(&e.emitter)
	delete(e.queued_events)
	e.queued_events = {}
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Multiplexed :: struct($T: typeid) {
	owner:    ^Event_Multiplexer(T),
	event:    Event(T),
	listener: Disposable,
}

// Forwards the events of a changing set of sources. Must not move after init.
Event_Multiplexer :: struct($T: typeid) {
	emitter:       Hook_Emitter(T),
	has_listeners: bool,
	events:        [dynamic]^Multiplexed(T),
}

@(private = "file")
multiplexed_hook :: proc(e: ^Multiplexed($T)) {
	e.listener = event_subscribe(e.event, e.owner, proc(data: rawptr, event: T) {
		hook_emitter_fire(&(cast(^Event_Multiplexer(T))data).emitter, event)
	})
}

event_multiplexer_init :: proc(m: ^Event_Multiplexer($T)) {
	m^ = {}
	m.events.allocator = async_heap()
	hook_emitter_init(&m.emitter, {
		data = m,
		on_will_add_first_listener = proc(data: rawptr) {
			self := cast(^Event_Multiplexer(T))data
			self.has_listeners = true
			for e in self.events do multiplexed_hook(e)
		},
		on_did_remove_last_listener = proc(data: rawptr) {
			self := cast(^Event_Multiplexer(T))data
			self.has_listeners = false
			for e in self.events do dispose(&e.listener)
		},
	})
}

event_multiplexer_event :: proc(m: ^Event_Multiplexer($T)) -> Event(T) {
	return hook_emitter_event(&m.emitter)
}

// Dispose the result to remove the source; do so before event_multiplexer_destroy or not at all.
event_multiplexer_add :: proc(m: ^Event_Multiplexer($T), event: Event(T)) -> Disposable {
	e := new(Multiplexed(T), async_heap())
	e^ = {owner = m, event = event}
	append(&m.events, e)
	if m.has_listeners do multiplexed_hook(e)
	return to_disposable(e, proc(data: rawptr) {
		self := cast(^Multiplexed(T))data
		if self.owner != nil {
			dispose(&self.listener)
			for other, i in self.owner.events do if other == self {
				ordered_remove(&self.owner.events, i)
				break
			}
		}
		free(self, async_heap())
	})
}

event_multiplexer_destroy :: proc(m: ^Event_Multiplexer($T)) {
	hook_emitter_destroy(&m.emitter)
	for e in m.events {
		dispose(&e.listener)
		e.owner = nil // freed by its own disposable
	}
	delete(m.events)
	m.events = {}
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Buffered :: struct {
	node:  rawptr, // nil once the wrapped event is gone
	value: rawptr, // owned
	flush: proc(node, value: rawptr),
}

@(private = "file")
Buffer_Level :: struct {
	items: [dynamic]Buffered,
}

// Delays the events of wrapped events while a piece of code runs. The zero value is ready to use.
Event_Bufferer :: struct {
	levels:   [dynamic]^Buffer_Level, // the last one collects
	flushing: [dynamic]^Buffer_Level,
}

event_bufferer_destroy :: proc(b: ^Event_Bufferer) {
	assert(len(b.levels) == 0 && len(b.flushing) == 0)
	delete(b.levels)
	delete(b.flushing)
}

event_bufferer_begin :: proc(b: ^Event_Bufferer) {
	if b.levels.allocator.procedure == nil do b.levels.allocator = async_heap()
	level := new(Buffer_Level, async_heap())
	level.items.allocator = async_heap()
	append(&b.levels, level)
}

// Ends the innermost event_bufferer_begin and delivers what it collected.
event_bufferer_end :: proc(b: ^Event_Bufferer) {
	level := pop(&b.levels)
	if b.flushing.allocator.procedure == nil do b.flushing.allocator = async_heap()
	append(&b.flushing, level)
	for i := 0; i < len(level.items); i += 1 {
		item := level.items[i]
		if item.node != nil do item.flush(item.node, item.value)
		free(item.value, async_heap())
	}
	for other, i in b.flushing do if other == level {
		ordered_remove(&b.flushing, i)
		break
	}
	delete(level.items)
	free(level, async_heap())
}

event_bufferer_buffer_events :: proc(b: ^Event_Bufferer, data: rawptr, fn: proc(data: rawptr)) {
	event_bufferer_begin(b)
	fn(data)
	event_bufferer_end(b)
}

@(private = "file")
Wrap :: struct($T: typeid) {
	bufferer:     ^Event_Bufferer,
	event:        Event(T),
	out:          Hook_Emitter(T),
	subscription: Disposable,
	data:         rawptr,
	reduce:       proc(data: rawptr, last: T, event: T) -> T,
}

// Buffered events are delivered one by one, or as one event when `reduce` is given.
event_bufferer_wrap_event :: proc(
	b: ^Event_Bufferer,
	event: Event($T),
	store: ^Disposable_Store,
	data: rawptr = nil,
	reduce: proc(data: rawptr, last: T, event: T) -> T = nil,
) -> Event(T) {
	N :: Wrap(T)
	n := new(N, async_heap())
	n^ = {bufferer = b, event = event, data = data, reduce = reduce}
	hook_emitter_init(&n.out, {
		data = n,
		on_will_add_first_listener = proc(data: rawptr) {
			self := cast(^N)data
			self.subscription = event_subscribe(self.event, self, proc(data: rawptr, event: T) {
				node := cast(^N)data
				if len(node.bufferer.levels) == 0 {
					hook_emitter_fire(&node.out, event)
					return
				}
				level := node.bufferer.levels[len(node.bufferer.levels) - 1]
				if node.reduce != nil do for item in level.items do if item.node == node {
					last := cast(^T)item.value
					last^ = node.reduce(node.data, last^, event)
					return
				}
				value := new(T, async_heap())
				value^ = event
				append(&level.items, Buffered{node, value, proc(node, value: rawptr) {
					hook_emitter_fire(&(cast(^N)node).out, (cast(^T)value)^)
				}})
			})
		},
		on_did_remove_last_listener = proc(data: rawptr) {dispose(&(cast(^N)data).subscription)},
	})
	store_add(store, to_disposable(n, proc(data: rawptr) {
		self := cast(^N)data
		for level in self.bufferer.levels do for &item in level.items do if item.node == self do item.node = nil
		for level in self.bufferer.flushing do for &item in level.items do if item.node == self do item.node = nil
		hook_emitter_destroy(&self.out)
		free(self, async_heap())
	}))
	return hook_emitter_event(&n.out)
}

// ---------------------------------------------------------------------------------------------------------------------

// Also stands for the interface IValueWithChangeEvent.
Value_With_Change_Event :: struct($T: typeid) {
	on_did_change: Emitter(struct{}),
	value:         T, // read freely, write through value_with_change_event_set
}

value_with_change_event_set :: proc(v: ^Value_With_Change_Event($T), value: T) where intrinsics.type_is_comparable(T) {
	if v.value == value do return
	v.value = value
	fire(&v.on_did_change, struct{}{})
}

value_with_change_event_destroy :: proc(v: ^Value_With_Change_Event($T)) {
	emitter_destroy(&v.on_did_change)
}
