// Ported from xterm.js/addons/addon-search/src/{SearchAddon,SearchEngine}.ts (MIT)
// Find in the terminal, with the patterns and the word rules of the editor's find (hc:regex).
//
// The main thread copies the grid in slices of a few milliseconds, from the newest line to the oldest. A pool job matches
// each slice, and the next one is read when the job is done. After more output only the lines from the former active area on
// are searched again: lines in the scrollback do not change.
package hc_terminal

import "base:runtime"
import "core:unicode/utf16"
import "hc:base"
import "hc:regex"

Search_Options :: struct {
	case_sensitive: bool,
	whole_word:     bool,
	regex:          bool,
}

Search_Direction :: enum u8 {
	Up,   // towards older text
	Down,
}

Search_Problem :: enum u8 {
	None,
	Invalid_Pattern, // see `error`
	Too_Complex,     // the pattern used up its steps or its stack; the matches found before that remain
}

// The fields above the line are readable; see session_search_rows for what to draw.
Search :: struct {
	query:      string, // "" = no search
	options:    Search_Options,
	count:      int,
	selected:   int,    // 0 = the newest match, -1 = none
	limited:    bool,   // the search stopped at MATCH_LIMIT matches
	running:    bool,   // more matches may come
	problem:    Search_Problem,
	error:      regex.Error, // regex.error_message(error.kind); the offset is in UTF-16 units of the query

	// ---
	program:    ^Shared_Program,
	matches:    [dynamic]Range, // newest first; rows are relative to `origin`
	origin:     Marker,         // where the active area began at the last scan; matches above it stay valid
	alternate:  bool,           // the screen of the matches
	needs_full: bool,
	changed:    bool,           // output arrived during the scan
	wanted:     Maybe(Search_Direction), // session_search_next waits for matches
	refresh:    base.Run_Once_Scheduler,
	scan:       Scan,
	generation: u64,            // results of jobs from other generations are dropped
}

@(private = "file")
MATCH_LIMIT :: 20_000
@(private = "file")
SLICE_NS :: 3_000_000
@(private = "file")
SLICE_UNITS :: 256 * 1024
@(private = "file")
MAX_LINE_ROWS :: 1000

@(private = "file")
Scan :: struct {
	origin:     Marker,         // becomes Search.origin
	fresh:      [dynamic]Range, // relative to `origin`
	is_update:  bool,           // the old matches stay visible until the end
	next:       int,            // row to read, relative to `origin`
	line_first: int,            // of the logical line that is being read
	line_last:  int,
	in_line:    bool,
	stop:       int,            // oldest row to read if is_update
	batch:      ^Search_Batch,  // being filled
	job:        base.Job_Id,
	timer:      base.Timer,
}

// Used by jobs on other threads. The count is only touched on the main thread.
@(private = "file")
Shared_Program :: struct {
	program: ^regex.Program,
	refs:    int,
}

@(private = "file")
Search_Cell :: struct {
	y:        i32, // relative to the origin
	x, width: u16,
}

// A copy of some lines, and what a job found in it. Allocated on the heap, as it moves between threads.
@(private = "file")
Search_Batch :: struct {
	wake:       ^Wake,
	program:    ^Shared_Program,
	generation: u64,
	whole_word: bool,
	limit:      int,
	units:      [dynamic]u16,
	cells:      [dynamic]Search_Cell, // of each unit
	lines:      [dynamic][2]int,      // units; newest line first
	found:      [dynamic]Range,
	status:     regex.Status,         // .No_Match when all lines were searched
}

@(private = "file")
program_release :: proc(p: ^Shared_Program) {
	if p == nil do return
	p.refs -= 1
	if p.refs > 0 do return
	regex.program_destroy(p.program)
	free(p, runtime.heap_allocator())
}

@(private = "file")
batch_create :: proc(s: ^Session) -> ^Search_Batch {
	heap := runtime.heap_allocator()
	b := new(Search_Batch, heap)
	b.wake = wake_retain(s.wake)
	b.program = s.search.program
	b.program.refs += 1
	b.generation = s.search.generation
	b.whole_word = s.search.options.whole_word
	b.units.allocator, b.cells.allocator, b.lines.allocator, b.found.allocator = heap, heap, heap, heap
	return b
}

@(private = "file")
batch_destroy :: proc(b: ^Search_Batch) {
	if b == nil do return
	program_release(b.program)
	wake_release(b.wake)
	delete(b.units)
	delete(b.cells)
	delete(b.lines)
	delete(b.found)
	free(b, runtime.heap_allocator())
}

@(private)
search_init :: proc(s: ^Session) {
	f := &s.search
	f.selected = -1
	f.matches.allocator = s.allocator
	f.scan.fresh.allocator = s.allocator
	base.run_once_scheduler_init(&f.refresh, s, proc(data: rawptr) {
		session := cast(^Session)data
		scan_start(session)
		dispatch_events(session)
	}, 200)
}

@(private)
search_destroy :: proc(s: ^Session) {
	f := &s.search
	scan_cancel(s)
	base.run_once_scheduler_destroy(&f.refresh)
	program_release(f.program)
	marker_destroy(&f.origin)
	delete(f.matches)
	delete(f.scan.fresh)
	delete(f.query, s.allocator)
}

// Starts a search, or ends it with "". Matches appear as they are found (Search_Changed).
session_search :: proc(s: ^Session, query: string, options: Search_Options = {}) {
	f := &s.search
	if f.query == query && f.options == options do return
	scan_cancel(s)
	base.run_once_scheduler_cancel(&f.refresh)
	program_release(f.program)
	f.program = nil
	replace_string(&f.query, query, s.allocator)
	f.options = options
	f.problem, f.error = .None, {}
	f.wanted = nil
	forget_matches(s)
	if query != "" {
		heap := runtime.heap_allocator()
		program, err := regex.create_reg_exp(
			base.string_to_utf16(query, context.temp_allocator),
			options.regex,
			{match_case = options.case_sensitive, global = true, unicode = true},
			heap,
		)
		if err.kind != .None {
			f.problem, f.error = .Invalid_Pattern, err
		} else {
			f.program = new(Shared_Program, heap)
			f.program^ = {program, 1}
			scan_start(s)
		}
	}
	emit(s, Search_Changed{})
	request_frame(s)
	dispatch_events(s)
}

session_clear_search :: proc(s: ^Session) {session_search(s, "")}

@(private = "file")
forget_matches :: proc(s: ^Session) {
	f := &s.search
	clear(&f.matches)
	marker_destroy(&f.origin)
	f.count, f.selected, f.limited = 0, -1, false
	f.needs_full = true
}

@(private)
search_handle_output :: proc(s: ^Session) {
	f := &s.search
	if f.program == nil || f.problem != .None do return
	if grid_is_alternate(s) != f.alternate {
		search_handle_resize(s)
		return
	}
	if f.running do f.changed = true
	else if !base.run_once_scheduler_is_scheduled(&f.refresh) do base.run_once_scheduler_schedule(&f.refresh)
}

// Reflow and a change of the screen move everything.
@(private)
search_handle_resize :: proc(s: ^Session) {
	f := &s.search
	if f.program == nil do return
	scan_cancel(s)
	f.problem = .None
	forget_matches(s)
	f.alternate = grid_is_alternate(s)
	base.run_once_scheduler_schedule(&f.refresh) // restarts the delay while the user drags
	emit(s, Search_Changed{})
}

// ---------------------------------------------------------------------------------------------------------------------
// Scanning

@(private = "file")
scan_cancel :: proc(s: ^Session) {
	f := &s.search
	f.generation += 1
	f.running, f.changed = false, false
	base.clear_timeout(f.scan.timer)
	if f.scan.job != 0 do base.job_cancel(f.scan.job) // its batch is freed when it reports back
	batch_destroy(f.scan.batch)
	marker_destroy(&f.scan.origin)
	fresh := f.scan.fresh
	clear(&fresh)
	f.scan = {fresh = fresh}
}

@(private = "file")
scan_start :: proc(s: ^Session) {
	f := &s.search
	if f.program == nil || f.problem != .None do return
	scan_cancel(s)
	base.run_once_scheduler_cancel(&f.refresh)
	f.alternate = grid_is_alternate(s)
	scan := &f.scan
	old_origin, has_old := marker_line(f.origin)
	scan.is_update = has_old && !f.needs_full
	if !scan.is_update do forget_matches(s)
	f.needs_full = false

	base_row, _ := grid_logical_line(s, grid_base_row(s), MAX_LINE_ROWS)
	scan.origin = marker_create(s, base_row)
	scan.stop = old_origin - base_row
	scan.next = grid_total_rows(s) - 1 - base_row
	f.running = true
	if !scan.is_update {
		// Matches are shown while they come in.
		f.origin = marker_create(s, base_row)
	}
	scan_later(s)
}

@(private = "file")
scan_later :: proc(s: ^Session) {
	s.search.scan.timer = base.set_timeout(0, s, proc(data: rawptr) {
		session := cast(^Session)data
		session.search.scan.timer = 0
		scan_slice(session)
		dispatch_events(session)
	})
}

// Copies lines for some milliseconds and gives them to a job.
@(private = "file")
scan_slice :: proc(s: ^Session) {
	f := &s.search
	scan := &f.scan
	origin, ok := marker_line(scan.origin)
	if !ok { // cleared, or pushed out by a flood of output
		f.needs_full = true
		scan_start(s)
		return
	}
	if scan.batch == nil do scan.batch = batch_create(s)
	b := scan.batch
	b.limit = MATCH_LIMIT - len(scan.fresh)
	oldest := max(-origin, scan.stop) if scan.is_update else -origin
	total := grid_total_rows(s) - origin
	start := monotonic_ns()
	for len(b.units) < SLICE_UNITS && monotonic_ns() - start < SLICE_NS {
		if !scan.in_line {
			scan.next = min(scan.next, total - 1)
			if scan.next < oldest do break
			scan.line_last = scan.next
			scan.line_first = scan.next
			for scan.line_first > oldest && scan.line_last - scan.line_first < MAX_LINE_ROWS && grid_row_is_wrapped(s, origin + scan.line_first) {
				scan.line_first -= 1
			}
			scan.next = scan.line_first
			scan.in_line = true
			append(&b.lines, [2]int{len(b.units), len(b.units)})
		}
		copy_row(s, b, origin, scan.next, scan.next < scan.line_last)
		b.lines[len(b.lines) - 1][1] = len(b.units)
		scan.next += 1
		if scan.next > scan.line_last {
			scan.in_line = false
			scan.next = scan.line_first - 1
		}
	}
	if scan.in_line { // a very long line: read on before it is searched
		scan_later(s)
		return
	}
	scan.batch = nil
	scan.job = base.job_run(b, search_work, search_done)
}

@(private = "file")
copy_row :: proc(s: ^Session, b: ^Search_Batch, origin, y: int, continues: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	row, ok := grid_row_text(s, origin + y, context.temp_allocator)
	if !ok do return
	cols := len(row.starts) - 1
	count := max(row.content, wrap_column(row)) if continues else row.content
	for x in 0 ..< count {
		cell := Search_Cell{i32(y), u16(x), 1}
		if x + 1 < cols && row.starts[x + 1] == row.starts[x + 2] do cell.width = 2
		for r in row.text[row.starts[x]:row.starts[x + 1]] {
			units: [2]u16
			n := utf16.encode(units[:], {r})
			for unit in units[:n] {
				append(&b.units, unit)
				append(&b.cells, cell)
			}
		}
	}
}

// editor.wordSeparators, with the white space that WordCharacterClassifier adds.
@(private = "file")
is_word_unit :: proc(data: rawptr, unit: u16) -> bool {
	switch unit {
	case '`', '~', '!', '@', '#', '$', '%', '^', '&', '*', '(', ')', '-', '=', '+', '[', '{', ']', '}', '\\', '|', ';', ':', '\'', '"', ',', '.', '<', '>', '/', '?', ' ', '\t':
		return false
	}
	return true
}

// On a pool thread.
@(private = "file")
search_work :: proc(data: rawptr, job: ^base.Job) {
	b := cast(^Search_Batch)data
	matcher: regex.Matcher
	regex.matcher_init(&matcher, runtime.heap_allocator())
	defer regex.matcher_destroy(&matcher)
	matcher.cancel = &job.cancelled
	separators := regex.Word_Separators{nil, is_word_unit}
	filter: regex.Match_Filter
	if b.whole_word do filter = regex.word_separators_filter(&separators)

	for line in b.lines {
		if len(b.found) >= b.limit do return
		searcher: regex.Searcher
		regex.searcher_init(&searcher, b.program.program, &matcher, filter)
		text := regex.input(b.units[line[0]:line[1]])
		first := len(b.found)
		for {
			match, status := regex.searcher_next(&searcher, text)
			if status != .Match {
				b.status = status
				break
			}
			capture := match.captures[0]
			if capture.end == capture.start do continue // nothing to show
			start := b.cells[line[0] + capture.start]
			end := b.cells[line[0] + capture.end - 1]
			append(&b.found, Range{{int(start.x), int(start.y)}, {int(end.x + end.width) - 1, int(end.y)}})
		}
		// Within a line they were found from left to right.
		for i, j := first, len(b.found) - 1; i < j; i, j = i + 1, j - 1 do b.found[i], b.found[j] = b.found[j], b.found[i]
		if b.status != .No_Match do return
	}
}

@(private = "file")
search_done :: proc(data: rawptr, cancelled: bool) {
	b := cast(^Search_Batch)data
	defer batch_destroy(b)
	s := b.wake.session
	if s == nil || cancelled || b.generation != s.search.generation do return
	f := &s.search
	scan := &f.scan
	scan.job = 0
	target := &scan.fresh if scan.is_update else &f.matches
	append(target, ..b.found[:])
	if !scan.is_update {
		append(&scan.fresh, ..b.found[:]) // counts towards the limit
		f.count = len(f.matches)
	}
	if len(b.found) > 0 {
		emit(s, Search_Changed{})
		request_frame(s)
	}

	finished := len(b.lines) == 0
	switch b.status {
	case .No_Match, .Match:
	case .Budget_Exceeded, .Out_Of_Memory:
		f.problem = .Too_Complex
		finished = true
	case .Cancelled:
		finished = true
	}
	if len(scan.fresh) >= MATCH_LIMIT {
		f.limited = true
		finished = true
	}
	if finished do scan_finish(s)
	else do scan_later(s)
	select_wanted(s)
	dispatch_events(s)
}

@(private = "file")
scan_finish :: proc(s: ^Session) {
	f := &s.search
	scan := &f.scan
	origin, has_origin := marker_line(scan.origin)
	old_origin, has_old := marker_line(f.origin)
	if scan.is_update && has_origin && has_old {
		shift := old_origin - origin // from rows relative to the old origin to rows relative to the new one
		selected: Maybe(Range)
		if f.selected >= 0 && f.selected < len(f.matches) do selected = shifted(f.matches[f.selected], shift)
		// The old matches in the scrollback follow.
		for match in f.matches {
			if match.start.y >= 0 do continue
			if len(scan.fresh) >= MATCH_LIMIT do break
			append(&scan.fresh, shifted(match, shift))
		}
		f.limited = len(scan.fresh) >= MATCH_LIMIT
		f.matches, scan.fresh = scan.fresh, f.matches
		marker_destroy(&f.origin)
		f.origin, scan.origin = scan.origin, {}
		f.selected = -1
		if wanted, ok := selected.?; ok do for match, i in f.matches do if match == wanted {
			f.selected = i
			break
		}
		f.count = len(f.matches)
	} else if scan.is_update {
		f.needs_full, f.changed = true, true
	}
	again := f.changed && f.problem == .None
	scan_cancel(s)
	if again do base.run_once_scheduler_schedule(&f.refresh)
	emit(s, Search_Changed{})
	request_frame(s)
}

@(private = "file")
shifted :: proc(r: Range, rows: int) -> Range {
	return {{r.start.x, r.start.y + rows}, {r.end.x, r.end.y + rows}}
}

// ---------------------------------------------------------------------------------------------------------------------
// Results

// Row to add to the matches, without the matches that left the scrollback. Not ok when all of them did.
@(private = "file")
current_origin :: proc(s: ^Session) -> (origin: int, ok: bool) {
	f := &s.search
	if grid_is_alternate(s) != f.alternate do return
	origin = marker_line(f.origin) or_return
	for len(f.matches) > 0 && f.matches[len(f.matches) - 1].start.y + origin < 0 do pop(&f.matches)
	f.count = len(f.matches)
	if f.selected >= f.count do f.selected = -1
	return origin, true
}

// Selects the next match in a direction, wrapping around, and scrolls to it. False = no match, or not yet: while the
// search is running the selection may follow later, with Search_Changed.
session_search_next :: proc(s: ^Session, direction: Search_Direction) -> bool {
	s.search.wanted = direction
	selected := select_wanted(s)
	dispatch_events(s)
	return selected
}

@(private = "file")
select_wanted :: proc(s: ^Session) -> bool {
	f := &s.search
	direction := f.wanted.? or_return
	origin, ok := current_origin(s)
	waiting := f.running || base.run_once_scheduler_is_scheduled(&f.refresh)
	if !ok || len(f.matches) == 0 {
		if !waiting do f.wanted = nil
		return false
	}
	selected := f.selected
	if selected < 0 {
		// Begin with the match nearest to the bottom of the viewport.
		bar := session_scroll_position(s)
		for match, i in f.matches do if match.start.y + origin < bar.offset + bar.rows {
			selected = i
			break
		}
		if selected < 0 {
			if f.running do return false
			selected = 0
		}
	} else {
		selected += 1 if direction == .Up else -1
		if selected < 0 || selected >= len(f.matches) {
			// Older matches may still come, and the way around leads to the oldest.
			if f.running && !f.scan.is_update do return false
			selected = (selected + len(f.matches)) % len(f.matches)
		}
	}
	f.wanted = nil
	f.selected = selected
	reveal_row(s, f.matches[selected].start.y + origin)
	emit(s, Search_Changed{})
	request_frame(s)
	return true
}

Search_Span :: struct {
	y:              int, // viewport row
	start_x, end_x: int, // end_x is included
	is_selected:    bool,
}

// Highlights inside the viewport, one entry for each row of a match. Temporary memory.
session_search_rows :: proc(s: ^Session, allocator := context.temp_allocator) -> []Search_Span {
	out := make([dynamic]Search_Span, allocator)
	origin, ok := current_origin(s)
	if !ok do return out[:]
	top := grid_viewport_row(s)
	for match, i in s.search.matches {
		r := shifted(match, origin)
		if r.end.y < top do break // newest first
		for y in max(r.start.y, top) ..= min(r.end.y, top + s.rows - 1) {
			append(&out, Search_Span {
				y - top,
				r.start.x if y == r.start.y else 0,
				r.end.x if y == r.end.y else s.cols - 1,
				i == s.search.selected,
			})
		}
	}
	return out[:]
}

// Rows of all matches for marks on the scrollbar, newest first. The caller owns the array.
session_search_match_rows :: proc(s: ^Session, allocator := context.allocator) -> []int {
	origin, ok := current_origin(s)
	if !ok do return nil
	out := make([]int, len(s.search.matches), allocator)
	for &row, i in out do row = s.search.matches[i].start.y + origin
	return out
}
