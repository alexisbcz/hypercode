// Written for Hypercode; behaviour follows vscode/extensions/git/src/staging.ts (MIT)
// Makes a patch with a part of the changes of another one, byte for byte: neither the encoding nor the line endings of a file
// matter. The result is for `git apply`.
package wb_scm

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"

// A changed line of a file: its number (from 1) before the change for a deletion, and after it for an addition.
@(private)
Line_Choice :: struct {
	data:   rawptr,
	wanted: proc(data: rawptr, hunk: int, is_addition: bool, line: int) -> bool,
}

@(private)
parse_hunk_header :: proc(line: string) -> (old_start, old_count, new_start, new_count: int, ok: bool) {
	if !strings.has_prefix(line, "@@ -") do return
	rest := line[4:]
	pair :: proc(rest: ^string, end: u8) -> (start, count: int, ok: bool) {
		text := next_field(rest, end) or_return
		first, comma, second := strings.partition(text, ",")
		start = strconv.parse_int(first, 10) or_return
		count = 1
		if comma != "" do count = strconv.parse_int(second, 10) or_return
		return start, count, true
	}
	old_start, old_count = pair(&rest, ' ') or_return
	if !strings.has_prefix(rest, "+") do return
	rest = rest[1:]
	new_start, new_count = pair(&rest, ' ') or_return
	return old_start, old_count, new_start, new_count, true
}

// `reverse`: the patch will be applied with --reverse, so the file that it meets is the new one. Then the lines that are left out
// have to stay as they are there: additions become context and deletions go away. Forwards it is the other way round.
@(private)
select_patch :: proc(patch: []u8, choice: Line_Choice, reverse: bool, allocator: runtime.Allocator) -> (result: []u8, any_change: bool) {
	b := strings.builder_make(allocator)
	rest := string(patch)

	// The header
	header_end := 0
	for header_end < len(rest) && !strings.has_prefix(rest[header_end:], "@@ ") {
		line := strings.index_byte(rest[header_end:], '\n')
		if line < 0 do return nil, false
		header_end += line + 1
	}
	header := rest[:header_end]
	rest = rest[header_end:]

	body := strings.builder_make(allocator)
	hunk_text := strings.builder_make(allocator)
	shift := 0 // how far the lines of the other side have moved because of the chosen changes
	left_out := false
	for hunk := 0; len(rest) > 0; hunk += 1 {
		line := next_field(&rest, '\n') or_break
		old_start, old_count, new_start, new_count, ok := parse_hunk_header(line)
		if !ok do break
		strings.builder_reset(&hunk_text)
		old_line, new_line := old_start, new_start
		old_size, new_size := 0, 0
		changed := false
		was_kept := false // for "\ No newline at end of file"
		is_closed, last_line := false, 0
		old_left, new_left := old_count, new_count
		for len(rest) > 0 && (old_left > 0 || new_left > 0 || rest[0] == '\\') {
			end := strings.index_byte(rest, '\n')
			content := rest if end < 0 else rest[:end + 1]
			rest = rest[len(content):]
			written := len(hunk_text.buf)
			switch content[0] {
			case ' ', '\n':
				strings.write_string(&hunk_text, content)
				old_line, new_line = old_line + 1, new_line + 1
				old_left, new_left = old_left - 1, new_left - 1
				old_size, new_size = old_size + 1, new_size + 1
				was_kept = true
			case '-':
				was_kept = true
				if choice.wanted(choice.data, hunk, false, old_line) {
					strings.write_string(&hunk_text, content)
					old_size += 1
					changed = true
				} else {
					left_out = true
					if reverse {
						was_kept = false
					} else {
						strings.write_byte(&hunk_text, ' ')
						strings.write_string(&hunk_text, content[1:])
						old_size, new_size = old_size + 1, new_size + 1
					}
				}
				old_line += 1
				old_left -= 1
			case '+':
				was_kept = true
				if choice.wanted(choice.data, hunk, true, new_line) {
					strings.write_string(&hunk_text, content)
					new_size += 1
					changed = true
				} else {
					left_out = true
					if reverse {
						strings.write_byte(&hunk_text, ' ')
						strings.write_string(&hunk_text, content[1:])
						old_size, new_size = old_size + 1, new_size + 1
					} else {
						was_kept = false
					}
				}
				new_line += 1
				new_left -= 1
			case '\\':
				if !was_kept do continue
				if hunk_text.buf[last_line] == ' ' do is_closed = true
			case:
				return nil, false
			}
			if content[0] == '\\' {
				strings.write_string(&hunk_text, content)
			} else if len(hunk_text.buf) > written {
				// Nothing can follow a line that stays without its line break
				if is_closed do return nil, false
				last_line = written
			}
		}
		if !changed do continue
		any_change = true
		// The side that the patch meets keeps its numbers. An empty side names the line before.
		a, z: int
		if reverse {
			z = new_start
			a = z - shift
			if new_size == 0 && new_count > 0 do z -= 1
			else if new_size > 0 && new_count == 0 do z += 1
			if old_size == 0 && a > 0 && new_size > 0 do a -= 1
			else if old_size > 0 && new_size == 0 do a += 1
		} else {
			a = old_start
			z = a + shift
			if new_size == 0 && z > 0 && old_size > 0 do z -= 1
			else if new_size > 0 && old_size == 0 do z += 1
		}
		shift += new_size - old_size
		fmt.sbprintf(&body, "@@ -%d,%d +%d,%d @@\n", a, old_size, z, new_size)
		strings.write_string(&body, strings.to_string(hunk_text))
	}
	if !any_change do return nil, false

	write_header(&b, header, left_out, reverse)
	strings.write_string(&b, strings.to_string(body))
	return transmute([]u8)strings.to_string(b), true
}

// With only some lines, a new file is not new any more on the way back, and a deleted file stays.
@(private = "file")
write_header :: proc(b: ^strings.Builder, header: string, left_out, reverse: bool) {
	old_name, new_name := "", ""
	is_new, is_deleted := false, false
	rest := header
	for line in next_field(&rest, '\n') {
		switch {
		case strings.has_prefix(line, "new file mode "): is_new = true
		case strings.has_prefix(line, "deleted file mode "): is_deleted = true
		case strings.has_prefix(line, "--- "): old_name = line[4:]
		case strings.has_prefix(line, "+++ "): new_name = line[4:]
		}
	}
	becomes_change := left_out && (is_new && reverse || is_deleted && !reverse)
	// A rename belongs to the index as a whole: only the contents are applied, to the file that is there
	present := old_name if is_deleted || !reverse && !is_new else new_name
	if len(present) > 2 && !strings.has_prefix(present, "/dev/null") {
		// "a/name" or "b/name", in quotes when it has unusual characters
		quoted := present[0] == '"'
		at := 1 if quoted else 0
		tail := present[at + 1:]
		q := "\"" if quoted else ""
		old_name = fmt.tprintf("%sa%s", q, tail)
		new_name = fmt.tprintf("%sb%s", q, tail)
	}
	rest = header
	for line in next_field(&rest, '\n') {
		switch {
		case strings.has_prefix(line, "diff --git "):
			fmt.sbprintf(b, "diff --git %s %s\n", strings.trim_suffix(old_name, "\t"), strings.trim_suffix(new_name, "\t"))
		case strings.has_prefix(line, "new file mode "), strings.has_prefix(line, "deleted file mode "):
			if !becomes_change do fmt.sbprintf(b, "%s\n", line)
		}
	}
	fmt.sbprintf(b, "--- %s\n", "/dev/null" if is_new && !becomes_change else old_name)
	fmt.sbprintf(b, "+++ %s\n", "/dev/null" if is_deleted && !becomes_change else new_name)
}
