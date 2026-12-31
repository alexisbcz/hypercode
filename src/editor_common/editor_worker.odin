// Ported from vscode/src/vs/editor/common/services/editorWebWorker.ts, editorWorker.ts and
// vscode/src/vs/editor/browser/services/editorWorkerService.ts (MIT)
//
// Upstream's web worker is the thread pool. Every procedure copies the text it needs, so the model may change or go away
// meanwhile. The caller gets a promise and releases it; the value is borrowed from the promise. A model that is too large to
// be copied gives an empty result. Diffs come from package `patches`.
package editor_common

import "base:runtime"
import "core:mem/virtual"
import "core:slice"

import "hc:base"
import "hc:patches"
import "hc:regex"

@(private = "file")
SUGGESTIONS_LIMIT :: 10000
@(private = "file")
DIFF_LIMIT :: 100000 // UTF-16 units of one edit
@(private = "file")
MINIMAL_EDITS_TIMEOUT :: 1000 // ms

// What one job reads. Freed on the main thread when the job is done.
@(private = "file")
Request :: struct {
	arena:        virtual.Arena, // everything but the models
	models:       [2]^Worker_Text_Model,
	other_models: []^Worker_Text_Model,
	range:        Maybe(Range),
	word:         ^regex.Program,
	ambiguous:    ^base.Ambiguous_Characters,
	unicode:      Unicode_Highlighter_Options,
	sections:     Find_Section_Header_Options,
	edits:        []Languages_Text_Edit,
	leading_word: string16,
	flag:         bool,
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private = "file")
snapshot :: proc(model: ^Text_Model) -> ^Worker_Text_Model {
	return worker_text_model_create_owned(text_model_get_value(model, allocator = heap()), text_model_get_eol(model), text_model_get_version_id(model), heap())
}

@(private = "file")
request_create :: proc(models: ..^Text_Model) -> ^Request {
	r := new(Request, heap())
	for model, i in models do r.models[i] = snapshot(model)
	return r
}

@(private = "file")
request_destroy :: proc(data: rawptr) {
	r := cast(^Request)data
	for m in r.models do worker_text_model_destroy(m)
	for m in r.other_models do worker_text_model_destroy(m)
	virtual.arena_destroy(&r.arena)
	free(r, heap())
}

@(private = "file")
copy_edits :: proc(edits: []Languages_Text_Edit, allocator: runtime.Allocator) -> []Languages_Text_Edit {
	out := make([]Languages_Text_Edit, len(edits), allocator)
	for e, i in edits do out[i] = {e.range, base.text_clone(e.text, allocator), e.eol}
	return out
}

@(private = "file")
heap_edits_destroy :: proc(edits: []Languages_Text_Edit) {
	for e in edits do base.text_delete_utf16(e.text, heap())
	delete(edits, heap())
}

// Upstream's canComputeUnicodeHighlights, canComputeDirtyDiff, canNavigateValueSet and canComputeWordRanges.
editor_worker_can_compute :: proc(model: ^Text_Model) -> bool {
	return should_synchronize_model(model)
}

// ---- text inspection

// The promise owns a copy of the options.
editor_worker_compute_unicode_highlights :: proc(
	model: ^Text_Model,
	options: Unicode_Highlighter_Options,
	range: Maybe(Range) = nil,
	token: base.Cancellation_Token = nil,
) -> ^base.Promise(Unicode_Highlights_Result) {
	if !should_synchronize_model(model) do return base.promise_resolved(Unicode_Highlights_Result{})
	r := request_create(model)
	r.unicode = options
	r.unicode.allowed_code_points = slice.clone(options.allowed_code_points, virtual.arena_allocator(&r.arena))
	r.unicode.allowed_locales = nil // resolved here: the instances belong to the main thread
	r.ambiguous = base.ambiguous_characters_get_instance(options.allowed_locales)
	r.word = default_word_regexp().program
	r.range = range
	return base.promise_from_job(r, proc(data: rawptr, job: ^base.Job) -> (Unicode_Highlights_Result, base.Error) {
			r := cast(^Request)data
			return compute_unicode_highlights(r.models[0], r.unicode, r.ambiguous, r.word, r.range, job, heap()), nil
		}, request_destroy, token, proc(value: Unicode_Highlights_Result) {unicode_highlights_result_destroy(value, heap())})
}

// The programs in `options` must live until the promise has settled and its job is done: keep them for the whole process or
// the life of the language configuration service.
editor_worker_find_section_headers :: proc(
	model: ^Text_Model,
	options: Find_Section_Header_Options,
	token: base.Cancellation_Token = nil,
) -> ^base.Promise([]Section_Header) {
	if !should_synchronize_model(model) do return base.promise_resolved(([]Section_Header)(nil))
	r := request_create(model)
	arena := virtual.arena_allocator(&r.arena)
	r.sections = options
	r.sections.block_comment_start_token = base.text_clone(options.block_comment_start_token, arena)
	r.sections.block_comment_end_token = base.text_clone(options.block_comment_end_token, arena)
	return base.promise_from_job(r, proc(data: rawptr, job: ^base.Job) -> ([]Section_Header, base.Error) {
			r := cast(^Request)data
			return find_section_headers(r.models[0], r.sections, job, heap()), nil
		}, request_destroy, token, proc(value: []Section_Header) {section_headers_destroy(value, heap())})
}

// http, https and file links of the text.
editor_worker_compute_links :: proc(model: ^Text_Model, token: base.Cancellation_Token = nil) -> ^base.Promise([]Link) {
	if !should_synchronize_model(model) do return base.promise_resolved(([]Link)(nil))
	return base.promise_from_job(request_create(model), proc(data: rawptr, job: ^base.Job) -> ([]Link, base.Error) {
			return compute_links((cast(^Request)data).models[0], job, heap()), nil
		}, request_destroy, token, proc(value: []Link) {links_destroy(value, heap())})
}

editor_worker_compute_default_document_colors :: proc(model: ^Text_Model, token: base.Cancellation_Token = nil) -> ^base.Promise([]Color_Information) {
	if !should_synchronize_model(model) do return base.promise_resolved(([]Color_Information)(nil))
	return base.promise_from_job(request_create(model), proc(data: rawptr, job: ^base.Job) -> ([]Color_Information, base.Error) {
			return compute_default_document_colors((cast(^Request)data).models[0], job, heap()), nil
		}, request_destroy, token, proc(value: []Color_Information) {delete(value, heap())})
}

// ---- words

// `Number(word)` is not NaN
@(private = "file")
is_number :: proc(word: string16) -> bool {
	_, _, ok := js_string_to_number(word)
	return ok
}

@(private = "file")
words_destroy :: proc(words: []string16) {
	for w in words do base.text_delete_utf16(w, heap())
	delete(words, heap())
}

// The words of the models for word based completions, without numbers and `leading_word`, in the order they are found. The
// first model should be the one that is edited. `word_definition` is the one of its language.
editor_worker_textual_suggest :: proc(
	models: []^Text_Model,
	leading_word: string16,
	word_definition: ^regex.Regex,
	token: base.Cancellation_Token = nil,
) -> ^base.Promise([]string16) {
	r := request_create()
	arena := virtual.arena_allocator(&r.arena)
	list := make([dynamic]^Worker_Text_Model, arena)
	for m in models do if should_synchronize_model(m) do append(&list, snapshot(m))
	r.other_models = list[:]
	r.leading_word = base.text_clone(leading_word, arena)
	r.word = ensure_valid_word_definition(word_definition).program
	return base.promise_from_job(r, proc(data: rawptr, job: ^base.Job) -> ([]string16, base.Error) {
			r := cast(^Request)data
			Search :: struct {
				leading_word: string16,
				seen:         map[string16]struct{}, // parts of the snapshots
				words:        [dynamic]string16,
			}
			s := Search{leading_word = r.leading_word}
			s.seen.allocator = heap()
			s.words.allocator = heap()
			defer delete(s.seen)

			matcher: regex.Matcher
			regex.matcher_init(&matcher, heap())
			defer regex.matcher_destroy(&matcher)
			matcher.cancel = &job.cancelled
			search: for model in r.other_models {
				for line in 1 ..= worker_text_model_get_line_count(model) {
					if base.job_is_cancelled(job) do break search
					if !worker_text_model_visit_words(model, line, r.word, &matcher, &s, proc(data: rawptr, word: string16, start, end: int) -> bool {
							s := cast(^Search)data
							if word == s.leading_word || word in s.seen || is_number(word) do return true
							s.seen[word] = {}
							append(&s.words, base.text_clone(word, heap()))
							return len(s.words) <= SUGGESTIONS_LIMIT
						}) {
						break search
					}
				}
			}
			return s.words[:], nil
		}, request_destroy, token, words_destroy)
}

Word_Ranges :: map[string16][dynamic]Range

@(private = "file")
word_ranges_destroy :: proc(ranges: Word_Ranges) {
	for word, list in ranges {
		base.text_delete_utf16(word, heap())
		delete(list)
	}
	delete(ranges)
}

// Where each word occurs, numbers left out. The last line of the range is not included.
editor_worker_compute_word_ranges :: proc(
	model: ^Text_Model,
	range: Range,
	word_definition: ^regex.Regex,
	token: base.Cancellation_Token = nil,
) -> ^base.Promise(Word_Ranges) {
	if !should_synchronize_model(model) do return base.promise_resolved(Word_Ranges(nil))
	r := request_create(model)
	r.range = range
	r.word = ensure_valid_word_definition(word_definition).program
	return base.promise_from_job(r, proc(data: rawptr, job: ^base.Job) -> (Word_Ranges, base.Error) {
			r := cast(^Request)data
			Search :: struct {
				ranges: Word_Ranges,
				line:   int,
			}
			s: Search
			s.ranges.allocator = heap()
			matcher: regex.Matcher
			regex.matcher_init(&matcher, heap())
			defer regex.matcher_destroy(&matcher)
			matcher.cancel = &job.cancelled
			range := r.range.?
			for line in range.start_line_number ..< range.end_line_number {
				if base.job_is_cancelled(job) do break
				s.line = line
				worker_text_model_visit_words(r.models[0], line, r.word, &matcher, &s, proc(data: rawptr, word: string16, start, end: int) -> bool {
					if is_number(word) do return true
					s := cast(^Search)data
					if word not_in s.ranges do s.ranges[base.text_clone(word, heap())] = make([dynamic]Range, heap())
					append(&s.ranges[word], Range{s.line, start + 1, s.line, end + 1})
					return true
				})
			}
			return s.ranges, nil
		}, request_destroy, token, word_ranges_destroy)
}

// Increments or decrements the number or word at the range. Looks at one line, so it runs at once. The caller frees `value`.
editor_worker_navigate_value_set :: proc(
	model: ^Text_Model,
	raw_range: Range,
	up: bool,
	word_definition: ^regex.Regex,
	allocator := context.allocator,
) -> (
	result: Inplace_Replace_Support_Result,
	ok: bool,
) {
	range := raw_range
	if range.start_column == range.end_column do range.end_column += 1
	selection_text := text_model_get_value_in_range(model, range, allocator = context.temp_allocator)
	line := text_model_get_line_content(model, range.start_line_number)
	word := get_word_at_text(range.start_column, word_definition, line, 0).? or_return
	word_range := Range{range.start_line_number, word.start_column, range.start_line_number, word.end_column}
	return basic_inplace_replace_navigate_value_set(range, selection_text, word_range, word.word, up, allocator)
}

// ---- minimal edits

// Sorts, joins adjacent edits, and takes the line ending changes out. In the temporary memory of the thread.
@(private = "file")
prepare_edits :: proc(edits: []Languages_Text_Edit, merge: bool) -> (result: []Languages_Text_Edit, last_eol: Maybe(End_Of_Line_Sequence)) {
	sorted := slice.clone(edits, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: Languages_Text_Edit) -> bool {return range_compare_ranges_using_starts(a.range, b.range) < 0})
	for e in sorted do if e.eol != nil do last_eol = e.eol
	if !merge do return sorted, last_eol
	merged := make([dynamic]Languages_Text_Edit, 0, len(sorted), context.temp_allocator)
	for i := 0; i < len(sorted); {
		edit := sorted[i]
		texts := make([dynamic]string16, context.temp_allocator)
		append(&texts, edit.text)
		for i += 1; i < len(sorted) && range_get_end_position(edit.range) == range_get_start_position(sorted[i].range); i += 1 {
			edit.range = range_from_positions(range_get_start_position(edit.range), range_get_end_position(sorted[i].range))
			append(&texts, sorted[i].text)
		}
		if len(texts) > 1 do edit.text = base.text_join(texts[:], "", context.temp_allocator)
		append(&merged, edit)
	}
	return merged[:], last_eol
}

// Converts the line endings of an edit's text to those of the model. Like Text_Model when it applies edits, a trailing lone
// `\r` is dropped when the model is CRLF and the range ends at the end of a line: the edit meant to stop between `\r` and `\n`,
// and converting the `\r` into a full line ending would insert an extra line. Temporary memory.
@(private = "file")
normalize_edit_text_eol :: proc(model: ^Worker_Text_Model, range: Range, raw_text: string16) -> string16 {
	text := raw_text
	if len(model.eol) == 2 && len(text) > 0 && text[len(text) - 1] == '\r' {
		end := worker_text_model_validate_position(model, range_get_end_position(range))
		if end.column == len(worker_text_model_get_line_content(model, end.line_number)) + 1 do text = text[:len(text) - 1]
	}
	out := make([dynamic]u16, 0, len(text), context.temp_allocator)
	for i := 0; i < len(text); i += 1 {
		switch text[i] {
		case '\r':
			if i + 1 < len(text) && text[i + 1] == '\n' do i += 1
			append(&out, ..base.text_units(model.eol))
		case '\n':
			append(&out, ..base.text_units(model.eol))
		case:
			append(&out, text[i])
		}
	}
	return string16(out[:])
}

@(private = "file")
Edit_Style :: enum u8 {
	Minimal, // as small as possible
	Readable, // whole words
}

@(private = "file")
refine_edits :: proc(model: ^Worker_Text_Model, raw_edits: []Languages_Text_Edit, style: Edit_Style, job: ^base.Job) -> []Languages_Text_Edit {
	result := make([dynamic]Languages_Text_Edit, heap())
	edits, last_eol := prepare_edits(raw_edits, style == .Minimal)
	for edit in edits {
		if base.job_is_cancelled(job) do break
		if range_is_empty(edit.range) && len(edit.text) == 0 do continue // empty change
		original := worker_text_model_get_value_in_range(model, edit.range)
		text := normalize_edit_text_eol(model, edit.range, edit.text)
		if original == text do continue // noop
		if max(len(text), len(original)) > DIFF_LIMIT { 	// make sure that the diff won't take too long
			append(&result, Languages_Text_Edit{range = edit.range, text = base.text_clone(text, heap())})
			continue
		}
		offset := worker_text_model_offset_at(model, range_get_start_position(edit.range))
		add :: proc(result: ^[dynamic]Languages_Text_Edit, model: ^Worker_Text_Model, start, end: int, text: string16) {
			range := range_from_positions(worker_text_model_position_at(model, start), worker_text_model_position_at(model, end))
			append(result, Languages_Text_Edit{range = range, text = base.text_clone(text, heap())})
		}
		switch style {
		case .Minimal:
			changes, err := patches.minimal_text_edits(original, text, allocator = context.temp_allocator)
			if err != .None do append(&result, Languages_Text_Edit{range = edit.range, text = base.text_clone(text, heap())})
			else do for c in changes do add(&result, model, offset + c.offset, offset + c.offset + c.length, c.text)
		case .Readable:
			changes, ok := readable_changes(original, text, context.temp_allocator)
			if !ok do append(&result, Languages_Text_Edit{range = edit.range, text = base.text_clone(text, heap())})
			else do for c in changes do add(&result, model, offset + c.old_start, offset + c.old_end, text[c.new_start:c.new_end])
		}
	}
	if last_eol != nil do append(&result, Languages_Text_Edit{eol = last_eol})
	return result[:]
}

// Returns edits with the same effect that touch less text, so that cursors and decorations stay where they are. Gives back the
// edits as they are after a second or if the model is too large.
editor_worker_compute_more_minimal_edits :: proc(model: ^Text_Model, edits: []Languages_Text_Edit) -> ^base.Promise([]Languages_Text_Edit) {
	if len(edits) == 0 do return base.promise_resolved(([]Languages_Text_Edit)(nil))
	if !should_synchronize_model(model) do return base.promise_resolved(copy_edits(edits, heap()), heap_edits_destroy)

	Race :: struct {
		out:    ^base.Promise([]Languages_Text_Edit),
		job:    ^base.Promise([]Languages_Text_Edit),
		edits:  []Languages_Text_Edit, // the answer if the time is up
		timer:  base.Timer,
	}
	r := request_create(model)
	r.edits = copy_edits(edits, virtual.arena_allocator(&r.arena))
	race := new(Race, heap())
	race.edits = copy_edits(edits, heap())
	race.out = base.promise_create([]Languages_Text_Edit, heap_edits_destroy)
	race.job = base.promise_from_job(r, proc(data: rawptr, job: ^base.Job) -> ([]Languages_Text_Edit, base.Error) {
			r := cast(^Request)data
			return refine_edits(r.models[0], r.edits, .Minimal, job), nil
		}, request_destroy, nil, heap_edits_destroy)
	race.timer = base.set_timeout(MINIMAL_EDITS_TIMEOUT, race, proc(data: rawptr) {
		race := cast(^Race)data
		race.timer = 0
		base.promise_cancel(race.job) // rejects it: the reaction below gives the answer
	})
	base.promise_then(race.job, race, proc(data: rawptr, value: []Languages_Text_Edit, err: base.Error) {
		race := cast(^Race)data
		if err == nil {
			base.promise_resolve(race.out, copy_edits(value, heap()))
			heap_edits_destroy(race.edits)
		} else do base.promise_resolve(race.out, race.edits)
		if race.timer != 0 do base.clear_timeout(race.timer)
		base.promise_release(race.job)
		base.promise_release(race.out)
		free(race, heap())
	})
	return base.promise_retain(race.out)
}

// The same, but changes cover whole words: for showing an edit to the user.
editor_worker_compute_human_readable_diff :: proc(model: ^Text_Model, edits: []Languages_Text_Edit, token: base.Cancellation_Token = nil) -> ^base.Promise([]Languages_Text_Edit) {
	if len(edits) == 0 do return base.promise_resolved(([]Languages_Text_Edit)(nil))
	if !should_synchronize_model(model) do return base.promise_resolved(copy_edits(edits, heap()), heap_edits_destroy)
	r := request_create(model)
	r.edits = copy_edits(edits, virtual.arena_allocator(&r.arena))
	return base.promise_from_job(r, proc(data: rawptr, job: ^base.Job) -> ([]Languages_Text_Edit, base.Error) {
			r := cast(^Request)data
			return refine_edits(r.models[0], r.edits, .Readable, job), nil
		}, request_destroy, token, heap_edits_destroy)
}

// ---- diffs

// Offsets into both texts.
@(private = "file")
Offset_Change :: struct {
	old_start, old_end: int,
	new_start, new_end: int,
}

// Consecutive removed and added parts are one change.
@(private = "file")
offset_changes :: proc(parts: []patches.Change, old_offset, new_offset: int, out: ^[dynamic]Offset_Change) {
	old_at, new_at := old_offset, new_offset
	open := false
	for part in parts {
		if !part.added && !part.removed {
			old_at += len(part.value)
			new_at += len(part.value)
			open = false
			continue
		}
		if !open do append(out, Offset_Change{old_at, old_at, new_at, new_at})
		open = true
		change := &out[len(out) - 1]
		if part.removed do old_at += len(part.value)
		if part.added do new_at += len(part.value)
		change.old_end, change.new_end = old_at, new_at
	}
}

// By line, then by word in the changed lines. Changes with only spaces between them are joined.
@(private = "file")
readable_changes :: proc(old_text, new_text: string16, allocator := context.allocator) -> (result: []Offset_Change, ok: bool) {
	line_parts, _, line_err := patches.diff_lines(old_text, new_text, allocator = context.temp_allocator)
	if line_err != .None do return nil, false
	blocks := make([dynamic]Offset_Change, context.temp_allocator)
	offset_changes(line_parts, 0, 0, &blocks)

	out := make([dynamic]Offset_Change, allocator)
	for block in blocks {
		first := len(out)
		if block.old_start == block.old_end || block.new_start == block.new_end {
			append(&out, block)
			continue
		}
		words, err := patches.diff_words_with_space(old_text[block.old_start:block.old_end], new_text[block.new_start:block.new_end], context.temp_allocator)
		if err != .None {
			append(&out, block)
			continue
		}
		offset_changes(words, block.old_start, block.new_start, &out)
		write := first
		for read in first + 1 ..< len(out) {
			gap := old_text[out[write].old_end:out[read].old_start]
			only_spaces := true
			for i in 0 ..< len(gap) do if gap[i] != ' ' && gap[i] != '\t' do only_spaces = false
			if only_spaces {
				out[write].old_end, out[write].new_end = out[read].old_end, out[read].new_end
			} else {
				write += 1
				out[write] = out[read]
			}
		}
		if len(out) > first do resize(&out, write + 1)
	}
	return out[:], true
}

// `RangeMapping`
Range_Mapping :: struct {
	original: Range,
	modified: Range,
}

// `DetailedLineRangeMapping`. One of the ranges may be empty: then it says between which lines the other one belongs.
Line_Range_Mapping :: struct {
	original:      Line_Range,
	modified:      Line_Range,
	inner_changes: []Range_Mapping, // nil if they were not asked for
}

Document_Diff :: struct {
	identical: bool, // also with whitespace
	changes:   []Line_Range_Mapping,
}

@(private = "file")
document_diff_destroy :: proc(diff: Document_Diff) {
	for c in diff.changes do delete(c.inner_changes, heap())
	delete(diff.changes, heap())
}

// Which lines differ between two models, and with `inner_changes` which words in them. Serves upstream's computeDiff and
// computeDirtyDiff. Rejects if the models are too large.
editor_worker_compute_diff :: proc(
	original, modified: ^Text_Model,
	ignore_trim_whitespace: bool,
	inner_changes := false,
	token: base.Cancellation_Token = nil,
) -> ^base.Promise(Document_Diff) {
	if !should_synchronize_model(original) || !should_synchronize_model(modified) {
		return base.promise_rejected(Document_Diff, base.error_create("The document is too large for a diff"))
	}
	r := request_create(original, modified)
	r.flag = ignore_trim_whitespace
	r.range = Range{} if inner_changes else nil
	return base.promise_from_job(r, proc(data: rawptr, job: ^base.Job) -> (Document_Diff, base.Error) {
			r := cast(^Request)data
			diff, ok := compute_document_diff(r.models[0], r.models[1], r.flag, r.range != nil, job, heap())
			if !ok do return {}, base.error_create("The diff needs too much memory")
			return diff, nil
		}, request_destroy, token, document_diff_destroy)
}

// Any thread. Every slice of the result comes from `allocator`.
compute_document_diff :: proc(
	original, modified: ^Worker_Text_Model,
	ignore_trim_whitespace: bool,
	inner_changes: bool,
	job: ^base.Job = nil,
	allocator := context.allocator,
) -> (
	diff: Document_Diff,
	ok: bool,
) {
	numbers := make(map[string16]u32, context.temp_allocator)
	line_ids :: proc(m: ^Worker_Text_Model, trim: bool, numbers: ^map[string16]u32) -> []u32 {
		ids := make([]u32, worker_text_model_get_line_count(m), context.temp_allocator)
		for &id, i in ids {
			line := worker_text_model_get_line_content(m, i + 1)
			if trim do line = base.text_trim(line)
			number, known := numbers[line]
			if !known {
				number = u32(len(numbers))
				numbers[line] = number
			}
			id = number
		}
		return ids
	}
	old_ids := line_ids(original, ignore_trim_whitespace, &numbers)
	new_ids := line_ids(modified, ignore_trim_whitespace, &numbers)
	runs, err := patches.diff_ids(old_ids, new_ids, context.temp_allocator)
	if err != .None do return {}, false

	changes := make([dynamic]Line_Range_Mapping, allocator)
	open := false
	for run in runs {
		if !run.added && !run.removed {
			open = false
			continue
		}
		if !open do append(&changes, Line_Range_Mapping{original = {run.old_start + 1, run.old_start + 1}, modified = {run.new_start + 1, run.new_start + 1}})
		open = true
		change := &changes[len(changes) - 1]
		if run.removed do change.original.end_line_number_exclusive += run.count
		if run.added do change.modified.end_line_number_exclusive += run.count
	}

	if len(changes) == 0 {
		diff.identical = worker_text_model_get_line_count(original) == worker_text_model_get_line_count(modified)
		if diff.identical && ignore_trim_whitespace do for i in 1 ..= worker_text_model_get_line_count(original) {
			if worker_text_model_get_line_content(original, i) != worker_text_model_get_line_content(modified, i) {
				diff.identical = false
				break
			}
		}
	}

	if inner_changes do for &change in changes {
		if job != nil && base.job_is_cancelled(job) do break
		old_text, old_offset := line_range_text(original, change.original)
		new_text, new_offset := line_range_text(modified, change.modified)
		list := make([dynamic]Range_Mapping, allocator)
		offsets, readable := readable_changes(old_text, new_text, context.temp_allocator)
		if !readable {
			whole := make([]Offset_Change, 1, context.temp_allocator)
			whole[0] = {0, len(old_text), 0, len(new_text)}
			offsets = whole
		}
		for c in offsets {
			append(&list, Range_Mapping {
				original = range_from_positions(worker_text_model_position_at(original, old_offset + c.old_start), worker_text_model_position_at(original, old_offset + c.old_end)),
				modified = range_from_positions(worker_text_model_position_at(modified, new_offset + c.new_start), worker_text_model_position_at(modified, new_offset + c.new_end)),
			})
		}
		change.inner_changes = list[:]
	}
	diff.changes = changes[:]
	return diff, true
}

// The lines with their line endings. Borrowed.
@(private = "file")
line_range_text :: proc(m: ^Worker_Text_Model, lines: Line_Range) -> (text: string16, offset: int) {
	start := m.line_starts[lines.start_line_number - 1] if lines.start_line_number <= len(m.line_starts) else len(m.text)
	end := m.line_starts[lines.end_line_number_exclusive - 1] if lines.end_line_number_exclusive <= len(m.line_starts) else len(m.text)
	return m.text[start:end], start
}

String_Edit_From_Diff :: struct {
	edit:      String_Edit,
	is_coarse: bool, // the diff failed: the edit replaces everything
}

// The edit that turns one text into the other. Runs at once: it is bounded by the edit distance, see patches.Text_Edit_Options.
// Free `edit` with string_edit_destroy.
compute_string_edit_from_diff :: proc(original, modified: string16, allocator := context.allocator) -> String_Edit_From_Diff {
	changes, err := patches.minimal_text_edits(original, modified, allocator = context.temp_allocator)
	if err != .None do return {string_edit_replace({0, len(original)}, modified, allocator), true}
	replacements := make([]String_Replacement, len(changes), context.temp_allocator)
	for c, i in changes do replacements[i] = {{c.offset, c.offset + c.length}, c.text}
	return {string_edit_create(replacements, allocator), false}
}
