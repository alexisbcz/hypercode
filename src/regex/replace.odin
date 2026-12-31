// Ported from vscode/src/vs/editor/contrib/find/browser/replacePattern.ts and vscode/src/vs/base/common/search.ts (MIT)
package hc_regex

import "base:runtime"

// A static string, or a reference to a match.
Replace_Piece :: struct {
	static_value: string16,
	match_index:  int,   // -1 for a static piece
	alternates:   []int, // $<name>: every group of that name, when there are several
	case_ops:     []u8,  // of 'u', 'U', 'l', 'L'
}

// Owned by the caller: replace_pattern_destroy.
Replace_Pattern :: struct {
	pieces:    []Replace_Piece,
	allocator: runtime.Allocator,
}

replace_pattern_from_static_value :: proc(value: string16, allocator := context.allocator) -> Replace_Pattern {
	pieces := make([]Replace_Piece, 1, allocator)
	pieces[0] = {
		static_value = clone_units(transmute([]u16)value, allocator),
		match_index  = -1,
	}
	return {pieces, allocator}
}

replace_pattern_destroy :: proc(p: ^Replace_Pattern) {
	for piece in p.pieces {
		delete_units(piece.static_value, p.allocator)
		delete(piece.alternates, p.allocator)
		delete(piece.case_ops, p.allocator)
	}
	delete(p.pieces, p.allocator)
	p^ = {}
}

replace_pattern_has_replacement_patterns :: proc(p: Replace_Pattern) -> bool {
	return !(len(p.pieces) == 0 || (len(p.pieces) == 1 && p.pieces[0].match_index < 0))
}

@(private = "file")
clone_units :: proc(units: []u16, allocator: runtime.Allocator) -> string16 {
	if len(units) == 0 {
		return ""
	}
	out := make([]u16, len(units), allocator)
	copy(out, units)
	return transmute(string16)out
}

// ReplacePieceBuilder
@(private = "file")
Builder :: struct {
	source:          []u16,
	last_char_index: int,
	pieces:          [dynamic]Replace_Piece,
	static_piece:    [dynamic]u16,
	case_ops:        [dynamic]u8, // waiting for the next match reference
	allocator:       runtime.Allocator,
}

@(private = "file")
emit_unchanged :: proc(b: ^Builder, to: int) {
	append(&b.static_piece, ..b.source[b.last_char_index:max(to, b.last_char_index)])
	b.last_char_index = to
}

@(private = "file")
emit_static :: proc(b: ^Builder, value: u16, to: int) {
	append(&b.static_piece, value)
	b.last_char_index = to
}

@(private = "file")
flush_static :: proc(b: ^Builder) {
	if len(b.static_piece) != 0 {
		append(&b.pieces, Replace_Piece{static_value = clone_units(b.static_piece[:], b.allocator), match_index = -1})
		clear(&b.static_piece)
	}
}

@(private = "file")
emit_match_index :: proc(b: ^Builder, index: int, to: int, alternates: []int = nil) {
	flush_static(b)
	piece := Replace_Piece {
		match_index = index,
		alternates  = alternates,
	}
	if len(b.case_ops) > 0 {
		piece.case_ops = make([]u8, len(b.case_ops), b.allocator)
		copy(piece.case_ops, b.case_ops[:])
	}
	append(&b.pieces, piece)
	clear(&b.case_ops)
	b.last_char_index = to
}

// \n        => inserts a LF
// \t        => inserts a TAB
// \\        => inserts a "\"
// \u        => upper-cases one character in a match
// \U        => upper-cases ALL remaining characters in a match
// \l        => lower-cases one character in a match
// \L        => lower-cases ALL remaining characters in a match
// \E        => ends the case modifiers given before it
// $$        => inserts a "$"
// $& and $0 => inserts the matched substring
// $n        => where n is a non-negative integer less than 100, inserts the nth parenthesized submatch string
// $<name>   => inserts the named group; only when names, normally Program.names, is not empty, as in ECMAScript
// everything else stays untouched
//
// \E and $<name> are not in upstream. The result owns all its memory; names is not kept.
parse_replace_string :: proc(
	replace_string: string16,
	names: []Group_Name = nil,
	allocator := context.allocator,
) -> Replace_Pattern {
	s := transmute([]u16)replace_string
	b := Builder {
		source    = s,
		allocator = allocator,
	}
	b.pieces.allocator = allocator
	b.static_piece.allocator = allocator
	b.case_ops.allocator = allocator
	defer delete(b.static_piece)
	defer delete(b.case_ops)

	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' {
			i += 1
			if i >= len(s) {
				break // string ends with a \
			}
			switch s[i] {
			case '\\':
				emit_unchanged(&b, i - 1)
				emit_static(&b, '\\', i + 1)
			case 'n':
				emit_unchanged(&b, i - 1)
				emit_static(&b, '\n', i + 1)
			case 't':
				emit_unchanged(&b, i - 1)
				emit_static(&b, '\t', i + 1)
			case 'u', 'U', 'l', 'L':
				emit_unchanged(&b, i - 1)
				b.last_char_index = i + 1
				append(&b.case_ops, u8(s[i]))
			case 'E':
				emit_unchanged(&b, i - 1)
				b.last_char_index = i + 1
				clear(&b.case_ops)
			}
			continue
		}
		if s[i] != '$' {
			continue
		}
		i += 1
		if i >= len(s) {
			break // string ends with a $
		}
		switch s[i] {
		case '$':
			emit_unchanged(&b, i - 1)
			emit_static(&b, '$', i + 1)
		case '0', '&':
			emit_unchanged(&b, i - 1)
			emit_match_index(&b, 0, i + 1)
		case '1' ..= '9':
			index := int(s[i] - '0')
			start := i - 1
			if i + 1 < len(s) && s[i + 1] >= '0' && s[i + 1] <= '9' {
				i += 1
				index = index * 10 + int(s[i] - '0')
			}
			emit_unchanged(&b, start)
			emit_match_index(&b, index, i + 1)
		case '<':
			if len(names) == 0 {
				continue
			}
			end := i + 1
			for end < len(s) && s[end] != '>' {
				end += 1
			}
			if end == len(s) {
				continue
			}
			name := transmute(string16)s[i + 1:end]
			count, first := 0, 0
			for n in names {
				if n.name == name {
					if count == 0 {
						first = n.index
					}
					count += 1
				}
			}
			emit_unchanged(&b, i - 1)
			if count == 0 {
				b.last_char_index = end + 1 // an unknown name inserts nothing
			} else {
				alternates: []int
				if count > 1 {
					alternates = make([]int, count, allocator)
					k := 0
					for n in names {
						if n.name == name {
							alternates[k] = n.index
							k += 1
						}
					}
				}
				emit_match_index(&b, first, end + 1, alternates)
			}
			i = end
		}
	}
	emit_unchanged(&b, len(s))
	flush_static(&b)
	return {b.pieces[:], allocator}
}

// matches are the strings of the match, as match_strings returns them, or nil. The caller owns the result.
build_replace_string :: proc(
	p: Replace_Pattern,
	matches: []string16,
	preserve_case := false,
	allocator := context.allocator,
) -> string16 {
	out := make([dynamic]u16, allocator)
	append_replace_string(&out, p, matches, preserve_case)
	if len(out) == 0 {
		delete(out)
		return ""
	}
	return transmute(string16)out[:]
}

// The same, added to a buffer.
append_replace_string :: proc(out: ^[dynamic]u16, p: Replace_Pattern, matches: []string16, preserve_case := false) {
	if !replace_pattern_has_replacement_patterns(p) {
		value := transmute([]u16)p.pieces[0].static_value if len(p.pieces) > 0 else nil
		if preserve_case {
			append_case_preserved(out, transmute([]u16)matches[0] if len(matches) > 0 else nil, value)
		} else {
			append(out, ..value)
		}
		return
	}
	for piece in p.pieces {
		if piece.match_index < 0 {
			append(out, ..transmute([]u16)piece.static_value)
			continue
		}
		index := piece.match_index
		for alternate in piece.alternates {
			if alternate < len(matches) && len(matches[alternate]) > 0 {
				index = alternate
				break
			}
		}
		digits: [2]u16
		match, tail := substitute(index, matches, &digits)
		op := 0
		for part in ([2][]u16{match, tail}) {
			for u, i in part {
				if op >= len(piece.case_ops) {
					append(out, ..part[i:])
					break
				}
				switch piece.case_ops[op] {
				case 'U':
					append_upper(out, {u})
				case 'u':
					append_upper(out, {u})
					op += 1
				case 'L':
					append_lower(out, {u})
				case 'l':
					append_lower(out, {u})
					op += 1
				}
			}
		}
	}
}

// ReplacePattern._substitute: the match, and the digits of the index that turned out to be text. A reference to a
// group that doesn't exist stays as it was written.
@(private = "file")
substitute :: proc(match_index: int, matches: []string16, digits: ^[2]u16) -> (match, tail: []u16) {
	if len(matches) == 0 {
		return nil, nil
	}
	if match_index == 0 {
		return transmute([]u16)matches[0], nil
	}
	first := len(digits)
	for index := match_index; index > 0; index /= 10 {
		if index < len(matches) {
			return transmute([]u16)matches[index], digits[first:]
		}
		first -= 1
		digits[first] = '0' + u16(index % 10)
	}
	return DOLLAR[:], digits[first:]
}
@(private = "file", rodata)
DOLLAR := [1]u16{'$'}

// Gives pattern the letter case of matches[0]. The caller owns the result.
build_replace_string_with_case_preserved :: proc(
	matches: []string16,
	pattern: string16,
	allocator := context.allocator,
) -> string16 {
	out := make([dynamic]u16, 0, len(pattern), allocator)
	append_case_preserved(&out, transmute([]u16)matches[0] if len(matches) > 0 else nil, transmute([]u16)pattern)
	return transmute(string16)out[:]
}

@(private = "file")
append_case_preserved :: proc(out: ^[dynamic]u16, match, pattern: []u16) {
	if len(match) == 0 {
		append(out, ..pattern)
		return
	}
	hyphens := have_equal_parts(match, pattern, '-')
	underscores := have_equal_parts(match, pattern, '_')
	if hyphens != underscores {
		separator: u16 = '-' if hyphens else '_'
		m, p := match, pattern
		for {
			match_end, pattern_end := index_of(m, separator), index_of(p, separator)
			append_case_preserved(out, m[:match_end], p[:pattern_end])
			if pattern_end == len(p) {
				return
			}
			append(out, separator)
			m, p = m[match_end + 1:], p[pattern_end + 1:]
		}
	}
	switch {
	case is_upper_text(match):
		append_upper(out, pattern)
	case is_lower_text(match):
		append_lower(out, pattern)
	case len(pattern) > 0 && !is_lower_text(match[:1]):
		append_upper(out, pattern[:1])
		append(out, ..pattern[1:])
	case len(pattern) > 0 && !is_upper_text(match[:1]):
		append_lower(out, pattern[:1])
		append(out, ..pattern[1:])
	case:
		append(out, ..pattern) // we don't understand its pattern yet
	}
}

// validateSpecificSpecialCharacter: both have the character, and equally often.
@(private = "file")
have_equal_parts :: proc(match, pattern: []u16, separator: u16) -> bool {
	in_match, in_pattern := 0, 0
	for u in match {
		in_match += int(u == separator)
	}
	for u in pattern {
		in_pattern += int(u == separator)
	}
	return in_match > 0 && in_match == in_pattern
}

@(private = "file")
index_of :: proc(s: []u16, unit: u16) -> int {
	for u, i in s {
		if u == unit {
			return i
		}
	}
	return len(s)
}
