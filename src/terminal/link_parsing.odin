// Ported from vscode/src/vs/workbench/contrib/terminalContrib/links/browser/terminalLinkParsing.ts (MIT)
// and vscode/src/vs/editor/common/languages/linkComputer.ts (MIT)
// Finds possible links in a line of text, without checking that paths exist. Indices are bytes.
package hc_terminal

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

Text_Span :: struct {
	index: int,
	text:  string,
}

// Line and column information after a path, e.g. ":12:5" or `", line 3`.
Link_Suffix :: struct {
	row, col, row_end, col_end: Maybe(int),
	index, length:              int,
}

Parsed_Link :: struct {
	path:   Text_Span,
	prefix: Maybe(Text_Span), // quotes before the path, underlined too
	suffix: Maybe(Link_Suffix),
}

// ---------------------------------------------------------------------------------------------------------------------
// Scanning helpers. All take a position and return the position after the match, or -1.

@(private = "file")
is_digit :: proc(c: u8) -> bool {return c >= '0' && c <= '9'}

@(private = "file")
scan_number :: proc(line: string, at: int) -> (value: Maybe(int), end: int) {
	end = at
	n := 0
	for end < len(line) && is_digit(line[end]) {
		n = min(n * 10 + int(line[end] - '0'), 1 << 40)
		end += 1
	}
	if end == at do return nil, -1
	return n, end
}

@(private = "file")
scan_text :: proc(line: string, at: int, text: string) -> int {
	return at + len(text) if at >= 0 && strings.has_prefix(line[min(at, len(line)):], text) else -1
}

// A space or a no-break space.
@(private = "file")
scan_space :: proc(line: string, at: int) -> int {
	if end := scan_text(line, at, " "); end >= 0 do return end
	return scan_text(line, at, "\u00a0")
}

@(private = "file")
optional :: proc(at, end: int) -> int {return end if end >= 0 else at}

@(private)
is_js_space :: proc(r: rune) -> bool {
	return unicode.is_space(r) || r == 0xfeff
}

// ---------------------------------------------------------------------------------------------------------------------
// Suffixes

// foo:339  foo:339:12-341.789  foo 339  foo#339  "foo",339  foo, 339
@(private = "file")
scan_colon_suffix :: proc(line: string, start: int) -> (s: Link_Suffix, end: int) {
	at := start
	if space := scan_space(line, at); space >= 0 {
		at = space
	} else {
		switch line[at] {
		case ':', '#':
			at += 1
		case '\'', '"':
			at = scan_text(line, at + 1, ",")
		case ',':
			at = scan_space(line, at + 1)
		case:
			return s, -1
		}
	}
	if at < 0 do return s, -1
	s.row, end = scan_number(line, at)
	if end < 0 || end >= len(line) || line[end] != ':' && line[end] != '.' do return
	col, col_end := scan_number(line, end + 1)
	if col_end < 0 do return
	s.col, end = col, col_end
	if end >= len(line) || line[end] != '-' do return
	first, first_end := scan_number(line, end + 1)
	if first_end < 0 do return
	if first_end < len(line) && line[first_end] == '.' {
		if second, second_end := scan_number(line, first_end + 1); second_end >= 0 {
			s.row_end, s.col_end = first, second
			return s, second_end
		}
	}
	s.col_end = first
	return s, first_end
}

// "foo", line 339, column 12   "foo": line 339   "foo" on line 339   "foo", lines 339-341, characters 12-789
@(private = "file")
scan_words_suffix :: proc(line: string, start: int) -> (s: Link_Suffix, end: int) {
	at := start
	if line[at] == '\'' || line[at] == '"' do at += 1

	// `,? ` or `: ?` or ` on `, then `lines? `
	word := scan_space(line, optional(at, scan_text(line, at, ",")))
	number := scan_line_word(line, word)
	if number < 0 {
		if colon := scan_text(line, at, ":"); colon >= 0 do number = scan_line_word(line, optional(colon, scan_space(line, colon)))
	}
	if number < 0 {
		if on := scan_text(line, scan_space(line, at), "on"); on >= 0 do number = scan_line_word(line, scan_space(line, on))
	}
	if number < 0 do return s, -1
	s.row, end = scan_number(line, number)
	if end < 0 do return
	if scan_text(line, end, "-") >= 0 {
		if row_end, after := scan_number(line, end + 1); after >= 0 do s.row_end, end = row_end, after
	}

	column := scan_space(line, optional(end, scan_text(line, end, ",")))
	if column < 0 do return
	after_word := -1
	for name in ([]string{"column", "col", "characters", "character"}) {
		after_word = scan_space(line, scan_text(line, column, name))
		if after_word >= 0 do break
	}
	if after_word < 0 do return
	col, col_end := scan_number(line, after_word)
	if col_end < 0 do return
	s.col, end = col, col_end
	if scan_text(line, end, "-") >= 0 {
		if last, after := scan_number(line, end + 1); after >= 0 do s.col_end, end = last, after
	}
	return

	scan_line_word :: proc(line: string, at: int) -> int {
		word_end := scan_text(line, at, "line")
		if word_end < 0 do return -1
		return scan_space(line, optional(word_end, scan_text(line, word_end, "s")))
	}
}

// foo(339)  foo (339, 12)  foo: [339,12]  foo(339:12)
@(private = "file")
scan_bracket_suffix :: proc(line: string, start: int) -> (s: Link_Suffix, end: int) {
	at := optional(start, scan_text(line, start, ":"))
	at = optional(at, scan_space(line, at))
	if at >= len(line) || line[at] != '[' && line[at] != '(' do return s, -1
	s.row, end = scan_number(line, at + 1)
	if end < 0 || end >= len(line) do return s, -1
	if line[end] == ',' || line[end] == ':' {
		col_at := end + 1
		if line[end] == ',' do col_at = optional(col_at, scan_space(line, col_at))
		s.col, end = scan_number(line, col_at)
		if end < 0 || end >= len(line) do return s, -1
	}
	if line[end] != ']' && line[end] != ')' do return s, -1
	return s, end + 1
}

@(private = "file")
next_suffix :: proc(line: string, from: int, at_end_of_line: bool) -> (s: Link_Suffix, ok: bool) {
	SCANNERS := [3]proc(line: string, start: int) -> (Link_Suffix, int){scan_colon_suffix, scan_words_suffix, scan_bracket_suffix}
	for start in from ..< len(line) {
		switch line[start] {
		case ':', '#', ' ', 0xc2, '\'', '"', ',', '[', '(':
		case: continue
		}
		for scan in SCANNERS {
			suffix, end := scan(line, start)
			if end < 0 || at_end_of_line && end != len(line) do continue
			suffix.index, suffix.length = start, end - start
			return suffix, true
		}
	}
	return
}

detect_link_suffixes :: proc(line: string, allocator := context.temp_allocator) -> []Link_Suffix {
	out := make([dynamic]Link_Suffix, allocator)
	for at := 0; at < len(line); {
		suffix := next_suffix(line, at, false) or_break
		append(&out, suffix)
		at = suffix.index + suffix.length
	}
	return out[:]
}

// The suffix at the very end of the link.
get_link_suffix :: proc(link: string) -> (suffix: Link_Suffix, ok: bool) {
	return next_suffix(link, 0, true)
}

remove_link_suffix :: proc(link: string) -> string {
	suffix, ok := get_link_suffix(link)
	return link[:suffix.index] if ok else link
}

remove_link_query_string :: proc(link: string) -> string {
	start := 4 if strings.has_prefix(link, `\\?\`) else 0 // the ? of UNC paths
	index := strings.index_byte(link[start:], '?')
	return link if index < 0 else link[:start + index]
}

// ---------------------------------------------------------------------------------------------------------------------
// Paths

// All possible path links on a line, those with a suffix first. The slice is temporary, the texts are parts of `line`.
detect_path_links :: proc(line: string, windows := ODIN_OS == .Windows, allocator := context.temp_allocator) -> []Parsed_Link {
	links := make([dynamic]Parsed_Link, allocator)
	detect_with_suffix(line, &links)
	merge := len(links) > 0
	plain := make([dynamic]Parsed_Link, context.temp_allocator)
	detect_without_suffix(line, windows, &plain)
	if !merge {
		append(&links, ..plain[:])
		return links[:]
	}
	for link in plain do insert_link(&links, link, 0, len(links))
	return links[:]
}

// Binary insertion that drops links which overlap with present ones.
@(private = "file")
insert_link :: proc(list: ^[dynamic]Parsed_Link, link: Parsed_Link, low, high: int) {
	if low > high do return
	mid := (low + high) / 2
	index := link.path.index
	if mid >= len(list) || index < list[mid].path.index && (mid == 0 || index > list[mid - 1].path.index) {
		if mid >= len(list) ||
		   index + len(link.path.text) < list[mid].path.index &&
			   (mid == 0 || index > list[mid - 1].path.index + len(list[mid - 1].path.text)) {
			inject_at(list, mid, link)
		}
		return
	}
	if index > list[mid].path.index do insert_link(list, link, mid + 1, high)
	else do insert_link(list, link, low, mid - 1)
}

@(private = "file")
detect_with_suffix :: proc(line: string, out: ^[dynamic]Parsed_Link) {
	for suffix in detect_link_suffixes(line) {
		// "1/" is a numeric prefix of a git diff, not a line number.
		suffix_end := suffix.index + suffix.length
		if suffix_end < len(line) && line[suffix_end] == '/' do continue

		// The path runs back to a space, |, < or >, and does not begin with an opening bracket.
		start := suffix.index
		for start > 0 {
			r, n := utf8.decode_last_rune_in_string(line[:start])
			if is_js_space(r) || r == '|' || r == '<' || r == '>' do break
			start -= n
		}
		for start < suffix.index && (line[start] == '[' || line[start] == '(' || line[start] == '{') do start += 1
		if start == suffix.index do continue

		path := line[start:suffix.index]
		prefix: Maybe(Text_Span)
		path_start := start
		quotes := 0
		for quotes < len(path) && (path[quotes] == '\'' || path[quotes] == '"') do quotes += 1
		if quotes > 0 {
			path = path[quotes:]
			path_start += quotes
			if strings.trim_space(path) == "" do continue
			// `"'foo' on line 1`: only the quote that is closed again belongs to the link.
			first := line[suffix.index]
			kept := 1 if quotes > 1 && (first == '\'' || first == '"') && line[path_start - 1] == first else quotes
			prefix = Text_Span{path_start - kept, line[path_start - kept:path_start]}
		}
		append(out, Parsed_Link{{path_start, path}, prefix, suffix})

		// Offer what follows each opening bracket too.
		for i in 0 ..< len(path) {
			if path[i] != '[' && path[i] != '(' do continue
			if i + 1 < len(path) && (path[i + 1] == ']' || path[i + 1] == ')') do continue
			append(out, Parsed_Link{{path_start + i + 1, path[i + 1:]}, prefix, suffix})
		}
	}
}

@(private = "file")
path_char_length :: proc(line: string, at: int, windows: bool) -> int {
	if at >= len(line) do return 0
	r, n := utf8.decode_rune_in_string(line[at:])
	switch r {
	case 0, '<', '>', '?', '!', '`', '&', '*', '(', ')', '\'', '"', ':', ';':
		return 0
	case '\\':
		return 0 if !windows else n
	case '|', '/':
		return 0 if windows else n
	}
	return 0 if is_js_space(r) else n
}

@(private = "file")
path_run_end :: proc(line: string, start: int, windows: bool) -> int {
	end := start
	for {
		n := path_char_length(line, end, windows)
		if n == 0 do return end
		end += n
	}
}

// One or more of: separator, then path characters.
@(private = "file")
scan_path_segments :: proc(line: string, start: int, windows: bool) -> int {
	end := -1
	at := start
	for at < len(line) && (line[at] == '/' || windows && line[at] == '\\') {
		segment := path_run_end(line, at + 1, windows)
		if segment == at + 1 do break
		end, at = segment, segment
	}
	return end
}

// Matches unixLocalLinkClause or winLocalLinkClause at `start`.
@(private = "file")
scan_path :: proc(line: string, start: int, windows: bool) -> int {
	rest := line[start:]
	if windows {
		drive := start
		if strings.has_prefix(rest, `\\?\`) do drive += 4
		else if strings.has_prefix(rest, "file:///") do drive += 8
		if drive + 1 < len(line) && (line[drive] | 0x20 >= 'a' && line[drive] | 0x20 <= 'z') && line[drive + 1] == ':' {
			if end := scan_path_segments(line, drive + 2, windows); end >= 0 do return end
		}
	} else if strings.has_prefix(rest, "file://") {
		if end := scan_path_segments(line, start + 7, windows); end >= 0 do return end
	}
	if line[start] == '/' || windows && line[start] == '\\' {
		if end := scan_path_segments(line, start, windows); end >= 0 do return end
	}
	if line[start] == '[' || line[start] == ']' do return -1
	run := path_run_end(line, start, windows)
	if run == start do return -1
	if windows {
		if end := scan_path_segments(line, run, windows); end >= 0 do return end
	}
	// The last separator inside the run that something follows.
	separator := u8('\\') if windows else '/'
	last := strings.last_index_byte(line[start:max(run - 1, start)], separator)
	return run if last >= 0 else -1
}

@(private = "file")
is_diff_prefix :: proc(text: string) -> bool {
	return len(text) >= 2 && text[1] == '/' && strings.index_byte("abciow12", text[0]) >= 0
}

@(private = "file")
detect_without_suffix :: proc(line: string, windows: bool, out: ^[dynamic]Parsed_Link) {
	is_diff_line := len(line) > 4 && line[3] == ' ' && is_diff_prefix(line[4:])
	if is_diff_line do for c in line[:3] do if c != '-' && c != '+' do is_diff_line = false
	is_diff_header := strings.has_prefix(line, "diff --git")
	for at := 0; at < len(line); {
		end := scan_path(line, at, windows)
		if end < 0 {
			_, n := utf8.decode_rune_in_string(line[at:])
			at += n
			continue
		}
		index := at
		if is_diff_line && index == 4 || is_diff_header && is_diff_prefix(line[index:end]) do index += 2
		append(out, Parsed_Link{path = {index, line[index:end]}})
		at = end
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// URLs (linkComputer.ts)

@(private = "file")
Char_Class :: enum u8 {
	None,
	Force_Termination,
	Cannot_End_In,
}

@(private = "file")
classify :: proc(r: rune) -> Char_Class {
	switch r {
	case ' ', '\t', '<', '>', '\'', '"', '、', '。', '｡', '､', '，', '．', '：', '；', '‘', '〈', '「', '『', '〔', '（', '［', '｛', '｢', '｣', '｝', '］', '）', '〕', '』', '」', '〉', '’', '｀', '～', '…', '|':
		return .Force_Termination
	case '.', ',', ';', ':':
		return .Cannot_End_In
	}
	return .None
}

// http, https and file URLs. The slice is temporary, the texts are parts of `line`.
detect_url_links :: proc(line: string, allocator := context.temp_allocator) -> []Text_Span {
	out := make([dynamic]Text_Span, allocator)

	State :: enum {Scheme, End, Accept}
	state := State.Scheme
	begin: int
	begin_char: rune
	parens, square, in_square, curly: bool

	for r, at in line {
		reset := false
		class := Char_Class.None
		switch state {
		case .Accept:
			switch r {
			case '(': parens = true
			case ')': class = .None if parens else .Force_Termination
			case '[': in_square, square = true, true
			case ']':
				in_square = false
				class = .None if square else .Force_Termination
			case '{': curly = true
			case '}': class = .None if curly else .Force_Termination
			case '\'', '"', '`':
				// Quotes are allowed inside a link that is wrapped by another quote character.
				wrapped := begin_char == '\'' || begin_char == '"' || begin_char == '`'
				class = .None if wrapped && begin_char != r else .Force_Termination
			case '*': class = .Force_Termination if begin_char == '*' else .None
			case ' ': class = .None if in_square else .Force_Termination
			case: class = classify(r)
			}
			if class == .Force_Termination {
				append(&out, make_url_link(line, begin, at))
				reset = true
			}
		case .End:
			if r == '[' do square = true // IPv6 authority
			else do class = classify(r)
			if class == .Force_Termination do reset = true
			else do state = .Accept
		case .Scheme:
			length := at + utf8.rune_size(r) - begin
			switch match_scheme(line[begin:begin + length]) {
			case .Complete: state = .End
			case .Partial:
			case .No: reset = true
			}
		}
		if reset {
			state = .Scheme
			parens, square, curly = false, false, false
			begin, begin_char = at + utf8.rune_size(r), r
		}
	}
	if state == .Accept do append(&out, make_url_link(line, begin, len(line)))
	return out[:]
}

@(private = "file")
Scheme_Match :: enum {
	No,
	Partial,
	Complete,
}

@(private = "file")
match_scheme :: proc(text: string) -> Scheme_Match {
	for scheme in ([]string{"http://", "https://", "file://"}) {
		if len(text) > len(scheme) || !strings.equal_fold(text, scheme[:len(text)]) do continue
		return .Complete if len(text) == len(scheme) else .Partial
	}
	return .No
}

@(private = "file")
make_url_link :: proc(line: string, begin, end: int) -> Text_Span {
	last := end // exclusive
	for last - 1 > begin && classify(rune(line[last - 1])) == .Cannot_End_In do last -= 1
	if begin > 0 && last > begin {
		before, after := line[begin - 1], line[last - 1]
		if before == '(' && after == ')' || before == '[' && after == ']' || before == '{' && after == '}' do last -= 1
	}
	return {begin, line[begin:last]}
}
