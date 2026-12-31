// Ported from kpdecker/jsdiff/src/diff/array.ts (BSD-3-Clause), on the Myers engine of myers.odin
package patches

Array_Change :: struct($T: typeid) {
	value:   []T, // part of the new array, or of the old one if removed
	count:   int,
	added:   bool,
	removed: bool,
}

// Diffs two lists, comparing items with ==. The caller owns the result; its values are parts of the inputs.
// A float NaN equals nothing, as in JavaScript.
diff_arrays :: proc(old_items, new_items: []$T, allocator := context.allocator) -> (changes: []Array_Change(T), err: Error) {
	ids: map[T]u32
	defer delete(ids)
	old_ids := make([]u32, len(old_items))
	new_ids := make([]u32, len(new_items))
	defer delete(old_ids)
	defer delete(new_ids)
	next: u32
	intern :: proc(ids: ^map[T]u32, next: ^u32, item: T) -> u32 {
		if item == item {
			if id, ok := ids[item]; ok do return id
			ids[item] = next^
		}
		next^ += 1
		return next^ - 1
	}
	for item, i in old_items do old_ids[i] = intern(&ids, &next, item)
	for item, i in new_items do new_ids[i] = intern(&ids, &next, item)

	runs := diff_ids(old_ids, new_ids) or_return
	defer delete(runs)
	changes = make([]Array_Change(T), len(runs), allocator)
	for run, i in runs {
		value := old_items[run.old_start:run.old_start + run.count] if run.removed else new_items[run.new_start:run.new_start + run.count]
		changes[i] = {value, run.count, run.added, run.removed}
	}
	return
}

// A run of a diff between two id lists.
Id_Run :: struct {
	old_start, new_start: int, // where the run starts on both sides
	count:                int,
	added, removed:       bool,
}

// Diffs two lists of ids that the caller made (equal items have equal ids). The caller owns the result.
diff_ids :: proc(old_ids, new_ids: []u32, allocator := context.allocator) -> (runs: []Id_Run, err: Error) {
	ws := workspace_get()
	defer workspace_release(ws)
	last, _ := myers(ws, old_ids, new_ids) or_return
	build_comps(ws, last) or_return
	comps := ws.comps[ws.comps_from:]
	runs = make([]Id_Run, len(comps), allocator)
	old_at, new_at := 0, 0
	for comp, i in comps {
		run := Id_Run{old_at, new_at, comp_count(comp), comp_added(comp), comp_removed(comp)}
		if !run.added do old_at += run.count
		if !run.removed do new_at += run.count
		runs[i] = run
	}
	return
}
