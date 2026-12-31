// Ported from pierre/packages/highlights/src/langs/log.wat (Apache-2.0)
#+private
package highlights

// Month names (+256) count only before a day number.
log_words := Keyword_Table{groups = {
	{TOKEN_DIFF_MINUS,
		"error err fatal ftl critical crit severe alert emerg emergency panic fail failed failure " +
		"traceback"},
	{TOKEN_CONSTANT, "warn warning wrn"},
	{TOKEN_DIFF_PLUS, "info inf information notice"},
	{TOKEN_COMMENT, "debug dbg trace trc verbose vrb fine finer finest"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_NUMBER + 256, "jan feb mar apr may jun jul aug sep oct nov dec"},
}}

@(init, private = "file")
log_words_init :: proc "contextless" () {
	keyword_table_init(&log_words)
}

log_is_mark :: proc(c: u32) -> bool {
	return in_set(c, {'(', ')', ':', '=', '[', ']', '|'})
}

// Saved when the main loop stops inside a long line.
Log_Locals :: struct #packed {
	plain: u32,
	stream_root: bool,
}

// Plain text collects in one pending run from `plain`, emitted before the next
// styled token.
hl_log :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_LOG)
	plain: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Log_Locals)^
		plain = saved.plain
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		plain = h.ptr
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Log_Locals)^ = {plain = plain, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		scan_whitespace(h)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		hl := TOKEN_NONE
		h.ptr = lhs + 1
		classified: {
			p: u32
			if is_ident_start(c) && c != '$' {
				scan_ident_run(h, 0)
				n := h.ptr - lhs
				p = byte_in_range(h, h.ptr)
				if p == ':' && h.ptr + 3 <= h.end && match_at(h, h.ptr + 1, "//") {
					n = h.ptr + 3
					for {
						h.ptr += 1
						if h.ptr >= h.end {
							break
						}
						p = byte_at(h, h.ptr)
						if in_set(p, {'\t', '\n', '', '', '\r', ' ', '"', '\'', '<', '>'}) {
							break
						}
					}
					for h.ptr > n {
						p = byte_at(h, h.ptr - 1)
						if !in_set(p, {',', '.', ':', ';'}) && !in_set(p, {')', ']'}) {
							break
						}
						h.ptr -= 1
					}
					hl = TOKEN_LINK_URI
					break classified
				}
				if n - 2 <= 9 {
					// a lowercase level needs a mark beside it, so prose stays plain
					if c >= 'a' && !log_is_mark(p) && (lhs <= h.src_base || !log_is_mark(byte_at(h, lhs - 1))) {
						if n == 4 {
							hl = TOKEN_BOOLEAN if match_at(h, lhs,
								"true") else (TOKEN_CONSTANT_BUILTIN if match_at(h, lhs, "null") else TOKEN_NONE)
						}
						if n == 5 && match_at(h, lhs, "fals") && byte_at(h, lhs + 4) == 'e' {
							hl = TOKEN_BOOLEAN
						}
					} else {
						hl = keyword_value(h, &log_words, LOWER_SCRATCH,
							LOWER_SCRATCH + lex_lower_copy(h, lhs, h.ptr, LOWER_SCRATCH))
						if i32(hl) >= 256 {
							hl = TOKEN_NUMBER if is_upper(c) && p == ' ' &&
								is_digit(byte_in_range(h, h.ptr + 1)) else TOKEN_NONE
							break classified
						}
						if i32(hl) >= 0 {
							break classified
						}
						hl = TOKEN_NONE
					}
					if hl != 0 {
						break classified
					}
				}
				if n == 1 && p == ']' && lhs > h.src_base && byte_at(h, lhs - 1) == '[' {
					c &= 0xdf
					if c == 'E' || c == 'F' {
						hl = TOKEN_DIFF_MINUS
					}
					if c == 'W' {
						hl = TOKEN_CONSTANT
					}
					if c == 'I' {
						hl = TOKEN_DIFF_PLUS
					}
					if in_set(c, {'D', 'T', 'V'}) {
						hl = TOKEN_COMMENT
					}
					break classified
				}
				if n == 2 && match_at(h, lhs, "at") {
					hl = TOKEN_NONE if lex_line_byte_before(h, lhs) != 0 else TOKEN_KEYWORD
					break classified
				}
				if p == '(' {
					hl = TOKEN_FUNCTION
					break classified
				}
				if is_upper(c) && (n >= 6 && match_at(h, h.ptr - 5, "Erro") && byte_at(h, h.ptr - 1) == 'r' ||
					n >= 9 && match_at(h, h.ptr - 9, "Exceptio") && byte_at(h, h.ptr - 1) == 'n') {
					hl = TOKEN_TYPE
					break classified
				}
				if n < 7 || !is_hex(c) {
					break classified
				}
				p = lhs
				for p < h.ptr {
					c = byte_at(h, p)
					if !is_hex(c) {
						break classified
					}
					hl |= u32(is_digit(c))
					p += 1
				}
				if hl == 0 {
					break classified
				}
				c = '0'
			}
			if is_digit(c) {
				scan_ident_run(h, 0)
				for {
					p = byte_in_range(h, h.ptr)
					if !in_set(p, {'+', '-', '.', '/', ':'}) && p != ',' {
						break
					}
					c = byte_in_range(h, h.ptr + 1)
					if p == ',' && !is_digit(c) {
						break
					}
					if !is_hex(c) && (p != '/' || !is_letter(c)) {
						break
					}
					h.ptr += 2
					scan_ident_run(h, 0)
				}
				hl = TOKEN_NUMBER
				break classified
			}
			if c == '"' {
				emit(h, TOKEN_NONE, plain, lhs)
				h.ptr = lhs
				lex_string(h, '"', false, TOKEN_STRING)
				plain = h.ptr
				continue
			}
			if c != '\'' || lhs > h.src_base && is_ident_continue(byte_at(h, lhs - 1)) {
				break classified
			}
			p = scan_find_special(h, h.ptr, h.end, '\'', false, true)
			if p >= h.end || byte_at(h, p) != '\'' {
				break classified
			}
			h.ptr = p + 1
			hl = TOKEN_STRING
		}
		if hl != 0 {
			emit(h, TOKEN_NONE, plain, lhs)
			emit(h, hl, lhs, h.ptr)
			plain = h.ptr
		}
	}
	emit(h, TOKEN_NONE, plain, h.ptr)
	if stream_root {
		h.stream_depth = false
	}
}
