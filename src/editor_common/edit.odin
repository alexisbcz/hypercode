// Ported from vscode/src/vs/editor/common/core/edits/edit.ts (MIT)
//
// What String_Edit and Length_Edit have in common. T is their replacement type: it has a field `replace_range`, and members in
// the procedure groups below. Results are in the temporary allocator.
package editor_common

@(private)
replacement_new_length :: proc {
	string_replacement_new_length,
	length_replacement_new_length,
}
@(private)
replacement_join_touching :: proc {
	string_replacement_join_touching,
	length_replacement_join_touching,
}
@(private)
replacement_slice :: proc {
	string_replacement_slice,
	length_replacement_slice,
}

@(private)
replacements_check :: proc(replacements: []$T) {
	last_end := -1
	for r in replacements {
		assert(r.replace_range.start >= last_end, "Edits must be disjoint and sorted")
		last_end = r.replace_range.end_exclusive
	}
}

@(private)
replacements_length_delta :: proc(replacements: []$T) -> (delta: int) {
	for r in replacements do delta += replacement_new_length(r) - offset_range_length(r.replace_range)
	return
}

@(private)
replacements_new_ranges :: proc(replacements: []$T, allocator := context.allocator) -> []Offset_Range {
	result := make([]Offset_Range, len(replacements), allocator)
	offset := 0
	for r, i in replacements {
		result[i] = offset_range_of_start_and_length(r.replace_range.start + offset, replacement_new_length(r))
		offset += replacement_new_length(r) - offset_range_length(r.replace_range)
	}
	return result
}

// Joins touching replacements and drops empty ones.
@(private)
replacements_normalize :: proc(replacements: []$T) -> []T {
	result := make([dynamic]T, 0, len(replacements), context.temp_allocator)
	for r in replacements {
		if replacement_new_length(r) == 0 && offset_range_is_empty(r.replace_range) do continue
		if len(result) > 0 && result[len(result) - 1].replace_range.end_exclusive == r.replace_range.start {
			result[len(result) - 1] = replacement_join_touching(result[len(result) - 1], r)
		} else {
			append(&result, r)
		}
	}
	return result[:]
}

// One edit that does the first and then the second one, normalized.
@(private)
replacements_compose :: proc(first, second: []$T) -> []T {
	queue := replacements_normalize(first)
	edits2 := replacements_normalize(second)
	if len(queue) == 0 do return edits2
	if len(edits2) == 0 do return queue

	result := make([dynamic]T, 0, len(queue) + len(edits2), context.temp_allocator)
	next := 0 // in queue
	edit1_to_edit2 := 0
	for r2 in edits2 {
		// Edits of the first edit that end before r2.
		for next < len(queue) {
			r1 := queue[next]
			if r1.replace_range.start + edit1_to_edit2 + replacement_new_length(r1) >= r2.replace_range.start do break
			next += 1
			append(&result, r1)
			edit1_to_edit2 += replacement_new_length(r1) - offset_range_length(r1.replace_range)
		}

		first_edit1_to_edit2 := edit1_to_edit2
		first_index := next // queue[first_index:next] intersect or touch r2
		for next < len(queue) {
			r1 := queue[next]
			if r1.replace_range.start + edit1_to_edit2 > r2.replace_range.end_exclusive do break
			next += 1
			edit1_to_edit2 += replacement_new_length(r1) - offset_range_length(r1.replace_range)
		}
		if first_index == next {
			append(&result, replacement_slice(r2, offset_range_delta(r2.replace_range, -edit1_to_edit2), Offset_Range{0, replacement_new_length(r2)}))
			continue
		}

		first_hit, last_hit := queue[first_index], queue[next - 1]
		new_start := min(first_hit.replace_range.start, r2.replace_range.start - first_edit1_to_edit2)
		prefix_length := r2.replace_range.start - (first_hit.replace_range.start + first_edit1_to_edit2)
		if prefix_length > 0 {
			append(&result, replacement_slice(first_hit, offset_range_empty_at(new_start), Offset_Range{0, prefix_length}))
		}
		suffix_length := last_hit.replace_range.end_exclusive + edit1_to_edit2 - r2.replace_range.end_exclusive
		if suffix_length > 0 {
			length := replacement_new_length(last_hit)
			rest := replacement_slice(last_hit, offset_range_empty_at(last_hit.replace_range.end_exclusive), Offset_Range{length - suffix_length, length})
			next -= 1
			queue[next] = rest
			edit1_to_edit2 -= suffix_length
		}
		new_range := offset_range_create(new_start, r2.replace_range.end_exclusive - edit1_to_edit2)
		append(&result, replacement_slice(r2, new_range, Offset_Range{0, replacement_new_length(r2)}))
	}
	append(&result, ..queue[next:])
	return replacements_normalize(result[:])
}
