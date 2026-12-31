// Ported from pierrecomputer/pierre/packages/patches/src/tokenize.wat (Apache-2.0)
package patches

import "base:intrinsics"
import "core:bytes"
import "core:mem"

@(private)
Tokens :: enum {
	Chars, // code points
	Words, // words, runs of spaces, newlines, other characters
	Lines, // lines with their "\n" or "\r\n"
}

// The code point at s[i] and its byte length. A malformed byte is one token of value 0x110000 + byte, so it
// never equals a real character.
@(private)
decode_cp :: proc "contextless" (s: []u8, i: int) -> (cp: u32, size: int) {
	b := u32(s[i])
	if b < 0x80 do return b, 1
	bad := 0x110000 + b
	n: int
	switch b {
	case 0xc2 ..= 0xdf:
		n = 2
	case 0xe0 ..= 0xef:
		n = 3
	case 0xf0 ..= 0xf4:
		n = 4
	case:
		return bad, 1
	}
	if i + n > len(s) do return bad, 1
	cp = b & (0x7f >> uint(n))
	for c in s[i + 1:i + n] {
		if c & 0xc0 != 0x80 do return bad, 1
		cp = cp << 6 | u32(c & 0x3f)
	}
	return cp, n
}

// UTF-16 units of the tokens [tok, tok + count).
@(private)
utf16_units :: proc(ws: ^Workspace, side: ^Side, tok, count: int, ascii: bool) -> int {
	from, to := int(side.offs[tok]), int(side.offs[tok + count])
	if ascii do return to - from
	s := ws.text[side.base + from:side.base + to]
	n := 0
	i := 0
	HIGH :: u64(0x8080808080808080)
	for ; i + 8 <= len(s); i += 8 {
		// one per byte that is not 10xxxxxx, one more per lead byte 1111xxxx
		v := load64(raw_data(s[i:]))
		cont := v & (~v << 1) & HIGH
		lead4 := v & (v << 1) & (v << 2) & (v << 3) & HIGH
		n += 8 - int(intrinsics.count_ones(cont)) + int(intrinsics.count_ones(lead4))
	}
	for b in s[i:] {
		if b & 0xc0 != 0x80 do n += 1
		if b >= 0xf0 do n += 1
	}
	return n
}

// JavaScript `\s` without "\n" and "\r", for code points from 0x80.
@(private)
is_space_not_newline :: proc "contextless" (c: u32) -> bool {
	switch c {
	case 0xa0, 0x1680, 0x2000 ..= 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff:
		return true
	}
	return false
}

// Whitespace of JavaScript's String.trim.
@(private)
is_trim_space :: proc "contextless" (c: u32) -> bool {
	if c < 0x80 do return c >= 9 && c <= 13 || c == ' '
	return is_space_not_newline(c)
}

// Fills the token offsets of a side and, for chars, the ids (the code points themselves).
@(private)
tokenize :: proc(ws: ^Workspace, side: ^Side, tokens: Tokens) -> Error {
	if !set_len(&side.offs, side.size + 2) do return .Out_Of_Memory
	s := ws.text[side.base:side.base + side.size]
	offs := side.offs[:]
	n := 0
	switch tokens {
	case .Chars:
		if !set_len(&side.ids, side.size + 1) do return .Out_Of_Memory
		for i := 0; i < len(s); n += 1 {
			cp, w := decode_cp(s, i)
			offs[n] = u32(i)
			side.ids[n] = cp
			i += w
		}
		offs[n] = u32(len(s))
	case .Words:
		n = tokenize_words(s, offs)
	case .Lines:
		offs[0] = 0
		for i := 0; i < len(s); {
			at := bytes.index_byte(s[i:], '\n')
			i = len(s) if at < 0 else i + at + 1
			n += 1
			offs[n] = u32(i)
		}
	}
	side.count = n
	return .None
}

@(private = "file")
Word_Class :: enum u8 {
	Other,
	Word,
	Space,
	None,
}

@(private = "file")
word_class :: proc "contextless" (c: u32) -> Word_Class {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_':
		return .Word
	case '\t', '\v', '\f', ' ':
		return .Space
	case 0 ..< 0x80:
		return .Other
	// jsdiff's extendedWordChars
	case 0xad, 0xc0 ..= 0xd6, 0xd8 ..= 0xf6, 0xf8 ..= 0x2c6, 0x2c8 ..= 0x2d7, 0x2de ..= 0x2ff, 0x1e00 ..= 0x1eff:
		return .Word
	}
	return .Space if is_space_not_newline(c) else .Other
}

// jsdiff's regex (\r?\n)|[word]+|[^\S\n\r]+|[^word]: a token starts where the class changes and at every
// character of class Other, except the "\n" of "\r\n".
@(private = "file")
tokenize_words :: proc(s: []u8, offs: []u32) -> int {
	n := 0
	prev := Word_Class.None
	after_cr := false
	for i := 0; i < len(s); {
		cp, w := decode_cp(s, i)
		class := word_class(cp)
		if class != prev || (class == .Other && !(after_cr && cp == '\n')) {
			offs[n] = u32(i)
			n += 1
		}
		prev = class
		after_cr = cp == '\r'
		i += w
	}
	offs[n] = u32(len(s))
	return n
}

// Clears the intern table for `total` tokens (load factor at most 1/2).
@(private)
intern_init :: proc(ws: ^Workspace, total: int) -> Error {
	if total > 0x08000000 do return .Out_Of_Memory
	size := 16
	for size < 2 * total do size *= 2
	if !set_len(&ws.table, size) do return .Out_Of_Memory
	mem.zero_slice(ws.table[:])
	return .None
}

// Gives every token an id. A key of up to 3 bytes is its own id (bytes | length << 24), a longer one gets its
// table slot | 1 << 31. With `trim`, keys leave out leading and trailing whitespace.
@(private)
intern_all :: proc(ws: ^Workspace, side: ^Side, trim: bool) -> Error {
	if !set_len(&side.ids, side.count) do return .Out_Of_Memory
	text := raw_data(ws.text)
	mask := u32(len(ws.table) - 1)
	for i in 0 ..< side.count {
		start, end := side.base + int(side.offs[i]), side.base + int(side.offs[i + 1])
		if trim do start, end = trim_range(ws.text[:], start, end)
		size := end - start
		if size < 4 {
			id := u32(size) << 24
			for j in 0 ..< size do id |= u32(text[start + j]) << (uint(j) * 8)
			side.ids[i] = id
			continue
		}
		slot := hash_token(text[start:], size, ws.hash_mul) & mask
		for {
			s := &ws.table[slot]
			if s.start == 0 {
				s^ = {u32(start) + 1, u32(size)}
				break
			}
			if int(s.size) == size && mem.compare_ptrs(&text[s.start - 1], &text[start], size) == 0 do break
			slot = (slot + 1) & mask
		}
		side.ids[i] = slot | 1 << 31
	}
	return .None
}

@(private = "file")
trim_range :: proc(text: []u8, from, to: int) -> (start, end: int) {
	start, end = from, to
	for start < end {
		cp, w := decode_cp(text[:end], start)
		if !is_trim_space(cp) do break
		start += w
	}
	for end > start {
		at := end - 1
		for at > start && text[at] & 0xc0 == 0x80 do at -= 1
		cp, _ := decode_cp(text[:end], at)
		if !is_trim_space(cp) do break
		end = at
	}
	return
}
