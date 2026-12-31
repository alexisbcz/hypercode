// Ported from pierre/packages/highlights/src/langs/elixir.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `ex_word_hl` below. The `__MODULE__`
// family is a prefix check there. `receive` is matched directly: it shares
// its hash features with `require`, as `defguardp` does with `defmacrop`
// and `reraise` with both, and those two rare words stay out.
ex_words := Keyword_Table{groups = {
	// 1: control
	{0,
		"do if fn end for case cond else then with after catch raise throw unless rescue quote " +
		"unquote try"},
	// 2: definitions, next name is a function
	{0, "def defp defmacro defmacrop defguard defdelegate"},
	// 3: definitions, next name is a module
	{0, "defmodule defprotocol defimpl"},
	// 4: other definitions
	{0, "defstruct defexception defoverridable defcallback"},
	// 5: import
	{0, "use alias import require"},
	// 6: word operators
	{0, "in or and not when"},
	// 7: booleans
	{0, "true false"},
	// 8: built-in constant
	{0, "nil"},
	{0, "self super"},
}}

@(init, private = "file")
ex_words_init :: proc "contextless" () {
	keyword_table_init(&ex_words)
}

// The token for a bare word, or -1 for an ordinary identifier. Bit 8 marks
// a definition whose next name is a function, bit 9 one whose next name
// is a module.
ex_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	g := keyword_group(h, &ex_words, lhs, rhs)
	if g == 0 {
		n := rhs - lhs
		if n >= 5 && match_at(h, lhs, "__") && match_at(h, rhs - 2, "__") {
			return TOKEN_VARIABLE_SPECIAL
		}
		// the wide load stays inside the input slack
		if n == 7 && match_at(h, lhs, "receive") {
			return TOKEN_KEYWORD_CONTROL
		}
		return NONE
	}
	if g == 1 {
		return TOKEN_KEYWORD_CONTROL
	}
	if g == 2 {
		return TOKEN_KEYWORD_DECLARATION | 256
	}
	if g == 3 {
		return TOKEN_KEYWORD_DECLARATION | 512
	}
	if g == 4 {
		return TOKEN_KEYWORD_DECLARATION
	}
	if g == 5 {
		return TOKEN_KEYWORD_IMPORT
	}
	if g == 6 {
		return TOKEN_KEYWORD_OPERATOR
	}
	if g == 7 {
		return TOKEN_BOOLEAN
	}
	if g == 8 {
		return TOKEN_CONSTANT_BUILTIN
	}
	return TOKEN_VARIABLE_SPECIAL
}

ex_closer :: proc(open: u32) -> u32 {
	if open == '(' {
		return ')'
	}
	if open == '[' {
		return ']'
	}
	if open == '{' {
		return '}'
	}
	if open == '<' {
		return '>'
	}
	return open
}

// Scan a literal body from `h.ptr`, where its unemitted bytes start
// (`seg`). `lit` packs the body: its `close` byte in bits 0-7, the `open`
// byte that nests in bits 8-15 (zero when none), and `flags` above. The
// body ends at `close` - tripled when `flags` bit 3 is set - at nesting
// depth zero, with `depth` the nesting already open. `flags` bit 0 enables
// escapes and `#{}` interpolation, bit 1 marks a sigil that carries
// modifier letters, bit 2 colors the body as a documentation comment,
// bit 4 keeps the body on one line, bit 5 colors it as a regex, bit 6
// lets a backslash escape only the delimiters (uppercase sigils such as
// `~S"a\"b"`), and bit 7 colors it as a quoted atom. `nested` is nonzero
// inside an interpolation, where a nested literal keeps `#{` plain.
// Returns the status in the low two bits - 1 past the closer, 2 past a
// `#{` that opens an interpolation, emitted as punctuation.special, 0 at
// `h.end` or at the line break of a one-line body - and the nesting depth
// still open in the bits above.
ex_literal_body :: proc(h: ^Lexer, lit, depth, nested: u32) -> u32 {
	depth := depth
	status: bool
	seg := h.ptr
	close := lit & 255
	open := (lit >> 8) & 255
	flags := lit >> 16
	hl := TOKEN_STRING_REGEX if (flags & 32) != 0 else (TOKEN_COMMENT_DOC if (flags & 4) != 0 else (TOKEN_STRING_SPECIAL_SYMBOL if (flags & 128) != 0 else TOKEN_STRING))
	stop := h.ptr
	// `hash` is the next `#` or nesting byte. It starts one below `h.ptr` so the
	// first pass searches; after that a found byte stays valid until `h.ptr`
	// passes it, so escapes before it don't rescan the rest of the body.
	hash := h.ptr - 1
	for {
		if h.ptr >= stop {
			// the line-break stop is a flag test: bit 5 alone (a multi-line
			// regex sigil) would otherwise stop at every line break without
			// advancing
			stop = scan_find_special(h, h.ptr, h.end, close, (flags & 65) != 0, (flags & 16) != 0)
		}
		if h.ptr > hash {
			hash = lex_find_either(h, h.ptr, '#' if (flags & 1) != 0 else close, open if open != 0 else close)
		}
		h.ptr = hash if hash < stop else stop
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == close {
			if depth != 0 {
				depth -= 1
				h.ptr += 1
				continue
			}
			// a heredoc closes only on three closers
			if (flags & 8) != 0 {
				if byte_in_range(h, h.ptr + 1) != close || byte_in_range(h, h.ptr + 2) != close {
					h.ptr += 1
					continue
				}
			}
			// the trailing quotes of a heredoc read below `h.end`, so this
			// cannot overshoot; a sigil carries its modifier letters
			h.ptr += (3 if (flags & 8) != 0 else 1)
			if (flags & 2) != 0 {
				lex_scan_ident(h)
			}
			status = true
			break
		}
		if open != 0 && c == open {
			depth += 1
			h.ptr += 1
			continue
		}
		if is_newline(c) {
			break
		}
		if c == '\\' {
			e: u32
			// an uppercase sigil keeps `\` literal, but it still hides a
			// delimiter that follows it
			if (flags & 1) == 0 {
				e = byte_in_range(h, h.ptr + 1)
				h.ptr += (2 if e == close || open != 0 && e == open else 1)
				continue
			}
			emit(h, hl, seg, h.ptr)
			e = lex_escape_end(h, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = h.ptr
			continue
		}
		if byte_in_range(h, h.ptr + 1) == '{' && nested == 0 {
			emit(h, hl, seg, h.ptr)
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr - 2, h.ptr)
			return 2 | (depth << 2)
		}
		h.ptr += 1
	}
	emit(h, hl, seg, h.ptr)
	return u32(status) | (depth << 2)
}

ex_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '&', '*', '+', '-', '/', '<', '=', '>', '?', '\\', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Elixir_Carry :: struct #packed {
	decl, interp, lit, depth, i_lit, i_depth: u32,
	member, doc_attr: bool,
}

// Saved when the main loop stops inside a long line.
Elixir_Locals :: struct #packed {
	decl, interp, lit, depth, i_lit, i_depth: u32,
	member, doc_attr, stream_root: bool,
}

// An open literal body is described by `lit` and `depth` - see
// `ex_literal_body`; `lit` is nonzero while it is being scanned, and its
// body resumes at `h.ptr`; `i_lit` and `i_depth` hold the
// literal suspended by a `#{` interpolation whose braces `interp` counts. `decl` is 1 after `def` and 2 after `defmodule`;
// `member` is 1 after `.`; `doc_attr` is 1 after `@doc`, `@moduledoc`, or
// `@typedoc`, whose string is documentation. All are checkpointed.
hl_elixir :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ELIXIR)
	decl: u32
	member, doc_attr: bool
	interp, lit, depth, i_lit, i_depth: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Elixir_Locals)^
		decl = saved.decl
		member = saved.member
		doc_attr = saved.doc_attr
		interp = saved.interp
		lit = saved.lit
		depth = saved.depth
		i_lit = saved.i_lit
		i_depth = saved.i_depth
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.elixir
			decl = saved.decl
			member = saved.member
			doc_attr = saved.doc_attr
			interp = saved.interp
			lit = saved.lit
			depth = saved.depth
			i_lit = saved.i_lit
			i_depth = saved.i_depth
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Elixir_Locals)^ = {decl = decl, member = member, doc_attr = doc_attr, interp = interp,
				lit = lit, depth = depth, i_lit = i_lit, i_depth = i_depth, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// an open literal body; every path here leaves its unemitted bytes
		// starting at `h.ptr`, as does a chunk boundary
		if lit != 0 {
			if h.ptr >= h.end {
				break
			}
			status := ex_literal_body(h, lit, depth, interp)
			depth = status >> 2
			status &= 3
			if status == 2 {
				i_lit = lit
				i_depth = depth
				interp = 1
				lit = 0
			} else {
				// status 0 before `h.end` is the line break of a one-line body;
				// at `h.end` (an escaped line break) the body goes on
				if status == 1 || h.ptr < h.end {
					lit = 0
				}
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := byte_in_range(h, h.ptr + 1)
		c3 := byte_in_range(h, h.ptr + 2)
		// only `.` sets `member` and a comment keeps it; every other token
		// clears it
		was_member := member
		member = false
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			member = was_member
			continue
		}
		// strings, charlists, and their `"""` heredocs; a heredoc after
		// `@doc` is documentation. The body is scanned at the top of the
		// loop.
		if c == '"' || c == '\'' {
			if c2 == c && c3 == c {
				lit = 9
				h.ptr += 3
			} else {
				lit = 1
				h.ptr += 1
			}
			lit = c | ((lit | (u32(doc_attr) << 2)) << 16)
			emit(h, TOKEN_COMMENT_DOC if doc_attr else TOKEN_STRING, lhs, h.ptr)
			depth = 0
			doc_attr = false
			continue
		}
		p: u32
		kind: u32
		hl: u32
		// sigils: `~r/.../`, `~s(...)`, `~w[...]`, `~H"""..."""`; a
		// lowercase letter interpolates, an uppercase one does not
		if c == '~' && is_letter(c2) && c3 > ' ' && c3 < 128 && !is_ident_continue(c3) {
			// the opener in `p`, its closer in `kind`, and the flags in `hl`
			p = c3
			kind = ex_closer(p)
			if kind == p {
				p = 0
			}
			hl = 2 | (1 if is_lower(c2) else 64)
			if (c2 | ' ') == 'r' {
				hl |= 32
			}
			hl |= (u32(doc_attr) << 2)
			doc_attr = false
			h.ptr += 3
			if p == 0 && (kind == 34 ||
				kind == 39) && byte_in_range(h, h.ptr) == kind && byte_in_range(h, h.ptr + 1) == kind {
				hl |= 8
				h.ptr += 2
			}
			emit(h, TOKEN_STRING_REGEX if (hl & 32) != 0 else (TOKEN_COMMENT_DOC if (hl & 4) != 0 else TOKEN_STRING),
				lhs, h.ptr)
			lit = (kind | (p << 8)) | (hl << 16)
			depth = 0
			continue
		}
		// atoms: `:name`, `:"quoted"`, `:'quoted'`, `:+`; `::` is a typespec
		// operator. A quoted atom is a one-line literal body in the atom
		// color, so it keeps escapes and `#{}` interpolation.
		if c == ':' && c2 != ':' {
			if c2 == '"' || c2 == '\'' {
				h.ptr += 2
				emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
				lit = c2 | 0x910000
				depth = 0
				continue
			}
			if is_ident_start(c2) {
				h.ptr += 1
				lex_scan_ident(h)
				c3 = byte_in_range(h, h.ptr)
				if c3 == '?' || c3 == '!' {
					h.ptr += 1
				}
				emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
				continue
			}
			if ex_is_op(c2) {
				h.ptr += 1
				for ex_is_op(byte_in_range(h, h.ptr)) {
					h.ptr += 1
				}
				emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
				continue
			}
		}
		// `@attr` module attributes; `@doc` and friends document the next string
		if c == '@' && is_ident_start(c2) {
			h.ptr += 1
			lex_scan_ident(h)
			doc_attr = h.ptr - lhs >= 4 && match_at(h, h.ptr - 3, "doc")
			if doc_attr {
				c3 = byte_in_range(h, lex_skip_space_at(h, h.ptr))
				if c3 != '"' && c3 != '\'' && c3 != '~' && c3 > '\r' {
					doc_attr = false
				}
			}
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			continue
		}
		// `?c` character codes: `?a`, `?é`, and escapes such as `?\n`. A
		// plain character must not run into a name (`?ab` is not one); an
		// escape is always one, but never takes a line break.
		if c == '?' && c2 > ' ' {
			if c2 == '\\' {
				p = lex_escape_end(h, lhs + 1) if c3 > '\r' else 0
			} else {
				p = utf8_span_end(h, h.ptr + 2, h.end)
				if is_ident_continue(byte_in_range(h, p)) {
					p = 0
				}
			}
			if p != 0 {
				h.ptr = p
				emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
				continue
			}
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			// `c3` holds the byte after the name
			c3 = byte_in_range(h, h.ptr)
			if c3 == '?' || c3 == '!' {
				h.ptr += 1
				c3 = byte_in_range(h, h.ptr)
			}
			rhs := h.ptr
			p = lex_skip_space_at(h, rhs)
			// `key:` in a keyword list is an atom
			if c3 == ':' && byte_in_range(h, rhs + 1) != ':' && !was_member {
				h.ptr = rhs + 1
				emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
				decl = 0
				continue
			}
			kind = NONE if was_member else ex_word_hl(h, lhs, rhs)
			if i32(kind) >= 0 {
				hl = kind & 255
				decl = kind >> 8
			} else if decl != 0 {
				hl = TOKEN_FUNCTION_DEFINITION if decl == 1 else TOKEN_TYPE
				// `defmodule Foo.Bar` keeps the head open through the dots
				if decl != 2 || c3 != '.' {
					decl = 0
				}
			} else if is_upper(c) {
				hl = TOKEN_TYPE
			} else {
				c2 = byte_in_range(h, p)
				if was_member {
					hl = TOKEN_FUNCTION_METHOD if c2 == '(' else TOKEN_PROPERTY
				} else {
					// `foo(` and `foo arg` are calls; `_x` and the
					// rest are variables
					if c3 == '(' ||
						p > rhs && (c2 == '"' || c2 == '\'' || c2 == ':' && is_ident_start(byte_in_range(h, p + 1)) ||
							c2 == '@' || is_ident_start(c2) && ex_arg_word(h, p)) {
						hl = TOKEN_FUNCTION
					} else {
						hl = TOKEN_VARIABLE
					}
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			if interp != 0 {
				if c == '{' {
					interp += 1
				}
				if c == '}' {
					interp -= 1
					if interp == 0 {
						// the brace matching `#{` returns to the literal body
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						lit = i_lit
						depth = i_depth
						decl = 0
						continue
					}
				}
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			decl = 0
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			decl = 0
			continue
		}
		if c == '.' && c2 != '.' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = true
			continue
		}
		// `%Struct{}` and `%{}`
		if c == '%' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			continue
		}
		// `&1` captures
		if c == '&' && is_digit(c2) {
			h.ptr += 1
			lex_scan_number(h)
			emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
			continue
		}
		// an operator run: the `ex_is_op` bytes plus `.` and `:`
		if in_set(c, {'!', '&', '*', '+', '-', '.', '/', ':', '<', '=', '>', '?', '\\', '^', '|', '~'}) {
			for {
				c3 = byte_in_range(h, h.ptr)
				if !in_set(c3, {'!', '&', '*', '+', '-', '.', '/', ':', '<', '=', '>', '?', '\\', '^', '|', '~'}) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.elixir,
			Elixir_Carry{decl = decl, member = member, doc_attr = doc_attr, interp = interp, lit = lit, depth = depth, i_lit = i_lit, i_depth = i_depth})
		h.stream_depth = false
	}
}

// Whether the word at `p` can be a bare argument: 1 for a name that is not
// a keyword, 0 for a keyword such as the `do` of a block.
ex_arg_word :: proc(h: ^Lexer, p: u32) -> bool {
	e := p
	for e < h.end {
		if !is_ident_continue(byte_at(h, e)) {
			break
		}
		e += 1
	}
	return keyword_group(h, &ex_words, p, e) == 0
}
