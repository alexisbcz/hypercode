// Ported from vscode/src/vs/editor/common/model/editStack.ts (MIT)
//
// The undo elements of text models. The stacks themselves are in platform's undo service, which also owns the elements.
//
// While an element takes more edits it holds a list of changes; when it is closed, it is packed into one block of memory, so
// that a "replace all" costs its text and 16 bytes per change.
package editor_common

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"

import "hc:base"
import "hc:platform"

@(private = "file")
same_uri :: proc(a, b: base.Uri) -> bool {
	return a.scheme == b.scheme && a.authority == b.authority && a.path == b.path && a.query == b.query && a.fragment == b.fragment
}

// #region One model

@(private)
Single_Model_Edit_Stack_Data :: struct {
	before_version_id:   int,
	after_version_id:    int,
	before_eol:          End_Of_Line_Sequence,
	after_eol:           End_Of_Line_Sequence,
	before_cursor_state: []Selection,
	after_cursor_state:  []Selection,
	changes:             []Text_Change,
}

Single_Model_Edit_Stack_Element :: struct {
	using element: platform.Undo_Redo_Element, // type, resource (owned), label, code
	model:         ^Text_Model, // nil while the model is closed
	is_open:       bool, // then `open` holds the data, else `packed`
	open:          Single_Model_Edit_Stack_Data,
	packed:        []byte,
	allocator:     runtime.Allocator,
}

// label and code must be constants.
single_model_edit_stack_element_create :: proc(label, code: string, model: ^Text_Model, before_cursor_state: []Selection, allocator := context.allocator) -> ^Single_Model_Edit_Stack_Element {
	e := element_create(label, code, model.uri, model, allocator)
	version := text_model_get_alternative_version_id(model)
	eol := text_model_get_end_of_line_sequence(model)
	e.is_open = true
	e.open = {
		before_version_id   = version,
		after_version_id    = version,
		before_eol          = eol,
		after_eol           = eol,
		before_cursor_state = slice.clone(before_cursor_state, allocator),
		after_cursor_state  = slice.clone(before_cursor_state, allocator),
	}
	return e
}

@(private = "file")
element_create :: proc(label, code: string, resource: base.Uri, model: ^Text_Model, allocator: runtime.Allocator) -> ^Single_Model_Edit_Stack_Element {
	e := new(Single_Model_Edit_Stack_Element, allocator)
	e.allocator = allocator
	e.element = {
		type     = .Resource,
		resource = base.uri_clone(resource, allocator),
		label    = label,
		code     = code,
		undo     = single_undo,
		redo     = single_redo,
		destroy  = single_destroy,
	}
	e.model = model
	return e
}

@(private = "file")
data_destroy :: proc(d: Single_Model_Edit_Stack_Data, allocator: runtime.Allocator) {
	delete(d.before_cursor_state, allocator)
	delete(d.after_cursor_state, allocator)
	text_changes_destroy(d.changes, allocator)
}

@(private = "file")
single_destroy :: proc(raw: ^platform.Undo_Redo_Element) {
	e := (^Single_Model_Edit_Stack_Element)(raw)
	data_destroy(e.open, e.allocator)
	delete(e.packed, e.allocator)
	base.uri_destroy(e.resource, e.allocator)
	free(e, e.allocator)
}

// For logs. Owned by the caller.
single_model_edit_stack_element_to_string :: proc(e: ^Single_Model_Edit_Stack_Element, allocator := context.allocator) -> string {
	data := unpack(e.packed, context.allocator) if !e.is_open else e.open
	defer if !e.is_open do data_destroy(data, context.allocator)
	b := strings.builder_make(allocator)
	for change, i in data.changes {
		if i > 0 do strings.write_string(&b, ", ")
		text := text_change_to_string(change)
		defer delete(text)
		strings.write_string(&b, text)
	}
	return strings.to_string(b)
}

single_model_edit_stack_element_matches_resource :: proc(e: ^Single_Model_Edit_Stack_Element, resource: base.Uri) -> bool {
	return same_uri(e.resource, resource)
}

// nil when the model is closed; the element keeps its resource.
single_model_edit_stack_element_set_model :: proc(e: ^Single_Model_Edit_Stack_Element, model: ^Text_Model) {
	e.model = model
}

single_model_edit_stack_element_can_append :: proc(e: ^Single_Model_Edit_Stack_Element, model: ^Text_Model) -> bool {
	return e.model == model && e.is_open
}

// Copies its arguments.
single_model_edit_stack_element_append :: proc(
	e: ^Single_Model_Edit_Stack_Element,
	text_changes: []Text_Change,
	after_eol: End_Of_Line_Sequence,
	after_version_id: int,
	after_cursor_state: []Selection,
) {
	if !e.is_open do return
	d := &e.open
	if len(text_changes) > 0 {
		compressed := compress_consecutive_text_changes(d.changes, text_changes, e.allocator)
		text_changes_destroy(d.changes, e.allocator)
		d.changes = compressed
	}
	d.after_eol = after_eol
	d.after_version_id = after_version_id
	after := slice.clone(after_cursor_state, e.allocator)
	delete(d.after_cursor_state, e.allocator)
	d.after_cursor_state = after
}

single_model_edit_stack_element_close :: proc(e: ^Single_Model_Edit_Stack_Element) {
	if !e.is_open do return
	e.is_open = false
	e.packed = pack(e.open, e.allocator)
	data_destroy(e.open, e.allocator)
	e.open = {}
}

single_model_edit_stack_element_open :: proc(e: ^Single_Model_Edit_Stack_Element) {
	if e.is_open do return
	e.is_open = true
	e.open = unpack(e.packed, e.allocator)
	delete(e.packed, e.allocator)
	e.packed = nil
}

@(private = "file")
single_undo :: proc(raw: ^platform.Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error) {
	return nil, single_apply((^Single_Model_Edit_Stack_Element)(raw), true)
}

@(private = "file")
single_redo :: proc(raw: ^platform.Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error) {
	return nil, single_apply((^Single_Model_Edit_Stack_Element)(raw), false)
}

@(private = "file")
single_apply :: proc(e: ^Single_Model_Edit_Stack_Element, undo: bool) -> base.Error {
	if e.model == nil do return base.error_create("Invalid SingleModelEditStackElement") // don't have a model
	single_model_edit_stack_element_close(e)
	d := unpack(e.packed, context.allocator)
	defer data_destroy(d, context.allocator)
	if undo do text_model_apply_undo(e.model, d.changes, d.before_eol, d.before_version_id, d.before_cursor_state)
	else do text_model_apply_redo(e.model, d.changes, d.after_eol, d.after_version_id, d.after_cursor_state)
	return nil
}

// Bytes in memory. Closes the element.
single_model_edit_stack_element_heap_size :: proc(e: ^Single_Model_Edit_Stack_Element) -> int {
	single_model_edit_stack_element_close(e)
	return len(e.packed) + size_of(Single_Model_Edit_Stack_Element)
}

@(private = "file")
Packed_Header :: struct {
	before_version_id, after_version_id: int,
	before_eol, after_eol:               End_Of_Line_Sequence,
	before_cursors, after_cursors:       int,
	changes:                             int,
}

@(private = "file")
pack :: proc(d: Single_Model_Edit_Stack_Data, allocator: runtime.Allocator) -> []byte {
	header := Packed_Header {
		d.before_version_id,
		d.after_version_id,
		d.before_eol,
		d.after_eol,
		len(d.before_cursor_state),
		len(d.after_cursor_state),
		len(d.changes),
	}
	before, after := slice.to_bytes(d.before_cursor_state), slice.to_bytes(d.after_cursor_state)
	size := size_of(header) + len(before) + len(after)
	for c in d.changes do size += text_change_write_size(c)
	b := make([]byte, size, allocator)
	at := copy(b, mem.ptr_to_bytes(&header))
	at += copy(b[at:], before)
	at += copy(b[at:], after)
	for c in d.changes do at = text_change_write(c, b, at)
	return b
}

@(private = "file")
unpack :: proc(b: []byte, allocator: runtime.Allocator) -> (d: Single_Model_Edit_Stack_Data) {
	if len(b) == 0 do return
	header: Packed_Header
	at := copy(mem.ptr_to_bytes(&header), b)
	d.before_version_id, d.after_version_id = header.before_version_id, header.after_version_id
	d.before_eol, d.after_eol = header.before_eol, header.after_eol
	d.before_cursor_state = make([]Selection, header.before_cursors, allocator)
	at += copy(slice.to_bytes(d.before_cursor_state), b[at:])
	d.after_cursor_state = make([]Selection, header.after_cursors, allocator)
	at += copy(slice.to_bytes(d.after_cursor_state), b[at:])
	changes := make([dynamic]Text_Change, 0, header.changes, allocator)
	for _ in 0 ..< header.changes do at = text_change_read(b, at, &changes, allocator)
	d.changes = changes[:]
	return
}

// #endregion
// #region Several models

// Loads the models of an element before an undo or redo.
Undo_Redo_Delegate :: struct {
	data:              rawptr,
	prepare_undo_redo: proc(data: rawptr, element: ^Multi_Model_Edit_Stack_Element) -> platform.Undo_Redo_Preparation,
}

Multi_Model_Edit_Stack_Element :: struct {
	using element: platform.Undo_Redo_Element, // type, resources (borrowed from the parts), label, code
	is_open:       bool,
	parts:         []^Single_Model_Edit_Stack_Element, // owned
	delegate:      Undo_Redo_Delegate,
	allocator:     runtime.Allocator,
}

// Takes over the elements, but not the slice. label and code must be constants. The parts must have different resources.
multi_model_edit_stack_element_create :: proc(label, code: string, parts: []^Single_Model_Edit_Stack_Element, allocator := context.allocator) -> ^Multi_Model_Edit_Stack_Element {
	e := new(Multi_Model_Edit_Stack_Element, allocator)
	e.allocator = allocator
	e.is_open = true
	e.parts = slice.clone(parts, allocator)
	resources := make([]base.Uri, len(parts), allocator)
	for part, i in parts do resources[i] = part.resource
	e.element = {
		type              = .Workspace,
		resources         = resources,
		label             = label,
		code              = code,
		undo              = multi_undo,
		redo              = multi_redo,
		split             = multi_split,
		prepare_undo_redo = multi_prepare,
		destroy           = multi_destroy,
	}
	return e
}

@(private = "file")
multi_destroy :: proc(raw: ^platform.Undo_Redo_Element) {
	e := (^Multi_Model_Edit_Stack_Element)(raw)
	for part in e.parts do single_destroy(part)
	delete(e.parts, e.allocator)
	delete(e.resources, e.allocator)
	free(e, e.allocator)
}

multi_model_edit_stack_element_set_delegate :: proc(e: ^Multi_Model_Edit_Stack_Element, delegate: Undo_Redo_Delegate) {
	e.delegate = delegate
}

@(private = "file")
multi_prepare :: proc(raw: ^platform.Undo_Redo_Element) -> platform.Undo_Redo_Preparation {
	e := (^Multi_Model_Edit_Stack_Element)(raw)
	if e.delegate.prepare_undo_redo == nil do return nil
	return e.delegate.prepare_undo_redo(e.delegate.data, e)
}

// The slice is owned by the caller, the resources by the element.
multi_model_edit_stack_element_get_missing_models :: proc(e: ^Multi_Model_Edit_Stack_Element, allocator := context.allocator) -> []base.Uri {
	result := make([dynamic]base.Uri, allocator)
	for part in e.parts do if part.model == nil do append(&result, part.resource)
	return result[:]
}

@(private = "file")
find_part :: proc(e: ^Multi_Model_Edit_Stack_Element, resource: base.Uri) -> ^Single_Model_Edit_Stack_Element {
	for part in e.parts do if same_uri(part.resource, resource) do return part
	return nil
}

multi_model_edit_stack_element_matches_resource :: proc(e: ^Multi_Model_Edit_Stack_Element, resource: base.Uri) -> bool {
	return find_part(e, resource) != nil
}

// model nil: the model of the resource was closed.
multi_model_edit_stack_element_set_model :: proc(e: ^Multi_Model_Edit_Stack_Element, resource: base.Uri, model: ^Text_Model) {
	if part := find_part(e, resource); part != nil do part.model = model
}

multi_model_edit_stack_element_can_append :: proc(e: ^Multi_Model_Edit_Stack_Element, model: ^Text_Model) -> bool {
	if !e.is_open do return false
	part := find_part(e, model.uri)
	return part != nil && single_model_edit_stack_element_can_append(part, model)
}

multi_model_edit_stack_element_close :: proc(e: ^Multi_Model_Edit_Stack_Element) {
	e.is_open = false
}

@(private = "file")
multi_undo :: proc(raw: ^platform.Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error) {
	e := (^Multi_Model_Edit_Stack_Element)(raw)
	e.is_open = false
	for part in e.parts do if err := single_apply(part, true); err != nil do return nil, err
	return nil, nil
}

@(private = "file")
multi_redo :: proc(raw: ^platform.Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error) {
	e := (^Multi_Model_Edit_Stack_Element)(raw)
	for part in e.parts do if err := single_apply(part, false); err != nil do return nil, err
	return nil, nil
}

multi_model_edit_stack_element_heap_size :: proc(e: ^Multi_Model_Edit_Stack_Element, resource: base.Uri) -> int {
	part := find_part(e, resource)
	return single_model_edit_stack_element_heap_size(part) if part != nil else 0
}

// Upstream hands out the parts themselves. Here they stay with this element, so these are copies.
@(private = "file")
multi_split :: proc(raw: ^platform.Undo_Redo_Element, allocator := context.allocator) -> []^platform.Undo_Redo_Element {
	e := (^Multi_Model_Edit_Stack_Element)(raw)
	result := make([]^platform.Undo_Redo_Element, len(e.parts), allocator)
	for part, i in e.parts {
		single_model_edit_stack_element_close(part)
		copied := element_create(part.label, part.code, part.resource, part.model, part.allocator)
		copied.packed = slice.clone(part.packed, part.allocator)
		result[i] = copied
	}
	return result
}

// #endregion
// #region Either

Edit_Stack_Element :: union {
	^Single_Model_Edit_Stack_Element,
	^Multi_Model_Edit_Stack_Element,
}

// `isEditStackElement`: nil if the element is from somebody else. Accepts nil.
edit_stack_element_of :: proc(e: ^platform.Undo_Redo_Element) -> Edit_Stack_Element {
	if e == nil do return nil
	if e.undo == single_undo do return (^Single_Model_Edit_Stack_Element)(e)
	if e.undo == multi_undo do return (^Multi_Model_Edit_Stack_Element)(e)
	return nil
}

is_edit_stack_element :: proc(e: ^platform.Undo_Redo_Element) -> bool {return edit_stack_element_of(e) != nil}

// model nil: the model of the resource was closed.
edit_stack_element_set_model :: proc(element: Edit_Stack_Element, resource: base.Uri, model: ^Text_Model) {
	switch e in element {
	case ^Single_Model_Edit_Stack_Element: e.model = model
	case ^Multi_Model_Edit_Stack_Element: multi_model_edit_stack_element_set_model(e, resource, model)
	}
}

edit_stack_element_matches_resource :: proc(element: Edit_Stack_Element, resource: base.Uri) -> bool {
	switch e in element {
	case ^Single_Model_Edit_Stack_Element: return single_model_edit_stack_element_matches_resource(e, resource)
	case ^Multi_Model_Edit_Stack_Element: return multi_model_edit_stack_element_matches_resource(e, resource)
	}
	return false
}

// In bytes. Packs the element, so it takes no more edits.
edit_stack_element_heap_size :: proc(element: Edit_Stack_Element, resource: base.Uri) -> int {
	switch e in element {
	case ^Single_Model_Edit_Stack_Element: return single_model_edit_stack_element_heap_size(e)
	case ^Multi_Model_Edit_Stack_Element: return multi_model_edit_stack_element_heap_size(e, resource)
	}
	return 0
}

// #endregion

// The connection of a model to the undo service.
Edit_Stack :: struct {
	model:             ^Text_Model,
	undo_redo_service: ^platform.Undo_Redo_Service,
}

@(private = "file")
last_element :: proc(s: ^Edit_Stack) -> Edit_Stack_Element {
	return edit_stack_element_of(platform.undo_redo_service_get_last_element(s.undo_redo_service, s.model.uri))
}

edit_stack_push_stack_element :: proc(s: ^Edit_Stack) {
	switch e in last_element(s) {
	case ^Single_Model_Edit_Stack_Element: single_model_edit_stack_element_close(e)
	case ^Multi_Model_Edit_Stack_Element: multi_model_edit_stack_element_close(e)
	}
}

edit_stack_pop_stack_element :: proc(s: ^Edit_Stack) {
	// An element for several models can not be opened again.
	if e, ok := last_element(s).(^Single_Model_Edit_Stack_Element); ok do single_model_edit_stack_element_open(e)
}

edit_stack_clear :: proc(s: ^Edit_Stack) {
	platform.undo_redo_service_remove_elements(s.undo_redo_service, s.model.uri)
}

// The element, or the part of one, that takes the next edit of the model.
@(private = "file")
get_or_create_element :: proc(s: ^Edit_Stack, before_cursor_state: []Selection, group: ^platform.Undo_Redo_Group) -> ^Single_Model_Edit_Stack_Element {
	switch e in last_element(s) {
	case ^Single_Model_Edit_Stack_Element:
		if single_model_edit_stack_element_can_append(e, s.model) do return e
	case ^Multi_Model_Edit_Stack_Element:
		if multi_model_edit_stack_element_can_append(e, s.model) do return find_part(e, s.model.uri)
	}
	// The element may outlive the model.
	e := single_model_edit_stack_element_create("Typing", "undoredo.textBufferEdit", s.model, before_cursor_state, runtime.heap_allocator())
	platform.undo_redo_service_push_element(s.undo_redo_service, e, group)
	return e
}

@(private = "file")
append_to :: proc(s: ^Edit_Stack, e: ^Single_Model_Edit_Stack_Element, changes: []Text_Change, after_cursor_state: []Selection) {
	single_model_edit_stack_element_append(
		e,
		changes,
		text_model_get_end_of_line_sequence(s.model),
		text_model_get_alternative_version_id(s.model),
		after_cursor_state,
	)
}

edit_stack_push_eol :: proc(s: ^Edit_Stack, eol: End_Of_Line_Sequence) {
	e := get_or_create_element(s, nil, nil)
	text_model_set_eol(s.model, eol)
	append_to(s, e, nil, nil)
}

// The operations must be valid ones of the model, inside of text_model_push_edit_operations. The result is owned by the caller.
edit_stack_push_edit_operation :: proc(
	s: ^Edit_Stack,
	before_cursor_state: []Selection,
	edit_operations: []Valid_Annotated_Edit_Operation,
	cursor_state_computer: Cursor_State_Computer,
	group: ^platform.Undo_Redo_Group,
	reason: ^Text_Model_Edit_Source,
	allocator := context.allocator,
) -> []Selection {
	e := get_or_create_element(s, before_cursor_state, group)
	inverse := text_model_apply_validated_edits(s.model, edit_operations, reason if reason != nil else edit_sources_unknown("pushEditOperation"))
	after_cursor_state: []Selection
	if cursor_state_computer.call != nil {
		context.allocator = allocator
		after_cursor_state = cursor_state_computer.call(cursor_state_computer.data, inverse)
	}
	text_changes := make([]Text_Change, len(inverse))
	defer delete(text_changes)
	for op, i in inverse do text_changes[i] = op.text_change
	slice.stable_sort_by(text_changes, proc(a, b: Text_Change) -> bool {return a.old_position < b.old_position})
	append_to(s, e, text_changes, after_cursor_state)
	return after_cursor_state
}
