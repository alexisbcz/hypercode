// Ported from pierre/packages/highlights/src/langs/promql.wat (Apache-2.0)
#+private
package highlights

// Matched without case, like the Prometheus lexer. Functions are not listed:
// any other name before `(` is a call. Token in the low byte; 256 marks the
// grouping words whose next `(` opens a label list.
promql_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD + 256, "by without on ignoring group_left group_right"},
	{TOKEN_KEYWORD,
		"bool offset sum min max avg group stddev stdvar count count_values bottomk topk quantile " +
		"limitk limit_ratio"},
	{TOKEN_KEYWORD_OPERATOR, "and or unless atan2"},
	{TOKEN_NUMBER, "inf nan"},
}}

@(init, private = "file")
promql_words_init :: proc "contextless" () {
	keyword_table_init(&promql_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Promql_Carry :: struct #packed {
	nest, arm: u32,
}

// Saved when the main loop stops inside a long line.
Promql_Locals :: struct #packed {
	nest, arm: u32,
	stream_root: bool,
}

// `nest` is a stack of open brackets, two bits per level: 1 for `{` or a
// label list such as `by (job)`, where names are labels, 2 for `[`, where
// `:` separates a subquery step, and 0 otherwise. `arm` is 1 right after a
// grouping word and 2 right after `=~` or `!~`, where a string is a regex.
// Both are checkpointed.
hl_promql :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PROMQL)
	hl, nest, arm: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Promql_Locals)^
		nest = saved.nest
		arm = saved.arm
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.promql
			nest = saved.nest
			arm = saved.arm
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Promql_Locals)^ = {nest = nest, arm = arm, stream_root = stream_root}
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
		was := arm
		arm = 0
		// a comment keeps a pending label list or regex
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			arm = was
			continue
		}
		// backquoted strings have no escapes and may span lines
		if in_set(c, {'"', '\'', '`'}) {
			hl = TOKEN_STRING_REGEX if was == 2 else TOKEN_STRING
			if c == '`' {
				lex_raw_string(h, c, true, hl)
			} else {
				lex_string(h, c, false, hl)
			}
			continue
		}
		// Grafana template variables: `name` and `${name:format}`
		if c == '$' && (c2 == '{' || is_ident_continue(c2)) {
			h.ptr = lhs + 1 + u32(c2 == '{')
			if c2 == '{' {
				scan_ident_run(h, ':')
				h.ptr += u32(byte_in_range(h, h.ptr) == '}')
			} else {
				scan_ident_run(h, '_')
			}
			emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
			continue
		}
		// the identifier run also takes duration units and runs: `5m`, `1h30m`
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// names; metric names may contain `:` and start with one outside `[`
		if is_name_start(c) || c == ':' && (nest & 2) == 0 {
			scan_ident_run(h, ':')
			rhs := h.ptr
			classified: {
				hl = TOKEN_PROPERTY
				if (nest & 1) != 0 {
					break classified
				}
				// a keyword can name a metric: `count{job="a"}`, `offset[5m]`
				p := byte_in_range(h, lex_skip_space_at(h, rhs))
				hl = TOKEN_VARIABLE
				if p == '{' || p == '[' {
					break classified
				}
				g := keyword_value(h, &promql_words, LOWER_SCRATCH,
					LOWER_SCRATCH + lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH))
				if i32(g) >= 0 {
					hl = g & 255
					arm = g >> 8
					break classified
				}
				hl = TOKEN_FUNCTION if p == '(' else TOKEN_VARIABLE
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			if in_set(c, {'(', '[', '{'}) {
				nest = (nest << 2) | (u32(c == '{' || c == '(' && was == 1) | u32(c == '[') << 1)
			} else {
				nest = nest >> 2
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if in_set(c, {',', ':'}) {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		// comparisons and matchers stay whole: `==`, `!=`, `<=`, `>=`, `=~`, `!~`
		if in_set(c, {'!', '%', '*', '+', '-', '/', '<', '=', '>', '@', '^', '~'}) {
			if in_set(c, {'!', '<', '=', '>'}) && c2 == '=' || in_set(c, {'!', '='}) && c2 == '~' {
				h.ptr = lhs + 2
				if c2 == '~' {
					arm = 2
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.promql, Promql_Carry{nest = nest, arm = arm})
		h.stream_depth = false
	}
}
