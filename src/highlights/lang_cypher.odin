// Ported from pierre/packages/highlights/src/langs/cypher.wat (Apache-2.0)
#+private
package highlights

// Matched without case. Words that also make common names, such as
// `node`, `key`, and `type`, stay out.
cypher_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD,
		"match optional where return with create merge set delete detach remove unwind call yield " +
		"order by skip limit asc desc ascending descending distinct union all as on foreach load " +
		"csv from headers fieldterminator using periodic commit index constraint unique drop " +
		"exists for require show transactions"},
	{TOKEN_KEYWORD_OPERATOR, "and or xor not in is starts ends contains"},
	{TOKEN_KEYWORD_CONTROL, "case when then else end"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
}}

@(init, private = "file")
cypher_words_init :: proc "contextless" () {
	keyword_table_init(&cypher_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Cypher_Carry :: struct #packed {
	maps, label: u32,
}

// Saved when the main loop stops inside a long line.
Cypher_Locals :: struct #packed {
	maps, label: u32,
	stream_root: bool,
}

// `maps` is a bit stack of open brackets, 1 for `{`: inside a map `key:`
// names a property, elsewhere `:` starts a label or relationship type.
// `label` is 1 where a label may follow (after `:`, or `|`, `&`, `!`
// between labels) and 2 right after one. Both are checkpointed.
hl_cypher :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CYPHER)
	hl, maps, label: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Cypher_Locals)^
		maps = saved.maps
		label = saved.label
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.cypher
			maps = saved.maps
			label = saved.label
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Cypher_Locals)^ = {maps = maps, label = label, stream_root = stream_root}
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
		was := label
		label = 0
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		// string literals may span lines
		if c == '"' || c == '\'' {
			lex_string(h, c, true, TOKEN_STRING)
			continue
		}
		if c == '$' && is_ident_continue(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		g: u32
		// names: plain or in backquotes, which only a backquote closes
		if c >= 0x80 || is_letter(c) || c == '_' || c == '`' {
			if c == '`' {
				h.ptr = scan_find_special(h, lhs + 1, h.end, '`', false, true)
				h.ptr += u32(byte_in_range(h, h.ptr) == '`')
			} else {
				scan_ident_run(h, '_')
			}
			rhs := h.ptr
			p := byte_in_range(h, lex_skip_space_at(h, rhs))
			classified: {
				hl = TOKEN_TYPE
				if was == 1 {
					label = 2
					break classified
				}
				// `n.name` and `apoc.coll.sum(...)`, but not the end of `1..n`
				hl = TOKEN_FUNCTION if p == '(' else TOKEN_PROPERTY
				if lhs > h.src_base && byte_at(h, lhs - 1) == '.' && (lhs - 1 <= h.src_base ||
					byte_at(h, lhs - 2) != '.') {
					break classified
				}
				hl = TOKEN_PROPERTY
				if (maps & 1) != 0 && p == ':' {
					break classified
				}
				if c != '`' {
					g = keyword_value(h, &cypher_words, LOWER_SCRATCH,
						LOWER_SCRATCH + lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH))
					hl = g
					if i32(g) >= 0 {
						break classified
					}
				}
				hl = TOKEN_FUNCTION if p == '(' else TOKEN_VARIABLE
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			if in_set(c, {'(', '[', '{'}) {
				maps = (maps << 1) | u32(c == '{')
			} else {
				maps = maps >> 1
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == '.' && c2 == '.' {
			h.ptr = lhs + 2
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		if in_set(c, {',', '.', ':', ';'}) {
			if c == ':' {
				label = u32((maps & 1) == 0)
			}
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		// arrows and comparisons stay whole: `-->`, `<-`, `<>`, `=~`, `+=`
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '^', '|', '~'}) {
			for {
				g = byte_in_range(h, h.ptr)
				if g == '/' {
					break
				}
				if !in_set(g, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '^', '|', '~'}) {
					break
				}
				h.ptr += 1
			}
			if was == 2 && in_set(c, {'!', '&', '|'}) {
				label = 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.cypher, Cypher_Carry{maps = maps, label = label})
		h.stream_depth = false
	}
}
