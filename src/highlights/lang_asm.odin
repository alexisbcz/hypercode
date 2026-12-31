// Ported from pierre/packages/highlights/src/langs/asm.wat (Apache-2.0)
#+private
package highlights

asm_directives := Keyword_Table{groups = {
	{0, "if line elif else error ifdef endif undef define ifndef pragma include warning"},
}}

@(init, private = "file")
asm_directives_init :: proc "contextless" () {
	keyword_table_init(&asm_directives)
}

// whether [`lhs`,`rhs`) names a machine register: `r`/`x`/`w` followed by a
// digit, a RISC-V ABI name - `a0`..`a7`, `t0`..`t6`, `s0`..`s11`, `ra`,
// `gp`, `tp`, `zero` - `xmm`/`ymm`/`zmm` plus a digit, one of the fixed
// two-byte names, an x86 8- or 16-bit or segment name - `al`..`dx`, `si`,
// `di`, `bp`, `cs`..`ss`, `sil`, `dil`, `spl`, `bpl` - or an `e`/`r`
// prefixed x86 name - `eax`..`edx`, `esi`, `edi`, `ebp`, `esp`, `eip` and
// their 64-bit `r` forms. The wide loads below may read up to three bytes
// past `rhs`; that always lands inside the input buffer's trailing slack,
// and the length checks plus the masks discard whatever those bytes hold.
asm_is_register :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	n := rhs - lhs
	c := byte_at(h, lhs) | ' '
	if n > 1 && in_set(c, {'r', 'w', 'x'}) && is_digit(byte_at(h, lhs + 1)) {
		return true
	}
	// RISC-V argument, temporary and saved registers: one letter and one or
	// two digits
	if n - 2 <= 1 && in_set(c, {'a', 's', 't'}) {
		if is_digit(byte_at(h, lhs + 1)) {
			if n == 2 || is_digit(byte_at(h, lhs + 2)) {
				return true
			}
		}
	}
	w := load32(h, lhs) | 0x20202020
	// vector registers: `xmm0`..`zmm31`
	if n - 4 <= 1 && (w & 0x00ffff00) == 0x006d6d00 && c - 'x' <= 2 && is_digit(byte_at(h, lhs + 3)) {
		return true
	}
	// every remaining name but RISC-V's `zero` is two or three bytes, so one
	// compare skips the whole ladder for ordinary mnemonics and symbols
	if n > 3 {
		return n == 4 && w == pack32("zero")
	}
	if n == 3 {
		// without the `e`/`r` prefix, only the x86-64 low bytes of the index
		// and pointer registers remain
		if c != 'e' && c != 'r' {
			w &= 0xffffff
			return w == pack32("sil") || w == pack32("dil") || w == pack32("spl") || w == pack32("bpl")
		}
		// the two bytes after the `e`/`r` prefix
		w = (w >> 8) & 0xffff
		if w == pack32("ip") {
			return true
		}
	} else {
		if n != 2 {
			return false
		}
		w &= 0xffff
		// x86 `al`/`ah`/`ax` through `dl`/`dh`/`dx`
		n = w >> 8
		if c - 'a' <= 3 && in_set(n, {'h', 'l', 'x'}) {
			return true
		}
		// x86 segment registers `cs`, `ds`, `es`, `fs`, `gs`, `ss`
		if n == 's' && (c - 'c' <= 4 || c == 's') {
			return true
		}
		if w == pack32("fp") || w == pack32("lr") || w == pack32("pc") || w == pack32("ra") || w == pack32("gp") ||
			w == pack32("tp") {
			return true
		}
	}
	// names of both lengths: `ax`..`dx`, `si`, `di`, `bp`, `sp`, and their
	// `e`/`r` forms
	return (w & 0xff) - 'a' <= 3 && (w >> 8) == 'x' || w == pack32("si") || w == pack32("di") || w == pack32("bp") ||
		w == pack32("sp")
}

// Saved when a chunk ends and loaded when the next one starts.
Asm_Carry :: struct #packed {
	expect_mnemonic: bool,
}

// Saved when the main loop stops inside a long line.
Asm_Locals :: struct #packed {
	expect_mnemonic, stream_root: bool,
}

hl_asm :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ASM)
	expect_mnemonic, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Asm_Locals)^
		expect_mnemonic = saved.expect_mnemonic
		stream_root = saved.stream_root
	} else {
		expect_mnemonic = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.asm_
			expect_mnemonic = saved.expect_mnemonic
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Asm_Locals)^ = {expect_mnemonic = expect_mnemonic, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs := h.ptr
		scan_whitespace(h)
		// a line break in the gap puts the next word in mnemonic position
		if scan_find_special(h, lhs, h.ptr, '\n', false, true) < h.ptr {
			expect_mnemonic = true
		}
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, h.ptr)
		next := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		next2 := byte_at(h, h.ptr + 2) if h.ptr + 2 < h.end else 0
		prefixed_number := (c == '#' || c == '$') && (is_digit(next) || (next == '+' || next == '-') && is_digit(next2))
		// GNU as accepts C block comments alongside `;`, `//` and `#`
		if c == '/' && next == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		hl: u32
		if c == ';' || c == '/' && next == '/' || c == '#' && !prefixed_number && next != ':' {
			hl = TOKEN_COMMENT
			if c == '#' && expect_mnemonic {
				h.ptr = lhs + 1
				lex_scan_ident(h)
				if keyword_group(h, &asm_directives, lhs + 1, h.ptr) != 0 {
					hl = TOKEN_PREPROC
				}
				h.ptr = lhs
			}
			lex_line_comment(h, 2 if c == '/' else 1, hl)
			continue
		}
		if c == '"' || c == '\'' {
			lex_string(h, c, false, TOKEN_STRING)
			expect_mnemonic = false
			continue
		}
		if is_digit(c) || prefixed_number {
			h.ptr += 1
			if prefixed_number && (byte_at(h, h.ptr) == '+' || byte_at(h, h.ptr) == '-') {
				h.ptr += 1
			}
			lex_scan_number(h)
			// a digit run opening a statement with a `:` glued on is a GNU as
			// local label, `1:  jmp 1b`, and like any label leaves the
			// mnemonic position open
			if expect_mnemonic && !prefixed_number && h.ptr < h.end && byte_at(h, h.ptr) == ':' {
				emit(h, TOKEN_LABEL, lhs, h.ptr)
				continue
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			expect_mnemonic = false
			continue
		}
		if c == '%' || c == '$' {
			h.ptr += 1
			lex_scan_ident(h)
			emit(h, TOKEN_PREPROC if c == '%' && expect_mnemonic else TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
			expect_mnemonic = false
			continue
		}
		p: u32
		if c == '.' {
			h.ptr += 1
			lex_scan_ident(h)
			p = lex_skip_space_at(h, h.ptr)
			hl = TOKEN_LABEL if p < h.end && byte_at(h, p) == ':' else TOKEN_PREPROC
			if next == 'L' && !expect_mnemonic && hl == TOKEN_PREPROC {
				hl = TOKEN_VARIABLE
			}
			emit(h, hl, lhs, h.ptr)
			if hl == TOKEN_LABEL {
				expect_mnemonic = true
			} else {
				expect_mnemonic = false
			}
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			hl = TOKEN_VARIABLE
			// only a statement start holds a label, so `es:[bx]` stays a register
			if expect_mnemonic {
				for h.ptr + 1 < h.end {
					if byte_at(h, h.ptr) != '.' {
						break
					}
					if !is_ident_continue(byte_at(h, h.ptr + 1)) {
						break
					}
					h.ptr += 1
					lex_scan_ident(h)
				}
				p = lex_skip_space_at(h, h.ptr)
				hl = TOKEN_LABEL if p < h.end && byte_at(h, p) == ':' else TOKEN_KEYWORD
			} else if asm_is_register(h, lhs, h.ptr) {
				hl = TOKEN_VARIABLE_SPECIAL
			}
			emit(h, hl, lhs, h.ptr)
			expect_mnemonic = hl == TOKEN_LABEL
			continue
		}
		// ARM `@ comment` needs a blank on both sides: x86 `foo@plt` is an operand
		if c == '@' {
			if (next == 0 || is_space(next)) && (expect_mnemonic || lhs > h.src_base && is_space(byte_at(h, lhs - 1))) {
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
		}
		// any other byte: a bracket, a delimiter, or an operator
		hl = TOKEN_OPERATOR
		if in_set(c, {'(', ')', '[', ']'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if c == ',' || c == ':' {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		h.ptr += 1
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.asm_, Asm_Carry{expect_mnemonic = expect_mnemonic})
		h.stream_depth = false
	}
}
