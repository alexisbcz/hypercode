// Ported from pierre/packages/highlights/src/langs/js.wat (Apache-2.0)
#+private
package highlights

// Kept between chunks and in every live line state.
Js_Stream :: struct #packed {
	lto: u32,
	prev_lto: u32,
	nl_before: bool,
	brace_depth: u32,
	// The lexer tracks template brace depth; the emitter saves HTML/CSS state.
	// Their stacks advance separately because the lexer reads one token ahead.
	js_template_lex_sp: u32,
	js_template_emit_sp: u32,
	brk_sp: u32,
	rx_closer: bool,
	// Open ternaries outside every bracket. Inside a bracket, bits 1-7 of its
	// bracket-stack byte count them instead (see `ternary_count`).
	ternary_top: u32,
	// significant token before the current one
	prev_tok: u32,
	// jsx mode stack pointer
	jsx_sp: u32,
	tsx_stream_mode: u32,
	tsx_stream_nl: bool,
	tsx_stream_expression_close: u32,
	tsx_stream_expression_closed: bool,
	tsx_stream_expression_depth: u32,
}

Js_State :: struct {
	// Shared JavaScript state. Feature bit 0 enables TypeScript, bit 1 JSX,
	// bit 2 TSRX (see langs/tsrx.wat), and bit 3 Glimmer (see langs/glimmer.wat).
	ecma_features: u32, // starts as 3, see js_init
	source_start: u32, // starts as INPUT, see js_init
	lhs: u32,
	rhs: u32,
	tsx_streaming: bool,
	js_bracket_stack: [1024]u8,
	js_template_bracket_stack: [256]u32,
	js_template_fn: [256]u32,
}

// Called once per Lexer, see registry_generated.odin.
js_init :: proc(h: ^Lexer) {
	h.ecma_features = 3
	h.source_start = INPUT
}

// Tokens of the ECMAScript scanner.
LEX_EOF: u32 : 0
LEX_INVALID: u32 : 1
// operators and punctuation. Each operator family lists its longer forms
// right before the plain operator - `XX=`, `XX`, `X=`, `X` - so the
// scanner derives them from the plain kind (see `scan_token`). Members the
// lexer compares against sit below 64, where their constants take one
// byte; the unreferenced ones follow
LEX_AMPERSAND_AMPERSAND_EQUAL: u32 : 2
LEX_AMPERSAND_AMPERSAND: u32 : 3
LEX_AMPERSAND_EQUAL: u32 : 4
LEX_AMPERSAND: u32 : 5
LEX_ASTERISK_ASTERISK_EQUAL: u32 : 6
LEX_ASTERISK_ASTERISK: u32 : 7
LEX_ASTERISK_EQUAL: u32 : 8
LEX_ASTERISK: u32 : 9
LEX_AT_IDENTIFIER: u32 : 10
LEX_BACKTICK: u32 : 11
LEX_BANG_EQUAL_EQUAL: u32 : 12
LEX_BANG_EQUAL: u32 : 13
LEX_BANG: u32 : 14
LEX_COLON: u32 : 15
LEX_COMMA: u32 : 16
LEX_COMMENT: u32 : 17
LEX_DOLLAR_BRACE: u32 : 18
LEX_DOT: u32 : 19
LEX_EQUAL_EQUAL_EQUAL: u32 : 20
LEX_EQUAL_EQUAL: u32 : 21
LEX_FUNCTION_ARROW: u32 : 22
LEX_EQUAL: u32 : 23
LEX_HASH_BANG: u32 : 24
LEX_HASH_IDENTIFIER: u32 : 25
LEX_IDENTIFIER: u32 : 26
LEX_L_BRACE: u32 : 27
LEX_L_BRACKET: u32 : 28
LEX_L_SHIFT_EQUAL: u32 : 29
LEX_L_SHIFT: u32 : 30
LEX_L_ANGLE_EQUAL: u32 : 31
LEX_L_ANGLE: u32 : 32
LEX_L_PAREN: u32 : 33
LEX_MINUS_MINUS: u32 : 34
LEX_MINUS_EQUAL: u32 : 35
LEX_MINUS: u32 : 36
LEX_MULTILINE_COMMENT: u32 : 37
LEX_NULLISH_EQUAL: u32 : 38
LEX_NULLISH: u32 : 39
LEX_QUESTION_MARK_DOT: u32 : 40
LEX_QUESTION_MARK: u32 : 41
LEX_NUMBER_LITERAL: u32 : 42
LEX_PIPE_PIPE_EQUAL: u32 : 43
LEX_PIPE_PIPE: u32 : 44
LEX_PIPE_EQUAL: u32 : 45
LEX_PIPE: u32 : 46
LEX_PLUS_PLUS: u32 : 47
LEX_PLUS_EQUAL: u32 : 48
LEX_PLUS: u32 : 49
LEX_R_BRACE: u32 : 50
LEX_R_BRACKET: u32 : 51
LEX_R_SHIFT_EQUAL: u32 : 52
LEX_R_SHIFT: u32 : 53
LEX_R_ANGLE_EQUAL: u32 : 54
LEX_R_ANGLE: u32 : 55
LEX_R_PAREN: u32 : 56
LEX_R_UNSIGNED_SHIFT: u32 : 57
LEX_REGEXP_LITERAL: u32 : 58
LEX_SEMICOLON: u32 : 59
LEX_SLASH_EQUAL: u32 : 60
LEX_SLASH: u32 : 61
LEX_SPREAD: u32 : 62
LEX_STRING_LITERAL: u32 : 63
LEX_CARET_EQUAL: u32 : 64
LEX_CARET: u32 : 65
LEX_PERCENT_EQUAL: u32 : 66
LEX_PERCENT: u32 : 67
LEX_NON_NULL: u32 : 68
LEX_BIGINT_LITERAL: u32 : 69
LEX_R_UNSIGNED_SHIFT_EQUAL: u32 : 70
LEX_TILDE: u32 : 71
LEX_YIELD_ASTERISK: u32 : 72
// keywords and reserved words
LEX_KEYWORD_BREAK: u32 : 73
LEX_KEYWORD_CASE: u32 : 74
LEX_KEYWORD_CATCH: u32 : 75
LEX_KEYWORD_CLASS: u32 : 76
LEX_KEYWORD_CONST: u32 : 77
LEX_KEYWORD_CONTINUE: u32 : 78
LEX_KEYWORD_DEBUGGER: u32 : 79
LEX_KEYWORD_DEFAULT: u32 : 80
LEX_KEYWORD_DELETE: u32 : 81
LEX_KEYWORD_DO: u32 : 82
LEX_KEYWORD_ELSE: u32 : 83
LEX_KEYWORD_ENUM: u32 : 84
LEX_KEYWORD_EXPORT: u32 : 85
LEX_KEYWORD_EXTENDS: u32 : 86
LEX_KEYWORD_FALSE: u32 : 87
LEX_KEYWORD_FINALLY: u32 : 88
LEX_KEYWORD_FOR: u32 : 89
LEX_KEYWORD_FUNCTION: u32 : 90
LEX_KEYWORD_IF: u32 : 91
LEX_KEYWORD_IMPORT: u32 : 92
LEX_KEYWORD_IN: u32 : 93
LEX_KEYWORD_INSTANCEOF: u32 : 94
LEX_KEYWORD_NEW: u32 : 95
LEX_KEYWORD_NULL: u32 : 96
LEX_KEYWORD_RETURN: u32 : 97
LEX_KEYWORD_SUPER: u32 : 98
LEX_KEYWORD_SWITCH: u32 : 99
LEX_KEYWORD_THIS: u32 : 100
LEX_KEYWORD_THROW: u32 : 101
LEX_KEYWORD_TRUE: u32 : 102
LEX_KEYWORD_TRY: u32 : 103
LEX_KEYWORD_TYPEOF: u32 : 104
LEX_KEYWORD_VAR: u32 : 105
LEX_KEYWORD_VOID: u32 : 106
LEX_KEYWORD_WHILE: u32 : 107
LEX_KEYWORD_WITH: u32 : 108
// strict mode or ES6
LEX_KEYWORD_IMPLEMENTS: u32 : 109
LEX_KEYWORD_INTERFACE: u32 : 110
LEX_KEYWORD_LET: u32 : 111
LEX_KEYWORD_PACKAGE: u32 : 112
LEX_KEYWORD_PRIVATE: u32 : 113
LEX_KEYWORD_PROTECTED: u32 : 114
LEX_KEYWORD_PUBLIC: u32 : 115
LEX_KEYWORD_STATIC: u32 : 116
LEX_KEYWORD_YIELD: u32 : 117
// contextual identifiers
LEX_CTXWORD_AS: u32 : 118
LEX_CTXWORD_ASYNC: u32 : 119
LEX_CTXWORD_AWAIT: u32 : 120
LEX_CTXWORD_FROM: u32 : 121
LEX_CTXWORD_GET: u32 : 122
LEX_CTXWORD_OF: u32 : 123
LEX_CTXWORD_SET: u32 : 124
// TS
LEX_CTXWORD_ABSTRACT: u32 : 125
LEX_CTXWORD_DECLARE: u32 : 126
LEX_CTXWORD_INFER: u32 : 127
LEX_CTXWORD_IS: u32 : 128
LEX_CTXWORD_KEYOF: u32 : 129
LEX_CTXWORD_NAMESPACE: u32 : 130
LEX_CTXWORD_OVERRIDE: u32 : 131
LEX_CTXWORD_READONLY: u32 : 132
LEX_CTXWORD_SATISFIES: u32 : 133
LEX_CTXWORD_TYPE: u32 : 134
// a `:` that closes a conditional expression or conditional type
LEX_TERNARY_COLON: u32 : 135

Lex_Flag :: enum u8 {
	// can end an expression: a `/` or `<` after one divides/compares
	Expr_End,
	// after these a `{` in regexp-allowed position still opens a block
	Brace_Block_Prev,
	// control heads: a `/` after the matching `)` starts a regexp
	Tok_Ctrl_Paren_Prev,
	// comment tokens: excluded from `h.lto`, skipped for `h.prev_tok`
	Comment,
	// tokens before an identifier that put it in parameter position at the
	// top level of a tracked parameter list: `(`, `,`, rest `...`, and the
	// TS constructor-property modifiers
	Sig_Param_Prev,
	// the only tokens `sig_step` reacts to while no head is pending and no
	// parameter list is marked
	Sig_Idle,
	// tokens after a plain identifier that can complete a contextual word
	// the keyword table does not carry (see `ctx_ident_hl`)
	Ctx_Ident_Next,
	// the keywords a TSRX `@` directive head spells (see `tsrx_directive_kind`)
	Tsrx_Directive,
}

@(private = "file", rodata)
LEX_FLAGS := [136]bit_set[Lex_Flag; u8] {
	LEX_EOF = {.Brace_Block_Prev},
	LEX_AT_IDENTIFIER = {.Expr_End},
	LEX_BACKTICK = {.Expr_End},
	LEX_COMMA = {.Sig_Param_Prev},
	LEX_COMMENT = {.Comment},
	LEX_FUNCTION_ARROW = {.Brace_Block_Prev},
	LEX_HASH_BANG = {.Comment},
	LEX_HASH_IDENTIFIER = {.Expr_End, .Ctx_Ident_Next},
	LEX_IDENTIFIER = {.Expr_End, .Sig_Idle, .Ctx_Ident_Next},
	LEX_L_BRACE = {.Brace_Block_Prev, .Ctx_Ident_Next},
	LEX_L_PAREN = {.Sig_Param_Prev, .Sig_Idle},
	LEX_MULTILINE_COMMENT = {.Comment},
	LEX_NUMBER_LITERAL = {.Expr_End},
	LEX_R_BRACE = {.Expr_End, .Brace_Block_Prev},
	LEX_R_BRACKET = {.Expr_End},
	LEX_R_PAREN = {.Expr_End, .Brace_Block_Prev, .Sig_Idle},
	LEX_REGEXP_LITERAL = {.Expr_End},
	LEX_SEMICOLON = {.Brace_Block_Prev},
	LEX_SPREAD = {.Sig_Param_Prev},
	LEX_STRING_LITERAL = {.Expr_End, .Ctx_Ident_Next},
	LEX_NON_NULL = {.Expr_End},
	LEX_BIGINT_LITERAL = {.Expr_End},
	LEX_KEYWORD_CASE = {.Tsrx_Directive},
	LEX_KEYWORD_CATCH = {.Sig_Idle, .Tsrx_Directive},
	LEX_KEYWORD_DEFAULT = {.Tsrx_Directive},
	LEX_KEYWORD_DO = {.Brace_Block_Prev},
	LEX_KEYWORD_ELSE = {.Brace_Block_Prev, .Tsrx_Directive},
	LEX_KEYWORD_FALSE = {.Expr_End},
	LEX_KEYWORD_FINALLY = {.Brace_Block_Prev},
	LEX_KEYWORD_FOR = {.Tok_Ctrl_Paren_Prev, .Tsrx_Directive},
	LEX_KEYWORD_FUNCTION = {.Sig_Idle},
	LEX_KEYWORD_IF = {.Tok_Ctrl_Paren_Prev, .Tsrx_Directive},
	LEX_KEYWORD_NULL = {.Expr_End},
	LEX_KEYWORD_SUPER = {.Expr_End},
	LEX_KEYWORD_SWITCH = {.Tsrx_Directive},
	LEX_KEYWORD_THIS = {.Expr_End, .Ctx_Ident_Next},
	LEX_KEYWORD_TRUE = {.Expr_End},
	LEX_KEYWORD_TRY = {.Brace_Block_Prev, .Tsrx_Directive},
	LEX_KEYWORD_WHILE = {.Tok_Ctrl_Paren_Prev},
	LEX_KEYWORD_WITH = {.Tok_Ctrl_Paren_Prev},
	LEX_KEYWORD_PRIVATE = {.Sig_Param_Prev},
	LEX_KEYWORD_PROTECTED = {.Sig_Param_Prev},
	LEX_KEYWORD_PUBLIC = {.Sig_Param_Prev},
	LEX_KEYWORD_STATIC = {.Brace_Block_Prev},
	LEX_CTXWORD_AS = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_ASYNC = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_AWAIT = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_FROM = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_GET = {.Expr_End, .Sig_Idle, .Ctx_Ident_Next},
	LEX_CTXWORD_OF = {.Expr_End},
	LEX_CTXWORD_SET = {.Expr_End, .Sig_Idle, .Ctx_Ident_Next},
	LEX_CTXWORD_ABSTRACT = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_DECLARE = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_INFER = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_IS = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_KEYOF = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_NAMESPACE = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_OVERRIDE = {.Expr_End, .Sig_Param_Prev, .Ctx_Ident_Next},
	LEX_CTXWORD_READONLY = {.Expr_End, .Sig_Param_Prev, .Ctx_Ident_Next},
	LEX_CTXWORD_SATISFIES = {.Expr_End, .Ctx_Ident_Next},
	LEX_CTXWORD_TYPE = {.Expr_End, .Ctx_Ident_Next},
}

lex_is :: #force_inline proc(lex: u32, flag: Lex_Flag) -> bool {
	return flag in LEX_FLAGS[lex]
}

ecma_words := Keyword_Table{groups = {
	{LEX_KEYWORD_BREAK, "break"},
	{LEX_KEYWORD_CASE, "case"},
	{LEX_KEYWORD_CATCH, "catch"},
	{LEX_KEYWORD_CLASS, "class"},
	{LEX_KEYWORD_CONST, "const"},
	{LEX_KEYWORD_CONTINUE, "continue"},
	{LEX_KEYWORD_DEBUGGER, "debugger"},
	{LEX_KEYWORD_DEFAULT, "default"},
	{LEX_KEYWORD_DELETE, "delete"},
	{LEX_KEYWORD_DO, "do"},
	{LEX_KEYWORD_ELSE, "else"},
	{LEX_KEYWORD_ENUM, "enum"},
	{LEX_KEYWORD_EXPORT, "export"},
	{LEX_KEYWORD_EXTENDS, "extends"},
	{LEX_KEYWORD_FALSE, "false"},
	{LEX_KEYWORD_FINALLY, "finally"},
	{LEX_KEYWORD_FOR, "for"},
	{LEX_KEYWORD_FUNCTION, "function"},
	{LEX_KEYWORD_IF, "if"},
	{LEX_KEYWORD_IMPORT, "import"},
	{LEX_KEYWORD_IN, "in"},
	{LEX_KEYWORD_INSTANCEOF, "instanceof"},
	{LEX_KEYWORD_NEW, "new"},
	{LEX_KEYWORD_NULL, "null"},
	{LEX_KEYWORD_RETURN, "return"},
	{LEX_KEYWORD_SUPER, "super"},
	{LEX_KEYWORD_SWITCH, "switch"},
	{LEX_KEYWORD_THIS, "this"},
	{LEX_KEYWORD_THROW, "throw"},
	{LEX_KEYWORD_TRUE, "true"},
	{LEX_KEYWORD_TRY, "try"},
	{LEX_KEYWORD_TYPEOF, "typeof"},
	{LEX_KEYWORD_VAR, "var"},
	{LEX_KEYWORD_VOID, "void"},
	{LEX_KEYWORD_WHILE, "while"},
	{LEX_KEYWORD_WITH, "with"},
	{LEX_KEYWORD_IMPLEMENTS, "implements"},
	{LEX_KEYWORD_INTERFACE, "interface"},
	{LEX_KEYWORD_LET, "let"},
	{LEX_KEYWORD_PACKAGE, "package"},
	{LEX_KEYWORD_PRIVATE, "private"},
	{LEX_KEYWORD_PROTECTED, "protected"},
	{LEX_KEYWORD_PUBLIC, "public"},
	{LEX_KEYWORD_STATIC, "static"},
	{LEX_KEYWORD_YIELD, "yield"},
	{LEX_CTXWORD_AS, "as"},
	{LEX_CTXWORD_ASYNC, "async"},
	{LEX_CTXWORD_AWAIT, "await"},
	{LEX_CTXWORD_FROM, "from"},
	{LEX_CTXWORD_GET, "get"},
	{LEX_CTXWORD_OF, "of"},
	{LEX_CTXWORD_SET, "set"},
	{LEX_CTXWORD_ABSTRACT, "abstract"},
	{LEX_CTXWORD_DECLARE, "declare"},
	{LEX_CTXWORD_INFER, "infer"},
	{LEX_CTXWORD_IS, "is"},
	{LEX_CTXWORD_KEYOF, "keyof"},
	{LEX_CTXWORD_NAMESPACE, "namespace"},
	{LEX_CTXWORD_OVERRIDE, "override"},
	{LEX_CTXWORD_READONLY, "readonly"},
	{LEX_CTXWORD_SATISFIES, "satisfies"},
	{LEX_CTXWORD_TYPE, "type"},
}}

@(init, private = "file")
ecma_words_init :: proc "contextless" () {
	keyword_table_init(&ecma_words)
}

// The keyword or contextual word at [start, end), or LEX_INVALID.
is_keyword :: proc(h: ^Lexer, start, end: u32) -> u32 {
	word := keyword_value(h, &ecma_words, start, end)
	return LEX_INVALID if word == NONE else word
}

ecma_has_type_script :: proc(h: ^Lexer) -> bool {
	return (h.ecma_features & 1) != 0
}

ecma_has_jsx :: proc(h: ^Lexer) -> bool {
	return (h.ecma_features & 2) != 0
}

ecma_has_tsrx :: proc(h: ^Lexer) -> bool {
	return (h.ecma_features & 4) != 0
}

ecma_has_glimmer :: proc(h: ^Lexer) -> bool {
	return (h.ecma_features & 8) != 0
}

// bracket-kind stack (regexp-vs-division bookkeeping)
brk_push :: proc(h: ^Lexer, k: bool) {
	if h.brk_sp < 1024 {
		h.js_bracket_stack[h.brk_sp] = u8(u32(k))
	}
	h.brk_sp += 1
}

// kind of the innermost open bracket - 1 for a control paren or a block,
// 0 for an object or call - or 0 with none open. The kind is bit 0 of the
// stack byte; bits 1-7 count open ternaries.
brk_top_kind :: proc(h: ^Lexer) -> bool {
	if h.brk_sp == 0 || h.brk_sp > 1024 {
		return false
	}
	return (u32(h.js_bracket_stack[h.brk_sp - 1]) & 1) != 0
}

brk_pop :: proc(h: ^Lexer) {
	h.rx_closer = false
	if h.brk_sp == 0 {
		return
	}
	h.brk_sp -= 1
	if h.brk_sp < 1024 {
		h.rx_closer = (u32(h.js_bracket_stack[h.brk_sp]) & 1) != 0
	}
}

// Open ternaries (`?` still waiting for its `:`) at the innermost bracket
// level, so a `:` inside nested brackets or an object literal is not
// mistaken for the one that closes an outer ternary.
ternary_count :: proc(h: ^Lexer) -> u32 {
	if h.brk_sp == 0 {
		return h.ternary_top
	}
	if h.brk_sp > 1024 {
		return 0
	}
	return u32(h.js_bracket_stack[h.brk_sp - 1]) >> 1
}

// Set the innermost level's open-ternary count, saturating at 127.
ternary_set :: proc(h: ^Lexer, n: u32) {
	n := n
	if n > 127 {
		n = 127
	}
	if h.brk_sp == 0 {
		h.ternary_top = n
		return
	}
	if h.brk_sp > 1024 {
		return
	}
	at := h.brk_sp - 1
	h.js_bracket_stack[at] = u8((u32(h.js_bracket_stack[at]) & 1) | (n << 1))
}

// byte at `p`, or 0 at/past `h.end` - safe lookahead for multibyte tokens.
// the load itself is always in-bounds (input buffer + 16 bytes of slack).
tsx_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// byte length of the UTF-8 character starting with `c` (0 = invalid lead)
utf8_bits :: proc(c: u32) -> u32 {
	if c - 194 <= 50 {
		return leading_zeros(~c << 24)
	}
	return 0
}

// consume identifier-continuation characters from `h.ptr`, 16 bytes per step.
// wide loads may pass `h.end` (the buffer always extends, and the NUL sentinel
// at `h.eof` is never an identifier byte, so the scan terminates); the cursor is
// clamped back to `h.end` before returning.
scan_ident_tail :: proc(h: ^Lexer) {
	for {
		for {
			w := load128(h, h.ptr)
			b := vec_or(w, splat(' '))
			pass := vec_or(vec_le(vec_sub(b, splat('a')), splat(25)),
				vec_or(vec_le(vec_sub(w, splat('0')), splat('\t')), vec_or(vec_eq(w, splat('_')), vec_eq(w, splat('$')))))
			mask := bitmask(pass) ~ 65535
			if mask == 0 {
				h.ptr += 16
				continue
			}
			h.ptr += trailing_zeros(mask)
			break
		}
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		// non-ASCII identifier-continuation character?
		if c < 128 {
			break
		}
		bits := utf8_bits(c)
		if bits == 0 {
			break
		}
		if !is_id_continue(h, h.ptr, bits) {
			break
		}
		h.ptr += bits
	}
	if h.ptr > h.end {
		h.ptr = h.end
	}
}

// numeric tail; the first digit or leading dot is already consumed
scan_number :: proc(h: ^Lexer, seen_dot: bool) -> u32 {
	seen_dot := seen_dot
	prev_c: u32
	// 0x / 0X prefix: `e` is a digit there, never an exponent
	hex := byte_at(h, h.lhs) == '0' && (tsx_byte(h, h.lhs + 1) | ' ') == 'x'
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		consume: {
			if is_digit(c) {
				break consume
			}
			if is_letter(c) {
				seen_dot = true
				break consume
			}
			if c == '_' {
				break consume
			}
			// +/- directly after a decimal exponent e/E
			if (c == '+' || c == '-') && !hex && (prev_c | 32) == 'e' {
				break consume
			}
			// a single `.`, so `1..toString` lexes as `1.` `.` `toString`
			if c == '.' && !seen_dot {
				seen_dot = true
				break consume
			}
			break
		}
		prev_c = c
		h.ptr += 1
	}
	return LEX_NUMBER_LITERAL
}

// quoted string body; `h.ptr` is just past the opening quote or at the start of
// a resumed chunk. `h.end`-clamped 16-byte scan.
scan_string_body :: proc(h: ^Lexer, quote: u32) -> u32 {
	for {
		// hop to the next quote, backslash, or line break, 16 bytes per step
		h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, true)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			return LEX_STRING_LITERAL
		}
		// a raw line break: unterminated, left unconsumed
		if is_newline(c) {
			// past a `\` line continuation it stays a string literal, as when a
			// line-fed chunk ends after the continuation
			if lex_find_either(h, h.lhs, '\n', '\r') >= h.ptr {
				break
			}
			return LEX_STRING_LITERAL
		}
		// backslash escape: two bytes, `\ CR LF` line continuation three
		if tsx_byte(h, h.ptr + 1) == '\r' && tsx_byte(h, h.ptr + 2) == '\n' {
			h.ptr += 1
		}
		h.ptr += 2
		if h.ptr > h.end {
			h.ptr = h.end
		}
	}
	return LEX_INVALID
}

scan_string :: proc(h: ^Lexer, quote: u32) -> u32 {
	h.ptr += 1
	return scan_string_body(h, quote)
}

// template characters; `h.ptr` is just past the opening ` or the resuming }.
// returns backtick for a complete/tail part, dollar_brace when a `${`
// substitution opens, invalid when `h.end` cuts the template short.
scan_template_body :: proc(h: ^Lexer) -> u32 {
	for {
		h.ptr = scan_find3(h, h.ptr, '`', '$', '\\')
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == '`' {
			h.ptr += 1
			return LEX_BACKTICK
		}
		if c == '$' && tsx_byte(h, h.ptr + 1) == '{' {
			if h.js_template_lex_sp >= 256 {
				// template stack full: treat the `${` as plain characters
				h.ptr += 2
				continue
			}
			h.js_template_bracket_stack[h.js_template_lex_sp] = h.brace_depth
			h.js_template_lex_sp += 1
			h.ptr += 2
			return LEX_DOLLAR_BRACE
		}
		if c == '\\' {
			h.ptr += 2
			if h.ptr > h.end {
				h.ptr = h.end
			}
			continue
		}
		// a bare `$`
		h.ptr += 1
	}
	return LEX_INVALID
}

scan_regexp :: proc(h: ^Lexer) -> u32 {
	in_class: bool
	h.ptr += 1
	bail: {
		for {
			if h.ptr >= h.end {
				break bail
			}
			c := byte_at(h, h.ptr)
			// a raw line break: unterminated, left unconsumed
			if is_newline(c) {
				break bail
			}
			if c == '\\' {
				h.ptr += 1
				// a backslash cannot escape a line break: unterminated
				c = tsx_byte(h, h.ptr)
				if is_newline(c) {
					break bail
				}
				if h.ptr < h.end {
					h.ptr += 1
				}
				continue
			}
			if c - '[' <= 2 {
				in_class = c == '['
			}
			if c == '/' && !in_class {
				h.ptr += 1
				break
			}
			h.ptr += 1
		}
		// flags
		for h.ptr < h.end {
			if !is_letter(byte_at(h, h.ptr)) {
				break
			}
			h.ptr += 1
		}
		return LEX_REGEXP_LITERAL
	}
	return LEX_INVALID
}

// whether `/` after token `t` starts a regexp (1) or divides (0)
rx_allowed_after :: proc(h: ^Lexer, t: u32) -> bool {
	// a `/` on a new line after the module specifier of an import/export
	// declaration: the statement is complete, so it starts a regexp
	if t == LEX_STRING_LITERAL {
		return h.nl_before && after_module_specifier(h)
	}
	// `if (a) /re/` is a regexp, `f(a) / 2` a division; `{ } /re/` closes a
	// block, `x = {} / 2` an object - the bracket-kind stack recorded which
	if t == LEX_R_PAREN {
		return h.rx_closer
	}
	if t == LEX_R_BRACE {
		return h.rx_closer
	}
	// contextual keywords are plain identifiers, except the two operators
	if t - LEX_CTXWORD_AS <= LEX_CTXWORD_TYPE - LEX_CTXWORD_AS {
		return t == LEX_CTXWORD_AWAIT || t == LEX_CTXWORD_OF && brk_top_kind(h) && lex_is(h.prev_lto, .Expr_End)
	}
	if t == LEX_AT_IDENTIFIER {
		return true
	}
	if lex_is(t, .Expr_End) {
		return false
	}
	if t == LEX_PLUS_PLUS || t == LEX_MINUS_MINUS {
		return false
	}
	return true
}

js_line_end :: proc(h: ^Lexer) {
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, 226, false, true)
		if h.ptr + 3 > h.end {
			return
		}
		if byte_at(h, h.ptr) != 226 {
			return
		}
		if (load32(h, h.ptr) & 0x00feffff) == 0x00a880e2 {
			return
		}
		h.ptr += 3
	}
}

regexp_allowed :: proc(h: ^Lexer) -> bool {
	return rx_allowed_after(h, h.lto)
}

// can a `<` after token `t` open a JSX element? same operand-position logic
// as the regexp choice, minus the module-specifier corner
jsx_can_start :: proc(h: ^Lexer, t: u32) -> bool {
	if t == LEX_STRING_LITERAL {
		return false
	}
	// An optional method's `?` introduces type parameters, not JSX. Beyond
	// the tracked bracket depth the count is unknown, so assume a ternary.
	if t == LEX_QUESTION_MARK {
		if ternary_count(h) == 0 && h.brk_sp <= 1024 {
			return false
		}
	}
	return rx_allowed_after(h, t)
}

// is the string literal in `h.lto` the module specifier of an import/export?
after_module_specifier :: proc(h: ^Lexer) -> bool {
	t := h.prev_lto
	return t == LEX_CTXWORD_FROM || t == LEX_KEYWORD_IMPORT || t == LEX_KEYWORD_EXPORT
}

// `(` right after if/while/for/with opens a control-flow head
paren_is_ctrl :: proc(h: ^Lexer) -> bool {
	return lex_is(h.lto, .Tok_Ctrl_Paren_Prev)
}

// does the `{` about to be scanned open a block (1) or an object (0)?
brace_is_block :: proc(h: ^Lexer) -> bool {
	if !regexp_allowed(h) {
		return true
	}
	return lex_is(h.lto, .Brace_Block_Prev)
}

scan_token :: proc(h: ^Lexer) -> u32 {
	c, kw, take: u32
	h.nl_before = false
	if h.tsx_streaming {
		h.nl_before = h.tsx_stream_nl
		h.tsx_stream_nl = false
	}
	// skip whitespace (ASCII + NBSP, LS, PS, BOM), bounded by `h.end`
	for h.ptr < h.end {
		c = byte_at(h, h.ptr)
		// fast path: printable ASCII except space is never whitespace
		if c - 33 <= 93 {
			break
		}
		if is_space(c) {
			if is_newline(c) {
				h.nl_before = true
			}
			h.ptr += 1
			// indentation: skip 8 spaces at a time, clamped to `h.end`
			for h.ptr + 8 <= h.end {
				if !match_at(h, h.ptr, "        ") {
					break
				}
				h.ptr += 8
			}
			continue
		}
		// U+00A0 no-break space
		if c == 194 && tsx_byte(h, h.ptr + 1) == 160 {
			h.ptr += 2
			continue
		}
		// U+2028 / U+2029 line separators
		if (load32(h, h.ptr) & 0x00feffff) == 0x00a880e2 && h.ptr + 3 <= h.end {
			h.nl_before = true
			h.ptr += 3
			continue
		}
		// U+FEFF byte order mark
		if match_at(h, h.ptr, "\xef\xbb\xbf") && h.ptr + 3 <= h.end {
			h.ptr += 3
		} else {
			break
		}
	}
	h.lhs = h.ptr
	if h.ptr >= h.end {
		if h.tsx_streaming {
			h.tsx_stream_nl = h.nl_before
		}
		return LEX_EOF
	}
	c = byte_at(h, h.ptr)
	// identifier / keyword
	if is_letter(c) || c == '_' || c == '$' {
		h.ptr += 1
		scan_ident_tail(h)
		// after `.` / `?.` an IdentifierName is never a keyword
		if h.lto == LEX_DOT || h.lto == LEX_QUESTION_MARK_DOT {
			return LEX_IDENTIFIER
		}
		kw = is_keyword(h, h.lhs, h.ptr)
		if kw == LEX_INVALID {
			// TSRX declaration words live outside the keyword table
			if ecma_has_tsrx(h) {
				return tsrx_word_kind(h, h.lhs, h.ptr)
			}
			return LEX_IDENTIFIER
		}
		if !ecma_has_type_script(h) && kw >= LEX_CTXWORD_ABSTRACT {
			return LEX_IDENTIFIER
		}
		// a reserved word as a key is a name; a switch keeps its `default:`
		c = tsx_byte(h, h.ptr)
		if c == '?' {
			c = tsx_byte(h, h.ptr + 1)
		}
		if c == ':' {
			if (h.lto == LEX_L_BRACE || h.lto == LEX_COMMA ||
				h.lto == LEX_SEMICOLON && ecma_has_type_script(h)) && (kw != LEX_KEYWORD_DEFAULT || !brk_top_kind(h)) {
				return LEX_IDENTIFIER
			}
		}
		return kw
	}
	// number
	if is_digit(c) {
		h.ptr += 1
		return scan_number(h, false)
	}
	c2 := tsx_byte(h, h.ptr + 1)
	take_done: {
		family: {
			switch c {
			case '(':
				brk_push(h, paren_is_ctrl(h))
				take = (LEX_L_PAREN << 3) | 1
				break take_done
			case ')', ']':
				brk_pop(h)
				take = (LEX_R_PAREN << 3) | 1 if c == ')' else (LEX_R_BRACKET << 3) | 1
				break take_done
			case '.':
				if c2 == '.' && tsx_byte(h, h.ptr + 2) == '.' {
					take = (LEX_SPREAD << 3) | 3
					break take_done
				}
				if is_digit(c2) {
					h.ptr += 1
					return scan_number(h, true)
				}
				take = (LEX_DOT << 3) | 1
				break take_done
			case ';':
				// a statement end drops any `?` left without its `:`
				ternary_set(h, 0)
				take = (LEX_SEMICOLON << 3) | 1
				break take_done
			case ',':
				take = (LEX_COMMA << 3) | 1
				break take_done
			case ':':
				// the innermost open ternary, if any, closes here
				kw = ternary_count(h)
				if kw != 0 {
					ternary_set(h, kw - 1)
					take = (LEX_TERNARY_COLON << 3) | 1
					break take_done
				}
				take = (LEX_COLON << 3) | 1
				break take_done
			case '{':
				brk_push(h, brace_is_block(h))
				h.brace_depth += 1
				take = (LEX_L_BRACE << 3) | 1
				break take_done
			case '}':
				// does this `}` resume a template literal?
				if h.js_template_lex_sp > 0 && h.brace_depth == h.js_template_bracket_stack[h.js_template_lex_sp - 1] {
					h.js_template_lex_sp -= 1
					h.ptr += 1
					return scan_template_body(h)
				}
				brk_pop(h)
				h.brace_depth -= 1
				take = (LEX_R_BRACE << 3) | 1
				break take_done
			case '=':
				if c2 == '>' {
					take = (LEX_FUNCTION_ARROW << 3) | 2
					break take_done
				}
				take = (LEX_EQUAL << 3) | 6
				break family
			case '/':
				if c2 == '/' {
					h.ptr += 2
					js_line_end(h)
					return LEX_COMMENT
				}
				if c2 == '*' {
					h.ptr += 2
					scan_block_comment_end(h)
					return LEX_MULTILINE_COMMENT
				}
				if regexp_allowed(h) {
					return scan_regexp(h)
				}
				take = (LEX_SLASH << 3) | 1
				break family
			case '&':
				take = (LEX_AMPERSAND << 3) | 7
				break family
			case '!':
				if c2 == '=' {
					if tsx_byte(h, h.ptr + 2) == '=' {
						take = (LEX_BANG_EQUAL_EQUAL << 3) | 3
						break take_done
					}
					take = (LEX_BANG_EQUAL << 3) | 2
					break take_done
				}
				if ecma_has_type_script(h) && !h.nl_before {
					if !regexp_allowed(h) {
						take = (LEX_NON_NULL << 3) | 1
						break take_done
					}
				}
				take = (LEX_BANG << 3) | 1
				break take_done
			case '|':
				take = (LEX_PIPE << 3) | 7
				break family
			case '?':
				// `?.3` is ternary + number, not optional chaining: it takes the
				// lone `?` path below
				if c2 == '.' {
					if !is_digit(tsx_byte(h, h.ptr + 2)) {
						take = (LEX_QUESTION_MARK_DOT << 3) | 2
						break take_done
					}
				}
				// A lone `?` opens a ternary unless it marks an optional member or
				// parameter: the same line then continues with `:`, `)`, `,`, `=`,
				// `;`, `]`, or `}`, or in TypeScript a `(` or `<` follows with no
				// space, as in `m?()` and `m?<T>()`. `??` and `??=` are not
				// ternaries.
				if c2 != '?' {
					if !ecma_has_type_script(h) || c2 != '(' && c2 != '<' {
						// first non-blank byte after a `?` on its line
						after := tsx_byte(h, lex_skip_space_at(h, h.ptr + 1))
						if !in_set(after, {')', ',', ':', ';', '=', ']', '}'}) {
							ternary_set(h, ternary_count(h) + 1)
						}
					}
				}
				take = (LEX_QUESTION_MARK << 3) | 6
				break family
			case '[':
				brk_push(h, false)
				take = (LEX_L_BRACKET << 3) | 1
				break take_done
			case '"':
				return scan_string(h, '"')
			case '\'':
				return scan_string(h, '\'')
			case '<':
				// a TSRX `<script>` body ends at `</script`: report it as eof so
				// the pipeline emits the close tag before the input end
				if ecma_has_tsrx(h) {
					if jsx_top_mode(h) == 5 && tsrx_raw_close(h, h.ptr, 1) {
						return LEX_EOF
					}
				}
				take = (LEX_L_ANGLE << 3) | 7
				break family
			case '>':
				if c2 == '>' {
					if tsx_byte(h, h.ptr + 2) == '>' {
						if tsx_byte(h, h.ptr + 3) == '=' {
							take = (LEX_R_UNSIGNED_SHIFT_EQUAL << 3) | 4
							break take_done
						}
						take = (LEX_R_UNSIGNED_SHIFT << 3) | 3
						break take_done
					}
				}
				take = (LEX_R_ANGLE << 3) | 7
				break family
			case '+':
				take = (LEX_PLUS << 3) | 3
				break family
			case '-':
				take = (LEX_MINUS << 3) | 3
				break family
			case '*':
				take = (LEX_ASTERISK << 3) | 7
				break family
			case '%':
				take = (LEX_PERCENT << 3) | 1
				break family
			case '^':
				take = (LEX_CARET << 3) | 1
				break family
			case '~':
				take = (LEX_TILDE << 3) | 1
				break take_done
			case '`':
				h.ptr += 1
				return scan_template_body(h)
			case '@':
				// TSRX `@{` opens a statement container: one two-byte l_brace
				// token, a block for the bracket stack
				if ecma_has_tsrx(h) && c2 == '{' {
					brk_push(h, true)
					h.brace_depth += 1
					take = (LEX_L_BRACE << 3) | 2
					break take_done
				}
				h.ptr += 1
				scan_ident_tail(h)
				// TSRX `@if` and the other directive heads act as the keyword they
				// name, `@` included; other `@words` stay decorators
				if ecma_has_tsrx(h) {
					kw = tsrx_directive_kind(h, h.lhs + 1, h.ptr)
					if kw != LEX_INVALID {
						return kw
					}
				}
				return LEX_AT_IDENTIFIER
			case '#':
				// #! shebang, only at the very beginning of the scan
				if h.ptr == h.source_start && c2 == '!' {
					h.ptr += 2
					js_line_end(h)
					return LEX_HASH_BANG
				}
				h.ptr += 1
				scan_ident_tail(h)
				return LEX_HASH_IDENTIFIER
			}
			// non-ASCII identifier start
			if c >= 128 {
				bits := utf8_bits(c)
				if bits != 0 && is_id_start(h, h.ptr, bits) {
					h.ptr += bits
					scan_ident_tail(h)
					return LEX_IDENTIFIER
				}
				// unrecognized: consume the whole (possibly multibyte) character so the
				// scan always advances and never splits a code point across tokens
				h.ptr += (bits if bits != 0 else 1)
				if h.ptr > h.end {
					h.ptr = h.end
				}
				return LEX_INVALID
			}
			// unrecognized ASCII byte: consume it
			h.ptr += 1
			return LEX_INVALID
		}
		// the operator family tail: `XX=`, `XX`, `X=`, or the plain `X`
		kw = take & ~u32(7)
		if c2 == c {
			if (take & 2) != 0 {
				if (take & 4) != 0 {
					if tsx_byte(h, h.ptr + 2) == '=' {
						take = kw - 21
						break take_done
					}
				}
				take = kw - 14
				break take_done
			}
		}
		if (take & 1) != 0 && c2 == '=' {
			take = kw - 6
			break take_done
		}
		take = kw | 1
	}
	h.ptr += (take & 7)
	return take >> 3
}

// read the next token; its byte range is [`h.lhs`, `h.rhs`). comments do not
// update `h.lto` so the regexp/division decision sees through them.
next_token :: proc(h: ^Lexer) -> u32 {
	t := scan_token(h)
	h.rhs = h.ptr
	if h.ptr == h.end {
		if t == LEX_INVALID {
			// a cut template (from its backtick or a resuming `}`) or string
			c := byte_at(h, h.lhs)
			if h.tsx_streaming {
				h.tsx_stream_mode = 1 if c == '`' ||
					c == '}' else (4 if c == '"' else (5 if c == '\'' else h.tsx_stream_mode))
			}
			// a quoted string cut by `h.end` is a string literal, so `from` before
			// it reads the same whether a chunk or the input ends there
			if c == '"' || c == '\'' {
				t = LEX_STRING_LITERAL
			}
		}
		if h.tsx_streaming && t == LEX_MULTILINE_COMMENT {
			if block_comment_open(h, h.lhs, h.rhs) {
				h.tsx_stream_mode = 3 if is_doc_comment(h, h.lhs, h.rhs) else 2
			}
		}
	}
	if !lex_is(t, .Comment) && t != LEX_EOF && h.tsx_stream_mode == 0 {
		h.prev_lto = h.lto
		h.lto = t
	}
	return t
}

// Find the byte after the `}` matching `{` at `from`, then restore `h.ptr`.
// Return `h.end` for unfinished expressions. If `from` is not `{`, return
// the next byte. When `from` < `h.end`, the result must advance past `from`
// so MDX tag scans always progress.
//
// Use the token scanner with JSX enabled and `h.jsx_mute` set.
// Otherwise `</li>` inside `{items.map((i) => <li>{i}</li>)}` can appear
// to start a regex and hide the closing brace.
// Use `hl_tsx_expression` to highlight an expression while finding its end.
tsx_expression_end :: proc(h: ^Lexer, from, body: u32) -> u32 {
	to: u32
	if from >= h.end {
		return h.end
	}
	save := h.ptr
	h.ecma_features = 3
	h.ptr = from
	h.source_start = from
	h.lto = LEX_EOF
	h.prev_lto = LEX_EOF
	h.prev_tok = LEX_EOF
	h.nl_before = false
	h.brace_depth = 0
	h.js_template_lex_sp = 0
	h.brk_sp = 0
	h.rx_closer = false
	h.ternary_top = 0
	h.jsx_sp = 0
	h.jsx_mute = true
	sig_reset(h)
	if next_token(h) != LEX_L_BRACE {
		to = from + 1
	} else {
		for {
			// jsx TAG/CONTENT modes scan bytes, not tokens (see `hl_ecma_impl`)
			m := jsx_top_mode(h)
			if m != 0 && m != 3 {
				if h.ptr >= h.end {
					to = h.end
					break
				}
				jsx_run_bytes(h, m)
				continue
			}
			t := next_token(h)
			if t == LEX_EOF {
				to = h.end
				break
			}
			if t == LEX_R_BRACE {
				// a `}` closing a jsx expression container resumes markup
				if m == 3 {
					if i32(h.brace_depth) <= i32(h.jsx_stack[jsx_top_slot(h) + 1]) {
						jsx_pop(h)
						continue
					}
				}
				if m == 0 && h.brace_depth == 0 {
					to = h.rhs
					break
				}
			}
			// a `<` in operand position with a tag-like shape opens jsx;
			// nested ifs, so the shape checks run only on a `<`
			if t == LEX_L_ANGLE && jsx_can_start(h, h.prev_tok) && jsx_validate(h, h.rhs) {
				h.ptr = h.rhs
				jsx_push(h, 1, jsx_emit_name(h))
				continue
			}
			// comments are transparent to prev, as in the lexer
			if !lex_is(t, .Comment) {
				h.prev_tok = t
			}
		}
	}
	h.jsx_mute = false
	h.ptr = save
	return to
}

// Emit [`from`,`to`) as `hl` with separate string.escape spans.
// Include only the available hex digits after `\u` or `\x`, and braces
// for `\u{...}`. Short escapes must not consume the following byte.
// Keep escaped UTF-8 characters whole.
emit_escaped :: proc(h: ^Lexer, hl, from, to: u32) {
	from := from
	seg := from
	for {
		// hop to the next backslash, 16 bytes per step
		from = scan_find_special(h, from, to, '\\', false, false)
		if from >= to {
			break
		}
		emit(h, hl, seg, from)
		c := tsx_byte(h, from + 1)
		e: u32
		if c == 'u' {
			if tsx_byte(h, from + 2) == '{' {
				e = scan_hex_run(h, from + 3, 16)
				if e < to && byte_at(h, e) == '}' {
					e += 1
				}
			} else {
				e = scan_hex_run(h, from + 2, 4)
			}
		} else if c == 'x' {
			e = scan_hex_run(h, from + 2, 2)
		} else {
			e = from + 2
		}
		e = utf8_span_end(h, e, to)
		emit(h, TOKEN_STRING_ESCAPE, from, e)
		from = e
		seg = e
	}
	emit(h, hl, seg, to)
}

// the first byte at or after `p` that is not a space or tab, or `rhs`
blanks_end :: proc(h: ^Lexer, p, rhs: u32) -> u32 {
	p := p
	for p < rhs {
		c := byte_at(h, p)
		if !is_blank(c) {
			break
		}
		p += 1
	}
	return p
}

// Choose a template's embedded language from the pending marker.
// Do not embed while a metadata key still needs its colon.
// For Angular `template:`, require `<`, `@`, or `{` at the start of the
// backtick's line content, or an empty remainder. Text such as `%s | Site`
// stays a string. Restrict lookahead to this line for streaming consistency.
js_template_open_state :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	m := h.js_template_marker
	if (m & 0x40000000) != 0 {
		return 0
	}
	if i32(m) >= 0 {
		return m
	}
	p := blanks_end(h, lhs + 1, rhs)
	if p >= rhs {
		return m
	}
	c := byte_at(h, p)
	if in_set(c, {'\n', '\r', '<', '@', '{'}) {
		return m
	}
	return 0
}

// Emit a template token. Mark trailing `${` as punctuation.special.
// If `lead_brace` is set, mark leading `}` the same way.
// Marked templates use HTML or CSS. Others use strings with escape spans.
// Save embedded state across substitutions so nested templates cannot
// change the surrounding HTML/CSS state. Chunk continuations pass
// `lead_brace` = 0 because their first byte is template text.
emit_template :: proc(h: ^Lexer, lhs, rhs: u32, dollar_brace, lead_brace: bool, closed: u32) {
	p := lhs
	c := byte_at(h, lhs)
	if lead_brace {
		if c == '`' {
			h.js_template_state = js_template_open_state(h, lhs, rhs)
		} else if h.js_template_emit_sp != 0 {
			h.js_template_emit_sp -= 1
			h.js_template_state = h.js_template_fn[h.js_template_emit_sp]
		}
	}
	if lead_brace && c == '}' {
		p = lhs + 1
		emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, p)
	}
	e := rhs
	if dollar_brace {
		e = rhs - 2
		if e < p {
			e = p
		}
	}
	if h.js_template_state != 0 {
		if lead_brace && c == '`' {
			p = lhs + 1
			emit(h, TOKEN_STRING, lhs, p)
		}
		if i32(h.js_template_state) >= 256 {
			emit_css_template_body(h, p, e - closed)
		} else {
			emit_html_template_body(h, p, e - closed)
		}
		if closed != 0 {
			emit(h, TOKEN_STRING, e - 1, e)
		}
	} else {
		emit_escaped(h, TOKEN_STRING, p, e)
	}
	emit(h, TOKEN_PUNCTUATION_SPECIAL, e, rhs)
	if dollar_brace {
		if h.js_template_emit_sp < 256 {
			h.js_template_fn[h.js_template_emit_sp] = h.js_template_state
			h.js_template_emit_sp += 1
		}
	}
	if dollar_brace || closed != 0 {
		h.js_template_state = 0
	}
}

// the JSDoc tag word [`lhs`,`rhs`) - without the `@` - takes a name argument
// (`@param {t} name`). words longer than 8 bytes match nothing; shorter
// ones are masked to their length, so equality implies exact length too
is_param_tag :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	length := rhs - lhs
	if length > 8 {
		return false
	}
	w := load64(h, lhs)
	if length < 8 {
		w &= ((u64(1) << (u64(length << 3) & 63)) - 1)
	}
	return w == pack64("param") || w == pack64("arg") || w == pack64("argument") || w == pack64("prop") ||
		w == pack64("property") || w == pack64("template") || w == pack64("typedef") || w == pack64("callback")
}

// a JSDoc parameter path byte: identifier characters plus `.` for `opts.count`
doc_name_char :: proc(c: u32) -> bool {
	return is_letter(c) || is_digit(c) || in_set(c, {'$', '.', '_'})
}

doc_tag_boundary :: proc(c: u32) -> bool {
	return is_space(c) || in_set(c, {'(', '*', '{'})
}

// Highlight JSDoc tags inside a documentation comment.
// `@tag` is keyword.jsdoc. A balanced `{...}` group immediately after it
// on the same line is type.jsdoc with punctuation.bracket braces.
// After parameter-like tags, mark the next name path as variable.jsdoc.
// Other text, including malformed syntax, remains comment.doc.
// Bound every scan by `rhs`, the end of this token, rather than `h.end`.
emit_doc_comment_range :: proc(h: ^Lexer, lhs, rhs, skip: u32) {
	unbalanced_end: u32
	// start of the pending comment.doc run
	seg := lhs
	// scan cursor
	p := lhs + skip
	for {
		// find the next `@` - 16 bytes per step
		p = scan_find_special(h, p, rhs, '@', false, false)
		if p >= rhs {
			break
		}
		// a tag needs start-of-word context - whitespace, `*`, `{`, `(` -
		// so `user@host` in prose stays plain
		c: u32 = 32
		if p > lhs {
			c = byte_at(h, p - 1)
		}
		if !doc_tag_boundary(c) {
			p += 1
			continue
		}
		// tag end
		// ... and a letter after the `@`
		e := p + 1
		if e >= rhs {
			p = e
			continue
		}
		if !is_letter(byte_at(h, e)) {
			p = e
			continue
		}
		// tag body: letters and digits
		for {
			e += 1
			if e >= rhs {
				break
			}
			c = byte_at(h, e)
			if is_letter(c) {
				continue
			}
			if !is_digit(c) {
				break
			}
		}
		emit(h, TOKEN_COMMENT_DOC, seg, p)
		emit(h, TOKEN_KEYWORD_JSDOC, p, e)
		is_param := is_param_tag(h, p + 1, e)
		seg = e
		p = e
		q: u32
		b: u32
		// optional `{type}` after the tag
		no_type: {
			q = blanks_end(h, p, rhs)
			if q >= rhs {
				break no_type
			}
			if byte_at(h, q) != '{' {
				break no_type
			}
			// scan to the balanced `}` - an unclosed group, or one running
			// past the line, stays plain
			b = q + 1
			depth: u32 = 1
			for {
				if b >= rhs {
					unbalanced_end = b
					break no_type
				}
				c = byte_at(h, b)
				if in_set(c, {'\n', '\r'}) {
					unbalanced_end = b
					break no_type
				}
				// WARNING: after a failed scan, stop each retry at the next tag on that line.
				if b < unbalanced_end && c == '@' {
					if doc_tag_boundary(byte_at(h, b - 1)) {
						break no_type
					}
				}
				if c == '{' {
					depth += 1
				}
				if c == '}' {
					depth -= 1
				}
				b += 1
				if depth == 0 {
					break
				}
			}
			emit(h, TOKEN_COMMENT_DOC, seg, q)
			emit(h, TOKEN_PUNCTUATION_BRACKET, q, q + 1)
			emit(h, TOKEN_TYPE_JSDOC, q + 1, b - 1)
			emit(h, TOKEN_PUNCTUATION_BRACKET, b - 1, b)
			seg = b
			p = b
		}
		// the tag's name argument
		if is_param {
			no_name: {
				q = blanks_end(h, p, rhs)
				if q >= rhs {
					break no_name
				}
				if byte_at(h, q) == '[' {
					q += 1
				}
				b = q
				for b < rhs {
					if !doc_name_char(byte_at(h, b)) {
						break
					}
					b += 1
				}
				if b == q {
					break no_name
				}
				emit(h, TOKEN_COMMENT_DOC, seg, q)
				emit(h, TOKEN_VARIABLE_JSDOC, q, b)
				seg = b
				p = b
			}
		}
	}
	emit(h, TOKEN_COMMENT_DOC, seg, rhs)
}

emit_doc_comment :: proc(h: ^Lexer, lhs, rhs: u32) {
	emit_doc_comment_range(h, lhs, rhs, 3)
}

// does the block comment token [`lhs`,`rhs`) lack its closing `*/`? The
// shortest closed comment is `/**/`, so a bare `/*/` still counts as open
block_comment_open :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	return rhs - lhs < 4 || !match_at(h, rhs - 2, "*/")
}

// is the block comment token [`lhs`,`rhs`) a `/** ... */` doc comment? A
// third `*` marks one, except for the empty `/**/`. A comment still open at
// the token's end is judged by its opener alone, so a `/**` cut at a chunk
// boundary reads the same as the closed comment the whole-buffer run sees
is_doc_comment :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	return tsx_byte(h, lhs + 2) == '*' && (rhs - lhs > 4 || block_comment_open(h, lhs, rhs))
}

// Entry points compose with the shared pipeline in tsx.wat.
hl_js :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_JAVASCRIPT)
	hl_ecma(h, 0)
}

hl_js_stream :: proc(h: ^Lexer, reset: bool) {
	language_scope(h, LANGUAGE_JAVASCRIPT)
	hl_ecma_stream(h, 0, reset)
}
