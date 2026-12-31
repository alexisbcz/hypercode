// Ported from pierre/packages/words/src/{out,render}.wat (Apache-2.0)
#+private
package words

import "core:strconv"

out_byte :: #force_inline proc(c: ^Context, ch: u8) {
	append(&c.out, ch)
}

out_str :: #force_inline proc(c: ^Context, s: string) {
	append(&c.out, s)
}

out_num :: proc(c: ^Context, v: u32) {
	append_number(&c.out, v)
}

out_spaces :: proc(c: ^Context, n: u32) {
	for _ in 0 ..< n do append(&c.out, ' ')
}

// Append text escaped for HTML content and double-quoted attributes. NUL is U+FFFD.
append_escaped :: proc(dst: ^[dynamic]u8, text: []u8) {
	from := 0
	for ch, i in text {
		entity: string
		switch ch {
		case 0:
			entity = "\uFFFD"
		case '"':
			entity = "&quot;"
		case '&':
			entity = "&amp;"
		case '<':
			entity = "&lt;"
		case '>':
			entity = "&gt;"
		case:
			continue
		}
		append(dst, ..text[from:i])
		append(dst, entity)
		from = i + 1
	}
	append(dst, ..text[from:])
}

// Append text as it is, with U+FFFD for NUL.
append_literal :: proc(dst: ^[dynamic]u8, text: []u8) {
	from := 0
	for ch, i in text {
		if ch != 0 do continue
		append(dst, ..text[from:i])
		append(dst, "\uFFFD")
		from = i + 1
	}
	append(dst, ..text[from:])
}

append_text :: #force_inline proc(dst: ^[dynamic]u8, text: []u8, escape: bool) {
	if escape {
		append_escaped(dst, text)
	} else {
		append_literal(dst, text)
	}
}

// What to undo in a source range before writing it.
Clean_Flag :: enum u8 {
	Entities,
	Backslashes,
}

Clean_Flags :: bit_set[Clean_Flag;u8]

// ASCII bytes that Houdini leaves alone in a URL: letters, digits and !#$%()*+,-./:;=?@_~
URL_SAFE :: Byte_Set{0xafffff3a00000000, 0x47fffffe87ffffff}

// Append [start, end) percent-encoded, and escaped for an attribute with `escape`.
append_href :: proc(dst: ^[dynamic]u8, s: []u8, start, end: u32, flags: Clean_Flags, formatted: bool, escape := true) {
	literal := false // the byte at `p` was escaped, so it is literal even if it is `&` or `\`
	for p := start; p < end; {
		ch := byte_at(s, p)
		if byte_in(ch, URL_SAFE) {
			append(dst, ch)
			literal = false
			p += 1
			continue
		}
		if !literal {
			if ch == '&' && .Entities in flags {
				if n, value := entity_match(s, p, end); n != 0 {
					buf: [8]u8
					text := entity_text(buf[:], value)
					append_href(dst, text, 0, u32(len(text)), {}, formatted, escape)
					p += n
					continue
				}
			}
			if ch == '\\' && .Backslashes in flags && p + 1 < end && is_ascii_punct(byte_at(s, p + 1)) {
				p += 1
				literal = true
				continue
			}
		}
		literal = false
		switch ch {
		case '&':
			append(dst, escape ? "&amp;" : "&")
		case '\'':
			// Formatted HTML escapes it as `escape_html` does.
			append(dst, !escape ? "'" : formatted ? "&#39;" : "&#x27;")
		case 0:
			append(dst, "%EF%BF%BD")
		case:
			digits := "0123456789ABCDEF"
			append(dst, '%', digits[ch >> 4], digits[ch & 15])
		}
		p += 1
	}
}

// Append [start, end) with entities and backslash escapes decoded.
append_clean :: proc(dst: ^[dynamic]u8, s: []u8, start, end: u32, flags: Clean_Flags, escape := true) {
	from := start
	p := start
	for p < end {
		ch := byte_at(s, p)
		if ch == '&' && .Entities in flags {
			if n, value := entity_match(s, p, end); n != 0 {
				append_text(dst, s[from:p], escape)
				buf: [8]u8
				append_text(dst, entity_text(buf[:], value), escape)
				p += n
				from = p
				continue
			}
		}
		if ch == '\\' && .Backslashes in flags && p + 1 < end && is_ascii_punct(byte_at(s, p + 1)) {
			append_text(dst, s[from:p], escape)
			p += 1
			from = p
		}
		p += 1
	}
	if from < end do append_text(dst, s[from:end], escape)
}

append_number :: proc(dst: ^[dynamic]u8, v: u32) {
	buf: [16]u8
	append(dst, strconv.write_uint(buf[:], u64(v), 10))
}
