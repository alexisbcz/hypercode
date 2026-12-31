// Ported from pierre/packages/diffs/src/{utils/renderDiffWithHighlighter,utils/renderFileWithHighlighter,highlighter/backends/highlights}.ts (Apache-2.0)
// Syntax highlighting of files and diffs. A result holds token types, no colors, so changing the theme needs no new
// highlighting. Results are immutable once made; highlight_file and highlight_diff may run on any thread.
package diffs

import "base:intrinsics"
import "base:runtime"
import "core:log"
import "core:strings"
import "core:sync"
import "hc:base"
import "hc:highlights"

// Consecutive lines that were highlighted together.
@(private = "file")
Line_Group :: struct {
	first_line: int,
	tokens:     highlights.Line_Tokens,
}

// Reference-counted.
Highlight_Result :: struct {
	id:          u64, // never used again
	refs:        int, // atomic
	groups:      [Selection_Side][]Line_Group, // files use .Additions
	line_counts: [Selection_Side]int, // of the input
	is_partial:  bool, // of the diff
}

@(private = "file")
last_result_id: u64

@(private = "file")
result_create :: proc() -> ^Highlight_Result {
	r := new(Highlight_Result, runtime.heap_allocator())
	r.id = intrinsics.atomic_add(&last_result_id, 1) + 1
	r.refs = 1
	return r
}

// nil stays nil.
highlight_result_retain :: proc(r: ^Highlight_Result) -> ^Highlight_Result {
	if r != nil do intrinsics.atomic_add(&r.refs, 1)
	return r
}

highlight_result_release :: proc(r: ^Highlight_Result) {
	if r == nil || intrinsics.atomic_sub(&r.refs, 1) != 1 do return
	heap := runtime.heap_allocator()
	for groups in r.groups {
		for &group in groups do highlights.line_tokens_destroy(&group.tokens, heap)
		delete(groups, heap)
	}
	free(r, heap)
}

// The token runs of a line, empty for plain text. nil results give plain text. Borrowed from the result.
highlight_result_runs :: proc(r: ^Highlight_Result, side: Selection_Side, line_index: int) -> []highlights.Token_Run {
	if r == nil do return nil
	groups := r.groups[side]
	low, high := 0, len(groups)
	for low < high {
		middle := (low + high) / 2
		if groups[middle].first_line <= line_index do low = middle + 1
		else do high = middle
	}
	if low == 0 do return nil
	group := &groups[low - 1]
	line := line_index - group.first_line
	return highlights.line_tokens_get(group.tokens, line) if line < len(group.tokens.lines) else nil
}

// Whether the result was made from these lines: a diff that was loaded completely since has others.
@(private)
highlight_result_fits_diff :: proc(r: ^Highlight_Result, d: ^File_Diff_Metadata) -> bool {
	return r.is_partial == d.is_partial && r.line_counts == {.Deletions = len(d.deletion_lines), .Additions = len(d.addition_lines)}
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
logged_languages: map[string]struct {}

// The highlighter's language of a name. Unknown languages are plain text and are reported once. Main thread only.
resolve_highlight_language :: proc(name: Supported_Languages) -> highlights.Language_Id {
	lower := strings.to_lower(name, context.temp_allocator)
	id, known := highlights.language_by_name(lower)
	if known && highlights.language_is_ported(id) do return id
	if lower not_in logged_languages {
		if logged_languages == nil do logged_languages = make(map[string]struct {}, runtime.heap_allocator())
		logged_languages[strings.clone(lower, runtime.heap_allocator())] = {}
		log.warnf("Highlights does not support language %q. Rendering as plain text.", name)
	}
	return highlights.LANGUAGE_PLAIN
}

// Lexers keep large buffers, so finished ones wait here for the next text.
@(private = "file")
idle_highlighters: struct {
	mutex: sync.Mutex,
	list:  [dynamic]^highlights.Highlighter,
}

@(private = "file")
borrow_highlighter :: proc() -> ^highlights.Highlighter {
	{
		sync.guard(&idle_highlighters.mutex)
		if len(idle_highlighters.list) > 0 do return pop(&idle_highlighters.list)
	}
	return highlights.highlighter_create(runtime.heap_allocator())
}

@(private = "file")
return_highlighter :: proc(h: ^highlights.Highlighter) {
	MAX_IDLE :: 4
	{
		sync.guard(&idle_highlighters.mutex)
		if idle_highlighters.list.allocator.procedure == nil do idle_highlighters.list.allocator = runtime.heap_allocator()
		if len(idle_highlighters.list) < MAX_IDLE {
			append(&idle_highlighters.list, h)
			return
		}
	}
	highlights.highlighter_destroy(h)
}

// Highlights a complete file. The caller owns one reference to the result.
highlight_file :: proc(contents: string16, language: highlights.Language_Id) -> ^Highlight_Result {
	heap := runtime.heap_allocator()
	r := result_create()
	h := borrow_highlighter()
	defer return_highlighter(h)
	units := base.text_units(contents)
	// The highlighter does not take a lone carriage return for a line break, but the file model does.
	copied: []u16
	defer delete(copied, heap)
	for unit, i in units {
		if unit != '\r' || i + 1 < len(units) && units[i + 1] == '\n' do continue
		if copied == nil {
			copied = make([]u16, len(units), heap)
			copy(copied, units)
		}
		copied[i] = '\n'
	}
	if copied != nil do units = copied
	groups := make([]Line_Group, 1, heap)
	groups[0].tokens = highlights.highlight(h, language, units, heap)
	r.groups[.Additions] = groups
	r.line_counts[.Additions] = len(groups[0].tokens.lines)
	return r
}

// Highlights both sides of a diff: complete files as a whole, a patch hunk by hunk. The caller owns one reference to the
// result; nil when `job` was cancelled.
highlight_diff :: proc(d: ^File_Diff_Metadata, languages: [Selection_Side]highlights.Language_Id, job: ^base.Job = nil) -> ^Highlight_Result {
	heap := runtime.heap_allocator()
	r := result_create()
	r.is_partial = d.is_partial
	r.line_counts = {.Deletions = len(d.deletion_lines), .Additions = len(d.addition_lines)}
	h := borrow_highlighter()
	defer return_highlighter(h)
	text := make([dynamic]u16, heap)
	defer delete(text)
	for side in Selection_Side {
		lines := d.deletion_lines if side == .Deletions else d.addition_lines
		if len(lines) == 0 || languages[side] == highlights.LANGUAGE_PLAIN do continue
		groups := make([dynamic]Line_Group, heap)
		if d.is_partial {
			for &hunk in d.hunks {
				if job != nil && base.job_is_cancelled(job) do break
				first := hunk.deletion_line_index if side == .Deletions else hunk.addition_line_index
				count := hunk.deletion_count if side == .Deletions else hunk.addition_count
				end := min(first + count, len(lines))
				if first < end do append(&groups, highlight_lines(h, languages[side], lines[first:end], first, &text))
			}
		} else if job == nil || !base.job_is_cancelled(job) {
			append(&groups, highlight_lines(h, languages[side], lines, 0, &text))
		}
		shrink(&groups)
		r.groups[side] = groups[:]
	}
	if job != nil && base.job_is_cancelled(job) {
		highlight_result_release(r)
		return nil
	}
	return r
}

@(private = "file")
highlight_lines :: proc(
	h: ^highlights.Highlighter,
	language: highlights.Language_Id,
	lines: []string16,
	first_line: int,
	buffer: ^[dynamic]u16,
) -> Line_Group {
	// Lines are usually neighbors in one text; then nothing is copied.
	first, last := lines[0], lines[len(lines) - 1]
	total := 0
	for line in lines do total += len(line)
	units: []u16
	start := uintptr(rawptr(raw_data(first)))
	if uintptr(rawptr(raw_data(last))) + uintptr(len(last) * size_of(u16)) == start + uintptr(total * size_of(u16)) && are_neighbors(lines) {
		units = (cast([^]u16)raw_data(first))[:total]
	} else {
		clear(buffer)
		reserve(buffer, total)
		for line in lines do append(buffer, ..base.text_units(line))
		units = buffer[:]
	}
	return {first_line, highlights.highlight(h, language, units, runtime.heap_allocator())}
}

@(private = "file")
are_neighbors :: proc(lines: []string16) -> bool {
	for line, i in lines[1:] {
		previous := lines[i]
		if rawptr(raw_data(line)) != rawptr(uintptr(rawptr(raw_data(previous))) + uintptr(len(previous) * size_of(u16))) do return false
	}
	return true
}
