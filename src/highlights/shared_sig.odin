// Ported from pierre/packages/wat-tools/wat/sig.wat (Apache-2.0)
#+private
package highlights

// clear every parameter-list machine register
sig_reset :: proc(h: ^Lexer) {
	h.sig_parens = 0
	h.sig_mask = 0
	h.sig_obscure = 0
	h.sig_pattern = false
	h.sig_angle = 0
	h.sig_fn_pend = false
	h.sig_fn_angle = 0
}

// the innermost open paren is a marked parameter list
sig_active :: proc(h: ^Lexer) -> bool {
	if h.sig_parens >= 32 {
		return false
	}
	return ((h.sig_mask >> (h.sig_parens & 31)) & 1) != 0
}

// mark the innermost paren as a parameter list with fresh nesting state
sig_mark :: proc(h: ^Lexer) {
	if h.sig_parens < 32 {
		h.sig_mask |= (u32(1) << (h.sig_parens & 31))
	}
	h.sig_obscure = 0
	h.sig_pattern = false
	h.sig_angle = 0
}

// unmark the innermost paren: its close paren arrived, or a top-level `;`
// proved the parameter-list guess wrong - real lists never contain one
sig_unmark :: proc(h: ^Lexer) {
	if h.sig_parens < 32 {
		h.sig_mask &= ~(u32(1) << (h.sig_parens & 31))
	}
	h.sig_obscure = 0
	h.sig_pattern = false
	h.sig_angle = 0
}

// clamped decrement for the type-argument angle depth inside a list;
// `>>` and `>>>` close several generic levels at once
sig_angle_drop :: proc(h: ^Lexer, n: u32) {
	if h.sig_angle < n {
		h.sig_angle = 0
	} else {
		h.sig_angle -= n
	}
}

// clamped decrement for the type-parameter angle depth of a pending head
sig_fn_angle_drop :: proc(h: ^Lexer, n: u32) {
	if h.sig_fn_angle < n {
		h.sig_fn_angle = 0
	} else {
		h.sig_fn_angle -= n
	}
}

// adjust the pending-head angle depth by the `<` and `>` bytes of one
// operator token - rust and swift lex `>>` and friends as one token - and
// cancel the pending head when another operator appears outside angles
sig_angle_ops :: proc(h: ^Lexer, p, e: u32) {
	p := p
	for p < e {
		c := byte_at(h, p)
		if c == '<' {
			h.sig_fn_angle += 1
		} else if c == '>' {
			sig_fn_angle_drop(h, 1)
		} else if h.sig_fn_angle == 0 {
			h.sig_fn_pend = false
		}
		p += 1
	}
}
