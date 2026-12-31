// Ported from vscode/src/vs/base/common/async.ts (MIT)
// The replacement for JavaScript promises and the helpers built on them. Main thread only; see promise_from_job for threads.
//
// Ownership: a promise is reference counted. Every procedure that RETURNS a promise gives the caller one reference, which ends
// with promise_release. Promise ARGUMENTS are borrowed; a procedure that needs one longer retains it. Task callbacks follow the
// same rule: they return a reference that the helper releases. Whoever will settle a promise keeps a reference until then.
// Values: a value is borrowed from its promise, so copy it or keep the promise. If the value owns resources, set destroy_value.
package base


Promise_Status :: enum u8 {
	Pending,
	Resolved,
	Rejected,
}

// The part that does not depend on T.
Promise_Header :: struct {
	refs:        int,
	status:      Promise_Status,
	handled:     bool, // someone listened; otherwise a rejection is reported when the promise dies
	error:       Error, // owned
	reactions:   [dynamic]^Reaction,
	sources:     [dynamic]^Promise_Header, // retained, because the value is borrowed from them
	cancel_data: rawptr,
	cancel:      proc(data: rawptr), // only called while pending
	free_value:  proc(h: ^Promise_Header),
}

// DeferredPromise and CancelablePromise are the same type: settle it with promise_resolve / promise_reject.
Promise :: struct($T: typeid) {
	using header:  Promise_Header,
	value:         T,
	destroy_value: proc(value: T), // optional; set by the creator when the value owns resources
}

Promise_Result :: struct($T: typeid) {
	value: T,
	err:   Error,
}

@(private)
Reaction :: struct {
	id:        u64,
	promise:   ^Promise_Header,
	scheduled: bool, // the promise has settled and a microtask will deliver; holds a promise reference
	data:      rawptr,
	call:      rawptr,
	invoke:    proc(r: ^Reaction),
	drop:      proc(data: rawptr),
}

@(private = "file")
reactions: map[u64]^Reaction

@(private = "file")
last_reaction_id: u64

// ---------------------------------------------------------------------------------------------------------------------

promise_create :: proc($T: typeid, destroy_value: proc(value: T) = nil) -> ^Promise(T) {
	p := new(Promise(T), async_heap())
	p.refs = 1
	p.reactions.allocator = async_heap()
	p.sources.allocator = async_heap()
	p.destroy_value = destroy_value
	p.free_value = proc(h: ^Promise_Header) {
		self := cast(^Promise(T))h
		if self.destroy_value != nil do self.destroy_value(self.value)
	}
	return p
}

promise_resolved :: proc(value: $T, destroy_value: proc(value: T) = nil) -> ^Promise(T) {
	p := promise_create(T, destroy_value)
	promise_resolve(p, value)
	return p
}

// `err` is copied.
promise_rejected :: proc($T: typeid, err: Error) -> ^Promise(T) {
	p := promise_create(T)
	promise_reject(p, err)
	return p
}

promise_retain :: proc(p: ^Promise($T)) -> ^Promise(T) {
	p.refs += 1
	return p
}

promise_release :: proc(h: ^Promise_Header) {
	if h == nil do return
	h.refs -= 1
	if h.refs > 0 do return
	h.refs = 1 // callbacks below may retain and release
	for r in h.reactions {
		delete_key(&reactions, r.id)
		if r.drop != nil do r.drop(r.data)
		free(r, async_heap())
	}
	if h.status == .Rejected && !h.handled do on_unexpected_error(h.error)
	// Borrowed values are owned by the sources.
	if h.status == .Resolved && len(h.sources) == 0 do h.free_value(h)
	for source in h.sources do promise_release(source)
	error_destroy(h.error)
	delete(h.reactions)
	delete(h.sources)
	free(h, async_heap())
}

promise_is_settled :: proc(h: ^Promise_Header) -> bool {
	return h.status != .Pending
}

// Takes over the value. Without effect (except destroying the value) when already settled.
promise_resolve :: proc(p: ^Promise($T), value: T) {
	if p.status != .Pending {
		if p.destroy_value != nil do p.destroy_value(value)
		return
	}
	p.value = value
	p.status = .Resolved
	settle(p)
}

// `err` is copied and must not be nil. Without effect when already settled.
promise_reject :: proc(h: ^Promise_Header, err: Error) {
	if h.status != .Pending do return
	assert(err != nil)
	h.error = error_clone(err, async_heap())
	h.status = .Rejected
	settle(h)
}

// Requests cancellation. Without effect when the promise has settled or cannot be cancelled.
promise_cancel :: proc(h: ^Promise_Header) {
	if h.status == .Pending && h.cancel != nil do h.cancel(h.cancel_data)
}

@(private = "file")
settle :: proc(h: ^Promise_Header) {
	pending := h.reactions
	h.reactions = {}
	for r in pending do schedule(r)
	delete(pending)
}

@(private = "file")
schedule :: proc(r: ^Reaction) {
	r.scheduled = true
	r.promise.refs += 1
	queue_microtask(r, proc(data: rawptr) {
		reaction := cast(^Reaction)data
		if reaction.invoke != nil {
			delete_key(&reactions, reaction.id)
			reaction.invoke(reaction)
		}
		promise_release(reaction.promise)
		free(reaction, async_heap())
	})
}

@(private)
promise_react :: proc(h: ^Promise_Header, reaction: Reaction) -> Disposable {
	h.handled = true
	last_reaction_id += 1
	r := new(Reaction, async_heap())
	r^ = reaction
	r.id = last_reaction_id
	r.promise = h
	if reactions.allocator.procedure == nil do reactions.allocator = async_heap()
	reactions[r.id] = r
	if h.status == .Pending do append(&h.reactions, r)
	else do schedule(r)
	return Disposable{nil, r.id, proc(data: rawptr, id: u64) {
		found, ok := reactions[id]
		if !ok do return
		delete_key(&reactions, id)
		drop, drop_data := found.drop, found.data
		if found.scheduled {
			found.invoke = nil // the microtask frees it
		} else {
			for other, i in found.promise.reactions do if other == found {
				ordered_remove(&found.promise.reactions, i)
				break
			}
			free(found, async_heap())
		}
		if drop != nil do drop(drop_data)
	}}
}

// Calls back once, always from a microtask. `value` and `err` are borrowed from the promise. `drop` runs instead of `call` when
// the promise dies unsettled or the returned Disposable is disposed; use it to free `data`.
promise_then :: proc(p: ^Promise($T), data: rawptr, call: proc(data: rawptr, value: T, err: Error), drop: proc(data: rawptr) = nil) -> Disposable {
	return promise_react(p, {data = data, call = rawptr(call), drop = drop, invoke = proc(r: ^Reaction) {
		source := cast(^Promise(T))r.promise
		callback := cast(proc(data: rawptr, value: T, err: Error))r.call
		callback(r.data, source.value, source.error)
	}})
}

// Calls back once the promise has settled either way. Does not count as handling a rejection.
promise_finally :: proc(h: ^Promise_Header, data: rawptr, call: proc(data: rawptr), drop: proc(data: rawptr) = nil) -> Disposable {
	was_handled := h.handled
	d := promise_react(h, {data = data, call = rawptr(call), drop = drop, invoke = proc(r: ^Reaction) {
		callback := cast(proc(data: rawptr))r.call
		callback(r.data)
	}})
	h.handled = was_handled
	return d
}

// Settles `dst` like the settled `src`; dst then keeps src alive, because the value is shared.
@(private)
promise_settle_from :: proc(dst, src: ^Promise($T)) {
	assert(src.status != .Pending)
	if dst.status != .Pending do return
	if src.status == .Rejected {
		promise_reject(dst, src.error)
		return
	}
	src.refs += 1
	append(&dst.sources, cast(^Promise_Header)src)
	promise_resolve(dst, src.value)
}

@(private = "file")
Follow :: struct($T: typeid) {
	dst, src: ^Promise(T),
}

// `dst` settles as soon as `src` does.
promise_follow :: proc(dst, src: ^Promise($T)) {
	f := new(Follow(T), async_heap())
	f^ = {promise_retain(dst), src}
	promise_then(src, f, proc(data: rawptr, _: T, _: Error) {
		follow := cast(^Follow(T))data
		promise_settle_from(follow.dst, follow.src)
		promise_release(follow.dst)
		free(follow, async_heap())
	}, proc(data: rawptr) {
		follow := cast(^Follow(T))data
		promise_release(follow.dst)
		free(follow, async_heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Chaining

@(private = "file")
Chain :: struct($T, $U: typeid) {
	data: rawptr,
	map_: proc(data: rawptr, value: T) -> (U, Error),
	bind: proc(data: rawptr, value: T) -> ^Promise(U),
	out:  ^Promise(U),
}

@(private = "file")
chain_start :: proc(p: ^Promise($T), c: Chain(T, $U)) -> ^Promise(U) {
	chain := new(Chain(T, U), async_heap())
	chain^ = c
	chain.out = promise_create(U)
	promise_then(p, chain, proc(data: rawptr, value: T, err: Error) {
		self := cast(^Chain(T, U))data
		if err != nil {
			promise_reject(self.out, err)
		} else if self.map_ != nil {
			mapped, map_err := self.map_(self.data, value)
			if map_err != nil {
				promise_reject(self.out, map_err)
				error_destroy(map_err)
			} else {
				promise_resolve(self.out, mapped)
			}
		} else {
			next := self.bind(self.data, value)
			promise_follow(self.out, next)
			promise_release(next)
		}
		promise_release(self.out)
		free(self, async_heap())
	}, proc(data: rawptr) {
		self := cast(^Chain(T, U))data
		promise_release(self.out)
		free(self, async_heap())
	})
	return promise_retain(chain.out)
}

// p.then(value => fn(value)). A rejection skips `fn`. The returned error is taken over.
promise_map :: proc(p: ^Promise($T), data: rawptr, fn: proc(data: rawptr, value: T) -> ($U, Error)) -> ^Promise(U) {
	return chain_start(p, Chain(T, U){data = data, map_ = fn})
}

// p.then(value => fn(value)) where `fn` returns another promise.
promise_bind :: proc(p: ^Promise($T), data: rawptr, fn: proc(data: rawptr, value: T) -> ^Promise($U)) -> ^Promise(U) {
	return chain_start(p, Chain(T, U){data = data, bind = fn})
}

// ---------------------------------------------------------------------------------------------------------------------
// Promise.all, Promise.allSettled, Promise.race

@(private = "file")
Join :: struct($T: typeid) {
	refs:    int,
	pending: int,
	items:   []^Promise(T),
	values:  ^Promise([]T),
	results: ^Promise([]Promise_Result(T)),
	race:    ^Promise(T),
}

@(private = "file")
Join_Item :: struct($T: typeid) {
	join:  ^Join(T),
	index: int,
}

@(private = "file")
join_release :: proc(j: ^Join($T)) {
	j.refs -= 1
	if j.refs > 0 do return
	for p in j.items do promise_release(p)
	delete(j.items, async_heap())
	promise_release(j.values)
	promise_release(j.results)
	promise_release(j.race)
	free(j, async_heap())
}

// Hands the item references to a promise whose array points into them.
@(private = "file")
join_finish :: proc(j: ^Join($T), out: ^Promise($A)) {
	for p in j.items {
		p.refs += 1
		append(&out.sources, cast(^Promise_Header)p)
	}
}

@(private = "file")
join_settled :: proc(j: ^Join($T), index: int) {
	source := j.items[index]
	j.pending -= 1
	switch {
	case j.race != nil:
		promise_settle_from(j.race, source)
	case j.values != nil:
		if source.status == .Rejected {
			promise_reject(j.values, source.error)
		} else if j.pending == 0 && j.values.status == .Pending {
			out := make([]T, len(j.items), async_heap())
			for p, i in j.items do out[i] = p.value
			resolve_array(j, j.values, out)
		}
	case j.pending == 0:
		out := make([]Promise_Result(T), len(j.items), async_heap())
		for p, i in j.items do out[i] = {p.value, p.error}
		resolve_array(j, j.results, out)
	}
}

// The array itself lives in a small promise that is a source as well, so it is freed with the last user.
@(private = "file")
resolve_array :: proc(j: ^Join($T), out: ^Promise([]$E), items: []E) {
	holder := promise_resolved(items, proc(value: []E) {delete(value, async_heap())})
	join_finish(j, out)
	promise_settle_from(out, holder)
	promise_release(holder)
}

@(private = "file")
join_start :: proc(j: ^Join($T), promises: []^Promise(T)) {
	j.refs = 1
	j.pending = len(promises)
	j.items = make([]^Promise(T), len(promises), async_heap())
	for p, i in promises do j.items[i] = promise_retain(p)
	for p, i in promises {
		item := new(Join_Item(T), async_heap())
		item^ = {j, i}
		j.refs += 1
		promise_then(p, item, proc(data: rawptr, _: T, _: Error) {
			self := cast(^Join_Item(T))data
			join_settled(self.join, self.index)
			join_release(self.join)
			free(self, async_heap())
		}, proc(data: rawptr) {
			self := cast(^Join_Item(T))data
			join_release(self.join)
			free(self, async_heap())
		})
	}
	if len(promises) == 0 {
		if j.values != nil do resolve_array(j, j.values, []T{})
		if j.results != nil do resolve_array(j, j.results, []Promise_Result(T){})
	}
	join_release(j)
}

// Rejects with the first error. The array is borrowed from the returned promise.
promise_all :: proc(promises: []^Promise($T)) -> ^Promise([]T) {
	j := new(Join(T), async_heap())
	j.values = promise_create([]T)
	out := promise_retain(j.values)
	join_start(j, promises)
	return out
}

// Never rejects. The array is borrowed from the returned promise.
promise_all_settled :: proc(promises: []^Promise($T)) -> ^Promise([]Promise_Result(T)) {
	j := new(Join(T), async_heap())
	j.results = promise_create([]Promise_Result(T))
	out := promise_retain(j.results)
	join_start(j, promises)
	return out
}

// Settles like the first promise that settles.
promise_race :: proc(promises: []^Promise($T)) -> ^Promise(T) {
	j := new(Join(T), async_heap())
	j.race = promise_create(T)
	out := promise_retain(j.race)
	join_start(j, promises)
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Cancellation

@(private = "file")
Cancelable :: struct($T: typeid) {
	source:       ^Cancellation_Token_Source,
	subscription: Disposable,
	inner:        ^Promise(T),
	out:          ^Promise(T),
}

@(private = "file")
cancelable_free :: proc(c: ^Cancelable($T)) {
	dispose(&c.subscription)
	cancellation_token_source_destroy(c.source)
	c.out.cancel = nil
	promise_release(c.out)
	free(c, async_heap())
}

// promise_cancel on the result cancels the token and rejects at once with a cancellation error; a value that arrives later is
// destroyed by its own promise. The token given to `callback` is valid until the promise returned by it settles.
create_cancelable_promise :: proc($T: typeid, data: rawptr, callback: proc(data: rawptr, token: Cancellation_Token) -> ^Promise(T)) -> ^Promise(T) {
	c := new(Cancelable(T), async_heap())
	c.source = cancellation_token_source_create()
	c.inner = callback(data, cancellation_token_source_token(c.source))
	c.out = promise_create(T)
	c.out.cancel_data = c
	c.out.cancel = proc(data: rawptr) {
		cancellation_token_source_cancel((cast(^Cancelable(T))data).source)
	}
	out := promise_retain(c.out)
	c.subscription = cancellation_token_on_cancellation_requested(cancellation_token_source_token(c.source), c, proc(data: rawptr, _: struct{}) {
		promise_reject((cast(^Cancelable(T))data).out, cancellation_error())
	})
	promise_then(c.inner, c, proc(data: rawptr, _: T, _: Error) {
		self := cast(^Cancelable(T))data
		promise_settle_from(self.out, self.inner)
		cancelable_free(self)
	}, proc(data: rawptr) {
		cancelable_free(cast(^Cancelable(T))data)
	})
	promise_release(c.inner) // the reaction sees it alive
	return out
}

@(private = "file")
Token_Race :: struct($T: typeid) {
	src, out:     ^Promise(T),
	on_token:     Disposable,
	on_settled:   Disposable,
	reject:       bool,
	default:      T,
}

@(private = "file")
token_race :: proc(p: ^Promise($T), token: Cancellation_Token, reject: bool, default: T) -> ^Promise(T) {
	r := new(Token_Race(T), async_heap())
	r^ = {src = p, out = promise_create(T), reject = reject, default = default}
	out := promise_retain(r.out)
	r.on_settled = promise_then(p, r, proc(data: rawptr, _: T, _: Error) {
		race := cast(^Token_Race(T))data
		promise_settle_from(race.out, race.src)
		dispose(&race.on_token)
		promise_release(race.out)
		free(race, async_heap())
	}, proc(data: rawptr) {
		race := cast(^Token_Race(T))data
		dispose(&race.on_token)
		promise_release(race.out)
		free(race, async_heap())
	})
	r.on_token = cancellation_token_on_cancellation_requested(token, r, proc(data: rawptr, _: struct{}) {
		race := cast(^Token_Race(T))data
		if race.reject do promise_reject(race.out, cancellation_error())
		else do promise_resolve(race.out, race.default)
		subscription := race.on_settled
		dispose(&subscription) // runs the drop callback, which frees `race`
	})
	return out
}

// Resolves with `default` (nil: the zero value) as soon as the token is cancelled.
race_cancellation :: proc(p: ^Promise($T), token: Cancellation_Token, default: Maybe(T) = nil) -> ^Promise(T) {
	return token_race(p, token, false, default.? or_else T{})
}

// Rejects with a cancellation error as soon as the token is cancelled.
race_cancellation_error :: proc(p: ^Promise($T), token: Cancellation_Token) -> ^Promise(T) {
	return token_race(p, token, true, T{})
}

@(private = "file")
Timeout_Promise :: struct {
	out:      ^Promise(struct{}),
	timer:    Timer,
	on_token: Disposable,
}

@(private = "file")
timeout_finish :: proc(t: ^Timeout_Promise, cancelled: bool) {
	clear_timeout(t.timer)
	dispose(&t.on_token)
	if cancelled do promise_reject(t.out, cancellation_error())
	else do promise_resolve(t.out, struct{}{})
	promise_release(t.out)
	free(t, async_heap())
}

// Resolves after `ms` milliseconds. promise_cancel or the token reject it with a cancellation error.
timeout :: proc(ms: f64, token: Cancellation_Token = nil) -> ^Promise(struct{}) {
	t := new(Timeout_Promise, async_heap())
	t.out = promise_create(struct{})
	out := promise_retain(t.out)
	out.cancel_data = t
	out.cancel = proc(data: rawptr) {timeout_finish(cast(^Timeout_Promise)data, true)}
	t.timer = set_timeout(ms, t, proc(data: rawptr) {timeout_finish(cast(^Timeout_Promise)data, false)})
	t.on_token = cancellation_token_on_cancellation_requested(token, t, proc(data: rawptr, _: struct{}) {
		timeout_finish(cast(^Timeout_Promise)data, true)
	})
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Thread pool

@(private = "file")
Job_Promise :: struct($T: typeid) {
	data:      rawptr,
	work:      proc(data: rawptr, job: ^Job) -> (T, Error),
	free_data: proc(data: rawptr),
	job:       Job_Id,
	out:       ^Promise(T),
	on_token:  Disposable,
	value:     T,
	err:       Error,
	has_value: bool,
}

@(private = "file")
job_promise_cancel :: proc(j: ^Job_Promise($T)) {
	job_cancel(j.job)
	dispose(&j.on_token)
	promise_reject(j.out, cancellation_error())
}

// Runs `work` on a pool thread. `free_data` runs on the main thread when the worker has finished with `data`. An error returned
// by `work` is taken over (error_destroy). Cancelling rejects at once; the late value goes to `destroy_value`.
promise_from_job :: proc(
	data: rawptr,
	work: proc(data: rawptr, job: ^Job) -> ($T, Error),
	free_data: proc(data: rawptr) = nil,
	token: Cancellation_Token = nil,
	destroy_value: proc(value: T) = nil,
) -> ^Promise(T) {
	j := new(Job_Promise(T), async_heap())
	j^ = {data = data, work = work, free_data = free_data, out = promise_create(T, destroy_value)}
	out := promise_retain(j.out)
	out.cancel_data = j
	out.cancel = proc(data: rawptr) {job_promise_cancel(cast(^Job_Promise(T))data)}
	j.job = job_run(j, proc(data: rawptr, job: ^Job) {
		self := cast(^Job_Promise(T))data
		self.value, self.err = self.work(self.data, job)
		self.has_value = self.err == nil
	}, proc(data: rawptr, cancelled: bool) {
		self := cast(^Job_Promise(T))data
		dispose(&self.on_token)
		if self.has_value do promise_resolve(self.out, self.value)
		else if self.err != nil do promise_reject(self.out, self.err)
		else do promise_reject(self.out, cancellation_error())
		error_destroy(self.err)
		if self.free_data != nil do self.free_data(self.data)
		promise_release(self.out)
		free(self, async_heap())
	})
	j.on_token = cancellation_token_on_cancellation_requested(token, j, proc(data: rawptr, _: struct{}) {
		job_promise_cancel(cast(^Job_Promise(T))data)
	})
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Task helpers

// Returns a promise reference, which the helper releases.
Task :: struct($T: typeid) {
	data: rawptr,
	call: proc(data: rawptr) -> ^Promise(T),
}

@(private = "file")
First :: struct($T: typeid) {
	tasks:       []Task(T),
	index:       int,
	should_stop: proc(value: T) -> bool,
	default:     T,
	current:     ^Promise(T),
	out:         ^Promise(T),
}

@(private = "file")
first_free :: proc(f: ^First($T)) {
	promise_release(f.out)
	delete(f.tasks, async_heap())
	free(f, async_heap())
}

@(private = "file")
first_next :: proc(f: ^First($T)) {
	if f.index >= len(f.tasks) {
		promise_resolve(f.out, f.default)
		first_free(f)
		return
	}
	task := f.tasks[f.index]
	f.index += 1
	f.current = task.call(task.data)
	promise_then(f.current, f, proc(data: rawptr, value: T, err: Error) {
		self := cast(^First(T))data
		if err != nil || self.should_stop(value) {
			promise_settle_from(self.out, self.current)
			first_free(self)
		} else {
			first_next(self)
		}
	}, proc(data: rawptr) {first_free(cast(^First(T))data)})
	promise_release(f.current)
}

// Runs the tasks one after the other until `should_stop` accepts a value; `default` (nil: the zero value) when none does.
first :: proc(tasks: []Task($T), should_stop: proc(value: T) -> bool, default: Maybe(T) = nil) -> ^Promise(T) {
	f := new(First(T), async_heap())
	f^ = {tasks = make([]Task(T), len(tasks), async_heap()), should_stop = should_stop, default = default.? or_else T{}, out = promise_create(T)}
	copy(f.tasks, tasks)
	out := promise_retain(f.out)
	first_next(f)
	return out
}

// Runs tasks strictly one after the other. The zero value is ready to use; tasks may differ in type.
Sequencer :: struct {
	current: ^Promise_Header,
}

@(private = "file")
Sequenced :: struct($T: typeid) {
	task: Task(T),
	out:  ^Promise(T),
}

sequencer_queue :: proc(s: ^Sequencer, task: Task($T)) -> ^Promise(T) {
	q := new(Sequenced(T), async_heap())
	q^ = {task, promise_create(T)}
	run := proc(data: rawptr) {
		self := cast(^Sequenced(T))data
		p := self.task.call(self.task.data)
		promise_follow(self.out, p)
		promise_release(p)
		promise_release(self.out)
		free(self, async_heap())
	}
	out := promise_retain(q.out)
	previous := s.current
	out.refs += 1
	s.current = out
	if previous == nil {
		queue_microtask(q, run)
	} else {
		promise_finally(previous, q, run, proc(data: rawptr) {
			self := cast(^Sequenced(T))data
			promise_release(self.out)
			free(self, async_heap())
		})
		promise_release(previous)
	}
	return out
}

// Queued tasks still run.
sequencer_destroy :: proc(s: ^Sequencer) {
	promise_release(s.current)
	s.current = nil
}

Cancellable_Task :: struct($T: typeid) {
	data: rawptr,
	call: proc(data: rawptr, token: Cancellation_Token) -> ^Promise(T),
}

// While one task runs, only the most recently queued one is kept, and runs next.
Throttler :: struct($T: typeid) {
	refs:           int,
	active_promise: ^Promise(T),
	queued_promise: ^Promise(T),
	queued_factory: Cancellable_Task(T),
	source:         ^Cancellation_Token_Source,
}

throttler_create :: proc($T: typeid) -> ^Throttler(T) {
	t := new(Throttler(T), async_heap())
	t.refs = 1
	t.source = cancellation_token_source_create()
	return t
}

@(private = "file")
throttler_release :: proc(t: ^Throttler($T)) {
	t.refs -= 1
	if t.refs > 0 do return
	promise_release(t.active_promise)
	promise_release(t.queued_promise)
	cancellation_token_source_destroy(t.source)
	free(t, async_heap())
}

throttler_queue :: proc(t: ^Throttler($T), factory: Cancellable_Task(T)) -> ^Promise(T) {
	if cancellation_token_is_cancellation_requested(cancellation_token_source_token(t.source)) {
		return promise_rejected(T, error_create("Throttler is disposed"))
	}
	if t.active_promise != nil {
		t.queued_factory = factory
		if t.queued_promise == nil {
			t.queued_promise = promise_create(T)
			t.refs += 1
			promise_finally(t.active_promise, t, proc(data: rawptr) {
				self := cast(^Throttler(T))data
				queued := self.queued_promise
				self.queued_promise = nil
				next := self.queued_factory
				self.queued_factory = {}
				if cancellation_token_is_cancellation_requested(cancellation_token_source_token(self.source)) {
					promise_resolve(queued, T{})
				} else {
					p := throttler_queue(self, next)
					promise_follow(queued, p)
					promise_release(p)
				}
				promise_release(queued)
				throttler_release(self)
			}, proc(data: rawptr) {throttler_release(cast(^Throttler(T))data)})
		}
		return promise_retain(t.queued_promise)
	}

	active := factory.call(factory.data, cancellation_token_source_token(t.source))
	t.active_promise = active
	t.refs += 1
	promise_finally(active, t, proc(data: rawptr) {
		self := cast(^Throttler(T))data
		promise_release(self.active_promise)
		self.active_promise = nil
		throttler_release(self)
	}, proc(data: rawptr) {throttler_release(cast(^Throttler(T))data)})
	return promise_retain(active)
}

// Cancels the token of the running task.
throttler_destroy :: proc(t: ^Throttler($T)) {
	cancellation_token_source_cancel(t.source)
	t.queued_factory = {}
	throttler_release(t)
}

// Debounces a task: it runs once no trigger came for `default_delay` milliseconds. Must not move after delayer_init.
Delayer :: struct($T: typeid) {
	default_delay:      f64,
	timer:              Timer,
	completion_promise: ^Promise(T), // created when a caller wants the result
	task:               Task(T),
	action:             proc(data: rawptr),
}

delayer_init :: proc(d: ^Delayer($T), default_delay: f64) {
	d^ = {default_delay = default_delay}
}

@(private = "file")
delayer_schedule :: proc(d: ^Delayer($T), delay: Maybe(f64)) {
	clear_timeout(d.timer)
	d.timer = set_timeout(delay.? or_else d.default_delay, d, proc(data: rawptr) {
		self := cast(^Delayer(T))data
		completion, task, action := self.completion_promise, self.task, self.action
		self.timer = 0
		self.completion_promise = nil
		self.task = {}
		self.action = nil
		// `self` may be destroyed from here on.
		if action != nil {
			action(task.data)
			if completion != nil do promise_resolve(completion, T{})
		} else {
			result := task.call(task.data)
			if completion != nil do promise_follow(completion, result)
			promise_release(result)
		}
		promise_release(completion)
	})
}

// All triggers of one waiting period share the returned promise. Cancelling rejects it with a cancellation error.
delayer_trigger :: proc(d: ^Delayer($T), task: Task(T), delay: Maybe(f64) = nil) -> ^Promise(T) {
	d.task = task
	d.action = nil
	delayer_schedule(d, delay)
	if d.completion_promise == nil do d.completion_promise = promise_create(T)
	return promise_retain(d.completion_promise)
}

// For a synchronous task whose result nobody needs.
delayer_run :: proc(d: ^Delayer($T), data: rawptr, action: proc(data: rawptr), delay: Maybe(f64) = nil) {
	d.task = {data = data}
	d.action = action
	delayer_schedule(d, delay)
}

delayer_is_triggered :: proc(d: ^Delayer($T)) -> bool {
	return d.timer != 0
}

delayer_cancel :: proc(d: ^Delayer($T)) {
	clear_timeout(d.timer)
	d.timer = 0
	d.task = {}
	d.action = nil
	if completion := d.completion_promise; completion != nil {
		d.completion_promise = nil
		promise_reject(completion, cancellation_error())
		promise_release(completion)
	}
}

delayer_destroy :: proc(d: ^Delayer($T)) {
	delayer_cancel(d)
}

// A Delayer whose tasks never overlap: while one runs, only the last one that became due is kept.
Throttled_Delayer :: struct($T: typeid) {
	delayer:   Delayer(T),
	throttler: ^Throttler(T),
	factory:   Cancellable_Task(T),
}

throttled_delayer_init :: proc(d: ^Throttled_Delayer($T), default_delay: f64) {
	delayer_init(&d.delayer, default_delay)
	d.throttler = throttler_create(T)
}

throttled_delayer_trigger :: proc(d: ^Throttled_Delayer($T), factory: Cancellable_Task(T), delay: Maybe(f64) = nil) -> ^Promise(T) {
	d.factory = factory
	return delayer_trigger(&d.delayer, Task(T){d, proc(data: rawptr) -> ^Promise(T) {
		self := cast(^Throttled_Delayer(T))data
		return throttler_queue(self.throttler, self.factory)
	}}, delay)
}

throttled_delayer_is_triggered :: proc(d: ^Throttled_Delayer($T)) -> bool {
	return delayer_is_triggered(&d.delayer)
}

throttled_delayer_cancel :: proc(d: ^Throttled_Delayer($T)) {
	delayer_cancel(&d.delayer)
}

throttled_delayer_destroy :: proc(d: ^Throttled_Delayer($T)) {
	delayer_destroy(&d.delayer)
	throttler_destroy(d.throttler)
}

// ---------------------------------------------------------------------------------------------------------------------
// AsyncIterableProducer: a stream of values for one consumer. Values emitted before it subscribes are kept.

Async_Iterable_Producer :: struct($T: typeid) {
	refs:        int,
	values:      [dynamic]T, // from `next`
	next:        int,
	is_done:     bool,
	error:       Error, // owned
	on_item:     proc(data: rawptr, item: T),
	on_done:     proc(data: rawptr, err: Error),
	data:        rawptr,
	iteration:   u64, // tells an old subscription from the current one
	is_consumed: bool,
	is_pumping:  bool,
	sources:     [dynamic]^Promise_Header, // retained, because values may point into them
	upstreams:   [dynamic]^Async_Iterable_Producer(T), // retained for the same reason
	source:      ^Cancellation_Token_Source, // only for cancelable producers
}

// Reference counted like promises: the producing side keeps a reference until it calls finish or reject.
async_iterable_producer_create :: proc($T: typeid) -> ^Async_Iterable_Producer(T) {
	p := new(Async_Iterable_Producer(T), async_heap())
	p.refs = 1
	p.values.allocator = async_heap()
	p.sources.allocator = async_heap()
	p.upstreams.allocator = async_heap()
	return p
}

async_iterable_producer_retain :: proc(p: ^Async_Iterable_Producer($T)) -> ^Async_Iterable_Producer(T) {
	p.refs += 1
	return p
}

async_iterable_producer_release :: proc(p: ^Async_Iterable_Producer($T)) {
	if p == nil do return
	p.refs -= 1
	if p.refs > 0 do return
	for source in p.sources do promise_release(source)
	for up in p.upstreams do async_iterable_producer_release(up)
	delete(p.sources)
	delete(p.upstreams)
	delete(p.values)
	error_destroy(p.error)
	if p.source != nil do cancellation_token_source_destroy(p.source)
	free(p, async_heap())
}

// AsyncIterableProducer.EMPTY
async_iterable_producer_empty :: proc($T: typeid) -> ^Async_Iterable_Producer(T) {
	p := async_iterable_producer_create(T)
	async_iterable_producer_finish(p)
	return p
}

// Without effect after finish or reject.
async_iterable_producer_emit_one :: proc(p: ^Async_Iterable_Producer($T), value: T) {
	if p.is_done do return
	append(&p.values, value)
	producer_pump(p)
}

async_iterable_producer_emit_many :: proc(p: ^Async_Iterable_Producer($T), values: []T) {
	if p.is_done || len(values) == 0 do return
	append(&p.values, ..values)
	producer_pump(p)
}

async_iterable_producer_finish :: proc(p: ^Async_Iterable_Producer($T)) {
	if p.is_done do return
	p.is_done = true
	producer_pump(p)
}

// `err` is copied. Values emitted before are still delivered.
async_iterable_producer_reject :: proc(p: ^Async_Iterable_Producer($T), err: Error) {
	if p.is_done do return
	p.error = error_clone(err, async_heap())
	p.is_done = true
	producer_pump(p)
}

@(private = "file")
producer_pump :: proc(p: ^Async_Iterable_Producer($T)) {
	if p.is_pumping || !p.is_consumed do return
	p.is_pumping = true
	p.refs += 1
	queue_microtask(p, proc(data: rawptr) {
		self := cast(^Async_Iterable_Producer(T))data
		self.is_pumping = false
		for self.is_consumed && self.next < len(self.values) {
			item := self.values[self.next]
			self.next += 1
			if self.next == len(self.values) {
				clear(&self.values)
				self.next = 0
			}
			self.on_item(self.data, item)
		}
		if self.is_consumed && self.is_done {
			self.is_consumed = false
			self.on_done(self.data, self.error)
			async_iterable_producer_release(self)
		}
		async_iterable_producer_release(self)
	})
}

// `for await (const item of p)`: calls back from microtasks, then `on_done` once, with the error of a rejected stream. Disposing
// ends the loop early, without on_done; always dispose the result in the end. Only one loop at a time.
async_iterable_producer_for_each :: proc(
	p: ^Async_Iterable_Producer($T),
	data: rawptr,
	on_item: proc(data: rawptr, item: T),
	on_done: proc(data: rawptr, err: Error),
) -> Disposable {
	assert(!p.is_consumed, "The producer already has a consumer")
	Loop :: struct {
		producer:  ^Async_Iterable_Producer(T),
		iteration: u64,
	}
	p.data = data
	p.on_item = on_item
	p.on_done = on_done
	p.iteration += 1
	p.is_consumed = true
	p.refs += 2 // the loop and the returned disposable
	producer_pump(p)
	l := new(Loop, async_heap())
	l^ = {p, p.iteration}
	return to_disposable(l, proc(data: rawptr) {
		self := cast(^Loop)data
		if self.producer.is_consumed && self.producer.iteration == self.iteration {
			self.producer.is_consumed = false
			async_iterable_producer_release(self.producer)
		}
		async_iterable_producer_release(self.producer)
		free(self, async_heap())
	})
}

// Emits the items of one array.
async_iterable_producer_from_promise :: proc(promise: ^Promise([]$T)) -> ^Async_Iterable_Producer(T) {
	p := async_iterable_producer_create(T)
	keep := cast(^Promise_Header)promise
	keep.refs += 1
	append(&p.sources, keep)
	promise_then(promise, async_iterable_producer_retain(p), proc(data: rawptr, value: []T, err: Error) {
		self := cast(^Async_Iterable_Producer(T))data
		if err != nil do async_iterable_producer_reject(self, err)
		else do async_iterable_producer_emit_many(self, value)
		async_iterable_producer_finish(self)
		async_iterable_producer_release(self)
	}, proc(data: rawptr) {async_iterable_producer_release(cast(^Async_Iterable_Producer(T))data)})
	return p
}

@(private = "file")
Merge :: struct($T: typeid) {
	out:     ^Async_Iterable_Producer(T),
	pending: int,
	refs:    int,
	filter:  proc(data: rawptr, item: T) -> bool,
	data:    rawptr,
	loops:   Disposable_Store,
}

@(private = "file")
merge_release :: proc(m: ^Merge($T)) {
	m.refs -= 1
	if m.refs > 0 do return
	async_iterable_producer_release(m.out)
	store_destroy(&m.loops)
	free(m, async_heap())
}

@(private = "file")
merge_done :: proc(m: ^Merge($T), err: Error) {
	m.pending -= 1
	if err != nil do async_iterable_producer_reject(m.out, err)
	else if m.pending == 0 do async_iterable_producer_finish(m.out)
	merge_release(m)
}

// Emits each value as soon as its promise resolves. The first rejection ends the stream.
async_iterable_producer_from_promises_resolve_order :: proc(promises: []^Promise($T)) -> ^Async_Iterable_Producer(T) {
	p := async_iterable_producer_create(T)
	if len(promises) == 0 do async_iterable_producer_finish(p)
	m := new(Merge(T), async_heap())
	m^ = {out = async_iterable_producer_retain(p), pending = len(promises), refs = len(promises) + 1}
	for promise in promises {
		promise.refs += 1
		append(&p.sources, cast(^Promise_Header)promise)
		promise_then(promise, m, proc(data: rawptr, value: T, err: Error) {
			self := cast(^Merge(T))data
			if err == nil do async_iterable_producer_emit_one(self.out, value)
			merge_done(self, err)
		}, proc(data: rawptr) {merge_release(cast(^Merge(T))data)})
	}
	merge_release(m)
	return p
}

@(private = "file")
merge_start :: proc(producers: []^Async_Iterable_Producer($T), data: rawptr, filter: proc(data: rawptr, item: T) -> bool) -> ^Async_Iterable_Producer(T) {
	p := async_iterable_producer_create(T)
	if len(producers) == 0 do async_iterable_producer_finish(p)
	m := new(Merge(T), async_heap())
	m^ = {out = async_iterable_producer_retain(p), pending = len(producers), refs = len(producers) + 1, filter = filter, data = data}
	for producer in producers {
		append(&p.upstreams, async_iterable_producer_retain(producer))
		store_add(&m.loops, async_iterable_producer_for_each(producer, m, proc(data: rawptr, item: T) {
			self := cast(^Merge(T))data
			if self.filter == nil || self.filter(self.data, item) do async_iterable_producer_emit_one(self.out, item)
		}, proc(data: rawptr, err: Error) {merge_done(cast(^Merge(T))data, err)}))
	}
	merge_release(m)
	return p
}

// Emits the values of all producers as they arrive. The first error ends the stream.
async_iterable_producer_merge :: proc(producers: []^Async_Iterable_Producer($T)) -> ^Async_Iterable_Producer(T) {
	return merge_start(producers, nil, nil)
}

// Also upstream's coalesce(): filter with a test for the empty value.
async_iterable_producer_filter :: proc(producer: ^Async_Iterable_Producer($T), data: rawptr, filter: proc(data: rawptr, item: T) -> bool) -> ^Async_Iterable_Producer(T) {
	producers := [1]^Async_Iterable_Producer(T){producer}
	return merge_start(producers[:], data, filter)
}

// The token passed to `callback` is cancelled by async_iterable_producer_cancel, which also rejects the result.
create_cancelable_async_iterable_producer :: proc($T: typeid, data: rawptr, callback: proc(data: rawptr, token: Cancellation_Token) -> ^Async_Iterable_Producer(T)) -> ^Async_Iterable_Producer(T) {
	source := cancellation_token_source_create()
	inner := callback(data, cancellation_token_source_token(source))
	producers := [1]^Async_Iterable_Producer(T){inner}
	p := merge_start(producers[:], nil, nil)
	async_iterable_producer_release(inner)
	p.source = source
	return p
}

async_iterable_producer_cancel :: proc(p: ^Async_Iterable_Producer($T)) {
	if p.source == nil do return
	p.refs += 1
	cancellation_token_source_cancel(p.source)
	async_iterable_producer_reject(p, cancellation_error())
	async_iterable_producer_release(p)
}

