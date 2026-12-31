// Ported from pierre/packages/highlights/{src/live.wat,lib/live.ts} (Apache-2.0)
// Incremental tokens for a document under edit. Lines and columns are 0-based, columns in UTF-16 units.
//
// The tokenizer keeps no text. It asks a Text_Source for a line when it reaches it, so the model may be
// a piece tree, and a worker may read an immutable snapshot of it. All calls on one tokenizer come from
// one thread at a time; different tokenizers are independent.
package highlights

import "core:mem"
import "core:slice"
import "core:time"

Text_Source :: struct {
	data: rawptr,
	// The next piece of `line` from the UTF-16 offset `offset`, terminator included; empty at the end of the
	// line. It stays valid until the next call. Pieces may split surrogate pairs.
	read: proc(data: rawptr, line, offset: int) -> []u16,
}

// Replaces a range of the document before the batch with `text`.
Text_Edit :: struct {
	start_line, start_column: int,
	end_line, end_column:     int,
	text:                     []u16,
}

// Lines [from, to).
Line_Range :: struct {
	from, to: int,
}

Edit_Error :: enum {
	None,
	Out_Of_Bounds, // a range is reversed or outside the document
	Overlap, // two edits cover the same text
	Line_Count_Mismatch, // the given line count cannot result from the edits
}

Run_Options :: struct {
	budget:     time.Duration, // stop after about this long; 0 finishes all the work
	until_line: int, // do not start lines from this one on; 0 has no limit
}

Run_Result :: struct {
	// Lines whose runs changed, ascending. Valid until the next call on the tokenizer.
	changed: []Line_Range,
	done:    bool, // no line is pending
}

Live_Tokenizer :: struct {
	lexer:           Lexer,
	language:        Language_Id,
	version:         i64, // the caller's document version, from the last reset or edit
	// Lines this long or longer get no runs. Their state still advances, so later lines are right. 0: no limit.
	max_line_length: int,

	// A gap buffer: `line_count` lines, with the free slots before line `gap`.
	lines:           []Line,
	line_count:      int,
	gap:             int,
	states:          State_Store,

	// Work left: `ranges` from `range` on, in document order. The current one is being run at `cursor`.
	ranges:          [dynamic]Dirty_Range,
	range:           int,
	cursor:          int,
	incoming:        i32, // state before the cursor line
	machine:         i32, // state the lexer holds, or STATE_UNKNOWN

	// The line in progress, when its work was cut by the budget.
	phase:           Line_Phase,
	outgoing:        i32,
	record:          int,
	byte:            int,
	column:          u32,
	content_size:    int, // UTF-8 bytes without the terminator
	runs:            [dynamic]Token_Run,

	changed:         [dynamic]Line_Range,
	state_bytes:     [dynamic]u8,
	allocator:       mem.Allocator,
}

@(private)
Line :: struct {
	runs:  []Token_Run,
	state: i32, // state after the line
	fresh: bool, // new text since the runs were computed
}

@(private)
Line_Phase :: enum u8 {
	Start,
	Lex,
	Convert,
}

// Lines [from, to) to run. Past `to` the run goes on until a line's state is what it was before.
@(private)
Dirty_Range :: struct {
	from, to: int,
	old_to:   int, // `to` before the edits, used while a batch is applied
}

// A slice of a long line's work: source bytes lexed or converted between two looks at the clock.
@(private = "file")
WORK :: 4096

live_tokenizer_create :: proc(allocator := context.allocator) -> ^Live_Tokenizer {
	t := new(Live_Tokenizer, allocator)
	t.allocator = allocator
	lexer_init(&t.lexer, allocator)
	state_store_init(&t.states, allocator)
	t.ranges.allocator = allocator
	t.runs.allocator = allocator
	t.changed.allocator = allocator
	t.state_bytes.allocator = allocator
	return t
}

live_tokenizer_destroy :: proc(t: ^Live_Tokenizer) {
	if t == nil do return
	for i in 0 ..< t.line_count do delete(live_line(t, i).runs, t.allocator)
	delete(t.lines, t.allocator)
	lexer_deinit(&t.lexer)
	state_store_destroy(&t.states)
	delete(t.ranges)
	delete(t.runs)
	delete(t.changed)
	delete(t.state_bytes)
	free(t, t.allocator)
}

// Starts a document, or a new language for the same one. Every line is pending and has no runs.
live_tokenizer_reset :: proc(t: ^Live_Tokenizer, language: Language_Id, line_count: int, version: i64 = 0) {
	live_cancel_line(t)
	for i in 0 ..< t.line_count do delete(live_line(t, i).runs, t.allocator)
	state_store_clear(&t.states)
	count := max(line_count, 1)
	if len(t.lines) < count || len(t.lines) > count * 4 + 1024 {
		delete(t.lines, t.allocator)
		t.lines = make([]Line, count + 64, t.allocator)
	}
	for &line in t.lines[:count] do line = {state = STATE_UNKNOWN, fresh = true}
	t.line_count, t.gap = count, count
	t.language = language
	t.version = version
	clear(&t.changed)
	clear(&t.ranges)
	append(&t.ranges, Dirty_Range{0, count, count})
	t.machine = STATE_UNKNOWN
	live_enter_range(t, 0)
}

// Moves lines and marks the edited ones as pending. `line_count` is the document's after the edits.
// The edits all refer to the document before the batch, as in a Monaco change event, in any order.
// Nothing is tokenized here: edited lines have no runs and the others keep theirs until `run` gets there.
// On an error nothing changes.
live_tokenizer_apply_edits :: proc(t: ^Live_Tokenizer, edits: []Text_Edit, line_count: int, version: i64 = 0) -> Edit_Error {
	splices, err := live_plan(t, edits, line_count)
	if err != nil do return err
	t.version = version
	if len(splices) == 0 do return nil
	live_cancel_line(t)
	clear(&t.changed)

	// The pending ranges before the splices move them. The interrupted one restarts at the cursor and
	// covers at least one line, which checks the state against the lines after it again.
	pending := make([dynamic]Dirty_Range, context.temp_allocator)
	if t.range < len(t.ranges) {
		append(&pending, Dirty_Range{from = t.cursor, to = max(t.ranges[t.range].to, t.cursor + 1)})
		append(&pending, ..t.ranges[t.range + 1:])
	}

	#reverse for s in splices do live_splice(t, s)

	clear(&t.ranges)
	shift, next := 0, 0
	for s in splices {
		// The parts of pending ranges before the splice keep the shift so far. The splice covers the
		// overlap, and a range reaching past it goes on after it.
		for next < len(pending) && pending[next].from <= s.last {
			live_add_range(t, pending[next].from, min(pending[next].to, s.first), shift, shift)
			if pending[next].to > s.last + 1 {
				pending[next].from = s.last + 1
				break
			}
			next += 1
		}
		after := shift + s.count - (s.last + 1 - s.first)
		live_add_range(t, s.first, s.last + 1, shift, after)
		shift = after
	}
	for r in pending[next:] do live_add_range(t, r.from, r.to, shift, shift)
	t.machine = STATE_UNKNOWN
	live_enter_range(t, 0)
	return nil
}

// Tokenizes pending lines in document order, at least a part of one per call. `source` must present the
// document of the last reset or edit; a long line may take several calls and is read once.
live_tokenizer_run :: proc(t: ^Live_Tokenizer, source: Text_Source, options: Run_Options = {}) -> Run_Result {
	clear(&t.changed)
	start := time.tick_now()
	for first := true; t.range < len(t.ranges); first = false {
		if options.until_line > 0 && t.cursor >= options.until_line do break
		if !first && options.budget > 0 && time.tick_since(start) >= options.budget do break
		if live_run_line(t, source, WORK if options.budget > 0 else 0) do live_advance(t)
	}
	return {t.changed[:], t.range >= len(t.ranges)}
}

live_tokenizer_line_count :: proc(t: ^Live_Tokenizer) -> int {
	return t.line_count
}

// The runs of a line, as of its last run. Valid until the next call that changes the tokenizer.
live_tokenizer_line :: proc(t: ^Live_Tokenizer, line: int) -> []Token_Run {
	if line < 0 || line >= t.line_count do return nil
	return live_line(t, line).runs
}

// The first line whose runs may be out of date, or the line count.
live_tokenizer_pending_from :: proc(t: ^Live_Tokenizer) -> int {
	return t.cursor if t.range < len(t.ranges) else t.line_count
}

// Copies the runs of lines, to hand them to another thread. `lines` of the result follows the order of
// `ranges`. The caller owns the result.
live_tokenizer_copy :: proc(t: ^Live_Tokenizer, ranges: []Line_Range, allocator := context.allocator) -> Line_Tokens {
	run_count, count := 0, 0
	for r in ranges {
		for i in r.from ..< r.to {
			run_count += len(live_tokenizer_line(t, i))
			count += 1
		}
	}
	result := Line_Tokens{make([]Token_Run, run_count, allocator), make([]u32, count, allocator)}
	at, line := 0, 0
	for r in ranges {
		for i in r.from ..< r.to {
			at += copy(result.runs[at:], live_tokenizer_line(t, i))
			result.lines[line] = u32(at)
			line += 1
		}
	}
	return result
}

// --- lines ---

@(private = "file")
live_line :: proc(t: ^Live_Tokenizer, i: int) -> ^Line {
	return &t.lines[i if i < t.gap else i + len(t.lines) - t.line_count]
}

// Old lines [first, last] become `count` lines.
@(private = "file")
Splice :: struct {
	first, last, count: int,
}

// Sorts and checks the edits and turns them into splices of whole lines, joining those that share a line.
@(private = "file")
live_plan :: proc(t: ^Live_Tokenizer, edits: []Text_Edit, line_count: int) -> (splices: [dynamic]Splice, err: Edit_Error) {
	splices.allocator = context.temp_allocator
	sorted := slice.clone(edits, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: Text_Edit) -> bool {
		return a.start_line < b.start_line || a.start_line == b.start_line && a.start_column < b.start_column
	})
	delta := 0
	for e, i in sorted {
		if e.start_line < 0 || e.start_column < 0 || e.end_column < 0 || e.end_line >= t.line_count do return nil, .Out_Of_Bounds
		if e.end_line < e.start_line || e.end_line == e.start_line && e.end_column < e.start_column do return nil, .Out_Of_Bounds
		if i > 0 {
			before := sorted[i - 1]
			if e.start_line < before.end_line || e.start_line == before.end_line && e.start_column < before.end_column {
				return nil, .Overlap
			}
		}
		if e.start_line == e.end_line && e.start_column == e.end_column && len(e.text) == 0 do continue
		breaks := line_breaks(e.text)
		delta += breaks - (e.end_line - e.start_line)
		if n := len(splices); n > 0 && splices[n - 1].last == e.start_line {
			splices[n - 1].last = e.end_line
			splices[n - 1].count += breaks
		} else {
			append(&splices, Splice{e.start_line, e.end_line, breaks + 1})
		}
	}
	// A CR and an LF that an edit brings together end one line, not two, which the edits alone do not
	// show. The line count does. Then one splice covers the batch and the lines next to it.
	if t.line_count + delta != line_count {
		if len(splices) == 0 do return nil, .Line_Count_Mismatch
		all := Splice {
			first = max(splices[0].first - 1, 0),
			last  = min(splices[len(splices) - 1].last + 1, t.line_count - 1),
		}
		all.count = all.last - all.first + 1 + line_count - t.line_count
		if all.count < 1 do return nil, .Line_Count_Mismatch
		clear(&splices)
		append(&splices, all)
	}
	return splices, nil
}

@(private = "file")
line_breaks :: proc(text: []u16) -> int {
	n := 0
	for c, i in text {
		if c == '\n' || c == '\r' && !(i + 1 < len(text) && text[i + 1] == '\n') do n += 1
	}
	return n
}

@(private = "file")
live_splice :: proc(t: ^Live_Tokenizer, s: Splice) {
	// The last new line takes over the state of the last old one: an edit that leaves the state alone
	// then converges on the edited line itself.
	inherited := live_line(t, s.last).state
	for i in s.first ..= s.last {
		line := live_line(t, i)
		delete(line.runs, t.allocator)
		if i < s.last do state_release(&t.states, line.state)
	}
	if old := s.last + 1 - s.first; s.count != old {
		live_reserve(t, s.count)
		live_move_gap(t, s.first)
		t.line_count += s.count - old
		t.gap = s.first + s.count
	}
	for i in s.first ..< s.first + s.count do live_line(t, i)^ = {state = STATE_UNKNOWN, fresh = true}
	live_line(t, s.first + s.count - 1).state = inherited
}

@(private = "file")
live_reserve :: proc(t: ^Live_Tokenizer, extra: int) {
	if len(t.lines) - t.line_count >= extra do return
	lines := make([]Line, (t.line_count + extra) * 3 / 2 + 64, t.allocator)
	copy(lines, t.lines[:t.gap])
	tail := t.line_count - t.gap
	copy(lines[len(lines) - tail:], t.lines[len(t.lines) - tail:])
	delete(t.lines, t.allocator)
	t.lines = lines
}

@(private = "file")
live_move_gap :: proc(t: ^Live_Tokenizer, to: int) {
	free_slots := len(t.lines) - t.line_count
	if to < t.gap {
		copy(t.lines[to + free_slots:], t.lines[to:t.gap])
	} else {
		copy(t.lines[t.gap:], t.lines[t.gap + free_slots:to + free_slots])
	}
	t.gap = to
}

// Adds old lines [from, to) with the shifts of their two ends, joining the previous range if they touch.
@(private = "file")
live_add_range :: proc(t: ^Live_Tokenizer, from, to, shift_from, shift_to: int) {
	if from >= to do return
	if n := len(t.ranges); n > 0 && from <= t.ranges[n - 1].old_to {
		last := &t.ranges[n - 1]
		last.old_to = max(last.old_to, to)
		last.to = max(last.to, to + shift_to)
		return
	}
	append(&t.ranges, Dirty_Range{from + shift_from, to + shift_to, to})
}

@(private = "file")
live_enter_range :: proc(t: ^Live_Tokenizer, range: int) {
	t.range = range
	t.cursor = t.ranges[range].from
	t.incoming = live_line(t, t.cursor - 1).state if t.cursor > 0 else STATE_NONE
}

// --- running a line ---

@(private = "file")
live_cancel_line :: proc(t: ^Live_Tokenizer) {
	state_release(&t.states, t.outgoing)
	t.outgoing = STATE_NONE
	t.phase = .Start
	t.lexer.live_suspended = false
	t.lexer.live_entering = false
	t.lexer.live_limit = NONE
}

// Tokenizes the cursor line. With `work` it stops after about that many bytes and returns false; the next
// call goes on. When it returns true, `outgoing` is the state after the line and `runs` its runs.
@(private = "file")
live_run_line :: proc(t: ^Live_Tokenizer, source: Text_Source, work: int) -> bool {
	h := &t.lexer
	reset := false
	if t.phase == .Start {
		reset = t.cursor == 0
		if !reset && t.machine != t.incoming do state_restore(h, state_bytes(&t.states, t.incoming))
		t.machine = STATE_UNKNOWN
		live_read_line(t, source)
		h.language = t.language
		chunk_begin(h, reset)
		t.phase = .Lex
	}
	if t.phase == .Lex {
		if work > 0 do h.live_limit = h.ptr + u32(work)
		stream_chunk(h, t.language, reset)
		h.live_limit = NONE
		if h.live_suspended do return false
		chunk_end(h)

		state_capture(h, &t.state_bytes)
		// Most lines leave the state as it was: compare with it before hashing.
		if t.cursor > 0 && string(state_bytes(&t.states, t.incoming)) == string(t.state_bytes[:]) {
			t.outgoing = t.incoming
			state_retain(&t.states, t.outgoing)
		} else {
			t.outgoing = state_intern(&t.states, t.state_bytes[:])
		}
		t.machine = t.outgoing
		clear(&t.runs)
		t.record, t.byte, t.column = 0, 0, 0
		t.phase = .Convert
		if work > 0 do return false
	}

	// Byte offsets to UTF-16 columns. A record that ends inside a code point takes all of it.
	source_bytes := h.src[INPUT:][:t.content_size]
	left := work if work > 0 else max(int)
	for t.record < len(h.records) {
		if left <= 0 do return false
		record := h.records[t.record]
		end := min(int(record.end), t.content_size)
		if end > t.byte {
			stop := end if end - t.byte <= left else t.byte + left
			for stop < t.content_size && source_bytes[stop] & 0xc0 == 0x80 do stop += 1
			t.column += utf16_length(source_bytes[t.byte:stop])
			left -= stop - t.byte
			t.byte = stop
			if stop < end do return false
			line_add_run(&t.runs, 0, t.column, record)
		}
		t.record += 1
		left -= 1
	}
	t.phase = .Start
	return true
}

// Copies the cursor line into the lexer as UTF-8. Lexers see CRLF or LF; a CR alone reads as LF.
@(private = "file")
live_read_line :: proc(t: ^Live_Tokenizer, source: Text_Source) {
	h := &t.lexer
	input_begin(h)
	pending: u16
	offset := 0
	for {
		piece := source.read(source.data, t.cursor, offset)
		if len(piece) == 0 do break
		input_append_utf16(h, piece, &pending)
		offset += len(piece)
	}
	size := input_end(h, pending)
	text := h.src[INPUT:][:size]
	switch {
	case size >= 2 && text[size - 2] == '\r' && text[size - 1] == '\n':
		t.content_size = size - 2
	case size >= 1 && text[size - 1] == '\r':
		text[size - 1] = '\n'
		t.content_size = size - 1
	case size >= 1 && text[size - 1] == '\n':
		t.content_size = size - 1
	case:
		t.content_size = size
	}
}

// Stores the finished cursor line and moves to the next line that needs work.
@(private = "file")
live_advance :: proc(t: ^Live_Tokenizer) {
	line := live_line(t, t.cursor)
	before := line.state
	after := t.outgoing
	t.outgoing = STATE_NONE

	runs := t.runs[:]
	if t.max_line_length > 0 && int(t.column) >= t.max_line_length do runs = nil
	if line.fresh || !slice.equal(line.runs, runs) {
		if len(line.runs) != len(runs) {
			delete(line.runs, t.allocator)
			line.runs = make([]Token_Run, len(runs), t.allocator) if len(runs) > 0 else nil
		}
		copy(line.runs, runs)
		if n := len(t.changed); n > 0 && t.changed[n - 1].to == t.cursor {
			t.changed[n - 1].to += 1
		} else {
			append(&t.changed, Line_Range{t.cursor, t.cursor + 1})
		}
	}
	line.fresh = false
	line.state = after
	converged := before == after
	state_release(&t.states, before)

	t.incoming = after
	t.cursor += 1
	for t.range + 1 < len(t.ranges) && t.cursor >= t.ranges[t.range + 1].from {
		t.ranges[t.range + 1].to = max(t.ranges[t.range + 1].to, t.ranges[t.range].to)
		t.range += 1
	}
	if t.cursor >= t.line_count {
		t.range = len(t.ranges)
	} else if converged && t.cursor >= t.ranges[t.range].to {
		if t.range + 1 < len(t.ranges) {
			live_enter_range(t, t.range + 1)
		} else {
			t.range = len(t.ranges)
		}
	}
}
