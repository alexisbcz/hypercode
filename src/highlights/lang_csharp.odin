// Ported from pierre/packages/highlights/src/langs/csharp.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `cs_word_hl` below. `where` is absent
// on purpose: the table hash sees only the first two bytes, the last byte,
// and the length, which `while` shares, so `cs_word_hl` matches it directly;
// `unmanaged` collides with `unchecked` the same way and stays out, and
// the rare `on` and `scoped` share their slot bits with `out` in every
// geometry that fits the range. Groups 11-15 are contextual words that
// are ordinary names outside their syntax; see `cs_contextual`.
cs_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL,
		"if do for try case else goto lock when break catch throw while yield return switch " +
		"checked default finally foreach continue unchecked"},
	// 2: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 256, "enum class struct delegate interface"},
	// 3: declaration, next name is a namespace
	{TOKEN_KEYWORD_DECLARATION + 512, "namespace"},
	// 4: import
	{TOKEN_KEYWORD_IMPORT + 512, "using"},
	// 5: declaration and modifiers
	{TOKEN_KEYWORD_DECLARATION,
		"in out ref var async await const event fixed sealed static unsafe extern global params " +
		"public managed notnull partial private virtual abstract explicit implicit internal " +
		"operator override readonly required volatile protected"},
	// 6: built-in types
	{TOKEN_TYPE_BUILTIN,
		"int bool byte char long nint uint void float nuint sbyte short ulong object string ushort " +
		"decimal double dynamic"},
	// 7: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 8: built-in constant
	{TOKEN_CONSTANT_BUILTIN, "null"},
	// 9: special variables
	{TOKEN_VARIABLE_SPECIAL, "this base"},
	// 10: word operators
	{TOKEN_KEYWORD_OPERATOR, "is as new typeof sizeof nameof stackalloc"},
	// 11: heads a declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 8448, "record"},
	// 12: heads a declaration
	{TOKEN_KEYWORD_DECLARATION + 8192, "file"},
	// 13: opens a query expression
	{TOKEN_KEYWORD_DECLARATION + 2048, "from"},
	// 14: query clauses
	{TOKEN_KEYWORD_DECLARATION + 1024, "by let join into group select equals orderby ascending descending"},
	// 15: accessors
	{TOKEN_KEYWORD_DECLARATION + 4096, "add get set init remove"},
	{TOKEN_KEYWORD_OPERATOR + 16384, "or and not"},
}}

@(init, private = "file")
cs_words_init :: proc "contextless" () {
	keyword_table_init(&cs_words)
}

cs_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Token in the low byte; bits 8-9 select the next-name capture: 1=type,
// 2=namespace - also after `using`. Bits 10-13 flag a contextual word:
// 1024 a query clause, 2048 `from`, 4096 an accessor, 8192 a declaration
// head, 16384 a pattern combinator. -1 means an ordinary identifier.
cs_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	hl := keyword_value(h, &cs_words, lhs, rhs)
	if hl == NONE {
		// the one word the table cannot hold; the wide load stays inside the
		// input slack, as in the table's own compare
		if rhs - lhs == 5 && match_at(h, lhs, "where") {
			return TOKEN_KEYWORD_DECLARATION
		}
	}
	return hl
}

// A contextual word's `kind` when it is a keyword where it stands, else -1
// so it lexes as the name it is: `var file = …`, `foreach (var record in
// records)`, `set.Add(x)`. `p` is the next non-blank byte on the line.
// - Query clauses need an open query (`query`, set by `from`).
// - `from` needs a following name: `from x in xs`.
// - Accessors need a member position (`head`: after `{`, `;`, `}`, `]`, or
// a modifier) and a body, `;`, `=>`, or the line end after them.
// - `record`/`file` need a following word - `record Point(`, `record
// struct`, `file sealed class` - other than `in`, `is`, `as`, or `with`:
// `var record in records`, `record with { }`. Byte tests rather than a
// word scan: a second identifier-scan call site in `hl_csharp` would stop
// the engine inlining the hot one.
// `c` is the byte at `p`, or 0 at `h.end`.
cs_contextual :: proc(h: ^Lexer, kind, p, c, query: u32, head: bool) -> u32 {
	if (kind & 16384) != 0 {
		return kind if is_ident_start(c) || is_digit(c) || in_set(c, {'"', '\'', '(', '<', '>', '[', '{'}) else NONE
	}
	if (kind & 1024) != 0 {
		return kind if query != 0 else NONE
	}
	if (kind & 4096) != 0 {
		if head && (c == 0 || in_set(c, {'\n', '\r', ';', '{'}) || c == '=' && cs_byte(h, p + 1) == '>') {
			return kind
		}
		return NONE
	}
	if !is_ident_start(c) {
		return NONE
	}
	if (kind & 2048) != 0 {
		return kind
	}
	if !is_ident_continue(cs_byte(h, p + 2)) {
		w := load16(h, p)
		if w == pack32("in") || w == pack32("is") || w == pack32("as") {
			return NONE
		}
	}
	return NONE if match_at(h, p, "with") && !is_ident_continue(cs_byte(h, p + 4)) else kind
}

// Scan a string from `h.ptr`. Bytes from `seg` are not yet emitted.
// `kind`: 1 regular, 2 verbatim, 3 raw, 4-6 their format text ending at `}`.
// `flags`: the `$` count in bits 0-7, a raw literal's quote count in bits 8+.
// `nested` keeps braces literal in a hole of a literal that is itself in a hole.
// Return 1 after the closing quote, 2 after an interpolation opener,
// 3 after an escaped line break at `h.end`, or 0 at `h.end` or a regular
// string's raw line break. Emit openers as punctuation.special.
cs_string_body :: proc(h: ^Lexer, kind, flags, nested, seg: u32) -> u32 {
	seg := seg
	e, n, stop, status: u32
	d := flags & 255
	interp := d != 0 && nested == 0
	for {
		// every byte before the next quote, backslash, line break, or - in
		// an interpolated literal - brace is plain body; each stop class
		// is found with one SIMD hop. The brace search also stops at the
		// next quote: past the literal's end it would walk to the next
		// brace anywhere in the file, once per literal.
		if interp && kind < 4 {
			if h.ptr >= stop {
				stop = scan_find3(h, h.ptr, '"', '{', '}')
			}
		} else {
			stop = h.end
		}
		h.ptr = scan_find_special(h, h.ptr, stop, '}' if kind >= 4 else 34, kind == 1 || kind == 4, kind == 1 ||
			kind == 4)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		// a format text's `}` returns 1 and an opener 2, past its `n` braces
		special: {
			e = 1
			n = 1
			if kind >= 4 && c == '}' {
				if d > 1 {
					n = cs_run(h, h.ptr, '}')
					if n > d {
						n = d
					}
				}
				break special
			}
			if c == '"' {
				if kind == 2 {
					// a doubled quote is a verbatim escape
					if cs_byte(h, h.ptr + 1) == '"' {
						h.ptr += 2
						continue
					}
				}
				if kind == 3 {
					n = cs_run(h, h.ptr, '"')
					h.ptr += n
					if n < (flags >> 8) {
						continue
					}
					status = 1
					break
				}
				h.ptr += 1
				status = 1
				break
			}
			// a raw line break ends a regular literal, unconsumed
			if is_newline(c) {
				break
			}
			if c == '\\' {
				n = cs_byte(h, h.ptr + 1)
				if (n | ' ') == 'u' || n == 'x' {
					emit(h, TOKEN_STRING, seg, h.ptr)
					seg = h.ptr
					h.ptr = scan_hex_run(h, h.ptr + 2, 8 if n == 'U' else 4)
					emit(h, TOKEN_STRING_ESCAPE, seg, h.ptr)
				} else {
					if is_newline(n) {
						h.ptr += 1
						continue
					}
					if string_escape_at(h, seg) {
						status = 3
					}
				}
				seg = h.ptr
				continue
			}
			if d > 1 {
				n = cs_run(h, h.ptr, c)
				if c == '}' || n < d {
					h.ptr += n
					continue
				}
				h.ptr += (n - d)
				n = d
				e = 2
				break special
			}
			// a brace: doubled ones are literal, a lone `{` opens an
			// interpolation, and a stray `}` is left as body
			if cs_byte(h, h.ptr + 1) == c {
				h.ptr += 2
				continue
			}
			e = 2
			if c == '{' {
				break special
			}
			h.ptr += 1
			continue
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		h.ptr += n
		emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr - n, h.ptr)
		return e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return status
}

// A backslash before a line break is alone: a char literal never continues.
cs_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	c := cs_byte(h, p + 1)
	if c == 'u' || c == 'x' {
		return scan_hex_run(h, p + 2, 4)
	}
	if c == 'U' {
		return scan_hex_run(h, p + 2, 8)
	}
	if is_newline(c) {
		return p + 1
	}
	return lex_escape_end(h, p)
}

cs_run :: proc(h: ^Lexer, p, c: u32) -> u32 {
	q := p
	for {
		if cs_byte(h, q) == c {
			q += 1
		} else {
			break
		}
	}
	return q - p
}

// The string literal prefix of the bytes `c` `c2` `c3` (0 past `h.end`): bit 0
// for `$`, bit 1 for `@`, in either order, the prefix length in bits 4-7,
// and bit 8 set for any literal; zero when no quote follows.
cs_string_prefix :: proc(h: ^Lexer, c, c2, c3: u32) -> u32 {
	if c == '"' {
		return 256
	}
	flags := u32(c == '$') | (u32(c == '@') << 1)
	if flags == 0 {
		return 0
	}
	if c2 == '"' {
		return flags | 272
	}
	if c3 == '"' && (c2 == '$' || c2 == '@') {
		return (flags | 288) | (1 if c2 == '$' else 2)
	}
	if flags == 1 && c3 == '$' {
		flags = cs_run(h, h.ptr, '$')
		if flags < 16 && cs_byte(h, h.ptr + flags) == '"' {
			return (flags << 4) | 257
		}
	}
	return 0
}

cs_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Csharp_Carry :: struct #packed {
	expect, str_kind, seg, interp, interp_kind, interp_depth, line_head, ctx, outer_kind, outer_depth: u32,
	member, after_type: bool,
}

// Saved when the main loop stops inside a long line.
Csharp_Locals :: struct #packed {
	expect, str_kind, seg, interp, interp_kind, interp_depth, line_head, ctx, outer_kind, outer_depth: u32,
	member, after_type, stream_root: bool,
}

// Checkpointed lexer state:
// `str_kind`: 1 regular, 2 verbatim, 3 raw, 4-6 their format text.
// Bit 8 marks interpolation. `seg` starts bytes not yet emitted.
// `interp_depth` counts parentheses and brackets. `interp` counts braces.
// `interp_kind` stores the string body to resume.
// `outer_kind` and `outer_depth` (parens in bits 16+) keep an outer hole, one level deep.
// `expect` marks the next name's capture. `after_type` persists through
// generic, nullable, array, and qualified type punctuation. A following
// name before `(` is a definition. `member` follows `.`, `?.`, `->`, or `::`.
// `line_head` is 1 until the first token of a line, and 2 inside a `[...]`
// attribute list opened at line start. `ctx` bit 0 permits a member or
// accessor after `{`, `;`, `}`, `]`, or a modifier. Upper bits count query
// braces from 1 so anonymous objects do not end the query.
hl_csharp :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CSHARP)
	expect: u32
	member, after_type: bool
	str_kind, seg, interp, interp_kind, interp_depth, line_head, ctx, outer_kind: u32
	outer_depth: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Csharp_Locals)^
		expect = saved.expect
		member = saved.member
		after_type = saved.after_type
		str_kind = saved.str_kind
		seg = saved.seg
		interp = saved.interp
		interp_kind = saved.interp_kind
		interp_depth = saved.interp_depth
		line_head = saved.line_head
		ctx = saved.ctx
		outer_kind = saved.outer_kind
		outer_depth = saved.outer_depth
		stream_root = saved.stream_root
	} else {
		line_head = 1
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.csharp
			expect = saved.expect
			member = saved.member
			after_type = saved.after_type
			str_kind = saved.str_kind
			seg = saved.seg
			interp = saved.interp
			interp_kind = saved.interp_kind
			interp_depth = saved.interp_depth
			line_head = saved.line_head
			ctx = saved.ctx
			outer_kind = saved.outer_kind
			outer_depth = saved.outer_depth
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Csharp_Locals)^ = {expect = expect, member = member, after_type = after_type,
				str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind, interp_depth = interp_depth,
				line_head = line_head, ctx = ctx, outer_kind = outer_kind, outer_depth = outer_depth,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// an open string body; `seg` is zero across a chunk boundary, where
		// the body resumes at the chunk start
		if str_kind != 0 {
			if h.ptr >= h.end {
				seg = 0
				break
			}
			if seg == 0 {
				seg = h.ptr
			}
			status := cs_string_body(h, str_kind & 255, str_kind >> 8, outer_kind, seg)
			seg = h.ptr
			if (str_kind & 255) >= 4 {
				if status == 1 {
					str_kind = interp_kind
					status = NONE
				}
				if (str_kind & 255) == 4 && status == 0 {
					str_kind = 0
					status = NONE
				}
				if status == NONE {
					interp_kind = outer_kind
					interp = outer_depth & 0xffff
					interp_depth = outer_depth >> 16
					outer_kind = 0
					outer_depth = 0
				}
				continue
			}
			if status == 2 {
				// `{` opened an interpolation: code until the matching `}`
				if interp != 0 {
					outer_kind = interp_kind
					outer_depth = interp | (interp_depth << 16)
				}
				interp_kind = str_kind
				interp = 1
				interp_depth = 0
				str_kind = 0
				seg = 0
			} else {
				// closed, or a regular body cut by a raw line break; a
				// verbatim or raw body, or a regular one continued by an
				// escaped line break at `h.end`, stays open for the next chunk
				if status == 1 || (str_kind & 255) == 1 && status == 0 {
					str_kind = 0
					seg = 0
				}
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			line_head = 1
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := cs_byte(h, h.ptr + 1)
		c3 := cs_byte(h, h.ptr + 2)
		if c == '/' {
			if c2 == '/' {
				lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' else TOKEN_COMMENT)
				continue
			}
			if c2 == '*' {
				lex_block_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '*' &&
					cs_byte(h, h.ptr + 3) != '/' else TOKEN_COMMENT)
				continue
			}
		}
		// a preprocessor directive owns its line
		if (u32(c == '#') & line_head) != 0 {
			h.ptr += 1
			scan_to_line_end(h)
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			line_head = 0
			continue
		}
		at_head := (line_head & 1) != 0
		line_head &= 2
		// a member position lasts one token; the branches below renew it
		was_head := (ctx & 1) != 0
		ctx &= ~u32(1)
		// a string opener with its `$`/`@` prefixes and `"""` is emitted at
		// once; its body is scanned at the top of the loop, where it can
		// also resume after a chunk boundary
		kind := cs_string_prefix(h, c, c2, c3)
		p: u32
		if kind != 0 {
			p = (kind >> 4) & 15
			h.ptr += p
			if (kind & 2) == 0 && cs_byte(h, h.ptr + 1) == '"' && cs_byte(h, h.ptr + 2) == '"' {
				// a raw literal keeps its quote count in bits 16 and up
				c3 = cs_run(h, h.ptr, '"')
				str_kind = (c3 << 16) | 3
				h.ptr += c3
			} else {
				str_kind = 2 if (kind & 2) != 0 else 1
				h.ptr += 1
			}
			// bits 8-15: the `$` count, which is the brace count of a hole
			str_kind |= ((kind & 1) * (p - ((kind >> 1) & 1)) << 8)
			emit(h, TOKEN_STRING, lhs, h.ptr)
			seg = h.ptr
			member = false
			after_type = false
			continue
		}
		if c == '\'' {
			cs_char(h, '\'', false, TOKEN_STRING)
			member = false
			after_type = false
			continue
		}
		// a verbatim identifier `@class` is a plain name
		if c == '@' {
			if is_ident_start(c2) {
				h.ptr += 1
				lex_scan_ident(h)
				emit(h, TOKEN_VARIABLE, lhs, h.ptr)
				member = false
				after_type = false
				continue
			}
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			p = lex_skip_space_at(h, rhs)
			c = cs_byte(h, p)
			// a member name is never a keyword: `x.select`, `this.value`
			kind = NONE
			if !member {
				kind = cs_word_hl(h, lhs, rhs)
			}
			if i32(kind) > 1023 {
				kind = cs_contextual(h, kind, p, c, ctx & ~u32(1), was_head)
			}
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				if (kind & 2048) != 0 {
					if ctx < 2 {
						ctx |= 2
					}
				}
				// a keyword either arms the next-name capture or ends it;
				// `using static` turns `using`'s namespace into capture 3,
				// namespaces up to a type: `using static System.Math`
				if expect == 2 && rhs - lhs == 6 && match_at(h, lhs, "static") {
					expect = 3
				} else {
					expect = (kind >> 8) & 3
				}
				// a modifier keeps a member position: `private set;`
				if kind == TOKEN_KEYWORD_DECLARATION {
					ctx |= u32(was_head)
				}
				after_type = hl == TOKEN_TYPE_BUILTIN
			} else if line_head != 0 {
				// `[Obsolete]`, `[return: NotNull]`: names are attributes,
				// their arguments ordinary code
				hl = TOKEN_ATTRIBUTE if is_upper(byte_at(h, lhs)) else TOKEN_VARIABLE
				after_type = false
			} else if expect != 0 {
				hl = TOKEN_TYPE if expect == 1 || expect == 3 && c != '.' else TOKEN_NAMESPACE
				after_type = expect == 1
				// a dotted namespace keeps its capture: `Demo.App`
				if expect == 1 || c != '.' {
					expect = 0
				}
			} else if member {
				// `List.Empty` is a nested type or static member,
				// `obj.field` a field, `obj.Call(` a method
				if c == '(' {
					hl = TOKEN_FUNCTION_METHOD
					after_type = false
				} else {
					after_type = is_upper(byte_at(h, lhs))
					hl = TOKEN_TYPE if after_type else TOKEN_PROPERTY
				}
			} else if c == '(' {
				// after a type, `Name(` declares a method;
				// elsewhere it is a call - C# capitalizes
				// methods, so the case says nothing here
				hl = TOKEN_FUNCTION_DEFINITION if after_type else TOKEN_FUNCTION
				after_type = false
			} else if lex_is_const_case(h, lhs, rhs) {
				hl = TOKEN_CONSTANT
				after_type = false
			} else {
				after_type = is_upper(byte_at(h, lhs))
				hl = TOKEN_TYPE if after_type else TOKEN_VARIABLE
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = false
			after_type = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			// a bracket opening a line starts an attribute list
			if c == '[' {
				line_head = u32(at_head) << 1
				if at_head {
					p = h.ptr
					for {
						p += 1
						c3 = cs_byte(h, p)
						if in_set(c3, {'\x00', '\n', '\r', ']'}) {
							break
						}
					}
					p = lex_skip_space_at(h, p + 1)
					if c3 == ']' && cs_byte(h, p) == '=' && cs_byte(h, p + 1) != '=' {
						line_head = 0
					}
				}
			}
			if c == ']' {
				line_head = 0
			}
			// `{`, `}`, and an attribute's `]` start a member position; a
			// block's end also ends any query in it
			ctx |= u32(in_set(c, {']', '{', '}'}))
			if ctx >= 2 {
				if c == '{' {
					ctx += 2
				}
				if c == '}' {
					ctx -= 2
				}
			}
			h.ptr += 1
			if interp != 0 {
				if in_set(c, {'(', '['}) {
					interp_depth += 1
				}
				if interp_depth != 0 && in_set(c, {')', ']'}) {
					interp_depth -= 1
				}
				if c == '{' {
					interp += 1
				}
				if c == '}' {
					interp -= 1
					if interp == 0 {
						// the brace matching `{` returns to the string body
						p = (interp_kind >> 8) & 255
						if p > 1 {
							c3 = cs_run(h, h.ptr, '}')
							h.ptr += (c3 if c3 < p else p - 1)
						}
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						str_kind = interp_kind
						interp_kind = outer_kind
						interp = outer_depth & 0xffff
						interp_depth = outer_depth >> 16
						outer_kind = 0
						outer_depth = 0
						seg = h.ptr
						member = false
						expect = 0
						after_type = false
						continue
					}
				}
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			member = false
			// array brackets keep a type pending; the others end it along
			// with any declaration head
			if c != '[' && c != ']' {
				after_type = false
				expect = 0
			}
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			expect = 0
			if c == ';' {
				after_type = false
				if ctx < 4 {
					ctx = 1
				}
			}
			continue
		}
		if c == ':' {
			if interp == 1 && interp_depth == 0 && c2 != ':' {
				str_kind = (interp_kind & 0xffff) + 3
				seg = h.ptr + 1
			}
			h.ptr += (2 if c2 == ':' else 1)
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = c2 == ':'
			after_type = false
			// a stale capture never crosses `:` onto the name after it
			expect = 0
			continue
		}
		// member access: `.`, `?.`, and `->`; `..` is a range
		if c == '.' || c == '?' && c2 == '.' || c == '-' && c2 == '>' {
			if c == '.' {
				h.ptr += (2 if c2 == '.' else 1)
				emit(h, TOKEN_OPERATOR if c2 == '.' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = c2 != '.'
				if c2 == '.' {
					after_type = false
				}
			} else {
				h.ptr += 2
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				member = true
			}
			continue
		}
		if cs_is_op(c) {
			h.ptr += 1
			if c == '=' && c2 == '>' {
				h.ptr += 1
			} else if c2 == '=' || c == c2 && in_set(c, {'&', '+', '-', '<', '>', '?', '|'}) {
				h.ptr += 1
				if (c == '>' || c == '?') && (cs_byte(h, h.ptr) == '>' || cs_byte(h, h.ptr) == '=') {
					h.ptr += 1
					if c == '>' && cs_byte(h, h.ptr) == '=' {
						h.ptr += 1
					}
				}
				if c == '<' && cs_byte(h, h.ptr) == '=' {
					h.ptr += 1
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = false
			// the angles of a generic - `>>` closes two - and a nullable
			// `?` keep the type pending; any other operator ends it, and so
			// does a spaced one, which type syntax never is: `IsValid ?
			// Save()`, `Count > Limit()`
			if lex_is_type_glue(h, lhs, h.ptr) {
				if gap != lhs || at_head {
					after_type = false
				}
			} else {
				after_type = false
			}
			continue
		}
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
		after_type = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.csharp,
			Csharp_Carry{expect = expect, member = member, after_type = after_type, str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind, interp_depth = interp_depth, line_head = line_head, ctx = ctx, outer_kind = outer_kind, outer_depth = outer_depth})
		h.stream_depth = false
	}
}

cs_char_body :: proc(h: ^Lexer, quote: u32, multiline: bool, hl, seg: u32) -> u32 {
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
		e := cs_escape_end(h, h.ptr)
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

cs_char :: proc(h: ^Lexer, quote: u32, multiline: bool, hl: u32) {
	lhs := h.ptr
	h.ptr += 1
	status := cs_char_body(h, quote, multiline, hl, lhs)
	if h.streaming && h.ptr == h.eof && status != 1 && (multiline || status == 2) {
		h.stream_mode = 2
		h.stream_a = quote
		h.stream_b = u32(multiline)
		h.stream_hl = hl
	}
}
