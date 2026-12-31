// Ported from pierre/packages/highlights/src/langs/puppet.wat (Apache-2.0)
#+private
package highlights

// The high byte of a value is what the keyword awaits: 1 a class or
// defined type name, 2 a function name, both then parameters; 3 a class
// name; 4 a node name, where a regex may stand.
puppet_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "class define"},
	{TOKEN_KEYWORD_DECLARATION + 512, "function plan"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "node"},
	{TOKEN_KEYWORD_DECLARATION, "type"},
	{TOKEN_KEYWORD_IMPORT + 768, "include require contain"},
	{TOKEN_KEYWORD + 768, "inherits"},
	{TOKEN_KEYWORD_CONTROL, "if elsif else unless case"},
	{TOKEN_KEYWORD, "default"},
	{TOKEN_KEYWORD_OPERATOR, "and or in"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "undef"},
}}

@(init, private = "file")
puppet_words_init :: proc "contextless" () {
	keyword_table_init(&puppet_words)
}

// Advance `h.ptr` over a name whose segments `::` joins, as in
// `apache::vhost`, `::fqdn`, or `Apache::Vhost`.
puppet_name :: proc(h: ^Lexer) {
	for {
		scan_ident_run(h, '_')
		if byte_in_range(h, h.ptr) != ':' {
			break
		}
		if byte_in_range(h, h.ptr + 1) != ':' {
			break
		}
		h.ptr += 2
	}
}

// Emit `name`, `$::name`, or `scope`::name` from the `$` at `h.ptr` as `hl`.
// Returns 0 and keeps `h.ptr` when no name follows, so the `$` is literal.
puppet_variable :: proc(h: ^Lexer, hl: u32) -> bool {
	lhs := h.ptr
	h.ptr = lhs + 1
	puppet_name(h)
	if h.ptr == lhs + 1 {
		h.ptr = lhs
		return false
	}
	emit(h, hl, lhs, h.ptr)
	return true
}

// At a `$` in a string or heredoc, emit `name`, or `${` and `}` around
// an expression emitted as a variable. The expression ends at its `}` or
// the line break. Returns 0 and keeps `h.ptr` for a literal `$`.
puppet_interp :: proc(h: ^Lexer) -> bool {
	lhs := h.ptr
	if byte_in_range(h, lhs + 1) != '{' {
		return puppet_variable(h, TOKEN_VARIABLE)
	}
	h.ptr = lhs + 2
	emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
	lhs = h.ptr
	h.ptr = scan_find3(h, h.ptr, '}', '\n', '\r')
	emit(h, TOKEN_VARIABLE, lhs, h.ptr)
	if byte_in_range(h, h.ptr) == '}' {
		lhs = h.ptr
		h.ptr = lhs + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
	}
	return true
}

// Scan a quoted body from `h.ptr`; `seg` is the first byte not yet emitted.
// Double quotes take escapes and expand variables; single quotes escape
// only `\'` and `\\`. Returns 1 past the closing quote, 0 at `h.end`.
puppet_string_body :: proc(h: ^Lexer, q, seg: u32) -> bool {
	seg := seg
	for {
		p := scan_find3(h, h.ptr, '"', '\\', '$') if q == 34 else lex_find_either(h, h.ptr, '\'', '\\')
		h.ptr = p
		if p >= h.end {
			break
		}
		c := byte_at(h, p)
		if c == q {
			h.ptr = p + 1
			emit(h, TOKEN_STRING, seg, h.ptr)
			return true
		}
		if c == '\\' {
			c = byte_in_range(h, p + 1)
			h.ptr = p + 1
			if q == 39 && c != '\'' && c != '\\' {
				continue
			}
			emit(h, TOKEN_STRING, seg, p)
			h.ptr = lex_escape_end(h, p)
			// `\u{1F600}` and `é`
			if c == 'u' {
				h.ptr = scan_hex_run(h, p + 2, 4)
				if byte_in_range(h, p + 2) == '{' {
					h.ptr = scan_hex_run(h, p + 3, 6)
					h.ptr += u32(byte_in_range(h, h.ptr) == '}')
				}
			}
			emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
			seg = h.ptr
			continue
		}
		emit(h, TOKEN_STRING, seg, p)
		seg = p
		if puppet_interp(h) {
			seg = h.ptr
		} else {
			h.ptr = p + 1
		}
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return false
}

// Consume heredoc body lines from `h.ptr`, the start of a line, through the
// line before the end line, or to `h.end`. `DELIMITER` holds the
// tag; `hd` is its length, plus 256 when a quoted tag expands variables.
// An end line is the tag after blanks and an optional `|` or `-`, as in
// `|- EOT`. Returns 1 with `h.ptr` before the end line's break.
puppet_heredoc :: proc(h: ^Lexer, hd: u32) -> bool {
	n := hd & 255
	seg := h.ptr
	for h.ptr < h.end {
		p := lex_skip_space_at(h, h.ptr)
		if byte_in_range(h, p) == '|' {
			p = lex_skip_space_at(h, p + 1)
		}
		if byte_in_range(h, p) == '-' {
			p = lex_skip_space_at(h, p + 1)
		}
		c: u32
		if p + n <= h.end && bash_range_eq(h, p, DELIMITER, n) {
			p = lex_skip_space_at(h, p + n)
			c = byte_in_range(h, p)
			if p >= h.end || in_set(c, {'\n', '\r'}) {
				h.ptr = p
				emit(h, TOKEN_STRING, seg, h.ptr)
				return true
			}
		}
		if (hd & 256) != 0 {
			for {
				p = scan_find_special(h, h.ptr, h.end, '$', false, true)
				h.ptr = p
				if byte_in_range(h, p) != '$' {
					break
				}
				emit(h, TOKEN_STRING, seg, p)
				seg = p
				if puppet_interp(h) {
					seg = h.ptr
				} else {
					h.ptr = p + 1
				}
			}
		} else {
			scan_to_line_end(h)
		}
		// the line break, LF or CRLF
		if h.ptr < h.end {
			c = byte_at(h, h.ptr)
			h.ptr += 1
			if c == '\r' && byte_in_range(h, h.ptr) == '\n' {
				h.ptr += 1
			}
		}
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return false
}

// Whether the operator before `p` on the same line is `=>` or `+>`, so a
// bare word at `p` is a value such as `present`.
puppet_after_arrow :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	c: u32
	for p >= h.src_base + 2 {
		c = byte_at(h, p - 1)
		if !is_blank(c) {
			break
		}
		p -= 1
	}
	c = byte_at(h, p - 2)
	return p >= h.src_base + 2 && byte_at(h, p - 1) == '>' && (c == '=' || c == '+')
}

// Saved when a chunk ends and loaded when the next one starts.
Puppet_Carry :: struct #packed {
	expect, params, str, hd: u32,
}

// Saved when the main loop stops inside a long line.
Puppet_Locals :: struct #packed {
	expect, params, str, hd: u32,
	stream_root: bool,
}

// `expect` is what a keyword awaits (see `puppet_words`), or 5 after a
// class, defined type, or function name, whose `(` opens parameters.
// `params` is the bracket depth inside a parameter list, where `name`
// declares a parameter. `str` is the quote of a string that continues on
// the next line. `hd` is an open heredoc (see `puppet_heredoc`), plus 512
// while its body waits for the end of the opener's line.
hl_puppet :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PUPPET)
	hl, expect, params, str, hd: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Puppet_Locals)^
		expect = saved.expect
		params = saved.params
		str = saved.str
		hd = saved.hd
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.puppet
			expect = saved.expect
			params = saved.params
			str = saved.str
			hd = saved.hd
		}
	}
	next: for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Puppet_Locals)^ = {expect = expect, params = params, str = str, hd = hd,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if str != 0 {
			if puppet_string_body(h, str, h.ptr) {
				str = 0
			}
			if h.ptr >= h.end {
				break
			}
		}
		c: u32
		gap: u32
		if hd != 0 {
			// the body starts after the opener's line break
			if (hd & 512) != 0 {
				gap = h.ptr
				h.ptr = lex_skip_space_at(h, h.ptr)
				c = byte_in_range(h, h.ptr)
				if h.ptr < h.end && in_set(c, {'\n', '\r'}) {
					h.ptr += 1
					h.ptr += u32(c == '\r' && byte_in_range(h, h.ptr) == '\n')
					emit_gap(h, gap, h.ptr)
					hd = hd ~ 512
				} else {
					h.ptr = gap
				}
			}
			if (hd & 512) == 0 {
				if puppet_heredoc(h, hd) {
					hd = 0
					fill_bytes(h, DELIMITER, 0, 32)
				}
				if h.ptr >= h.end {
					break
				}
			}
		}
		gap = h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c = byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		e := expect
		expect = 0
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		p: u32
		v: u32
		if c == '/' {
			if c2 == '*' {
				lex_block_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			// a regex literal where a value starts: after `=~`, `!~`, `node`,
			// an opening bracket, `,`, or `=`, or at a line start
			v = lex_line_byte_before(h, lhs)
			if e == 4 || v == 0 || in_set(v, {'(', ',', '=', '[', '{', '~'}) {
				p = lhs + 1
				for {
					p = scan_find_special(h, p, h.end, '/', true, true)
					if p >= h.end {
						break
					}
					v = byte_at(h, p)
					if v == '/' {
						h.ptr = p + 1
						emit(h, TOKEN_STRING_REGEX, lhs, h.ptr)
						continue next
					}
					// an escape, but a regex never spans lines
					if v != '\\' {
						break
					}
					v = byte_in_range(h, p + 1)
					if in_set(v, {'\n', '\r'}) {
						break
					}
					p += 2
				}
			}
			h.ptr = lhs + 1
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		if c == '"' || c == '\'' {
			h.ptr = lhs + 1
			emit(h, TOKEN_STRING, lhs, h.ptr)
			str = c
			continue
		}
		if c == '$' {
			if puppet_variable(h, TOKEN_VARIABLE_PARAMETER if params == 1 &&
				lex_line_byte_before(h, lhs) != '=' else TOKEN_VARIABLE) {
				continue
			}
			h.ptr = lhs + 1
			emit(h, TOKEN_NONE, lhs, h.ptr)
			continue
		}
		rhs: u32
		if c == '@' {
			// `@("EOT")`, `@(EOT)`, or `@(EOT:json/L)` opens a heredoc whose
			// body starts on the next line
			if c2 == '(' && hd == 0 {
				p = lex_skip_space_at(h, lhs + 2)
				hl = u32(byte_in_range(h, p) == '"')
				p += hl
				rhs = p
				// both scans are bounded, so a line of `@(@(@(` stays linear
				for p < h.end {
					if p - rhs > 32 {
						break
					}
					v = byte_at(h, p)
					if is_space(v) || in_set(v, {'"', ')', '/', ':'}) {
						break
					}
					p += 1
				}
				v = p - rhs
				e = p + 64
				for p < h.end {
					gap = byte_at(h, p)
					if gap == ')' {
						break
					}
					if in_set(gap, {'\n', '\r'}) {
						break
					}
					p += 1
					if p >= e {
						break
					}
				}
				if byte_in_range(h, p) == ')' && v - 1 <= 31 {
					copy_bytes(h, DELIMITER, rhs, v)
					hd = v | ((hl << 8) | 512)
					h.ptr = p + 1
					emit(h, TOKEN_STRING, lhs, h.ptr)
					continue
				}
			}
			// `@` declares a virtual resource and `@@` an exported one
			h.ptr = lhs + (2 if c2 == '@' else 1)
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if is_ident_start(c) && c != '$' || c == ':' && c2 == ':' && is_ident_start(byte_in_range(h, lhs + 2)) {
			puppet_name(h)
			rhs = h.ptr
			p = lex_skip_space_at(h, rhs)
			c2 = byte_in_range(h, p)
			v = keyword_value(h, &puppet_words, lhs, rhs)
			classified: {
				// an attribute: `ensure =>` or `require +>`; a selector's
				// `default =>` stays a keyword
				hl = TOKEN_PROPERTY
				if (c2 == '=' || c2 == '+') && byte_in_range(h, p + 1) == '>' && v != TOKEN_KEYWORD {
					break classified
				}
				// the name a declaration or `include` awaits
				if e - 1 <= 2 {
					hl = TOKEN_FUNCTION_DEFINITION if e == 2 else TOKEN_TYPE
					expect = 5 if e <= 2 else 0
					break classified
				}
				// data types and resource references
				hl = TOKEN_TYPE
				if is_upper(c) {
					break classified
				}
				if i32(v) >= 0 {
					hl = v & 255
					expect = v >> 8
					break classified
				}
				// calls, and methods such as `.each`
				hl = TOKEN_FUNCTION
				if c2 == '(' || lex_line_byte_before(h, lhs) == '.' {
					break classified
				}
				// a resource type before its body: `file {`
				hl = TOKEN_TYPE
				if c2 == '{' {
					break classified
				}
				hl = TOKEN_CONSTANT if puppet_after_arrow(h, lhs) else TOKEN_NONE
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			if in_set(c, {'(', '[', '{'}) {
				if e == 5 && c == '(' {
					params = 1
				} else if params != 0 {
					params += 1
				}
			} else if params != 0 {
				params -= 1
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if in_set(c, {',', '.', ':', ';'}) {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
			// a `/` after an operator may start a regex, as in `=~ /x/`
			for {
				v = byte_in_range(h, h.ptr)
				if v == '/' {
					break
				}
				if !in_set(v, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.puppet, Puppet_Carry{expect = expect, params = params, str = str, hd = hd})
		h.stream_depth = false
	}
}
