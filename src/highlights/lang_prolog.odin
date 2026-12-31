// Ported from pierre/packages/highlights/src/langs/prolog.wat (Apache-2.0)
#+private
package highlights

// A clause head is a definition even when it reuses one of these names.
prolog_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_OPERATOR, "is mod rem xor div"},
	{TOKEN_KEYWORD_CONTROL, "true fail false call catch throw halt"},
	{TOKEN_KEYWORD_IMPORT, "module use_module ensure_loaded include"},
	{TOKEN_KEYWORD, "dynamic discontiguous multifile initialization table"},
	{TOKEN_FUNCTION,
		"findall bagof setof forall assert asserta assertz retract atom number integer var nonvar " +
		"atomic compound is_list functor arg copy_term atom_codes atom_length atom_concat " +
		"number_codes format write writeln nl read length append member reverse nth0 nth1 maplist " +
		"between sort msort"},
}}

@(init, private = "file")
prolog_words_init :: proc "contextless" () {
	keyword_table_init(&prolog_words)
}

pl_is_symbol :: proc(c: u32) -> bool {
	return in_set(c, {'#', '$', '&', '*', '+', '-', '.', '/', ':', '<', '=', '>', '?', '@', '\\', '^', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Prolog_Carry :: struct #packed {
	head: bool,
}

// Saved when the main loop stops inside a long line.
Prolog_Locals :: struct #packed {
	head, stream_root: bool,
}

// A clause ends with `.` before layout, `%`, or the input end. `head`: 1 while
// the next token starts a clause.
hl_prolog :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PROLOG)
	head, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Prolog_Locals)^
		head = saved.head
		stream_root = saved.stream_root
	} else {
		head = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.prolog
			head = saved.head
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Prolog_Locals)^ = {head = head, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == '%' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		// comments keep the clause start
		at_head := head
		head = false
		if c == '"' || c == '`' {
			lex_string(h, c, false, TOKEN_STRING)
			continue
		}
		if c == '\'' {
			lex_string(h, '\'', false, TOKEN_STRING_SPECIAL_SYMBOL)
			continue
		}
		rhs: u32
		if c == '0' && c2 == '\'' {
			rhs = byte_in_range(h, lhs + 2)
			if rhs >= ' ' {
				if rhs == '\\' {
					h.ptr = lex_escape_end(h, lhs + 2)
				} else {
					h.ptr = utf8_span_end(h, lhs + 3, h.end)
					if rhs == '\'' && byte_in_range(h, h.ptr) == '\'' {
						h.ptr += 1
					}
				}
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				continue
			}
		}
		if is_digit(c) {
			lex_scan_number(h)
			if byte_in_range(h, h.ptr) == '\'' && h.ptr - lhs <= 2 && is_ident_continue(byte_in_range(h, h.ptr + 1)) {
				h.ptr += 1
				scan_ident_run(h, '_')
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if is_ident_start(c) && c != '$' {
			scan_ident_run(h, '_')
			rhs = h.ptr
			if is_upper(c) || c == '_' {
				emit(h, TOKEN_VARIABLE, lhs, rhs)
				continue
			}
			hl := TOKEN_FUNCTION_DEFINITION
			if !at_head {
				hl = keyword_value(h, &prolog_words, lhs, rhs)
				if i32(hl) < 0 {
					// a functor needs its `(` right after the name
					c = byte_in_range(h, rhs)
					hl = TOKEN_FUNCTION if c == '(' ||
						c == '/' && is_digit(byte_in_range(h, rhs + 1)) else TOKEN_STRING_SPECIAL_SYMBOL
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		if c == '!' {
			emit(h, TOKEN_KEYWORD_CONTROL, lhs, h.ptr)
			continue
		}
		if c == '.' && (c2 <= ' ' || c2 == '%') {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			head = true
			continue
		}
		if pl_is_symbol(c) {
			for pl_is_symbol(byte_in_range(h, h.ptr)) {
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == ',' || c == '|' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if c == ';' {
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.prolog, Prolog_Carry{head = head})
		h.stream_depth = false
	}
}
