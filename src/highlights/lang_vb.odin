// Ported from pierre/packages/highlights/src/langs/vb.wat (Apache-2.0)
#+private
package highlights

// Visual Basic is case-insensitive, so the table holds lowercase words.
// Token in the low byte; bits 8-9 capture the next name: 1 a routine,
// 2 a type, 3 a namespace. Bit 10 marks `End` and `Exit`, whose next
// word captures nothing. Bit 11 marks `Rem`, which starts a comment.
// After a routine keyword, bit 12 keeps the capture (`Property Get Name`)
// and bit 13 takes it (`Sub New`).
// `overloads` and `notinheritable` share their hashes with `overrides`
// and `notoverridable` and are matched directly.
vb_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "sub function property operator"},
	{TOKEN_KEYWORD_DECLARATION + 512, "class module structure interface enum"},
	{TOKEN_KEYWORD_DECLARATION + 768, "namespace"},
	{TOKEN_KEYWORD_IMPORT + 768, "imports"},
	{TOKEN_KEYWORD + 512, "as of inherits implements"},
	{TOKEN_KEYWORD + 8704, "new"},
	{TOKEN_KEYWORD + 1024, "end"},
	{TOKEN_KEYWORD_CONTROL + 1024, "exit"},
	{TOKEN_KEYWORD_DECLARATION,
		"dim const redim preserve event delegate declare lib alias public private protected friend " +
		"shared shadows overrides overridable notoverridable mustoverride mustinherit readonly " +
		"writeonly partial static async iterator byval byref optional paramarray withevents " +
		"default widening narrowing handles option explicit strict infer compare erase"},
	{TOKEN_KEYWORD_DECLARATION + 4096, "get set let"},
	{TOKEN_KEYWORD_CONTROL,
		"if then else elseif for each in to step next do loop while until wend select case try " +
		"catch finally throw return continue goto with using synclock when yield await resume on " +
		"error call raiseevent addhandler removehandler"},
	{TOKEN_KEYWORD_OPERATOR, "and or not xor andalso orelse mod is isnot like typeof addressof"},
	{TOKEN_VARIABLE_SPECIAL, "me mybase myclass"},
	{TOKEN_CONSTANT_BUILTIN, "nothing"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_TYPE_BUILTIN,
		"integer long short byte sbyte uinteger ulong ushort single double decimal boolean char " +
		"string object date variant currency"},
	{TOKEN_COMMENT + 2048, "rem"},
}}

@(init, private = "file")
vb_words_init :: proc "contextless" () {
	keyword_table_init(&vb_words)
}

// A string body from `h.ptr`, emitted from `seg`: `""` escapes a quote and,
// when `interp` is set, `{{` and `}}` escape braces. Ends after the closing
// quote or at the line end. Return 1 when it stops after the `{` of an
// interpolation hole, which it emits.
vb_string :: proc(h: ^Lexer, seg: u32, interp: bool) -> bool {
	seg := seg
	hole: bool
	p := h.ptr
	for {
		if !interp {
			p = scan_find_special(h, p, h.end, '"', false, true)
		}
		if p >= h.end {
			break
		}
		c := byte_at(h, p)
		if in_set(c, {'\n', '\r'}) {
			break
		}
		p += 1
		if c == '"' || interp && (c == '{' || c == '}') {
			if byte_in_range(h, p) == c {
				emit(h, TOKEN_STRING, seg, p - 1)
				emit(h, TOKEN_STRING_ESCAPE, p - 1, p + 1)
				p += 1
				seg = p
				continue
			}
			if c == '"' {
				break
			}
			if c == '{' {
				emit(h, TOKEN_STRING, seg, p - 1)
				emit(h, TOKEN_PUNCTUATION_SPECIAL, p - 1, p)
				seg = p
				hole = true
				break
			}
		}
	}
	h.ptr = p
	emit(h, TOKEN_STRING, seg, p)
	return hole
}

// Saved when a chunk ends and loaded when the next one starts.
Vb_Carry :: struct #packed {
	expect, paren, params, attr, no_cap: u32,
	hole, member: bool,
}

// Saved when the main loop stops inside a long line.
Vb_Locals :: struct #packed {
	expect, paren, params, attr, no_cap: u32,
	hole, member, stream_root: bool,
}

// `expect` is the pending capture: 1 a routine name, 2 a type, 3 a
// namespace, 4 the `(` of a routine. `paren` counts open parentheses and
// `params` is the depth of a parameter list. `attr` is one more than the
// depth of an open `<Attribute>` list; `hole` is 1 inside the `{...}` of
// an interpolated string. `no_cap` is 1 after `End` or `Exit`; `member` is 1
// after `.`.
hl_vb :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_VB)
	v, expect, paren, params, attr: u32
	hole: bool
	no_cap: u32
	member, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Vb_Locals)^
		expect = saved.expect
		paren = saved.paren
		params = saved.params
		attr = saved.attr
		hole = saved.hole
		no_cap = saved.no_cap
		member = saved.member
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.vb
			expect = saved.expect
			paren = saved.paren
			params = saved.params
			attr = saved.attr
			hole = saved.hole
			no_cap = saved.no_cap
			member = saved.member
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Vb_Locals)^ = {expect = expect, paren = paren, params = params, attr = attr, hole = hole,
				no_cap = no_cap, member = member, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		// Check before the end test, so a line-fed chunk sees its
		// own line break. An interpolation hole or attribute list ends with
		// its line.
		if hole || attr != 0 {
			if lex_gap_has_break(h, gap, h.ptr) {
				hole = false
				attr = 0
			}
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		// `'` comments; `'''` documentation comments
		if c == '\'' {
			lex_line_comment(h, 1, TOKEN_COMMENT_DOC if c2 == '\'' &&
				byte_in_range(h, lhs + 2) == '\'' else TOKEN_COMMENT)
			continue
		}
		// every token but a name, `[name]`, or `.` ends a capture and a member access
		if !is_name_start(c) {
			if c != '.' && c != '[' {
				member = false
				if c == '(' && expect == 4 {
					params = paren + 1
				}
				expect = 0
			}
		}
		// strings, `$"..."` interpolated strings, and the `}` that resumes one
		if c == '"' || c == '$' && c2 == '"' || c == '}' && hole {
			h.ptr = lhs + 1
			if c == '}' {
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				lhs = h.ptr
			}
			if c == '$' {
				h.ptr = lhs + 2
			}
			hole = vb_string(h, lhs, c != '"')
			continue
		}
		// `#If`, `#Region` preprocessor lines; `#1/31/2024#` dates
		if c == '#' {
			if lex_line_byte_before(h, lhs) == 0 && !is_digit(c2) {
				lex_line_comment(h, 1, TOKEN_PREPROC)
				continue
			}
			if is_digit(c2) {
				h.ptr = lhs + 1
				for {
					v = byte_in_range(h, h.ptr)
					if in_set(v, DIGITS | Byte_Set{'\t', ' ', '-', '.', '/', ':', 'A', 'M', 'P', 'a', 'm', 'p'}) {
						h.ptr += 1
					} else {
						break
					}
				}
				if v == '#' {
					h.ptr += 1
					emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
					continue
				}
				h.ptr = lhs
			}
		}
		// `&H1F`, `&O17`, `&B101`
		if c == '&' && in_set(c2 | ' ', {'b', 'h', 'o'}) && is_hex(byte_in_range(h, lhs + 2)) {
			h.ptr = lhs + 2
			scan_ident_run(h, '_')
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		// names and `[escaped]` names
		v = NONE
		rhs: u32 = 0
		if c == '[' && is_name_start(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			if byte_in_range(h, h.ptr) == ']' {
				h.ptr += 1
				rhs = h.ptr
			} else {
				h.ptr = lhs
			}
		}
		hl: u32
		if is_name_start(c) {
			scan_ident_run(h, '_')
			// `Left$(` type character
			if byte_in_range(h, h.ptr) == '$' {
				h.ptr += 1
			}
			rhs = h.ptr
			if !member {
				v = lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
				hl = v
				v = keyword_value(h, &vb_words, LOWER_SCRATCH, LOWER_SCRATCH + hl)
				if hl == 9 && match_at(h, LOWER_SCRATCH, "overload") && byte_at(h, LOWER_SCRATCH + 8) == 's' ||
					hl == 14 && match_at(h, LOWER_SCRATCH, "notinher") && match_at(h, LOWER_SCRATCH + 6, "eritable") {
					v = TOKEN_KEYWORD_DECLARATION
				}
			}
		}
		if rhs != 0 {
			c2 = byte_in_range(h, lex_skip_space_at(h, rhs))
			// `_` at a line end continues the line
			if c == '_' && rhs == lhs + 1 {
				v = TOKEN_PUNCTUATION_SPECIAL
			}
			if i32(v) >= 0 {
				if (v & 2048) != 0 {
					h.ptr = lhs
					lex_line_comment(h, 0, TOKEN_COMMENT)
					continue
				}
				hl = v & 255
				if expect == 1 && v >= 4096 {
					if v >= 8192 {
						hl = TOKEN_FUNCTION_DEFINITION
						expect = 4
					}
				} else {
					expect = 0 if no_cap != 0 else (v >> 8) & 3
					no_cap = (v & 1024) >> 10
				}
			} else {
				no_cap = 0
				hl = TOKEN_VARIABLE
				if params != 0 && paren == params {
					hl = TOKEN_VARIABLE_PARAMETER
				}
				if c2 == '(' {
					hl = TOKEN_FUNCTION
				}
				if member {
					hl = TOKEN_FUNCTION_METHOD if c2 == '(' else TOKEN_PROPERTY
				}
				if attr != 0 && attr == paren + 1 {
					hl = TOKEN_ATTRIBUTE
				}
				if expect == 1 {
					hl = TOKEN_FUNCTION_DEFINITION
					expect = 4
				}
				if expect - 2 < 2 {
					if expect == 2 {
						hl = TOKEN_TYPE
					}
					// `System.Text.StringBuilder`: namespaces up to the type
					if byte_in_range(h, rhs) == '.' {
						hl = TOKEN_NAMESPACE
					} else {
						if expect == 3 {
							hl = TOKEN_NAMESPACE
						}
						expect = 0
					}
				}
			}
			h.ptr = rhs
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		// `<Serializable()>` attributes open at a line start, `(`, or `,`
		v = lex_line_byte_before(h, lhs)
		if c == '<' && is_name_start(c2) && (v == 0 || v == '(' || v == ',') {
			attr = paren + 1
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if c == '>' && attr != 0 && attr == paren + 1 {
			attr = 0
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if hl == 0 && in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '\\', '^', '|', '~'}) {
			hl = TOKEN_OPERATOR
			for {
				v = byte_in_range(h, h.ptr)
				if !in_set(v, {'!', '#', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '\\', '^', '|', '~'}) {
					break
				}
				// `&H` starts a number
				if v == '&' && is_name_start(byte_in_range(h, h.ptr + 1)) {
					break
				}
				h.ptr += 1
			}
		}
		if in_set(c, {'(', ')', '[', ']'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			if c == '(' {
				paren += 1
			}
			if c == ')' {
				if paren == params {
					params = 0
				}
				if paren != 0 {
					paren -= 1
				}
			}
		}
		if in_set(c, {',', '.', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
			if c == ':' && c2 == '=' {
				h.ptr = lhs + 2
				hl = TOKEN_OPERATOR
			}
		}
		if c == '.' {
			member = true
		}
		if hl == 0 {
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.vb,
			Vb_Carry{expect = expect, paren = paren, params = params, attr = attr, hole = hole, no_cap = no_cap, member = member})
		h.stream_depth = false
	}
}
