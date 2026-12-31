// Ported from pierre/packages/highlights/src/langs/wolfram.wat (Apache-2.0)
#+private
package highlights

// Common built-ins only: other capitalized symbols are classified by
// shape (a call or a `...Q` predicate is a function, the rest constants).
wolfram_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "If Which Switch Do For While Return Break Continue Throw Catch"},
	{TOKEN_KEYWORD, "Module Block With Function"},
	{TOKEN_KEYWORD_IMPORT, "BeginPackage EndPackage Begin End Needs Get"},
	{TOKEN_FUNCTION,
		"Table Map Apply Plot Solve Print Length Plus Times Select Range Join Total Sort Reverse " +
		"Flatten First Last Max Min Simplify Sqrt Abs Sin Cos Exp Log"},
	{TOKEN_TYPE_BUILTIN, "Integer Real String List Symbol Rational Complex Association"},
	{TOKEN_CONSTANT_BUILTIN, "Null None All Automatic Infinity Pi"},
	{TOKEN_BOOLEAN, "True False"},
}}

@(init, private = "file")
wolfram_words_init :: proc "contextless" () {
	keyword_table_init(&wolfram_words)
}

// Advance `h.ptr` over a symbol name: letters, digits, `$`, and UTF-8. A
// `_` starts a pattern blank, so the name ends before it.
wl_name :: proc(h: ^Lexer) {
	for {
		c := byte_in_range(h, h.ptr)
		if is_ident_continue(c) && c != '_' {
			h.ptr += 1
		} else {
			break
		}
	}
}

// Advance `h.ptr` over digits with at most one point; `..` stays an operator.
wl_digits :: proc(h: ^Lexer) {
	dot: bool
	for {
		c := byte_in_range(h, h.ptr)
		if c == '.' && !dot {
			if byte_in_range(h, h.ptr + 1) == '.' {
				break
			}
			dot = true
			h.ptr += 1
			continue
		}
		if !is_digit(c) {
			break
		}
		h.ptr += 1
	}
}

// Whether the bracket groups from `[` at `p` close on this line before
// `:=`, `=`, `^:=`, `^=`, or a `/;` condition: `f[x_] := ...` defines f.
// A statement `;` inside the groups rules a definition out. Stopping
// there keeps nested `f[0; f[0; ...]]` scans from repeating each other.
wl_is_definition :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	c, depth: u32
	for {
		for {
			if p >= h.end {
				return false
			}
			c = byte_at(h, p)
			p += 1
			if in_set(c, {'\n', '\r'}) {
				return false
			}
			if c == ';' && byte_at(h, p - 2) != '/' {
				return false
			}
			if c == '[' {
				depth += 1
			}
			if c == ']' {
				depth -= 1
			}
			if depth == 0 {
				break
			}
		}
		// curried definitions: `f[x_][y_] := ...`
		if byte_in_range(h, p) != '[' {
			break
		}
	}
	p = lex_skip_space_at(h, p)
	c = byte_in_range(h, p)
	if c == '^' {
		p += 1
		c = byte_in_range(h, p)
	}
	depth = byte_in_range(h, p + 1)
	if c == ':' {
		return depth == '='
	}
	// not `==`, `=!=`, or `=.`
	if c == '=' {
		return !in_set(depth, {'!', '.', '='})
	}
	return c == '/' && depth == ';'
}

wl_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	c: u32
	if byte_in_range(h, p + 1) == '[' {
		q := p + 2
		for {
			c = byte_in_range(h, q)
			if !is_ident_continue(c) {
				break
			}
			q += 1
		}
		if q > p + 2 && c == ']' {
			return q + 1
		}
	}
	return lex_escape_end(h, p)
}

// An open string saves stream mode 51: the shared mode 2 does not know `\[Alpha]`.
wl_string :: proc(h: ^Lexer, seg: u32) {
	if wl_string_body(h, '"', true, TOKEN_STRING, seg) != 1 && h.streaming && h.ptr == h.eof {
		h.stream_mode = 51
	}
}

// Saved when the main loop stops inside a long line.
Wolfram_Locals :: struct #packed {
	stream_root: bool,
}

hl_wolfram :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_WOLFRAM)
	lhs, hl: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Wolfram_Locals)^
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if h.stream_mode == 51 {
			h.stream_mode = 0
			wl_string(h, h.ptr)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Wolfram_Locals)^ = {stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// a branch to `emit` emits [`lhs`,`h.ptr`) as `hl`
		emit_block: {
			gap := h.ptr
			scan_whitespace(h)
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, lhs)
			c2 := byte_in_range(h, lhs + 1)
			// a `#!` script line at the document start
			if lhs == h.doc_start && c == '#' && c2 == '!' {
				lex_line_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			// `(* ... *)` nests
			if c == '(' && c2 == '*' {
				lex_nested_block_comment(h, pack32("(*"), pack32("*)"), TOKEN_COMMENT)
				continue
			}
			if c == '"' {
				h.ptr = lhs + 1
				wl_string(h, lhs)
				continue
			}
			// `2^^101`, `1.5*^10`, and precision marks ` 1.5`20 `, ` 3`10 `
			if is_digit(c) || c == '.' && is_digit(c2) {
				wl_digits(h)
				if byte_in_range(h, h.ptr) == '^' && byte_in_range(h, h.ptr + 1) == '^' {
					h.ptr += 2
					scan_ident_run(h, '.')
				}
				if byte_in_range(h, h.ptr) == '`' {
					h.ptr += 1
					if byte_in_range(h, h.ptr) == '`' {
						h.ptr += 1
					}
					wl_digits(h)
				}
				if byte_in_range(h, h.ptr) == '*' && byte_in_range(h, h.ptr + 1) == '^' {
					h.ptr += 2
					c = byte_in_range(h, h.ptr)
					if in_set(c, {'+', '-'}) {
						h.ptr += 1
					}
					wl_digits(h)
				}
				hl = TOKEN_NUMBER
				break emit_block
			}
			// `\[Alpha]` named characters
			if c == '\\' && c2 == '[' {
				h.ptr = lhs + 2
				scan_ident_run(h, '$')
				if byte_in_range(h, h.ptr) == ']' {
					h.ptr += 1
				}
				hl = TOKEN_STRING_SPECIAL
				break emit_block
			}
			// pure-function slots `#`, `#2`, `##`, `#name`, and outputs `%`, `%%`, `%3`
			if c == '#' || c == '%' {
				h.ptr = lhs + 1
				if c2 == c {
					h.ptr = lhs + 2
				}
				scan_ident_run(h, c)
				hl = TOKEN_VARIABLE_PARAMETER if c == '#' else TOKEN_VARIABLE_SPECIAL
				break emit_block
			}
			// pattern blanks `_`, `__`, `___`, `_.`, with an optional head: `_Integer`
			if c == '_' {
				h.ptr = lhs + 1
				if c2 == '_' {
					h.ptr = lhs + 2
					if byte_in_range(h, h.ptr) == '_' {
						h.ptr = lhs + 3
					}
				}
				if byte_in_range(h, h.ptr) == '.' && !is_digit(byte_in_range(h, h.ptr + 1)) {
					h.ptr += 1
				}
				emit(h, TOKEN_VARIABLE_PARAMETER, lhs, h.ptr)
				c = byte_in_range(h, h.ptr)
				// a head starts with a letter, `$`, or a UTF-8 byte
				if c >= 0x80 || is_letter(c) || c == '$' {
					lhs = h.ptr
					wl_name(h)
					emit(h, TOKEN_TYPE, lhs, h.ptr)
				}
				continue
			}
			// symbols, with optional contexts: ` System`Plot `, ` `Private`x `;
			// after a leading backtick the next byte must start the name
			if is_ident_start(c2 if c == '`' else c) {
				h.ptr = lhs + u32(c == '`')
				p := lhs
				for {
					wl_name(h)
					if byte_in_range(h, h.ptr) == '`' {
						if is_ident_start(byte_in_range(h, h.ptr + 1)) {
							h.ptr += 1
							p = h.ptr
							continue
						}
					}
					break
				}
				if p > lhs {
					emit(h, TOKEN_NAMESPACE, lhs, p)
					lhs = p
				}
				rhs := h.ptr
				c = byte_at(h, lhs)
				c2 = byte_in_range(h, rhs)
				hl = TOKEN_VARIABLE
				classified: {
					// a pattern name: `x_`, `x:{__}`
					p = byte_in_range(h, rhs + 1)
					if c2 == '_' || c2 == ':' && !in_set(p, {':', '=', '>'}) {
						hl = TOKEN_VARIABLE_PARAMETER
						break classified
					}
					if c == '$' {
						hl = TOKEN_VARIABLE_SPECIAL
						break classified
					}
					kind := keyword_value(h, &wolfram_words, lhs, rhs)
					// `f[`, `f @ x`, `f /@ xs`, `f //@ x`; `xs[[1]]` is a part, not a call
					p = lex_skip_space_at(h, rhs)
					c2 = byte_in_range(h, p)
					q := byte_in_range(h, p + 1)
					call := c2 == '[' && q != '[' || c2 == '@' ||
						c2 == '/' && (q == '@' || q == '/' && byte_in_range(h, p + 2) == '@')
					if i32(kind) >= 0 {
						hl = TOKEN_FUNCTION if call && kind == TOKEN_TYPE_BUILTIN else kind
						break classified
					}
					// `q`: just past the last byte before the name and its blanks
					q = lhs
					for q > h.src_base {
						kind = byte_at(h, q - 1)
						if !in_set(kind, {'\t', ' '}) {
							break
						}
						q -= 1
					}
					// postfix application: `x // f`
					if !call {
						call = q >= h.src_base + 2 && match_at(h, q - 2, "//")
					}
					if call {
						hl = TOKEN_FUNCTION
						// a definition starts a line or follows a statement `;`,
						// not the `/;` of a condition
						if c2 == '[' {
							kind = 10
							if q > h.src_base {
								kind = byte_at(h, q - 1)
							}
							if in_set(kind, {'\n', '\r'}) ||
								kind == ';' && (q < h.src_base + 2 || byte_at(h, q - 2) != '/') {
								if wl_is_definition(h, p) {
									hl = TOKEN_FUNCTION_DEFINITION
								}
							}
						}
						break classified
					}
					if is_upper(c) {
						hl = TOKEN_FUNCTION if rhs - lhs > 1 && byte_at(h, rhs - 1) == 'Q' else TOKEN_CONSTANT
					}
				}
				emit(h, hl, lhs, rhs)
				continue
			}
			h.ptr = lhs + 1
			hl = TOKEN_NONE
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				hl = TOKEN_PUNCTUATION_BRACKET
			}
			if c == ',' {
				hl = TOKEN_PUNCTUATION_DELIMITER
			}
			// `;` separates; `;;` is a span
			if c == ';' {
				hl = TOKEN_PUNCTUATION_DELIMITER
				if c2 == ';' {
					h.ptr = lhs + 2
					hl = TOKEN_OPERATOR
				}
			}
			if in_set(c, {'!', '&', '\'', '*', '+', '-', '.', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) {
				hl = TOKEN_OPERATOR
				// `<|` and `|>` delimit associations
				if c == '<' && c2 == '|' || c == '|' && c2 == '>' {
					h.ptr = lhs + 2
					hl = TOKEN_PUNCTUATION_BRACKET
				} else {
					for h.ptr < h.end {
						c2 = byte_at(h, h.ptr)
						if !in_set(c2,
							{'!', '&', '\'', '*', '+', '-', '.', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) {
							break
						}
						if c2 == '|' && byte_in_range(h, h.ptr + 1) == '>' {
							break
						}
						h.ptr += 1
					}
					// `/;` attaches a condition
					if byte_at(h, h.ptr - 1) == '/' && byte_in_range(h, h.ptr) == ';' {
						h.ptr += 1
					}
					// message names: `f::usage`
					if h.ptr - lhs == 2 && match_at(h, lhs, "::") {
						if is_ident_start(byte_in_range(h, h.ptr)) {
							emit(h, TOKEN_OPERATOR, lhs, h.ptr)
							lhs = h.ptr
							wl_name(h)
							hl = TOKEN_PROPERTY
						}
					}
				}
			}
			if hl == TOKEN_NONE {
				h.ptr = utf8_span_end(h, h.ptr, h.end)
			}
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		h.stream_depth = false
	}
}

// Returns 1 after the closing quote.
wl_string_body :: proc(h: ^Lexer, quote: u32, multiline: bool, hl, seg: u32) -> u32 {
	seg := seg
	status: u32
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, !multiline)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			status = 1
			break
		}
		// a raw line break: unterminated, left unconsumed
		if c != '\\' {
			break
		}
		emit(h, hl, seg, h.ptr)
		e := wl_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		if h.ptr == h.end && h.ptr > seg && is_newline(byte_at(h, h.ptr - 1)) {
			status = 2
		}
		seg = h.ptr
	}
	emit(h, hl, seg, h.ptr)
	return status
}
