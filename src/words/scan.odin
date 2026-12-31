// Ported from pierre/packages/words/src/scan.wat (Apache-2.0)
#+private
package words

import "core:bytes"

// Scanners over a byte slice and a [p, end) range, so they serve the input, the definition
// pool and the output alike. `end` may lie past the slice's end: reads there give 0.

byte_at :: #force_inline proc "contextless" (s: []u8, p: u32) -> u8 {
	return p < u32(len(s)) ? s[p] : 0
}

// Whether `word` starts at `p`.
has_at :: #force_inline proc "contextless" (s: []u8, p: u32, word: string) -> bool {
	return int(p) + len(word) <= len(s) && string(s[p:][:len(word)]) == word
}

// `has_at` for a `word` of lowercase letters and other bytes with bit 5 set, in any case.
has_fold_at :: proc "contextless" (s: []u8, p: u32, word: string) -> bool {
	if int(p) + len(word) > len(s) do return false
	for i in 0 ..< len(word) {
		if s[int(p) + i] | 0x20 != word[i] do return false
	}
	return true
}

in_ranges :: proc "contextless" (table: []Code_Range, cp: u32) -> bool {
	lo, hi := 0, len(table)
	for lo < hi {
		mid := (lo + hi) >> 1
		if cp < table[mid].lo {
			hi = mid
		} else {
			if cp <= table[mid].hi do return true
			lo = mid + 1
		}
	}
	return false
}

is_space_byte :: #force_inline proc "contextless" (ch: u8) -> bool {
	return ch == ' ' || ch == '\t'
}

// CommonMark whitespace: space, tab, LF, VT, FF, CR.
is_white_byte :: #force_inline proc "contextless" (ch: u8) -> bool {
	return ch == ' ' || ch - 9 <= 4
}

is_digit :: #force_inline proc "contextless" (ch: u8) -> bool {
	return ch - '0' <= 9
}

is_alpha :: #force_inline proc "contextless" (ch: u8) -> bool {
	return (ch | 32) - 'a' <= 25
}

is_alnum :: #force_inline proc "contextless" (ch: u8) -> bool {
	return is_alpha(ch) || is_digit(ch)
}

// The 32 ASCII punctuation characters.
is_ascii_punct :: #force_inline proc "contextless" (ch: u8) -> bool {
	return ch - 33 <= 93 && !is_alnum(ch)
}

// A set of ASCII bytes, as two halves.
Byte_Set :: struct {
	lo, hi: u64,
}

byte_in :: #force_inline proc "contextless" (ch: u8, set: Byte_Set) -> bool {
	return ch < 128 && (ch >= 64 ? set.hi : set.lo) >> (ch & 63) & 1 != 0
}

// General category P or S.
is_punct_cp :: proc "contextless" (cp: u32) -> bool {
	return cp < 128 ? is_ascii_punct(u8(cp)) : in_ranges(PUNCT_RANGES[:], cp)
}

// The Zs category plus tab, LF, VT, FF and CR.
is_white_cp :: proc "contextless" (cp: u32) -> bool {
	if cp < 128 do return is_white_byte(u8(cp))
	return cp == 0xa0 || cp == 0x1680 || cp - 0x2000 <= 10 || cp == 0x202f || cp == 0x205f || cp == 0x3000
}

is_cjk_cp :: proc "contextless" (cp: u32) -> bool {
	return cp >= 0x1100 && in_ranges(CJK_RANGES[:], cp)
}

// The class of a character beside a delimiter run: 2 whitespace, 1 punctuation, 0 other.
cp_class :: proc "contextless" (cp: u32) -> u32 {
	return is_white_cp(cp) ? 2 : u32(is_punct_cp(cp))
}

// The cjk option lets a `*` or `~` run between other characters flank a CJK neighbour, as
// markdown-it-cjk-friendly does. `before` ends at `at` and `after` follows the run of `ch`. A
// variation selector after a character other than a space separator stands for that
// character, which this returns in place of `before`, for `_` too. `side` is whether either
// neighbour is CJK and `ch` is not `_`.
cjk_prev :: proc "contextless" (s: []u8, at, base, before, after: u32, ch: u8) -> (prev: u32, side: bool) {
	prev = before
	side = is_cjk_cp(after)
	if before - 0xfe00 <= 14 {
		two := utf8_before(s, at - 3, base)
		side |= is_cjk_cp(two) || (before == 0xfe01 && (two - 0x2018) & ~u32(5) == 0)
		// Tab and line breaks are not space separators; 0 is the start.
		if two < 32 ? two - 1 < 31 : !is_white_cp(two) do prev = two
	} else {
		side |= is_cjk_cp(before) || before - 0xe0100 <= 0xef
	}
	return prev, side && ch != '_'
}

// Decode the UTF-8 sequence at `p`. NUL and each maximal ill-formed subpart decode to U+FFFD.
utf8_at :: proc "contextless" (s: []u8, p, end: u32) -> (cp, next: u32) {
	if p >= end do return 0, p
	ch := byte_at(s, p)
	next = p + 1
	if ch - 1 < 0x7f do return u32(ch), next
	if ch - 0xc2 > 0x32 do return 0xfffd, next
	n := 1 + int(ch >= 0xe0) + int(ch >= 0xf0)
	cp = u32(ch) & (0x7f >> uint(n + 1))
	// The second byte's range is narrower after E0, ED, F0 and F4.
	lo: u8 = ch == 0xe0 ? 0xa0 : ch == 0xf0 ? 0x90 : 0x80
	hi: u8 = ch == 0xed ? 0x9f : ch == 0xf4 ? 0x8f : 0xbf
	for ; n > 0; n -= 1 {
		if next >= end do return 0xfffd, next
		ch = byte_at(s, next)
		if ch < lo || ch > hi do return 0xfffd, next
		cp = cp << 6 | u32(ch & 0x3f)
		next += 1
		lo, hi = 0x80, 0xbf
	}
	return cp, next
}

// Decode the character that ends at `p`; 0 at the start.
utf8_before :: proc "contextless" (s: []u8, p, start: u32) -> u32 {
	if p <= start do return 0
	q := p - 1
	for s[q] & 0xc0 == 0x80 && q > start && p - q < 4 do q -= 1
	cp, next := utf8_at(s, q, p)
	// A sequence that ends early leaves stray continuation bytes before `p`.
	return next == p ? cp : 0xfffd
}

find_byte :: proc "contextless" (s: []u8, p, end: u32, ch: u8) -> u32 {
	if p >= end do return end
	stop := min(end, u32(len(s)))
	if p >= stop do return end
	i := bytes.index_byte(s[p:stop], ch)
	return i < 0 ? end : p + u32(i)
}

skip_space :: proc "contextless" (s: []u8, p, end: u32) -> u32 {
	q := p
	for q < end && is_space_byte(byte_at(s, q)) do q += 1
	return q
}

skip_ws :: proc "contextless" (s: []u8, p, end: u32) -> u32 {
	q := p
	for q < end && is_white_byte(byte_at(s, q)) do q += 1
	return q
}

// Trim spaces and tabs from the right of [start, p).
trim_space_back :: proc "contextless" (s: []u8, p, start: u32) -> u32 {
	q := p
	for q > start && is_space_byte(s[q - 1]) do q -= 1
	return q
}

// The end of the run of `ch` from `p`.
run_end :: proc "contextless" (s: []u8, p, end: u32, ch: u8) -> u32 {
	q := p
	for q < end && byte_at(s, q) == ch do q += 1
	return min(q, end)
}

// The next `|` or `\` in a table row.
find_cell_boundary :: proc "contextless" (s: []u8, p, end: u32) -> u32 {
	q := p
	for q < end && s[q] | 32 != '|' do q += 1
	return min(q, end)
}

// The first CR, LF or the end of the input.
find_line_end :: proc "contextless" (c: ^Context, p: u32) -> u32 {
	if p >= c.eof do return c.eof
	#no_bounds_check for q in p ..< c.eof {
		if c.text[q] == '\n' || c.text[q] == '\r' do return q
	}
	return c.eof
}

// The start of the line after one that ends at `end`.
line_after :: proc "contextless" (c: ^Context, end: u32) -> u32 {
	if end >= c.eof do return end
	return end + 1 + u32(c.text[end] == '\r' && c.text[end + 1] == '\n')
}

// Whether a line that starts with `ch` may open or close a block: tab, LF, CR, space, `#`, `*`,
// `+`, `-`, digits, `:`, `<`, `=`, `>`, `[`, `_`, backtick, `|`, `~`, and `$` with the math option.
may_start_block :: proc "contextless" (c: ^Context, ch: u8) -> bool {
	return byte_in(ch, {0x77ff2c0900002600, 0x5000000188000000}) || (ch == '$' && c.config.math)
}

// Bytes that a paragraph scan must stop at. Without them a run of lines is literal text that
// needs neither inline analysis nor escaping: NUL, LF, CR, `!`, `"`, `&`, `*`, `.`, `:`, `<`,
// `>`, `@`, `[`, `\`, `]`, `_`, backtick, `~`, and `$` with the math option.
paragraph_stop :: #force_inline proc "contextless" (c: ^Context, ch: u8) -> bool {
	return byte_in(ch, {0x5400444600002401, 0x40000001b8000001}) || (ch == '$' && c.config.math)
}

// Scan ordinary lines of a root paragraph. After inline syntax, collect more lines with a
// newline scan. Stops before a possible block start or CR. Returns the bounds of the last
// line, which stays separate for table conversion. The caller has checked the first byte.
find_plain_paragraph_run :: proc(c: ^Context, start: u32) -> (beg, end: u32) {
	beg = start
	p := start
	lines := 0
	defer c.plain_run_joined = lines >= 2
	c.plain_run_literal = true
	literal: for {
		#no_bounds_check for p < c.eof && !paragraph_stop(c, c.text[p]) do p += 1
		if p >= c.eof do return beg, c.eof
		switch c.text[p] {
		case '\n':
			// Spaces before a line break may make a hard break. Those before the end of the
			// input go when the leaf closes.
			if is_space_byte(c.text[p - 1]) {
				c.plain_run_literal = false
				break literal
			}
			next := p + 1
			if next >= c.eof || may_start_block(c, c.text[next]) do return beg, p
			beg = next
			lines += 1
		case '\r':
			c.plain_run_literal = false
			return beg, p
		case '.':
			if has_fold_at(c.text[:], p - 3, "www") {
				c.plain_run_literal = false
				break literal
			}
		case:
			c.plain_run_literal = false
			break literal
		}
		p += 1
	}
	for {
		p = find_line_end(c, p)
		if p >= c.eof || c.text[p] != '\n' do return beg, p
		next := p + 1
		if next >= c.eof || may_start_block(c, c.text[next]) do return beg, p
		beg = next
		lines += 1
		p = next
	}
}
