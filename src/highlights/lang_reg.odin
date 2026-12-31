// Ported from pierre/packages/highlights/src/langs/reg.wat (Apache-2.0)
#+private
package highlights

// Saved when a chunk ends and loaded when the next one starts.
Reg_Carry :: struct #packed {
	col: bool,
}

// Saved when the main loop stops inside a long line.
Reg_Locals :: struct #packed {
	col, stream_root: bool,
}

// Windows Registry Editor files: a version header, `[HKEY_…]` keys (`[-…]`
// deletes one), `"name"` or `@` values, and string, `dword:`, `qword:`, or
// `hex(N):` data. Data bytes are hex digits; a `\` continues a byte list
// on the next line. `col` is 0 at a line start, 1 after the first token.
hl_reg :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_REG)
	hl: u32
	col, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Reg_Locals)^
		col = saved.col
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.reg
			col = saved.col
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Reg_Locals)^ = {col = col, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			col = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		if c == ';' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '"' {
			lex_string(h, '"', false, TOKEN_STRING if col else TOKEN_PROPERTY)
			col = true
			continue
		}
		h.ptr = lhs + 1
		emit_block: {
			w: u64
			if !col {
				col = true
				hl = TOKEN_VARIABLE_SPECIAL
				if c == '@' {
					break emit_block
				}
				if c == '[' {
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					if byte_in_range(h, h.ptr) == '-' {
						h.ptr += 1
						emit(h, TOKEN_OPERATOR, h.ptr - 1, h.ptr)
					}
					lhs = h.ptr
					h.ptr = scan_find_special(h, h.ptr, h.end, ']', false, true)
					emit(h, TOKEN_TYPE, lhs, h.ptr)
					lhs = h.ptr
					hl = TOKEN_PUNCTUATION_BRACKET
					if byte_in_range(h, lhs) != ']' {
						continue
					}
					h.ptr = lhs + 1
					break emit_block
				}
				// `Windows Registry Editor Version 5.00` or `REGEDIT4`
				w = load64(h, lhs)
				if lhs + 8 <= h.end && (w == pack64("Windows ") || w == pack64("REGEDIT4")) {
					scan_to_line_end(h)
					hl = TOKEN_KEYWORD
					break emit_block
				}
			}
			hl = TOKEN_OPERATOR
			if c == '=' || c == '-' {
				break emit_block
			}
			hl = TOKEN_PUNCTUATION_SPECIAL
			if c == '\\' {
				break emit_block
			}
			hl = TOKEN_PUNCTUATION_DELIMITER
			if in_set(c, {',', ':', ';'}) {
				break emit_block
			}
			hl = TOKEN_PUNCTUATION_BRACKET
			if in_set(c, {'(', ')'}) {
				break emit_block
			}
			hl = TOKEN_NONE
			h.ptr = lhs
			scan_ident_run(h, '_')
			n := h.ptr - lhs
			if n == 0 {
				h.ptr = lhs + 1
				break emit_block
			}
			// `dword:`, `qword:`, `hex:`, and `hex(N):` in any case
			w = (load64(h, lhs) | 0x2020202020) & ((u64(1) << (u64(n << 3) & 63)) - 1)
			c = byte_in_range(h, h.ptr)
			hl = TOKEN_TYPE_BUILTIN
			if n <= 5 && (c == ':' || c == '(') && (w == pack64("dword") || w == pack64("qword") ||
				w == pack64("hex")) {
				break emit_block
			}
			// a run of hex digits is data
			hl = TOKEN_NUMBER
			p := lhs
			for {
				if p >= h.ptr {
					break emit_block
				}
				if !is_hex(byte_at(h, p)) {
					break
				}
				p += 1
			}
			hl = TOKEN_NONE
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.reg, Reg_Carry{col = col})
		h.stream_depth = false
	}
}
