// Ported from vscode/src/vs/platform/undoRedo/common/undoRedoService.ts (MIT)
package platform

import "core:fmt"
import "core:strings"
import "hc:base"

@(private = "file")
Removed_Resource_Reason :: enum u8 {
	External_Removal,
	No_Parallel_Universes,
}

@(private = "file")
Resource_Reason_Pair :: struct {
	resource_label: string, // owned
	reason:         Removed_Resource_Reason,
}

@(private = "file")
Removed_Resources :: base.Js_Map(string, Resource_Reason_Pair) // owns its keys

// ResourceStackElement and WorkspaceStackElement. Shared by the stacks of all its resources, hence the reference count.
@(private = "file")
Stack_Element :: struct {
	refs:                  int,
	id:                    int,
	type:                  Undo_Redo_Element_Type, // Resource also for a workspace element that touches a single resource
	actual:                ^Undo_Redo_Element,
	resource_labels:       []string,
	str_resources:         []string,
	group_id:              int,
	group_order:           int,
	source_id:             int,
	source_order:          int,
	is_valid:              bool, // Resource
	removed_resources:     Removed_Resources, // Workspace; empty = upstream's null
	invalidated_resources: Removed_Resources, // Workspace
}

@(private = "file")
last_stack_element_id: int

@(private = "file")
Edit_Stack :: struct {
	refs:           int,
	resource_label: string,
	str_resource:   string,
	past:           [dynamic]^Stack_Element,
	future:         [dynamic]^Stack_Element,
	locked:         bool,
	version_id:     int,
}

// The stacks an operation works on, and their versions when it started.
@(private = "file")
Edit_Stack_Snapshot :: struct {
	stacks:      []^Edit_Stack,
	version_ids: []int,
}

// Owned by Services. Uses the dialog and notification services.
Undo_Redo_Service :: struct {
	services:      ^Services,
	refs:          int, // 1 for the owner, 1 for each asynchronous operation
	disposed:      bool,
	edit_stacks:   base.Js_Map(string, ^Edit_Stack), // the key belongs to the stack
	key_computers: [dynamic]Key_Computer_Entry,
	last_id:       u64,
}

@(private = "file")
Key_Computer_Entry :: struct {
	id:       u64,
	scheme:   string,
	computer: Uri_Comparison_Key_Computer,
}

// ---------------------------------------------------------------------------------------------------------------------
// Elements

@(private = "file")
get_resource_label :: proc(resource: base.Uri) -> string {
	if resource.scheme == base.SCHEMAS_FILE do return base.uri_fs_path(resource, heap())
	return strings.clone(resource.path, heap())
}

@(private = "file")
removed_clear :: proc(r: ^Removed_Resources) {
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(r, &cursor) {
		delete(key, heap())
		delete(value.resource_label, heap())
	}
	base.js_map_destroy(r)
}

@(private = "file")
removed_add :: proc(r: ^Removed_Resources, label, str_resource: string, reason: Removed_Resource_Reason) {
	if base.js_map_has(r, str_resource) do return
	if r.entries.allocator.procedure == nil do base.js_map_init(r, heap())
	base.js_map_set(r, strings.clone(str_resource, heap()), Resource_Reason_Pair{strings.clone(label, heap()), reason})
}

@(private = "file")
removed_create_message :: proc(r: ^Removed_Resources, allocator := context.allocator) -> string {
	labels: [Removed_Resource_Reason][dynamic]string
	for &l in labels do l.allocator = context.temp_allocator
	cursor: base.Js_Map_Cursor
	for _, value in base.js_map_next(r, &cursor) do append(&labels[value.reason], value.resource_label)
	b := strings.builder_make(allocator)
	if len(labels[.External_Removal]) > 0 {
		names := strings.join(labels[.External_Removal][:], ", ", context.temp_allocator)
		fmt.sbprintf(&b, "The following files have been closed and modified on disk: %s.", names)
	}
	if len(labels[.No_Parallel_Universes]) > 0 {
		if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
		names := strings.join(labels[.No_Parallel_Universes][:], ", ", context.temp_allocator)
		fmt.sbprintf(&b, "The following files have been modified in an incompatible way: %s.", names)
	}
	return strings.to_string(b)
}

// Takes over the slices and their strings.
@(private = "file")
element_create :: proc(actual: ^Undo_Redo_Element, labels, str_resources: []string, group: ^Undo_Redo_Group, source: ^Undo_Redo_Source) -> ^Stack_Element {
	last_stack_element_id += 1
	e := new(Stack_Element, heap())
	e^ = {
		refs            = 1,
		id              = last_stack_element_id,
		type            = .Resource if actual.type == .Resource || len(labels) == 1 else .Workspace,
		actual          = actual,
		resource_labels = labels,
		str_resources   = str_resources,
		group_id        = group.id if group != nil else 0,
		group_order     = undo_redo_group_next_order(group),
		source_id       = source.id if source != nil else 0,
		source_order    = undo_redo_source_next_order(source),
		is_valid        = true,
	}
	return e
}

@(private = "file")
element_release :: proc(e: ^Stack_Element) {
	e.refs -= 1
	if e.refs > 0 do return
	if e.actual.destroy != nil do e.actual.destroy(e.actual)
	for s in e.resource_labels do delete(s, heap())
	for s in e.str_resources do delete(s, heap())
	delete(e.resource_labels, heap())
	delete(e.str_resources, heap())
	removed_clear(&e.removed_resources)
	removed_clear(&e.invalidated_resources)
	free(e, heap())
}

@(private = "file")
element_can_split :: proc(e: ^Stack_Element) -> bool {
	return e.actual.split != nil
}

@(private = "file")
element_remove_resource :: proc(e: ^Stack_Element, s: ^Edit_Stack, reason: Removed_Resource_Reason) {
	if e.type == .Workspace do removed_add(&e.removed_resources, s.resource_label, s.str_resource, reason)
}

@(private = "file")
element_set_valid :: proc(e: ^Stack_Element, s: ^Edit_Stack, is_valid: bool) {
	if e.type == .Resource {
		e.is_valid = is_valid
	} else if !is_valid {
		removed_add(&e.invalidated_resources, s.resource_label, s.str_resource, .External_Removal)
	} else {
		for &entry in e.invalidated_resources.entries do if entry.live && entry.key == s.str_resource {
			key := entry.key
			value := base.js_map_delete(&e.invalidated_resources, key) or_else {}
			delete(key, heap())
			delete(value.resource_label, heap())
			break
		}
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// ResourceEditStack

@(private = "file")
stack_create :: proc(resource_label, str_resource: string) -> ^Edit_Stack {
	s := new(Edit_Stack, heap())
	s.refs = 1
	s.resource_label = strings.clone(resource_label, heap())
	s.str_resource = strings.clone(str_resource, heap())
	s.past.allocator = heap()
	s.future.allocator = heap()
	s.version_id = 1
	return s
}

@(private = "file")
stack_release :: proc(s: ^Edit_Stack) {
	s.refs -= 1
	if s.refs > 0 do return
	stack_truncate(&s.past, 0)
	stack_truncate(&s.future, 0)
	delete(s.past)
	delete(s.future)
	delete(s.resource_label, heap())
	delete(s.str_resource, heap())
	free(s, heap())
}

@(private = "file")
stack_truncate :: proc(list: ^[dynamic]^Stack_Element, length: int) {
	for len(list) > length do element_release(pop(list))
}

@(private = "file")
stack_dispose :: proc(s: ^Edit_Stack) {
	for e in s.past do element_remove_resource(e, s, .External_Removal)
	for e in s.future do element_remove_resource(e, s, .External_Removal)
	s.version_id += 1
}

@(private = "file")
stack_flush_all_elements :: proc(s: ^Edit_Stack) {
	stack_truncate(&s.past, 0)
	stack_truncate(&s.future, 0)
	s.version_id += 1
}

@(private = "file")
stack_push_element :: proc(s: ^Edit_Stack, e: ^Stack_Element) {
	for f in s.future do element_remove_resource(f, s, .No_Parallel_Universes)
	stack_truncate(&s.future, 0)
	e.refs += 1
	append(&s.past, e)
	s.version_id += 1
}

@(private = "file")
stack_restore_snapshot :: proc(s: ^Edit_Stack, snapshot: Resource_Edit_Stack_Snapshot) {
	is_ok := true
	snapshot_index := 0
	remove_past_after, remove_future_before := -1, -1
	for e, i in s.past {
		if is_ok && (snapshot_index >= len(snapshot.elements) || e.id != snapshot.elements[snapshot_index]) {
			is_ok = false
			remove_past_after = i
		}
		if !is_ok do element_remove_resource(e, s, .External_Removal)
		snapshot_index += 1
	}
	#reverse for e, i in s.future {
		if is_ok && (snapshot_index >= len(snapshot.elements) || e.id != snapshot.elements[snapshot_index]) {
			is_ok = false
			remove_future_before = i
		}
		if !is_ok do element_remove_resource(e, s, .External_Removal)
		snapshot_index += 1
	}
	if remove_past_after != -1 do stack_truncate(&s.past, remove_past_after)
	if remove_future_before != -1 {
		for e in s.future[:remove_future_before + 1] do element_release(e)
		remove_range(&s.future, 0, remove_future_before + 1)
	}
	s.version_id += 1
}

@(private = "file")
stack_last :: proc(list: []^Stack_Element, back := 0) -> ^Stack_Element {
	return nil if len(list) <= back else list[len(list) - 1 - back]
}

@(private = "file")
stack_split_workspace_element :: proc(s: ^Edit_Stack, list: ^[dynamic]^Stack_Element, to_remove: ^Stack_Element, individual: []^Stack_Element) {
	#reverse for e, j in list do if e == to_remove {
		replacement: ^Stack_Element
		#reverse for candidate in individual do if candidate.str_resources[0] == s.str_resource { // the last one wins
			replacement = candidate
			break
		}
		if replacement != nil {
			replacement.refs += 1
			list[j] = replacement
		} else {
			ordered_remove(list, j)
		}
		element_release(to_remove)
		break
	}
	s.version_id += 1
}

@(private = "file")
stack_move :: proc(s: ^Edit_Stack, from, to: ^[dynamic]^Stack_Element, e: ^Stack_Element) {
	e.refs += 1
	if len(from) > 0 do element_release(pop(from))
	append(to, e)
	s.version_id += 1
}

// ---------------------------------------------------------------------------------------------------------------------
// EditStackSnapshot

// Stands for the stack of a resource that has none.
@(private = "file")
missing_edit_stack := Edit_Stack {
	refs       = 1,
	locked     = true,
	version_id = 1,
}

// Takes over the slice.
@(private = "file")
snapshot_create :: proc(stacks: []^Edit_Stack) -> ^Edit_Stack_Snapshot {
	snapshot := new(Edit_Stack_Snapshot, heap())
	snapshot.stacks = stacks
	snapshot.version_ids = make([]int, len(stacks), heap())
	for s, i in stacks {
		s.refs += 1
		snapshot.version_ids[i] = s.version_id
	}
	return snapshot
}

@(private = "file")
snapshot_destroy :: proc(snapshot: ^Edit_Stack_Snapshot) {
	for s in snapshot.stacks do stack_release(s)
	delete(snapshot.stacks, heap())
	delete(snapshot.version_ids, heap())
	free(snapshot, heap())
}

@(private = "file")
snapshot_is_valid :: proc(snapshot: ^Edit_Stack_Snapshot) -> bool {
	for s, i in snapshot.stacks do if s.version_id != snapshot.version_ids[i] do return false
	return true
}

@(private = "file")
snapshot_set_locked :: proc(snapshot: ^Edit_Stack_Snapshot, locked: bool) {
	for s in snapshot.stacks do s.locked = locked
}

// ---------------------------------------------------------------------------------------------------------------------
// The service

// Owned by the caller. `services` must outlive the service.
undo_redo_service_create :: proc(services: ^Services) -> ^Undo_Redo_Service {
	s := new(Undo_Redo_Service, heap())
	s.services = services
	s.refs = 1
	base.js_map_init(&s.edit_stacks, heap())
	s.key_computers.allocator = heap()
	return s
}

// Operations that wait for a dialog or an element finish without effect.
undo_redo_service_destroy :: proc(s: ^Undo_Redo_Service) {
	s.disposed = true
	cursor: base.Js_Map_Cursor
	for _, stack in base.js_map_next(&s.edit_stacks, &cursor) do stack_release(stack)
	base.js_map_clear(&s.edit_stacks)
	service_release(s)
}

@(private = "file")
service_release :: proc(s: ^Undo_Redo_Service) {
	s.refs -= 1
	if s.refs > 0 do return
	base.js_map_destroy(&s.edit_stacks)
	delete(s.key_computers)
	free(s, heap())
}

// `scheme` is borrowed until the registration is disposed.
undo_redo_service_register_uri_comparison_key_computer :: proc(
	s: ^Undo_Redo_Service,
	scheme: string,
	computer: Uri_Comparison_Key_Computer,
) -> base.Disposable {
	s.last_id += 1
	append(&s.key_computers, Key_Computer_Entry{s.last_id, scheme, computer})
	return {s, s.last_id, proc(data: rawptr, id: u64) {
		self := cast(^Undo_Redo_Service)data
		for entry, i in self.key_computers do if entry.id == id {
			ordered_remove(&self.key_computers, i)
			return
		}
	}}
}

// Owned by the caller.
undo_redo_service_get_uri_comparison_key :: proc(s: ^Undo_Redo_Service, resource: base.Uri, allocator := context.allocator) -> string {
	for entry in s.key_computers do if entry.scheme == resource.scheme {
		return entry.computer.get_comparison_key(entry.computer.data, resource, allocator)
	}
	return base.uri_to_string(resource, allocator = allocator)
}

@(private = "file")
get_stack :: proc(s: ^Undo_Redo_Service, resource: base.Uri) -> ^Edit_Stack {
	return base.js_map_get(&s.edit_stacks, undo_redo_service_get_uri_comparison_key(s, resource, context.temp_allocator)) or_else nil
}

// Takes over the element. The group and source are borrowed for the call; nil is None.
undo_redo_service_push_element :: proc(s: ^Undo_Redo_Service, element: ^Undo_Redo_Element, group: ^Undo_Redo_Group = nil, source: ^Undo_Redo_Source = nil) {
	labels := make([dynamic]string, heap())
	str_resources := make([dynamic]string, heap())
	single := [1]base.Uri{element.resource}
	resources := single[:] if element.type == .Resource else element.resources
	outer: for resource in resources {
		str_resource := undo_redo_service_get_uri_comparison_key(s, resource, heap())
		for seen in str_resources do if seen == str_resource {
			delete(str_resource, heap())
			continue outer
		}
		append(&labels, get_resource_label(resource))
		append(&str_resources, str_resource)
	}
	e := element_create(element, labels[:], str_resources[:], group, source)
	defer element_release(e)
	for str_resource, i in e.str_resources {
		stack := base.js_map_get(&s.edit_stacks, str_resource) or_else nil
		if stack == nil {
			stack = stack_create(e.resource_labels[i], str_resource)
			base.js_map_set(&s.edit_stacks, stack.str_resource, stack)
		}
		stack_push_element(stack, e)
	}
}

// Borrowed until the stack of the resource changes; nil when there is something to redo.
undo_redo_service_get_last_element :: proc(s: ^Undo_Redo_Service, resource: base.Uri) -> ^Undo_Redo_Element {
	stack := get_stack(s, resource)
	if stack == nil || len(stack.future) > 0 do return nil
	last := stack_last(stack.past[:])
	return last.actual if last != nil else nil
}

@(private = "file")
split_workspace_element :: proc(s: ^Undo_Redo_Service, to_remove: ^Stack_Element, ignore: ^Removed_Resources, past: bool) {
	to_remove.refs += 1
	defer element_release(to_remove)
	individual_elements := to_remove.actual.split(to_remove.actual, heap())
	defer delete(individual_elements, heap())
	individual := make([]^Stack_Element, len(individual_elements), context.temp_allocator)
	for element, i in individual_elements {
		labels := make([]string, 1, heap())
		str_resources := make([]string, 1, heap())
		labels[0] = get_resource_label(element.resource)
		str_resources[0] = undo_redo_service_get_uri_comparison_key(s, element.resource, heap())
		individual[i] = element_create(element, labels, str_resources, nil, nil)
	}
	defer for e in individual do element_release(e)
	for str_resource in to_remove.str_resources {
		if ignore != nil && base.js_map_has(ignore, str_resource) do continue
		stack := base.js_map_get(&s.edit_stacks, str_resource) or_continue
		stack_split_workspace_element(stack, &stack.past if past else &stack.future, to_remove, individual)
	}
}

@(private = "file")
remove_elements_by_key :: proc(s: ^Undo_Redo_Service, str_resource: string) {
	stack := base.js_map_delete(&s.edit_stacks, str_resource) or_else nil
	if stack == nil do return
	stack_dispose(stack)
	stack_release(stack)
}

undo_redo_service_remove_elements :: proc(s: ^Undo_Redo_Service, resource: base.Uri) {
	remove_elements_by_key(s, undo_redo_service_get_uri_comparison_key(s, resource, context.temp_allocator))
}

undo_redo_service_set_elements_valid_flag :: proc(
	s: ^Undo_Redo_Service,
	resource: base.Uri,
	is_valid: bool,
	data: rawptr,
	filter: proc(data: rawptr, element: ^Undo_Redo_Element) -> bool,
) {
	stack := get_stack(s, resource)
	if stack == nil do return
	for e in stack.past do if filter(data, e.actual) do element_set_valid(e, stack, is_valid)
	for e in stack.future do if filter(data, e.actual) do element_set_valid(e, stack, is_valid)
}

undo_redo_service_has_elements :: proc(s: ^Undo_Redo_Service, resource: base.Uri) -> bool {
	stack := get_stack(s, resource)
	return stack != nil && (len(stack.past) > 0 || len(stack.future) > 0)
}

// Owned by the caller; free with resource_edit_stack_snapshot_destroy.
undo_redo_service_create_snapshot :: proc(s: ^Undo_Redo_Service, resource: base.Uri, allocator := context.allocator) -> (out: Resource_Edit_Stack_Snapshot) {
	out.resource = base.uri_clone(resource, allocator)
	stack := get_stack(s, resource)
	if stack == nil do return
	out.elements = make([]int, len(stack.past) + len(stack.future), allocator)
	for e, i in stack.past do out.elements[i] = e.id
	for e, i in stack.future do out.elements[len(out.elements) - 1 - i] = e.id
	return
}

undo_redo_service_restore_snapshot :: proc(s: ^Undo_Redo_Service, snapshot: Resource_Edit_Stack_Snapshot) {
	stack := get_stack(s, snapshot.resource)
	if stack == nil do return
	stack_restore_snapshot(stack, snapshot)
	if len(stack.past) == 0 && len(stack.future) == 0 do undo_redo_service_remove_elements(s, snapshot.resource)
}

// The slices are owned by the caller, the elements are borrowed until the stack of the resource changes.
undo_redo_service_get_elements :: proc(s: ^Undo_Redo_Service, resource: base.Uri, allocator := context.allocator) -> (out: Past_Future_Elements) {
	stack := get_stack(s, resource)
	if stack == nil do return
	out.past = make([]^Undo_Redo_Element, len(stack.past), allocator)
	out.future = make([]^Undo_Redo_Element, len(stack.future), allocator)
	for e, i in stack.past do out.past[i] = e.actual
	for e, i in stack.future do out.future[i] = e.actual
	return
}

// The closest element of a source or a group over all stacks: the highest order for undo, the lowest for redo.
@(private = "file")
find_closest_element :: proc(s: ^Undo_Redo_Service, undo: bool, source_id := 0, group_id := 0) -> (matched: ^Stack_Element, str_resource: string) {
	if source_id == 0 && group_id == 0 do return
	cursor: base.Js_Map_Cursor
	for key, stack in base.js_map_next(&s.edit_stacks, &cursor) {
		candidate := stack_last(stack.past[:] if undo else stack.future[:])
		if candidate == nil do continue
		order, best: int
		if source_id != 0 {
			if candidate.source_id != source_id do continue
			order = candidate.source_order
			if matched != nil do best = matched.source_order
		} else {
			if candidate.group_id != group_id do continue
			order = candidate.group_order
			if matched != nil do best = matched.group_order
		}
		if matched == nil || (order > best if undo else order < best) do matched, str_resource = candidate, key
	}
	return
}

undo_redo_service_can_undo_resource :: proc(s: ^Undo_Redo_Service, resource: base.Uri) -> bool {
	stack := get_stack(s, resource)
	return stack != nil && len(stack.past) > 0
}

undo_redo_service_can_undo_source :: proc(s: ^Undo_Redo_Service, source: Undo_Redo_Source) -> bool {
	matched, _ := find_closest_element(s, true, source_id = source.id)
	return matched != nil
}

undo_redo_service_can_undo :: proc {
	undo_redo_service_can_undo_resource,
	undo_redo_service_can_undo_source,
}

undo_redo_service_can_redo_resource :: proc(s: ^Undo_Redo_Service, resource: base.Uri) -> bool {
	stack := get_stack(s, resource)
	return stack != nil && len(stack.future) > 0
}

undo_redo_service_can_redo_source :: proc(s: ^Undo_Redo_Service, source: Undo_Redo_Source) -> bool {
	matched, _ := find_closest_element(s, false, source_id = source.id)
	return matched != nil
}

undo_redo_service_can_redo :: proc {
	undo_redo_service_can_redo_resource,
	undo_redo_service_can_redo_source,
}

// The operations return a promise reference for the caller, or nil when they have finished.
undo_redo_service_undo_resource :: proc(s: ^Undo_Redo_Service, resource: base.Uri) -> ^base.Promise(struct{}) {
	return run_undo(s, undo_redo_service_get_uri_comparison_key(s, resource, context.temp_allocator), 0, false)
}

undo_redo_service_undo_source :: proc(s: ^Undo_Redo_Service, source: Undo_Redo_Source) -> ^base.Promise(struct{}) {
	matched, str_resource := find_closest_element(s, true, source_id = source.id)
	return run_undo(s, str_resource, source.id, false) if matched != nil else nil
}

undo_redo_service_undo :: proc {
	undo_redo_service_undo_resource,
	undo_redo_service_undo_source,
}

undo_redo_service_redo_resource :: proc(s: ^Undo_Redo_Service, resource: base.Uri) -> ^base.Promise(struct{}) {
	return run_redo(s, undo_redo_service_get_uri_comparison_key(s, resource, context.temp_allocator))
}

undo_redo_service_redo_source :: proc(s: ^Undo_Redo_Service, source: Undo_Redo_Source) -> ^base.Promise(struct{}) {
	matched, str_resource := find_closest_element(s, false, source_id = source.id)
	return run_redo(s, str_resource) if matched != nil else nil
}

undo_redo_service_redo :: proc {
	undo_redo_service_redo_resource,
	undo_redo_service_redo_source,
}

// ---------------------------------------------------------------------------------------------------------------------
// Execution

// The state of an operation across promises. Holds references to everything it touches.
@(private = "file")
Flow :: struct {
	service:        ^Undo_Redo_Service,
	str_resource:   string, // owned
	source_id:      int,
	element:        ^Stack_Element,
	snapshot:       ^Edit_Stack_Snapshot, // owned
	undo:           bool,
	undo_confirmed: bool,
	cleanup:        base.Disposable,
	out:            ^base.Promise(struct{}),
}

@(private = "file")
flow_create :: proc(s: ^Undo_Redo_Service, str_resource: string, element: ^Stack_Element, snapshot: ^Edit_Stack_Snapshot, undo, undo_confirmed: bool) -> ^Flow {
	f := new(Flow, heap())
	f^ = {
		service        = s,
		str_resource   = strings.clone(str_resource, heap()),
		element        = element,
		snapshot       = snapshot,
		undo           = undo,
		undo_confirmed = undo_confirmed,
		out            = base.promise_create(struct{}),
	}
	s.refs += 1
	element.refs += 1
	return f
}

// Settles the flow like `p` (nil = done; the reference is taken over) and frees it.
@(private = "file")
flow_finish :: proc(f: ^Flow, p: ^base.Promise(struct{})) {
	if p == nil {
		base.promise_resolve(f.out, struct{}{})
	} else {
		base.promise_follow(f.out, p)
		base.promise_release(p)
	}
	base.promise_release(f.out)
	base.dispose(&f.cleanup)
	if f.snapshot != nil do snapshot_destroy(f.snapshot)
	element_release(f.element)
	service_release(f.service)
	delete(f.str_resource, heap())
	free(f, heap())
}

@(private = "file")
flow_drop :: proc(data: rawptr) {
	flow_finish(cast(^Flow)data, nil)
}

@(private = "file")
notify_warn :: proc(s: ^Undo_Redo_Service, message: string) {
	if s.services.notification != nil do notification_service_warn(s.services.notification, message)
}

// `err` is borrowed.
@(private = "file")
on_error :: proc(s: ^Undo_Redo_Service, err: base.Error, element: ^Stack_Element) {
	base.on_unexpected_error(err)
	// An error occurred while undoing or redoing => drop the undo/redo stack for all affected resources
	for str_resource in element.str_resources do remove_elements_by_key(s, str_resource)
	if s.services.notification != nil do notification_service_error(s.services.notification, err.?)
}

@(private = "file")
continue_in_group :: proc(s: ^Undo_Redo_Service, group_id: int, undo, undo_confirmed: bool) -> ^base.Promise(struct{}) {
	if group_id == 0 do return nil
	matched, str_resource := find_closest_element(s, undo, group_id = group_id)
	if matched == nil do return nil
	return run_undo(s, str_resource, 0, undo_confirmed) if undo else run_redo(s, str_resource)
}

// Takes over the snapshot and the cleanup.
@(private = "file")
safe_invoke_with_locks :: proc(
	s: ^Undo_Redo_Service,
	element: ^Stack_Element,
	snapshot: ^Edit_Stack_Snapshot,
	cleanup: base.Disposable,
	undo, undo_confirmed: bool,
) -> ^base.Promise(struct{}) {
	cleanup := cleanup
	for stack in snapshot.stacks do if stack.locked {
		base.dispose(&cleanup)
		snapshot_destroy(snapshot)
		return base.promise_rejected(struct{}, base.error_create("Cannot acquire edit stack lock"))
	}
	snapshot_set_locked(snapshot, true)
	element.refs += 1
	defer element_release(element)
	result, err := (element.actual.undo if undo else element.actual.redo)(element.actual)
	if err == nil && result != nil {
		f := flow_create(s, "", element, snapshot, undo, undo_confirmed)
		f.cleanup = cleanup
		out := base.promise_retain(f.out)
		base.promise_then(result, f, proc(data: rawptr, _: struct{}, err: base.Error) {
			f := cast(^Flow)data
			snapshot_set_locked(f.snapshot, false)
			base.dispose(&f.cleanup)
			if f.service.disposed {
				flow_finish(f, nil)
			} else if err != nil {
				on_error(f.service, err, f.element)
				flow_finish(f, nil)
			} else {
				flow_finish(f, continue_in_group(f.service, f.element.group_id, f.undo, f.undo_confirmed))
			}
		}, flow_drop)
		base.promise_release(result)
		return out
	}
	snapshot_set_locked(snapshot, false)
	snapshot_destroy(snapshot)
	base.dispose(&cleanup)
	if err != nil {
		on_error(s, err, element)
		base.error_destroy(err)
		return nil
	}
	return continue_in_group(s, element.group_id, undo, undo_confirmed)
}

@(private = "file")
get_affected_edit_stacks :: proc(s: ^Undo_Redo_Service, element: ^Stack_Element) -> ^Edit_Stack_Snapshot {
	stacks := make([]^Edit_Stack, len(element.str_resources), heap())
	for str_resource, i in element.str_resources {
		stacks[i] = base.js_map_get(&s.edit_stacks, str_resource) or_else &missing_edit_stack
	}
	return snapshot_create(stacks)
}

@(private = "file")
try_to_split_and_run :: proc(
	s: ^Undo_Redo_Service,
	str_resource: string,
	element: ^Stack_Element,
	ignore: ^Removed_Resources,
	message: string,
	undo: bool,
) -> ^base.Promise(struct{}) {
	if element_can_split(element) {
		split_workspace_element(s, element, ignore, undo)
		notify_warn(s, message)
		return run_undo(s, str_resource, 0, true) if undo else run_redo(s, str_resource)
	}
	// Cannot safely split this workspace element => flush all undo/redo stacks
	for key in element.str_resources do remove_elements_by_key(s, key)
	notify_warn(s, message)
	return nil
}

// `failed`: the operation must not go on and `result` replaces it.
@(private = "file")
check_workspace :: proc(
	s: ^Undo_Redo_Service,
	str_resource: string,
	element: ^Stack_Element,
	snapshot: ^Edit_Stack_Snapshot,
	check_invalidated_resources: bool,
	undo: bool,
) -> (
	result: ^base.Promise(struct{}),
	failed: bool,
) {
	element.refs += 1
	defer element_release(element)
	verb := "undo" if undo else "redo"
	label := element.actual.label

	problems: ^Removed_Resources
	if base.js_map_len(&element.removed_resources) > 0 do problems = &element.removed_resources
	else if check_invalidated_resources && base.js_map_len(&element.invalidated_resources) > 0 do problems = &element.invalidated_resources
	if problems != nil {
		message := fmt.tprintf("Could not %s '%s' across all files. %s", verb, label, removed_create_message(problems, context.temp_allocator))
		return try_to_split_and_run(s, str_resource, element, problems, message, undo), true
	}

	// this must be the last past or future element in all the impacted resources!
	names := make([dynamic]string, context.temp_allocator)
	for stack in snapshot.stacks {
		if stack_last(stack.past[:] if undo else stack.future[:]) != element do append(&names, stack.resource_label)
	}
	if len(names) > 0 {
		message := fmt.tprintf(
			"Could not %s '%s' across all files because changes were made to %s",
			verb,
			label,
			strings.join(names[:], ", ", context.temp_allocator),
		)
		return try_to_split_and_run(s, str_resource, element, nil, message, undo), true
	}

	for stack in snapshot.stacks do if stack.locked do append(&names, stack.resource_label)
	if len(names) > 0 {
		message := fmt.tprintf(
			"Could not %s '%s' across all files because there is already an undo or redo operation running on %s",
			verb,
			label,
			strings.join(names[:], ", ", context.temp_allocator),
		)
		return try_to_split_and_run(s, str_resource, element, nil, message, undo), true
	}

	// check if new stack elements were added in the meantime...
	if !snapshot_is_valid(snapshot) {
		message := fmt.tprintf("Could not %s '%s' across all files because an undo or redo operation occurred in the meantime", verb, label)
		return try_to_split_and_run(s, str_resource, element, nil, message, undo), true
	}
	return nil, false
}

// Whether at least another element with the same group is ready to be undone.
@(private = "file")
is_part_of_undo_group :: proc(s: ^Undo_Redo_Service, element: ^Stack_Element) -> bool {
	if element.group_id == 0 do return false
	cursor: base.Js_Map_Cursor
	for _, stack in base.js_map_next(&s.edit_stacks, &cursor) {
		past := stack_last(stack.past[:])
		if past == nil do continue
		if past == element {
			second := stack_last(stack.past[:], 1)
			if second != nil && second.group_id == element.group_id do return true
		}
		// Like upstream this also matches the element itself.
		if past.group_id == element.group_id do return true
	}
	return false
}

@(private = "file")
Undo_Choice :: enum u8 {
	All,
	This,
	Cancel,
}

@(private = "file")
run_workspace :: proc(s: ^Undo_Redo_Service, str_resource: string, element: ^Stack_Element, undo, undo_confirmed: bool) -> ^base.Promise(struct{}) {
	snapshot := get_affected_edit_stacks(s, element)
	// invalidated resources will be checked after the prepare call
	if result, failed := check_workspace(s, str_resource, element, snapshot, false, undo); failed {
		snapshot_destroy(snapshot)
		return result
	}
	f := flow_create(s, str_resource, element, snapshot, undo, undo_confirmed)
	out := base.promise_retain(f.out)
	if !undo || !element_can_split(element) || is_part_of_undo_group(s, element) || s.services.dialog == nil {
		prepare_workspace(f)
		return out
	}
	// this element can be split
	choice :: proc(data: rawptr, _: Checkbox_Result) -> ^base.Promise(base.Js_Value) {
		return base.promise_resolved(base.Js_Value(f64(uintptr(data))))
	}
	buttons := [?]Prompt_Button {
		{fmt.tprintf("&&Undo in %d Files", len(snapshot.stacks)), rawptr(uintptr(Undo_Choice.All)), choice},
		{"Undo this &&File", rawptr(uintptr(Undo_Choice.This)), choice},
	}
	dialog := s.services.dialog
	prompt := dialog.prompt(dialog.data, Prompt {
		type          = .Info,
		message       = fmt.tprintf("Would you like to undo '%s' across all files?", element.actual.label),
		buttons       = buttons[:],
		cancel_button = Prompt_Button{"", rawptr(uintptr(Undo_Choice.Cancel)), choice},
	})
	base.promise_then(prompt, f, proc(data: rawptr, value: Prompt_Result, err: base.Error) {
		f := cast(^Flow)data
		self := f.service
		if err != nil {
			base.promise_reject(f.out, err)
			flow_finish(f, nil)
			return
		}
		answer, is_number := value.result.(f64)
		if self.disposed || !is_number || Undo_Choice(answer) == .Cancel {
			flow_finish(f, nil)
			return
		}
		if Undo_Choice(answer) == .This {
			split_workspace_element(self, f.element, nil, true)
			flow_finish(f, run_undo(self, f.str_resource, 0, true))
			return
		}
		// It is possible that the element has been made invalid in the meantime
		if result, failed := check_workspace(self, f.str_resource, f.element, f.snapshot, false, true); failed {
			flow_finish(f, result)
			return
		}
		f.undo_confirmed = true
		prepare_workspace(f)
	}, flow_drop)
	base.promise_release(prompt)
	return out
}

// _invokeWorkspacePrepare. Always continues from a microtask, like the `await` upstream.
@(private = "file")
prepare_workspace :: proc(f: ^Flow) {
	actual := f.element.actual
	preparation: ^base.Promise(base.Disposable)
	if actual.prepare_undo_redo != nil do switch p in actual.prepare_undo_redo(actual) {
	case base.Disposable: preparation = base.promise_resolved(p)
	case ^base.Promise(base.Disposable): preparation = p
	case base.Error_Info:
		preparation = base.promise_rejected(base.Disposable, p)
		base.error_destroy(p)
	}
	if preparation == nil do preparation = base.promise_resolved(base.Disposable{})
	base.promise_then(preparation, f, proc(data: rawptr, value: base.Disposable, err: base.Error) {
		f := cast(^Flow)data
		self := f.service
		if err != nil {
			if !self.disposed do on_error(self, err, f.element)
			flow_finish(f, nil)
			return
		}
		f.cleanup = value
		if self.disposed {
			flow_finish(f, nil)
			return
		}
		// now also check that there are no more invalidated resources
		if result, failed := check_workspace(self, f.str_resource, f.element, f.snapshot, true, f.undo); failed {
			flow_finish(f, result)
			return
		}
		for stack in f.snapshot.stacks {
			if f.undo do stack_move(stack, &stack.past, &stack.future, f.element)
			else do stack_move(stack, &stack.future, &stack.past, f.element)
		}
		snapshot, cleanup := f.snapshot, f.cleanup
		f.snapshot = nil
		f.cleanup = {}
		flow_finish(f, safe_invoke_with_locks(self, f.element, snapshot, cleanup, f.undo, f.undo_confirmed))
	}, flow_drop)
	base.promise_release(preparation)
}

@(private = "file")
run_resource :: proc(s: ^Undo_Redo_Service, stack: ^Edit_Stack, element: ^Stack_Element, undo, undo_confirmed: bool) -> ^base.Promise(struct{}) {
	if !element.is_valid {
		// invalid element => immediately flush edit stack!
		stack_flush_all_elements(stack)
		return nil
	}
	if stack.locked {
		verb := "undo" if undo else "redo"
		notify_warn(s, fmt.tprintf("Could not %s '%s' because there is already an undo or redo operation running.", verb, element.actual.label))
		return nil
	}
	stacks := make([]^Edit_Stack, 1, heap())
	stacks[0] = stack
	snapshot := snapshot_create(stacks)
	cleanup: base.Disposable
	actual := element.actual
	if actual.type == .Workspace && actual.prepare_undo_redo != nil do switch p in actual.prepare_undo_redo(actual) {
	case base.Disposable:
		cleanup = p
	case base.Error_Info:
		snapshot_destroy(snapshot)
		defer base.error_destroy(p)
		return base.promise_rejected(struct{}, p)
	case ^base.Promise(base.Disposable):
		f := flow_create(s, "", element, snapshot, undo, undo_confirmed)
		out := base.promise_retain(f.out)
		base.promise_then(p, f, proc(data: rawptr, value: base.Disposable, err: base.Error) {
			f := cast(^Flow)data
			if err != nil || f.service.disposed {
				if err != nil do base.promise_reject(f.out, err)
				else do f.cleanup = value
				flow_finish(f, nil)
				return
			}
			snapshot := f.snapshot
			f.snapshot = nil
			flow_finish(f, move_and_invoke(f.service, snapshot, f.element, value, f.undo, f.undo_confirmed))
		}, flow_drop)
		base.promise_release(p)
		return out
	}
	return move_and_invoke(s, snapshot, element, cleanup, undo, undo_confirmed)
}

@(private = "file")
move_and_invoke :: proc(
	s: ^Undo_Redo_Service,
	snapshot: ^Edit_Stack_Snapshot,
	element: ^Stack_Element,
	cleanup: base.Disposable,
	undo, undo_confirmed: bool,
) -> ^base.Promise(struct{}) {
	stack := snapshot.stacks[0]
	if undo do stack_move(stack, &stack.past, &stack.future, element)
	else do stack_move(stack, &stack.future, &stack.past, element)
	return safe_invoke_with_locks(s, element, snapshot, cleanup, undo, undo_confirmed)
}

@(private = "file")
run_undo :: proc(s: ^Undo_Redo_Service, str_resource: string, source_id: int, undo_confirmed: bool) -> ^base.Promise(struct{}) {
	stack := base.js_map_get(&s.edit_stacks, str_resource) or_else nil
	if stack == nil do return nil
	element := stack_last(stack.past[:])
	if element == nil do return nil
	if element.group_id != 0 {
		// this element is a part of a group, we need to make sure undoing in a group is in order
		matched, matched_resource := find_closest_element(s, true, group_id = element.group_id)
		if matched != nil && matched != element do return run_undo(s, matched_resource, source_id, undo_confirmed)
	}
	should_prompt := element.source_id != source_id || element.actual.confirm_before_undo
	if should_prompt && !undo_confirmed && s.services.dialog != nil do return confirm_and_continue_undo(s, str_resource, source_id, element)
	if element.type == .Workspace do return run_workspace(s, str_resource, element, true, undo_confirmed)
	return run_resource(s, stack, element, true, undo_confirmed)
}

// A different source, or the element asks for a confirmation.
@(private = "file")
confirm_and_continue_undo :: proc(s: ^Undo_Redo_Service, str_resource: string, source_id: int, element: ^Stack_Element) -> ^base.Promise(struct{}) {
	f := flow_create(s, str_resource, element, nil, true, false)
	f.source_id = source_id
	out := base.promise_retain(f.out)
	dialog := s.services.dialog
	answer := dialog.confirm(dialog.data, Confirmation {
		message        = fmt.tprintf("Would you like to undo '%s'?", element.actual.label),
		primary_button = "&&Yes",
		cancel_button  = "No",
	})
	base.promise_then(answer, f, proc(data: rawptr, value: Confirmation_Result, err: base.Error) {
		f := cast(^Flow)data
		if err != nil do base.promise_reject(f.out, err)
		proceed := err == nil && value.confirmed && !f.service.disposed
		flow_finish(f, run_undo(f.service, f.str_resource, f.source_id, true) if proceed else nil)
	}, flow_drop)
	base.promise_release(answer)
	return out
}

@(private = "file")
run_redo :: proc(s: ^Undo_Redo_Service, str_resource: string) -> ^base.Promise(struct{}) {
	stack := base.js_map_get(&s.edit_stacks, str_resource) or_else nil
	if stack == nil do return nil
	element := stack_last(stack.future[:])
	if element == nil do return nil
	if element.group_id != 0 {
		// this element is a part of a group, we need to make sure redoing in a group is in order
		matched, matched_resource := find_closest_element(s, false, group_id = element.group_id)
		if matched != nil && matched != element do return run_redo(s, matched_resource)
	}
	if element.type == .Workspace do return run_workspace(s, str_resource, element, false, false)
	return run_resource(s, stack, element, false, false)
}
