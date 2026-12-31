// Ported from vscode/src/vs/platform/undoRedo/common/undoRedo.ts (MIT)
package platform

import "hc:base"

Undo_Redo_Element_Type :: enum u8 {
	Resource,
	Workspace,
}

// Pushed elements belong to the service, which calls `destroy` when no stack holds them any more. An implementer embeds this
// struct with `using` as first field (or sets `data`) and recognises its own elements by comparing the `undo` procedure.
Undo_Redo_Element :: struct {
	type:                Undo_Redo_Element_Type,
	resource:            base.Uri, // Resource only
	resources:           []base.Uri, // Workspace only
	label:               string,
	code:                string,
	confirm_before_undo: bool,
	data:                rawptr,
	// A nil promise means the work is done. The promise reference goes to the service. The error is taken over.
	undo:                proc(e: ^Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error),
	redo:                proc(e: ^Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error),
	// Workspace only, optional. Returns independent resource elements; they and the slice (from `allocator`) go to the caller.
	split:               proc(e: ^Undo_Redo_Element, allocator := context.allocator) -> []^Undo_Redo_Element,
	// Workspace only, optional.
	prepare_undo_redo:   proc(e: ^Undo_Redo_Element) -> Undo_Redo_Preparation,
	// Frees the element with everything it owns. Optional for static elements.
	destroy:             proc(e: ^Undo_Redo_Element),
}

// nil: nothing to prepare and nothing to clean up. The Disposable runs after the undo or redo.
Undo_Redo_Preparation :: union {
	base.Disposable,
	^base.Promise(base.Disposable), // the reference goes to the service
	base.Error_Info,
}

// Both slices are owned by the caller, the elements by the service.
Past_Future_Elements :: struct {
	past:   []^Undo_Redo_Element,
	future: []^Undo_Redo_Element,
}

past_future_elements_destroy :: proc(e: Past_Future_Elements, allocator := context.allocator) {
	delete(e.past, allocator)
	delete(e.future, allocator)
}

Uri_Comparison_Key_Computer :: struct {
	data:               rawptr,
	get_comparison_key: proc(data: rawptr, uri: base.Uri, allocator := context.allocator) -> string,
}

// Owns the uri and the ids.
Resource_Edit_Stack_Snapshot :: struct {
	resource: base.Uri,
	elements: []int,
}

resource_edit_stack_snapshot_destroy :: proc(s: ^Resource_Edit_Stack_Snapshot, allocator := context.allocator) {
	base.uri_destroy(s.resource, allocator)
	delete(s.elements, allocator)
	s^ = {}
}

// The zero value is `UndoRedoGroup.None`.
Undo_Redo_Group :: struct {
	id:    int,
	order: int,
}

@(private = "file")
last_group_id: int

@(private = "file")
last_source_id: int

undo_redo_group_create :: proc() -> Undo_Redo_Group {
	last_group_id += 1
	return {last_group_id, 1}
}

// Accepts nil, which is the None group.
undo_redo_group_next_order :: proc(g: ^Undo_Redo_Group) -> int {
	if g == nil || g.id == 0 do return 0
	g.order += 1
	return g.order - 1
}

// The zero value is `UndoRedoSource.None`.
Undo_Redo_Source :: struct {
	id:    int,
	order: int,
}

undo_redo_source_create :: proc() -> Undo_Redo_Source {
	last_source_id += 1
	return {last_source_id, 1}
}

// Accepts nil, which is the None source.
undo_redo_source_next_order :: proc(s: ^Undo_Redo_Source) -> int {
	if s == nil || s.id == 0 do return 0
	s.order += 1
	return s.order - 1
}
