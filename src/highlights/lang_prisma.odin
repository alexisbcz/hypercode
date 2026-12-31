// Ported from pierre/packages/highlights/src/langs/prisma.wat (Apache-2.0)
#+private
package highlights

// Bits 8 and up: the block a declaration opens, 1 fields, 2 enum values, 3
// settings.
prisma_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "model type view"},
	{TOKEN_KEYWORD_DECLARATION + 512, "enum"},
	{TOKEN_KEYWORD_DECLARATION + 768, "datasource generator"},
	{TOKEN_TYPE_BUILTIN, "String Int BigInt Float Decimal Boolean DateTime Json Bytes Unsupported"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
prisma_words_init :: proc "contextless" () {
	keyword_table_init(&prisma_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Prisma_Carry :: struct #packed {
	pending, block, col, paren: u32,
}

// Saved when the main loop stops inside a long line.
Prisma_Locals :: struct #packed {
	pending, block, col, paren: u32,
	stream_root: bool,
}

// `pending`: the block kind a declaration opens at `{`; `block`: the open one.
// `col` counts names on a line: name, type, then attributes. `paren`: open
// attribute parens.
hl_prisma :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PRISMA)
	lhs, hl, pending, block, col, paren: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Prisma_Locals)^
		pending = saved.pending
		block = saved.block
		col = saved.col
		paren = saved.paren
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.prisma
			pending = saved.pending
			block = saved.block
			col = saved.col
			paren = saved.paren
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Prisma_Locals)^ = {pending = pending, block = block, col = col, paren = paren,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// a branch to `emit` emits [`lhs`,`h.ptr`) as `hl`
		emit_block: {
			gap := h.ptr
			scan_whitespace(h)
			if lex_gap_has_break(h, gap, h.ptr) {
				col = 0
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, lhs)
			c2 := byte_in_range(h, lhs + 1)
			if c == '/' {
				if c2 == '/' {
					lex_line_comment(h, 2, TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 2) == '/' else TOKEN_COMMENT)
					continue
				}
				if c2 == '*' {
					lex_block_comment(h, 2, TOKEN_COMMENT)
					continue
				}
			}
			if c == '"' {
				lex_string(h, '"', false, TOKEN_STRING)
				continue
			}
			if c == '@' {
				h.ptr = lhs + u32(c2 == '@') + 1
				scan_ident_run(h, '.')
				hl = TOKEN_ATTRIBUTE
				break emit_block
			}
			if is_ident_start(c) {
				lex_scan_ident(h)
				rhs := h.ptr
				pc := byte_in_range(h, lex_skip_space_at(h, rhs))
				g := keyword_value(h, &prisma_words, lhs, rhs)
				hl = TOKEN_VARIABLE
				if paren != 0 {
					if is_upper(c) {
						hl = TOKEN_CONSTANT
					} else {
						hl = TOKEN_PROPERTY
					}
					if pc == ':' {
						hl = TOKEN_VARIABLE_PARAMETER
					}
				} else {
					if block == 0 {
						if i32(g) >= 256 {
							pending = g >> 8
							hl = TOKEN_KEYWORD_DECLARATION
						} else if pending != 0 {
							hl = TOKEN_TYPE
						}
					} else if block == 3 {
						if pc == '=' {
							hl = TOKEN_PROPERTY
						}
					} else if col == 0 {
						hl = TOKEN_PROPERTY if block == 1 else TOKEN_CONSTANT
					} else if col == 1 {
						hl = TOKEN_TYPE_BUILTIN if g == TOKEN_TYPE_BUILTIN else TOKEN_TYPE
					}
					col += 1
				}
				if g == TOKEN_BOOLEAN {
					hl = g
				}
				// `Unsupported("circle")` stays a type
				if pc == '(' && hl != TOKEN_TYPE_BUILTIN {
					hl = TOKEN_FUNCTION
				}
				emit(h, hl, lhs, rhs)
				continue
			}
			if is_digit(c) || c == '-' && is_digit(c2) {
				h.ptr = lhs + u32(c == '-')
				lex_scan_number(h)
				hl = TOKEN_NUMBER
				break emit_block
			}
			h.ptr = lhs + 1
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				if c == '(' {
					paren += 1
				}
				if c == ')' && paren != 0 {
					paren -= 1
				}
				if c == '{' {
					block = pending
					pending = 0
				}
				if c == '}' {
					block = 0
					paren = 0
				}
				hl = TOKEN_PUNCTUATION_BRACKET
				break emit_block
			}
			if in_set(c, {',', '.', ':', ';'}) {
				hl = TOKEN_PUNCTUATION_DELIMITER
				break emit_block
			}
			if c == '=' || c == '?' {
				hl = TOKEN_OPERATOR
				break emit_block
			}
			h.ptr = utf8_span_end(h, h.ptr, h.end)
			hl = TOKEN_NONE
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.prisma,
			Prisma_Carry{pending = pending, block = block, col = col, paren = paren})
		h.stream_depth = false
	}
}
