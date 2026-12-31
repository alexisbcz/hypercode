// Ported from vscode/src/vs/platform/storage/common/storage.ts and vscode/src/vs/base/parts/storage/common/storage.ts (MIT)
package platform

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "hc:base"

STORAGE_IS_NEW_KEY :: "__$__isNewStorageMarker"
STORAGE_TARGET_KEY :: "__$__targetStorageMarker"

Will_Save_State_Reason :: enum u8 {
	None, // no specific reason: a periodic save
	Shutdown,
}

// Upstream's application-shared scope is the application scope here: there is only one application.
Storage_Scope :: enum u8 {
	Application, // all windows and profiles
	Profile, // all windows; there is one profile
	Workspace, // the current workspace
}

Storage_Target :: enum u8 {
	User, // would sync between machines
	Machine,
}

Storage_Value_Change_Event :: struct {
	scope:    Storage_Scope,
	key:      string, // stable until shutdown
	target:   Maybe(Storage_Target),
	external: bool, // changed by switching the workspace or by another process
}

Storage_Entry :: struct {
	key:    string,
	value:  base.Js_Value,
	scope:  Storage_Scope,
	target: Storage_Target,
}

@(private)
Storage_Table :: struct {
	items:   base.Js_Map(string, string), // owned keys and values
	targets: base.Js_Map(string, Storage_Target), // interned keys
}

// UI state that outlives the session, in one JSON file: {"application": {}, "profile": {}, "workspaces": {"<id>": {}}}.
Storage_Service :: struct {
	on_did_change_value:  base.Pauseable_Emitter(Storage_Value_Change_Event),
	on_did_change_target: base.Pauseable_Emitter(Storage_Scope),
	on_will_save_state:   base.Emitter(Will_Save_State_Reason), // store what you have now
	file:                 string, // "": in memory
	tables:               [Storage_Scope]Storage_Table,
	workspace_id:         string,
	other_workspaces:     ^base.Js_Object, // the tables of the workspaces that are not open
	dirty:                bool,
	writes:               base.Sequencer,
	write_timer:          base.Run_Once_Scheduler,
	save_timer:           base.Run_Once_Scheduler,
}

@(private = "file")
SAVE_INTERVAL :: 60 * 1000 // ask everybody for their state every minute, in case the application does not end properly

@(private = "file")
WRITE_DELAY :: 100

// Reads the file. A missing or broken one counts as empty. Free with storage_service_destroy.
storage_service_create :: proc(file := "") -> ^Storage_Service {
	s := new(Storage_Service, heap())
	s.file = clone(file)
	for &table in s.tables do table_init(&table)
	s.other_workspaces = base.js_object_create(heap())
	base.run_once_scheduler_init(&s.write_timer, s, proc(data: rawptr) {
		base.promise_release(write_now(cast(^Storage_Service)data))
	}, WRITE_DELAY)
	base.run_once_scheduler_init(&s.save_timer, s, proc(data: rawptr) {
		self := cast(^Storage_Service)data
		base.promise_release(storage_service_flush(self))
		base.run_once_scheduler_schedule(&self.save_timer)
	}, SAVE_INTERVAL)
	if file != "" {
		load(s)
		base.run_once_scheduler_schedule(&s.save_timer)
	}
	mark_new(s, .Application)
	mark_new(s, .Profile)
	return s
}

// Does not save: call storage_service_save_now first.
storage_service_destroy :: proc(s: ^Storage_Service) {
	base.run_once_scheduler_destroy(&s.write_timer)
	base.run_once_scheduler_destroy(&s.save_timer)
	base.sequencer_destroy(&s.writes)
	base.pauseable_emitter_destroy(&s.on_did_change_value)
	base.pauseable_emitter_destroy(&s.on_did_change_target)
	base.emitter_destroy(&s.on_will_save_state)
	for &table in s.tables do table_destroy(&table)
	base.js_value_destroy(s.other_workspaces, heap())
	delete(s.workspace_id, heap())
	delete(s.file, heap())
	free(s, heap())
}

@(private = "file")
table_init :: proc(t: ^Storage_Table) {
	base.js_map_init(&t.items, heap())
	base.js_map_init(&t.targets, heap())
}

@(private = "file")
table_destroy :: proc(t: ^Storage_Table) {
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&t.items, &cursor) {
		delete(value, heap())
		delete(key, heap())
	}
	base.js_map_destroy(&t.items)
	base.js_map_destroy(&t.targets)
}

@(private = "file")
table_set :: proc(t: ^Storage_Table, key, value: string) {
	if existing := base.js_map_get_ptr(&t.items, key); existing != nil {
		delete(existing^, heap())
		existing^ = clone(value)
		return
	}
	base.js_map_set(&t.items, clone(key), clone(value))
}

@(private = "file")
table_delete :: proc(t: ^Storage_Table, key: string) {
	cursor: base.Js_Map_Cursor
	for owned, value in base.js_map_next(&t.items, &cursor) do if owned == key {
		stored := owned
		delete(value, heap())
		base.js_map_delete(&t.items, stored)
		delete(stored, heap())
		return
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// File

@(private = "file")
table_from_js :: proc(t: ^Storage_Table, value: base.Js_Value) {
	o, is_object := value.(^base.Js_Object)
	if !is_object do return
	cursor: base.Js_Map_Cursor
	for key, item in base.js_map_next(&o.props, &cursor) do if text, ok := item.(string); ok do table_set(t, key, text)
	load_targets(t)
}

@(private = "file")
load_targets :: proc(t: ^Storage_Table) {
	base.js_map_clear(&t.targets)
	raw, found := base.js_map_get(&t.items, STORAGE_TARGET_KEY)
	if !found do return
	parsed := base.json_parse(raw, allocator = heap())
	defer base.js_value_destroy(parsed, heap())
	o, is_object := parsed.(^base.Js_Object)
	if !is_object do return
	cursor: base.Js_Map_Cursor
	for key, item in base.js_map_next(&o.props, &cursor) {
		if number, ok := item.(f64); ok do base.js_map_set(&t.targets, intern(key), Storage_Target.Machine if number == 1 else Storage_Target.User)
	}
}

@(private = "file")
table_to_js :: proc(t: ^Storage_Table) -> ^base.Js_Object {
	o := base.js_object_create(heap())
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&t.items, &cursor) do base.js_object_set(o, key, base.js_string(value, heap()))
	return o
}

@(private = "file")
load :: proc(s: ^Storage_Service) {
	content, err := os.read_entire_file(s.file, heap())
	if err != nil do return
	defer delete(content, heap())
	parsed := base.json_parse(string(content), allocator = heap())
	defer base.js_value_destroy(parsed, heap())
	root, is_object := parsed.(^base.Js_Object)
	if !is_object do return
	table_from_js(&s.tables[.Application], base.js_object_get(root, "application"))
	table_from_js(&s.tables[.Profile], base.js_object_get(root, "profile"))
	if workspaces, ok := base.js_object_get(root, "workspaces").(^base.Js_Object); ok {
		base.js_object_mixin(s.other_workspaces, workspaces)
	}
}

@(private = "file")
mark_new :: proc(s: ^Storage_Service, scope: Storage_Scope) {
	t := &s.tables[scope]
	if base.js_map_len(&t.items) == 0 do table_set(t, STORAGE_IS_NEW_KEY, "true")
	else if base.js_map_has(&t.items, STORAGE_IS_NEW_KEY) do table_set(t, STORAGE_IS_NEW_KEY, "false")
	else do return
	touch(s)
}

@(private = "file")
serialize :: proc(s: ^Storage_Service) -> string {
	root := base.js_object_create(heap())
	defer base.js_value_destroy(root, heap())
	base.js_object_set(root, "application", table_to_js(&s.tables[.Application]))
	base.js_object_set(root, "profile", table_to_js(&s.tables[.Profile]))
	workspaces := base.js_value_clone(s.other_workspaces, heap()).(^base.Js_Object)
	if s.workspace_id != "" do base.js_object_set(workspaces, s.workspace_id, table_to_js(&s.tables[.Workspace]))
	base.js_object_set(root, "workspaces", workspaces)
	return base.js_value_stringify(root, allocator = heap())
}

// Replaces the file in one step, so that a crash never leaves half of it.
@(private = "file")
write_file_atomically :: proc(file, content: string) -> base.Error {
	temporary := strings.concatenate({file, ".tmp"}, context.temp_allocator)
	if err := os.write_entire_file(temporary, transmute([]u8)content); err != nil {
		return base.error_format(.Error, "Unable to write '%s' (%v)", temporary, err)
	}
	if err := os.rename(temporary, file); err != nil {
		return base.error_format(.Error, "Unable to replace '%s' (%v)", file, err)
	}
	return nil
}

@(private = "file")
Storage_Write :: struct {
	file, content: string,
}

@(private = "file")
write_now :: proc(s: ^Storage_Service) -> ^base.Promise(struct{}) {
	base.run_once_scheduler_cancel(&s.write_timer)
	if s.file == "" do return base.promise_resolved(struct{}{})
	if !s.dirty {
		// Wait for the writes on the way.
		return base.sequencer_queue(&s.writes, base.Task(struct{}){nil, proc(_: rawptr) -> ^base.Promise(struct{}) {return base.promise_resolved(struct{}{})}})
	}
	s.dirty = false
	w := new_clone(Storage_Write{clone(s.file), serialize(s)}, heap())
	return base.sequencer_queue(&s.writes, base.Task(struct{}){w, proc(data: rawptr) -> ^base.Promise(struct{}) {
		return base.promise_from_job(data, proc(job_data: rawptr, _: ^base.Job) -> (struct{}, base.Error) {
			write := cast(^Storage_Write)job_data
			return {}, write_file_atomically(write.file, write.content)
		}, proc(job_data: rawptr) {
			write := cast(^Storage_Write)job_data
			delete(write.file, heap())
			delete(write.content, heap())
			free(write, heap())
		})
	}})
}

@(private = "file")
touch :: proc(s: ^Storage_Service) {
	if s.file == "" do return
	s.dirty = true
	if !base.run_once_scheduler_is_scheduled(&s.write_timer) do base.run_once_scheduler_schedule(&s.write_timer)
}

// Asks everybody for their state and settles once it is on disk.
storage_service_flush :: proc(s: ^Storage_Service) -> ^base.Promise(struct{}) {
	base.fire(&s.on_will_save_state, Will_Save_State_Reason.None)
	return write_now(s)
}

// For the end of the application: blocks until the state is on disk.
storage_service_save_now :: proc(s: ^Storage_Service) -> base.Error {
	base.fire(&s.on_will_save_state, Will_Save_State_Reason.Shutdown)
	base.run_once_scheduler_cancel(&s.write_timer)
	if s.file == "" do return nil
	// Even when nothing changed: a write on the way may not finish any more.
	content := serialize(s)
	defer delete(content, heap())
	s.dirty = false
	return write_file_atomically(s.file, content)
}

// Opens the table of another workspace; "" has none that persists. `preserve_data` takes the current entries along.
storage_service_switch_workspace :: proc(s: ^Storage_Service, workspace_id: string, preserve_data := false) {
	if s.workspace_id == workspace_id do return
	base.fire(&s.on_will_save_state, Will_Save_State_Reason.None)
	old := s.tables[.Workspace]
	defer table_destroy(&old)
	if s.workspace_id != "" do base.js_object_set(s.other_workspaces, s.workspace_id, table_to_js(&old))
	delete(s.workspace_id, heap())
	s.workspace_id = clone(workspace_id)
	t := &s.tables[.Workspace]
	t^ = {}
	table_init(t)
	if workspace_id != "" {
		table_from_js(t, base.js_object_get(s.other_workspaces, workspace_id))
		base.js_object_delete(s.other_workspaces, workspace_id)
		mark_new(s, .Workspace)
	}
	cursor: base.Js_Map_Cursor
	if preserve_data {
		for key, value in base.js_map_next(&old.items, &cursor) do if key != STORAGE_IS_NEW_KEY do table_set(t, key, value)
		load_targets(t)
	}
	touch(s)

	pause(s)
	cursor = {}
	for key, value in base.js_map_next(&old.items, &cursor) {
		if now, ok := base.js_map_get(&t.items, key); !ok || now != value do emit(s, .Workspace, key, true)
	}
	cursor = {}
	for key in base.js_map_next(&t.items, &cursor) do if !base.js_map_has(&old.items, key) do emit(s, .Workspace, key, true)
	resume(s)
}

// ---------------------------------------------------------------------------------------------------------------------
// Values

@(private = "file")
pause :: proc(s: ^Storage_Service) {
	base.pauseable_emitter_pause(&s.on_did_change_value)
	base.pauseable_emitter_pause(&s.on_did_change_target)
}

@(private = "file")
resume :: proc(s: ^Storage_Service) {
	base.pauseable_emitter_resume(&s.on_did_change_value)
	base.pauseable_emitter_resume(&s.on_did_change_target)
}

@(private = "file")
emit :: proc(s: ^Storage_Service, scope: Storage_Scope, key: string, external := false) {
	if key == STORAGE_TARGET_KEY {
		base.pauseable_emitter_fire(&s.on_did_change_target, scope)
		return
	}
	target: Maybe(Storage_Target)
	if known, ok := base.js_map_get(&s.tables[scope].targets, key); ok do target = known
	base.pauseable_emitter_fire(&s.on_did_change_value, Storage_Value_Change_Event{scope, intern(key), target, external})
}

@(private = "file")
set_text :: proc(s: ^Storage_Service, scope: Storage_Scope, key, value: string) {
	t := &s.tables[scope]
	if current, ok := base.js_map_get(&t.items, key); ok && current == value do return
	table_set(t, key, value)
	touch(s)
	emit(s, scope, key)
}

@(private = "file")
update_target :: proc(s: ^Storage_Service, scope: Storage_Scope, key: string, target: Maybe(Storage_Target)) {
	t := &s.tables[scope]
	current, known := base.js_map_get(&t.targets, key)
	if wanted, ok := target.?; ok {
		if known && current == wanted do return
		base.js_map_set(&t.targets, intern(key), wanted)
	} else {
		if !known do return
		base.js_map_delete(&t.targets, key)
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '{')
	cursor: base.Js_Map_Cursor
	first := true
	for name, value in base.js_map_next(&t.targets, &cursor) {
		if !first do strings.write_byte(&b, ',')
		first = false
		strings.write_string(&b, base.js_value_stringify(name, allocator = context.temp_allocator))
		fmt.sbprintf(&b, ":%d", int(value))
	}
	strings.write_byte(&b, '}')
	set_text(s, scope, STORAGE_TARGET_KEY, strings.to_string(b))
}

// Borrowed until the value changes.
storage_service_get :: proc(s: ^Storage_Service, key: string, scope: Storage_Scope) -> (value: string, ok: bool) #optional_ok {
	return base.js_map_get(&s.tables[scope].items, key)
}

storage_service_get_boolean :: proc(s: ^Storage_Service, key: string, scope: Storage_Scope, fallback := false) -> bool {
	text, ok := storage_service_get(s, key, scope)
	return text == "true" if ok else fallback
}

storage_service_get_number :: proc(s: ^Storage_Service, key: string, scope: Storage_Scope, fallback: f64 = 0) -> f64 {
	text, found := storage_service_get(s, key, scope)
	if !found do return fallback
	number, ok := strconv.parse_f64(text)
	return math.trunc(number) if ok else fallback // parseInt
}

// Parses the stored JSON. Owned by the caller; nil when there is none.
storage_service_get_object :: proc(s: ^Storage_Service, key: string, scope: Storage_Scope, allocator := context.allocator) -> base.Js_Value {
	text, found := storage_service_get(s, key, scope)
	if !found do return nil
	return base.json_parse(text, allocator = allocator)
}

// Trees are stored as JSON. nil and null remove the key. The value stays with the caller.
storage_service_store :: proc(s: ^Storage_Service, key: string, value: base.Js_Value, scope: Storage_Scope, target: Storage_Target) {
	text: string
	switch v in value {
	case base.Js_Null, nil:
		storage_service_remove(s, key, scope)
		return
	case bool: text = "true" if v else "false"
	case string: text = v
	case f64, ^base.Js_Array, ^base.Js_Object: text = base.js_value_stringify(value, allocator = context.temp_allocator)
	}
	pause(s)
	update_target(s, scope, key, target)
	set_text(s, scope, key, text)
	resume(s)
}

// Listeners hear about the changes once all are done.
storage_service_store_all :: proc(s: ^Storage_Service, entries: []Storage_Entry) {
	pause(s)
	for e in entries do storage_service_store(s, e.key, e.value, e.scope, e.target)
	resume(s)
}

// Settles once the value is on disk.
storage_service_store_immediately :: proc(s: ^Storage_Service, key: string, value: base.Js_Value, scope: Storage_Scope, target: Storage_Target) -> ^base.Promise(struct{}) {
	storage_service_store(s, key, value, scope, target)
	return write_now(s)
}

storage_service_remove :: proc(s: ^Storage_Service, key: string, scope: Storage_Scope) {
	name := intern(key) // the caller may pass a key of ours
	pause(s)
	update_target(s, scope, name, nil)
	t := &s.tables[scope]
	if base.js_map_has(&t.items, name) {
		table_delete(t, name)
		touch(s)
		emit(s, scope, name)
	}
	resume(s)
}

// nil target: all keys, including the internal ones. The slice is owned by the caller, the strings are borrowed.
storage_service_keys :: proc(s: ^Storage_Service, scope: Storage_Scope, target: Maybe(Storage_Target) = nil, allocator := context.allocator) -> []string {
	t := &s.tables[scope]
	wanted, filtered := target.?
	if !filtered do return base.js_map_keys(&t.items, allocator)
	out := make([dynamic]string, allocator)
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&t.targets, &cursor) do if value == wanted do append(&out, key)
	return out[:]
}

// Whether the scope has been used for the first time in this session.
storage_service_is_new :: proc(s: ^Storage_Service, scope: Storage_Scope) -> bool {
	return storage_service_get_boolean(s, STORAGE_IS_NEW_KEY, scope)
}

@(private = "file")
Storage_Listener :: struct {
	scope: Storage_Scope,
	key:   string,
	data:  rawptr,
	call:  proc(data: rawptr, event: Storage_Value_Change_Event),
	inner: base.Disposable,
}

// Changes in one scope, of one key or of all when `key` is "".
storage_service_on_did_change_value :: proc(
	s: ^Storage_Service,
	scope: Storage_Scope,
	key: string,
	data: rawptr,
	call: proc(data: rawptr, event: Storage_Value_Change_Event),
) -> base.Disposable {
	l := new_clone(Storage_Listener{scope = scope, key = intern(key) if key != "" else "", data = data, call = call}, heap())
	l.inner = base.subscribe(&s.on_did_change_value.emitter, l, proc(listener_data: rawptr, event: Storage_Value_Change_Event) {
		self := cast(^Storage_Listener)listener_data
		if event.scope == self.scope && (self.key == "" || self.key == event.key) do self.call(self.data, event)
	})
	return base.to_disposable(l, proc(listener_data: rawptr) {
		self := cast(^Storage_Listener)listener_data
		base.dispose(&self.inner)
		free(self, heap())
	})
}
