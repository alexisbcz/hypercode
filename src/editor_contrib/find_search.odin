// Ported from vscode/src/vs/editor/common/model/textModelSearch.ts (MIT), the part that finds all matches.
//
// The find widget searches here and not with text_model_find_matches for two reasons: a search that runs out of steps must say so,
// and a search in a large document must not block typing. Small documents are searched at once, with a small budget. If that is not
// enough, or if the document is large, a pool thread searches a snapshot of the text.
package editor_contrib

import "core:mem/virtual"
import "core:slice"
import "core:sync"
import "core:time"
import "hc:base"
import ec "hc:editor_common"
import "hc:regex"

// Documents up to this length are searched on the main thread first.
@(private = "file")
IMMEDIATE_LENGTH :: 1 << 20
@(private = "file")
IMMEDIATE_BUDGET :: 1_000_000 // steps for one match
@(private = "file")
IMMEDIATE_TIME :: 8 * time.Millisecond

@(private)
Find_Request :: struct {
	search_string:   string16,
	is_regex:        bool,
	match_case:      bool,
	word_separators: string, // "" = no whole word search
	scopes:          []ec.Range, // nil = the whole document
	capture_matches: bool,
	limit:           int, // 0 = no limit
}

// Everything lives in the arena. Free it with find_result_destroy.
@(private)
Find_Result :: struct {
	matches:    []ec.Find_Match, // in document order
	offsets:    [][2]int, // of the matches in `text`
	text:       string16, // the document with LF line breaks
	problem:    Find_Problem,
	incomplete: bool, // stopped by the time limit or by the cancellation
	arena:      virtual.Arena,
}

@(private)
find_result_destroy :: proc(r: ^Find_Result) {
	if r == nil do return
	virtual.arena_destroy(&r.arena)
	free(r, editing_heap())
}

// Searches now, however long it takes.
@(private)
find_search :: proc(model: ^ec.Text_Model, request: Find_Request) -> ^Find_Result {
	r := new(Find_Result, editing_heap())
	r.text = ec.text_model_get_value(model, .LF, false, virtual.arena_allocator(&r.arena))
	run(r, validated(model, request), {})
	return r
}

// nil if the search needs a pool thread.
@(private)
find_search_immediately :: proc(model: ^ec.Text_Model, request: Find_Request) -> ^Find_Result {
	if ec.text_model_get_value_length(model) > IMMEDIATE_LENGTH do return nil
	r := new(Find_Result, editing_heap())
	r.text = ec.text_model_get_value(model, .LF, false, virtual.arena_allocator(&r.arena))
	run(r, validated(model, request), {step_budget = IMMEDIATE_BUDGET, deadline = time.tick_add(time.tick_now(), IMMEDIATE_TIME)})
	if r.incomplete || r.problem != .None {
		find_result_destroy(r)
		return nil
	}
	return r
}

@(private = "file")
Job_Data :: struct {
	snapshot: ec.Text_Snapshot,
	request:  Find_Request, // in the arena
	arena:    virtual.Arena,
}

// Searches the present text on a pool thread. Cancel and release the promise to stop.
@(private)
find_search_in_background :: proc(model: ^ec.Text_Model, request: Find_Request) -> ^base.Promise(^Find_Result) {
	d := new(Job_Data, editing_heap())
	arena := virtual.arena_allocator(&d.arena)
	d.request = validated(model, request)
	d.request.search_string = base.text_clone(request.search_string, arena)
	d.request.word_separators = base.text_clone(request.word_separators, arena)
	d.request.scopes = slice.clone(d.request.scopes, arena)
	d.snapshot = ec.text_model_create_snapshot(model, false, editing_heap())
	return base.promise_from_job(d, proc(data: rawptr, job: ^base.Job) -> (^Find_Result, base.Error) {
		d := cast(^Job_Data)data
		r := new(Find_Result, editing_heap())
		r.text = read_snapshot(d.snapshot, job, virtual.arena_allocator(&r.arena))
		run(r, d.request, {cancel = &job.cancelled})
		return r, nil
	}, proc(data: rawptr) {
		d := cast(^Job_Data)data
		if d.snapshot.destroy != nil do d.snapshot.destroy(d.snapshot.data)
		virtual.arena_destroy(&d.arena)
		free(d, editing_heap())
	}, nil, find_result_destroy)
}

// With LF line breaks.
@(private = "file")
read_snapshot :: proc(snapshot: ec.Text_Snapshot, job: ^base.Job, allocator := context.allocator) -> string16 {
	text: [dynamic]u16
	text.allocator = editing_heap()
	defer delete(text)
	after_cr := false
	for {
		if base.job_is_cancelled(job) do return ""
		chunk := snapshot.read(snapshot.data) or_break
		units := transmute([]u16)chunk
		from := 0
		for unit, i in units {
			if unit == '\n' && after_cr {
				from = i + 1 // the break is there already
				after_cr = false
				continue
			}
			after_cr = unit == '\r'
			if !after_cr do continue
			append(&text, ..units[from:i])
			append(&text, '\n')
			from = i + 1
		}
		append(&text, ..units[from:])
	}
	return base.text_clone(string16(text[:]), allocator)
}

// The scopes in document order, without overlaps, in the temporary allocator.
@(private = "file")
validated :: proc(model: ^ec.Text_Model, request: Find_Request) -> Find_Request {
	result := request
	ranges := make([dynamic]ec.Range, context.temp_allocator)
	if request.scopes == nil {
		append(&ranges, ec.text_model_get_full_model_range(model))
	} else {
		sorted := make([]ec.Range, len(request.scopes), context.temp_allocator)
		for scope, i in request.scopes do sorted[i] = ec.text_model_validate_range(model, scope)
		slice.stable_sort_by(sorted, proc(a, b: ec.Range) -> bool {
			return ec.position_is_before(ec.range_get_start_position(a), ec.range_get_start_position(b))
		})
		for r in sorted {
			if n := len(ranges); n > 0 && ec.range_are_intersecting(ranges[n - 1], r) do ranges[n - 1] = ec.range_plus_range(ranges[n - 1], r)
			else do append(&ranges, r)
		}
	}
	result.scopes = ranges[:]
	return result
}

@(private = "file")
Limits :: struct {
	step_budget: int, // 0 = the default of the regex package
	cancel:      ^bool,
	deadline:    Maybe(time.Tick),
}

@(private = "file")
is_stopped :: proc(limits: Limits) -> bool {
	if limits.cancel != nil && sync.atomic_load(limits.cancel) do return true
	deadline, ok := limits.deadline.?
	return ok && time.tick_diff(deadline, time.tick_now()) > 0
}

// Runs on any thread.
@(private = "file")
run :: proc(r: ^Find_Result, request: Find_Request, limits: Limits) {
	// The word classifiers of the editor sit in a cache of the main thread, so the filter is made here.
	params := ec.Search_Params{request.search_string, request.is_regex, request.match_case, nil}
	data, ok := ec.search_params_parse_search_request(params, editing_heap())
	if !ok do return
	defer ec.search_data_destroy(data, editing_heap())
	data.regex.matcher.step_budget = limits.step_budget
	data.regex.matcher.cancel = limits.cancel

	separators := base.string_to_utf16(request.word_separators, editing_heap())
	defer base.text_delete_utf16(separators, editing_heap())
	words := regex.Word_Separators{&separators, proc(data: rawptr, unit: u16) -> bool {
		if unit == ' ' || unit == '\t' do return false
		separators := transmute([]u16)(cast(^string16)data)^
		for s in separators do if s == unit do return false
		return true
	}}
	searcher: regex.Searcher
	regex.searcher_init(&searcher, data.regex.program, data.regex.matcher, regex.word_separators_filter(&words) if len(separators) > 0 else {})

	allocator := virtual.arena_allocator(&r.arena)
	units := transmute([]u16)r.text
	line_starts := make([dynamic]int, editing_heap())
	defer delete(line_starts)
	append(&line_starts, 0)
	for unit, i in units {
		if unit == '\n' do append(&line_starts, i + 1)
		if i & 0xfffff == 0xfffff && is_stopped(limits) {
			r.incomplete = true
			return
		}
	}

	matches := make([dynamic]ec.Find_Match, editing_heap())
	offsets := make([dynamic][2]int, editing_heap())
	defer {
		r.matches = slice.clone(matches[:], allocator)
		r.offsets = slice.clone(offsets[:], allocator)
		delete(matches)
		delete(offsets)
	}
	limit := request.limit if request.limit > 0 else max(int)
	is_multiline := .Multiline in data.regex.program.flags
	needle := transmute([]u16)data.simple_search if len(separators) == 0 && !request.capture_matches else nil
	steps := 0

	for scope in request.scopes {
		first, last := clamp(scope.start_line_number - 1, 0, len(line_starts) - 1), clamp(scope.end_line_number - 1, 0, len(line_starts) - 1)
		scope_start := min(line_starts[first] + scope.start_column - 1, len(units))
		scope_end := clamp(line_starts[last] + scope.end_column - 1, scope_start, len(units))
		line := first
		// A regular expression without line breaks sees one line at a time, so that ^ and $ match there.
		for start := scope_start; start <= scope_end; {
			end := scope_end
			if !is_multiline {
				for line + 1 < len(line_starts) && line_starts[line + 1] <= start do line += 1
				if line + 1 < len(line_starts) do end = min(end, line_starts[line + 1] - 1)
			}
			text := units[start:end]
			at := 0
			regex.searcher_reset(&searcher, 0)
			for {
				steps += 1
				if steps & 3 == 0 && is_stopped(limits) {
					r.incomplete = true
					return
				}
				match_start, match_end: int
				strings: []string16
				if needle != nil {
					index := base.text_index_of(string16(text), string16(needle), at)
					if index < 0 do break
					match_start, match_end = index, index + len(needle)
					at = match_end
				} else {
					match, status := regex.searcher_next(&searcher, {units = text})
					#partial switch status {
					case .Budget_Exceeded: r.problem = .Budget_Exceeded
					case .Out_Of_Memory: r.problem = .Out_Of_Memory
					case .Cancelled: r.incomplete = true
					}
					if r.problem != .None || r.incomplete do return
					if status != .Match do break
					match_start, match_end = match.captures[0].start, match.captures[0].end
					if request.capture_matches do strings = regex.match_strings({units = text}, match, allocator)
				}
				from := position_at(line_starts[:], start + match_start, &line)
				to_line := line
				to := position_at(line_starts[:], start + match_end, &to_line)
				append(&matches, ec.Find_Match{{from.line_number, from.column, to.line_number, to.column}, strings})
				append(&offsets, [2]int{start + match_start, start + match_end})
				if len(matches) >= limit do return
			}
			if is_multiline do break
			start = end + 1
		}
	}
}

// `line` is a line at or before the offset; it moves to the line of the offset.
@(private = "file")
position_at :: proc(line_starts: []int, offset: int, line: ^int) -> ec.Position {
	for line^ + 1 < len(line_starts) && line_starts[line^ + 1] <= offset do line^ += 1
	return {line^ + 1, offset - line_starts[line^] + 1}
}
