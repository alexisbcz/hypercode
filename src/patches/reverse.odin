// Ported from kpdecker/jsdiff/src/patch/reverse.ts (BSD-3-Clause)
package patches

// A new patch that undoes `patch`, for example to unstage or revert hunks. Free it with structured_patch_destroy.
// Without the Git fields of jsdiff: structured_patch never creates them.
reverse_patch :: proc(patch: Structured_Patch, allocator := context.allocator) -> Structured_Patch {
	r := Structured_Patch {
		old_file_name = clone_name(patch.new_file_name, allocator),
		new_file_name = clone_name(patch.old_file_name, allocator),
		old_header    = clone_string(patch.new_header, allocator),
		new_header    = clone_string(patch.old_header, allocator),
		hunks         = make([]Hunk, len(patch.hunks), allocator),
	}
	for hunk, i in patch.hunks {
		lines := make([]string16, len(hunk.lines), allocator)
		for line, j in hunk.lines {
			lines[j] = clone16(line, allocator)
			if len(line) == 0 do continue
			units := transmute([]u16)lines[j]
			switch units[0] {
			case '-':
				units[0] = '+'
			case '+':
				units[0] = '-'
			}
		}
		r.hunks[i] = {hunk.new_start, hunk.new_lines, hunk.old_start, hunk.old_lines, lines}
	}
	return r
}
