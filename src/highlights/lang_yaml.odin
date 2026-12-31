// Ported from pierre/packages/highlights/src/langs/yaml.wat (Apache-2.0)
#+private
package highlights

// The capture for a plain scalar spanning [`lhs`,`rhs`). YAML's untagged
// constants are `~` and the case-insensitive words true, false, yes, no, on,
// off, and null, and the floats .inf, -.inf, +.inf, and .nan, so every
// match is 1..5 bytes: a length gate rejects longer
// scalars before any byte compare, and each length then tests only its own
// words. ORing 0x20 into a byte lowercases an ASCII letter, which is what
// makes the compares case-insensitive.
yaml_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := rhs - lhs
	if n - 1 > 4 {
		return TOKEN_STRING
	}
	if n == 1 {
		return TOKEN_CONSTANT_BUILTIN if byte_at(h, lhs) == '~' else TOKEN_STRING
	}
	if n == 5 {
		if ((load64(h, lhs) | 0x2020202020) & 0xffffffffff) == pack64("false") {
			return TOKEN_BOOLEAN
		}
		return TOKEN_NUMBER if (load32(h, lhs + 1) | 0x20202020) == pack32(".inf") && (byte_at(h, lhs) == '-' ||
			byte_at(h, lhs) == '+') else TOKEN_STRING
	}
	// wide loads stay inside the buffer slack, so a short word is safe to read
	w := load32(h, lhs) | 0x20202020
	if n == 4 {
		if w == pack32("true") {
			return TOKEN_BOOLEAN
		}
		if w == pack32("null") {
			return TOKEN_CONSTANT_BUILTIN
		}
		return TOKEN_NUMBER if w == pack32(".inf") || w == pack32(".nan") else TOKEN_STRING
	}
	if n == 3 {
		w &= 0xffffff
		return TOKEN_BOOLEAN if w == pack32("yes") || w == pack32("off") else TOKEN_STRING
	}
	w &= 0xffff
	return TOKEN_BOOLEAN if w == pack32("no") || w == pack32("on") else TOKEN_STRING
}

yaml_skip_horizontal :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		if !is_blank(byte_at(h, p)) {
			break
		}
		p += 1
	}
	return p
}

yaml_after_line :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	if p < h.end {
		if byte_at(h, p) == '\r' {
			p += 1
		}
		if p < h.end && byte_at(h, p) == '\n' {
			p += 1
		}
	}
	return p
}

// Indent of the node that owns the block scalar header at `p`: leading blanks
// plus each `- `, `? `, `: ` before it. The walk back only reads host bytes.
yaml_line_indent :: proc(h: ^Lexer, p: u32) -> u32 {
	start := p
	for start > h.src_base {
		if is_newline(byte_at(h, start - 1)) {
			break
		}
		start -= 1
	}
	q := yaml_skip_horizontal(h, start)
	for {
		c := byte_at(h, q)
		if !in_set(c, {'-', ':', '?'}) {
			break
		}
		r := yaml_skip_horizontal(h, q + 1)
		if r == q + 1 || r >= p {
			break
		}
		q = r
	}
	return q - start
}

// The end of a block scalar body starting at `p`: every following line that
// is blank, or indented deeper than `indent` (the introducing line's
// indentation), belongs to it.
yaml_block_body_end :: proc(h: ^Lexer, p, indent: u32) -> u32 {
	p := p
	for p < h.end {
		col := yaml_skip_horizontal(h, p)
		line_end := lex_find_either(h, col, '\n', '\r')
		if col != line_end && col - p <= indent {
			break
		}
		p = yaml_after_line(h, line_end)
	}
	return p
}

// `|` and `>` open a block scalar: every following line that is blank or
// indented deeper than the introducing line is literal text, so YAML rules
// must not apply to it. Returns 1 when a block scalar was consumed, and 0
// when the indicator was something else and the caller should carry on.
yaml_block_scalar :: proc(h: ^Lexer) -> bool {
	lhs := h.ptr
	p := h.ptr + 1
	// optional chomping (`+`/`-`) and explicit indentation (`1`..`9`)
	for p < h.end {
		c := byte_at(h, p)
		if c != '+' && c != '-' && c - '1' > 8 {
			break
		}
		p += 1
	}
	// the header has to end the line, optionally with a comment after a
	// blank (`run: | # install`); anything else is an ordinary delimiter
	line_end := yaml_skip_horizontal(h, p)
	comment := line_end
	if line_end > p && line_end < h.end {
		if byte_at(h, line_end) == '#' {
			line_end = lex_find_either(h, line_end, '\n', '\r')
		}
	}
	if line_end < h.end && !is_newline(byte_at(h, line_end)) {
		return false
	}
	indent := yaml_line_indent(h, lhs)
	emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, p)
	emit_gap(h, p, comment)
	emit(h, TOKEN_COMMENT, comment, line_end)
	h.ptr = yaml_after_line(h, line_end)
	emit_gap(h, line_end, h.ptr)
	body_end := yaml_block_body_end(h, h.ptr, indent)
	emit(h, TOKEN_STRING, h.ptr, body_end)
	h.ptr = body_end
	if h.streaming && h.ptr == h.end {
		h.stream_mode = 11
		h.stream_a = indent
	}
	return true
}

// Continue a block scalar until the first non-blank line that is not more
// indented than its header. Returns one when the whole chunk remains scalar.
yaml_stream_resume :: proc(h: ^Lexer) -> bool {
	body_end := yaml_block_body_end(h, h.ptr, h.stream_a)
	emit(h, TOKEN_STRING, h.ptr, body_end)
	h.ptr = body_end
	if h.ptr == h.end {
		return true
	}
	h.stream_mode = 0
	return false
}

// Whether the `:` at `p` is a mapping-value indicator. It must be followed
// by a blank, a line break, or `h.end` - or by a flow separator (`,` `]` `}`)
// inside a flow collection. Any other `:` belongs to the plain scalar
// around it, as in `http://x`, `nginx:latest`, or `12:30:00`.
yaml_colon_ends :: proc(h: ^Lexer, p, flow: u32) -> bool {
	p := p
	if p >= h.end {
		return false
	}
	if byte_at(h, p) != ':' {
		return false
	}
	p += 1
	if p >= h.end {
		return true
	}
	c := byte_at(h, p)
	if is_space(c) {
		return true
	}
	return flow != 0 && in_set(c, {',', ']', '}'})
}

// Advance `h.ptr` over plain-scalar bytes, 16 per step. A plain scalar runs
// to its line end, a `:` that `yaml_colon_ends` accepts, or a `#` after a
// blank; inside a flow collection the flow indicators (`,` `[` `]` `{` `}`)
// end it as well. Inner blanks belong to the scalar (`Run tests, lint`,
// `full name: x`, `${{ matrix.os }}`), trailing ones do not. The scan never
// retreats before where it started, so a caller can resume it after a
// number. Wide loads may pass `h.end` into the buffer slack; those bits are
// masked.
yaml_scan_plain :: proc(h: ^Lexer, flow: u32) {
	c: u32
	start := h.ptr
	for h.ptr < h.end {
		w := load128(h, h.ptr)
		v := vec_or(vec_or(vec_eq(w, splat('\n')), vec_eq(w, splat('\r'))),
			vec_or(vec_eq(w, splat(':')), vec_eq(w, splat('#'))))
		if flow != 0 {
			v = vec_or(v,
				vec_or(vec_or(vec_eq(w, splat(',')), vec_eq(w, splat('['))), vec_or(vec_or(vec_eq(w, splat(']')), vec_eq(w, splat('{'))), vec_eq(w, splat('}')))))
		}
		mask := bitmask(v)
		rem := h.end - h.ptr
		if rem < 16 {
			mask &= ((u32(1) << (rem & 31)) - 1)
		}
		if mask != 0 {
			h.ptr += trailing_zeros(mask)
			c = byte_at(h, h.ptr)
			// a `:` that does not end the scalar, as in `http://x`, and a `#`
			// glued to the text before it are scalar bytes
			if !yaml_colon_ends(h, h.ptr, flow) if c == ':' else c == '#' && (h.ptr <= start ||
				!is_blank(byte_at(h, h.ptr - 1))) {
				h.ptr += 1
				continue
			}
			break
		}
		if rem <= 16 {
			h.ptr = h.end
			break
		}
		h.ptr += 16
	}
	// trailing blanks are a gap, not scalar text
	for h.ptr > start {
		c = byte_at(h, h.ptr - 1)
		if !is_blank(c) {
			break
		}
		h.ptr -= 1
	}
}

// Whether `p` sits at the start of a line: the input start, or right after
// a line break. The walk reads one host byte before a sub-range or a chunk
// without emitting it.
yaml_at_line_start :: proc(h: ^Lexer, p: u32) -> bool {
	if p <= h.src_base {
		return true
	}
	c := byte_at(h, p - 1)
	return is_newline(c)
}

// Saved when a chunk ends and loaded when the next one starts.
Yaml_Carry :: struct #packed {
	flow: u32,
}

// Saved when the main loop stops inside a long line.
Yaml_Locals :: struct #packed {
	flow: u32,
	stream_root: bool,
}

hl_yaml :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_YAML)
	// open `[` / `{` flow collections
	flow: u32
	hl: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Yaml_Locals)^
		flow = saved.flow
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.yaml
			flow = saved.flow
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Yaml_Locals)^ = {flow = flow, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs := h.ptr
		scan_whitespace(h)
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		// a `#` opens a comment after a blank or at a line start. The line
		// start is read from the byte before the cursor rather than tracked
		// by entry order: a chunk, an embedded range, and a resumed block
		// scalar all begin at one, a block-scalar body consumes its own line
		// break, and a string closed by the shared resume leaves the cursor
		// mid-line.
		comment_ok := h.ptr != lhs || yaml_at_line_start(h, h.ptr)
		lhs = h.ptr
		c := byte_at(h, h.ptr)
		if c == '#' && comment_ok {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '"' || c == '\'' {
			quote := c
			// Probe the closing quote so quoted mapping keys get property. The
			// probe hops from quote to backslash instead of walking the body,
			// and stops at the line end, which a line-fed chunk cannot see past.
			// Any `:` right after the quote counts (`{"a":1}` is valid YAML).
			h.ptr += 1
			for {
				h.ptr = scan_find_special(h, h.ptr, h.end, quote, quote == '"', true)
				if h.ptr >= h.end {
					break
				}
				c = byte_at(h, h.ptr)
				if c - 10 <= 3 {
					break
				}
				h.ptr += 1
				// `''` escapes a quote inside a single-quoted scalar
				if c == '\'' && h.ptr < h.end && byte_at(h, h.ptr) == '\'' {
					h.ptr += 1
					continue
				}
				if c == quote {
					break
				}
				// a backslash: step over the byte it escapes, but not a line break
				if h.ptr < h.end && byte_at(h, h.ptr) > '\r' {
					h.ptr += 1
				}
			}
			after := yaml_skip_horizontal(h, h.ptr)
			hl = TOKEN_PROPERTY if after < h.end && byte_at(h, after) == ':' else TOKEN_STRING
			h.ptr = lhs
			if quote == '"' {
				lex_string(h, quote, true, hl)
			} else {
				// each `''` escape closes one raw span and opens the next
				for {
					lex_raw_string(h, quote, true, hl)
					if h.ptr >= h.end {
						break
					}
					if byte_at(h, h.ptr) != '\'' {
						break
					}
					if byte_at(h, h.ptr - 1) != '\'' {
						break
					}
				}
			}
			// the key's `:` is the value indicator even when glued to the
			// value, as in `{"b":2}`, so take it here rather than letting the
			// plain-scalar rule fold `:2` into one scalar
			if hl == TOKEN_PROPERTY && h.ptr <= after {
				emit_gap(h, h.ptr, after)
				h.ptr = after + 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, after, h.ptr)
			}
			continue
		}
		if in_set(c, {'!', '&', '*'}) {
			for {
				h.ptr += 1
				if h.ptr >= h.end {
					break
				}
				c = byte_at(h, h.ptr)
				if c <= ' ' || c == ',' || (c | 0x20) == '{' || (c | 0x20) == '}' {
					break
				}
			}
			emit(h, TOKEN_TYPE, lhs, h.ptr)
			continue
		}
		if h.ptr + 3 <= h.end && (match_at(h, h.ptr, "---") || match_at(h, h.ptr, "...")) && (h.ptr <= h.src_base ||
			is_newline(byte_at(h, h.ptr - 1))) && (h.ptr + 3 == h.end || is_space(byte_at(h, h.ptr + 3))) {
			h.ptr += 3
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			continue
		}
		key: {
			scalar: {
				if is_digit(c) || (c == '+' || c == '-') && h.ptr + 1 < h.end && is_digit(byte_at(h, h.ptr + 1)) {
					if !is_digit(c) {
						h.ptr += 1
					}
					lex_scan_number(h)
					// a number that runs straight into more scalar bytes, as in
					// `12:30:00` or `2024-01-01`, is one plain scalar
					p := h.ptr
					yaml_scan_plain(h, flow)
					// a bare number is a mapping key when a `: ` follows it, as
					// with OpenAPI status codes (`200:`)
					hl = TOKEN_NUMBER
					if h.ptr == p {
						break key
					}
					break scalar
				}
				if in_set(c, {'[', ']', '{', '}'}) {
					if in_set(c, {'[', '{'}) {
						flow += 1
					} else if flow != 0 {
						flow -= 1
					}
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					continue
				}
				if c == '|' || c == '>' {
					if yaml_block_scalar(h) {
						continue
					}
				}
				// a `:` that does not end a key, as in `:foo`, starts a plain scalar
				if in_set(c, {',', '-', '>', '?', '|'}) || yaml_colon_ends(h, h.ptr, flow) {
					if (c == '-' || c == '?') && h.ptr + 1 < h.end && !is_space(byte_at(h, h.ptr + 1)) {
						break scalar
					}
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					continue
				}
			}
			// Plain scalar: stop at YAML structure or whitespace.
			yaml_scan_plain(h, flow)
			if h.ptr == lhs {
				h.ptr += 1
			}
			hl = yaml_word_hl(h, lhs, h.ptr)
		}
		// a scalar that a `: ` follows is a mapping key
		if yaml_colon_ends(h, yaml_skip_horizontal(h, h.ptr), flow) {
			hl = TOKEN_PROPERTY
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.yaml, Yaml_Carry{flow = flow})
		h.stream_depth = false
	}
}
