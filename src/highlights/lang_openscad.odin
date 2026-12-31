// Ported from pierre/packages/highlights/src/langs/openscad.wat (Apache-2.0)
#+private
package highlights

// The high byte of a declaration marks that the next name is defined; of
// an import, that a `<path>` follows. Built-in modules and functions are
// calls, so the `name(` rule colors them with no table entry.
openscad_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "module function"},
	{TOKEN_KEYWORD_IMPORT + 512, "use include"},
	{TOKEN_KEYWORD_CONTROL, "if for let each echo else assert intersection_for"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "PI undef"},
}}

@(init, private = "file")
openscad_words_init :: proc "contextless" () {
	keyword_table_init(&openscad_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Openscad_Carry :: struct #packed {
	depth: u32,
	expr, define: bool,
}

// Saved when the main loop stops inside a long line.
Openscad_Locals :: struct #packed {
	depth: u32,
	expr, define, stream_root: bool,
}

// `depth` counts open `(` and `[`; `expr` is 1 after an `=` outside them,
// until `;`. Where both are 0 a statement can start, so `!`, `#`, `%`,
// and `*` there are modifiers rather than operators. `define` is 1 after
// `module` or `function`. All three carry across chunks.
hl_openscad :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_OPENSCAD)
	depth: u32
	expr, define, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Openscad_Locals)^
		depth = saved.depth
		expr = saved.expr
		define = saved.define
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.openscad
			depth = saved.depth
			expr = saved.expr
			define = saved.define
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Openscad_Locals)^ = {depth = depth, expr = expr, define = define, stream_root = stream_root}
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
		if c == '/' {
			if c2 == '/' {
				lex_line_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			if c2 == '*' {
				lex_block_comment(h, 2, TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 2) == '*' &&
					byte_in_range(h, lhs + 3) != '/' else TOKEN_COMMENT)
				continue
			}
		}
		if c == '"' {
			lex_string(h, '"', true, TOKEN_STRING)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		hl: u32
		// names, and `fn`, `fa`, `fs`, `t`, and other special variables
		if is_ident_start(c) {
			scan_ident_run(h, '$')
			rhs := h.ptr
			p := lex_skip_space_at(h, rhs)
			c2 = byte_in_range(h, p)
			hl = keyword_value(h, &openscad_words, lhs, rhs)
			classified: {
				if i32(hl) >= 0 {
					define = (hl >> 8) == 1
					// `include <path>` and `use <path>`
					if (hl >> 8) == 2 && c2 == '<' {
						emit(h, TOKEN_KEYWORD_IMPORT, lhs, rhs)
						emit_gap(h, rhs, p)
						h.ptr = scan_find_special(h, p, h.end, '>', false, true)
						if byte_in_range(h, h.ptr) == '>' {
							h.ptr += 1
						}
						emit(h, TOKEN_STRING, p, h.ptr)
						continue
					}
					hl &= 255
					break classified
				}
				if c == '$' {
					hl = TOKEN_VARIABLE_SPECIAL
					break classified
				}
				if define {
					hl = TOKEN_FUNCTION_DEFINITION
					define = false
					break classified
				}
				if c2 == '(' {
					hl = TOKEN_FUNCTION
					break classified
				}
				// a named argument or parameter default: `cube(size = 10)`
				if depth != 0 && c2 == '=' && byte_in_range(h, p + 1) != '=' {
					hl = TOKEN_VARIABLE_PARAMETER
					break classified
				}
				hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, rhs) else TOKEN_VARIABLE
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		define = false
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			if in_set(c, {'(', '['}) {
				depth += 1
			}
			if in_set(c, {')', ']'}) {
				depth = depth - 1 if depth != 0 else 0
			}
			// braces bound statements, so they also end an expression
			if c >= '{' {
				expr = false
			}
		}
		if in_set(c, {',', '.', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
			if c == ';' {
				expr = false
			}
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
			hl = TOKEN_OPERATOR
			// a two-byte comparison or logical operator
			if c2 == '=' || c == c2 && (c == '&' || c == '|') {
				h.ptr = lhs + 2
			} else if c == '=' && depth == 0 {
				expr = true
			}
		}
		// debug modifiers before a statement: `#` highlight, `%` background,
		// `!` root, `*` disable
		if (depth | u32(expr)) == 0 && in_set(c, {'!', '#', '%', '*'}) {
			h.ptr = lhs + 1
			hl = TOKEN_PUNCTUATION_SPECIAL
		}
		if hl == 0 {
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.openscad, Openscad_Carry{depth = depth, expr = expr, define = define})
		h.stream_depth = false
	}
}
