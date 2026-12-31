// Ported from pierre/packages/wat-tools/wat/{scan,common}.wat (Apache-2.0)
// Byte classes, vector helpers and the 16-bytes-per-step scans every lexer is built from.
// Wide loads may run into the slack or past an embedded range's end; matches there are clamped.
#+private
package highlights

import "base:intrinsics"
import "core:math/bits"
import "core:simd"

// --- byte classes ---
// Lexers hold a byte in a u32, so that `c - 'a' <= 25` wraps for bytes below 'a'.

Byte_Set :: distinct bit_set[0 ..< 128;u128]

UPPER :: Byte_Set {
	'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M',
	'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z',
}
LOWER :: Byte_Set {
	'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm',
	'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z',
}
LETTERS :: UPPER | LOWER
DIGITS :: Byte_Set{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9'}

in_set :: #force_inline proc "contextless" (c: u32, set: Byte_Set) -> bool {return c < 128 && int(c) in set}
is_digit :: #force_inline proc "contextless" (c: u32) -> bool {return c - '0' <= 9}
is_upper :: #force_inline proc "contextless" (c: u32) -> bool {return c - 'A' <= 25}
is_lower :: #force_inline proc "contextless" (c: u32) -> bool {return c - 'a' <= 25}
is_letter :: #force_inline proc "contextless" (c: u32) -> bool {return (c | 32) - 'a' <= 25}
is_hex :: #force_inline proc "contextless" (c: u32) -> bool {return is_digit(c) || (c | 32) - 'a' <= 5}
is_blank :: #force_inline proc "contextless" (c: u32) -> bool {return c == ' ' || c == '\t'}
is_newline :: #force_inline proc "contextless" (c: u32) -> bool {return c == '\n' || c == '\r'}
// Space or \t \n \v \f \r.
is_space :: #force_inline proc "contextless" (c: u32) -> bool {return c == ' ' || c - 9 <= 4}

// Bytes >= 0x80 count as identifier bytes, so no token boundary falls inside a UTF-8 code point.
is_ident_start :: #force_inline proc "contextless" (c: u32) -> bool {
	return c >= 0x80 || is_letter(c) || c == '_' || c == '$'
}
// `is_ident_start` without `$`.
is_name_start :: #force_inline proc "contextless" (c: u32) -> bool {
	return c >= 0x80 || is_letter(c) || c == '_'
}
IDENT_CONTINUE :: LETTERS | DIGITS | Byte_Set{'_', '$'}
is_ident_continue :: #force_inline proc "contextless" (c: u32) -> bool {
	return c >= 0x80 || in_set(c, IDENT_CONTINUE)
}

leading_zeros :: #force_inline proc "contextless" (v: u32) -> u32 {return intrinsics.count_leading_zeros(v)}
trailing_zeros :: #force_inline proc "contextless" (v: u32) -> u32 {return intrinsics.count_trailing_zeros(v)}
count_ones :: #force_inline proc "contextless" (v: u32) -> u32 {return intrinsics.count_ones(v)}
rotate_left :: #force_inline proc "contextless" (v, n: u32) -> u32 {return bits.rotate_left32(v, int(n & 31))}

// --- vectors ---

Vec :: #simd[16]u8

splat :: #force_inline proc "contextless" (c: u32) -> Vec {return Vec(u8(c))}
vec_eq :: #force_inline proc "contextless" (a, b: Vec) -> Vec {return simd.lanes_eq(a, b)}
vec_ne :: #force_inline proc "contextless" (a, b: Vec) -> Vec {return simd.lanes_ne(a, b)}
vec_le :: #force_inline proc "contextless" (a, b: Vec) -> Vec {return simd.lanes_le(a, b)}
vec_ge :: #force_inline proc "contextless" (a, b: Vec) -> Vec {return simd.lanes_ge(a, b)}
vec_gt_signed :: #force_inline proc "contextless" (a, b: Vec) -> Vec {
	return simd.lanes_gt(transmute(#simd[16]i8)a, transmute(#simd[16]i8)b)
}
vec_or :: #force_inline proc "contextless" (a, b: Vec) -> Vec {return a | b}
vec_and :: #force_inline proc "contextless" (a, b: Vec) -> Vec {return a & b}
vec_xor :: #force_inline proc "contextless" (a, b: Vec) -> Vec {return a ~ b}
vec_sub :: #force_inline proc "contextless" (a, b: Vec) -> Vec {return a - b}
// One bit for each lane whose high bit is set.
bitmask :: #force_inline proc "contextless" (v: Vec) -> u32 {
	return u32(transmute(u16)intrinsics.simd_extract_msbs(v))
}

// --- scans over [h.ptr, h.end) ---
// A cursor already at or past the end stays where it is: a lexer may overshoot a clamped `h.end` on
// purpose, and moving back would emit bytes twice.

// To the next CR or LF, or to the end.
scan_to_line_end :: proc(h: ^Lexer) {
	for h.ptr < h.end {
		w := load128(h, h.ptr)
		if mask := bitmask(vec_eq(w, splat('\n')) | vec_eq(w, splat('\r'))); mask != 0 {
			h.ptr += trailing_zeros(mask)
			break
		}
		h.ptr += 16
	}
	h.ptr = min(h.ptr, h.end)
}

// Past the closing `*/`, or to the end. The cursor starts after the opening `/*`.
scan_block_comment_end :: proc(h: ^Lexer) {
	for h.ptr < h.end {
		stars := vec_eq(load128(h, h.ptr), splat('*'))
		if bitmask(stars) != 0 {
			if mask := bitmask(stars & vec_eq(load128(h, h.ptr + 1), splat('/'))); mask != 0 {
				h.ptr += trailing_zeros(mask) + 2
				break
			}
		}
		h.ptr += 16
	}
	h.ptr = min(h.ptr, h.end)
}

// The next `q`, backslash (if esc) or CR/LF (if nl) in [p, stop), or stop.
scan_find_special :: proc(h: ^Lexer, p, stop, q: u32, esc, nl: bool) -> u32 {
	p := p
	if p >= stop do return p
	// disabled classes compare against q, which keeps the loop free of branches
	qv := splat(q)
	ev := splat('\\') if esc else qv
	nv := splat('\n') if nl else qv
	rv := splat('\r') if nl else qv
	for {
		w := load128(h, p)
		if mask := bitmask(vec_eq(w, qv) | vec_eq(w, ev) | vec_eq(w, nv) | vec_eq(w, rv)); mask != 0 {
			p += trailing_zeros(mask)
			break
		}
		p += 16
		if p >= stop do break
	}
	return min(p, stop)
}

// Over ASCII whitespace. Empty and one-byte gaps, the common case, never set up a vector.
scan_whitespace :: proc(h: ^Lexer) {
	if h.ptr >= h.end || !is_space(byte_at(h, h.ptr)) do return
	h.ptr += 1
	if h.ptr >= h.end || !is_space(byte_at(h, h.ptr)) do return
	for h.ptr < h.end {
		w := load128(h, h.ptr)
		mask := bitmask(vec_eq(w, splat(' ')) | vec_le(w - splat(9), splat(4))) ~ 0xffff
		if mask != 0 {
			h.ptr += trailing_zeros(mask)
			break
		}
		h.ptr += 16
	}
	h.ptr = min(h.ptr, h.end)
}

// Over [A-Za-z0-9_], bytes >= 0x80 and the extra byte x.
scan_ident_run :: proc(h: ^Lexer, x: u32) {
	if h.ptr >= h.end do return
	for {
		w := load128(h, h.ptr)
		word := vec_le((w | splat(32)) - splat('a'), splat(25)) | w // high bits of w mark bytes >= 0x80
		word |= vec_le(w - splat('0'), splat(9)) | vec_eq(w, splat('_')) | vec_eq(w, splat(x))
		mask := bitmask(word) ~ 0xffff
		if mask != 0 {
			h.ptr += trailing_zeros(mask)
			break
		}
		h.ptr += 16
		if h.ptr >= h.end do break
	}
	h.ptr = min(h.ptr, h.end)
}

// The next a, b or c in [p, h.end), or h.end.
scan_find3 :: proc(h: ^Lexer, p, a, b, c: u32) -> u32 {
	for p := p; p < h.end; p += 16 {
		w := load128(h, p)
		if mask := bitmask(vec_eq(w, splat(a)) | vec_eq(w, splat(b)) | vec_eq(w, splat(c))); mask != 0 {
			return min(p + trailing_zeros(mask), h.end)
		}
	}
	return h.end
}

lex_find_either :: proc(h: ^Lexer, p, a, b: u32) -> u32 {
	for p := p; p < h.end; p += 16 {
		w := load128(h, p)
		if mask := bitmask(vec_eq(w, splat(a)) | vec_eq(w, splat(b))); mask != 0 {
			return min(p + trailing_zeros(mask), h.end)
		}
	}
	return h.end
}

lex_find_byte :: proc(h: ^Lexer, p, a: u32) -> u32 {
	for p := p; p < h.end; p += 16 {
		if mask := bitmask(vec_eq(load128(h, p), splat(a))); mask != 0 {
			return min(p + trailing_zeros(mask), h.end)
		}
	}
	return h.end
}

// The end of at most `limit` hex digits from p. Escapes cover only the digits present, so a short
// `\uXX` never takes the string's closing quote.
scan_hex_run :: proc(h: ^Lexer, p, limit: u32) -> u32 {
	p := p
	stop := min(p + limit, h.end)
	for p < stop && is_hex(byte_at(h, p)) do p += 1
	return p
}

// Scans a nested region with two-byte delimiters, given in source byte order (`pack32("/*")`).
// Returns the depth left at the end, or 0 when it closed.
lex_nested_scan :: proc(h: ^Lexer, depth, open, close: u32) -> u32 {
	depth := depth
	o0, o1 := splat(open & 255), splat(open >> 8 & 255)
	c0, c1 := splat(close & 255), splat(close >> 8 & 255)
	for {
		for h.ptr < h.end {
			w, next := load128(h, h.ptr), load128(h, h.ptr + 1)
			mask := bitmask(vec_eq(w, o0) & vec_eq(next, o1) | vec_eq(w, c0) & vec_eq(next, c1))
			if mask != 0 {
				h.ptr += trailing_zeros(mask)
				break
			}
			h.ptr += 16
		}
		// a pair whose second byte lies at or past the end does not count
		if h.ptr + 1 >= h.end {
			h.ptr = h.end
			return depth
		}
		opens := load16(h, h.ptr) == open
		h.ptr += 2
		depth = depth + 1 if opens else depth - 1
		if depth == 0 do return 0
	}
}

// Copies a word as lowercase ASCII to `to` (LOWER_SCRATCH) and returns its length, or 0 when it is
// longer than any keyword.
lex_lower_copy :: proc(h: ^Lexer, lhs, rhs, to: u32) -> u32 {
	n := rhs - lhs
	if n > 31 do return 0
	for i in 0 ..< n {
		c := byte_at(h, lhs + i)
		h.src[to + i] = u8(c + 32 if is_upper(c) else c)
	}
	return n
}

// --- keyword tables ---

// Words are 2 to 31 bytes long, separated by spaces.
Keyword_Group :: struct {
	value: u32,
	words: string,
}

// Declare one per word list, with an @(init) procedure that calls keyword_table_init.
Keyword_Table :: struct {
	groups:  []Keyword_Group,
	words:   []Keyword,
	buckets: []u16, // open addressing: index into words plus one, 0 when free
}

@(private = "file")
Keyword :: struct {
	text:  string,
	group: u32, // 1-based
}

@(private = "file")
keyword_hash :: #force_inline proc "contextless" (first2, last, size: u32) -> u32 {
	v := first2 | last << 16 | size << 24
	v = (v ~ v >> 16) * 0xe51fac89
	return v ~ v >> 15
}

@(private = "file")
keyword_storage: [1 << 20]u8 // word and bucket arrays of every table; they live as long as the program

@(private = "file")
keyword_storage_used: int

@(private = "file")
keyword_alloc :: proc "contextless" ($T: typeid, count: int) -> []T {
	at := (keyword_storage_used + align_of(T) - 1) & ~int(align_of(T) - 1)
	keyword_storage_used = at + count * size_of(T)
	if keyword_storage_used > len(keyword_storage) do intrinsics.trap() // raise keyword_storage's size
	return ([^]T)(&keyword_storage[at])[:count]
}

// Runs before main, on one thread; the tables are read-only afterwards.
keyword_table_init :: proc "contextless" (t: ^Keyword_Table) {
	count := 0
	for g in t.groups {
		count += 1
		for c in transmute([]u8)g.words do count += int(c == ' ')
	}
	size := 4
	for size < count * 2 do size *= 2
	t.words = keyword_alloc(Keyword, count)
	t.buckets = keyword_alloc(u16, size)
	n := 0
	for g, i in t.groups {
		rest := g.words
		for len(rest) > 0 {
			cut := 0
			for cut < len(rest) && rest[cut] != ' ' do cut += 1
			word := rest[:cut]
			rest = rest[min(cut + 1, len(rest)):]
			t.words[n] = {word, u32(i) + 1}
			n += 1
			slot := keyword_hash(u32(word[0]) | u32(word[1]) << 8, u32(word[cut - 1]), u32(cut))
			for t.buckets[slot & u32(size - 1)] != 0 do slot += 1
			t.buckets[slot & u32(size - 1)] = u16(n)
		}
	}
}

// The 1-based index of the word's group, or 0 when [start, end) is not in the table.
keyword_group :: proc(h: ^Lexer, t: ^Keyword_Table, start, end: u32) -> u32 {
	size := end - start
	if size - 2 > 29 || int(end) > len(h.src) do return 0
	word := string(h.src[start:end])
	mask := u32(len(t.buckets) - 1)
	slot := keyword_hash(u32(word[0]) | u32(word[1]) << 8, u32(word[size - 1]), size)
	for {
		entry := t.buckets[slot & mask]
		if entry == 0 do return 0
		if k := t.words[entry - 1]; k.text == word do return k.group
		slot += 1
	}
}

// The value of the word's group, or NONE. A group may itself hold NONE to exclude its words.
keyword_value :: proc(h: ^Lexer, t: ^Keyword_Table, start, end: u32) -> u32 {
	g := keyword_group(h, t, start, end)
	return NONE if g == 0 else t.groups[g - 1].value
}

mem_load_vec :: #force_inline proc "contextless" (bytes: []u8) -> Vec {
	return intrinsics.unaligned_load((^Vec)(raw_data(bytes)))
}
