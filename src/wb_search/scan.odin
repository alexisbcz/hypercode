// Written for Hypercode: upstream leaves this to ripgrep.
// Finds the matches in one text. Used for files on disk, for the contents of editors, and once more before anything is replaced.
package wb_search

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:unicode/utf16"
import "core:unicode/utf8"
import "hc:base"
import ec "hc:editor_common"
import "hc:regex"

// Everything lives in the arena of the file.
Search_Match :: struct {
	range:      ec.Range, // in the text with "\n" as line ends, like the ranges of a text model
	preview:    string, // of the first line of the match: the match and some text around it
	highlight:  [2]int, // the match in the preview, in bytes; up to the end of the line when it goes on
	cut_start:  bool, // the preview does not start with the line
	is_long:    bool, // the preview does not have all of the match
	hash:       u64, // of the matched text
}

Context_Line :: struct {
	number:   int, // 1-based
	text:     string,
	is_match: bool,
}

File_Matches :: struct {
	path:          string,
	matches:       []Search_Match,
	lines:         []Context_Line, // only when the query asks for them
	modified:      i64, // of the file on disk, in nanoseconds; 0 = unknown
	too_expensive: bool, // the regular expression was given up; there may be more matches
	arena:         runtime.Arena,
}

@(private)
PREVIEW_BEFORE :: 200 // UTF-16 units or bytes
@(private)
PREVIEW_MATCH :: 1000
@(private)
PREVIEW_AFTER :: 250
@(private = "file")
LONGEST_LINE :: 64 * 1024 // of a line in a search editor
@(private = "file")
STEPS_PER_LINE :: 5_000_000

// One match while it is found. `matches` are the strings of the match and its groups, for the replacement.
@(private)
Found_Match :: struct {
	range:   ec.Range,
	hash:    u64,
	matches: []string16, // borrowed
}

@(private)
Scan_Options :: struct {
	context_lines: int, // -1: File_Matches.lines stays empty
	remaining:     ^i64, // atomic, shared by all threads: how many matches may still be reported. nil = any
	data:          rawptr,
	on_match:      proc(data: rawptr, m: Found_Match), // called instead of collecting matches
}

// The scratch memory of one thread.
@(private)
Scanner :: struct {
	pattern: ^Compiled_Pattern,
	cancel:  ^bool, // atomic; may be nil
	matcher: regex.Matcher,
	units:   [dynamic]u16,
	clean:   [dynamic]u8,
	found:   [dynamic]Search_Match,
}

@(private)
scanner_init :: proc(s: ^Scanner, pattern: ^Compiled_Pattern, cancel: ^bool) {
	s^ = {pattern = pattern, cancel = cancel}
	regex.matcher_init(&s.matcher, heap())
	s.matcher.cancel = cancel
	s.units.allocator, s.clean.allocator, s.found.allocator = heap(), heap(), heap()
}

@(private)
scanner_destroy :: proc(s: ^Scanner) {
	regex.matcher_destroy(&s.matcher)
	delete(s.units)
	delete(s.clean)
	delete(s.found)
	s^ = {}
}

@(private)
Scan_Status :: enum u8 {
	Done,
	Limit_Hit,
	Too_Expensive,
	Cancelled,
}

@(private = "file")
is_cancelled :: #force_inline proc(s: ^Scanner) -> bool {
	return s.cancel != nil && intrinsics.atomic_load(s.cancel)
}

// Turns bytes of UTF-8 into what a text model would hold: "\n" as the only line end, and one U+FFFD for each invalid sequence.
// The result may be `text` itself; else it is valid until the next call.
@(private)
scanner_normalize :: proc(s: ^Scanner, text: []u8) -> []u8 {
	is_plain := byte_find(text, '\r') < 0
	if is_plain && (is_ascii(text) || utf8.valid_string(string(text))) do return text
	clear(&s.clean)
	reserve(&s.clean, len(text) + len(text) / 16)
	for i := 0; i < len(text); {
		b := text[i]
		if b == '\r' {
			append(&s.clean, '\n')
			i += 2 if i + 1 < len(text) && text[i + 1] == '\n' else 1
			continue
		}
		if b < 0x80 {
			end := i + 1
			for end < len(text) && text[end] < 0x80 && text[end] != '\r' do end += 1
			append(&s.clean, ..text[i:end])
			i = end
			continue
		}
		size, valid := sequence_size(text[i:])
		if valid do append(&s.clean, ..text[i:i + size])
		else do append(&s.clean, 0xef, 0xbf, 0xbd)
		i += size
	}
	return s.clean[:]
}

// An invalid sequence ends before the first byte that can not continue it, as in browsers and in the text files of the editor.
@(private = "file")
sequence_size :: proc(b: []u8) -> (size: int, valid: bool) {
	needed: int
	low, high: u8 = 0x80, 0xbf
	switch b[0] {
	case 0xc2 ..= 0xdf: needed = 1
	case 0xe0 ..= 0xef:
		needed = 2
		if b[0] == 0xe0 do low = 0xa0
		if b[0] == 0xed do high = 0x9f
	case 0xf0 ..= 0xf4:
		needed = 3
		if b[0] == 0xf0 do low = 0x90
		if b[0] == 0xf4 do high = 0x8f
	case: return 1, false
	}
	for i in 1 ..= needed {
		if i >= len(b) || b[i] < low || b[i] > high do return i, false
		low, high = 0x80, 0xbf
	}
	return needed + 1, true
}

// Line and column of an offset that only moves forward, so that long lines are not counted again for every match.
@(private = "file")
Position :: struct {
	offset:     int,
	line:       int, // 0-based
	line_start: int,
	column:     int, // 0-based, in UTF-16 units
}

@(private = "file")
move_to :: proc(p: ^Position, text: []$T, offset: int) {
	skipped := text[p.offset:offset]
	when T == u8 {
		if lines := byte_count(skipped, '\n'); lines > 0 {
			p.line += lines
			p.line_start = p.offset + byte_find_last(skipped, '\n') + 1
			p.column = utf16_units(text[p.line_start:offset])
		} else {
			p.column += utf16_units(skipped)
		}
	} else {
		for u, i in skipped {
			p.column += 1
			if u == '\n' do p.line, p.line_start, p.column = p.line + 1, p.offset + i + 1, 0
		}
	}
	p.offset = offset
}

@(private = "file")
range_of :: proc(start, end: Position) -> ec.Range {
	return {start.line + 1, start.column + 1, end.line + 1, end.column + 1}
}

@(private = "file")
hash_bytes :: proc(hash: u64, bytes: []u8) -> u64 {
	h := hash
	for b in bytes do h = (h ~ u64(b)) * 0x100000001b3
	return h
}
@(private = "file")
HASH_START :: 0xcbf29ce484222325

@(private = "file")
hash_units :: proc(units: []u16) -> u64 {
	h := u64(HASH_START)
	for u in units do h = hash_bytes(h, {u8(u), u8(u >> 8)})
	return h
}

@(private = "file")
take_ticket :: proc(o: ^Scan_Options) -> bool {
	return o.remaining == nil || intrinsics.atomic_sub(o.remaining, 1) > 0
}

// `text` is normalized. The matches go to `out`, or to `on_match`.
@(private)
scan_text :: proc(s: ^Scanner, text: []u8, o: Scan_Options, out: ^File_Matches = nil) -> (status: Scan_Status) {
	options := o
	clear(&s.found)
	allocator := runtime.arena_allocator(&out.arena) if out != nil else context.temp_allocator
	switch s.pattern.mode {
	case .Bytes: status = scan_bytes(s, text, &options, allocator)
	case .Regex_Lines: status = scan_lines(s, text, &options, allocator)
	case .Regex_Text: status = scan_whole(s, text, &options, allocator)
	}
	if out == nil do return
	out.too_expensive = status == .Too_Expensive
	out.matches = make([]Search_Match, len(s.found), allocator)
	copy(out.matches, s.found[:])
	if o.context_lines >= 0 && len(out.matches) > 0 do out.lines = context_lines_of(text, out.matches, o.context_lines, allocator)
	return
}

@(private = "file")
line_end_of :: proc(text: []u8, from: int) -> int {
	end := byte_find(text, '\n', from)
	return end if end >= 0 else len(text)
}

@(private = "file")
scan_bytes :: proc(s: ^Scanner, text: []u8, o: ^Scan_Options, allocator: runtime.Allocator) -> Scan_Status {
	n := &s.pattern.needle
	size := len(n.bytes)
	position: Position
	from, rounds := 0, 0
	for {
		rounds += 1
		if rounds % 256 == 0 && is_cancelled(s) do return .Cancelled
		at := needle_find(text, n, from)
		if at < 0 do return .Done
		end := at + size
		if !is_whole_word(s.pattern, text, at, end) {
			_, step := utf8.decode_rune(text[at:])
			from = at + max(1, step)
			continue
		}
		if !take_ticket(o) do return .Limit_Hit
		move_to(&position, text, at)
		start := position
		move_to(&position, text, end)
		range := range_of(start, position)
		// The same number that the regular expressions get
		units := base.string_to_utf16(string(text[at:end]), context.temp_allocator)
		hash := hash_units(transmute([]u16)units)
		if o.on_match != nil {
			matches := [1]string16{units}
			o.on_match(o.data, {range, hash, matches[:]})
		} else {
			line_end := line_end_of_near(text, at, PREVIEW_MATCH + PREVIEW_AFTER)
			a, b, cut_start, is_long := preview_window(start.line_start, line_end, at, end)
			for a > start.line_start && text[a] & 0xc0 == 0x80 do a -= 1
			for b < line_end && text[b] & 0xc0 == 0x80 do b += 1
			append(&s.found, Search_Match {
				range = range, hash = hash, cut_start = cut_start, is_long = is_long,
				preview = strings.clone(string(text[a:b]), allocator),
				highlight = {at - a, min(end, b) - a},
			})
		}
		from = end
	}
}

// Does not look further than needed for a preview.
@(private = "file")
line_end_of_near :: proc(text: []u8, at, reach: int) -> int {
	limit := min(len(text), at + reach + 4)
	end := byte_find(text[:limit], '\n', at)
	return end if end >= 0 else limit
}

@(private = "file")
preview_window :: proc(line_start, line_end, at, end: int) -> (a, b: int, cut_start, is_long: bool) {
	a = max(line_start, at - PREVIEW_BEFORE)
	cut_start = a > line_start
	shown_end := min(end, line_end, at + PREVIEW_MATCH)
	is_long = shown_end < end
	b = shown_end if is_long && shown_end < line_end else min(line_end, shown_end + PREVIEW_AFTER)
	return
}

@(private = "file")
is_whole_word :: proc(p: ^Compiled_Pattern, text: []u8, start, end: int) -> bool {
	if p.check_start && start > 0 {
		r, _ := utf8.decode_last_rune(text[max(0, start - 4):start])
		if is_word_rune(r) do return false
	}
	if p.check_end && end < len(text) {
		r, _ := utf8.decode_rune(text[end:min(len(text), end + 4)])
		if is_word_rune(r) do return false
	}
	return true
}

@(private = "file")
load_units :: proc(s: ^Scanner, text: []u8) {
	resize(&s.units, len(text))
	if is_ascii(text) {
		for b, i in text do s.units[i] = u16(b)
	} else {
		n := utf16.encode_string(s.units[:], string(text))
		resize(&s.units, n)
	}
}

// Line by line, like grep: only lines that contain the needle are converted, and no match crosses a line end.
@(private = "file")
scan_lines :: proc(s: ^Scanner, text: []u8, o: ^Scan_Options, allocator: runtime.Allocator) -> Scan_Status {
	n := &s.pattern.needle
	s.matcher.step_budget = STEPS_PER_LINE
	result := Scan_Status.Done
	line, counted, start, rounds := 0, 0, 0, 0
	for start <= len(text) {
		rounds += 1
		if rounds % 256 == 0 && is_cancelled(s) do return .Cancelled
		if len(n.bytes) > 0 {
			at := needle_find(text, n, start)
			if at < 0 do break
			if last := byte_find_last_from(text, start, at); last >= 0 do start = last + 1
		}
		end := line_end_of(text, start)
		line += byte_count(text[counted:start], '\n')
		counted = start
		load_units(s, text[start:end])
		switch status := scan_units(s, o, line, allocator); status {
		case .Done:
		case .Too_Expensive: result = status // other lines may be fine
			return result
		case .Limit_Hit, .Cancelled: return status
		}
		start = end + 1
	}
	return result
}

// The last line end in text[start:at], or -1.
@(private = "file")
byte_find_last_from :: proc(text: []u8, start, at: int) -> int {
	last := byte_find_last(text[start:at], '\n')
	return start + last if last >= 0 else -1
}

@(private = "file")
scan_whole :: proc(s: ^Scanner, text: []u8, o: ^Scan_Options, allocator: runtime.Allocator) -> Scan_Status {
	if len(s.pattern.needle.bytes) > 0 && needle_find(text, &s.pattern.needle) < 0 do return .Done
	s.matcher.step_budget = 0 // grows with the text
	load_units(s, text)
	return scan_units(s, o, 0, allocator)
}

// The matches in s.units, which start at the beginning of `first_line`.
@(private = "file")
scan_units :: proc(s: ^Scanner, o: ^Scan_Options, first_line: int, allocator: runtime.Allocator) -> Scan_Status {
	units := s.units[:]
	input := regex.input_from_units(units)
	position := Position{line = first_line}
	previous_end := -1
	for from := 0; from <= len(units); {
		match, status := regex.exec(&s.matcher, s.pattern.program, input, from)
		switch status {
		case .No_Match: return .Done
		case .Match:
		case .Cancelled: return .Cancelled
		case .Budget_Exceeded, .Out_Of_Memory: return .Too_Expensive
		}
		at, end := match.captures[0].start, match.captures[0].end
		from = end
		if at == end {
			// Go on behind the next character
			from += 2 if end + 1 < len(units) && units[end] & 0xfc00 == 0xd800 && units[end + 1] & 0xfc00 == 0xdc00 else 1
			// Nothing right behind a match, and nothing after the last line end, belongs to it
			if at == previous_end do continue
		}
		previous_end = end
		if !take_ticket(o) do return .Limit_Hit
		move_to(&position, units, at)
		start := position
		move_to(&position, units, end)
		range := range_of(start, position)
		hash := hash_units(units[at:end])
		if o.on_match != nil {
			matches := regex.match_strings(input, match, context.temp_allocator)
			o.on_match(o.data, {range, hash, matches})
			continue
		}
		line_end := at
		for line_end < len(units) && line_end < at + PREVIEW_MATCH + PREVIEW_AFTER + 1 && units[line_end] != '\n' do line_end += 1
		a, b, cut_start, is_long := preview_window(start.line_start, line_end, at, end)
		if a > start.line_start && units[a] & 0xfc00 == 0xdc00 do a -= 1
		if b < line_end && units[b] & 0xfc00 == 0xdc00 do b += 1
		shown := min(end, b)
		before := base.utf16_to_string(string16(units[a:at]), context.temp_allocator)
		inside := base.utf16_to_string(string16(units[at:shown]), context.temp_allocator)
		after := base.utf16_to_string(string16(units[shown:b]), context.temp_allocator)
		append(&s.found, Search_Match {
			range = range, hash = hash, cut_start = cut_start, is_long = is_long,
			preview = strings.concatenate({before, inside, after}, allocator),
			highlight = {len(before), len(before) + len(inside)},
		})
	}
	return .Done
}

// The lines of the matches and `count` lines around them.
@(private = "file")
context_lines_of :: proc(text: []u8, matches: []Search_Match, count: int, allocator: runtime.Allocator) -> []Context_Line {
	lines := make([dynamic]Context_Line, allocator)
	next, number := 0, 1 // `next`: the first match that ends at this line or later
	last_end := 0 // the last line of the matches that are over
	for start := 0; start <= len(text); number += 1 {
		for next < len(matches) && matches[next].range.end_line_number < number {
			last_end = max(last_end, matches[next].range.end_line_number)
			next += 1
		}
		if next >= len(matches) && number > last_end + count do break
		if next < len(matches) && number < matches[next].range.start_line_number - count && (last_end == 0 || number > last_end + count) {
			start = line_end_of(text, start) + 1
			continue
		}
		end := line_end_of(text, start)
		cut := min(end, start + LONGEST_LINE)
		for cut < end && text[cut] & 0xc0 == 0x80 do cut -= 1
		is_match := next < len(matches) && number >= matches[next].range.start_line_number
		append(&lines, Context_Line{number, strings.clone(string(text[start:cut]), allocator), is_match})
		start = end + 1
	}
	return lines[:]
}

@(private)
file_matches_create :: proc(path: string) -> ^File_Matches {
	f := new(File_Matches, heap())
	f.arena.backing_allocator = heap()
	f.arena.minimum_block_size = 1024
	f.path = strings.clone(path, runtime.arena_allocator(&f.arena))
	return f
}

@(private)
file_matches_destroy :: proc(f: ^File_Matches) {
	if f == nil do return
	runtime.arena_destroy(&f.arena)
	free(f, heap())
}
