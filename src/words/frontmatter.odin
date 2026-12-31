// Ported from pierre/packages/words/src/frontmatter.wat (Apache-2.0)
#+private
package words

import "core:strconv"

// YAML frontmatter, a `---` first line up to a closing `---` or `...` line, becomes JSON in
// `c.meta`. The subset: block mappings and sequences, flow collections, quoted, plain and
// block scalars, comments. `[`/`{` and `]`/`}` differ only in bit 5, so `ch | 32` tests both.

parse_frontmatter :: proc(c: ^Context) {
	close := frontmatter_close(c, c.src)
	if close == 0 do return
	c.has_meta = true
	c.y_end = close
	c.y_next = line_after(c, find_line_end(c, c.src))
	c.y_depth = 0
	y_take_line(c)
	y_parse_node(c, -1)
	c.src = line_after(c, find_line_end(c, close))
}

// The start of the `---` or `...` line that closes a block opened by a `---` line at `start`,
// or 0. Both lines may end in spaces or tabs.
frontmatter_close :: proc(c: ^Context, start: u32) -> u32 {
	fence :: proc(c: ^Context, p: u32, later: bool) -> bool {
		end := find_line_end(c, p)
		if end - p < 3 || skip_space(c.text[:], p + 3, end) < end do return false
		return has_at(c.text[:], p, "---") || (later && has_at(c.text[:], p, "..."))
	}
	if !fence(c, start, false) do return 0
	p := line_after(c, find_line_end(c, start))
	for p < c.eof {
		if fence(c, p, true) do return p
		p = line_after(c, find_line_end(c, p))
	}
	return 0
}

y_str :: #force_inline proc(c: ^Context, s: string) {
	append(&c.meta, s)
}

y_byte :: #force_inline proc(c: ^Context, ch: u8) {
	append(&c.meta, ch)
}

// Load the next content line, skipping blanks and comments.
y_take_line :: proc(c: ^Context) {
	c.yl_indent = -1
	for c.y_next < c.y_end {
		p := c.y_next
		e := find_line_end(c, p)
		c.y_next = line_after(c, e)
		c.yl_beg = skip_space(c.text[:], p, e)
		c.yl_end = trim_space_back(c.text[:], e, c.yl_beg)
		if c.yl_beg >= c.yl_end || c.text[c.yl_beg] == '#' do continue
		c.yl_indent = i32(c.yl_beg - p)
		return
	}
}

// A node whose first line is the current line. `parent` is the indentation of the enclosing
// collection, or -1 at the top level.
y_parse_node :: proc(c: ^Context, parent: i32) {
	if c.yl_indent < 0 {
		y_str(c, "null")
		return
	}
	if y_is_seq_item(c) {
		y_parse_block(c, c.yl_indent, false)
		return
	}
	// Flow collections and block scalars are values even when they hold `: `.
	ch := c.text[c.yl_beg]
	if ch | 32 != '{' && ch != '|' && ch != '>' && y_key_end(c) < c.yl_end {
		y_parse_block(c, c.yl_indent, true)
		return
	}
	y_inline_value(c, c.yl_beg, parent)
}

// The `:` that ends the key on the current line, or the line end. A comment before it ends the
// search: `- a # b: c` is a scalar.
y_key_end :: proc(c: ^Context) -> u32 {
	// A quoted key may hold either.
	p := c.yl_beg
	if y_is_quote(c.text[p]) do p = y_quote_end(c, p, c.yl_end)
	q := y_find(c, p, c.yl_end, ':')
	return y_find(c, p, q, '#') < q ? c.yl_end : q
}

y_is_seq_item :: proc(c: ^Context) -> bool {
	return c.text[c.yl_beg] == '-' && (c.yl_beg + 1 == c.yl_end || is_space_byte(c.text[c.yl_beg + 1]))
}

// A block sequence or mapping whose entries sit at column `indent`.
y_parse_block :: proc(c: ^Context, indent: i32, mapping: bool) {
	if c.y_depth > 32 {
		y_str(c, "null")
		return
	}
	c.y_depth += 1
	y_byte(c, mapping ? '{' : '[')
	first := true
	for c.yl_indent == indent {
		if y_is_seq_item(c) == mapping do break
		// A sequence item's content follows its `-` as a value follows `: `.
		colon := c.yl_beg
		if mapping {
			colon = y_key_end(c)
			if colon >= c.yl_end do break
		}
		if !first do y_byte(c, ',')
		first = false
		if mapping {
			y_string(c, c.yl_beg, trim_space_back(c.text[:], colon, c.yl_beg))
			y_byte(c, ':')
		}
		rest := skip_space(c.text[:], colon + 1, c.yl_end)
		if rest >= c.yl_end || c.text[rest] == '#' {
			// The value starts on the following lines. A mapping's sequence may sit in the
			// key's own column.
			y_take_line(c)
			if c.yl_indent > indent || (mapping && c.yl_indent == indent && y_is_seq_item(c)) {
				y_parse_node(c, indent)
			} else {
				y_str(c, "null")
			}
		} else if mapping {
			y_inline_value(c, rest, indent)
		} else {
			// The item is a node that starts here, in the column of `rest`.
			c.yl_indent = indent + i32(rest - c.yl_beg)
			c.yl_beg = rest
			y_parse_node(c, indent)
		}
	}
	y_byte(c, mapping ? '}' : ']')
	c.y_depth -= 1
}

// Write the value that starts at `p` on the current line, then load the next line. Block
// scalars, flow collections and plain scalars continue on later lines indented past `indent`,
// the enclosing collection's indentation.
y_inline_value :: proc(c: ^Context, p: u32, indent: i32) {
	ch := c.text[p]
	end := c.yl_end
	collection := ch | 32 == '{'
	flow := collection || y_is_quote(ch)
	block := ch == '|' || ch == '>'
	fold := true
	chomp: u32 = 1 // 0 strips the trailing line feeds, 1 keeps one, 2 keeps all
	base: i32 = -1 // the indentation of a block scalar, once known
	if block {
		// Chomping (`-` strip, `+` keep) and an indentation digit may follow in either order.
		fold = ch == '>'
		header: for q := p + 1; q < c.yl_end; q += 1 {
			switch c.text[q] {
			case '-':
				chomp = 0
			case '+':
				chomp = 2
			case '1' ..= '9':
				base = indent + i32(c.text[q] - '0')
			case:
				break header
			}
		}
		y_byte(c, '"')
	} else if !flow do end = y_trim_comment(c, p, c.yl_end)
	// Later lines indented past `indent` continue the scalar, and so does one line that starts
	// with the closer of a flow collection, which often sits in the column of its key. Block
	// scalar lines are raw from their indentation on; plain lines lose spaces and comments.
	// Folded and plain line breaks become spaces, and blank lines between lines become line
	// feeds. A folded scalar keeps the line breaks around a line that is indented further.
	first := true
	blanks: u32
	more, was_more := false, false
	for q := c.y_next; q < c.y_end; {
		// A comment on the first line ends a plain scalar there.
		if end < c.yl_end do break
		e := find_line_end(c, q)
		s := skip_space(c.text[:], q, e)
		// Spaces past a block scalar's indentation are content, even alone.
		if block && base >= 0 && i32(s - q) > base do s = q + u32(base)
		if s < e {
			if i32(s - q) <= indent {
				// Only the first such closer line is taken, so a document of closer lines
				// cannot be scanned once per key.
				if collection && c.text[s] | 32 == '}' do end = e
				break
			}
		} else {
			blanks += 1
		}
		// A flow collection or quoted scalar spans blank lines too.
		if flow || s >= e {
			if flow do end = e
			q = line_after(c, e)
			continue
		}
		if block {
			if base < 0 do base = i32(s - q)
			if i32(s - q) < base do break
			s = q + u32(base)
			was_more = more
			more = is_space_byte(c.text[s])
		} else {
			if c.text[s] == '#' do break
			// A plain scalar becomes a string once a second line joins it.
			if first {
				y_byte(c, '"')
				y_escaped(c, p, end, 0)
				first = false
			}
		}
		q = line_after(c, e)
		c.y_next = q
		folds := fold && !more && !was_more
		if folds && blanks == 0 && !first do y_byte(c, ' ')
		y_newlines(c, blanks + (folds || first ? 0 : 1))
		blanks = 0
		first = false
		end = e
		if !block {
			e = trim_space_back(c.text[:], e, s)
			end = y_trim_comment(c, s, e)
		}
		y_escaped(c, s, end, 0)
		// A comment ends a plain scalar.
		if end < e do break
	}
	if flow {
		q := collection ? y_flow(c, p, end) : y_quoted(c, p, end)
		if q > c.yl_end do c.y_next = line_after(c, find_line_end(c, q))
	} else if first && !block {
		y_value(c, p, end)
	} else {
		// Keep chomping keeps trailing blank lines, even with no content.
		if block do y_newlines(c, chomp == 2 ? blanks + (first ? 0 : 1) : first ? 0 : chomp)
		y_byte(c, '"')
	}
	y_take_line(c)
}

y_is_quote :: proc(ch: u8) -> bool {
	return ch == '"' || ch == '\''
}

// Write escaped line feeds.
y_newlines :: proc(c: ^Context, n: u32) {
	for _ in 0 ..< n do y_str(c, "\\n")
}

// The closing quote of the quoted scalar that opens at `start`, or `end`. Double quotes skip
// backslash escapes; single quotes skip doubled quotes.
y_quote_end :: proc(c: ^Context, start, end: u32) -> u32 {
	quote := c.text[start]
	p := start + 1
	for ; p < end; p += 1 {
		if quote == '"' && c.text[p] == '\\' {
			p += 1
			continue
		}
		if c.text[p] != quote do continue
		if quote == '"' || p + 1 >= end || c.text[p + 1] != '\'' do break
		p += 1
	}
	return min(p, end)
}

// The first separating `ch` in [p, end), or `end`: a `#` after a space or tab starts a comment,
// and a `:` before one or the end ends a key.
y_find :: proc(c: ^Context, p, end: u32, ch: u8) -> u32 {
	for q := p; true; q += 1 {
		q = find_byte(c.text[:], q, end, ch)
		if q >= end do return q
		if ch == '#' {
			if q > p && is_space_byte(c.text[q - 1]) do return q
		} else if q + 1 == end || is_space_byte(c.text[q + 1]) do return q
	}
	return end
}

y_trim_comment :: proc(c: ^Context, p, end: u32) -> u32 {
	q := y_find(c, p, end, '#')
	return q < end ? trim_space_back(c.text[:], q, p) : end
}

// A scalar or flow collection in [p, end), with YAML 1.2 core schema types. The caller has cut
// a trailing comment: a nested collection may hold ` #` in a quoted scalar.
y_value :: proc(c: ^Context, p, end: u32) {
	if p >= end {
		y_str(c, "null")
		return
	}
	s := c.text[:]
	if y_is_quote(s[p]) {
		y_quoted(c, p, end)
		return
	}
	if s[p] | 32 == '{' {
		y_flow(c, p, end)
		return
	}
	word := string(s[p:end])
	switch word {
	case "null", "Null", "NULL", "~":
		y_str(c, "null")
		return
	case "true", "True", "TRUE":
		y_str(c, "true")
		return
	case "false", "False", "FALSE":
		y_str(c, "false")
		return
	}
	// JSON has no infinities or NaN; JSON.stringify writes them as null.
	q := y_sign(c, p, end)
	switch string(s[q:end]) {
	case ".inf", ".Inf", ".INF":
		y_str(c, "null")
		return
	case ".nan", ".NaN", ".NAN":
		if q == p {
			y_str(c, "null")
			return
		}
	}
	// 0x and 0o integers, written in decimal when they fit 64 bits.
	if len(word) > 2 && (word[:2] == "0x" || word[:2] == "0o") {
		bits: uint = word[1] == 'x' ? 4 : 3
		v: u64
		for ch in transmute([]u8)word[2:] {
			digit := y_hex_digit(ch)
			if digit >> bits != 0 || v >> (64 - bits) != 0 {
				y_string(c, p, end)
				return
			}
			v = v << bits | u64(digit)
		}
		buf: [24]u8
		y_str(c, strconv.write_uint(buf[:], v, 10))
		return
	}
	// Decimal numbers: [-+] digits [. digits] [e [-+] digits], where either the integer or the
	// fraction may be empty. JSON needs both and no `+`.
	integer := q
	fraction := y_skip_digits(c, q, end)
	exponent := fraction
	if exponent < end && s[exponent] == '.' do exponent = y_skip_digits(c, exponent + 1, end)
	stop := exponent
	if stop < end && s[stop] | 32 == 'e' {
		digits := y_sign(c, stop + 1, end)
		stop = y_skip_digits(c, digits, end)
		// An exponent needs digits.
		if stop == digits do stop = 0
	}
	if stop == end && exponent - integer > (fraction != exponent ? 1 : 0) {
		if s[p] == '-' do y_byte(c, '-')
		// Drop leading zeros but keep one integer digit.
		for integer + 1 < fraction && s[integer] == '0' do integer += 1
		if integer == fraction do y_byte(c, '0')
		append(&c.meta, ..s[integer:fraction])
		if exponent - fraction > 1 do append(&c.meta, ..s[fraction:exponent])
		append(&c.meta, ..s[exponent:end])
		return
	}
	y_string(c, p, end)
}

// `p` past one `-` or `+` before `end`.
y_sign :: proc(c: ^Context, p, end: u32) -> u32 {
	return p < end && (c.text[p] == '-' || c.text[p] == '+') ? p + 1 : p
}

// The value of a hex digit, or 16.
y_hex_digit :: proc(ch: u8) -> u32 {
	if is_digit(ch) do return u32(ch - '0')
	letter := (ch | 32) - 'a'
	return letter <= 5 ? u32(letter) + 10 : 16
}

y_skip_digits :: proc(c: ^Context, p, end: u32) -> u32 {
	q := p
	for q < end && is_digit(c.text[q]) do q += 1
	return q
}

// A flow collection, rebuilt as JSON so a malformed one still parses: stray separators are
// dropped, a missing value is null, `a: b` in a sequence is a one-pair mapping, and an
// unterminated collection is closed. Returns the position after it.
y_flow :: proc(c: ^Context, start, end: u32) -> u32 {
	if c.y_depth > 32 {
		y_str(c, "null")
		return end
	}
	c.y_depth += 1
	s := c.text[:]
	open := s[start]
	y_byte(c, open)
	close := open + 2
	mapping := open == '{'
	p := start + 1
	first := true
	for {
		p = skip_ws(s, p, end)
		if p >= end do break
		if s[p] == close {
			p += 1
			break
		}
		if s[p] == '#' && is_white_byte(s[p - 1]) {
			p = find_line_end(c, p)
			continue
		}
		// Separators are only consumed here; the commas between entries are written with the
		// entry, so `[a,,b]` and `[a,]` stay valid.
		if s[p] == ',' || s[p] == ':' {
			p += 1
			continue
		}
		if !first do y_byte(c, ',')
		first = false
		// An item takes at least one byte, so the loop advances.
		seg := y_flow_item_end(c, p, end)
		if seg == p do seg += 1
		q := skip_space(s, seg, end)
		colon := q < end && s[q] == ':'
		if !mapping && !colon {
			y_value(c, p, seg)
			p = seg
			continue
		}
		if !mapping do y_byte(c, '{')
		y_string(c, p, seg)
		y_byte(c, ':')
		p = seg
		if colon {
			p = skip_ws(s, q + 1, end)
			seg = y_flow_item_end(c, p, end)
		}
		y_value(c, p, seg)
		p = seg
		if !mapping do y_byte(c, '}')
	}
	// An unterminated collection still has to close, or the JSON is invalid.
	y_byte(c, close)
	c.y_depth -= 1
	return min(p, end)
}

// The end of the flow item at `start`, with trailing whitespace trimmed. At nesting depth zero
// an item ends at `,`, a closer, a ` #` comment, or a `:` that a space, a flow indicator, or a
// quoted key precedes or follows. Quotes open a scalar only where a scalar starts.
y_flow_item_end :: proc(c: ^Context, start, end: u32) -> u32 {
	s := c.text[:]
	depth := 0
	p := start
	for p < end {
		ch := s[p]
		// The item start counts as a space.
		prev: u8 = p > start ? s[p - 1] : ' '
		if ch | 32 == '{' do depth += 1
		if ch | 32 == '}' {
			if depth == 0 do break
			depth -= 1
			p += 1
			if depth == 0 do break
			continue
		}
		if depth == 0 {
			if ch == ',' || (ch == '#' && is_white_byte(prev)) do break
			if ch == ':' {
				next: u8 = p + 1 < end ? s[p + 1] : ' '
				if is_white_byte(next) || next == ',' || next | 32 == '}' || y_is_quote(prev) do break
			}
		}
		starts := is_white_byte(prev) || prev | 32 == '{' || prev == ',' || prev == ':'
		if y_is_quote(ch) && (depth != 0 || p == start) && starts {
			p = y_quote_end(c, p, end)
			if p >= end do break
		}
		p += 1
	}
	for p > start && is_white_byte(s[p - 1]) do p -= 1
	return p
}

// A key or flow item as a JSON string; a whole quoted scalar loses its quotes.
y_string :: proc(c: ^Context, p, end: u32) {
	if p < end && y_is_quote(c.text[p]) && y_quote_end(c, p, end) == end - 1 {
		y_quoted(c, p, end)
		return
	}
	y_byte(c, '"')
	y_escaped(c, p, end, 0)
	y_byte(c, '"')
}

// Write the quoted scalar at `p` as JSON. Returns its closing quote or `end`.
y_quoted :: proc(c: ^Context, p, end: u32) -> u32 {
	q := y_quote_end(c, p, end)
	y_byte(c, '"')
	y_escaped(c, p + 1, q, c.text[p])
	y_byte(c, '"')
	return q
}

// Write [start, end) as JSON string content. `quote` is the byte that quoted the scalar, or 0:
// double-quoted text decodes YAML escapes, single-quoted text turns '' into '. Unknown escapes
// keep their backslash.
y_escaped :: proc(c: ^Context, start, end: u32, quote: u8) {
	s := c.text[:]
	seg := start
	p := start
	for p < end {
		ch := s[p]
		if ch >= 32 && ch != '"' && ch != '\\' && (ch != '\'' || quote != '\'') {
			p += 1
			continue
		}
		append(&c.meta, ..s[seg:p])
		switch {
		case ch == '\'':
			y_byte(c, '\'')
			p += 2
		case ch == '\n' || ch == '\r':
			// Multi-line flow and quoted scalars fold: spaces around line breaks go, one break
			// is a space, and each blank line a line feed.
			spaces := p - trim_space_back(s, p, seg)
			resize(&c.meta, len(c.meta) - int(spaces))
			breaks: u32
			for p < end && (s[p] == '\n' || s[p] == '\r') {
				p += s[p] == '\r' && s[p + 1] == '\n' ? 2 : 1
				breaks += 1
				p = skip_space(s, p, end)
			}
			if breaks == 1 {
				y_byte(c, ' ')
			} else {
				y_newlines(c, breaks - 1)
			}
		case ch < 32:
			y_out_u(c, u32(ch))
			p += 1
		case ch == '\\' && quote == '"' && p + 1 < end:
			p = y_escape(c, p, end)
		case:
			y_byte(c, '\\')
			y_byte(c, ch)
			p += 1
		}
		seg = p
	}
	if seg < end do append(&c.meta, ..s[seg:end])
}

// Decode the escape at the `\` at `p` of a double-quoted scalar. Returns where it ends.
y_escape :: proc(c: ^Context, p, end: u32) -> u32 {
	s := c.text[:]
	ch := s[p + 1]
	value: u32
	digits: u32
	switch ch {
	case '\n', '\r':
		// An escaped line break joins the lines.
		return skip_ws(s, p + 1, end)
	case 'b', 't', 'n', 'f', 'r', '"', '\\':
		// JSON spells these the same way.
		y_byte(c, '\\')
		y_byte(c, ch)
		return p + 2
	case '/', ' ':
		y_byte(c, ch)
		return p + 2
	case '\t':
		value = 0x09
	case '0':
		value = 0x00
	case 'a':
		value = 0x07
	case 'v':
		value = 0x0b
	case 'e':
		value = 0x1b
	case 'N':
		value = 0x85
	case '_':
		value = 0xa0
	case 'L':
		value = 0x2028
	case 'P':
		value = 0x2029
	case 'x':
		digits = 2
	case 'u':
		digits = 4
	case 'U':
		digits = 8
	case:
		y_str(c, "\\\\")
		return p + 1
	}
	next := p + 2 + digits
	if digits != 0 {
		ok := next <= end
		if ok {
			for at in p + 2 ..< next {
				d := y_hex_digit(s[at])
				if d > 15 do ok = false
				value = value << 4 | d
			}
			// Upstream reads the digits as a signed number.
			ok &&= i32(value) >= 0
		}
		if !ok {
			y_str(c, "\\\\")
			return p + 1
		}
	}
	// Code points above the BMP become a surrogate pair.
	if value > 0x10ffff do value = 0xfffd
	if value > 0xffff {
		y_out_u(c, 0xd7c0 + value >> 10)
		value = 0xdc00 | value & 0x3ff
	}
	y_out_u(c, value)
	return next
}

// Write a JSON \u escape.
y_out_u :: proc(c: ^Context, v: u32) {
	digits := "0123456789ABCDEF"
	y_str(c, "\\u")
	for shift: u32 = 16; shift > 0; {
		shift -= 4
		y_byte(c, digits[v >> shift & 15])
	}
}
