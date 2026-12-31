// Ported from pierre/packages/diffs/src/search/codeViewSearch.ts (Apache-2.0)
// Searches the items of a code view for one query, a slice of time at a time.
package diffs

import "base:runtime"
import "core:time"

// Amortize clock reads over enough text that they cost less than line matching.
CODE_VIEW_SEARCH_CLOCK_CHECK_CHARACTERS :: 65_536
// How far ahead a walk looks for `\r` in one go.
CODE_VIEW_SEARCH_CARRIAGE_RETURN_LOOKAHEAD :: 65_536

Code_View_Search_Match :: struct {
	item_id:         string, // borrowed from the code view, which keeps ids for its whole life
	item_type:       Code_View_Item_Type,
	side:            Maybe(Selection_Side), // nil for files
	line_number:     int,
	line_index:      int,
	start_character: int,
	end_character:   int,
	cut_off:         bool, // stands for the hidden part of a long line; shown on the line's expand button
}

// Lines that were expanded, by line number.
Expanded_Line_Sets :: [Selection_Side]^map[int]struct {}

// What the scan needs to know about an item's cut-off lines.
Search_Line_Cuts :: struct {
	cut_length:     int, // INFINITE_LINES: nothing is cut
	expanded_lines: Expanded_Line_Sets, // borrowed, may be nil
}

Code_View_Search_Item :: struct {
	type:            Code_View_Item_Type,
	item_id:         string,
	file:            ^File_Contents, // .File
	file_diff:       ^File_Diff_Metadata, // .Diff
	diff_style:      Diff_Style,
	additions_only:  bool,
	cut_length:      int, // 0 or INFINITE_LINES: nothing is cut
	expanded_lines:  Expanded_Line_Sets,
}

Code_View_Search_Item_Provider :: struct {
	data: rawptr,
	call: proc(data: rawptr, position: int) -> Code_View_Search_Item,
}

// One line to search. A diff line still has its line ending when the query is plain text, which can never match one.
@(private = "file")
Search_Line :: struct {
	text:                 string16,
	side:                 Maybe(Selection_Side),
	line_number:          int,
	line_index:           int,
	// > 0 when the same text is also that line on the additions side, so its matches belong there too.
	addition_line_number: int,
	addition_line_index:  int,
}

// Walks one text line by line. Lines are found as they are read, so starting on a very large text costs nothing.
@(private = "file")
Text_Cursor :: struct {
	contents:        []u16,
	side:            Maybe(Selection_Side),
	next_start:      int, // where the next line starts
	ended:           bool, // the last line was read
	next_line:       int,
	line_feed:       int, // the next `\n` ahead; -1: none left, -2: not looked for
	carriage_return: int, // the next `\r` ahead, or -1
	checked_to:      int, // text before this was checked for `\r`
}

// Walks the rows of a diff. Keeps the side it stopped at, so a walk can stop between split columns.
@(private = "file")
Diff_Cursor :: struct {
	diff:           ^File_Diff_Metadata, // retained
	rows:           Diff_Row_Cursor,
	diff_style:     Diff_Style,
	additions_only: bool,
	regex:          bool, // a regular expression can match a line ending, so it gets lines without theirs
	next_side:      Selection_Side,
}

// The matches of one source line.
Code_View_Search_Line_Span :: struct {
	line_number: int,
	start_index: int,
	end_index:   int,
}

@(private = "file")
Item_Matches :: struct {
	matches:        [dynamic]Code_View_Search_Match,
	addition_lines: [dynamic]Code_View_Search_Line_Span,
	deletion_lines: [dynamic]Code_View_Search_Line_Span,
}

@(private = "file")
Item_Progress :: struct {
	position:    int,
	using found: Item_Matches,
	item:        Code_View_Search_Item, // file and diff retained
	text_cursor: Text_Cursor,
	diff_cursor: Diff_Cursor,
}

Code_View_Search_Match_Entry :: struct {
	position:    int,
	start_index: int, // of the item's first match in the joined results
	using found: Item_Matches,
}

// A run of positions, `end` excluded.
@(private = "file")
Position_Range :: struct {
	start, end: int,
}

// Searches ordered items for one query. An item's matches are shown once it is complete or the limit is reached. Joined
// results start with the starting item and continue at the first item after the last.
Code_View_Search_Scan :: struct {
	pattern:            Search_Pattern,
	has_pattern:        bool,
	whole_word:         bool,
	regex:              bool,
	limit:              int,
	item_count:         int,
	starting_index:     int,
	get_item:           Code_View_Search_Item_Provider,
	before_start:       [dynamic]Code_View_Search_Match_Entry,
	after_start:        [dynamic]Code_View_Search_Match_Entry,
	progress:           [dynamic]^Item_Progress, // partly searched items
	unsearched:         [dynamic]Position_Range, // in order
	match_count:        int,
	scanned_characters: int,
	deadline:           Maybe(time.Tick),
	joined:             [dynamic]Code_View_Search_Match,
	joined_valid:       bool,
	allocator:          runtime.Allocator,
}

// The caller owns it: code_view_search_scan_destroy. The provider's items are borrowed for the call and retained as needed.
code_view_search_scan_create :: proc(
	params: Search_Params,
	item_count: int,
	get_item: Code_View_Search_Item_Provider,
	limit := MAX_SEARCH_MATCHES,
	starting_index := 0,
	allocator := context.allocator,
) -> ^Code_View_Search_Scan {
	s := new(Code_View_Search_Scan, allocator)
	s.pattern, s.has_pattern = compile_search_query(params, allocator)
	s.whole_word, s.regex = params.whole_word, params.regex
	s.limit, s.item_count, s.starting_index, s.get_item = limit, item_count, starting_index, get_item
	s.allocator = allocator
	s.before_start.allocator = allocator
	s.after_start.allocator = allocator
	s.progress.allocator = allocator
	s.unsearched.allocator = allocator
	s.joined.allocator = allocator
	if item_count > 0 do append(&s.unsearched, Position_Range{0, item_count})
	return s
}

code_view_search_scan_destroy :: proc(s: ^Code_View_Search_Scan) {
	if s == nil do return
	clear_progress(s)
	for &e in s.before_start do delete_found(&e.found)
	for &e in s.after_start do delete_found(&e.found)
	delete(s.before_start)
	delete(s.after_start)
	delete(s.progress)
	delete(s.unsearched)
	delete(s.joined)
	search_pattern_destroy(&s.pattern)
	free(s, s.allocator)
}

code_view_search_scan_at_limit :: proc(s: ^Code_View_Search_Scan) -> bool {return s.match_count >= s.limit}

// Nothing is left to search, or the limit stopped the scan.
code_view_search_scan_finished :: proc(s: ^Code_View_Search_Scan) -> bool {
	return !s.has_pattern || s.match_count >= s.limit || len(s.unsearched) == 0
}

// Searches an item again after its text changed. What was found in it is dropped now.
code_view_search_scan_rescan_item :: proc(s: ^Code_View_Search_Scan, position: int) {
	drop_progress(s, position)
	drop_matches(s, position)
	mark_unsearched(s, position)
}

// Adds items at the end.
code_view_search_scan_add_items :: proc(s: ^Code_View_Search_Scan, count: int) {
	if n := len(s.unsearched); n > 0 && s.unsearched[n - 1].end == s.item_count do s.unsearched[n - 1].end += count
	else if count > 0 do append(&s.unsearched, Position_Range{s.item_count, s.item_count + count})
	s.item_count += count
}

// Takes an item out. Every later item moves down one position.
code_view_search_scan_remove_item :: proc(s: ^Code_View_Search_Scan, position: int) {
	drop_matches(s, position)
	drop_progress(s, position)
	for p in s.progress do if p.position > position do p.position -= 1
	for entries in ([2]^[dynamic]Code_View_Search_Match_Entry{&s.before_start, &s.after_start}) {
		for i in find_entry(entries[:], position + 1) ..< len(entries) do entries[i].position -= 1
	}
	first := find_unsearched(s, position)
	for i in first ..< len(s.unsearched) {
		if s.unsearched[i].start > position do s.unsearched[i].start -= 1
		s.unsearched[i].end -= 1
	}
	if first < len(s.unsearched) && s.unsearched[first].start == s.unsearched[first].end do ordered_remove(&s.unsearched, first)
	if position < s.starting_index do s.starting_index -= 1
	s.item_count -= 1
}

// Works until all items are done, the limit is reached or the budget (ms) runs out. Takes the first unfinished item at or
// after `from`, wrapping around, and carries on where that item was left. Returns true when there are new matches to show
// or the scan finished.
code_view_search_scan_advance :: proc(s: ^Code_View_Search_Scan, budget_ms: Maybe(f64) = nil, from: Maybe(int) = nil) -> (changed: bool) {
	if code_view_search_scan_finished(s) do return false
	first := from.? or_else s.starting_index
	s.deadline = nil
	if budget, limited := budget_ms.?; limited do s.deadline = time.tick_add(time.tick_now(), time.Duration(budget * f64(time.Millisecond)))
	s.scanned_characters = 0
	for !code_view_search_scan_finished(s) {
		position := next_position(s, first)
		p: ^Item_Progress
		at := -1
		for candidate, i in s.progress do if candidate.position == position do p, at = candidate, i
		if p == nil {
			if drop_matches(s, position) do changed = true
			p = prepare_item(s, position)
			at = len(s.progress)
			append(&s.progress, p)
		}
		completed := walk_item(s, p)
		at_limit := code_view_search_scan_at_limit(s)
		if !completed && !at_limit do return changed
		if len(p.matches) > 0 {
			record_matches(s, p)
			changed = true
		}
		unordered_remove(&s.progress, at)
		p.found = {}
		free_progress(s, p)
		if completed do mark_searched(s, position)
		// Matches of items set aside count toward the limit but are not shown. They are given back, and those items start over.
		if at_limit {
			for pending in s.progress do s.match_count -= len(pending.matches)
			clear_progress(s)
		}
	}
	return true
}

// The matches found so far, from the starting item on, the items before it last. Searching on then only adds to the end, so
// matches keep their numbers. Borrowed until the scan changes.
code_view_search_scan_matches :: proc(s: ^Code_View_Search_Scan) -> []Code_View_Search_Match {
	if s.joined_valid do return s.joined[:]
	clear(&s.joined)
	for entries in ([2][]Code_View_Search_Match_Entry{s.after_start[:], s.before_start[:]}) do for &entry in entries {
		entry.start_index = len(s.joined)
		append(&s.joined, ..entry.matches[:])
	}
	s.joined_valid = true
	return s.joined[:]
}

// A match's index in the joined list.
code_view_search_scan_match_index :: proc(s: ^Code_View_Search_Scan, position: int, match: Code_View_Search_Match) -> (index: int, ok: bool) {
	code_view_search_scan_matches(s)
	entry := get_entry(s, position)
	if entry == nil do return
	at := find_item_match(entry, match.line_number, match.start_character, match.side.? or_else .Additions) or_return
	if !code_view_search_matches_equal(entry.matches[at], match) do return
	return entry.start_index + at, true
}

// The first matched item at or after a position, or nil. Borrowed until the scan changes.
code_view_search_scan_first_entry_at_or_after :: proc(s: ^Code_View_Search_Scan, position: int) -> ^Code_View_Search_Match_Entry {
	entries := entries_for(s, position)
	if at := find_entry(entries[:], position); at < len(entries) do return &entries[at]
	return position < s.starting_index && len(s.after_start) > 0 ? &s.after_start[0] : nil
}

// Whether any item from `start` up to `end` (excluded) is unsearched.
code_view_search_scan_has_pending_items :: proc(s: ^Code_View_Search_Scan, start, end: int) -> bool {
	at := find_unsearched(s, start)
	return !code_view_search_scan_finished(s) && at < len(s.unsearched) && max(start, s.unsearched[at].start) < end
}

code_view_search_scan_is_item_pending :: proc(s: ^Code_View_Search_Scan, position: int) -> bool {
	at := find_unsearched(s, position)
	return !code_view_search_scan_finished(s) && at < len(s.unsearched) && s.unsearched[at].start <= position
}

// Borrowed until the scan changes.
code_view_search_scan_item_matches :: proc(s: ^Code_View_Search_Scan, position: int) -> []Code_View_Search_Match {
	entry := get_entry(s, position)
	return entry == nil ? nil : entry.matches[:]
}

// The matches of one source line, an index range into code_view_search_scan_item_matches.
code_view_search_scan_line_matches :: proc(s: ^Code_View_Search_Scan, position, line_number: int, side := Selection_Side.Additions) -> (span: Code_View_Search_Line_Span, ok: bool) {
	entry := get_entry(s, position)
	if entry == nil do return
	lines := side == .Deletions ? entry.deletion_lines[:] : entry.addition_lines[:]
	at := find_line(lines, line_number)
	if at >= len(lines) || lines[at].line_number != line_number do return
	return lines[at], true
}

// The first match at or after a source line and character.
code_view_search_scan_first_match_at_or_after :: proc(s: ^Code_View_Search_Scan, position, line_number, character: int, side := Selection_Side.Additions) -> (match: Code_View_Search_Match, ok: bool) {
	entry := get_entry(s, position)
	if entry == nil do return
	at := find_item_match(entry, line_number, character, side) or_return
	return entry.matches[at], true
}

code_view_search_matches_equal :: proc(a, b: Code_View_Search_Match) -> bool {
	return a.item_id == b.item_id && a.item_type == b.item_type && a.side == b.side && a.line_number == b.line_number &&
		a.line_index == b.line_index && a.start_character == b.start_character && a.end_character == b.end_character
}

optional_code_view_search_matches_equal :: proc(a, b: Maybe(Code_View_Search_Match)) -> bool {
	x, has_x := a.?
	y, has_y := b.?
	return has_x == has_y && (!has_x || code_view_search_matches_equal(x, y))
}

// ---- positions ----

@(private = "file")
entries_for :: proc(s: ^Code_View_Search_Scan, position: int) -> ^[dynamic]Code_View_Search_Match_Entry {
	return position < s.starting_index ? &s.before_start : &s.after_start
}

// Where an item's matches belong in a sorted run.
@(private = "file")
find_entry :: proc(entries: []Code_View_Search_Match_Entry, position: int) -> int {
	if len(entries) == 0 || entries[len(entries) - 1].position < position do return len(entries)
	start, end := 0, len(entries)
	for start < end {
		middle := (start + end) / 2
		if entries[middle].position < position do start = middle + 1
		else do end = middle
	}
	return start
}

@(private = "file")
get_entry :: proc(s: ^Code_View_Search_Scan, position: int) -> ^Code_View_Search_Match_Entry {
	entries := entries_for(s, position)
	at := find_entry(entries[:], position)
	return at < len(entries) && entries[at].position == position ? &entries[at] : nil
}

@(private = "file")
find_line :: proc(lines: []Code_View_Search_Line_Span, line_number: int) -> int {
	start, end := 0, len(lines)
	for start < end {
		middle := (start + end) / 2
		if lines[middle].line_number < line_number do start = middle + 1
		else do end = middle
	}
	return start
}

// The first item-local match index at or after a source position.
@(private = "file")
find_item_match :: proc(entry: ^Code_View_Search_Match_Entry, line_number, character: int, side: Selection_Side) -> (index: int, ok: bool) {
	lines := side == .Deletions ? entry.deletion_lines[:] : entry.addition_lines[:]
	at := find_line(lines, line_number)
	if at >= len(lines) do return
	line := lines[at]
	if line.line_number > line_number do return line.start_index, true
	start, end := line.start_index, line.end_index
	for start < end {
		middle := (start + end) / 2
		if entry.matches[middle].start_character < character do start = middle + 1
		else do end = middle
	}
	if start < line.end_index do return start, true
	if at + 1 < len(lines) do return lines[at + 1].start_index, true
	return
}

// The first unsearched range that ends after a position.
@(private = "file")
find_unsearched :: proc(s: ^Code_View_Search_Scan, position: int) -> int {
	start, end := 0, len(s.unsearched)
	for start < end {
		middle := (start + end) / 2
		if s.unsearched[middle].end <= position do start = middle + 1
		else do end = middle
	}
	return start
}

@(private = "file")
next_position :: proc(s: ^Code_View_Search_Scan, from: int) -> int {
	at := find_unsearched(s, from)
	return at < len(s.unsearched) ? max(s.unsearched[at].start, from) : s.unsearched[0].start
}

@(private = "file")
mark_unsearched :: proc(s: ^Code_View_Search_Scan, position: int) {
	at := find_unsearched(s, position)
	has_next := at < len(s.unsearched)
	if has_next && s.unsearched[at].start <= position do return
	if at > 0 && s.unsearched[at - 1].end == position {
		s.unsearched[at - 1].end += 1
		if has_next && s.unsearched[at].start == s.unsearched[at - 1].end {
			s.unsearched[at - 1].end = s.unsearched[at].end
			ordered_remove(&s.unsearched, at)
		}
	} else if has_next && s.unsearched[at].start == position + 1 {
		s.unsearched[at].start -= 1
	} else do inject_at(&s.unsearched, at, Position_Range{position, position + 1})
}

@(private = "file")
mark_searched :: proc(s: ^Code_View_Search_Scan, position: int) {
	at := find_unsearched(s, position)
	range := &s.unsearched[at]
	if position == range.start {
		range.start += 1
		if range.start == range.end do ordered_remove(&s.unsearched, at)
	} else if position + 1 == range.end {
		range.end -= 1
	} else {
		rest := Position_Range{position + 1, range.end}
		range.end = position
		inject_at(&s.unsearched, at + 1, rest)
	}
}

// ---- found matches ----

@(private = "file")
delete_found :: proc(f: ^Item_Matches) {
	delete(f.matches)
	delete(f.addition_lines)
	delete(f.deletion_lines)
	f^ = {}
}

@(private = "file")
free_progress :: proc(s: ^Code_View_Search_Scan, p: ^Item_Progress) {
	delete_found(&p.found)
	file_contents_release(p.item.file)
	file_diff_release(p.item.file_diff)
	free(p, s.allocator)
}

@(private = "file")
clear_progress :: proc(s: ^Code_View_Search_Scan) {
	for p in s.progress do free_progress(s, p)
	clear(&s.progress)
}

@(private = "file")
drop_progress :: proc(s: ^Code_View_Search_Scan, position: int) {
	for p, i in s.progress do if p.position == position {
		s.match_count -= len(p.matches)
		unordered_remove(&s.progress, i)
		free_progress(s, p)
		return
	}
}

@(private = "file")
drop_matches :: proc(s: ^Code_View_Search_Scan, position: int) -> bool {
	entries := entries_for(s, position)
	at := find_entry(entries[:], position)
	if at >= len(entries) || entries[at].position != position do return false
	s.match_count -= len(entries[at].matches)
	delete_found(&entries[at].found)
	ordered_remove(entries, at)
	s.joined_valid = false
	return true
}

@(private = "file")
record_matches :: proc(s: ^Code_View_Search_Scan, p: ^Item_Progress) {
	entries := entries_for(s, p.position)
	inject_at(entries, find_entry(entries[:], p.position), Code_View_Search_Match_Entry{position = p.position, found = p.found})
	s.joined_valid = false
}

// ---- searching ----

@(private = "file")
prepare_item :: proc(s: ^Code_View_Search_Scan, position: int) -> ^Item_Progress {
	p := new(Item_Progress, s.allocator)
	p.position = position
	p.item = s.get_item.call(s.get_item.data, position)
	if p.item.cut_length <= 0 do p.item.cut_length = INFINITE_LINES
	file_contents_retain(p.item.file)
	file_diff_retain(p.item.file_diff)
	p.matches.allocator = s.allocator
	p.addition_lines.allocator = s.allocator
	p.deletion_lines.allocator = s.allocator
	if p.item.type == .File {
		p.text_cursor = {contents = transmute([]u16)p.item.file.contents, line_feed = -2, carriage_return = -1}
	} else {
		p.diff_cursor = {
			diff           = p.item.file_diff,
			diff_style     = p.item.diff_style,
			additions_only = p.item.additions_only,
			regex          = s.regex,
			rows           = diff_row_cursor_create({
				diff           = p.item.file_diff,
				diff_style     = p.item.diff_style == .Split ? .Split : .Unified,
				total_lines    = INFINITE_LINES,
				expanded_hunks = {all = true},
			}),
		}
	}
	return p
}

// True after the end was reached. A stopped walk resumes after the line it stopped at.
@(private = "file")
walk_item :: proc(s: ^Code_View_Search_Scan, p: ^Item_Progress) -> bool {
	if p.item.type == .Diff do return walk_diff(s, p)
	c := &p.text_cursor
	for !c.ended {
		text := read_line(c)
		c.next_line += 1
		if visit_line(s, p, {text = text, side = c.side, line_number = c.next_line, line_index = c.next_line - 1}) do return false
	}
	return true
}

// Reads a line without its ending and finds where the next one starts. A line ends at `\n`, `\r\n` or a lone `\r`.
@(private = "file")
read_line :: proc(c: ^Text_Cursor) -> string16 {
	start := c.next_start
	// Looked for again only once the last one found was passed, so no text is searched for `\n` twice.
	if c.line_feed == -2 || (c.line_feed != -1 && c.line_feed < start) do c.line_feed = index_unit(c.contents, '\n', start, len(c.contents))
	end := c.line_feed == -1 ? len(c.contents) : c.line_feed
	carriage_return := find_carriage_return(c, start, end)
	if carriage_return == -1 {
		if c.line_feed == -1 do c.ended = true
		else do c.next_start = c.line_feed + 1
		return string16(c.contents[start:end])
	}
	c.next_start = c.line_feed != -1 && carriage_return == end - 1 ? c.line_feed + 1 : carriage_return + 1
	return string16(c.contents[start:carriage_return])
}

@(private = "file")
find_carriage_return :: proc(c: ^Text_Cursor, start, end: int) -> int {
	if c.carriage_return < start && c.checked_to < end {
		from := max(c.checked_to, start)
		to := min(len(c.contents), max(end, from + CODE_VIEW_SEARCH_CARRIAGE_RETURN_LOOKAHEAD))
		c.carriage_return = index_unit(c.contents, '\r', from, to)
		c.checked_to = c.carriage_return == -1 ? to : c.carriage_return + 1
	}
	return c.carriage_return >= start && c.carriage_return < end ? c.carriage_return : -1
}

@(private = "file")
index_unit :: proc(text: []u16, unit: u16, from, to: int) -> int {
	for u, i in text[from:to] do if u == unit do return from + i
	return -1
}

@(private = "file")
walk_diff :: proc(s: ^Code_View_Search_Scan, p: ^Item_Progress) -> bool {
	c := &p.diff_cursor
	if c.next_side == .Additions {
		c.next_side = .Deletions
		if visit_addition(s, p) do return false
	}
	for diff_row_cursor_next(&c.rows) {
		if c.additions_only {
			if visit_addition(s, p) do return false
		} else if c.diff_style == .Unified {
			has_addition := c.rows.has_addition && diff_row_cursor_addition_line_index(&c.rows) < len(c.diff.addition_lines)
			if has_addition ? visit_addition(s, p) : visit_deletion(s, p) do return false
		} else {
			if c.rows.type != .Change && c.rows.has_deletion && c.rows.has_addition {
				// The two sides of an unchanged row hold the same text, so it is searched once for both.
				deletion, addition := diff_row_cursor_deletion_line_index(&c.rows), diff_row_cursor_addition_line_index(&c.rows)
				if deletion < len(c.diff.deletion_lines) && addition < len(c.diff.addition_lines) && c.diff.deletion_lines[deletion] == c.diff.addition_lines[addition] {
					line := Search_Line {
						text                 = line_text(c, c.diff.deletion_lines[deletion]),
						side                 = .Deletions,
						line_number          = diff_row_cursor_deletion_line_number(&c.rows),
						line_index           = deletion,
						addition_line_number = diff_row_cursor_addition_line_number(&c.rows),
						addition_line_index  = addition,
					}
					if visit_line(s, p, line) do return false
					continue
				}
			}
			c.next_side = .Additions
			if visit_deletion(s, p) do return false
			c.next_side = .Deletions
			if visit_addition(s, p) do return false
		}
	}
	return true
}

@(private = "file")
line_text :: proc(c: ^Diff_Cursor, text: string16) -> string16 {
	if !c.regex do return text
	end := len(text)
	for end > 0 && (text[end - 1] == '\n' || text[end - 1] == '\r') do end -= 1
	return text[:end]
}

@(private = "file")
visit_deletion :: proc(s: ^Code_View_Search_Scan, p: ^Item_Progress) -> bool {
	c := &p.diff_cursor
	if !c.rows.has_deletion do return false
	at := diff_row_cursor_deletion_line_index(&c.rows)
	if at >= len(c.diff.deletion_lines) do return false
	return visit_line(s, p, {text = line_text(c, c.diff.deletion_lines[at]), side = .Deletions, line_number = diff_row_cursor_deletion_line_number(&c.rows), line_index = at})
}

@(private = "file")
visit_addition :: proc(s: ^Code_View_Search_Scan, p: ^Item_Progress) -> bool {
	c := &p.diff_cursor
	if !c.rows.has_addition do return false
	at := diff_row_cursor_addition_line_index(&c.rows)
	if at >= len(c.diff.addition_lines) do return false
	return visit_line(s, p, {text = line_text(c, c.diff.addition_lines[at]), side = .Additions, line_number = diff_row_cursor_addition_line_number(&c.rows), line_index = at})
}

@(private = "file")
Line_Visit :: struct {
	scan:     ^Code_View_Search_Scan,
	progress: ^Item_Progress,
	line:     Search_Line,
	visible:  int, // units shown of a cut-off line
}

@(private = "file")
add_match :: proc(v: ^Line_Visit, start, end: int, cut_off := false) -> bool {
	append(&v.progress.matches, Code_View_Search_Match {
		item_id         = v.progress.item.item_id,
		item_type       = v.progress.item.type,
		side            = v.line.side,
		line_number     = v.line.line_number,
		line_index      = v.line.line_index,
		start_character = start,
		end_character   = end,
		cut_off         = cut_off,
	})
	v.scan.match_count += 1
	return v.scan.match_count >= v.scan.limit
}

// Searches one line. Returns true when the match limit or the time budget is reached.
@(private = "file")
visit_line :: proc(s: ^Code_View_Search_Scan, p: ^Item_Progress, line: Search_Line) -> bool {
	v := Line_Visit{s, p, line, -1}
	start_index := len(p.matches)
	side := line.side.? or_else .Additions
	if len(line.text) > p.item.cut_length {
		if visible, cut := cut_line_length(line.text, p.item.cut_length); cut {
			expanded := p.item.expanded_lines[side]
			if expanded == nil || line.line_number not_in expanded do v.visible = visible
		}
	}
	match_search_line(&s.pattern, line.text, s.whole_word, &v, proc(data: rawptr, start, end: int) -> bool {
		v := (^Line_Visit)(data)
		if v.visible < 0 || end <= v.visible do return add_match(v, start, end)
		// The first match past the visible part stands for all of it.
		add_match(v, start, end, true)
		return true
	})
	capped := false
	if end_index := len(p.matches); end_index > start_index {
		append(side == .Deletions ? &p.deletion_lines : &p.addition_lines, Code_View_Search_Line_Span{line.line_number, start_index, end_index})
		capped = code_view_search_scan_at_limit(s)
		if !capped && line.addition_line_number > 0 {
			// The same line on the additions side has the same matches.
			v.line.side, v.line.line_number, v.line.line_index = .Additions, line.addition_line_number, line.addition_line_index
			for i in start_index ..< end_index {
				m := p.matches[i]
				if add_match(&v, m.start_character, m.end_character, m.cut_off) {
					capped = true
					break
				}
			}
			append(&p.addition_lines, Code_View_Search_Line_Span{line.addition_line_number, end_index, len(p.matches)})
		}
	}
	deadline, limited := s.deadline.?
	if !limited do return capped
	s.scanned_characters += len(line.text) + 1
	if s.scanned_characters < CODE_VIEW_SEARCH_CLOCK_CHECK_CHARACTERS do return capped
	s.scanned_characters = 0
	return capped || time.tick_diff(deadline, time.tick_now()) >= 0
}
