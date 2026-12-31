// Ported from vscode/src/vs/editor/contrib/folding/browser/foldingRanges.ts (MIT)
//
// The parents are kept in an array of their own instead of the upper bits of the lines.
package editor_contrib

import "core:fmt"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"

Fold_Source :: enum u8 {
	Provider     = 0,
	User_Defined = 1,
	Recovered    = 2,
}

Fold_Range :: struct {
	start_line_number: int,
	end_line_number:   int,
	type:              string, // "" = none; see folding_intern_type
	is_collapsed:      bool,
	source:            Fold_Source,
}

MAX_FOLDING_REGIONS :: 0xFFFF
MAX_FOLDING_LINE_NUMBER :: 0xFFFFFF

// Sorted by start line. Owned by who gets it: folding_regions_destroy.
Folding_Regions :: struct {
	start:            []i32,
	end:              []i32,
	parents:          []i32, // see folding_regions_get_parent_index
	parents_computed: bool,
	collapsed:        []bool,
	source:           []Fold_Source,
	types:            []string, // nil = none has a type
}

// A snapshot of one region.
Folding_Region :: struct {
	region_index:      int,
	parent_index:      int, // -1 = none
	start_line_number: int,
	end_line_number:   int,
	is_collapsed:      bool,
}

@(private = "file")
types: [dynamic]string

// There are few types, and they outlive the providers that name them.
folding_intern_type :: proc(type: string) -> string {
	switch type {
	case "": return ""
	case ec.FOLDING_RANGE_KIND_COMMENT.value: return ec.FOLDING_RANGE_KIND_COMMENT.value
	case ec.FOLDING_RANGE_KIND_IMPORTS.value: return ec.FOLDING_RANGE_KIND_IMPORTS.value
	case ec.FOLDING_RANGE_KIND_REGION.value: return ec.FOLDING_RANGE_KIND_REGION.value
	}
	for known in types do if known == type do return known
	types.allocator = editing_heap()
	append(&types, strings.clone(type, editing_heap()))
	return types[len(types) - 1]
}

folding_regions_create :: proc(count: int, has_types := false) -> ^Folding_Regions {
	assert(count <= MAX_FOLDING_REGIONS, "invalid startIndexes or endIndexes size")
	r := new(Folding_Regions, editing_heap())
	r.start = make([]i32, count, editing_heap())
	r.end = make([]i32, count, editing_heap())
	r.parents = make([]i32, count, editing_heap())
	r.collapsed = make([]bool, count, editing_heap())
	r.source = make([]Fold_Source, count, editing_heap())
	if has_types do r.types = make([]string, count, editing_heap())
	return r
}

folding_regions_destroy :: proc(r: ^Folding_Regions) {
	if r == nil do return
	delete(r.start, editing_heap())
	delete(r.end, editing_heap())
	delete(r.parents, editing_heap())
	delete(r.collapsed, editing_heap())
	delete(r.source, editing_heap())
	delete(r.types, editing_heap())
	free(r, editing_heap())
}

folding_regions_length :: proc(r: ^Folding_Regions) -> int {return len(r.start)}
folding_regions_get_start_line_number :: proc(r: ^Folding_Regions, index: int) -> int {return int(r.start[index])}
folding_regions_get_end_line_number :: proc(r: ^Folding_Regions, index: int) -> int {return int(r.end[index])}
folding_regions_get_type :: proc(r: ^Folding_Regions, index: int) -> string {return r.types[index] if r.types != nil else ""}
folding_regions_has_types :: proc(r: ^Folding_Regions) -> bool {return r.types != nil}
folding_regions_is_collapsed :: proc(r: ^Folding_Regions, index: int) -> bool {return r.collapsed[index]}
folding_regions_set_collapsed :: proc(r: ^Folding_Regions, index: int, new_state: bool) {r.collapsed[index] = new_state}
folding_regions_get_source :: proc(r: ^Folding_Regions, index: int) -> Fold_Source {return r.source[index]}
folding_regions_set_source :: proc(r: ^Folding_Regions, index: int, source: Fold_Source) {r.source[index] = source}

folding_regions_set_collapsed_all_of_type :: proc(r: ^Folding_Regions, type: string, new_state: bool) -> (has_changed: bool) {
	for t, i in r.types do if t == type {
		r.collapsed[i] = new_state
		has_changed = true
	}
	return
}

folding_regions_get_parent_index :: proc(r: ^Folding_Regions, index: int) -> int {
	if !r.parents_computed {
		r.parents_computed = true
		stack := make([dynamic]i32, context.temp_allocator)
		for start, i in r.start {
			for len(stack) > 0 {
				last := stack[len(stack) - 1]
				if r.start[last] <= start && r.end[last] >= r.end[i] do break
				pop(&stack)
			}
			r.parents[i] = stack[len(stack) - 1] if len(stack) > 0 else -1
			append(&stack, i32(i))
		}
	}
	return int(r.parents[index])
}

folding_regions_to_region :: proc(r: ^Folding_Regions, index: int) -> Folding_Region {
	return {index, folding_regions_get_parent_index(r, index), int(r.start[index]), int(r.end[index]), r.collapsed[index]}
}

folding_regions_contains :: proc(r: ^Folding_Regions, index, line: int) -> bool {return int(r.start[index]) <= line && int(r.end[index]) >= line}

// The innermost region with the line, or -1.
folding_regions_find_range :: proc(r: ^Folding_Regions, line: int) -> int {
	low, high := 0, len(r.start)
	for low < high {
		mid := (low + high) / 2
		if line < int(r.start[mid]) do high = mid
		else do low = mid + 1
	}
	index := low - 1
	for index >= 0 {
		if folding_regions_contains(r, index, line) do return index
		index = folding_regions_get_parent_index(r, index)
	}
	return -1
}

folding_regions_to_string :: proc(r: ^Folding_Regions, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	abbreviations := [Fold_Source]string{.Provider = " ", .User_Defined = "u", .Recovered = "r"}
	for i in 0 ..< len(r.start) {
		if i > 0 do strings.write_string(&b, ", ")
		fmt.sbprintf(&b, "[%s%s] %d/%d", abbreviations[r.source[i]], "+" if r.collapsed[i] else "-", r.start[i], r.end[i])
	}
	return strings.to_string(b)
}

folding_regions_to_fold_range :: proc(r: ^Folding_Regions, index: int) -> Fold_Range {
	return {int(r.start[index]), int(r.end[index]), folding_regions_get_type(r, index), r.collapsed[index], r.source[index]}
}

// In temporary memory.
folding_regions_to_fold_ranges :: proc(r: ^Folding_Regions) -> []Fold_Range {
	ranges := make([]Fold_Range, len(r.start), context.temp_allocator)
	for &range, i in ranges do range = folding_regions_to_fold_range(r, i)
	return ranges
}

// Ranges above the maximum are dropped (upstream throws).
folding_regions_from_fold_ranges :: proc(all_ranges: []Fold_Range) -> ^Folding_Regions {
	ranges := all_ranges[:min(len(all_ranges), MAX_FOLDING_REGIONS)]
	got_types := false
	for range in ranges do got_types ||= range.type != ""
	r := folding_regions_create(len(ranges), got_types)
	for range, i in ranges {
		r.start[i], r.end[i] = i32(range.start_line_number), i32(range.end_line_number)
		r.collapsed[i], r.source[i] = range.is_collapsed, range.source
		if got_types do r.types[i] = range.type
	}
	return r
}

// `SelectedLines`: the start lines of the selections. nil = none.
folding_selected_lines :: proc(selections: []ec.Selection, allocator := context.temp_allocator) -> []int {
	lines := make([]int, len(selections), allocator)
	for s, i in selections do lines[i] = s.start_line_number
	return lines
}

folding_selection_starts_inside :: proc(selected_lines: []int, start_line, end_line: int) -> bool {
	for line in selected_lines do if line >= start_line && line <= end_line do return true
	return false
}

// Two lists are merged, each sorted on start_line_number.
// The first list is assumed to always include all regions currently defined by range providers.
// The second list only contains the previously collapsed and all manual ranges.
// If the line position matches, the range of the new range is taken, and the range is no longer manual
// When an entry in one list overlaps an entry in the other, the second list's entry "wins" and
// overlapping entries in the first list are discarded.
// Invalid entries are discarded. An entry is invalid if:
//   the start and end line numbers aren't a valid range of line numbers,
//   it is out of sequence or has the same start line as a preceding entry,
//   it overlaps a preceding entry and is not fully contained by that entry.
// The result is in temporary memory.
folding_regions_sanitize_and_merge :: proc(a, b: []Fold_Range, max_line_number := max(int), selected_lines: []int = nil) -> []Fold_Range {
	index_a, index_b := 0, 0
	stacked := make([dynamic]Fold_Range, context.temp_allocator)
	top: Maybe(Fold_Range)
	previous_line := 0
	result := make([dynamic]Fold_Range, context.temp_allocator)

	for index_a < len(a) || index_b < len(b) {
		use: Fold_Range
		has_use := false
		if index_b < len(b) && (index_a >= len(a) || a[index_a].start_line_number >= b[index_b].start_line_number) {
			next_b := b[index_b]
			if index_a < len(a) && a[index_a].start_line_number == next_b.start_line_number {
				next_a := a[index_a]
				if next_b.source == .User_Defined {
					// a user defined range (possibly unfolded)
					use = next_b
				} else {
					// a previously folded range or a (possibly unfolded) recovered range
					use = next_a
					// stays collapsed if the range still has the same number of lines or the selection is not in the range or after it
					use.is_collapsed = next_b.is_collapsed && (next_a.end_line_number == next_b.end_line_number || !folding_selection_starts_inside(selected_lines, next_a.start_line_number + 1, next_a.end_line_number + 1))
					use.source = .Provider
				}
				index_a += 1 // not necessary, just for speed
			} else {
				use = next_b
				if next_b.is_collapsed && next_b.source == .Provider do use.source = .Recovered // a previously collapsed range
			}
			has_use = true
			index_b += 1
		} else {
			// a is next. The user folded B set takes precedence and we sometimes need to look
			// ahead in it to check for an upcoming conflict.
			next_a := a[index_a]
			has_use = true
			use = next_a
			for scan := index_b; scan < len(b) && b[scan].start_line_number <= next_a.end_line_number; scan += 1 {
				if b[scan].source == .User_Defined && b[scan].end_line_number > next_a.end_line_number {
					has_use = false // we found a user folded range, it wins
					break
				}
			}
			index_a += 1
		}
		if !has_use do continue
		for {
			t := top.? or_break
			if t.end_line_number >= use.start_line_number do break
			if len(stacked) > 0 do top = pop(&stacked)
			else do top = nil
		}
		t, has_top := top.?
		if use.end_line_number > use.start_line_number && use.start_line_number > previous_line && use.end_line_number <= max_line_number && (!has_top || t.end_line_number >= use.end_line_number) {
			append(&result, use)
			previous_line = use.start_line_number
			if has_top do append(&stacked, t)
			top = use
		}
	}
	return result[:]
}

// `containedBy`
folding_region_contained_by :: proc(r, range: Folding_Region) -> bool {
	return range.start_line_number <= r.start_line_number && range.end_line_number >= r.end_line_number
}

folding_region_contains_line :: proc(r: Folding_Region, line_number: int) -> bool {return r.start_line_number <= line_number && line_number <= r.end_line_number}

folding_region_hides_line :: proc(r: Folding_Region, line_number: int) -> bool {return r.start_line_number < line_number && line_number <= r.end_line_number}

// ---------------------------------------------------------------------------------------------------------------------

// `FoldingLimitReporter`
Folding_Limit_Reporter :: struct {
	data:      rawptr,
	get_limit: proc(data: rawptr) -> int,
	update:    proc(data: rawptr, computed: int, limited: Maybe(int)), // may be nil
}

folding_limit_reporter_get :: proc(r: Folding_Limit_Reporter) -> int {return clamp(r.get_limit(r.data), 0, MAX_FOLDING_REGIONS)}

folding_limit_reporter_update :: proc(r: Folding_Limit_Reporter, computed: int, limited: Maybe(int)) {
	if r.update != nil do r.update(r.data, computed, limited)
}

// Tells how many ranges there were, and whether that was too many.
Ranges_Limit_Reporter :: struct {
	limit:         int,
	on_did_change: base.Emitter(struct{}),
	computed:      int,
	limited:       Maybe(int),
}

// `r` must not move while it is in use. Its limit is a field: keep it up to date.
ranges_limit_reporter :: proc(r: ^Ranges_Limit_Reporter) -> Folding_Limit_Reporter {
	return {
		data = r,
		get_limit = proc(data: rawptr) -> int {return (cast(^Ranges_Limit_Reporter)data).limit},
		update = proc(data: rawptr, computed: int, limited: Maybe(int)) {
			r := cast(^Ranges_Limit_Reporter)data
			if r.computed == computed && r.limited == limited do return
			r.computed, r.limited = computed, limited
			base.fire(&r.on_did_change, struct{}{})
		},
	}
}
