// Ported from pierre/packages/highlights/src/langs/surrealql.wat (Apache-2.0)
#+private
package highlights

// Matched without case. Bit 256: the next name is a table, 512: the next
// name is a field.
surrealql_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD + 256, "from into on table only create update delete upsert"},
	{TOKEN_KEYWORD + 512, "field fields"},
	{TOKEN_KEYWORD,
		"select let insert remove live use begin commit cancel sleep kill show where set unset " +
		"merge patch replace fetch split group by order limit start timeout parallel type assert " +
		"schemafull schemaless permissions index event namespace ns db function param analyzer " +
		"user access value values unique search explain with noindex at as asc desc collate " +
		"numeric omit transaction changefeed comment default readonly flexible relation overwrite " +
		"ignore exists full diff before after when drop all tempfiles"},
	{TOKEN_KEYWORD_CONTROL, "if else then end for break continue throw return"},
	{TOKEN_KEYWORD_OPERATOR,
		"and or not is contains containsnot containsall containsany containsnone inside notinside " +
		"allinside anyinside noneinside outside intersects in"},
	{TOKEN_TYPE_BUILTIN,
		"any array bool bytes datetime decimal duration float geometry int number object option " +
		"record string uuid future"},
	{TOKEN_CONSTANT_BUILTIN, "none null"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
surrealql_words_init :: proc "contextless" () {
	keyword_table_init(&surrealql_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Surrealql_Carry :: struct #packed {
	expect, cast_: u32,
}

// Saved when the main loop stops inside a long line.
Surrealql_Locals :: struct #packed {
	expect, cast_: u32,
	stream_root: bool,
}

// `expect` is 1 where a table name may follow (after `FROM`, `->`), 2
// where a field name may follow, and 3 after a table name, where `,`
// starts another. `cast_` counts the open `<` of a cast such
// as `<array<int>>`. Both are checkpointed.
hl_surrealql :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SURREALQL)
	expect, cast_: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Surrealql_Locals)^
		expect = saved.expect
		cast_ = saved.cast_
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.surrealql
			expect = saved.expect
			cast_ = saved.cast_
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Surrealql_Locals)^ = {expect = expect, cast_ = cast_, stream_root = stream_root}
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
		was := expect
		expect = 0
		// comments keep a pending table or field name
		if c == '#' || (c == '-' || c == '/') && c2 == c {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			expect = was
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			expect = was
			continue
		}
		// strings may span lines; `d"..."`, `r"..."`, `u"..."` are typed literals
		hl := TOKEN_STRING
		if in_set(c, {'b', 'd', 'r', 's', 'u'}) && (c2 == '"' || c2 == '\'') {
			hl = TOKEN_STRING_SPECIAL
			h.ptr = lhs + 1
			emit(h, hl, lhs, h.ptr)
			c = c2
		}
		if c == '"' || c == '\'' {
			lex_string(h, c, true, hl)
			continue
		}
		if c == '$' && is_ident_continue(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
			continue
		}
		// the identifier run takes duration units and suffixes: `1h30m`, `10dec`
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if c == '`' {
			h.ptr = scan_find_special(h, lhs + 1, h.end, '`', false, true)
			h.ptr += u32(byte_in_range(h, h.ptr) == '`')
			emit(h, TOKEN_VARIABLE, lhs, h.ptr)
			continue
		}
		p: u32
		if is_name_start(c) {
			scan_ident_run(h, '_')
			rhs := h.ptr
			c2 = byte_in_range(h, rhs)
			g := byte_in_range(h, rhs + 1)
			classified: {
				// `time::now`, `fn::custom`
				hl = TOKEN_FUNCTION
				p = rhs
				for byte_in_range(h, h.ptr) == ':' {
					if byte_in_range(h, h.ptr + 1) != ':' {
						break
					}
					if !is_name_start(byte_in_range(h, h.ptr + 2)) {
						break
					}
					h.ptr += 2
					scan_ident_run(h, '_')
					rhs = h.ptr
				}
				if p != rhs {
					break classified
				}
				// record ids such as `person:[1, 2]`: `[` ORed with 32 is `{`
				key: {
					if c2 == ':' && (is_ident_continue(g) || g == '`' || (g | ' ') == '{') {
						if lhs > h.src_base && byte_at(h, lhs - 1) == '{' {
							break key
						}
						emit(h, TOKEN_TYPE, lhs, rhs)
						lhs = rhs + 1
						emit(h, TOKEN_PUNCTUATION_DELIMITER, rhs, lhs)
						h.ptr = lhs
						if g == '`' {
							h.ptr = scan_find_special(h, lhs + 1, h.end, '`', false, true)
							h.ptr += u32(byte_in_range(h, h.ptr) == '`')
						}
						if lhs + 3 <= h.end && match_at(h, lhs, "\xe2\x9f\xa8") {
							// `⟨` to `⟩` on this line
							h.ptr = lhs + 3
							for h.ptr < h.end {
								p = byte_at(h, h.ptr)
								if in_set(p, {'\n', '\r'}) {
									break
								}
								h.ptr += 1
								if p != 0xe2 {
									continue
								}
								if !match_at(h, h.ptr - 1, "\xe2\x9f\xa9") {
									continue
								}
								h.ptr = utf8_span_end(h, h.ptr, h.end)
								break
							}
						}
						if h.ptr == lhs {
							scan_ident_run(h, '_')
						}
						rhs = h.ptr
						hl = TOKEN_FUNCTION if byte_in_range(h, rhs) == '(' else TOKEN_CONSTANT
						break classified
					}
				}
				hl = TOKEN_TYPE_BUILTIN
				if cast_ != 0 {
					break classified
				}
				// `user.name`, `{ name: value }`
				hl = TOKEN_PROPERTY
				if lhs > h.src_base && byte_at(h, lhs - 1) == '.' {
					break classified
				}
				p = lex_skip_space_at(h, rhs)
				if byte_in_range(h, p) == ':' && byte_in_range(h, p + 1) != ':' {
					break classified
				}
				if was == 2 {
					break classified
				}
				g = keyword_value(h, &surrealql_words, LOWER_SCRATCH,
					LOWER_SCRATCH + lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)) + 1
				// these share a table hash with `delete`, `remove`, `comment`, and `datetime`
				if g == 0 && rhs - lhs <= 8 {
					w := load64(h, LOWER_SCRATCH) & (~u64(0) >> (u64((8 - (rhs - lhs)) << 3) & 63))
					if w == pack64("define") || w == pack64("content") || w == pack64("database") {
						g = TOKEN_KEYWORD + 1
					}
					if w == pack64("relate") {
						g = TOKEN_KEYWORD + 257
					}
				}
				// after `FROM` or `->` a table may share a keyword's name, but
				// `ON TABLE user`, `CREATE ONLY person`, and uppercase words
				// such as `UPDATE WHERE` keep their keywords
				hl = TOKEN_TYPE
				if was == 1 && g < 257 && (g == 0 || !is_upper(c) || !is_upper(byte_at(h, lhs + 1))) {
					expect = 3
					break classified
				}
				if g != 0 {
					hl = TOKEN_VARIABLE
					if byte_in_range(h, p) == '=' {
						break classified
					}
					g -= 1
					hl = g & 255
					expect = g >> 8
					break classified
				}
				hl = TOKEN_FUNCTION if byte_in_range(h, p) == '(' else TOKEN_VARIABLE
			}
			h.ptr = rhs
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		// casts: `<int>`, `<array<string>>`, `<future>`
		if c == '<' && is_name_start(c2) {
			scan_ident_run(h, '_')
			p = byte_in_range(h, h.ptr)
			h.ptr = lhs + 1
			if p == '<' || p == '>' {
				cast_ += 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				continue
			}
		}
		if c == '>' && cast_ != 0 {
			cast_ -= 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == '.' && c2 == '.' {
			h.ptr = lhs + 2
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		if in_set(c, {',', '.', ':', ';'}) {
			if c == ';' {
				cast_ = 0
			}
			// `FROM user, event`
			if c == ',' && was == 3 {
				expect = 1
			}
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
			// graph edges: `->`, `<-`, `<->`; a table name follows
			if c == '-' && c2 == '>' || c == '<' && c2 == '-' {
				h.ptr = lhs + 2
				h.ptr += u32(c == '<' && byte_in_range(h, h.ptr) == '>')
				expect = 1
			} else {
				// `==`, `!=`, `*=`, `?=`, `!~`, `?~`, `&&`, `||`, `??`
				if c2 == '=' || c2 == '~' || c2 == c && in_set(c, {'&', '?', '|'}) {
					h.ptr = lhs + 2
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.surrealql, Surrealql_Carry{expect = expect, cast_ = cast_})
		h.stream_depth = false
	}
}
