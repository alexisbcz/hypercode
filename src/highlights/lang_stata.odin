// Ported from pierre/packages/highlights/src/langs/stata.wat (Apache-2.0)
#+private
package highlights

// Bits above the token: 256 a word that keeps its meaning after the
// command name (`if`, `in`, `using`), 512 a prefix whose next word is a
// command (`quietly`), 1024 a prefix whose `:` starts a command (`by`),
// 2048 the next name defines a program. Words that share hash features
// with another word are matched in `stata_word_hl`.
stata_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL + 256, "if"},
	{TOKEN_KEYWORD_CONTROL + 512, "else"},
	{TOKEN_KEYWORD_CONTROL, "foreach forvalues forval while exit"},
	{TOKEN_KEYWORD_DECLARATION + 2048, "program"},
	{TOKEN_KEYWORD_DECLARATION + 2304, "define"},
	{TOKEN_KEYWORD_DECLARATION + 256, "local global"},
	{TOKEN_KEYWORD_DECLARATION, "end tempvar tempname scalar matrix mat args syntax version"},
	{TOKEN_KEYWORD + 512, "quietly qui noisily noi capture cap"},
	{TOKEN_KEYWORD + 1024, "by bysort bys xi svy bootstrap statsby"},
	{TOKEN_KEYWORD + 256, "in using of varlist numlist newlist"},
	{TOKEN_KEYWORD,
		"use save merge append keep drop sort gsort generate gen egen replace rename label list " +
		"display di describe des summarize sum su tabulate tab tabstat table count collapse encode " +
		"destring tostring format set clear import export insheet outsheet log regress reg logit " +
		"probit ologit mlogit poisson xtreg ivregress areg predict test estimates est eststo " +
		"esttab margins twoway graph histogram scatter line help return ereturn preserve assert " +
		"confirm include do run sysuse webuse xtset tsset levelsof duplicates order compress " +
		"expand correlate corr ttest anova pwcorr putexcel file cd"},
}}

@(init, private = "file")
stata_words_init :: proc "contextless" () {
	keyword_table_init(&stata_words)
}

// The table value of the word [lhs,rhs), or -1.
stata_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	v := keyword_value(h, &stata_words, lhs, rhs)
	n := rhs - lhs
	if i32(v) >= 0 || n < 6 {
		return v
	}
	w := load64(h, lhs)
	if n == 6 {
		w &= 0xffffffffffff
		if w == pack64("recode") || w == pack64("decode") {
			return TOKEN_KEYWORD
		}
	}
	if n == 7 {
		w &= 0xffffffffffffff
		if w == pack64("reshape") || w == pack64("restore") || w == pack64("reghdfe") {
			return TOKEN_KEYWORD
		}
	}
	if n == 8 {
		if w == pack64("continue") {
			return TOKEN_KEYWORD_CONTROL
		}
		if w == pack64("tempfile") {
			return TOKEN_KEYWORD_DECLARATION
		}
	}
	return NONE
}

// Whether the gap [p, stop), which holds a line break, holds a second one,
// so a blank line ends a command that `///` continued.
stata_two_breaks :: proc(h: ^Lexer, p, stop: u32) -> bool {
	p := p
	c: u32
	for {
		c = byte_at(h, p)
		p += 1
		if in_set(c, {'\n', '\r'}) {
			break
		}
	}
	if c == '\r' && byte_in_range(h, p) == '\n' {
		p += 1
	}
	return lex_gap_has_break(h, p, stop)
}

// Whether [lhs,rhs) is a factor-variable or time-series operator before
// its `.`: `i`, `c`, `o`, `ib3`, `ibn`, `L2`, `D`, `F`, `S`.
stata_is_factor_op :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	lhs := lhs
	if rhs - lhs > 3 {
		return false
	}
	c := byte_at(h, lhs) | ' '
	if !in_set(c, {'b', 'c', 'd', 'f', 'i', 'l', 'o', 's'}) {
		return false
	}
	for {
		lhs += 1
		if lhs >= rhs {
			break
		}
		c = byte_at(h, lhs)
		if is_digit(c) || c == 'b' || c == 'n' {
			continue
		}
		return false
	}
	return true
}

// A local macro reference `name' (nested, as in `x`i'') or a global macro
// `name` or ${name} at `h.ptr`, bounded by `h.end`. Returns 0, consuming nothing,
// for a `$` that starts no macro.
stata_macro :: proc(h: ^Lexer) -> bool {
	depth: u32
	lhs := h.ptr
	c := byte_in_range(h, lhs + 1)
	if byte_at(h, lhs) == '`' {
		p := lhs
		for {
			depth += (1 if byte_at(h, p) == '`' else NONE)
			p += 1
			if depth == 0 {
				break
			}
			p = lex_find_either(h, p, '`', '\'')
			if p >= h.end {
				break
			}
		}
		h.ptr = p
	} else if c == '{' {
		h.ptr = lex_find_byte(h, lhs, '}')
		if h.ptr < h.end {
			h.ptr += 1
		}
	} else {
		if c < 0x80 && !is_letter(c) && c != '_' {
			return false
		}
		h.ptr = lhs + 1
		scan_ident_run(h, '_')
	}
	emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
	return true
}

// A `"..."` string, or with `compound` a ` `"..."' ` string that nests and
// may hold quotes, from `h.ptr` to its close or `h.end`. Macros inside expand,
// so they are emitted as variables; a backslash keeps a `$` or a backquote
// literal.
stata_string :: proc(h: ^Lexer, compound: bool) {
	seg := h.ptr
	body := h.ptr + u32(compound) + 1
	h.ptr = body
	depth: u32 = 1
	for {
		p := scan_find3(h, h.ptr, '"', '`', '$')
		h.ptr = p
		if p >= h.end {
			break
		}
		c := byte_at(h, p)
		h.ptr = p + 1
		if c == '"' {
			if !compound {
				break
			}
			if byte_in_range(h, h.ptr) == '\'' {
				h.ptr = p + 2
				depth -= 1
				if depth == 0 {
					break
				}
			}
			continue
		}
		if compound && c == '`' && byte_in_range(h, h.ptr) == '"' {
			h.ptr = p + 2
			depth += 1
			continue
		}
		if p > body && byte_at(h, p - 1) == '\\' {
			emit(h, TOKEN_STRING, seg, p - 1)
			emit(h, TOKEN_STRING_ESCAPE, p - 1, h.ptr)
			seg = h.ptr
			continue
		}
		emit(h, TOKEN_STRING, seg, p)
		seg = p
		h.ptr = p
		if stata_macro(h) {
			seg = h.ptr
		} else {
			h.ptr = p + 1
		}
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
}

// Saved when a chunk ends and loaded when the next one starts.
Stata_Carry :: struct #packed {
	cmd, colon, opt, expect, cont: bool,
	paren, semi: u32,
}

// Saved when the main loop stops inside a long line.
Stata_Locals :: struct #packed {
	eol, paren, semi: u32,
	cmd, colon, opt, expect, cont, stream_root: bool,
}

// `cmd` is 1 where a command name comes: at a line start, after a prefix
// such as `quietly`, and after the `:` of a `by` prefix when `colon` is 1.
// `opt` is 1 after the options comma, where names at `paren` 0 are options.
// `expect` is 1 after `program`, where the next name is defined. `cont` is
// 1 after `///`, which joins the next line. `semi` is 1 after `#delimit ;`.
hl_stata :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_STATA)
	lhs, eol: u32
	cmd, colon, opt: bool
	paren: u32
	expect, cont: bool
	semi: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Stata_Locals)^
		eol = saved.eol
		cmd = saved.cmd
		colon = saved.colon
		opt = saved.opt
		paren = saved.paren
		expect = saved.expect
		cont = saved.cont
		semi = saved.semi
		stream_root = saved.stream_root
	} else {
		cmd = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.stata
			cmd = saved.cmd
			colon = saved.colon
			opt = saved.opt
			paren = saved.paren
			expect = saved.expect
			cont = saved.cont
			semi = saved.semi
		}
		eol = 0
		if semi == 2 {
			lhs = h.ptr
			h.ptr = lex_skip_space_at(h, lhs)
			emit_gap(h, lhs, h.ptr)
			lhs = h.ptr
			h.ptr = scan_find_special(h, lhs, h.end, ';', false, true)
			if byte_in_range(h, h.ptr) == ';' {
				h.ptr += 1
				semi = 1
				cmd = true
			}
			if lhs < h.ptr {
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
			}
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Stata_Locals)^ = {eol = eol, cmd = cmd, colon = colon, opt = opt, paren = paren,
				expect = expect, cont = cont, semi = semi, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs = h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, lhs, h.ptr) {
			if semi != 0 {
				cont = false
				if semi == 2 {
					emit_gap(h, lhs, h.ptr)
					lhs = h.ptr
					h.ptr = scan_find_special(h, lhs, h.end, ';', false, true)
					if byte_in_range(h, h.ptr) == ';' {
						h.ptr += 1
						semi = 1
						cmd = true
					}
					if lhs < h.ptr {
						emit(h, TOKEN_COMMENT, lhs, h.ptr)
					}
					continue
				}
			} else if !cont || stata_two_breaks(h, lhs, h.ptr) {
				cmd = true
				colon = false
				opt = false
				paren = 0
				expect = false
			}
			cont = false
		}
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		at_cmd := cmd
		cmd = false
		if c == '/' && c2 == '*' {
			lex_nested_block_comment(h, pack32("/*"), pack32("*/"), TOKEN_COMMENT)
			cmd = at_cmd
			continue
		}
		// `//` and `///` need a blank before them; `///` joins the next line
		if c == '/' && c2 == '/' && (lhs <= h.src_base || is_space(byte_at(h, lhs - 1))) {
			cont = byte_in_range(h, lhs + 2) == '/'
			lex_line_comment(h, 2, TOKEN_COMMENT)
			cmd = at_cmd
			continue
		}
		if at_cmd && c == '*' {
			if semi != 0 {
				h.ptr = scan_find_special(h, lhs, h.end, ';', false, true)
				semi = 2
				if byte_in_range(h, h.ptr) == ';' {
					h.ptr += 1
					semi = 1
					cmd = true
				}
				emit(h, TOKEN_COMMENT, lhs, h.ptr)
				continue
			}
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if in_set(c, {'"', '$', '`'}) {
			if lhs > eol {
				eol = scan_find_special(h, lhs, h.end, '\n', false, true)
			}
			stop := h.end
			h.end = eol
			if c == '"' || c == '`' && c2 == '"' {
				stata_string(h, c != '"')
			} else {
				stata_macro(h)
			}
			h.end = stop
			if h.ptr > lhs {
				continue
			}
		}
		rhs: u32
		hl: u32
		if c >= 0x80 || is_letter(c) || c == '_' {
			scan_ident_run(h, '_')
			rhs = h.ptr
			c2 = byte_in_range(h, rhs)
			if c2 == '.' && stata_is_factor_op(h, lhs, rhs) {
				c2 = byte_in_range(h, rhs + 1)
				if c2 == '(' || c2 >= 0x80 || is_letter(c2) || c2 == '_' {
					h.ptr = rhs + 1
					emit(h, TOKEN_KEYWORD_OPERATOR, lhs, h.ptr)
					continue
				}
			}
			v := stata_word_hl(h, lhs, rhs)
			hl = v & 255
			if at_cmd {
				if i32(v) < 0 {
					hl = TOKEN_FUNCTION
				} else {
					cmd = (v & 512) != 0
					colon = colon || (v & 1024) != 0
					expect = (v & 2048) != 0
				}
			} else if expect {
				// `program define name`; `program drop name` defines nothing
				if i32(v) < 0 {
					hl = TOKEN_FUNCTION_DEFINITION
				}
				expect = (v & 0x80000800) == 2048
			} else if opt && paren == 0 {
				hl = TOKEN_VARIABLE_PARAMETER
			} else if i32(v) < 0 || (v & 256) == 0 {
				hl = TOKEN_VARIABLE
				if c == '_' {
					hl = TOKEN_VARIABLE_SPECIAL
				}
				if c2 == '(' {
					hl = TOKEN_FUNCTION
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// `.` and `.a` through `.z` are missing values, unless glued to a name
		if c == '.' {
			h.ptr = lhs + 1
			hl = TOKEN_CONSTANT_BUILTIN
			if lhs > h.src_base && is_ident_continue(byte_at(h, lhs - 1)) {
				hl = TOKEN_PUNCTUATION_DELIMITER
			} else if is_lower(c2) && !is_ident_continue(byte_in_range(h, lhs + 2)) {
				h.ptr = lhs + 2
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		// the `:` after a `by` prefix starts the command
		if c == ':' && colon && paren == 0 {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			cmd = true
			colon = false
			opt = false
			continue
		}
		if in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) ||
			c == '\\' {
			if c == '#' && at_cmd {
				if lhs + 8 <= h.end && match_at(h, lhs, "#delimit") {
					h.ptr = lhs + 8
					if !is_ident_continue(byte_in_range(h, h.ptr)) {
						rhs = lex_skip_space_at(h, h.ptr)
						semi = u32(byte_in_range(h, rhs) == ';')
						if ((byte_in_range(h, rhs) | (byte_in_range(h, rhs + 1) << 8)) | 0x2020) == pack32("cr") &&
							!is_ident_continue(byte_in_range(h, rhs + 2)) {
							h.ptr = rhs + 2
						}
						emit(h, TOKEN_PREPROC, lhs, h.ptr)
						continue
					}
				}
			}
			h.ptr = lhs + 1
			for {
				c = byte_in_range(h, h.ptr)
				if !in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '^', '|', '~'}) {
					break
				}
				c2 = byte_in_range(h, h.ptr + 1)
				if c == '/' && (c2 == '*' || c2 == '/') {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		if c == ',' || c == ';' {
			hl = TOKEN_PUNCTUATION_DELIMITER
			if c == ',' && paren == 0 {
				opt = true
			}
			if (semi & u32(c == ';')) != 0 {
				cmd = true
				colon = false
				opt = false
				paren = 0
				expect = false
			}
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			if c == '(' {
				paren += 1
			}
			if c == ')' && paren != 0 {
				paren -= 1
			}
			// `} else {` keeps the command position
			if c == '}' {
				cmd = at_cmd
			}
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.stata,
			Stata_Carry{cmd = cmd, colon = colon, opt = opt, paren = paren, expect = expect, cont = cont, semi = semi})
		h.stream_depth = false
	}
}
