// Ported from kpdecker/jsdiff/src/patch/apply.ts, line-endings.ts and util/distance-iterator.ts (BSD-3-Clause)
package patches

Apply_Patch_Options :: struct {
	// Largest edit distance, in lines, between the context of a hunk and the file.
	fuzz_factor:               int,
	// By default, a patch whose line endings consistently differ from the file's still applies.
	keep_patch_line_endings:   bool,
	// Replaces line equality. The line number is 1-based, the operation '-' or ' '.
	compare_line:              proc(data: rawptr, line_number: int, line: string16, operation: u16, patch_content: string16) -> bool,
	compare_line_data:         rawptr,
}

@(private = "file")
Apply_State :: struct {
	options:       Apply_Patch_Options,
	lines:         []string16, // of the source
	eol:           Eol_Change,
	hunk:          []string16,
	patched:       [dynamic]string16,
	// states that failed before -> the largest max_errors they failed with
	failed:        map[Apply_Key]int,
}

@(private = "file")
Apply_Key :: struct {
	to_pos, hunk_line:    int,
	last_context_matched: bool,
}

@(private = "file")
Eol_Change :: enum {
	None,
	Add_Cr,
	Remove_Cr,
}

// Applies a patch to a text. Hunks are applied first to last. Each one is tried at the line of its header (moved
// like the hunk before it), then at growing distances, then again with more mismatches up to fuzz_factor. Removed
// lines, and the context lines next to an insertion, must always match. `ok` is false when a hunk fits nowhere.
// The caller owns the result.
apply_patch :: proc(
	source: string16,
	patch: Structured_Patch,
	options := Apply_Patch_Options{},
	allocator := context.allocator,
) -> (
	result: string16,
	ok: bool,
) {
	assert(options.fuzz_factor >= 0, "fuzz_factor must be a non-negative integer")
	hunks := patch.hunks
	if len(hunks) == 0 do return clone16(source, allocator), true

	st := Apply_State{options = options}
	defer {
		delete(st.patched)
		delete(st.failed)
	}
	if !options.keep_patch_line_endings {
		if source_eol := consistent_eol(source); source_eol == .Win && is_unix(patch) do st.eol = .Add_Cr
		else if source_eol == .Unix && is_win(patch) do st.eol = .Remove_Cr
	}

	all_lines := split_lines(source)
	defer delete(all_lines)
	st.lines = all_lines

	// "No newline at end of file" markers of the last hunk
	old_no_newline, new_no_newline := false, false
	prev: u16
	for line in hunks[len(hunks) - 1].lines {
		first := line[0] if len(line) > 0 else 0
		if first == '\\' {
			if prev != '-' do new_no_newline = true
			if prev != '+' do old_no_newline = true
		}
		prev = first
	}
	source_has_newline := len(st.lines[len(st.lines) - 1]) == 0
	if options.fuzz_factor == 0 {
		// the patch says the source has no newline at its end, but it has one
		if old_no_newline && source_has_newline do return
		// the patch removes the newline at the end, but the source has none
		if !old_no_newline && new_no_newline && !source_has_newline do return
	}
	if source_has_newline do st.lines = st.lines[:len(st.lines) - 1]
	add_newline := (old_no_newline && !new_no_newline) || (source_has_newline && old_no_newline == new_no_newline)

	out: [dynamic]string16
	defer delete(out)
	scratch: [dynamic][]u16 // converted hunk lines that `out` points to
	defer {
		for s in scratch do delete(s)
		delete(scratch)
	}

	min_line, prev_offset := 0, 0
	for hunk in hunks {
		clear(&st.failed)
		st.hunk = convert_lines(hunk.lines, st.eol, &scratch)
		defer if st.eol != .None do delete(st.hunk)
		max_line := len(st.lines) - hunk.old_lines + options.fuzz_factor
		// start where the header says, moved like the previous hunk, but not past the end of the file
		start := min(hunk.old_start + prev_offset - 1, len(st.lines) - hunk.old_lines)
		to_pos, next_line := 0, 0
		found := false
		search: for max_errors in 0 ..= options.fuzz_factor {
			it := distance_iterator(start, min_line, max_line)
			for pos in distance_iterator_next(&it) {
				if next_line, found = apply_hunk(&st, pos, max_errors, 0, true, 0); found {
					to_pos = pos
					break search
				}
			}
		}
		if !found do return
		if to_pos > min_line do append(&out, ..st.lines[min_line:to_pos])
		append(&out, ..st.patched[:])
		min_line = next_line
		prev_offset = to_pos + 1 - hunk.old_start
	}
	if min_line < len(st.lines) do append(&out, ..st.lines[min_line:])
	if add_newline do append(&out, "")

	// join with "\n"
	size := max(len(out) - 1, 0)
	for line in out do size += len(line)
	buf := make([]u16, size, allocator)
	at := 0
	for line, i in out {
		if i > 0 {
			buf[at] = '\n'
			at += 1
		}
		at += copy(buf[at:], line)
	}
	return string16(buf), true
}

// Tries to fit the hunk with its line `hunk_line` at source line `to_pos`. On success st.patched holds the new
// lines and `next` is the first source line after them. Failures are remembered, so no state is explored twice.
@(private = "file")
apply_hunk :: proc(st: ^Apply_State, to_pos, max_errors, hunk_line: int, last_context_matched: bool, patched_len: int) -> (next: int, ok: bool) {
	key := Apply_Key{to_pos, hunk_line, last_context_matched}
	if failed, seen := st.failed[key]; seen && failed >= max_errors do return
	next, ok = apply_hunk_uncached(st, to_pos, max_errors, hunk_line, last_context_matched, patched_len)
	if !ok do st.failed[key] = max_errors
	return
}

@(private = "file")
apply_hunk_uncached :: proc(st: ^Apply_State, to_pos_, max_errors, hunk_line: int, last_matched: bool, patched_len: int) -> (next: int, ok: bool) {
	to_pos, count := to_pos_, patched_len
	last_context_matched := last_matched
	trailing_context := 0
	next_context_must_match := false

	put :: proc(st: ^Apply_State, at: int, line: string16) {
		if at >= len(st.patched) do resize(&st.patched, at + 1)
		st.patched[at] = line
	}
	matches :: proc(st: ^Apply_State, to_pos: int, line: string16, operation: u16, content: string16) -> bool {
		if st.options.compare_line == nil do return line == content
		return st.options.compare_line(st.options.compare_line_data, to_pos + 1, line, operation, content)
	}

	for i in hunk_line ..< len(st.hunk) {
		line := st.hunk[i]
		// a blank context line whose leading space was stripped is "" or, with Windows line endings, "\r"
		operation: u16 = ' '
		content := line
		if line != "" && line != "\r" do operation, content = line[0], line[1:]
		in_file := to_pos >= 0 && to_pos < len(st.lines)
		source_line := st.lines[to_pos] if in_file else ""

		switch operation {
		case '-':
			if in_file && matches(st, to_pos, source_line, operation, content) {
				to_pos += 1
				trailing_context = 0
			} else {
				if max_errors == 0 || !in_file do return
				put(st, count, source_line)
				return apply_hunk(st, to_pos + 1, max_errors - 1, i, false, count + 1)
			}
		case '+':
			if !last_context_matched do return
			put(st, count, content)
			count += 1
			trailing_context = 0
			next_context_must_match = true
		case ' ':
			trailing_context += 1
			if in_file && matches(st, to_pos, source_line, operation, content) {
				// without fuzz, a line marked as the unterminated last one must be the last one
				if st.options.fuzz_factor == 0 && i + 1 < len(st.hunk) && len(st.hunk[i + 1]) > 0 && st.hunk[i + 1][0] == '\\' && to_pos != len(st.lines) - 1 {
					return
				}
				put(st, count, source_line)
				count += 1
				last_context_matched = true
				next_context_must_match = false
				to_pos += 1
			} else {
				if next_context_must_match || max_errors == 0 do return
				if in_file {
					put(st, count, source_line)
					// the file has another line here than the context, or an additional one
					if next, ok = apply_hunk(st, to_pos + 1, max_errors - 1, i + 1, false, count + 1); ok do return
					// the first attempt may have written over this place
					put(st, count, source_line)
					if next, ok = apply_hunk(st, to_pos + 1, max_errors - 1, i, false, count + 1); ok do return
				}
				// the file misses this context line
				return apply_hunk(st, to_pos, max_errors - 1, i + 1, false, count)
			}
		}
	}
	// give unmodified context lines at the end back, so that the next hunk can start in them
	resize(&st.patched, count - trailing_context)
	return to_pos - trailing_context, true
}

// ---- positions by distance from a start: for [0, 4] from 2 it gives 2, 3, 1, 4, 0 ----

@(private = "file")
Distance_Iterator :: struct {
	start, min_line, max_line, distance: int,
	backward, done:                      bool,
}

@(private = "file")
distance_iterator :: proc(start, min_line, max_line: int) -> Distance_Iterator {
	if min_line > max_line do return {done = true}
	return {start = clamp(start, min_line, max_line), min_line = min_line, max_line = max_line}
}

@(private = "file")
distance_iterator_next :: proc(it: ^Distance_Iterator) -> (line: int, ok: bool) {
	if it.done do return
	if it.distance == 0 {
		it.distance = 1
		return it.start, true
	}
	for it.start - it.distance >= it.min_line || it.start + it.distance <= it.max_line {
		d := it.distance
		if !it.backward {
			it.backward = true
			if it.start + d <= it.max_line do return it.start + d, true
		}
		it.backward = false
		it.distance += 1
		if it.start - d >= it.min_line do return it.start - d, true
	}
	it.done = true
	return
}

// ---- line endings ----

@(private = "file")
Eol :: enum {
	Mixed, // or no line ending at all
	Unix,
	Win,
}

@(private = "file")
consistent_eol :: proc(s: string16) -> Eol {
	unix, win := false, false
	for i in 0 ..< len(s) {
		if s[i] != '\n' do continue
		if i > 0 && s[i - 1] == '\r' do win = true
		else do unix = true
	}
	return .Mixed if unix == win else .Win if win else .Unix
}

@(private = "file")
is_marker :: proc(lines: []string16, i: int) -> bool {
	return i < len(lines) && len(lines[i]) > 0 && lines[i][0] == '\\'
}

@(private = "file")
ends_with_cr :: proc(line: string16) -> bool {
	return len(line) > 0 && line[len(line) - 1] == '\r'
}

// The patch consistently uses Unix line endings, or has none. A "\r" before a no-newline marker is content.
@(private = "file")
is_unix :: proc(patch: Structured_Patch) -> bool {
	for hunk in patch.hunks do for line, i in hunk.lines {
		if !is_marker(hunk.lines, i) && ends_with_cr(line) && !is_marker(hunk.lines, i + 1) do return false
	}
	return true
}

// The patch uses Windows line endings and no others.
@(private = "file")
is_win :: proc(patch: Structured_Patch) -> bool {
	some := false
	for hunk in patch.hunks do for line, i in hunk.lines {
		last := is_marker(hunk.lines, i + 1)
		if ends_with_cr(line) && !last do some = true
		if !is_marker(hunk.lines, i) && !ends_with_cr(line) && !last do return false
	}
	return some
}

// Returns `lines` itself without a change, else a new slice; new line texts go to `scratch`.
@(private = "file")
convert_lines :: proc(lines: []string16, eol: Eol_Change, scratch: ^[dynamic][]u16) -> []string16 {
	if eol == .None do return lines
	out := make([]string16, len(lines))
	for line, i in lines {
		out[i] = line
		if is_marker(lines, i + 1) do continue
		switch eol {
		case .None:
		case .Add_Cr:
			if is_marker(lines, i) || ends_with_cr(line) do continue
			buf := make([]u16, len(line) + 1)
			copy(buf, line)
			buf[len(line)] = '\r'
			append(scratch, buf)
			out[i] = string16(buf)
		case .Remove_Cr:
			if ends_with_cr(line) do out[i] = line[:len(line) - 1]
		}
	}
	return out
}

// Split at "\n"; always at least one item.
@(private = "file")
split_lines :: proc(s: string16) -> []string16 {
	lines: [dynamic]string16
	from := 0
	for i in 0 ..< len(s) do if s[i] == '\n' {
		append(&lines, s[from:i])
		from = i + 1
	}
	append(&lines, s[from:])
	return lines[:]
}
