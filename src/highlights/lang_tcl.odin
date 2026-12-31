// Ported from pierre/packages/highlights/src/langs/tcl.wat (Apache-2.0)
#+private
package highlights

// Bit 8: `proc`, whose next words are a definition and its parameters. Bit 9:
// the next word names a variable. Bit 10: a keyword in any position.
tcl_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if while for foreach switch return break continue catch try throw error exit default"},
	{TOKEN_KEYWORD_CONTROL + 1024, "else elseif then finally"},
	{TOKEN_KEYWORD_DECLARATION + 256, "proc method"},
	{TOKEN_KEYWORD_DECLARATION + 512, "set variable global unset"},
	{TOKEN_KEYWORD + 512, "incr append lappend"},
	{TOKEN_KEYWORD_IMPORT, "package source"},
	{TOKEN_KEYWORD,
		"puts expr list lindex llength lrange lsearch lsort lreplace lset linsert lassign lmap " +
		"concat join split string dict array regexp regsub format scan eval uplevel upvar " +
		"namespace info rename open close gets read file exec after update vwait clock subst " +
		"binary encoding chan flush glob pwd cd time trace apply interp"},
	{TOKEN_KEYWORD_OPERATOR + 1024, "eq ne in ni"},
}}

@(init, private = "file")
tcl_words_init :: proc "contextless" () {
	keyword_table_init(&tcl_words)
}

// Returns 0 and keeps `h.ptr` when no name follows, so the `$` is literal.
tcl_variable :: proc(h: ^Lexer) -> bool {
	lhs := h.ptr
	c := byte_in_range(h, lhs + 1)
	if c == '{' {
		h.ptr = scan_find3(h, lhs + 2, '}', '\n', '\r')
		h.ptr += u32(byte_in_range(h, h.ptr) == '}')
		emit(h, TOKEN_VARIABLE, lhs, h.ptr)
		return true
	}
	h.ptr = lhs + 1
	tcl_scan_name(h)
	if h.ptr == lhs + 1 {
		h.ptr = lhs
		return false
	}
	emit(h, TOKEN_VARIABLE, lhs, h.ptr)
	return true
}

// A lone `:` ends a name, so `"`code`: failed"` keeps its colon.
tcl_scan_name :: proc(h: ^Lexer) {
	for {
		scan_ident_run(h, '_')
		if byte_in_range(h, h.ptr) != ':' {
			break
		}
		if byte_in_range(h, h.ptr + 1) != ':' {
			break
		}
		h.ptr += 2
	}
}

// Returns 0 past the closing quote, 1 at a `[` command, 2 at `h.end`. A search
// result is reused until `h.ptr` passes it, so a body is scanned once.
tcl_string_body :: proc(h: ^Lexer, seg: u32) -> u32 {
	seg := seg
	a, b: u32
	for {
		if a < h.ptr {
			a = scan_find3(h, h.ptr, '"', '\\', '$')
		}
		if b < h.ptr {
			b = lex_find_either(h, h.ptr, '[', '"')
		}
		p := a if a < b else b
		h.ptr = p
		if p >= h.end {
			break
		}
		c := byte_at(h, p)
		if c == '"' {
			h.ptr = p + 1
			emit(h, TOKEN_STRING, seg, h.ptr)
			return 0
		}
		emit(h, TOKEN_STRING, seg, p)
		if c == '[' {
			return 1
		}
		if c == '\\' {
			h.ptr = lex_c_escape_end(h, p)
			emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
		} else if !tcl_variable(h) {
			h.ptr = p + 1
		}
		seg = h.ptr if c != '$' else p
		if h.ptr > p + 1 {
			seg = h.ptr
		}
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return 2
}

// Saved when a chunk ends and loaded when the next one starts.
Tcl_Carry :: struct #packed {
	pos, expect, param, depth, bits: u32,
	in_str: bool,
}

// Saved when the main loop stops inside a long line.
Tcl_Locals :: struct #packed {
	pos, expect, param, depth, bits: u32,
	in_str, stream_root: bool,
}

// `pos`: 0 at a command start, 1 among arguments, 2 inside a `{` with no blank
// after it (maybe data: only built-ins are colored). `expect`: 1 a `proc` name,
// 2 its parameters, 3 a variable name. `bits` holds, per open `[`, whether it
// opened inside a quoted word, so its `]` can return to the string.
hl_tcl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TCL)
	pos, expect, param: u32
	in_str: bool
	depth, bits: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Tcl_Locals)^
		pos = saved.pos
		expect = saved.expect
		param = saved.param
		in_str = saved.in_str
		depth = saved.depth
		bits = saved.bits
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.tcl
			pos = saved.pos
			expect = saved.expect
			param = saved.param
			in_str = saved.in_str
			depth = saved.depth
			bits = saved.bits
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Tcl_Locals)^ = {pos = pos, expect = expect, param = param, in_str = in_str, depth = depth,
				bits = bits, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs: u32
		v: u32
		if in_str {
			v = tcl_string_body(h, h.ptr)
			if v == 2 {
				break
			}
			in_str = false
			if v != 0 {
				lhs = h.ptr
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				bits = (bits << 1) | 1
				depth += 1
				pos = 0
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			pos = 0
			expect = 0
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		e := expect
		expect = 0
		if c == '#' && pos == 0 {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		hl := pos
		pos = 1
		// a quote opens a quoted word only at the start of a word
		if c == '"' {
			v = 0
			if lhs > h.src_base {
				v = byte_at(h, lhs - 1)
			}
			if !is_ident_continue(v) {
				h.ptr = lhs + 1
				emit(h, TOKEN_STRING, lhs, h.ptr)
				in_str = true
				continue
			}
		}
		if c == '$' {
			if tcl_variable(h) {
				continue
			}
		}
		if c == '\\' {
			h.ptr = lex_c_escape_end(h, lhs)
			emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
			continue
		}
		h.ptr = lhs + 1
		v = byte_in_range(h, h.ptr)
		if is_ident_start(c) && c != '$' || c == ':' && v == ':' ||
			(c == '.' || c == '-') && is_ident_start(v) && v != '$' {
			h.ptr = lhs
			if c == '-' {
				h.ptr = lhs + 1
			}
			for {
				tcl_scan_name(h)
				if byte_in_range(h, h.ptr) != '.' {
					break
				}
				h.ptr += 1
			}
			v = keyword_value(h, &tcl_words, lhs, h.ptr)
			if hl == 1 && (v & 1024) == 0 {
				v = NONE
			}
			hl = TOKEN_FUNCTION if hl == 0 && c != '-' else TOKEN_NONE
			if i32(v) >= 0 {
				hl = v & 255
				if (v & 256) != 0 {
					expect = 1
				}
				if (v & 512) != 0 {
					expect = 3
				}
			}
			if e != 0 {
				hl = TOKEN_VARIABLE
				if e == 1 {
					hl = TOKEN_FUNCTION_DEFINITION
					expect = 2
				}
				if e == 2 {
					hl = TOKEN_VARIABLE_PARAMETER
				}
			}
			if param != 0 {
				hl = TOKEN_VARIABLE_PARAMETER
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if is_digit(c) {
			h.ptr = lhs
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			if c == '[' {
				bits = bits << 1
				depth += 1
				pos = 0
			}
			if c == ']' && depth != 0 {
				in_str = (bits & 1) != 0
				bits = bits >> 1
				depth -= 1
			}
			if c == '{' {
				if param != 0 || e == 2 {
					param += 1
				} else {
					// a blank after the brace marks a script body
					pos = 0 if v == 0 || is_space(v) || v == '#' && byte_in_range(h, h.ptr + 1) <= ' ' else 2
				}
			}
			if c == '}' && param != 0 {
				param -= 1
			}
			continue
		}
		if c == ';' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			pos = 0
			continue
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
			for {
				v = byte_in_range(h, h.ptr)
				if !in_set(v, {'!', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.tcl,
			Tcl_Carry{pos = pos, expect = expect, param = param, in_str = in_str, depth = depth, bits = bits})
		h.stream_depth = false
	}
}
