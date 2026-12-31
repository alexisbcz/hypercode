// Ported from pierre/packages/highlights/src/langs/rdf.wat (Apache-2.0)
#+private
package highlights

// The token sits in the low byte. Bit 8 marks the words Turtle (and TriG)
// share with SPARQL; SPARQL matches every word without case.
sparql_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_IMPORT + 256, "prefix base"},
	{TOKEN_BOOLEAN + 256, "true false"},
	{TOKEN_KEYWORD + 256, "graph"},
	{TOKEN_KEYWORD,
		"select construct describe ask where from named distinct reduced order by group having " +
		"limit offset values bind filter optional union minus service silent insert delete data " +
		"with using load clear drop create add move copy to into default all undef as asc desc " +
		"separator"},
	{TOKEN_KEYWORD_OPERATOR, "not in exists"},
}}

@(init, private = "file")
sparql_words_init :: proc "contextless" () {
	keyword_table_init(&sparql_words)
}

hl_sparql :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SPARQL)
	hl_rdf_impl(h, true)
}

hl_turtle :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TURTLE)
	hl_rdf_impl(h, false)
}

// Advance `h.ptr` over one part of a prefixed name: name bytes and `-`, with
// dots only inside. A local part (`local`) also takes `:`, `%` hex escapes,
// and `\` escapes such as `ex:a\,b`.
rdf_name :: proc(h: ^Lexer, local: bool) {
	for {
		scan_ident_run(h, '-')
		c := byte_in_range(h, h.ptr)
		if c == '.' {
			if !is_ident_continue(byte_in_range(h, h.ptr + 1)) {
				break
			}
			h.ptr += 1
			continue
		}
		if !local {
			break
		}
		if c == ':' || c == '%' {
			h.ptr += 1
			continue
		}
		if c != '\\' {
			break
		}
		if byte_in_range(h, h.ptr + 1) <= ' ' {
			break
		}
		h.ptr = utf8_span_end(h, h.ptr + 2, h.end)
	}
}

// Scan a string body from `h.ptr` to its closing quote `q`, three of them when
// `long`. [`seg`,`h.ptr`) is scanned but not yet emitted. A short string also
// ends at a line break. Return `q` while a long string is open at `h.end`.
rdf_string :: proc(h: ^Lexer, q: u32, long: bool, seg: u32) -> u32 {
	long := long
	seg := seg
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, q, true, !long)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == q {
			h.ptr += 1
			if long && (byte_in_range(h, h.ptr) != q || byte_in_range(h, h.ptr + 1) != q) {
				continue
			}
			h.ptr += (u32(long) << 1)
			long = false
			break
		}
		// a raw line break: only a short string stops there, unterminated
		if c != '\\' {
			break
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		// a backslash before a line break stays alone, so the break still
		// ends a short string in whole and line-fed runs alike
		c = byte_in_range(h, h.ptr + 1)
		e := h.ptr + 1 if in_set(c, {'\n', '\r'}) else lex_c_escape_end(h, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return q if long else 0
}

// Saved when a chunk ends and loaded when the next one starts.
Rdf_Impl_Carry :: struct #packed {
	term, nest, long: u32,
}

// Saved when the main loop stops inside a long line.
Rdf_Impl_Locals :: struct #packed {
	sparql, stream_root: bool,
	term, nest, long: u32,
}

// Turtle, TriG, and SPARQL. `term` is the role of the next term: 0 subject,
// 1 predicate, 2 object, 3 after an object or inside an expression, 4 after
// a keyword (until an IRI, `{`, or `.`), 5 a datatype after `^^`. `nest`
// holds the roles around open `[` and `(`, three bits per level. `long` is
// the quote of a long string open at the chunk end. All three are
// checkpointed.
hl_rdf_impl :: proc(h: ^Lexer, sparql: bool) {
	sparql := sparql
	g, term, nest, long: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Rdf_Impl_Locals)^
		sparql = saved.sparql
		term = saved.term
		nest = saved.nest
		long = saved.long
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.rdf_impl
			term = saved.term
			nest = saved.nest
			long = saved.long
		}
		if long != 0 {
			long = rdf_string(h, long, true, h.ptr)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Rdf_Impl_Locals)^ = {sparql = sparql, term = term, nest = nest, long = long,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs := h.ptr
		scan_whitespace(h)
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		h.ptr = lhs + 1
		is_term: {
			if c == '#' {
				h.ptr = lhs
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			if c == '"' || c == '\'' {
				if c2 == c && byte_in_range(h, lhs + 2) == c {
					h.ptr = lhs + 3
					long = rdf_string(h, c, true, lhs)
				} else {
					rdf_string(h, c, false, lhs)
				}
				break is_term
			}
			p: u32
			// an IRI has no blanks and none of `<>"{}|^` and backquote, so
			// `?a < ?b` and `?a<?b ||` stay comparisons
			if c == '<' {
				p = h.ptr
				for {
					g = byte_in_range(h, p)
					if g <= ' ' {
						break
					}
					if in_set(g, {'"', '<', '>', '^', '`', '{', '|', '}'}) {
						break
					}
					p += 1
				}
				if g == '>' {
					h.ptr = p + 1
					emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
					if term != 4 {
						break is_term
					}
					term = 0
					continue
				}
			}
			if (c == '?' || c == '$') && is_ident_continue(c2) {
				scan_ident_run(h, '_')
				emit(h, TOKEN_VARIABLE, lhs, h.ptr)
				break is_term
			}
			// Turtle numbers take a glued sign; SPARQL reads it as an operator
			p = lhs + u32(!sparql && in_set(c, {'+', '-'}))
			g = byte_in_range(h, p)
			if is_digit(g) || g == '.' && is_digit(byte_in_range(h, p + 1)) {
				h.ptr = p
				lex_scan_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				break is_term
			}
			// `@prefix` and `@base` are Turtle directives, any other `@name` a
			// language tag such as `@en-US`
			if c == '@' {
				scan_ident_run(h, '-')
				p = h.ptr - lhs
				if p == 7 && match_at(h, lhs, "@prefix") || p == 5 && match_at(h, lhs, "@base") {
					emit(h, TOKEN_KEYWORD_IMPORT, lhs, h.ptr)
					term = 4
				} else {
					emit(h, TOKEN_ATTRIBUTE if p > 1 else TOKEN_NONE, lhs, h.ptr)
				}
				continue
			}
			if c == '^' && c2 == '^' {
				h.ptr = lhs + 2
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				term = 5
				continue
			}
			if c >= 0x80 || is_letter(c) || c == '_' || c == ':' {
				h.ptr = lhs
				rdf_name(h, false)
				rhs := h.ptr
				hl: u32
				if byte_in_range(h, rhs) == ':' {
					h.ptr = rhs + 1
					p = h.ptr
					rdf_name(h, true)
					// `_:name` is a blank node
					if c == '_' && rhs - lhs == 1 {
						emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
						break is_term
					}
					emit(h, TOKEN_NAMESPACE, lhs, p)
					// RDF names classes in UpperCamelCase
					hl = TOKEN_TYPE if term == 5 || is_upper(byte_at(h, p)) else TOKEN_CONSTANT
					if term == 1 {
						hl = TOKEN_PROPERTY
					}
					if sparql && byte_in_range(h, h.ptr) == '(' {
						hl = TOKEN_FUNCTION
					}
					emit(h, hl, p, h.ptr)
					break is_term
				}
				if c == 'a' && rhs - lhs == 1 {
					emit(h, TOKEN_KEYWORD, lhs, rhs)
					break is_term
				}
				g = keyword_value(h, &sparql_words, LOWER_SCRATCH,
					LOWER_SCRATCH + lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH))
				if i32(g) >= 0 && (sparql || i32(g) >= 256) {
					hl = g & 255
					emit(h, hl, lhs, rhs)
					if hl == TOKEN_BOOLEAN {
						break is_term
					}
					term = 4
					continue
				}
				// other SPARQL words are built-in calls such as `STR(?x)`
				if sparql && byte_in_range(h, lex_skip_space_at(h, rhs)) == '(' {
					emit(h, TOKEN_FUNCTION, lhs, rhs)
					break is_term
				}
				emit(h, TOKEN_NONE, lhs, rhs)
				continue
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				// inside `[` comes a predicate; inside `(` objects, or a path
				// when it opens at a predicate
				if c == '[' || c == '(' {
					nest = (nest << 3) | term
					term = 1 if c == '[' || term == 1 else 3
					continue
				}
				// a closed node or collection is a term of the enclosing role;
				// one that a keyword opened, like `FILTER (...)`, ends the clause
				if c == ']' || c == ')' {
					term = nest & 7
					nest = nest >> 3
					if term != 4 {
						break is_term
					}
				}
				term = 0
				continue
			}
			if in_set(c, {',', '.', ':', ';'}) {
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				term = 0 if c == '.' else (1 if c == ';' else 2)
				continue
			}
			if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
				if c2 == '=' || c2 == c && (c == '&' || c == '|') {
					h.ptr = lhs + 2
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				// a path step keeps the predicate role: `ex:p/ex:q`, `ex:p|ex:q`
				if term == 2 && h.ptr == lhs + 1 && (c == '/' || c == '|') {
					term = 1
				}
				continue
			}
			h.ptr = utf8_span_end(h, h.ptr, h.end)
			emit(h, TOKEN_NONE, lhs, h.ptr)
			continue
		}
		term = 4 if term == 4 else (3 if term >= 2 else term + 1)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.rdf_impl, Rdf_Impl_Carry{term = term, nest = nest, long = long})
		h.stream_depth = false
	}
}
