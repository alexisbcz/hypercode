// Ported from vscode/src/vs/platform/files/common/fileService.ts (MIT)
package platform

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "hc:base"

// All file access goes through here. The procedures are called on the main thread and return at once; each operation runs as a
// job on a worker thread, where it calls the provider of the uri. Promises belong to the caller (base.promise_release), their
// values are borrowed from the promise.
File_Service :: struct {
	on_did_change_file_system_provider_registrations: base.Emitter(File_System_Provider_Registration_Event),
	on_will_activate_file_system_provider:            base.Emitter(File_System_Provider_Activation_Event),
	on_did_change_file_system_provider_capabilities:  base.Emitter(File_System_Provider_Capabilities_Change_Event),
	on_did_files_change:                              base.Emitter(^File_Changes_Event), // without correlated events
	on_did_run_operation:                             base.Emitter(File_Operation_Event),
	on_did_watch_error:                               base.Emitter(string),
	internal_on_did_files_change:                     base.Emitter(^File_Changes_Event), // with correlated events
	providers:                                        base.Js_Map(string, ^Provider_Registration),
	watchers:                                         map[string]^Active_Watcher,
	last_correlation_id:                              int,
	shared:                                           ^File_Shared,
}

@(private)
Provider_Registration :: struct {
	service:       ^File_Service,
	scheme:        string,
	provider:      ^File_System_Provider,
	subscriptions: base.Disposable_Store,
}

@(private)
Active_Watcher :: struct {
	disposable: base.Disposable,
	count:      int,
}

// What the jobs share with the service. Freed when both sides are done.
@(private)
File_Shared :: struct {
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	refs:     int,
	running:  int, // jobs on worker threads
	disposed: bool,
	locks:    Keyed_Locks, // upstream's writeQueue
}

// ---------------------------------------------------------------------------------------------------------------------
// Locks by name, served in the order in which the tickets were taken.

@(private)
Keyed_Locks :: struct {
	mutex:       sync.Mutex,
	cond:        sync.Cond,
	last_ticket: u64,
	queues:      map[string][dynamic]u64, // owned keys
}

@(private)
Lock_Ticket :: struct {
	key: string, // owned; "" for none
	id:  u64,
}

@(private)
keyed_locks_take :: proc(l: ^Keyed_Locks, key: string) -> Lock_Ticket {
	sync.mutex_lock(&l.mutex)
	defer sync.mutex_unlock(&l.mutex)
	if l.queues.allocator.procedure == nil do l.queues.allocator = heap()
	l.last_ticket += 1
	if key not_in l.queues do l.queues[strings.clone(key, heap())] = make([dynamic]u64, heap())
	append(&l.queues[key], l.last_ticket)
	return {strings.clone(key, heap()), l.last_ticket}
}

@(private)
keyed_locks_wait :: proc(l: ^Keyed_Locks, ticket: Lock_Ticket) {
	sync.mutex_lock(&l.mutex)
	defer sync.mutex_unlock(&l.mutex)
	for l.queues[ticket.key][0] != ticket.id do sync.cond_wait(&l.cond, &l.mutex)
}

@(private)
keyed_locks_acquire :: proc(l: ^Keyed_Locks, key: string) -> Lock_Ticket {
	ticket := keyed_locks_take(l, key)
	keyed_locks_wait(l, ticket)
	return ticket
}

// Also gives back a ticket that never waited. Accepts an empty ticket.
@(private)
keyed_locks_release :: proc(l: ^Keyed_Locks, ticket: ^Lock_Ticket) {
	if ticket.id == 0 do return
	sync.mutex_lock(&l.mutex)
	defer sync.mutex_unlock(&l.mutex)
	queue := &l.queues[ticket.key]
	if i, found := slice.linear_search(queue[:], ticket.id); found do ordered_remove(queue, i)
	if len(queue) == 0 {
		delete(queue^)
		key, _ := delete_key(&l.queues, ticket.key)
		delete(key, heap())
	}
	sync.cond_broadcast(&l.cond)
	delete(ticket.key, heap())
	ticket^ = {}
}

@(private)
keyed_locks_destroy :: proc(l: ^Keyed_Locks) {
	for key, queue in l.queues {
		delete(key, heap())
		delete(queue)
	}
	delete(l.queues)
}

// ---------------------------------------------------------------------------------------------------------------------

file_service_create :: proc() -> ^File_Service {
	s := new(File_Service, heap())
	base.js_map_init(&s.providers, heap())
	s.watchers.allocator = heap()
	s.shared = new(File_Shared, heap())
	s.shared.refs = 1
	return s
}

// Waits for the operations that are running; those that did not start are cancelled. Providers can be destroyed afterwards.
file_service_destroy :: proc(s: ^File_Service) {
	shared := s.shared
	sync.mutex_lock(&shared.mutex)
	shared.disposed = true
	for shared.running > 0 do sync.cond_wait(&shared.cond, &shared.mutex)
	sync.mutex_unlock(&shared.mutex)

	for key, watcher in s.watchers {
		base.dispose(&watcher.disposable)
		free(watcher, heap())
		delete(key, heap())
	}
	delete(s.watchers)
	cursor: base.Js_Map_Cursor
	for _, r in base.js_map_next(&s.providers, &cursor) do registration_free(r)
	base.js_map_destroy(&s.providers)
	base.emitter_destroy(&s.on_did_change_file_system_provider_registrations)
	base.emitter_destroy(&s.on_will_activate_file_system_provider)
	base.emitter_destroy(&s.on_did_change_file_system_provider_capabilities)
	base.emitter_destroy(&s.on_did_files_change)
	base.emitter_destroy(&s.on_did_run_operation)
	base.emitter_destroy(&s.on_did_watch_error)
	base.emitter_destroy(&s.internal_on_did_files_change)
	file_shared_release(shared)
	free(s, heap())
}

@(private)
file_shared_release :: proc(shared: ^File_Shared) {
	shared.refs -= 1 // main thread only
	if shared.refs > 0 do return
	keyed_locks_destroy(&shared.locks)
	free(shared, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Providers

@(private = "file")
registration_free :: proc(r: ^Provider_Registration) {
	base.store_destroy(&r.subscriptions)
	delete(r.scheme, heap())
	free(r, heap())
}

// The provider stays owned by the caller. It must outlive the operations that use it: unregister it early or destroy the file
// service first. Panics when the scheme has a provider. The disposable must not be used after the service is destroyed.
file_service_register_provider :: proc(s: ^File_Service, scheme: string, provider: ^File_System_Provider) -> base.Disposable {
	fmt.assertf(!base.js_map_has(&s.providers, scheme), "A filesystem provider for the scheme '%s' is already registered.", scheme)
	r := new(Provider_Registration, heap())
	r^ = {service = s, scheme = strings.clone(scheme, heap()), provider = provider}
	base.js_map_set(&s.providers, r.scheme, r)
	base.fire(&s.on_did_change_file_system_provider_registrations, File_System_Provider_Registration_Event{true, r.scheme, provider})
	base.store_add(&r.subscriptions, base.subscribe(&provider.on_did_change_file, r, proc(data: rawptr, changes: []File_Change) {
		registration := cast(^Provider_Registration)data
		service := registration.service
		e: File_Changes_Event
		file_changes_event_init(&e, changes, .Path_Case_Sensitive not_in registration.provider.capabilities, heap())
		defer file_changes_event_destroy(&e, heap())
		// Always emit any event internally
		base.fire(&service.internal_on_did_files_change, &e)
		// Only emit uncorrelated events in the global on_did_files_change
		if !file_changes_event_has_correlation(&e) do base.fire(&service.on_did_files_change, &e)
	}))
	base.store_add(&r.subscriptions, base.subscribe(&provider.on_did_watch_error, r, proc(data: rawptr, message: string) {
		base.fire(&(cast(^Provider_Registration)data).service.on_did_watch_error, message)
	}))
	base.store_add(&r.subscriptions, base.subscribe(&provider.on_did_change_capabilities, r, proc(data: rawptr, _: struct{}) {
		registration := cast(^Provider_Registration)data
		base.fire(&registration.service.on_did_change_file_system_provider_capabilities, File_System_Provider_Capabilities_Change_Event{registration.provider, registration.scheme})
	}))
	return base.to_disposable(r, proc(data: rawptr) {
		registration := cast(^Provider_Registration)data
		service := registration.service
		base.fire(&service.on_did_change_file_system_provider_registrations, File_System_Provider_Registration_Event{false, registration.scheme, registration.provider})
		base.js_map_delete(&service.providers, registration.scheme)
		registration_free(registration)
	})
}

// nil when the scheme has none.
file_service_get_provider :: proc(s: ^File_Service, scheme: string) -> ^File_System_Provider {
	r := base.js_map_get(&s.providers, scheme) or_else nil
	return r.provider if r != nil else nil
}

file_service_has_provider :: proc(s: ^File_Service, resource: base.Uri) -> bool {
	return base.js_map_has(&s.providers, resource.scheme)
}

file_service_has_capability :: proc(s: ^File_Service, resource: base.Uri, capability: File_System_Capability) -> bool {
	provider := file_service_get_provider(s, resource.scheme)
	return provider != nil && capability in provider.capabilities
}

File_Scheme_Capabilities :: struct {
	scheme:       string,
	capabilities: File_System_Capabilities,
}

// The slice is owned by the caller.
file_service_list_capabilities :: proc(s: ^File_Service, allocator := context.allocator) -> []File_Scheme_Capabilities {
	out := make([dynamic]File_Scheme_Capabilities, allocator)
	cursor: base.Js_Map_Cursor
	for scheme, r in base.js_map_next(&s.providers, &cursor) do append(&out, File_Scheme_Capabilities{scheme, r.provider.capabilities})
	return out[:]
}

// Lets listeners register a provider for the scheme. nil when there is nothing to wait for.
@(private = "file")
activate :: proc(s: ^File_Service, scheme: string) -> ^base.Promise(struct{}) {
	joiners := make([dynamic]^base.Promise(struct{}), heap())
	defer delete(joiners)
	defer for p in joiners do base.promise_release(p)
	base.fire(&s.on_will_activate_file_system_provider, File_System_Provider_Activation_Event{scheme, &joiners, proc(data: rawptr, promise: ^base.Promise(struct{})) {
		append(cast(^[dynamic]^base.Promise(struct{}))data, base.promise_retain(promise))
	}})
	if len(joiners) == 0 || base.js_map_has(&s.providers, scheme) do return nil
	all := base.promise_all_settled(joiners[:])
	defer base.promise_release(all)
	return base.promise_map(all, nil, proc(_: rawptr, _: []base.Promise_Result(struct{})) -> (struct{}, base.Error) {
		return {}, nil
	})
}

file_service_activate_provider :: proc(s: ^File_Service, scheme: string) -> ^base.Promise(struct{}) {
	p := activate(s, scheme)
	return p if p != nil else base.promise_resolved(struct{}{})
}

@(private = "file")
Can_Handle :: struct {
	service: ^File_Service,
	shared:  ^File_Shared,
	scheme:  string,
}

file_service_can_handle_resource :: proc(s: ^File_Service, resource: base.Uri) -> ^base.Promise(bool) {
	p := activate(s, resource.scheme)
	if p == nil do return base.promise_resolved(file_service_has_provider(s, resource))
	defer base.promise_release(p)
	c := new(Can_Handle, heap())
	c^ = {s, s.shared, strings.clone(resource.scheme, heap())}
	s.shared.refs += 1
	out := base.promise_create(bool)
	Pair :: struct {
		using c: ^Can_Handle,
		out:     ^base.Promise(bool),
	}
	pair := new_clone(Pair{c, base.promise_retain(out)}, heap())
	_ = base.promise_then(p, pair, proc(data: rawptr, _: struct{}, _: base.Error) {
		pr := cast(^Pair)data
		base.promise_resolve(pr.out, !pr.shared.disposed && base.js_map_has(&pr.service.providers, pr.scheme))
		base.promise_release(pr.out)
		file_shared_release(pr.shared)
		delete(pr.scheme, heap())
		free(pr.c, heap())
		free(pr, heap())
	})
	return out
}

// Settles once the scheme of the file has a provider.
when_provider_registered :: proc(file: base.Uri, s: ^File_Service) -> ^base.Promise(struct{}) {
	if file_service_has_provider(s, file) do return base.promise_resolved(struct{}{})
	Waiter :: struct {
		scheme:       string,
		out:          ^base.Promise(struct{}),
		subscription: base.Disposable,
	}
	w := new(Waiter, heap())
	w^ = {scheme = strings.clone(file.scheme, heap()), out = base.promise_create(struct{})}
	w.subscription = base.subscribe(&s.on_did_change_file_system_provider_registrations, w, proc(data: rawptr, e: File_System_Provider_Registration_Event) {
		waiter := cast(^Waiter)data
		if e.scheme != waiter.scheme || !e.added do return
		base.dispose(&waiter.subscription)
		base.promise_resolve(waiter.out, struct{}{})
		base.promise_release(waiter.out)
		delete(waiter.scheme, heap())
		free(waiter, heap())
	})
	return base.promise_retain(w.out)
}

// ---------------------------------------------------------------------------------------------------------------------
// Operations

// One operation: created on the main thread, used by one worker, finished on the main thread. Owns its data.
@(private)
File_Op :: struct {
	service:          ^File_Service,
	shared:           ^File_Shared,
	source, target:   base.Uri,
	source_provider:  ^File_System_Provider, // nil when there is none
	target_provider:  ^File_System_Provider,
	has_target:       bool,
	overwrite:        bool,
	atomic:           bool,
	content:          []u8,
	readable:         File_Readable,
	read:             Read_File_Options,
	write:            Write_File_Options,
	delete_options:   File_Delete_Options,
	resolve:          Resolve_File_Options,
	to_resolve:       []Resolve_Request,
	listener:         File_Stream_Listener,
	ticket:           Lock_Ticket,
	events:           [dynamic]Pending_Event,
}

@(private)
Pending_Event :: struct {
	resource:  base.Uri, // borrowed from the operation
	operation: File_Operation,
	target:    File_Stat, // owned
}

@(private)
op_create :: proc(s: ^File_Service, source: base.Uri, target: Maybe(base.Uri) = nil) -> ^File_Op {
	op := new(File_Op, heap())
	op.service, op.shared = s, s.shared
	s.shared.refs += 1
	op.source = base.uri_clone(source, heap())
	if t, ok := target.?; ok do op.target, op.has_target = base.uri_clone(t, heap()), true
	op.events.allocator = heap()
	return op
}

// Main thread, before the promise reports to its listeners.
@(private)
op_finish :: proc(data: rawptr) {
	op := cast(^File_Op)data
	keyed_locks_release(&op.shared.locks, &op.ticket)
	for &e in op.events {
		if !op.shared.disposed {
			has_target := e.operation == .Create || e.operation == .Move || e.operation == .Copy
			base.fire(&op.service.on_did_run_operation, File_Operation_Event{e.resource, e.operation, &e.target if has_target else nil})
		}
		file_stat_destroy(e.target, heap())
	}
	delete(op.events)
	base.uri_destroy(op.source, heap())
	if op.has_target do base.uri_destroy(op.target, heap())
	delete(op.content, heap())
	delete(op.read.etag, heap())
	delete(op.write.etag, heap())
	delete(op.write.atomic_postfix, heap())
	delete(op.delete_options.atomic_postfix, heap())
	for uri in op.resolve.resolve_to do base.uri_destroy(uri, heap())
	delete(op.resolve.resolve_to, heap())
	for r in op.to_resolve {
		base.uri_destroy(r.resource, heap())
		for uri in r.options.resolve_to do base.uri_destroy(uri, heap())
		delete(r.options.resolve_to, heap())
	}
	delete(op.to_resolve, heap())
	file_shared_release(op.shared)
	free(op, heap())
}

// Worker threads bracket their work with these. false: the service is gone.
@(private)
op_enter :: proc(op: ^File_Op) -> bool {
	sync.mutex_lock(&op.shared.mutex)
	defer sync.mutex_unlock(&op.shared.mutex)
	if op.shared.disposed do return false
	op.shared.running += 1
	return true
}

@(private)
op_leave :: proc(op: ^File_Op) {
	sync.mutex_lock(&op.shared.mutex)
	op.shared.running -= 1
	sync.cond_broadcast(&op.shared.cond)
	sync.mutex_unlock(&op.shared.mutex)
}

@(private = "file")
Start :: struct($T: typeid) {
	op:      ^File_Op,
	work:    proc(op: ^File_Op, job: ^base.Job) -> (T, base.Error),
	destroy: proc(value: T),
	token:   base.Cancellation_Token,
	out:     ^base.Promise(T),
}

@(private = "file")
Job_Data :: struct($T: typeid) {
	op:   ^File_Op,
	work: proc(op: ^File_Op, job: ^base.Job) -> (T, base.Error),
}

@(private = "file")
op_start_now :: proc(op: ^File_Op, work: proc(op: ^File_Op, job: ^base.Job) -> ($T, base.Error), destroy: proc(value: T), token: base.Cancellation_Token) -> ^base.Promise(T) {
	op.source_provider = file_service_get_provider(op.service, op.source.scheme)
	if op.has_target do op.target_provider = file_service_get_provider(op.service, op.target.scheme)
	j := new(Job_Data(T), heap())
	j^ = {op, work}
	return base.promise_from_job(j, proc(data: rawptr, job: ^base.Job) -> (value: T, err: base.Error) {
		self := cast(^Job_Data(T))data
		if !op_enter(self.op) do return value, base.cancellation_error()
		defer op_leave(self.op)
		context.allocator = heap()
		return self.work(self.op, job)
	}, proc(data: rawptr) {
		self := cast(^Job_Data(T))data
		op_finish(self.op)
		free(self, heap())
	}, token, destroy)
}

// Activates the providers and runs the job.
@(private)
op_start :: proc(op: ^File_Op, work: proc(op: ^File_Op, job: ^base.Job) -> ($T, base.Error), destroy: proc(value: T) = nil, token: base.Cancellation_Token = nil) -> ^base.Promise(T) {
	waits: [2]^base.Promise(struct{})
	n := 0
	if p := activate(op.service, op.source.scheme); p != nil do waits[n], n = p, n + 1
	if op.has_target && op.target.scheme != op.source.scheme {
		if p := activate(op.service, op.target.scheme); p != nil do waits[n], n = p, n + 1
	}
	if n == 0 do return op_start_now(op, work, destroy, token)
	all := base.promise_all_settled(waits[:n])
	defer base.promise_release(all)
	for p in waits[:n] do base.promise_release(p)
	start := new(Start(T), heap())
	start^ = {op, work, destroy, token, base.promise_create(T)}
	out := base.promise_retain(start.out)
	_ = base.promise_then(all, start, proc(data: rawptr, _: []base.Promise_Result(struct{}), _: base.Error) {
		self := cast(^Start(T))data
		if self.op.shared.disposed {
			base.promise_reject(self.out, base.cancellation_error())
			op_finish(self.op)
		} else {
			p := op_start_now(self.op, self.work, self.destroy, self.token)
			base.promise_follow(self.out, p)
			base.promise_release(p)
		}
		base.promise_release(self.out)
		free(self, heap())
	})
	return out
}

@(private = "file")
stat_free :: proc(stat: File_Stat) {file_stat_destroy(stat, heap())}

@(private = "file")
content_free :: proc(content: File_Content) {file_content_destroy(content, heap())}

@(private = "file")
uris_clone :: proc(uris: []base.Uri) -> []base.Uri {
	out := make([]base.Uri, len(uris), heap())
	for u, i in uris do out[i] = base.uri_clone(u, heap())
	return out
}

// The key under which writes to a file queue up.
@(private)
lock_key :: proc(provider: ^File_System_Provider, resource: base.Uri, allocator := context.temp_allocator) -> string {
	return base.ext_uri_get_comparison_key(provider_ext_uri(provider), resource, allocator = allocator)
}

@(private)
provider_ext_uri :: proc(p: ^File_System_Provider) -> base.Ext_Uri {
	return base.EXT_URI if p != nil && .Path_Case_Sensitive in p.capabilities else base.EXT_URI_IGNORE_PATH_CASE
}

// Metadata of a file or folder; folders also get their children.
file_service_resolve :: proc(s: ^File_Service, resource: base.Uri, options := Resolve_File_Options{}) -> ^base.Promise(File_Stat) {
	op := op_create(s, resource)
	op.resolve = options
	op.resolve.resolve_to = uris_clone(options.resolve_to)
	return op_start(op, proc(op: ^File_Op, _: ^base.Job) -> (File_Stat, base.Error) {
		return fs_resolve(op.source_provider, op.source, op.resolve)
	}, stat_free)
}

Resolve_Request :: struct {
	resource: base.Uri,
	options:  Resolve_File_Options,
}

// Never rejects because of a single file. The results have the order of the requests.
file_service_resolve_all :: proc(s: ^File_Service, requests: []Resolve_Request) -> ^base.Promise([]File_Stat_Result) {
	promises := make([]^base.Promise(File_Stat), len(requests), context.temp_allocator)
	for r, i in requests do promises[i] = file_service_resolve(s, r.resource, r.options)
	all := base.promise_all_settled(promises)
	defer base.promise_release(all)
	for p in promises do base.promise_release(p)
	stats := base.promise_map(all, nil, proc(_: rawptr, results: []base.Promise_Result(File_Stat)) -> ([]File_Stat_Result, base.Error) {
		out := make([]File_Stat_Result, len(results), heap())
		for r, i in results do if r.err == nil do out[i] = {file_stat_clone(r.value, heap()), true}
		return out, nil
	})
	stats.destroy_value = proc(results: []File_Stat_Result) {
		for r in results do if r.success do file_stat_destroy(r.stat, heap())
		delete(results, heap())
	}
	return stats
}

// Metadata without children.
file_service_stat :: proc(s: ^File_Service, resource: base.Uri) -> ^base.Promise(File_Stat) {
	return op_start(op_create(s, resource), proc(op: ^File_Op, _: ^base.Job) -> (result: File_Stat, err: base.Error) {
		provider := provider_for(op.source_provider, op.source) or_return
		stat := provider.stat(provider.data, op.source) or_return
		return to_file_stat(provider, op.source, stat, true), nil
	}, stat_free)
}

// The uri without symbolic links; nil when the provider cannot tell.
file_service_realpath :: proc(s: ^File_Service, resource: base.Uri) -> ^base.Promise(Maybe(base.Uri)) {
	return op_start(op_create(s, resource), proc(op: ^File_Op, _: ^base.Job) -> (result: Maybe(base.Uri), err: base.Error) {
		provider := provider_for(op.source_provider, op.source) or_return
		if .File_Realpath not_in provider.capabilities do return nil, nil
		path := provider.realpath(provider.data, op.source) or_return
		defer delete(path)
		uri, _ := base.uri_with(op.source, {path = path})
		return uri, nil
	}, proc(uri: Maybe(base.Uri)) {
		if u, ok := uri.?; ok do base.uri_destroy(u, heap())
	})
}

file_service_exists :: proc(s: ^File_Service, resource: base.Uri) -> ^base.Promise(bool) {
	return op_start(op_create(s, resource), proc(op: ^File_Op, _: ^base.Job) -> (bool, base.Error) {
		provider, err := provider_for(op.source_provider, op.source)
		if err != nil do return false, err
		return fs_exists(provider, op.source), nil
	})
}

// Rejects with the reason when the file cannot be created.
file_service_can_create_file :: proc(s: ^File_Service, resource: base.Uri, overwrite := false) -> ^base.Promise(struct{}) {
	op := op_create(s, resource)
	op.overwrite = overwrite
	return op_start(op, proc(op: ^File_Op, _: ^base.Job) -> (nothing: struct{}, err: base.Error) {
		return {}, fs_validate_create(op.source_provider, op.source, op.overwrite)
	})
}

// The content is copied.
file_service_create_file :: proc(s: ^File_Service, resource: base.Uri, content: []u8 = nil, overwrite := false) -> ^base.Promise(File_Stat) {
	op := op_create(s, resource)
	op.overwrite = overwrite
	op.content = slice.clone(content, heap())
	op_take_write_ticket(op, op.source)
	return op_start(op, proc(op: ^File_Op, job: ^base.Job) -> (stat: File_Stat, err: base.Error) {
		fs_validate_create(op.source_provider, op.source, op.overwrite) or_return
		stat = fs_write_file(op, job) or_return
		append(&op.events, Pending_Event{op.source, .Create, file_stat_clone(stat)})
		return stat, nil
	}, stat_free)
}

// Writes to one file happen in the order of the calls.
@(private = "file")
op_take_write_ticket :: proc(op: ^File_Op, resource: base.Uri) {
	provider := file_service_get_provider(op.service, resource.scheme)
	op.ticket = keyed_locks_take(&op.shared.locks, lock_key(provider, resource))
}

// Chunks of a file to write. `read` runs on a worker thread and returns nil at the end; a chunk is borrowed until the next
// call. `finish` (optional) runs on the main thread, always.
File_Readable :: struct {
	data:   rawptr,
	read:   proc(data: rawptr) -> []u8,
	finish: proc(data: rawptr),
}

// Creates the file and its folders as needed. The content is copied.
file_service_write_file :: proc(s: ^File_Service, resource: base.Uri, content: []u8, options := Write_File_Options{}) -> ^base.Promise(File_Stat) {
	op := op_create(s, resource)
	op.content = slice.clone(content, heap())
	return start_write(op, options)
}

// Does not hold the whole content in memory.
file_service_write_file_readable :: proc(s: ^File_Service, resource: base.Uri, readable: File_Readable, options := Write_File_Options{}) -> ^base.Promise(File_Stat) {
	op := op_create(s, resource)
	op.readable = readable
	out := start_write(op, options)
	if readable.finish != nil {
		_ = base.promise_then(out, new_clone(readable, heap()), proc(data: rawptr, _: File_Stat, err: base.Error) {
			r := cast(^File_Readable)data
			r.finish(r.data)
			free(r, heap())
		})
	}
	return out
}

@(private = "file")
start_write :: proc(op: ^File_Op, options: Write_File_Options) -> ^base.Promise(File_Stat) {
	op.write = options
	op.write.etag = strings.clone(options.etag, heap())
	op.write.atomic_postfix = strings.clone(options.atomic_postfix, heap())
	op_take_write_ticket(op, op.source)
	return op_start(op, fs_write_file, stat_free)
}

file_service_read_file :: proc(s: ^File_Service, resource: base.Uri, options := Read_File_Options{}, token: base.Cancellation_Token = nil) -> ^base.Promise(File_Content) {
	op := op_create(s, resource)
	op.read = options
	op.read.etag = strings.clone(options.etag, heap())
	if options.atomic do op_take_write_ticket(op, op.source)
	return op_start(op, proc(op: ^File_Op, job: ^base.Job) -> (File_Content, base.Error) {
		if op.ticket.id != 0 do keyed_locks_wait(&op.shared.locks, op.ticket)
		return fs_read_file(op, job)
	}, content_free, token)
}

// Receives a file in chunks on the main thread, in order. The chunks are borrowed for the call.
File_Stream_Listener :: struct {
	data:     rawptr,
	on_start: proc(data: rawptr, stat: ^File_Stat), // optional, before the first chunk; borrowed
	on_data:  proc(data: rawptr, chunk: []u8),
}

// The promise settles after the last chunk was delivered. Cancelling the promise or the token ends the stream early.
file_service_read_file_stream :: proc(
	s: ^File_Service,
	resource: base.Uri,
	listener: File_Stream_Listener,
	options := Read_File_Options{},
	token: base.Cancellation_Token = nil,
) -> ^base.Promise(File_Stat) {
	op := op_create(s, resource)
	op.listener = listener
	op.read = options
	op.read.etag = strings.clone(options.etag, heap())
	if options.atomic do op_take_write_ticket(op, op.source)
	return op_start(op, proc(op: ^File_Op, job: ^base.Job) -> (File_Stat, base.Error) {
		if op.ticket.id != 0 do keyed_locks_wait(&op.shared.locks, op.ticket)
		return fs_read_file_stream(op, job)
	}, stat_free, token)
}

@(private = "file")
Can_Move_Copy :: proc(s: ^File_Service, source, target: base.Uri, move, overwrite: bool) -> ^base.Promise(struct{}) {
	op := op_create(s, source, target)
	op.overwrite = overwrite
	if move {
		return op_start(op, proc(op: ^File_Op, _: ^base.Job) -> (nothing: struct{}, err: base.Error) {return {}, fs_can_move_copy(op, true)})
	}
	return op_start(op, proc(op: ^File_Op, _: ^base.Job) -> (nothing: struct{}, err: base.Error) {return {}, fs_can_move_copy(op, false)})
}

// Rejects with the reason when it is not possible.
file_service_can_move :: proc(s: ^File_Service, source, target: base.Uri, overwrite := false) -> ^base.Promise(struct{}) {
	return Can_Move_Copy(s, source, target, true, overwrite)
}

// Rejects with the reason when it is not possible.
file_service_can_copy :: proc(s: ^File_Service, source, target: base.Uri, overwrite := false) -> ^base.Promise(struct{}) {
	return Can_Move_Copy(s, source, target, false, overwrite)
}

// Resolves with the metadata of the target. `atomic` replaces an existing file in one step; only for files of one provider.
file_service_move :: proc(s: ^File_Service, source, target: base.Uri, overwrite := false, atomic := false, token: base.Cancellation_Token = nil) -> ^base.Promise(File_Stat) {
	op := op_create(s, source, target)
	op.overwrite, op.atomic = overwrite, atomic
	return op_start(op, fs_move, stat_free, token)
}

file_service_copy :: proc(s: ^File_Service, source, target: base.Uri, overwrite := false, token: base.Cancellation_Token = nil) -> ^base.Promise(File_Stat) {
	op := op_create(s, source, target)
	op.overwrite = overwrite
	return op_start(op, fs_copy, stat_free, token)
}

// Copies a file as cheaply as possible, replacing the target. Does not fire on_did_run_operation.
file_service_clone_file :: proc(s: ^File_Service, source, target: base.Uri) -> ^base.Promise(struct{}) {
	return op_start(op_create(s, source, target), proc(op: ^File_Op, job: ^base.Job) -> (nothing: struct{}, err: base.Error) {
		return {}, fs_clone_file(op, job)
	})
}

// Creates the folder and its parents.
file_service_create_folder :: proc(s: ^File_Service, resource: base.Uri) -> ^base.Promise(File_Stat) {
	return op_start(op_create(s, resource), proc(op: ^File_Op, _: ^base.Job) -> (stat: File_Stat, err: base.Error) {
		provider := provider_for(op.source_provider, op.source) or_return
		fs_throw_if_readonly(provider, op.source) or_return
		fs_mkdirp(provider, op.source) or_return
		stat = fs_resolve(provider, op.source, {resolve_metadata = true}) or_return
		append(&op.events, Pending_Event{op.source, .Create, file_stat_clone(stat)})
		return stat, nil
	}, stat_free)
}

@(private = "file")
op_for_delete :: proc(s: ^File_Service, resource: base.Uri, options: File_Delete_Options) -> ^File_Op {
	op := op_create(s, resource)
	op.delete_options = options
	op.delete_options.atomic_postfix = strings.clone(options.atomic_postfix, heap())
	return op
}

file_service_delete :: proc(s: ^File_Service, resource: base.Uri, options := File_Delete_Options{}) -> ^base.Promise(struct{}) {
	return op_start(op_for_delete(s, resource, options), proc(op: ^File_Op, _: ^base.Job) -> (nothing: struct{}, err: base.Error) {
		return {}, fs_delete(op, op.source_provider, op.source, op.delete_options)
	})
}

// Rejects with the reason when it is not possible.
file_service_can_delete :: proc(s: ^File_Service, resource: base.Uri, options := File_Delete_Options{}) -> ^base.Promise(struct{}) {
	return op_start(op_for_delete(s, resource, options), proc(op: ^File_Op, _: ^base.Job) -> (nothing: struct{}, err: base.Error) {
		return {}, fs_validate_delete(op.source_provider, op.source, op.delete_options)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Watching

@(private = "file")
Watch_Handle :: struct {
	service:  ^File_Service,
	life:     ^File_Shared,
	resource: base.Uri,
	options:  Watch_Options, // owned copies
	key:      string, // of the active watcher; "" before it started
	disposed: bool,
	waiting:  bool, // for the provider
}

// Changes are reported by on_did_files_change. Requests for the same resource and options share one watcher. Dispose before
// the service is destroyed, or not at all.
file_service_watch :: proc(s: ^File_Service, resource: base.Uri, options := Watch_Options{}) -> base.Disposable {
	h := new(Watch_Handle, heap())
	h^ = {service = s, life = s.shared, resource = base.uri_clone(resource, heap()), options = watch_options_clone(options)}
	s.shared.refs += 1
	if p := activate(s, resource.scheme); p != nil {
		h.waiting = true
		_ = base.promise_then(p, h, proc(data: rawptr, _: struct{}, _: base.Error) {
			handle := cast(^Watch_Handle)data
			handle.waiting = false
			if handle.disposed do watch_handle_free(handle)
			else if !handle.life.disposed do start_watching(handle)
		})
		base.promise_release(p)
	} else {
		start_watching(h)
	}
	return base.to_disposable(h, proc(data: rawptr) {
		handle := cast(^Watch_Handle)data
		handle.disposed = true
		if !handle.waiting do watch_handle_free(handle)
	})
}

@(private = "file")
start_watching :: proc(h: ^Watch_Handle) {
	provider := file_service_get_provider(h.service, h.resource.scheme)
	if provider == nil || provider.watch == nil {
		fmt.eprintfln("ENOPRO: No file system provider found for resource '%s'", base.uri_to_string(h.resource, allocator = context.temp_allocator))
		return
	}
	h.key = fmt.aprintf("%s %v", lock_key(provider, h.resource), h.options, allocator = heap())
	watcher := h.service.watchers[h.key]
	if watcher == nil {
		watcher = new(Active_Watcher, heap())
		watcher.disposable = provider.watch(provider.data, h.resource, h.options)
		h.service.watchers[strings.clone(h.key, heap())] = watcher
	}
	watcher.count += 1
}

@(private = "file")
watch_handle_free :: proc(h: ^Watch_Handle) {
	if h.key != "" && !h.life.disposed {
		if watcher := h.service.watchers[h.key]; watcher != nil {
			watcher.count -= 1
			if watcher.count == 0 {
				key, _ := delete_key(&h.service.watchers, h.key)
				delete(key, heap())
				base.dispose(&watcher.disposable)
				free(watcher, heap())
			}
		}
	}
	delete(h.key, heap())
	base.uri_destroy(h.resource, heap())
	watch_options_destroy(h.options)
	file_shared_release(h.life)
	free(h, heap())
}

// A watcher with events of its own, which are not part of on_did_files_change.
File_System_Watcher :: struct {
	on_did_change:  base.Emitter(^File_Changes_Event),
	correlation_id: int,
	subscription:   base.Disposable,
	watch:          base.Disposable,
}

// `options.correlation_id` is chosen here.
file_service_create_watcher :: proc(s: ^File_Service, resource: base.Uri, options := Watch_Options{}) -> ^File_System_Watcher {
	w := new(File_System_Watcher, heap())
	s.last_correlation_id += 1
	w.correlation_id = s.last_correlation_id
	correlated := options
	correlated.correlation_id = w.correlation_id
	w.subscription = base.subscribe(&s.internal_on_did_files_change, w, proc(data: rawptr, e: ^File_Changes_Event) {
		watcher := cast(^File_System_Watcher)data
		if file_changes_event_correlates(e, watcher.correlation_id) do base.fire(&watcher.on_did_change, e)
	})
	w.watch = file_service_watch(s, resource, correlated)
	return w
}

file_system_watcher_destroy :: proc(w: ^File_System_Watcher) {
	base.dispose(&w.subscription)
	base.dispose(&w.watch)
	base.emitter_destroy(&w.on_did_change)
	free(w, heap())
}
