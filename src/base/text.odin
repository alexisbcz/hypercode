// Written for Hypercode: ECMAScript `String.prototype` semantics for `string` and `string16`, used by the files ported
// from vscode/src/vs/base/common (MIT). Offsets are in units of the argument type: bytes for `string`, UTF-16 code
// units for `string16`. Procedures that take an allocator return memory owned by the caller; all others borrow.
package base

import "base:runtime"
import "core:slice"

// A growable text in the encoding of S. `u8` units build a `string`, `u16` units a `string16`.
text_append_code_point :: proc(buf: ^[dynamic]$E, cp: u32) where E == u8 || E == u16 {
	when E == u16 {
		if cp >= 0x10000 {
			append(buf, u16(0xD800 + ((cp - 0x10000) >> 10)), u16(0xDC00 + ((cp - 0x10000) & 0x3FF)))
		} else {
			append(buf, u16(cp))
		}
	} else {
		switch {
		case cp < 0x80: append(buf, u8(cp))
		case cp < 0x800: append(buf, u8(0xC0 | cp >> 6), u8(0x80 | cp & 0x3F))
		case cp >= 0xD800 && cp <= 0xDFFF: append(buf, 0xEF, 0xBF, 0xBD) // lone surrogates have no UTF-8 form
		case cp < 0x10000: append(buf, u8(0xE0 | cp >> 12), u8(0x80 | cp >> 6 & 0x3F), u8(0x80 | cp & 0x3F))
		case: append(buf, u8(0xF0 | cp >> 18), u8(0x80 | cp >> 12 & 0x3F), u8(0x80 | cp >> 6 & 0x3F), u8(0x80 | cp & 0x3F))
		}
	}
}

text_append_utf8 :: proc(buf: ^[dynamic]u8, s: string) {append(buf, ..transmute([]u8)s)}
text_append_utf16 :: proc(buf: ^[dynamic]u16, s: string16) {append(buf, ..text_units(s))}
text_append_utf8_to_utf16 :: proc(buf: ^[dynamic]u16, s: string) {
	for i := 0; i < len(s); {
		cp, w := text_code_point_at(s, i)
		text_append_code_point(buf, cp)
		i += w
	}
}
text_append_utf16_to_utf8 :: proc(buf: ^[dynamic]u8, s: string16) {
	for i := 0; i < len(s); {
		cp, w := text_code_point_at(s, i)
		text_append_code_point(buf, cp)
		i += w
	}
}
text_append :: proc {
	text_append_utf8,
	text_append_utf16,
	text_append_utf8_to_utf16,
	text_append_utf16_to_utf8,
}

text_buffer :: proc($E: typeid, capacity: int, allocator: runtime.Allocator) -> [dynamic]E {
	return make([dynamic]E, 0, capacity, allocator)
}

text_finish_utf8 :: proc(buf: [dynamic]u8) -> string {return string(buf[:])}
text_finish_utf16 :: proc(buf: [dynamic]u16) -> string16 {return string16(buf[:])}
text_finish :: proc {
	text_finish_utf8,
	text_finish_utf16,
}

// The UTF-16 code units of `s`, borrowed.
text_units :: proc(s: string16) -> []u16 {return transmute([]u16)s}

text_clone_utf8 :: proc(s: string, allocator := context.allocator) -> string {
	return string(slice.clone(transmute([]u8)s, allocator))
}
text_clone_utf16 :: proc(s: string16, allocator := context.allocator) -> string16 {
	return string16(slice.clone(text_units(s), allocator))
}
text_clone :: proc {
	text_clone_utf8,
	text_clone_utf16,
}

text_delete_utf16 :: proc(s: string16, allocator := context.allocator) {delete(text_units(s), allocator)}

string_to_utf16 :: proc(s: string, allocator := context.allocator) -> string16 {
	buf := text_buffer(u16, len(s), allocator)
	text_append(&buf, s)
	return text_finish(buf)
}

// Lone surrogates become U+FFFD.
utf16_to_string :: proc(s: string16, allocator := context.allocator) -> string {
	buf := text_buffer(u8, len(s) + len(s) / 2, allocator)
	text_append(&buf, s)
	return text_finish(buf)
}

// JS `length` of the text that `s` encodes.
utf16_length :: proc(s: string) -> (n: int) {
	for i := 0; i < len(s); {
		cp, w := text_code_point_at(s, i)
		n += 2 if cp >= 0x10000 else 1
		i += w
	}
	return
}

// The code point at `i` and its width in units. Malformed UTF-8 gives U+FFFD of width 1, a lone surrogate gives itself.
text_code_point_at :: proc(s: $S, i: int) -> (cp: u32, width: int) where S == string || S == string16 #no_bounds_check {
	when S == string16 {
		a := u32(s[i])
		if a >= 0xD800 && a <= 0xDBFF && i + 1 < len(s) {
			b := u32(s[i + 1])
			if b >= 0xDC00 && b <= 0xDFFF do return ((a - 0xD800) << 10) + (b - 0xDC00) + 0x10000, 2
		}
		return a, 1
	} else {
		a := u32(s[i])
		if a < 0x80 do return a, 1
		n := 0
		lo, hi: u32 = 0x80, 0xBF
		switch a {
		case 0xC2 ..= 0xDF: n, cp = 1, a & 0x1F
		case 0xE0: n, cp, lo = 2, a & 0x0F, 0xA0
		case 0xED: n, cp, hi = 2, a & 0x0F, 0x9F
		case 0xE1 ..= 0xEC, 0xEE, 0xEF: n, cp = 2, a & 0x0F
		case 0xF0: n, cp, lo = 3, a & 0x07, 0x90
		case 0xF1 ..= 0xF3: n, cp = 3, a & 0x07
		case 0xF4: n, cp, hi = 3, a & 0x07, 0x8F
		case: return 0xFFFD, 1
		}
		if i + n >= len(s) do return 0xFFFD, 1
		for k in 1 ..= n {
			b := u32(s[i + k])
			if b < lo || b > hi do return 0xFFFD, 1
			lo, hi = 0x80, 0xBF
			cp = cp << 6 | b & 0x3F
		}
		return cp, n + 1
	}
}

// The code point that ends right before `i` (i > 0) and its width.
text_code_point_before :: proc(s: $S, i: int) -> (cp: u32, width: int) where S == string || S == string16 {
	when S == string16 {
		if i > 1 {
			c, w := text_code_point_at(s, i - 2)
			if w == 2 do return c, 2
		}
		return u32(s[i - 1]), 1
	} else {
		for back in 1 ..= min(4, i) {
			if s[i - back] & 0xC0 == 0x80 do continue
			c, w := text_code_point_at(s, i - back)
			if w == back do return c, w
			break
		}
		return 0xFFFD, 1
	}
}

// `charCodeAt`; -1 stands for the NaN of an out-of-range read.
text_char_code_at :: proc(s: $S, i: int) -> int where S == string || S == string16 {
	return int(s[i]) if i >= 0 && i < len(s) else -1
}

text_starts_with :: proc(s: $S, prefix: S, offset := 0) -> bool where S == string || S == string16 {
	return offset >= 0 && offset + len(prefix) <= len(s) && s[offset:offset + len(prefix)] == prefix
}

text_ends_with :: proc(s: $S, suffix: S) -> bool where S == string || S == string16 {
	return len(suffix) <= len(s) && s[len(s) - len(suffix):] == suffix
}

// `indexOf`; `from` is clamped to the text.
text_index_of :: proc(s: $S, needle: S, from := 0) -> int where S == string || S == string16 {
	start := clamp(from, 0, len(s))
	if len(needle) == 0 do return start
	first := needle[0]
	for i := start; i + len(needle) <= len(s); i += 1 {
		if s[i] == first && s[i:i + len(needle)] == needle do return i
	}
	return -1
}

// `lastIndexOf`; a match may start at `from` at the latest.
text_last_index_of :: proc(s: $S, needle: S, from := max(int)) -> int where S == string || S == string16 {
	for i := min(max(from, 0), len(s) - len(needle)); i >= 0; i -= 1 {
		if s[i:i + len(needle)] == needle do return i
	}
	return -1
}

text_includes :: proc(s: $S, needle: S) -> bool where S == string || S == string16 {
	return text_index_of(s, needle) >= 0
}

// `split` with a non-empty separator. The parts borrow from `s`; the slice is owned by the caller.
text_split :: proc(s: $S, separator: S, allocator := context.allocator) -> []S where S == string || S == string16 {
	parts := make([dynamic]S, 0, 8, allocator)
	last := 0
	for {
		at := text_index_of(s, separator, last)
		if at < 0 do break
		append(&parts, s[last:at])
		last = at + len(separator)
	}
	append(&parts, s[last:])
	return parts[:]
}

text_join_utf8 :: proc(parts: []string, separator: string, allocator := context.allocator) -> string {
	buf := text_buffer(u8, 0, allocator)
	for p, i in parts {
		if i > 0 do text_append(&buf, separator)
		text_append(&buf, p)
	}
	return text_finish(buf)
}
text_join_utf16 :: proc(parts: []string16, separator: string16, allocator := context.allocator) -> string16 {
	buf := text_buffer(u16, 0, allocator)
	for p, i in parts {
		if i > 0 do text_append(&buf, separator)
		text_append(&buf, p)
	}
	return text_finish(buf)
}
text_join :: proc {
	text_join_utf8,
	text_join_utf16,
}

text_concat_utf8 :: proc(allocator: runtime.Allocator, parts: ..string) -> string {return text_join_utf8(parts, "", allocator)}
text_concat_utf16 :: proc(allocator: runtime.Allocator, parts: ..string16) -> string16 {
	return text_join_utf16(parts, "", allocator)
}

@(private)
text_replace_byte :: proc(s: string, from, to: u8, allocator := context.allocator) -> string {
	out := slice.clone(transmute([]u8)s, allocator)
	for &c in out do if c == from do c = to
	return string(out)
}

// The characters of the JS regex class `\s`, which are also the ones that `trim` removes.
text_is_white_space :: proc(cp: u32) -> bool {
	switch cp {
	case 9 ..= 13, 0x20, 0xA0, 0x1680, 0x2000 ..= 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: return true
	}
	return false
}

// The characters of the JS regex class `\w`.
text_is_word_char :: proc(cp: u32) -> bool {
	switch cp {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_': return true
	}
	return false
}

// `trimStart`, borrowed.
text_trim_start :: proc(s: $S) -> S where S == string || S == string16 {
	i := 0
	for i < len(s) {
		cp, w := text_code_point_at(s, i)
		if !text_is_white_space(cp) do break
		i += w
	}
	return s[i:]
}

// `trimEnd`, borrowed.
text_trim_end :: proc(s: $S) -> S where S == string || S == string16 {
	i := len(s)
	for i > 0 {
		cp, w := text_code_point_before(s, i)
		if !text_is_white_space(cp) do break
		i -= w
	}
	return s[:i]
}

// `trim`, borrowed.
text_trim :: proc(s: $S) -> S where S == string || S == string16 {return text_trim_end(text_trim_start(s))}

@(private)
unicode_in_ranges :: proc(cp: u32, table: [][2]u32) -> bool #no_bounds_check {
	lo, hi := 0, len(table)
	for lo < hi {
		mid := (lo + hi) / 2
		if cp < table[mid][0] do hi = mid
		else if cp > table[mid][1] do lo = mid + 1
		else do return true
	}
	return false
}

@(private)
unicode_find_row :: proc(cp: u32, table: [][$N]u32) -> int #no_bounds_check {
	lo, hi := 0, len(table)
	for lo < hi {
		mid := (lo + hi) / 2
		if cp < table[mid][0] do hi = mid
		else if cp > table[mid][0] do lo = mid + 1
		else do return mid
	}
	return -1
}

// The full lower or upper case mapping of one code point, without the Final_Sigma context.
@(private)
unicode_case_map :: proc(cp: u32, upper: bool) -> (out: [3]u32, count: int) {
	if cp < 0x80 {
		c := cp
		if upper && c >= 'a' && c <= 'z' do c -= 32
		if !upper && c >= 'A' && c <= 'Z' do c += 32
		return {c, 0, 0}, 1
	}
	single := UNICODE_UPPER_SINGLE[:] if upper else UNICODE_LOWER_SINGLE[:]
	if row := unicode_find_row(cp, single); row >= 0 do return {single[row][1], 0, 0}, 1
	multi := UNICODE_UPPER_MULTI[:] if upper else UNICODE_LOWER_MULTI[:]
	if row := unicode_find_row(cp, multi); row >= 0 {
		m := multi[row]
		return {m[1], m[2], m[3]}, 3 if m[3] != 0 else 2
	}
	return {cp, 0, 0}, 1
}

@(private = "file")
is_final_sigma :: proc(s: $S, at, width: int) -> bool {
	i := at
	before := false
	for i > 0 {
		cp, w := text_code_point_before(s, i)
		i -= w
		if unicode_in_ranges(cp, UNICODE_CASE_IGNORABLE[:]) do continue
		before = unicode_in_ranges(cp, UNICODE_CASED[:])
		break
	}
	if !before do return false
	for i = at + width; i < len(s); {
		cp, w := text_code_point_at(s, i)
		i += w
		if unicode_in_ranges(cp, UNICODE_CASE_IGNORABLE[:]) do continue
		return !unicode_in_ranges(cp, UNICODE_CASED[:])
	}
	return true
}

@(private = "file")
case_convert :: proc(buf: ^[dynamic]$E, s: $S, upper: bool) {
	for i := 0; i < len(s); {
		cp, w := text_code_point_at(s, i)
		if !upper && cp == 0x3A3 && is_final_sigma(s, i, w) {
			text_append_code_point(buf, 0x3C2)
		} else {
			mapped, n := unicode_case_map(cp, upper)
			if n == 1 && mapped[0] == cp do text_append(buf, s[i:i + w]) // keeps malformed input as it is
			else do for k in 0 ..< n do text_append_code_point(buf, mapped[k])
		}
		i += w
	}
}

text_to_lower_case_utf8 :: proc(s: string, allocator := context.allocator) -> string {
	buf := text_buffer(u8, len(s), allocator)
	case_convert(&buf, s, false)
	return text_finish(buf)
}
text_to_lower_case_utf16 :: proc(s: string16, allocator := context.allocator) -> string16 {
	buf := text_buffer(u16, len(s), allocator)
	case_convert(&buf, s, false)
	return text_finish(buf)
}
// `toLowerCase`. The result can be longer than the input.
text_to_lower_case :: proc {
	text_to_lower_case_utf8,
	text_to_lower_case_utf16,
}

text_to_upper_case_utf8 :: proc(s: string, allocator := context.allocator) -> string {
	buf := text_buffer(u8, len(s), allocator)
	case_convert(&buf, s, true)
	return text_finish(buf)
}
text_to_upper_case_utf16 :: proc(s: string16, allocator := context.allocator) -> string16 {
	buf := text_buffer(u16, len(s), allocator)
	case_convert(&buf, s, true)
	return text_finish(buf)
}
// `toUpperCase`. The result can be longer than the input.
text_to_upper_case :: proc {
	text_to_upper_case_utf8,
	text_to_upper_case_utf16,
}

// `a < b` of JS strings: compares UTF-16 code units, which differs from byte order for supplementary code points.
text_less :: proc(a, b: $S) -> bool where S == string || S == string16 {
	n := min(len(a), len(b))
	for i in 0 ..< n {
		x, y := a[i], b[i]
		if x == y do continue
		when S == string {
			// Lead bytes F0..F4 encode surrogate pairs (D800..DFFF), which sort before U+E000..U+FFFF (EE, EF).
			if x >= 0xF0 && (y == 0xEE || y == 0xEF) do return true
			if y >= 0xF0 && (x == 0xEE || x == 0xEF) do return false
		}
		return x < y
	}
	return len(a) < len(b)
}
