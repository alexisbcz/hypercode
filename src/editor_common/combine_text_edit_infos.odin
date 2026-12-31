// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/combineTextEditInfos.ts (MIT)
package editor_common

// The edits that have the effect of `first` followed by `second`. Owned by the caller.
combine_text_edit_infos :: proc(first, second: []Text_Edit_Info, allocator := context.allocator) -> []Text_Edit_Info {
	result := make([dynamic]Text_Edit_Info, allocator)
	if len(first) == 0 || len(second) == 0 {
		append(&result, ..first)
		append(&result, ..second)
		return result[:]
	}
	// s0: State before any edits
	// s1: State between first and second edit
	// s2: State after second edit
	c: Combiner
	c.s0_to_s1 = to_length_mapping(first)
	defer delete(c.s0_to_s1)
	s1_to_s2 := to_length_mapping(second)
	defer delete(s1_to_s2)
	parts: [dynamic]Length_Mapping
	defer delete(parts)

	push_edit :: proc(result: ^[dynamic]Text_Edit_Info, edit: Text_Edit_Info) {
		if n := len(result); n > 0 && result[n - 1].end_offset == edit.start_offset {
			last := &result[n - 1]
			last.end_offset = edit.end_offset
			last.new_length = length_add(last.new_length, edit.new_length)
		} else {
			append(result, edit)
		}
	}

	s0_offset := LENGTH_ZERO
	for m in s1_to_s2 {
		clear(&parts)
		take(&c, m.length_before, &parts)
		if m.modified {
			end := LENGTH_ZERO
			for p in parts do end = length_add(end, p.length_before)
			end = length_add(s0_offset, end)
			push_edit(&result, {s0_offset, end, m.length_after})
			s0_offset = end
		} else {
			push_parts(&result, parts[:], &s0_offset)
		}
	}
	// Copy everything else from old to new
	push_parts(&result, c.s0_to_s1[c.next:], &s0_offset)
	return result[:]

	push_parts :: proc(result: ^[dynamic]Text_Edit_Info, parts: []Length_Mapping, s0_offset: ^Length) {
		for p in parts {
			start := s0_offset^
			s0_offset^ = length_add(start, p.length_before)
			if p.modified do push_edit(result, {start, s0_offset^, p.length_after})
		}
	}
}

@(private = "file")
Length_Mapping :: struct {
	modified:      bool, // if false, both lengths are equal
	length_before: Length,
	length_after:  Length,
}

@(private = "file")
Combiner :: struct {
	s0_to_s1: [dynamic]Length_Mapping,
	next:     int, // everything before it is used up
}

// Appends the mappings from s0 that make up the next s1_length of s1.
@(private = "file")
take :: proc(c: ^Combiner, raw_length: Length, result: ^[dynamic]Length_Mapping) {
	s1_length := raw_length
	for c.next < len(c.s0_to_s1) && s1_length != 0 {
		item := &c.s0_to_s1[c.next]
		remaining := length_diff_non_negative(s1_length, item.length_after)
		if remaining == 0 {
			// The whole item fits.
			append(result, item^)
			s1_length = length_diff_non_negative(item.length_after, s1_length)
			c.next += 1
		} else {
			append(result, Length_Mapping{item.modified, item.length_before if item.modified else s1_length, s1_length})
			item.length_before = 0 if item.modified else remaining
			item.length_after = remaining
			s1_length = 0
		}
	}
	if s1_length != 0 do append(result, Length_Mapping{false, s1_length, s1_length})
}

@(private = "file")
to_length_mapping :: proc(edits: []Text_Edit_Info) -> [dynamic]Length_Mapping {
	result := make([dynamic]Length_Mapping, 0, 2 * len(edits))
	last_offset := LENGTH_ZERO
	for edit in edits {
		if space := length_diff_non_negative(last_offset, edit.start_offset); space != 0 do append(&result, Length_Mapping{false, space, space})
		append(&result, Length_Mapping{true, length_diff_non_negative(edit.start_offset, edit.end_offset), edit.new_length})
		last_offset = edit.end_offset
	}
	return result
}
