// Ported from pierre/packages/highlights/src/langs/kusto.wat (Apache-2.0)
#+private
package highlights

// Kusto (KQL) and Splunk SPL share this lexer: both are pipe queries where
// the word after `|` is a command, so commands are not listed. Token in the
// low byte. Bit 256 marks a Kusto word, 512 a Splunk word. 1024: the next
// name is a keyword too (`kind=inner`, `nulls last`), 2048: a literal type
// whose `(...)` holds a value (`datetime(2024-01-01)`), 4096: the next name
// is declared.
kusto_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 4352, "let"},
	{TOKEN_KEYWORD + 1280, "kind nulls"},
	{TOKEN_KEYWORD + 256, "set declare on asc desc with step to from print union range datatable"},
	{TOKEN_KEYWORD + 768, "by as where"},
	{TOKEN_KEYWORD + 512, "over output outputnew"},
	{TOKEN_KEYWORD_OPERATOR + 768, "and or not in"},
	{TOKEN_KEYWORD_OPERATOR + 256, "has contains startswith endswith between matches regex has_any has_all hasprefix"},
	{TOKEN_KEYWORD_OPERATOR + 512, "xor like"},
	{TOKEN_TYPE_BUILTIN + 256, "bool dynamic int long real string decimal"},
	{TOKEN_TYPE_BUILTIN + 2304, "datetime timespan guid time"},
	{TOKEN_BOOLEAN + 768, "true false"},
	{TOKEN_FUNCTION + 512, "count"},
}}

@(init, private = "file")
kusto_words_init :: proc "contextless" () {
	keyword_table_init(&kusto_words)
}

hl_kusto :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_KUSTO)
	hl_kusto_impl(h, false)
}

// Saved when a chunk ends and loaded when the next one starts.
Kusto_Impl_Carry :: struct #packed {
	expect: u32,
}

// Saved when the main loop stops inside a long line.
Kusto_Impl_Locals :: struct #packed {
	spl, stream_root: bool,
	expect: u32,
}

// `spl` is 1 for Splunk: names are matched without case and may hold `.`,
// `[` also starts a command (a subsearch), and ` ` ` is a comment
// instead of a string. `expect` is 1 where a command name may follow, 2
// where a keyword value may follow (`kind=inner`), and 3 after `let`. It
// is checkpointed.
hl_kusto_impl :: proc(h: ^Lexer, spl: bool) {
	spl := spl
	hl, expect: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Kusto_Impl_Locals)^
		spl = saved.spl
		expect = saved.expect
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.kusto_impl
			expect = saved.expect
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Kusto_Impl_Locals)^ = {spl = spl, expect = expect, stream_root = stream_root}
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
		// comments keep a pending command
		if !spl && c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			expect = was
			continue
		}
		g: u32
		if c == '`' {
			hl = TOKEN_COMMENT if spl else TOKEN_STRING
			if c2 == '`' && byte_in_range(h, lhs + 2) == '`' {
				h.ptr = lhs + 3
				g = 0
				for {
					h.ptr = lex_find_byte(h, h.ptr, '`')
					if h.ptr >= h.end {
						break
					}
					h.ptr += 1
					if byte_in_range(h, h.ptr) != '`' {
						continue
					}
					if byte_in_range(h, h.ptr + 1) != '`' {
						continue
					}
					h.ptr += 2
					g = 1
					break
				}
				emit(h, hl, lhs, h.ptr)
				if g == 0 {
					stream_set_fixed32(h, pack32("```"), 3, hl)
				}
				if spl {
					expect = was
				}
				continue
			}
			// a Splunk macro: `name(args)`
			h.ptr = scan_find_special(h, lhs + 1, h.end, '`', false, true)
			h.ptr += u32(byte_in_range(h, h.ptr) == '`')
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			continue
		}
		// Kusto prefixes: `@` verbatim (no escapes), `h` obfuscated, or both
		p := lhs
		if (c | ' ') == 'h' && in_set(c2, {'"', '\'', '@'}) {
			p += 1
		}
		g = byte_in_range(h, p)
		rhs := u32(g == '@')
		if rhs != 0 {
			p += 1
			g = byte_in_range(h, p)
		}
		if g == '"' || g == '\'' {
			emit(h, TOKEN_STRING, lhs, p)
			h.ptr = p
			// a Splunk 'name' is a field
			hl = TOKEN_VARIABLE if spl && g == '\'' else TOKEN_STRING
			if rhs != 0 {
				lex_raw_string(h, g, false, hl)
			} else {
				lex_string(h, g, false, hl)
			}
			continue
		}
		// Kusto `left`, Splunk `token`$`
		if c == '$' && is_ident_continue(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '.' if spl else '_')
			h.ptr += u32(byte_in_range(h, h.ptr) == '$')
			emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
			continue
		}
		// a sign right after `=` belongs to the value: `earliest=-24h@h`
		if in_set(c, {'+', '-'}) && is_digit(c2) && lhs > h.src_base && byte_at(h, lhs - 1) == '=' {
			// the number branch below scans from `h.ptr`, past the sign
			h.ptr = lhs + 1
			c = '0'
		}
		// the identifier run takes timespan units (`5m`, `1.5h`); Splunk
		// snaps a time to a unit with `@`: `-24h@h`, `@d`
		if is_digit(c) || c == '.' && is_digit(c2) || c == '@' && is_name_start(c2) {
			if c != '@' {
				lex_scan_number(h)
			}
			if byte_in_range(h, h.ptr) == '@' && is_name_start(byte_in_range(h, h.ptr + 1)) {
				h.ptr += 1
				scan_ident_run(h, '_')
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// management commands: `.create table`, `.show`
		if c == '.' && is_name_start(c2) && lex_line_byte_before(h, lhs) == 0 {
			h.ptr = lhs + 1
			scan_ident_run(h, '-')
			emit(h, TOKEN_KEYWORD, lhs, h.ptr)
			continue
		}
		// names; Kusto `!has` and `!in` are one operator
		if is_name_start(c) || c == '!' && is_name_start(c2) {
			p = lhs + u32(c == '!')
			h.ptr = p
			// command names may hold `-`: `mv-expand`, `project-away`
			scan_ident_run(h, '-' if was == 1 else ('.' if spl else '_'))
			rhs = h.ptr
			classified: {
				hl = TOKEN_KEYWORD
				if c != '!' && (was == 1 || was == 2) {
					break classified
				}
				g = rhs
				// `has_cs`, `!contains_cs`: case-sensitive forms of an operator
				if !spl && rhs - p > 3 && match_at(h, rhs - 3, "_cs") {
					g = rhs - 3
				}
				if spl {
					g = keyword_value(h, &kusto_words, LOWER_SCRATCH,
						LOWER_SCRATCH + lex_lower_copy(h, p, rhs, LOWER_SCRATCH))
				} else {
					hl = g
					g = keyword_value(h, &kusto_words, p, g)
					// only an operator takes the `_cs` suffix
					if hl != rhs {
						if (g & 255) != TOKEN_KEYWORD_OPERATOR {
							g = NONE
						}
					}
				}
				if i32(g) >= 0 && (g & (u32(256) << (u32(spl) & 31))) != 0 {
					hl = g & 255
					if (g & 1024) != 0 {
						expect = 2
					}
					if (g & 4096) != 0 {
						expect = 3
					}
					if hl == TOKEN_KEYWORD_OPERATOR {
						// `in~`, `has~`: case-insensitive forms
						rhs += u32(byte_in_range(h, rhs) == '~')
						break classified
					}
					if c != '!' {
						// `datetime(2024-01-01 10:00)` holds a literal value
						if (g & 2048) != 0 && byte_in_range(h, rhs) == '(' {
							emit(h, hl, lhs, rhs)
							lhs = rhs + 1
							emit(h, TOKEN_PUNCTUATION_BRACKET, rhs, lhs)
							rhs = scan_find_special(h, lhs, h.end, ')', false, true)
							hl = TOKEN_NUMBER
						}
						break classified
					}
				}
				hl = TOKEN_OPERATOR
				if c == '!' {
					rhs = p
					break classified
				}
				p = byte_in_range(h, lex_skip_space_at(h, rhs))
				hl = TOKEN_FUNCTION
				if p == '(' {
					break classified
				}
				// `extend total = a + b`, Splunk `index=main`
				hl = TOKEN_VARIABLE
				if was == 3 {
					break classified
				}
				g = lex_skip_space_at(h, rhs)
				g = byte_in_range(h, g + 1)
				if p == '=' && g != '=' && g != '~' {
					hl = TOKEN_PROPERTY
				}
			}
			h.ptr = rhs
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		if c == '|' {
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			expect = 1
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			if spl && c == '[' {
				expect = 1
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if in_set(c, {',', '.', ':', ';'}) && c2 != '.' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if c < 0x80 {
			// comparisons stay whole: `==`, `!=`, `<=`, `>=`, `=~`, `!~`, `..`
			if in_set(c, {'!', '<', '=', '>'}) && c2 == '=' || in_set(c, {'!', '='}) && c2 == '~' ||
				c == '.' && c2 == '.' {
				h.ptr = lhs + 2
			}
			// `kind = inner`
			if was == 2 && c == '=' {
				expect = was
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.kusto_impl, Kusto_Impl_Carry{expect = expect})
		h.stream_depth = false
	}
}
