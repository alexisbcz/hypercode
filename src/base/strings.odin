// Ported from vscode/src/vs/base/common/strings.ts (MIT)
//
// Most procedures accept `string` and `string16`; offsets and lengths count units of the argument type. Procedures with
// an allocator return memory owned by the caller, all others return a part of their argument (borrowed).
package base

import "base:runtime"
import "core:fmt"
import "core:strconv"

is_falsy_or_whitespace :: proc(str: $S) -> bool where S == string || S == string16 {
	return len(text_trim(str)) == 0
}

// Inserts `args[n]` for each `{n}` in `value`; placeholders without an argument stay. Upstream name: `format`.
strings_format :: proc(value: string, args: ..any, allocator := context.allocator) -> string {
	buf := text_buffer(u8, len(value), allocator)
	i := 0
	for i < len(value) {
		if value[i] == '{' && len(args) > 0 {
			end := i + 1
			for end < len(value) && value[end] >= '0' && value[end] <= '9' do end += 1
			if end > i + 1 && end < len(value) && value[end] == '}' {
				index, ok := strconv.parse_int(value[i + 1:end], 10)
				if ok && index < len(args) {
					text := fmt.aprint(args[index], allocator = context.temp_allocator)
					text_append(&buf, text)
				} else {
					text_append(&buf, value[i:end + 1])
				}
				i = end + 1
				continue
			}
		}
		append(&buf, value[i])
		i += 1
	}
	return text_finish(buf)
}

@(private = "file")
html_encode :: proc(buf: ^[dynamic]$E, value: $S, attribute: bool) {
	last := 0
	for i in 0 ..< len(value) {
		entity := ""
		switch value[i] {
		case '<': entity = "&lt;"
		case '>': entity = "&gt;"
		case '&': entity = "&amp;"
		case '"': if attribute do entity = "&quot;"
		case '\'': if attribute do entity = "&apos;"
		}
		if entity == "" do continue
		text_append(buf, value[last:i])
		text_append(buf, entity)
		last = i + 1
	}
	text_append(buf, value[last:])
}

html_attribute_encode_value_utf8 :: proc(value: string, allocator := context.allocator) -> string {
	buf := text_buffer(u8, len(value), allocator)
	html_encode(&buf, value, true)
	return text_finish(buf)
}
html_attribute_encode_value_utf16 :: proc(value: string16, allocator := context.allocator) -> string16 {
	buf := text_buffer(u16, len(value), allocator)
	html_encode(&buf, value, true)
	return text_finish(buf)
}
// Encodes the value so that it can be used as literal value in html attributes.
html_attribute_encode_value :: proc {
	html_attribute_encode_value_utf8,
	html_attribute_encode_value_utf16,
}

escape_utf8 :: proc(html: string, allocator := context.allocator) -> string {
	buf := text_buffer(u8, len(html), allocator)
	html_encode(&buf, html, false)
	return text_finish(buf)
}
escape_utf16 :: proc(html: string16, allocator := context.allocator) -> string16 {
	buf := text_buffer(u16, len(html), allocator)
	html_encode(&buf, html, false)
	return text_finish(buf)
}
// Converts HTML characters inside the string to use entities instead.
escape :: proc {
	escape_utf8,
	escape_utf16,
}

trim_needle :: proc(haystack: $S, needle: S) -> S where S == string || S == string16 {
	return rtrim(ltrim(haystack, needle), needle)
}
trim_blank :: proc(haystack: $S) -> S where S == string || S == string16 {
	when S == string do return trim_needle(haystack, " ")
	else do return trim_needle(haystack, string16(" "))
}
// Removes all occurrences of needle (default: a blank) from both ends of haystack. For the JS method see `text_trim`.
trim :: proc {
	trim_blank,
	trim_needle,
}

// Removes all occurrences of needle from the beginning of haystack.
ltrim :: proc(haystack: $S, needle: S) -> S where S == string || S == string16 {
	if len(haystack) == 0 || len(needle) == 0 do return haystack
	offset := 0
	for text_starts_with(haystack, needle, offset) do offset += len(needle)
	return haystack[offset:]
}

// Removes all occurrences of needle from the end of haystack.
rtrim :: proc(haystack: $S, needle: S) -> S where S == string || S == string16 {
	if len(haystack) == 0 || len(needle) == 0 do return haystack
	offset := len(haystack)
	for offset > 0 && text_ends_with(haystack[:offset], needle) do offset -= len(needle)
	return haystack[:offset]
}

// The lines borrow from `str`; the slice is owned by the caller. Always returns at least one line.
split_lines :: proc(str: $S, allocator := context.allocator) -> []S where S == string || S == string16 {
	lines := make([dynamic]S, 0, 8, allocator)
	start := 0
	for i := 0; i < len(str); i += 1 {
		if str[i] != '\r' && str[i] != '\n' do continue
		append(&lines, str[start:i])
		if str[i] == '\r' && i + 1 < len(str) && str[i + 1] == '\n' do i += 1
		start = i + 1
	}
	append(&lines, str[start:])
	return lines[:]
}

// First index of the string that is not a space or tab, or -1.
first_non_whitespace_index :: proc(str: $S) -> int where S == string || S == string16 {
	for i in 0 ..< len(str) do if str[i] != ' ' && str[i] != '\t' do return i
	return -1
}

// The leading spaces and tabs of [start, end); `end` defaults to the length.
get_leading_whitespace :: proc(str: $S, start := 0, end := max(int)) -> S where S == string || S == string16 {
	stop := min(end, len(str))
	from := min(start, stop)
	for i in from ..< stop do if str[i] != ' ' && str[i] != '\t' do return str[from:i]
	return str[from:stop]
}

// Last index at or before `start_index` (default: the last one) that is not a space or tab, or -1.
last_non_whitespace_index :: proc(str: $S, start_index := max(int)) -> int where S == string || S == string16 {
	for i := min(start_index, len(str) - 1); i >= 0; i -= 1 do if str[i] != ' ' && str[i] != '\t' do return i
	return -1
}

// JS string order (UTF-16 code units) for both encodings.
compare :: proc(a, b: $S) -> int where S == string || S == string16 {
	if a == b do return 0
	return -1 if text_less(a, b) else 1
}

compare_substring :: proc(
	a, b: $S,
	a_start := 0,
	a_end := max(int),
	b_start := 0,
	b_end := max(int),
) -> int where S == string || S == string16 {
	return compare(a[a_start:max(a_start, min(a_end, len(a)))], b[b_start:max(b_start, min(b_end, len(b)))])
}

compare_ignore_case :: proc(a, b: $S) -> int where S == string || S == string16 {
	return compare_substring_ignore_case(a, b)
}

compare_substring_ignore_case :: proc(
	a, b: $S,
	a_start := 0,
	a_end := max(int),
	b_start := 0,
	b_end := max(int),
) -> int where S == string || S == string16 {
	x := a[a_start:max(a_start, min(a_end, len(a)))]
	y := b[b_start:max(b_start, min(b_end, len(b)))]
	n := min(len(x), len(y))
	for i in 0 ..< n {
		code_a, code_b := int(x[i]), int(y[i])
		if code_a == code_b do continue
		if code_a >= 128 || code_b >= 128 do return compare_lower_cased(x, y, i)
		if is_lower_ascii_letter(code_a) do code_a -= 32
		if is_lower_ascii_letter(code_b) do code_b -= 32
		if code_a != code_b do return code_a - code_b
	}
	switch {
	case len(x) < len(y): return -1
	case len(x) > len(y): return 1
	}
	return 0
}

// Not ASCII letters -> fallback to lower-casing the rest, starting with the characters that differ at unit `i`.
@(private = "file")
compare_lower_cased :: proc(x, y: $S, i: int) -> int {
	at := i
	when S == string {
		// Move to the start of the character. The bytes before `i` are equal in both.
		for at > 0 && x[at] & 0xC0 == 0x80 do at -= 1
		if at < i && x[at] >= 0xF0 {
			// Upstream compares the low surrogates alone if the high ones are equal, and they have no lower case.
			ca, wa := text_code_point_at(x, at)
			cb, wb := text_code_point_at(y, at)
			if wa == 4 && wb == 4 && (ca - 0x10000) >> 10 == (cb - 0x10000) >> 10 do return -1 if ca < cb else 1
		}
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return compare(
		text_to_lower_case(x[at:], context.temp_allocator),
		text_to_lower_case(y[at:], context.temp_allocator),
	)
}

is_ascii_digit :: proc(code: int) -> bool {return code >= '0' && code <= '9'}
is_lower_ascii_letter :: proc(code: int) -> bool {return code >= 'a' && code <= 'z'}
is_upper_ascii_letter :: proc(code: int) -> bool {return code >= 'A' && code <= 'Z'}

equals_ignore_case :: proc(a, b: $S) -> bool where S == string || S == string16 {
	when S == string {
		// Upstream compares UTF-16 lengths; case pairs can have different UTF-8 lengths.
		if len(a) != len(b) && utf16_length(a) != utf16_length(b) do return false
	} else {
		if len(a) != len(b) do return false
	}
	return compare_substring_ignore_case(a, b) == 0
}

// Upstream name: `equals`. Use Maybe-aware code at the call site for `undefined`.
strings_equals :: proc(a, b: $S, ignore_case := false) -> bool where S == string || S == string16 {
	return a == b || (ignore_case && equals_ignore_case(a, b))
}

starts_with_ignore_case :: proc(str: $S, candidate: S) -> bool where S == string || S == string16 {
	when S == string {
		end, ok := utf8_offset_forward(str, utf16_length(candidate))
		return ok && compare_substring_ignore_case(str[:end], candidate) == 0
	} else {
		return len(candidate) <= len(str) && compare_substring_ignore_case(str[:len(candidate)], candidate) == 0
	}
}

ends_with_ignore_case :: proc(str: $S, candidate: S) -> bool where S == string || S == string16 {
	when S == string {
		start, ok := utf8_offset_backward(str, utf16_length(candidate))
		return ok && compare_substring_ignore_case(str[start:], candidate) == 0
	} else {
		start := len(str) - len(candidate)
		return start >= 0 && compare_substring_ignore_case(str[start:], candidate) == 0
	}
}

// The byte offset after the first `units` UTF-16 code units. Fails inside a surrogate pair or after the end.
@(private)
utf8_offset_forward :: proc(s: string, units: int) -> (offset: int, ok: bool) {
	left := units
	for left > 0 && offset < len(s) {
		cp, w := text_code_point_at(s, offset)
		left -= 2 if cp >= 0x10000 else 1
		offset += w
	}
	return offset, left == 0
}

// The byte offset before the last `units` UTF-16 code units. Fails inside a surrogate pair or before the start.
@(private = "file")
utf8_offset_backward :: proc(s: string, units: int) -> (offset: int, ok: bool) {
	left := units
	offset = len(s)
	for left > 0 && offset > 0 {
		cp, w := text_code_point_before(s, offset)
		left -= 2 if cp >= 0x10000 else 1
		offset -= w
	}
	return offset, left == 0
}

// The length of the common prefix of the two strings, in units.
common_prefix_length :: proc(a, b: $S) -> int where S == string || S == string16 {
	n := min(len(a), len(b))
	for i in 0 ..< n do if a[i] != b[i] do return i
	return n
}

// The length of the common suffix of the two strings, in units.
common_suffix_length :: proc(a, b: $S) -> int where S == string || S == string16 {
	n := min(len(a), len(b))
	for i in 0 ..< n do if a[len(a) - 1 - i] != b[len(b) - 1 - i] do return i
	return n
}

// See http://en.wikipedia.org/wiki/Surrogate_pair
is_high_surrogate :: proc(char_code: int) -> bool {return 0xD800 <= char_code && char_code <= 0xDBFF}
is_low_surrogate :: proc(char_code: int) -> bool {return 0xDC00 <= char_code && char_code <= 0xDFFF}
compute_code_point :: proc(high_surrogate, low_surrogate: int) -> int {
	return ((high_surrogate - 0xD800) << 10) + (low_surrogate - 0xDC00) + 0x10000
}

// Get the code point that begins at `offset`, reading only below `length`. -1 for an offset outside of `str`.
get_next_code_point :: proc(str: string16, length, offset: int) -> int {
	if offset < 0 || offset >= len(str) do return -1
	cp, _ := text_code_point_at(str[:max(offset + 1, min(length, len(str)))], offset)
	return int(cp)
}

// The iterators borrow the text.
Code_Point_Iterator :: struct {
	str:    string16,
	offset: int,
}

code_point_iterator_create :: proc(str: string16, offset := 0) -> Code_Point_Iterator {return {str, offset}}

code_point_iterator_set_offset :: proc(it: ^Code_Point_Iterator, offset: int) {it.offset = offset}

// Like upstream, moves by one even before the start; the code point is -1 there.
code_point_iterator_prev_code_point :: proc(it: ^Code_Point_Iterator) -> int {
	if it.offset <= 0 || it.offset > len(it.str) {
		it.offset -= 1
		return -1
	}
	cp, w := text_code_point_before(it.str, it.offset)
	it.offset -= w
	return int(cp)
}

code_point_iterator_next_code_point :: proc(it: ^Code_Point_Iterator) -> int {
	cp := get_next_code_point(it.str, len(it.str), it.offset)
	it.offset += 2 if cp >= 0x10000 else 1
	return cp
}

code_point_iterator_eol :: proc(it: ^Code_Point_Iterator) -> bool {return it.offset >= len(it.str)}

Grapheme_Iterator :: struct {
	iterator: Code_Point_Iterator,
}

grapheme_iterator_create :: proc(str: string16, offset := 0) -> Grapheme_Iterator {return {{str, offset}}}

grapheme_iterator_offset :: proc(it: ^Grapheme_Iterator) -> int {return it.iterator.offset}

grapheme_iterator_next_grapheme_length :: proc(it: ^Grapheme_Iterator) -> int {
	iterator := &it.iterator
	initial_offset := iterator.offset
	break_type := get_grapheme_break_type(code_point_iterator_next_code_point(iterator))
	for !code_point_iterator_eol(iterator) {
		offset := iterator.offset
		next_type := get_grapheme_break_type(code_point_iterator_next_code_point(iterator))
		if break_between_grapheme_break_type(break_type, next_type) {
			iterator.offset = offset // move iterator back
			break
		}
		break_type = next_type
	}
	return iterator.offset - initial_offset
}

grapheme_iterator_prev_grapheme_length :: proc(it: ^Grapheme_Iterator) -> int {
	iterator := &it.iterator
	initial_offset := iterator.offset
	break_type := get_grapheme_break_type(code_point_iterator_prev_code_point(iterator))
	for iterator.offset > 0 {
		offset := iterator.offset
		prev_type := get_grapheme_break_type(code_point_iterator_prev_code_point(iterator))
		if break_between_grapheme_break_type(prev_type, break_type) {
			iterator.offset = offset // move iterator back
			break
		}
		break_type = prev_type
	}
	return initial_offset - iterator.offset
}

grapheme_iterator_eol :: proc(it: ^Grapheme_Iterator) -> bool {return code_point_iterator_eol(&it.iterator)}

next_char_length :: proc(str: string16, initial_offset: int) -> int {
	it := grapheme_iterator_create(str, initial_offset)
	return grapheme_iterator_next_grapheme_length(&it)
}

prev_char_length :: proc(str: string16, initial_offset: int) -> int {
	it := grapheme_iterator_create(str, initial_offset)
	return grapheme_iterator_prev_grapheme_length(&it)
}

get_char_containing_offset :: proc(str: string16, offset: int) -> (start_offset, end_offset: int) {
	at := offset
	if at > 0 && is_low_surrogate(text_char_code_at(str, at)) do at -= 1
	end_offset = at + next_char_length(str, at)
	start_offset = end_offset - prev_char_length(str, end_offset)
	return
}

// Whether `str` contains any Unicode character that is classified as "R" or "AL".
contains_rtl :: proc(str: $S) -> bool where S == string || S == string16 {
	for i := 0; i < len(str); {
		cp, w := text_code_point_at(str, i)
		if cp >= 0x5BE && unicode_in_ranges(cp, STRINGS_RTL_RANGES[:]) do return true
		i += w
	}
	return false
}

// Whether `str` contains only characters in the range 32 - 126 or \n, \r, \t.
is_basic_ascii :: proc(str: $S) -> bool where S == string || S == string16 {
	for i in 0 ..< len(str) {
		switch str[i] {
		case '\t', '\n', '\r', 0x20 ..= 0x7E:
		case: return false
		}
	}
	return true
}

// Source of the JS expression: LINE SEPARATOR (LS) or PARAGRAPH SEPARATOR (PS).
UNUSUAL_LINE_TERMINATORS :: "[\\u2028\\u2029]"

// Whether `str` contains unusual line terminators, like LS or PS.
contains_unusual_line_terminators :: proc(str: $S) -> bool where S == string || S == string16 {
	for i in 0 ..< len(str) {
		when S == string16 {
			if str[i] == 0x2028 || str[i] == 0x2029 do return true
		} else {
			if str[i] == 0xE2 && i + 2 < len(str) && str[i + 1] == 0x80 && (str[i + 2] == 0xA8 || str[i + 2] == 0xA9) do return true
		}
	}
	return false
}

// Treats the wide blocks of http://jrgraphix.net/research/unicode_blocks.php as 2 columns: CJK, Kana, Hangul, Yi
// (2E80-D7AF), CJK Compatibility Ideographs, and the fullwidth ASCII and symbol variants.
is_full_width_character :: proc(char_code: int) -> bool {
	return(
		(char_code >= 0x2E80 && char_code <= 0xD7AF) ||
		(char_code >= 0xF900 && char_code <= 0xFAFF) ||
		(char_code >= 0xFF01 && char_code <= 0xFF5E) ||
		(char_code >= 0xFFE0 && char_code <= 0xFFE6) \
	)
}

// A fast function (therefore imprecise) to check if code points are emojis.
is_emoji_imprecise :: proc(x: int) -> bool {
	switch x {
	case 0x1F1E6 ..= 0x1F1FF, 8986, 8987, 9200, 9203, 9728 ..= 10175, 11088, 11093, 127744 ..= 128591,
	     128640 ..= 128764, 128992 ..= 129008, 129280 ..= 129535, 129648 ..= 129782:
		return true
	}
	return false
}

UTF8_BOM_CHARACTER :: "\ufeff" // usable as string and as string16

starts_with_utf8_bom :: proc(str: $S) -> bool where S == string || S == string16 {
	return text_starts_with(str, S(UTF8_BOM_CHARACTER))
}

contains_uppercase_character :: proc(
	target: $S,
	ignore_escaped_chars := false,
) -> bool where S == string || S == string16 {
	s := target
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if ignore_escaped_chars {
		// Drops each backslash with the character after it, unless that is a line terminator.
		when S == string do buf := text_buffer(u8, len(s), context.temp_allocator)
		else do buf := text_buffer(u16, len(s), context.temp_allocator)
		for i := 0; i < len(target); {
			if target[i] == '\\' && i + 1 < len(target) {
				cp, w := text_code_point_at(target, i + 1)
				if cp != '\n' && cp != '\r' && cp != 0x2028 && cp != 0x2029 {
					i += 1 + (w if S == string else 1)
					continue
				}
			}
			append(&buf, target[i])
			i += 1
		}
		s = text_finish(buf)
	}
	return text_to_lower_case(s, context.temp_allocator) != s
}

// Produces 'a'-'z', followed by 'A'-'Z'... followed by 'a'-'z', etc.
single_letter_hash :: proc(n: int) -> u8 {
	r := n % 52
	return u8('a' + r) if r < 26 else u8('A' + r - 26)
}

//#region Unicode Grapheme Break

Grapheme_Break_Type :: enum u8 {
	Other                 = 0,
	Prepend               = 1,
	CR                    = 2,
	LF                    = 3,
	Control               = 4,
	Extend                = 5,
	Regional_Indicator    = 6,
	Spacing_Mark          = 7,
	L                     = 8,
	V                     = 9,
	T                     = 10,
	LV                    = 11,
	LVT                   = 12,
	ZWJ                   = 13,
	Extended_Pictographic = 14,
}

// http://www.unicode.org/reports/tr29/#Grapheme_Cluster_Boundary_Rules
@(private = "file")
break_between_grapheme_break_type :: proc(a, b: Grapheme_Break_Type) -> bool {
	// Let's make the common case a bit faster
	if a == .Other do return b != .Extend && b != .Spacing_Mark
	if a == .CR && b == .LF do return false // GB3
	if a == .Control || a == .CR || a == .LF do return true // GB4
	if b == .Control || b == .CR || b == .LF do return true // GB5
	if a == .L && (b == .L || b == .V || b == .LV || b == .LVT) do return false // GB6
	if (a == .LV || a == .V) && (b == .V || b == .T) do return false // GB7
	if (a == .LVT || a == .T) && b == .T do return false // GB8
	if b == .Extend || b == .ZWJ do return false // GB9
	if b == .Spacing_Mark do return false // GB9a
	if a == .Prepend do return false // GB9b
	// Upstream does not implement the next two rules entirely, to avoid introducing states.
	if a == .ZWJ && b == .Extended_Pictographic do return false // GB11
	if a == .Regional_Indicator && b == .Regional_Indicator do return false // GB12 & GB13
	return true // GB999
}

// -1 (a read outside of a text, NaN upstream) gives Other.
get_grapheme_break_type :: proc(code_point: int) -> Grapheme_Break_Type {
	if code_point < 0 do return .Other
	if code_point < 32 {
		if code_point == '\n' do return .LF
		if code_point == '\r' do return .CR
		return .Control
	}
	if code_point < 127 do return .Other
	cp := u32(code_point)
	node_count := len(STRINGS_GRAPHEME_BREAK_DATA) / 3
	node_index := 1
	for node_index < node_count {
		if cp < STRINGS_GRAPHEME_BREAK_DATA[3 * node_index] do node_index = 2 * node_index
		else if cp > STRINGS_GRAPHEME_BREAK_DATA[3 * node_index + 1] do node_index = 2 * node_index + 1
		else do return Grapheme_Break_Type(STRINGS_GRAPHEME_BREAK_DATA[3 * node_index + 2])
	}
	return .Other
}

//#endregion

// The offset after performing a left delete on the given string, while considering unicode grapheme/emoji rules.
get_left_delete_offset :: proc(offset: int, str: string16) -> int {
	if offset == 0 do return 0
	if emoji_offset, ok := get_offset_before_last_emoji_component(offset, str); ok do return emoji_offset
	// Otherwise, just skip a single code point.
	it := code_point_iterator_create(str, offset)
	code_point_iterator_prev_code_point(&it)
	return it.offset
}

@(private = "file")
CODE_POINT_ZWJ :: 0x200D
@(private = "file")
CODE_POINT_EMOJI_VARIANT_SELECTOR :: 0xFE0F
@(private = "file")
CODE_POINT_ENCLOSING_KEY_CAP :: 0x20E3

// See https://www.unicode.org/reports/tr51/tr51-14.html#EBNF_and_Regex for the structure of emojis.
@(private = "file")
get_offset_before_last_emoji_component :: proc(initial_offset: int, str: string16) -> (offset: int, ok: bool) {
	it := code_point_iterator_create(str, initial_offset)
	code_point := code_point_iterator_prev_code_point(&it)
	// Skip modifiers
	for is_emoji_modifier(code_point) ||
	    code_point == CODE_POINT_EMOJI_VARIANT_SELECTOR ||
	    code_point == CODE_POINT_ENCLOSING_KEY_CAP {
		if it.offset == 0 do return 0, false // Cannot skip modifier, no preceding emoji base.
		code_point = code_point_iterator_prev_code_point(&it)
	}
	// Expect base emoji
	if !is_emoji_imprecise(code_point) do return 0, false
	result := it.offset
	if result > 0 {
		// Skip an optional ZWJ that combines multiple emojis, without checking that it actually does.
		if code_point_iterator_prev_code_point(&it) == CODE_POINT_ZWJ do result = it.offset
	}
	return result, true
}

@(private = "file")
is_emoji_modifier :: proc(code_point: int) -> bool {return 0x1F3FB <= code_point && code_point <= 0x1F3FF}

NO_BREAK_WHITESPACE :: "\u00a0" // usable as string and as string16

Ambiguous_Characters :: struct {
	confusable_dictionary: map[u32]u32, // code point -> ASCII code point
	code_points:           [dynamic]u32, // the keys, in upstream's insertion order
}

@(private = "file")
ambiguous_cache: map[string]^Ambiguous_Characters

@(private = "file")
ambiguous_pairs :: proc(locale: string) -> (pairs: []u32, ok: bool) {
	for i := 0; ; i += 1 {
		entry := strings_ambiguous_locale(i) or_break
		if entry.locale == locale do return entry.pairs, true
	}
	return
}

// Borrowed; instances are cached per locale list and live as long as the process. Main thread only.
ambiguous_characters_get_instance :: proc(locales: []string) -> ^Ambiguous_Characters {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	key := text_join_utf8(locales, ",", context.temp_allocator)
	if cached, ok := ambiguous_cache[key]; ok do return cached

	context.allocator = runtime.heap_allocator()
	filtered := make([dynamic]string, 0, len(locales) + 1, context.temp_allocator)
	for l in locales {
		if _, known := ambiguous_pairs(l); known && !text_starts_with(l, "_") do append(&filtered, l)
	}
	if len(filtered) == 0 do append(&filtered, "_default")

	result := new(Ambiguous_Characters)
	set :: proc(c: ^Ambiguous_Characters, cp, ascii: u32) {
		if cp not_in c.confusable_dictionary do append(&c.code_points, cp)
		c.confusable_dictionary[cp] = ascii
	}
	common, _ := ambiguous_pairs("_common")
	for i := 0; i < len(common); i += 2 do set(result, common[i], common[i + 1])

	// Language specific characters: those in the lists of all locales, with the value of the first list.
	first, _ := ambiguous_pairs(filtered[0])
	outer: for i := 0; i < len(first); i += 2 {
		for other in filtered[1:] {
			pairs, _ := ambiguous_pairs(other)
			found := false
			for k := 0; k < len(pairs); k += 2 do if pairs[k] == first[i] {
				found = true
				break
			}
			if !found do continue outer
		}
		set(result, first[i], first[i + 1])
	}
	if ambiguous_cache == nil do ambiguous_cache = make(map[string]^Ambiguous_Characters)
	ambiguous_cache[text_clone_utf8(key)] = result
	return result
}

// The locale names are static; the slice is owned by the caller.
ambiguous_characters_get_locales :: proc(allocator := context.allocator) -> []string {
	result := make([dynamic]string, 0, 16, allocator)
	for i := 0; ; i += 1 {
		entry := strings_ambiguous_locale(i) or_break
		if !text_starts_with(entry.locale, "_") do append(&result, entry.locale)
	}
	return result[:]
}

ambiguous_characters_is_ambiguous :: proc(c: ^Ambiguous_Characters, code_point: int) -> bool {
	return code_point >= 0 && u32(code_point) in c.confusable_dictionary
}

ambiguous_characters_contains_ambiguous_character :: proc(c: ^Ambiguous_Characters, str: string16) -> bool {
	for i := 0; i < len(str); {
		cp, w := text_code_point_at(str, i)
		if cp in c.confusable_dictionary do return true
		i += w
	}
	return false
}

// The basic ASCII code point that the given code point can be confused with.
ambiguous_characters_get_primary_confusable :: proc(
	c: ^Ambiguous_Characters,
	code_point: int,
) -> (
	ascii: int,
	ok: bool,
) {
	if code_point < 0 do return
	value := c.confusable_dictionary[u32(code_point)] or_return
	return int(value), true
}

// Borrowed from `c`.
ambiguous_characters_get_confusable_code_points :: proc(c: ^Ambiguous_Characters) -> []u32 {return c.code_points[:]}

invisible_characters_is_invisible_character :: proc(code_point: int) -> bool {
	if code_point < 0 do return false
	lo, hi := 0, len(STRINGS_INVISIBLE_CHARACTERS)
	cp := u32(code_point)
	for lo < hi {
		mid := (lo + hi) / 2
		if STRINGS_INVISIBLE_CHARACTERS[mid] == cp do return true
		if STRINGS_INVISIBLE_CHARACTERS[mid] < cp do lo = mid + 1
		else do hi = mid
	}
	return false
}

// Like upstream, a plain space counts too.
invisible_characters_contains_invisible_character :: proc(str: string16) -> bool {
	for i := 0; i < len(str); {
		cp, w := text_code_point_at(str, i)
		if cp == 0x20 || invisible_characters_is_invisible_character(int(cp)) do return true
		i += w
	}
	return false
}

// Sorted, static.
invisible_characters_code_points :: proc() -> []u32 {return STRINGS_INVISIBLE_CHARACTERS[:]}
