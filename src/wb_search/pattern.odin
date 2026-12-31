// What to look for, prepared for all threads. Behaviour follows vscode/src/vs/workbench/services/search (MIT); the engine is ours.
package wb_search

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "hc:base"
import ec "hc:editor_common"
import "hc:regex"

Search_Pattern :: struct {
	text:       string,
	is_regex:   bool,
	match_case: bool,
	whole_word: bool,
}

@(private)
Pattern_Mode :: enum u8 {
	Bytes, // find the needle in UTF-8
	Regex_Lines, // run the program on every line that can match
	Regex_Text, // on the whole text: matches may contain line breaks
}

// Immutable, shared by all threads. Reference counted on the main thread.
@(private)
Compiled_Pattern :: struct {
	refs:    int, // main thread
	source:  Search_Pattern, // owned
	mode:    Pattern_Mode,
	needle:  Needle, // the text of Bytes, or what every match of the program contains; no bytes = unknown
	literal: []u8, // owned; of the needle
	program: ^regex.Program,
	check_start, check_end: bool, // whole word: this end of the needle is a word character
}

// The error is for the user, in the temp allocator.
@(private)
pattern_compile :: proc(source: Search_Pattern) -> (p: ^Compiled_Pattern, error: string) {
	h := heap()
	text := source.text
	if text == "" do return nil, "Nothing to search for"
	p = new(Compiled_Pattern, h)
	p.refs, p.source = 1, source
	// A text area gives line feeds, a pasted text may have others
	normal, _ := strings.replace_all(text, "\r\n", "\n", context.temp_allocator)
	normal, _ = strings.replace_all(normal, "\r", "\n", context.temp_allocator)
	p.source.text = strings.clone(normal, h)
	text = p.source.text

	bytes := transmute([]u8)text
	if !source.is_regex && (source.match_case || is_ascii(bytes)) {
		p.mode = .Bytes
		p.literal = transmute([]u8)strings.clone(text, h)
		if !source.match_case do for &b in p.literal do b = ascii_lower(b)
		p.needle = needle_make(p.literal, !source.match_case)
		if source.whole_word {
			first, _ := utf8.decode_rune_in_string(text)
			last, _ := utf8.decode_last_rune_in_string(text)
			p.check_start, p.check_end = is_word_rune(first), is_word_rune(last)
		}
		return
	}

	units := base.string_to_utf16(text, context.temp_allocator)
	core := units if source.is_regex else regex.escape_reg_exp_characters(units, context.temp_allocator)
	pattern := core
	if source.whole_word {
		// A word boundary for all letters: \b knows only ASCII. An end that is no word character needs no boundary
		pattern = base.text_concat_utf16(context.temp_allocator, WORD_START, core, WORD_END)
	}
	flags := regex.Flags{.Global, .Multiline, .Unicode}
	if !source.match_case do flags += {.Ignore_Case}
	first_error: regex.Error
	p.program, first_error = regex.compile(pattern, flags, h)
	if first_error.kind != .None {
		// Without the u flag more escapes are allowed, for example "\-", but no \p
		if source.whole_word do pattern = base.text_concat_utf16(context.temp_allocator, "(?:(?<!\\w)|(?!\\w))(?:", core, ")(?:(?!\\w)|(?<!\\w))")
		again: regex.Error
		p.program, again = regex.compile(pattern, flags - {.Unicode}, h)
		if again.kind == .None do first_error = {}
	}
	if first_error.kind != .None {
		pattern_release(p)
		return nil, fmt.tprintf("Invalid regular expression: %s", regex.error_message(first_error.kind))
	}
	p.mode = .Regex_Lines
	if source.is_regex && ec.is_multiline_regex_source(units) || strings.index_byte(text, '\n') >= 0 do p.mode = .Regex_Text
	p.literal = required_literal(text, source.is_regex, !source.match_case, h)
	p.needle = needle_make(p.literal, !source.match_case)
	return
}

@(private = "file")
WORD_START :: "(?:(?<![\\p{L}\\p{N}_])|(?![\\p{L}\\p{N}_]))(?:"
@(private = "file")
WORD_END :: ")(?:(?![\\p{L}\\p{N}_])|(?<![\\p{L}\\p{N}_]))"

@(private)
pattern_retain :: proc(p: ^Compiled_Pattern) -> ^Compiled_Pattern {
	p.refs += 1
	return p
}

@(private)
pattern_release :: proc(p: ^Compiled_Pattern) {
	if p == nil do return
	p.refs -= 1
	if p.refs > 0 do return
	h := heap()
	if p.program != nil do regex.program_destroy(p.program)
	delete(p.source.text, h)
	delete(p.literal, h)
	free(p, h)
}

@(private)
is_word_rune :: proc(r: rune) -> bool {
	switch r {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_': return true
	case 0 ..= 0x7f: return false
	}
	return unicode.is_letter(r) || unicode.is_number(r)
}

// The longest text that every match must contain, so that most files and lines never reach the regular expression. Careful: whatever
// is not understood ends the text, and "" is always right.
@(private = "file")
required_literal :: proc(pattern: string, is_regex, fold: bool, allocator: runtime.Allocator) -> []u8 {
	best: [dynamic]u8
	best.allocator = context.temp_allocator
	run: [dynamic]u8
	run.allocator = context.temp_allocator
	finish :: proc(run, best: ^[dynamic]u8) {
		if len(run) > len(best) {
			clear(best)
			append(best, ..run[:])
		}
		clear(run)
	}
	add :: proc(run, best: ^[dynamic]u8, r: rune, fold: bool) {
		// Letters outside of ASCII have other cases, and two of them (U+017F, U+212A) are cases of s and k
		if fold && (r >= 0x80 || r == 'k' || r == 'K' || r == 's' || r == 'S') || r == '\n' {
			finish(run, best)
			return
		}
		bytes, size := utf8.encode_rune(r)
		for b in bytes[:size] do append(run, ascii_lower(b) if fold else b)
	}

	depth, last := 0, 0 // `last`: the size of the newest character in the run
	in_class := false
	for i := 0; i < len(pattern); {
		r, size := utf8.decode_rune_in_string(pattern[i:])
		i += size
		if !is_regex {
			add(&run, &best, r, fold)
			continue
		}
		if in_class {
			if r == '\\' do i += 1
			else if r == ']' do in_class = false
			continue
		}
		literal := r
		if r == '\\' {
			if i >= len(pattern) do return nil
			e, n := utf8.decode_rune_in_string(pattern[i:])
			i += n
			switch e {
			case 't': literal = '\t'
			case 'x', 'u', 'c', 'k', 'p', 'P': return nil // take more characters
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
				finish(&run, &best)
				last = 0
				if e >= '1' && e <= '9' do return nil // "\12"
				continue
			case: literal = e
			}
		} else {
			switch r {
			case '(', ')', '[', '|', '.', '^', '$', '*', '+', '?', '{', '}', ']':
				switch r {
				case '|': if depth == 0 do return nil
				case '(': depth += 1
				case ')': depth -= 1
				case '[': in_class = true
				case '*', '?', '{':
					// The last character may be missing
					if depth == 0 do resize(&run, max(0, len(run) - last))
				}
				if depth <= 1 do finish(&run, &best)
				last = 0
				continue
			}
		}
		if depth > 0 do continue // a group may be optional
		before := len(run)
		add(&run, &best, literal, fold)
		last = max(0, len(run) - before)
	}
	finish(&run, &best)
	out := make([]u8, len(best), allocator)
	copy(out, best[:])
	return out
}

@(private)
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}
