// Ported from pierre/packages/highlights/src/langs/smalltalk.wat (Apache-2.0)
#+private
package highlights

// The kind of a pseudo-variable [lhs,rhs), or 0 for another name.
st_pseudo :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := rhs - lhs
	if n == 11 {
		return TOKEN_VARIABLE_SPECIAL if match_at(h, lhs, "thisContext") else 0
	}
	if n - 3 > 2 {
		return 0
	}
	w := load64(h, lhs) & ((u64(1) << (u64(n << 3) & 63)) - 1)
	if w == pack64("self") || w == pack64("super") {
		return TOKEN_VARIABLE_SPECIAL
	}
	if w == pack64("true") || w == pack64("false") {
		return TOKEN_BOOLEAN
	}
	return TOKEN_CONSTANT_BUILTIN if w == pack64("nil") else 0
}

// Saved when a chunk ends and loaded when the next one starts.
Smalltalk_Carry :: struct #packed {
	nl, operand, bar, param, pragma, def: bool,
	array: u32,
}

// Saved when the main loop stops inside a long line.
Smalltalk_Locals :: struct #packed {
	nl, operand, bar, param, pragma, def, stream_root: bool,
	array: u32,
}

// `operand` is 1 after a receiver or value, so a name after it is a unary
// message. `bar` is 1 inside `| temporaries |`, `param` 1 after a block
// parameter `:x`, `pragma` 1 inside `<primitive: 1>`, `array` the depth of
// `#( ... )` literal arrays, whose names are symbols. `def` is 1 after
// `>>`. `nl` is 1 when the next token starts a line.
hl_smalltalk :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SMALLTALK)
	nl, operand, bar, param, pragma: bool
	array: u32
	def, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Smalltalk_Locals)^
		nl = saved.nl
		operand = saved.operand
		bar = saved.bar
		param = saved.param
		pragma = saved.pragma
		array = saved.array
		def = saved.def
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.smalltalk
			nl = saved.nl
			operand = saved.operand
			bar = saved.bar
			param = saved.param
			pragma = saved.pragma
			array = saved.array
			def = saved.def
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Smalltalk_Locals)^ = {nl = nl, operand = operand, bar = bar, param = param, pragma = pragma,
				array = array, def = def, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			nl = true
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == '"' {
			lex_raw_string(h, '"', true, TOKEN_COMMENT)
			continue
		}
		first := nl
		nl = false
		hl := u32(param)
		param = false
		if c == '\'' {
			lex_raw_string(h, '\'', true, TOKEN_STRING)
			operand = true
			continue
		}
		if c == '$' && lhs + 1 < h.end {
			h.ptr = utf8_span_end(h, lhs + 2, h.end)
			emit(h, TOKEN_STRING, lhs, h.ptr)
			operand = true
			continue
		}
		if c == '#' {
			h.ptr = lhs + 1
			operand = true
			if c2 == '\'' {
				emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
				lex_raw_string(h, '\'', true, TOKEN_STRING_SPECIAL_SYMBOL)
				continue
			}
			if is_name_start(c2) {
				for {
					scan_ident_run(h, '_')
					if byte_in_range(h, h.ptr) != ':' {
						break
					}
					h.ptr += 1
					c = byte_in_range(h, h.ptr)
					if !is_name_start(c) {
						break
					}
				}
				emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
				continue
			}
			if in_set(c2, {'%', '&', '*', '+', ',', '-', '/', '<', '=', '>', '?', '@', '\\', '|', '~'}) {
				for {
					h.ptr += 1
					c = byte_in_range(h, h.ptr)
					if !in_set(c, {'%', '&', '*', '+', ',', '-', '/', '<', '=', '>', '?', '@', '\\', '|', '~'}) {
						break
					}
				}
				emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
				continue
			}
			operand = false
			if in_set(c2, {'(', '[', '{'}) {
				h.ptr = lhs + 2
				array += u32(c2 == '(')
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		// numbers: `16r1F`, `1.5e-3`, `1.5s2`, and a negative literal
		if is_digit(c) || ((u32(c == '-') & (u32(!operand) | array)) & u32(is_digit(c2))) != 0 {
			h.ptr = lhs + u32(c == '-')
			for {
				scan_ident_run(h, '_')
				c = byte_in_range(h, h.ptr)
				c2 = byte_at(h, h.ptr - 1) | ' '
				if is_digit(byte_in_range(h, h.ptr + 1)) && (c == '.' || c == '-' && in_set(c2, {'d', 'e', 'q'})) {
					h.ptr += 1
				} else {
					break
				}
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			operand = true
			continue
		}
		if is_name_start(c) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			kind: {
				// `_` alone is the old assignment
				if c == '_' && h.ptr == lhs + 1 {
					hl = TOKEN_OPERATOR
					operand = false
					break kind
				}
				// a keyword message part `at:`
				if byte_in_range(h, h.ptr) == ':' && byte_in_range(h, h.ptr + 1) != '=' {
					h.ptr += 1
					hl = TOKEN_STRING_SPECIAL_SYMBOL if array != 0 else (TOKEN_ATTRIBUTE if pragma else TOKEN_FUNCTION)
					if def {
						hl = TOKEN_FUNCTION_DEFINITION
					}
					operand = false
					break kind
				}
				c2 = u32(operand)
				operand = !bar
				hl = st_pseudo(h, lhs, h.ptr)
				if hl != 0 {
					break kind
				}
				if array != 0 {
					hl = TOKEN_STRING_SPECIAL_SYMBOL
					break kind
				}
				if bar {
					hl = TOKEN_VARIABLE
					break kind
				}
				hl = TOKEN_TYPE
				if is_upper(c) {
					break kind
				}
				hl = TOKEN_FUNCTION_DEFINITION if def else (TOKEN_FUNCTION if c2 != 0 else TOKEN_VARIABLE)
			}
			def = false
			emit(h, hl, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		kind2: {
			if c == ':' {
				operand = false
				if c2 == '=' {
					h.ptr = lhs + 2
					hl = TOKEN_OPERATOR
					break kind2
				}
				hl = TOKEN_PUNCTUATION_DELIMITER
				if is_name_start(c2) {
					scan_ident_run(h, '_')
					param = true
					hl = TOKEN_VARIABLE_PARAMETER
				}
				break kind2
			}
			// `|` closes block parameters or temporaries, opens temporaries
			// where no value precedes it or at a line start, and is a binary
			// operator otherwise
			if c == '|' {
				if operand && (hl | u32(bar)) == 0 {
					// only a bar at a line start declares temporaries; elsewhere it is the binary or
					if first {
						gap = h.ptr
						for {
							c = byte_in_range(h, gap)
							if !is_ident_continue(c) && !is_blank(c) {
								break
							}
							gap += 1
						}
						first = c == '|'
					}
					if !first {
						operand = false
						hl = TOKEN_OPERATOR
						break kind2
					}
				}
				bar = !bar && hl == 0
				operand = false
				hl = TOKEN_PUNCTUATION_DELIMITER
				break kind2
			}
			if c == '<' && (!operand || first) && is_name_start(c2) {
				pragma = true
				hl = TOKEN_PUNCTUATION_BRACKET
				break kind2
			}
			if c == '>' && pragma {
				pragma = false
				operand = false
				hl = TOKEN_PUNCTUATION_BRACKET
				break kind2
			}
			if in_set(c, {'%', '&', '*', '+', ',', '-', '/', '<', '=', '>', '?', '@', '\\', '|', '~'}) {
				for {
					c = byte_in_range(h, h.ptr)
					if !in_set(c, {'%', '&', '*', '+', ',', '-', '/', '<', '=', '>', '?', '@', '\\', '|', '~'}) {
						break
					}
					h.ptr += 1
				}
				operand = false
				hl = TOKEN_OPERATOR
				// `Foo >> bar` names a method
				def = h.ptr - lhs == 2 && match_at(h, lhs, ">>")
				break kind2
			}
			if c == '^' {
				operand = false
				hl = TOKEN_KEYWORD_CONTROL
				break kind2
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				hl = TOKEN_PUNCTUATION_BRACKET
				operand = in_set(c, {')', ']', '}'})
				if array != 0 {
					if c == '(' {
						array += 1
					}
					if c == ')' {
						array -= 1
					}
				}
				break kind2
			}
			hl = TOKEN_NONE
			if c == '.' || c == ';' {
				hl = TOKEN_PUNCTUATION_DELIMITER
				// a cascade `;` sends the next message to the same receiver
				operand = c == ';'
			}
			if c == '!' {
				hl = TOKEN_PUNCTUATION_SPECIAL
				operand = false
				bar = false
				pragma = false
			}
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.smalltalk,
			Smalltalk_Carry{nl = nl, operand = operand, bar = bar, param = param, pragma = pragma, array = array, def = def})
		h.stream_depth = false
	}
}
