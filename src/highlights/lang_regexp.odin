// Ported from pierre/packages/highlights/src/langs/regexp.wat (Apache-2.0)
#+private
package highlights

// End of the `{n}`, `{n,}`, `{,m}`, or `{n,m}` quantifier whose `{` is at
// `p`, or 0 when the braces are literal text.
regexp_brace_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	digits, comma: bool
	for {
		p += 1
		c := byte_in_range(h, p)
		if is_digit(c) {
			digits = true
			continue
		}
		if c == ',' && !comma {
			comma = true
			continue
		}
		if c != '}' || !digits {
			break
		}
		return p + 1
	}
	return 0
}

// First `close` byte at or after `p` on the current line, or 0.
regexp_find_on_line :: proc(h: ^Lexer, p, close: u32) -> u32 {
	p := p
	for {
		c := byte_in_range(h, p)
		if c == 0 || in_set(c, {'\n', '\r'}) {
			break
		}
		if c == '\\' && close != ')' {
			break
		}
		if c == close {
			return p
		}
		p += 1
	}
	return 0
}

// Emit the backslash escape at `h.ptr`. Outside a character class (`class` 0),
// `\b`-style anchors and backreferences exist. A backslash before a line
// break stays alone, so each line starts outside any class.
regexp_escape :: proc(h: ^Lexer, class: u32) {
	lhs := h.ptr
	c := byte_in_range(h, lhs + 1)
	hl := TOKEN_STRING_ESCAPE
	p := lex_escape_end(h, lhs)
	if c == 0 || in_set(c, {'\n', '\r'}) {
		p = lhs + 1
	}
	if class == 0 {
		if in_set(c, {'A', 'B', 'G', 'Z', 'b', 'z'}) {
			hl = TOKEN_KEYWORD_CONTROL
		}
		if c - '1' <= 8 {
			hl = TOKEN_VARIABLE_SPECIAL
			for is_digit(byte_in_range(h, p)) {
				p += 1
			}
		}
		// `\k<name>`, `\k'name'`, `\g<1>`
		if c == 'k' || c == 'g' {
			hl = TOKEN_VARIABLE_SPECIAL
			c = byte_in_range(h, p)
			if c == '<' || c == '\'' {
				c = regexp_find_on_line(h, p + 1, '>' if c == '<' else '\'')
				if c != 0 {
					p = c + 1
				}
			}
		}
	}
	c = byte_in_range(h, lhs + 1)
	// `\p{L}`, `\x{41}`, `\u{1F600}`, `\k{name}`, `\N{name}`
	if byte_in_range(h, lhs + 2) == '{' && in_set(c, {'N', 'P', 'g', 'k', 'o', 'p', 'u', 'x'}) {
		c = regexp_find_on_line(h, lhs + 3, '}')
		if c != 0 {
			p = c + 1
		}
	} else {
		if c == 'x' {
			p = scan_hex_run(h, p, 2)
		}
		if c == 'u' {
			p = scan_hex_run(h, p, 4)
		}
		if c == 'c' && is_letter(byte_in_range(h, p)) {
			p += 1
		}
	}
	h.ptr = p
	emit(h, hl, lhs, p)
}

// Saved when the main loop stops inside a long line.
Regexp_Locals :: struct #packed {
	class, close: u32,
	line_start, stream_root: bool,
}

// A regular expression: the whole input is a pattern, and a line that
// starts with `/` and ends with `/flags` is a delimited literal.
// `class`: inside `[...]`, with 2 while the class has no member yet (so a
// leading `]` is a member). `close`: the closing `/` of a delimited line.
hl_regexp :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_REGEXP)
	class, close: u32
	line_start, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Regexp_Locals)^
		class = saved.class
		close = saved.close
		line_start = saved.line_start
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		line_start = true
		class = 0
		close = 0
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Regexp_Locals)^ = {class = class, close = close, line_start = line_start,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		if in_set(c, {'\n', '\r'}) {
			h.ptr = lhs + 1
			emit_gap(h, lhs, h.ptr)
			line_start = true
			class = 0
			close = 0
			continue
		}
		p: u32
		if line_start {
			line_start = false
			if c == '/' {
				// the line must end with `/` and letters only
				p = lex_find_either(h, lhs, '\n', '\r')
				for {
					p -= 1
					if p <= lhs {
						break
					}
					if !is_letter(byte_at(h, p)) {
						break
					}
				}
				close = p
				for {
					if close > lhs + 1 && byte_at(h, close - 1) == '\\' {
						close -= 1
					} else {
						break
					}
				}
				if p > lhs && byte_at(h, p) == '/' && ((p - close) & 1) == 0 {
					close = p
					h.ptr = lhs + 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					continue
				}
				close = 0
			}
		}
		if c == '\\' {
			regexp_escape(h, class)
			class = u32(class != 0)
			continue
		}
		if class != 0 {
			if c == ']' && class == 1 {
				class = 0
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				continue
			}
			// POSIX `[:alpha:]`
			if c == '[' && byte_in_range(h, lhs + 1) == ':' {
				p = lhs + 2
				if byte_in_range(h, p) == '^' {
					p += 1
				}
				for {
					if is_letter(byte_in_range(h, p)) {
						p += 1
					} else {
						break
					}
				}
				if byte_in_range(h, p) == ':' && byte_in_range(h, p + 1) == ']' {
					class = 1
					h.ptr = p + 2
					emit(h, TOKEN_CONSTANT_BUILTIN, lhs, h.ptr)
					continue
				}
			}
			// a range `-`, not one at either end of the class
			if c == '-' && class == 1 && byte_in_range(h, lhs + 1) != ']' {
				h.ptr = lhs + 1
				emit(h, TOKEN_KEYWORD_OPERATOR, lhs, h.ptr)
				continue
			}
			class = 1
			p = lhs
			for {
				p += 1
				if p >= h.end {
					break
				}
				c = byte_at(h, p)
				if in_set(c, {'\n', '\r', '-', '[', '\\', ']'}) {
					break
				}
			}
			h.ptr = p
			emit(h, TOKEN_CONSTANT, lhs, p)
			continue
		}
		if c == '[' {
			class = 2
			p = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, p)
			if byte_in_range(h, p) == '^' {
				h.ptr = p + 1
				emit(h, TOKEN_KEYWORD_OPERATOR, p, h.ptr)
				continue
			}
			h.ptr = p
			continue
		}
		if c == '(' {
			p = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, p)
			h.ptr = p
			if byte_in_range(h, p) != '?' {
				continue
			}
			lhs = p
			p += 1
			c = byte_in_range(h, p)
			// `(?#comment)`
			if c == '#' {
				p = regexp_find_on_line(h, p, ')')
				h.ptr = p if p != 0 else lex_find_either(h, lhs, '\n', '\r')
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
				continue
			}
			if c == 'P' {
				p += 1
				c = byte_in_range(h, p)
			}
			// `(?<name>`, `(?P<name>`, `(?'name'`, `(?P=name)`
			if c == '\'' || c == '=' && byte_at(h, p - 1) == 'P' || c == '<' && is_name_start(byte_in_range(h, p + 1)) {
				p += 1
				emit(h, TOKEN_KEYWORD_OPERATOR, lhs, p)
				h.ptr = p
				scan_ident_run(h, 0)
				emit(h, TOKEN_VARIABLE_SPECIAL if c == '=' else TOKEN_VARIABLE, p, h.ptr)
				if c != '=' && byte_in_range(h, h.ptr) == ('>' if c == '<' else '\'') {
					h.ptr += 1
					emit(h, TOKEN_KEYWORD_OPERATOR, h.ptr - 1, h.ptr)
				}
				continue
			}
			// `?:`, `?=`, `?!`, `?>`, `?|`, `?<=`, `?<!`, and inline flags `?i-m:`
			if c == '<' {
				p += 1
			}
			for {
				c = byte_in_range(h, p)
				if !is_letter(c) && c != '-' && c != '^' {
					break
				}
				p += 1
			}
			if in_set(c, {'!', ':', '=', '>', '|'}) {
				p += 1
			}
			h.ptr = p
			emit(h, TOKEN_KEYWORD_OPERATOR, lhs, p)
			continue
		}
		if c == '{' {
			p = regexp_brace_end(h, lhs)
			if p != 0 {
				for h.ptr < p {
					lhs = h.ptr
					h.ptr = lhs + 1
					emit(h, TOKEN_NUMBER if is_digit(byte_at(h, lhs)) else TOKEN_KEYWORD_OPERATOR, lhs, h.ptr)
				}
				c = byte_in_range(h, p)
				if c == '?' || c == '+' {
					h.ptr = p + 1
					emit(h, TOKEN_KEYWORD_OPERATOR, p, h.ptr)
				}
				continue
			}
		}
		if lhs == close {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			lhs = h.ptr
			h.ptr = lex_find_either(h, lhs, '\n', '\r')
			emit(h, TOKEN_KEYWORD, lhs, h.ptr)
			continue
		}
		if in_set(c, {'*', '+', '?', '|'}) {
			p = lhs + 1
			// a lazy or possessive suffix
			if c != '|' {
				c = byte_in_range(h, p)
				if c == '?' || c == '+' {
					p += 1
				}
			}
			h.ptr = p
			emit(h, TOKEN_KEYWORD_OPERATOR, lhs, p)
			continue
		}
		if c == '^' || c == '$' {
			h.ptr = lhs + 1
			emit(h, TOKEN_KEYWORD_CONTROL, lhs, h.ptr)
			continue
		}
		if c == '.' {
			h.ptr = lhs + 1
			emit(h, TOKEN_CONSTANT_BUILTIN, lhs, h.ptr)
			continue
		}
		if c == ')' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		// literal text up to the next metacharacter
		p = lhs
		for {
			p += 1
			if p >= h.end {
				break
			}
			if p == close {
				break
			}
			c = byte_at(h, p)
			if in_set(c, {'\n', '\r', '$', '(', ')', '*', '+', '.', '?', '[', '\\', '^', '{', '|'}) {
				break
			}
		}
		h.ptr = p
		emit(h, TOKEN_STRING, lhs, p)
	}
	if stream_root {
		h.stream_depth = false
	}
}
