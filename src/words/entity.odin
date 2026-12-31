// Ported from pierre/packages/words/src/entity.wat (Apache-2.0)
#+private
package words

import "core:mem"

// Append `cp` as UTF-8, with U+FFFD for what HTML calls a disallowed code point: NUL, a
// surrogate, or a value past U+10FFFF.
append_utf8 :: proc(dst: ^[dynamic]u8, code_point: u32) {
	cp := code_point
	if cp == 0 || cp > 0x10ffff || cp - 0xd800 <= 0x7ff do cp = 0xfffd
	switch {
	case cp < 0x80:
		append(dst, u8(cp))
	case cp < 0x800:
		append(dst, 0xc0 | u8(cp >> 6), 0x80 | u8(cp & 0x3f))
	case cp < 0x10000:
		append(dst, 0xe0 | u8(cp >> 12), 0x80 | u8(cp >> 6 & 0x3f), 0x80 | u8(cp & 0x3f))
	case:
		append(
			dst,
			0xf0 | u8(cp >> 18),
			0x80 | u8(cp >> 12 & 0x3f),
			0x80 | u8(cp >> 6 & 0x3f),
			0x80 | u8(cp & 0x3f),
		)
	}
}

find_entity :: proc "contextless" (name: string) -> int {
	lo, hi := 0, len(ENTITIES)
	for lo < hi {
		mid := (lo + hi) >> 1
		if ENTITIES[mid].name < name {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo < len(ENTITIES) && ENTITIES[lo].name == name ? lo : -1
}

// Match an entity or numeric character reference at the `&` at `p`. Returns the bytes
// consumed, or 0, and its value: a code point, or -1 less the index of a named entity.
entity_match :: proc "contextless" (s: []u8, p, end: u32) -> (n: u32, value: i32) {
	q := p + 1
	if q >= end do return
	if byte_at(s, q) == '#' {
		q += 1
		if q >= end do return
		// At most six hexadecimal or seven decimal digits.
		hex := byte_at(s, q) | 32 == 'x'
		if hex do q += 1
		cp: u32
		digits := 0
		for q < end {
			ch := byte_at(s, q)
			d := ch - '0'
			if d > 9 {
				d = (ch | 32) - 87
				if !hex || d - 10 > 5 do break
			}
			cp = u32(d) + cp * (hex ? 16 : 10)
			digits += 1
			if digits > (hex ? 6 : 7) do break
			q += 1
		}
		if digits == 0 || q >= end || byte_at(s, q) != ';' do return
		return q + 1 - p, i32(cp)
	}
	if !is_alpha(byte_at(s, q)) do return
	stop := min(end, p + 33)
	q = find_byte(s, q, stop, ';')
	if q >= stop do return
	at := find_entity(string(s[p + 1:q]))
	if at < 0 do return
	return q + 1 - p, -1 - i32(at)
}

// Append the text of a value from `entity_match`.
append_entity :: proc(dst: ^[dynamic]u8, value: i32) {
	if value >= 0 {
		append_utf8(dst, u32(value))
		return
	}
	cps := ENTITIES[-1 - value].cp
	append_utf8(dst, cps[0])
	if cps[1] != 0 do append_utf8(dst, cps[1])
}

// The text of a value from `entity_match`, in `buf` of at least eight bytes.
entity_text :: proc(buf: []u8, value: i32) -> []u8 {
	dst := mem.buffer_from_slice(buf)
	append_entity(&dst, value)
	return dst[:]
}
