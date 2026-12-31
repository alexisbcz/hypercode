// Ported from pierre/packages/highlights/src/langs/pascal.wat (Apache-2.0)
#+private
package highlights

// Pascal is case-insensitive, so the table holds lowercase words and
// `pas_word_hl` probes it with a lowercased copy of the input word. Group
// order is the dispatch order in `hl_pascal`. The high byte of a
// declaration value names the pending capture: 1 a routine name, 2 a
// module name, 3 the unit names of a `uses` clause. Group 12 holds the
// property directives, which are ordinary names outside a property
// declaration and carry bit 12. Bit 13 marks the words that open or
// close a block, for the case-label state. `result` shares its hash features with
// `repeat` and is matched directly.
pascal_words := Keyword_Table{groups = {
	// 1: control flow
	{TOKEN_KEYWORD_CONTROL,
		"if then else of for to downto while do repeat until with goto break continue exit except " +
		"finally raise on"},
	// 2: next name is a routine
	{TOKEN_KEYWORD_DECLARATION + 256, "procedure function constructor destructor operator"},
	// 3: next name is a module
	{TOKEN_KEYWORD_DECLARATION + 512, "unit program library package"},
	// 4: unit names follow
	{TOKEN_KEYWORD_IMPORT + 768, "uses"},
	// 5: sections, types, and directives
	{TOKEN_KEYWORD_DECLARATION,
		"type var const threadvar resourcestring label interface implementation initialization " +
		"finalization class record object packed set array file property published public private " +
		"protected strict inherited inline overload override virtual dynamic abstract reintroduce " +
		"message cdecl stdcall safecall register pascal external forward deprecated platform " +
		"static sealed final helper reference out absolute exports dispinterface generic " +
		"specialize experimental assembler asm"},
	// 6: blocks
	{TOKEN_KEYWORD + 8192, "begin end"},
	// 7: word operators
	{TOKEN_KEYWORD_OPERATOR, "and or not xor div mod shl shr in is as"},
	// 8
	{TOKEN_BOOLEAN, "true false"},
	// 9
	{TOKEN_CONSTANT_BUILTIN, "nil"},
	// 10
	{TOKEN_VARIABLE_SPECIAL, "self"},
	// 11: built-in types
	{TOKEN_TYPE_BUILTIN,
		"integer cardinal string ansistring widestring unicodestring shortstring char ansichar " +
		"widechar boolean bytebool wordbool longbool byte word longint longword int64 uint64 " +
		"shortint smallint single double extended real comp currency pointer variant olevariant " +
		"tdatetime tobject textfile pchar pansichar pwidechar nativeint nativeuint"},
	// 12: property directives
	{TOKEN_KEYWORD + 4096, "read write stored default nodefault implements index dispid readonly writeonly"},
	{TOKEN_KEYWORD_CONTROL + 8192, "case try"},
}}

@(init, private = "file")
pascal_words_init :: proc "contextless" () {
	keyword_table_init(&pascal_words)
}

// Token in the low byte and the capture in the high byte of the word
// [lhs,rhs) compared case-insensitively, or -1 for an ordinary name.
pas_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
	v := keyword_value(h, &pascal_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
	if i32(v) >= 0 {
		return v
	}
	if n == 6 && match_at(h, LOWER_SCRATCH, "resu") && match_at(h, LOWER_SCRATCH + 4, "lt") {
		return TOKEN_VARIABLE_SPECIAL
	}
	return NONE
}

// Whether the name [lhs,rhs) follows the Delphi type convention: a `T`,
// `I`, `E`, or `P` prefix before an uppercase letter, as in `TForm`,
// `IUnknown`, `EConvertError`, or `PChar`.
pas_is_type_name :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	if rhs - lhs < 2 {
		return false
	}
	c := byte_at(h, lhs)
	return in_set(c, {'E', 'I', 'P', 'T'}) && is_upper(byte_at(h, lhs + 1))
}

// A `{ ... }` or `(* ... *)` region from `h.ptr` - a comment, or a compiler
// directive when `$` follows the opener - through its closer or to `h.end`,
// where streaming checkpoints the closer.
pas_braced :: proc(h: ^Lexer, paren: bool) {
	closed: bool
	lhs := h.ptr
	h.ptr += (2 if paren else 1)
	hl := TOKEN_PREPROC if byte_in_range(h, h.ptr) == '$' else TOKEN_COMMENT
	if paren {
		for {
			p := lex_find_byte(h, h.ptr, '*')
			if p >= h.end {
				h.ptr = h.end
				break
			}
			h.ptr = p + 1
			if byte_in_range(h, h.ptr) == ')' {
				h.ptr += 1
				closed = true
				break
			}
		}
	} else {
		h.ptr = lex_find_byte(h, h.ptr, '}')
		if h.ptr < h.end {
			h.ptr += 1
			closed = true
		}
	}
	emit(h, hl, lhs, h.ptr)
	if !closed {
		stream_set_fixed32(h, pack32("*)") if paren else '}', u32(paren) + 1, hl)
	}
}

// A quoted string from `h.ptr`: a doubled quote escapes itself, and the
// literal ends at the quote or the line break.
pas_string :: proc(h: ^Lexer) {
	seg := h.ptr
	h.ptr += 1
	for {
		p := scan_find_special(h, h.ptr, h.end, '\'', false, true)
		h.ptr = p
		if p >= h.end {
			break
		}
		if byte_at(h, p) != '\'' {
			break
		}
		h.ptr = p + 1
		if byte_in_range(h, h.ptr) != '\'' {
			break
		}
		emit(h, TOKEN_STRING, seg, p)
		h.ptr = p + 2
		emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
		seg = h.ptr
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
}

// Emits a case label `:` at `h.ptr` and returns 1; a declaration `:` returns 0.
pas_label_colon :: proc(h: ^Lexer) -> bool {
	if byte_in_range(h, h.ptr) == ':' && byte_in_range(h, h.ptr + 1) != '=' {
		emit(h, TOKEN_PUNCTUATION_DELIMITER, h.ptr, h.ptr + 1)
		h.ptr += 1
		return true
	}
	return false
}

pas_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'*', '+', '-', '/', '<', '=', '>', '@', '^'})
}

// Saved when a chunk ends and loaded when the next one starts.
Pascal_Carry :: struct #packed {
	expect, paren, param_depth, case_ctx: u32,
	fn_head, type_ctx, prop_ctx, prop_name, member: bool,
}

// Saved when the main loop stops inside a long line.
Pascal_Locals :: struct #packed {
	expect, paren, param_depth, case_ctx: u32,
	fn_head, type_ctx, prop_ctx, prop_name, member, stream_root: bool,
}

// `expect` is the pending capture: 1 after a routine keyword - a name
// before `.` is the class, the next the routine - 2 after a module
// keyword, 3 over the unit names of a `uses` clause. `fn_head` is 1 after
// a routine name until its `(`; `paren` counts open parentheses and
// `param_depth` is the depth of a parameter list, where bare names are
// parameters. `type_ctx` is 1 after `:` or `of`, where names are types;
// `prop_ctx` is 1 inside a property declaration, with `prop_name` over its
// name; `member` is 1 after `.`. `case_ctx` is 1 after `case`, then 2 plus
// the open `begin`/`try` depth in its body, where a `:` ends a label.
// All are checkpointed.
hl_pascal :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PASCAL)
	expect: u32
	fn_head: bool
	paren, param_depth: u32
	type_ctx, prop_ctx, prop_name, member: bool
	case_ctx: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Pascal_Locals)^
		expect = saved.expect
		fn_head = saved.fn_head
		paren = saved.paren
		param_depth = saved.param_depth
		type_ctx = saved.type_ctx
		prop_ctx = saved.prop_ctx
		prop_name = saved.prop_name
		member = saved.member
		case_ctx = saved.case_ctx
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.pascal
			expect = saved.expect
			fn_head = saved.fn_head
			paren = saved.paren
			param_depth = saved.param_depth
			type_ctx = saved.type_ctx
			prop_ctx = saved.prop_ctx
			prop_name = saved.prop_name
			member = saved.member
			case_ctx = saved.case_ctx
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Pascal_Locals)^ = {expect = expect, fn_head = fn_head, paren = paren,
				param_depth = param_depth, type_ctx = type_ctx, prop_ctx = prop_ctx, prop_name = prop_name,
				member = member, case_ctx = case_ctx, stream_root = stream_root}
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
		c := byte_at(h, h.ptr)
		c2 := byte_in_range(h, h.ptr + 1)
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if c == '{' || c == '(' && c2 == '*' {
			pas_braced(h, c == '(')
			continue
		}
		if c == '\'' {
			pas_string(h)
			if pas_label_colon(h) {
				type_ctx = false
			}
			member = false
			continue
		}
		// `#13`, `#$0A` character codes
		if c == '#' && (is_digit(c2) || c2 == '$') {
			h.ptr += 2
			scan_ident_run(h, '_')
			emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
			continue
		}
		// `ff` hex, `%1010` binary, `&17` octal
		if c == '$' && is_hex(c2) || (c == '%' || c == '&') && is_digit(c2) {
			h.ptr += 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			if pas_label_colon(h) {
				type_ctx = false
			}
			member = false
			continue
		}
		if is_ident_start(c) && c != '$' {
			scan_ident_run(h, '_')
			rhs := h.ptr
			p := lex_skip_space_at(h, rhs)
			pc := byte_in_range(h, p)
			value := pas_word_hl(h, lhs, rhs)
			kind := NONE if member else value
			// a property directive is an ordinary name outside a property
			if i32(kind) >= 0 && (kind & 4096) != 0 && !prop_ctx {
				kind = NONE
			}
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				if ((kind >> 8) & 15) != 0 {
					expect = (kind >> 8) & 15
				}
				fn_head = false
				// `of` opens a type; `property` opens a declaration; a block
				// keyword ends both
				type_ctx = rhs - lhs == 2 && match_at(h, LOWER_SCRATCH, "of")
				if type_ctx && case_ctx == 1 {
					type_ctx = false
					case_ctx = 2
				}
				if (kind & 8192) != 0 {
					if hl == TOKEN_KEYWORD_CONTROL {
						if rhs - lhs == 4 {
							case_ctx = 1
						} else {
							case_ctx += u32(case_ctx >= 2)
						}
					} else {
						case_ctx = case_ctx + u32(case_ctx >= 2) if rhs - lhs == 5 else (case_ctx - 1 if case_ctx > 2 else 0)
					}
				}
				if rhs - lhs == 8 && match_at(h, LOWER_SCRATCH, "property") {
					prop_ctx = true
					prop_name = true
				}
				// `begin` and `end` close a property declaration; the
				// property directives are keywords too but keep it open
				if hl == TOKEN_KEYWORD && (kind & 4096) == 0 {
					prop_ctx = false
					expect = 0
				}
			} else if member {
				hl = TOKEN_FUNCTION_METHOD if pc == '(' else TOKEN_PROPERTY
			} else {
				// module and `uses` names are namespaces
				if expect > 1 {
					hl = TOKEN_NAMESPACE
				} else if expect == 1 {
					// `procedure TForm1.Click(` names the class first
					if byte_in_range(h, rhs) == '.' {
						hl = TOKEN_TYPE
					} else {
						hl = TOKEN_FUNCTION_DEFINITION
						expect = 0
						fn_head = true
					}
				} else if type_ctx {
					hl = TOKEN_TYPE
				} else if param_depth != 0 && paren == param_depth {
					hl = TOKEN_VARIABLE_PARAMETER
				} else if prop_name {
					hl = TOKEN_PROPERTY
					prop_name = false
				} else if pc == '(' {
					hl = TOKEN_FUNCTION
				} else if lex_is_const_case(h, lhs, rhs) {
					hl = TOKEN_CONSTANT
				} else {
					hl = TOKEN_TYPE if pas_is_type_name(h, lhs, rhs) else TOKEN_VARIABLE
				}
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			if pas_label_colon(h) {
				type_ctx = false
			}
			member = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			if c == '(' {
				paren += 1
				if fn_head {
					param_depth = paren
					fn_head = false
				}
				if expect != 3 {
					expect = 0
				}
			}
			if c == ')' {
				if paren == param_depth {
					param_depth = 0
				}
				if paren != 0 {
					paren -= 1
				}
				type_ctx = false
			}
			member = false
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			type_ctx = false
			if c == ';' {
				expect = 0
				fn_head = false
				prop_ctx = false
				prop_name = false
			}
			continue
		}
		// `..` ranges; `.` selects a member
		if c == '.' {
			if c2 == '.' {
				h.ptr += 2
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			} else {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = expect == 0
			}
			continue
		}
		// `:=` assigns; a lone `:` opens the type of a declaration
		if c == ':' {
			if c2 == '=' {
				h.ptr += 2
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			} else {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				type_ctx = case_ctx != 2 || paren != 0
				fn_head = false
			}
			member = false
			continue
		}
		if pas_is_op(c) {
			for pas_is_op(byte_in_range(h, h.ptr)) {
				// a comment opener ends the run
				if byte_in_range(h, h.ptr) == '/' && byte_in_range(h, h.ptr + 1) == '/' {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			if c == '=' {
				type_ctx = false
			}
			member = false
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.pascal,
			Pascal_Carry{expect = expect, fn_head = fn_head, paren = paren, param_depth = param_depth, type_ctx = type_ctx, prop_ctx = prop_ctx, prop_name = prop_name, member = member, case_ctx = case_ctx})
		h.stream_depth = false
	}
}
