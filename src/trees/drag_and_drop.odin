// Ported from pierrecomputer/pierre/packages/trees/src/model/dragAndDrop.ts (Apache-2.0)
package trees

import "core:slice"
import "core:strings"
import "hc:base"

// The strings are owned by the controller.
Drag_Session :: struct {
	dragged_paths: []string,
	primary_path:  string,
	has_target:    bool,
	target:        Drop_Target,
}

// A drag moves each subtree once, even when a folder and items inside of it are selected. The strings are borrowed.
@(private)
normalize_dragged_paths :: proc(paths: []string, allocator := context.temp_allocator) -> []string {
	unique := unique_paths(paths, context.temp_allocator)
	sorted := slice.clone(unique, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: string) -> bool {
		return len(a) < len(b) if len(a) != len(b) else base.text_less(a, b)
	})
	kept: base.Js_Set(string)
	base.js_set_init(&kept, context.temp_allocator)
	next: for path in sorted {
		rest := path
		for ancestor in next_ancestor_path(&rest) do if base.js_set_has(&kept, ancestor) do continue next
		base.js_set_add(&kept, path)
	}
	out := make([dynamic]string, 0, len(unique), allocator)
	for path in unique do if base.js_set_has(&kept, path) do append(&out, path)
	return out[:]
}

@(private)
drop_targets_equal :: proc(left: Drop_Target, has_left: bool, right: Drop_Target, has_right: bool) -> bool {
	return has_left == has_right && (!has_left || left == right)
}

@(private)
is_self_or_descendant_drop :: proc(dragged_paths: []string, target: Drop_Target) -> bool {
	if target.kind != .Directory || target.directory_path == "" do return false
	for path in dragged_paths do if is_directory_path(path) && strings.has_prefix(target.directory_path, path) do return true
	return false
}

// ok = false when nothing would move. The strings are borrowed.
@(private)
build_drop_operations :: proc(dragged_paths: []string, target: Drop_Target, allocator := context.temp_allocator) -> (operations: []Batch_Operation, result: Drop_Result, ok: bool) {
	list := make([dynamic]Batch_Operation, 0, len(dragged_paths), allocator)
	for path in dragged_paths {
		// The store reads `to: "dir/"` as "move into that directory under the old name".
		to := target.directory_path
		if target.kind == .Root || to == "" do to = path[len(get_parent_path(path)):]
		if to == path do continue
		append(&list, Batch_Operation{type = .Move, from = path, to = to})
	}
	result = {{dragged_paths, target}, .Move if len(list) == 1 else .Batch}
	return list[:], result, len(list) > 0
}
