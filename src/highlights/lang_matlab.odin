// Ported from pierre/packages/highlights/src/langs/matlab.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `hl_matlab`. The high byte of a
// declaration value names what follows: 1 a function head, 2 a class name.
matlab_words := Keyword_Table{groups = {
	// 1: control flow and block ends
	{TOKEN_KEYWORD_CONTROL,
		"if elseif else end for parfor while switch case otherwise break continue return try catch " +
		"spmd endif endfor endwhile endswitch"},
	// 2
	{TOKEN_KEYWORD_DECLARATION + 256, "function"},
	// 3
	{TOKEN_KEYWORD_DECLARATION + 512, "classdef"},
	// 4: class sections and storage
	{TOKEN_KEYWORD_DECLARATION, "properties methods events enumeration arguments global persistent"},
	// 5
	{TOKEN_KEYWORD_IMPORT, "import"},
	// 6
	{TOKEN_BOOLEAN, "true false"},
	// 7
	{TOKEN_CONSTANT_BUILTIN, "pi Inf inf NaN nan eps NaT"},
}}

@(init, private = "file")
matlab_words_init :: proc "contextless" () {
	keyword_table_init(&matlab_words)
}

// Token in the low byte and the head capture in the high byte, or -1 for
// an ordinary name. `endfunction` shares its hash with `enumeration`, so it is matched here.
mat_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	v := keyword_value(h, &matlab_words, lhs, rhs)
	if i32(v) < 0 && rhs - lhs == 11 {
		if match_at(h, lhs, "endfunction") {
			v = TOKEN_KEYWORD_CONTROL
		}
	}
	return v
}

// Whether only blanks separate `p` from the end of its line.
mat_rest_blank :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	p = lex_skip_space_at(h, p)
	c := byte_in_range(h, p)
	return p >= h.end || is_newline(c)
}

// A `%{` block comment at `h.ptr` (`q` is `%`, or `#` for Octave). An unterminated
// body runs to `h.end` and checkpoints the closer for the next chunk.
mat_block_comment :: proc(h: ^Lexer, q: u32) {
	lhs := h.ptr
	scan_to_line_end(h)
	for h.ptr < h.end {
		// step over the break, then test the next line
		h.ptr += 1
		line := lex_skip_space_at(h, h.ptr)
		if byte_in_range(h, line) == q && byte_in_range(h, line + 1) == '}' && mat_rest_blank(h, line + 2) {
			h.ptr = line + 2
			emit(h, TOKEN_COMMENT, lhs, h.ptr)
			return
		}
		scan_to_line_end(h)
	}
	emit(h, TOKEN_COMMENT, lhs, h.ptr)
	store16(h, DELIMITER, q | 0x7d00)
	stream_set_line(h, DELIMITER, 2, 2, TOKEN_COMMENT)
}

mat_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '&', '*', '+', '-', '/', ':', '<', '=', '>', '\\', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Matlab_Carry :: struct #packed {
	fn_head, paren, fn_depth: u32,
	fn_out, after_value, member, class_line: bool,
}

// Saved when the main loop stops inside a long line.
Matlab_Locals :: struct #packed {
	fn_head, paren, fn_depth: u32,
	fn_out, after_value, line_head, member, class_line, stream_root: bool,
}

// `fn_head` is 1 after `function`, where the names are outputs until one
// is followed by `(` or ends the head, and 2 after that name, waiting
// for its `(`; `fn_out` is 1 inside the `[a, b]` output list. `paren` counts
// open parentheses and `fn_depth` is the depth of a parameter list, where
// bare names are parameters. `after_value` is 1 after a value, where a `'`
// glued to it is the transpose operator rather than a char array.
// `line_head` is 1 before the first token of a line, where `%{` alone
// opens a block comment. `member` is 1 after `.`. All are checkpointed.
hl_matlab :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_MATLAB)
	fn_head: u32
	fn_out: bool
	paren, fn_depth: u32
	after_value, line_head, member, class_line, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Matlab_Locals)^
		fn_head = saved.fn_head
		fn_out = saved.fn_out
		paren = saved.paren
		fn_depth = saved.fn_depth
		after_value = saved.after_value
		line_head = saved.line_head
		member = saved.member
		class_line = saved.class_line
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.matlab
			fn_head = saved.fn_head
			fn_out = saved.fn_out
			paren = saved.paren
			fn_depth = saved.fn_depth
			after_value = saved.after_value
			member = saved.member
			class_line = saved.class_line
		}
		line_head = true
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Matlab_Locals)^ = {fn_head = fn_head, fn_out = fn_out, paren = paren, fn_depth = fn_depth,
				after_value = after_value, line_head = line_head, member = member, class_line = class_line,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		// a line break ends a statement and a function head
		if scan_find_special(h, gap, h.ptr, '\n', false, true) < h.ptr {
			line_head = true
			after_value = false
			fn_head = 0
			fn_out = false
			class_line = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := byte_in_range(h, h.ptr + 1)
		at_head := line_head
		line_head = false
		// `%{` alone on a line opens a block comment; any other `%` comments
		// out the rest of the line
		if c == '%' {
			if at_head && c2 == '{' && mat_rest_blank(h, h.ptr + 2) {
				mat_block_comment(h, '%')
			} else {
				lex_line_comment(h, 1, TOKEN_COMMENT)
			}
			continue
		}
		// `...` continues the statement; the rest of the line is a comment
		if c == '.' && c2 == '.' && byte_in_range(h, h.ptr + 2) == '.' {
			lex_line_comment(h, 3, TOKEN_COMMENT)
			continue
		}
		// `"` opens a string; `'` glued to a value transposes it, and
		// elsewhere opens a char array
		if c == '"' || c == '\'' {
			if c == '\'' && after_value && gap == lhs {
				h.ptr += 1
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			} else {
				abap_quoted(h, c)
			}
			after_value = true
			member = false
			continue
		}
		// `@(x) ...` anonymous functions and `@name` handles
		if c == '@' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			if c2 == '(' {
				fn_head = 2
			}
			if is_ident_start(c2) {
				lhs = h.ptr
				scan_ident_run(h, '.')
				emit(h, TOKEN_FUNCTION, lhs, h.ptr)
			}
			after_value = false
			member = false
			continue
		}
		// an identifier start other than `$`
		if c >= 0x80 || is_letter(c) || c == '_' {
			scan_ident_run(h, '_')
			rhs := h.ptr
			p := lex_skip_space_at(h, rhs)
			pc := byte_in_range(h, p)
			kind := NONE if member else mat_word_hl(h, lhs, rhs)
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				if (kind >> 8) == 1 {
					fn_head = 1
				}
				// `classdef Name < Base`: the names on the line are types
				if (kind >> 8) == 2 {
					class_line = true
				}
				// `end` inside an index is a value
				after_value = hl == TOKEN_BOOLEAN || hl == TOKEN_CONSTANT_BUILTIN ||
					rhs - lhs == 3 && match_at(h, lhs, "end")
			} else {
				after_value = true
				if member {
					hl = TOKEN_FUNCTION_METHOD if pc == '(' else TOKEN_PROPERTY
				} else if fn_head == 1 {
					// `function [a, b] = name(x)`: outputs, then the name
					if fn_out || pc == '=' {
						hl = TOKEN_VARIABLE
					} else {
						hl = TOKEN_FUNCTION_DEFINITION
						fn_head = 2
					}
				} else if fn_depth != 0 && paren == fn_depth {
					hl = TOKEN_VARIABLE_PARAMETER
				} else if lex_is_const_case(h, lhs, rhs) {
					hl = TOKEN_CONSTANT
				} else {
					hl = TOKEN_FUNCTION if pc == '(' else TOKEN_VARIABLE
				}
				if class_line {
					hl = TOKEN_TYPE
				}
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			after_value = true
			member = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			if c == '(' {
				paren += 1
				if fn_head == 2 {
					fn_depth = paren
					fn_head = 0
				}
			}
			if c == ')' {
				if paren == fn_depth {
					fn_depth = 0
				}
				if paren != 0 {
					paren -= 1
				}
			}
			if c == '[' {
				fn_out = fn_head == 1
			}
			if c == ']' {
				fn_out = false
			}
			after_value = in_set(c, {')', ']', '}'})
			member = false
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			after_value = false
			member = false
			continue
		}
		// `.name` selects a field; `.*`, `./`, `.^`, and `.'` are operators
		if c == '.' {
			if mat_is_op(c2) || c2 == '\'' {
				h.ptr += 2
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				after_value = c2 == '\''
			} else {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = true
				after_value = false
			}
			continue
		}
		if mat_is_op(c) {
			if at_head && c == '!' {
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				lhs = h.ptr
				scan_to_line_end(h)
				emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
				continue
			}
			for mat_is_op(byte_in_range(h, h.ptr)) {
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			after_value = false
			member = false
			continue
		}
		if c == '#' {
			if at_head && c2 == '{' && mat_rest_blank(h, h.ptr + 2) {
				mat_block_comment(h, '#')
			} else {
				lex_line_comment(h, 1, TOKEN_COMMENT)
			}
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.matlab,
			Matlab_Carry{fn_head = fn_head, fn_out = fn_out, paren = paren, fn_depth = fn_depth, after_value = after_value, member = member, class_line = class_line})
		h.stream_depth = false
	}
}
