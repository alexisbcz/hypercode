// Ported from pierre/packages/diffs/src/utils/trimPatchContext.ts (Apache-2.0)
// Cuts the context around the changes of a patch down to `context_size` lines, with correct line numbers. A hunk whose
// changes are far apart becomes several.
package diffs

import "core:fmt"
import "hc:base"

@(private = "file")
Current_Hunk :: struct {
	addition_start: int,
	deletion_start: int,
	addition_count: int,
	deletion_count: int,
	hunk_lines:     [dynamic]string16,
	context_lines:  [dynamic]string16,
}

@(private = "file")
Flush_Mode :: enum u8 {
	Before_Change,
	Leading,
	Trailing,
}

// `@@ -1,5 +1,7 @@` and `suffix`. A count of 1 is left out.
@(private)
format_hunk_specs :: proc(deletion_start, deletion_count, addition_start, addition_count: int, suffix: string, allocator := context.allocator) -> string {
	range :: proc(start, count: int) -> string {
		return fmt.tprint(start) if count == 1 else fmt.tprintf("%d,%d", start, count)
	}
	return fmt.aprintf("@@ -%s +%s @@%s", range(deletion_start, deletion_count), range(addition_start, addition_count), suffix, allocator = allocator)
}

trim_patch_context :: proc(patch: string16, context_size := 10, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, 0, len(patch), allocator)
	is_first := true
	write :: proc(out: ^[dynamic]u16, is_first: ^bool, line: string16) {
		if !is_first^ do append(out, '\n')
		is_first^ = false
		append(out, ..base.text_units(line))
	}
	write_hunk :: proc(h: ^Current_Hunk, out: ^[dynamic]u16, is_first: ^bool) {
		specs := format_hunk_specs(h.deletion_start, h.deletion_count, h.addition_start, h.addition_count, "", context.temp_allocator)
		write(out, is_first, base.string_to_utf16(specs, context.temp_allocator))
		for line in h.hunk_lines do write(out, is_first, line)
	}

	hunk: Current_Hunk
	in_hunk := false
	defer delete(hunk.hunk_lines)
	defer delete(hunk.context_lines)
	begin :: proc(h: ^Current_Hunk, addition_start, deletion_start: int) {
		h.addition_start, h.deletion_start = addition_start, deletion_start
		h.addition_count, h.deletion_count = 0, 0
		clear(&h.hunk_lines)
	}

	for start := 0; start <= len(patch); {
		end := base.text_index_of(patch, string16("\n"), start)
		if end < 0 do end = len(patch)
		line := patch[start:end]
		start = end + 1

		if deletion_start, addition_start, ok := match_hunk_header(line); ok {
			if in_hunk && len(hunk.hunk_lines) > 0 {
				flush_context_lines(&hunk, context_size, .Trailing)
				write_hunk(&hunk, &out, &is_first)
			}
			begin(&hunk, addition_start, deletion_start)
			clear(&hunk.context_lines)
			in_hunk = true
			continue
		}
		if !in_hunk {
			write(&out, &is_first, line)
			continue
		}
		if len(line) == 0 do continue
		if line[0] == ' ' {
			append(&hunk.context_lines, line)
			continue
		}
		if len(hunk.hunk_lines) > 0 && len(hunk.context_lines) > context_size * 2 {
			omitted := len(hunk.context_lines) - context_size * 2
			next := make([]string16, context_size, context.temp_allocator)
			copy(next, hunk.context_lines[len(hunk.context_lines) - context_size:])
			flush_context_lines(&hunk, context_size, .Trailing)
			write_hunk(&hunk, &out, &is_first)
			begin(&hunk, hunk.addition_start + hunk.addition_count + omitted, hunk.deletion_start + hunk.deletion_count + omitted)
			append(&hunk.context_lines, ..next)
		}
		flush_context_lines(&hunk, context_size, .Leading if len(hunk.hunk_lines) == 0 else .Before_Change)
		append(&hunk.hunk_lines, line)
		switch line[0] {
		case '+': hunk.addition_count += 1
		case '-': hunk.deletion_count += 1
		}
	}
	if in_hunk && len(hunk.hunk_lines) > 0 {
		flush_context_lines(&hunk, context_size, .Trailing)
		write_hunk(&hunk, &out, &is_first)
	}
	if len(patch) > 0 && patch[len(patch) - 1] == '\n' do append(&out, '\n')
	return string16(out[:])
}

@(private = "file")
flush_context_lines :: proc(h: ^Current_Hunk, context_size: int, mode: Flush_Mode) {
	lines := h.context_lines[:]
	if len(lines) > context_size {
		switch mode {
		case .Leading:
			difference := len(lines) - context_size
			lines = lines[difference:]
			h.addition_start += difference
			h.deletion_start += difference
		case .Trailing: lines = lines[:context_size]
		case .Before_Change:
		}
	}
	append(&h.hunk_lines, ..lines)
	h.addition_count += len(lines)
	h.deletion_count += len(lines)
	clear(&h.context_lines)
}

// /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/
@(private = "file")
match_hunk_header :: proc(line: string16) -> (deletion_start, addition_start: int, ok: bool) {
	read_range :: proc(line: string16, i: ^int) -> (start: int, ok: bool) {
		digits :: proc(line: string16, i: ^int) -> (value: int, ok: bool) {
			from := i^
			for i^ < len(line) && line[i^] >= '0' && line[i^] <= '9' {
				value = value * 10 + int(line[i^] - '0')
				i^ += 1
			}
			return value, i^ > from
		}
		start = digits(line, i) or_return
		if i^ < len(line) && line[i^] == ',' {
			i^ += 1
			digits(line, i) or_return
		}
		return start, true
	}
	if !base.text_starts_with(line, string16("@@ -")) do return
	i := 4
	deletion_start = read_range(line, &i) or_return
	if !base.text_starts_with(line, string16(" +"), i) do return
	i += 2
	addition_start = read_range(line, &i) or_return
	return deletion_start, addition_start, base.text_starts_with(line, string16(" @@"), i)
}
