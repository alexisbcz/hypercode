// Ported from pierre/packages/highlights/src/langs/ts.wat (Apache-2.0)
#+private
package highlights

// TypeScript-aware semantic classification shared by TS and TSX.
@(private = "file", rodata)
LEX_HL := [136]u8 {
	LEX_EOF = 253,
	LEX_INVALID = 253,
	LEX_AMPERSAND_AMPERSAND_EQUAL = u8(TOKEN_OPERATOR),
	LEX_AMPERSAND_AMPERSAND = u8(TOKEN_OPERATOR),
	LEX_AMPERSAND_EQUAL = u8(TOKEN_OPERATOR),
	LEX_AMPERSAND = u8(TOKEN_OPERATOR),
	LEX_ASTERISK_ASTERISK_EQUAL = u8(TOKEN_OPERATOR),
	LEX_ASTERISK_ASTERISK = u8(TOKEN_OPERATOR),
	LEX_ASTERISK_EQUAL = u8(TOKEN_OPERATOR),
	LEX_ASTERISK = u8(TOKEN_OPERATOR),
	LEX_AT_IDENTIFIER = u8(TOKEN_ATTRIBUTE),
	LEX_BACKTICK = 253,
	LEX_BANG_EQUAL_EQUAL = u8(TOKEN_OPERATOR),
	LEX_BANG_EQUAL = u8(TOKEN_OPERATOR),
	LEX_BANG = u8(TOKEN_OPERATOR),
	LEX_COLON = 254,
	LEX_COMMA = u8(TOKEN_PUNCTUATION_DELIMITER),
	LEX_COMMENT = 253,
	LEX_DOLLAR_BRACE = 253,
	LEX_DOT = u8(TOKEN_PUNCTUATION_DELIMITER),
	LEX_EQUAL_EQUAL_EQUAL = u8(TOKEN_OPERATOR),
	LEX_EQUAL_EQUAL = u8(TOKEN_OPERATOR),
	LEX_FUNCTION_ARROW = u8(TOKEN_OPERATOR),
	LEX_EQUAL = u8(TOKEN_OPERATOR),
	LEX_HASH_BANG = 253,
	LEX_HASH_IDENTIFIER = 254,
	LEX_IDENTIFIER = 255,
	LEX_L_BRACE = u8(TOKEN_PUNCTUATION_BRACKET),
	LEX_L_BRACKET = u8(TOKEN_PUNCTUATION_BRACKET),
	LEX_L_SHIFT_EQUAL = u8(TOKEN_OPERATOR),
	LEX_L_SHIFT = u8(TOKEN_OPERATOR),
	LEX_L_ANGLE_EQUAL = u8(TOKEN_OPERATOR),
	LEX_L_ANGLE = u8(TOKEN_OPERATOR),
	LEX_L_PAREN = u8(TOKEN_PUNCTUATION_BRACKET),
	LEX_MINUS_MINUS = u8(TOKEN_OPERATOR),
	LEX_MINUS_EQUAL = u8(TOKEN_OPERATOR),
	LEX_MINUS = u8(TOKEN_OPERATOR),
	LEX_MULTILINE_COMMENT = 253,
	LEX_NULLISH_EQUAL = u8(TOKEN_OPERATOR),
	LEX_NULLISH = u8(TOKEN_OPERATOR),
	LEX_QUESTION_MARK_DOT = u8(TOKEN_PUNCTUATION_DELIMITER),
	LEX_QUESTION_MARK = 254,
	LEX_NUMBER_LITERAL = u8(TOKEN_NUMBER),
	LEX_PIPE_PIPE_EQUAL = u8(TOKEN_OPERATOR),
	LEX_PIPE_PIPE = u8(TOKEN_OPERATOR),
	LEX_PIPE_EQUAL = u8(TOKEN_OPERATOR),
	LEX_PIPE = u8(TOKEN_OPERATOR),
	LEX_PLUS_PLUS = u8(TOKEN_OPERATOR),
	LEX_PLUS_EQUAL = u8(TOKEN_OPERATOR),
	LEX_PLUS = u8(TOKEN_OPERATOR),
	LEX_R_BRACE = u8(TOKEN_PUNCTUATION_BRACKET),
	LEX_R_BRACKET = u8(TOKEN_PUNCTUATION_BRACKET),
	LEX_R_SHIFT_EQUAL = u8(TOKEN_OPERATOR),
	LEX_R_SHIFT = u8(TOKEN_OPERATOR),
	LEX_R_ANGLE_EQUAL = u8(TOKEN_OPERATOR),
	LEX_R_ANGLE = u8(TOKEN_OPERATOR),
	LEX_R_PAREN = u8(TOKEN_PUNCTUATION_BRACKET),
	LEX_R_UNSIGNED_SHIFT = u8(TOKEN_OPERATOR),
	LEX_REGEXP_LITERAL = u8(TOKEN_STRING_REGEX),
	LEX_SEMICOLON = u8(TOKEN_PUNCTUATION_DELIMITER),
	LEX_SLASH_EQUAL = u8(TOKEN_OPERATOR),
	LEX_SLASH = u8(TOKEN_OPERATOR),
	LEX_SPREAD = u8(TOKEN_OPERATOR),
	LEX_STRING_LITERAL = 253,
	LEX_CARET_EQUAL = u8(TOKEN_OPERATOR),
	LEX_CARET = u8(TOKEN_OPERATOR),
	LEX_PERCENT_EQUAL = u8(TOKEN_OPERATOR),
	LEX_PERCENT = u8(TOKEN_OPERATOR),
	LEX_NON_NULL = u8(TOKEN_OPERATOR),
	LEX_BIGINT_LITERAL = u8(TOKEN_NUMBER),
	LEX_R_UNSIGNED_SHIFT_EQUAL = u8(TOKEN_OPERATOR),
	LEX_TILDE = u8(TOKEN_OPERATOR),
	LEX_YIELD_ASTERISK = u8(TOKEN_OPERATOR),
	LEX_KEYWORD_BREAK = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_CASE = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_CATCH = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_CLASS = u8(TOKEN_KEYWORD_DECLARATION),
	LEX_KEYWORD_CONST = u8(TOKEN_KEYWORD_DECLARATION),
	LEX_KEYWORD_CONTINUE = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_DEBUGGER = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_DEFAULT = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_DELETE = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_DO = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_ELSE = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_ENUM = u8(TOKEN_KEYWORD_DECLARATION),
	LEX_KEYWORD_EXPORT = u8(TOKEN_KEYWORD_IMPORT),
	LEX_KEYWORD_EXTENDS = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_FALSE = u8(TOKEN_BOOLEAN),
	LEX_KEYWORD_FINALLY = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_FOR = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_FUNCTION = u8(TOKEN_KEYWORD_DECLARATION),
	LEX_KEYWORD_IF = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_IMPORT = u8(TOKEN_KEYWORD_IMPORT),
	LEX_KEYWORD_IN = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_INSTANCEOF = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_NEW = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_NULL = u8(TOKEN_CONSTANT_BUILTIN),
	LEX_KEYWORD_RETURN = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_SUPER = u8(TOKEN_VARIABLE_SPECIAL),
	LEX_KEYWORD_SWITCH = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_THIS = u8(TOKEN_VARIABLE_SPECIAL),
	LEX_KEYWORD_THROW = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_TRUE = u8(TOKEN_BOOLEAN),
	LEX_KEYWORD_TRY = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_TYPEOF = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_VAR = u8(TOKEN_KEYWORD_DECLARATION),
	LEX_KEYWORD_VOID = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_WHILE = u8(TOKEN_KEYWORD_CONTROL),
	LEX_KEYWORD_WITH = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_IMPLEMENTS = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_INTERFACE = u8(TOKEN_KEYWORD_DECLARATION),
	LEX_KEYWORD_LET = u8(TOKEN_KEYWORD_DECLARATION),
	LEX_KEYWORD_PACKAGE = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_PRIVATE = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_PROTECTED = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_PUBLIC = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_STATIC = u8(TOKEN_KEYWORD),
	LEX_KEYWORD_YIELD = u8(TOKEN_KEYWORD_CONTROL),
	LEX_CTXWORD_AS = 255,
	LEX_CTXWORD_ASYNC = 255,
	LEX_CTXWORD_AWAIT = 255,
	LEX_CTXWORD_FROM = 255,
	LEX_CTXWORD_GET = 255,
	LEX_CTXWORD_OF = 255,
	LEX_CTXWORD_SET = 255,
	LEX_CTXWORD_ABSTRACT = 255,
	LEX_CTXWORD_DECLARE = 255,
	LEX_CTXWORD_INFER = 255,
	LEX_CTXWORD_IS = 255,
	LEX_CTXWORD_KEYOF = 255,
	LEX_CTXWORD_NAMESPACE = 255,
	LEX_CTXWORD_OVERRIDE = 255,
	LEX_CTXWORD_READONLY = 255,
	LEX_CTXWORD_SATISFIES = 255,
	LEX_CTXWORD_TYPE = 255,
	LEX_TERNARY_COLON = u8(TOKEN_PUNCTUATION_DELIMITER),
}

lex_hl_of :: #force_inline proc(lex: u32) -> u32 {
	return u32(LEX_HL[lex])
}

// identifier-like next token: an identifier, keyword, or contextual word -
// the cheap "does this ctxword read as a keyword here" test
is_identish :: proc(t: u32) -> bool {
	return t == LEX_IDENTIFIER || t - LEX_KEYWORD_BREAK <= LEX_CTXWORD_TYPE - LEX_KEYWORD_BREAK
}

// undefined / NaN / Infinity spelled out
is_builtin_const :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	length := rhs - lhs
	if length == 9 {
		return match_at(h, lhs, "undefine") && byte_at(h, lhs + 8) == 'd'
	}
	if length == 3 {
		return match_at(h, lhs, "NaN")
	}
	if length == 8 {
		return match_at(h, lhs, "Infinity")
	}
	return false
}

// lowercase predefined types that Zed captures as type.builtin
is_predefined_type :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	length := rhs - lhs
	w := load64(h, lhs)
	if length == 3 {
		return (w & 0xffffff) == pack64("any")
	}
	if length == 5 {
		return (w & 0xffffffffff) == pack64("never")
	}
	if length == 6 {
		w &= 0xffffffffffff
		return w == pack64("number") || w == pack64("string") || w == pack64("symbol") || w == pack64("object") ||
			w == pack64("bigint")
	}
	if length == 7 {
		w &= 0xffffffffffffff
		return w == pack64("boolean") || w == pack64("unknown")
	}
	return false
}

// Update the shared parameter-list state from sig.wat.
// Mark parentheses after function, catch, constructor, or accessor heads.
// Also mark a first identifier with a TS `name:` annotation, which calls
// cannot contain. Classify names at the top level or one destructuring
// level below it as variable.parameter, matching Zed's captures.
// the exact word `constructor` - a class constructor head
is_constructor_word :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	if rhs - lhs != 11 {
		return false
	}
	return match_at(h, lhs, "constructor")
}

// the address after the blanks (spaces, tabs) that end just before `p`,
// never below the input base: a same-line look-back, so line-fed chunks
// see what whole-buffer runs see
ts_blanks_before :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p > h.src_base {
		c := byte_at(h, p - 1)
		if !is_blank(c) {
			break
		}
		p -= 1
	}
	return p
}

// byte before `p`, or 0 at the input base
ts_byte_before :: proc(h: ^Lexer, p: u32) -> u32 {
	if p <= h.src_base {
		return 0
	}
	return byte_at(h, p - 1)
}

// is the `:` before the token at `lhs` a return-type colon - `): T` - on
// the same line? The pipeline keeps one token of history, so the `)` two
// tokens back is read from the bytes
ts_return_colon_before :: proc(h: ^Lexer, lhs: u32) -> bool {
	p := ts_blanks_before(h, lhs)
	if ts_byte_before(h, p) != ':' {
		return false
	}
	return ts_byte_before(h, ts_blanks_before(h, p - 1)) == ')'
}

// is the name at `lhs`, right before `=>`, the end of a TS arrow return
// type rather than the arrow's sole parameter? After `): `, a type
// predicate's `is`, or a union/intersection operator - no arrow function
// can be an operand of `|` or `&`. An object value `{ k: e => ... }` keeps
// its parameter
ts_arrow_return_type :: proc(h: ^Lexer, prev, lhs: u32) -> bool {
	if !ecma_has_type_script(h) {
		return false
	}
	if prev == LEX_CTXWORD_IS || prev == LEX_PIPE || prev == LEX_AMPERSAND {
		return true
	}
	// a ternary colon too: in `cond ? (): T => v : w` the counter takes the
	// annotation colon, but `): T =>` still names a return type
	if prev == LEX_COLON || prev == LEX_TERNARY_COLON {
		return ts_return_colon_before(h, lhs)
	}
	return false
}

// is the member at `lhs` the class of `new a.b.C` on the same line? Walks
// the dotted chain back to the `new` keyword
ts_new_member_before :: proc(h: ^Lexer, lhs: u32) -> bool {
	p := lhs
	for ts_byte_before(h, p) == '.' {
		p -= 1
		for {
			c := ts_byte_before(h, p)
			if !jsx_name_start(c) && !is_digit(c) {
				break
			}
			p -= 1
		}
	}
	p = ts_blanks_before(h, p)
	if p - h.src_base < 3 {
		return false
	}
	return match_at(h, p - 3, "new") && !jsx_name_start(ts_byte_before(h, p - 3))
}

// Check whether a SCREAMING_CASE name is a type (`T`, `K`, `FC`).
// Type positions include type operators, generic lists, mapped-type keys,
// arrow return types, and annotations in marked parameter lists.
// Also accept `): T` and generic references such as `: FC<`.
// Object values after `:` and bitwise operands after `|` remain constants.
ts_type_slot :: proc(h: ^Lexer, prev, next, lhs: u32) -> bool {
	if prev == LEX_CTXWORD_KEYOF || prev == LEX_CTXWORD_INFER || prev == LEX_CTXWORD_IS || prev == LEX_CTXWORD_AS ||
		prev == LEX_CTXWORD_SATISFIES {
		return true
	}
	// `<const T,>`: a const type parameter
	if prev == LEX_KEYWORD_CONST {
		return next == LEX_COMMA || next == LEX_R_ANGLE || next == LEX_KEYWORD_EXTENDS
	}
	if prev == LEX_L_ANGLE || prev == LEX_COMMA {
		return next == LEX_R_ANGLE || next == LEX_R_SHIFT || next == LEX_KEYWORD_EXTENDS ||
			prev == LEX_L_ANGLE && (next == LEX_COMMA || next == LEX_EQUAL)
	}
	if prev == LEX_L_BRACKET {
		return next == LEX_KEYWORD_IN
	}
	// the last member of a union or intersection return type, `): A | T =>`
	if prev == LEX_PIPE || prev == LEX_AMPERSAND {
		return next == LEX_FUNCTION_ARROW
	}
	if prev == LEX_COLON {
		if next == LEX_L_ANGLE {
			return true
		}
		if sig_active(h) {
			if h.sig_obscure == 0 {
				return true
			}
		}
		return ts_return_colon_before(h, lhs)
	}
	return false
}

// does `<...>` close on this line before `(` (`f<T>(`)? Stops at a line
// break, `;`, `&&`, `||`, or after 256 bytes
ts_generic_call_ahead :: proc(h: ^Lexer) -> bool {
	if !ecma_has_type_script(h) {
		return false
	}
	p := h.rhs
	e := p + 256
	if e > h.end {
		e = h.end
	}
	depth: u32 = 1
	for p < e {
		c := byte_at(h, p)
		p += 1
		if in_set(c, {'\n', '\r', ';'}) {
			break
		}
		if c == '&' || c == '|' {
			if tsx_byte(h, p) == c {
				break
			}
		}
		if c == '<' {
			depth += 1
		}
		// the `>` of `=>` closes no level
		if c == '>' && byte_at(h, p - 2) != '=' {
			depth -= 1
			if depth == 0 {
				return tsx_byte(h, lex_skip_space_at(h, p)) == '('
			}
		}
	}
	return false
}

// after `( ident )`: whitespace-skipping byte lookahead for the `=>` that
// makes the ident a sole parenthesized arrow parameter. The pipeline
// already scanned the `)`, so the tokenizer global `h.rhs` is its end.
sig_arrow_ahead :: proc(h: ^Lexer) -> bool {
	// same line only: a line-fed chunk has not seen the next line yet
	p := lex_skip_space_at(h, h.rhs)
	return tsx_byte(h, p) == '=' && tsx_byte(h, p + 1) == '>'
}

// advance the parameter-list machine for one classified token. `classify`
// calls this before classifying, so an identifier is judged under the
// state its predecessors produced.
sig_step :: proc(h: ^Lexer, prev, t, next, lhs, rhs: u32) {
	// idle machine - no pending head, no marked list: only parens, heads,
	// and head-like words can change it
	if ((u32(h.sig_fn_pend) | h.sig_mask) | u32(lex_is(t, .Sig_Idle))) == 0 {
		return
	}
	// `(`: one deeper; a pending head outside its type parameters marks it
	if t == LEX_L_PAREN {
		h.sig_parens += 1
		if h.sig_fn_angle == 0 {
			if h.sig_fn_pend {
				sig_mark(h)
			}
			h.sig_fn_pend = false
		}
		return
	}
	if t == LEX_R_PAREN {
		if sig_active(h) {
			sig_unmark(h)
		}
		if h.sig_parens > 0 {
			h.sig_parens -= 1
		}
		return
	}
	// heads that arm the machine for their upcoming `(`
	if t == LEX_KEYWORD_FUNCTION || t == LEX_KEYWORD_CATCH {
		h.sig_fn_pend = true
		h.sig_fn_angle = 0
		return
	}
	// `constructor(` and `get`/`set` accessor heads; a `.` before either
	// means a member access, which is a call
	if prev != LEX_DOT && prev != LEX_QUESTION_MARK_DOT {
		if t == LEX_IDENTIFIER && next == LEX_L_PAREN {
			if is_constructor_word(h, lhs, rhs) {
				h.sig_fn_pend = true
				h.sig_fn_angle = 0
				return
			}
		}
		if (t == LEX_CTXWORD_GET || t == LEX_CTXWORD_SET) && (is_identish(next) || next == LEX_HASH_IDENTIFIER) {
			h.sig_fn_pend = true
			h.sig_fn_angle = 0
			return
		}
	}
	// a pending head survives its name (`#x` included), `*`, contextual
	// words, and `<...>` type parameters; any other token cancels it
	if h.sig_fn_pend {
		if t == LEX_L_ANGLE {
			h.sig_fn_angle += 1
			return
		}
		if t == LEX_R_ANGLE {
			sig_fn_angle_drop(h, 1)
			return
		}
		if t == LEX_R_SHIFT {
			sig_fn_angle_drop(h, 2)
			return
		}
		if h.sig_fn_angle == 0 && t != LEX_IDENTIFIER && t != LEX_HASH_IDENTIFIER && t != LEX_ASTERISK &&
			t - LEX_CTXWORD_AS > LEX_CTXWORD_TYPE - LEX_CTXWORD_AS {
			h.sig_fn_pend = false
			h.sig_fn_angle = 0
		}
	}
	// nesting inside a marked list: braces and brackets obscure the top
	// level (recording whether the first level opened in pattern position -
	// a destructured parameter - or in an expression, like a default value),
	// angles cover generic type arguments
	if !sig_active(h) {
		return
	}
	if t == LEX_L_BRACE || t == LEX_L_BRACKET {
		if h.sig_obscure == 0 {
			h.sig_pattern = prev == LEX_L_PAREN || prev == LEX_COMMA || ecma_has_tsrx(h) && prev == LEX_AMPERSAND
		}
		h.sig_obscure += 1
		return
	}
	if t == LEX_R_BRACE || t == LEX_R_BRACKET {
		if h.sig_obscure > 0 {
			h.sig_obscure -= 1
		}
		return
	}
	if h.sig_obscure != 0 {
		return
	}
	if t == LEX_SEMICOLON {
		sig_unmark(h)
		return
	}
	if t == LEX_L_ANGLE {
		h.sig_angle += 1
		return
	}
	if t == LEX_R_ANGLE {
		sig_angle_drop(h, 1)
		return
	}
	if t == LEX_R_SHIFT {
		sig_angle_drop(h, 2)
		return
	}
	if t == LEX_R_UNSIGNED_SHIFT {
		sig_angle_drop(h, 3)
	}
}

// a contextual word in keyword position: its keyword bucket, or -1 when it
// reads as an ordinary name here (cheap neighbour heuristics)
ctxword_hl :: proc(h: ^Lexer, prev, t, next: u32) -> u32 {
	// A type alias requires its name on the same line. Outside import/export
	// clauses, a trailing `type` stays a name in both whole and line-fed input.
	if t == LEX_CTXWORD_TYPE && h.nl_before && !h.ecma_import {
		return NONE
	}
	// At a completed line, the next operand may not have arrived yet. Use
	// the preceding import/export clause instead of requiring it.
	if next == LEX_EOF && h.nl_before {
		if h.ecma_import && t == LEX_CTXWORD_FROM && (prev == LEX_IDENTIFIER || prev == LEX_CTXWORD_FROM ||
			prev == LEX_CTXWORD_TYPE || prev == LEX_R_BRACE || prev == LEX_ASTERISK) {
			return TOKEN_KEYWORD_IMPORT
		}
		if ecma_has_type_script(h) && t == LEX_CTXWORD_TYPE && h.ecma_import && (prev == LEX_KEYWORD_EXPORT ||
			prev == LEX_KEYWORD_IMPORT || prev == LEX_L_BRACE || prev == LEX_COMMA) {
			return TOKEN_KEYWORD_DECLARATION
		}
	}
	if t == LEX_CTXWORD_AWAIT {
		return TOKEN_KEYWORD_CONTROL
	}
	if (t == LEX_CTXWORD_ASYNC || t == LEX_CTXWORD_KEYOF) && (next == LEX_L_PAREN ||
		next == LEX_ASTERISK && t == LEX_CTXWORD_ASYNC) {
		return TOKEN_KEYWORD
	}
	if t == LEX_CTXWORD_OF {
		return TOKEN_KEYWORD if lex_is(prev, .Expr_End) else NONE
	}
	if t == LEX_CTXWORD_FROM {
		if next == LEX_STRING_LITERAL {
			return TOKEN_KEYWORD_IMPORT
		}
		// TSRX imports from a declared submodule by its name
		if ecma_has_tsrx(h) && next == LEX_IDENTIFIER {
			return TOKEN_KEYWORD_IMPORT
		}
		return NONE
	}
	// the other ctxwords - as/async/keyof/type/satisfies/is/declare/abstract/
	// namespace/readonly/override/infer/get/set - read as keywords before a
	// name; `type` introduces a declaration, so it lands in Zed's declaration
	// bucket. Modifiers also precede private members (`async #x()`), and
	// `readonly` also marks index signatures and mapped types
	// (`readonly [K in T]`)
	if is_identish(next) || next == LEX_HASH_IDENTIFIER ||
		next == LEX_L_BRACKET && t == LEX_CTXWORD_READONLY && prev != LEX_DOT ||
		t == LEX_CTXWORD_TYPE && (next == LEX_L_BRACE || next == LEX_ASTERISK) && (prev == LEX_KEYWORD_IMPORT ||
			prev == LEX_KEYWORD_EXPORT) ||
		(t == LEX_CTXWORD_AS || t == LEX_CTXWORD_SATISFIES) && lex_is(prev, .Expr_End) {
		return TOKEN_KEYWORD_DECLARATION if t == LEX_CTXWORD_TYPE else TOKEN_KEYWORD
	}
	return NONE
}

// Match contextual keywords absent from the keyword table:
// `using x`, `accessor x`, `accessor #x`, `declare global {`,
// `module 'm'`, `module Foo`, `unique symbol`, and `asserts v`
// after an annotation colon. Return the token, or -1 for an ordinary name.
// Check neighboring syntax first to avoid most word comparisons.
ctx_ident_hl :: proc(h: ^Lexer, prev, next, lhs, rhs: u32) -> u32 {
	length := rhs - lhs
	w := load64(h, lhs)
	if next == LEX_L_BRACE {
		if prev == LEX_CTXWORD_DECLARE && length == 6 && (w & 0xffffffffffff) == pack64("global") {
			return TOKEN_KEYWORD
		}
		return NONE
	}
	// a following name: an identifier or a contextual word other than `of`
	name := next == LEX_IDENTIFIER || next >= LEX_CTXWORD_AS && next != LEX_CTXWORD_OF
	if length == 5 {
		if name && (w & 0xffffffffff) == pack64("using") {
			return TOKEN_KEYWORD_DECLARATION
		}
		return NONE
	}
	if length == 8 {
		if (name || next == LEX_HASH_IDENTIFIER) && w == pack64("accessor") {
			return TOKEN_KEYWORD
		}
		return NONE
	}
	if !ecma_has_type_script(h) {
		return NONE
	}
	if length == 6 {
		w &= 0xffffffffffff
		if (name || next == LEX_STRING_LITERAL) && w == pack64("module") {
			return TOKEN_KEYWORD
		}
		if name && w == pack64("unique") {
			return TOKEN_KEYWORD
		}
		return NONE
	}
	if length == 7 && prev == LEX_COLON && (name || next == LEX_KEYWORD_THIS) {
		if (w & 0xffffffffffffff) == pack64("asserts") {
			return TOKEN_KEYWORD
		}
	}
	return NONE
}

// classify an identifier or contextual word from its neighbors
ident_hl :: proc(h: ^Lexer, prev, t, next, lhs, rhs: u32) -> u32 {
	c: u32
	// a plain identifier - the common case - skips the contextual-word tests
	// unless the next token could complete one of the table-less words on
	// the same line
	if t != LEX_IDENTIFIER {
		c = ctxword_hl(h, prev, t, next)
		if c != NONE {
			return c
		}
	} else if lex_is(next, .Ctx_Ident_Next) {
		if !h.nl_before && prev != LEX_DOT && prev != LEX_QUESTION_MARK_DOT {
			c = ctx_ident_hl(h, prev, next, lhs, rhs)
			if c != NONE {
				return c
			}
		}
	}
	// member access. The member called in `new ns.Class()` is the class
	if prev == LEX_DOT || prev == LEX_QUESTION_MARK_DOT {
		if next == LEX_L_PAREN {
			if is_upper(byte_at(h, lhs)) {
				if ts_new_member_before(h, lhs) {
					return TOKEN_TYPE_CLASS
				}
			}
			return TOKEN_FUNCTION_METHOD
		}
		if next == LEX_L_ANGLE {
			if ts_generic_call_ahead(h) {
				return TOKEN_FUNCTION_METHOD
			}
		}
		return TOKEN_PROPERTY
	}
	if ecma_has_tsrx(h) {
		// `module name {` declares a submodule
		if prev == LEX_CTXWORD_NAMESPACE {
			return TOKEN_NAMESPACE
		}
		// `@for (const x of xs; index i; key x.id)`: the clause words after a
		// `;` inside a control paren, right before their operand
		if prev == LEX_SEMICOLON && next == LEX_IDENTIFIER {
			if brk_top_kind(h) && tsrx_for_clause_word(h, lhs, rhs) {
				return TOKEN_KEYWORD
			}
		}
	}
	// parameter positions, mirroring Zed's @variable.parameter captures: an
	// arrow's sole parameter (`x =>` and `(x) =>`), a TS type-predicate
	// subject (`x is T`), the top level of a marked parameter list, and one
	// level into a destructured parameter pattern
	// ... except a TS return type right before the `=>`: `(a): T =>`,
	// `(x): x is T =>`, `(): A | B =>` - an arrow cannot follow `|`/`&`.
	// No line break may precede `=>`, so one on the next line is not an arrow
	if next == LEX_FUNCTION_ARROW && !h.nl_before {
		if !ts_arrow_return_type(h, prev, lhs) {
			return TOKEN_VARIABLE_PARAMETER
		}
	}
	if prev == LEX_L_PAREN && next == LEX_R_PAREN {
		if sig_arrow_ahead(h) {
			return TOKEN_VARIABLE_PARAMETER
		}
	}
	if next == LEX_CTXWORD_IS && ecma_has_type_script(h) {
		return TOKEN_VARIABLE_PARAMETER
	}
	if sig_active(h) {
		if (h.sig_obscure | h.sig_angle) == 0 && lex_is(prev, .Sig_Param_Prev) {
			return TOKEN_VARIABLE_PARAMETER
		}
		if h.sig_obscure == 1 && h.sig_pattern && next != LEX_COLON && (prev == LEX_L_BRACE || prev == LEX_L_BRACKET ||
			prev == LEX_COMMA) {
			return TOKEN_VARIABLE_PARAMETER
		}
	}
	// A TS `name:` or `name?:` immediately after `(` marks a parameter list.
	// This also marks names after later commas. The pipeline has scanned
	// `next`, so global `rhs` points just after it, including after `?`.
	if prev == LEX_L_PAREN && ecma_has_type_script(h) {
		if next == LEX_COLON || next == LEX_QUESTION_MARK && tsx_byte(h, h.rhs) == ':' {
			sig_mark(h)
			return TOKEN_VARIABLE_PARAMETER
		}
	}
	if is_builtin_const(h, lhs, rhs) {
		return TOKEN_CONSTANT_BUILTIN
	}
	if ecma_has_type_script(h) {
		if is_predefined_type(h, lhs, rhs) {
			if prev == LEX_COLON || prev == LEX_CTXWORD_AS || prev == LEX_CTXWORD_SATISFIES ||
				prev == LEX_CTXWORD_IS || prev == LEX_CTXWORD_KEYOF || prev == LEX_PIPE || prev == LEX_AMPERSAND {
				return TOKEN_TYPE_BUILTIN
			}
			c = u32(next == LEX_R_ANGLE || next == LEX_R_SHIFT)
			if prev == LEX_L_ANGLE {
				if c != 0 || next == LEX_COMMA || next == LEX_L_BRACKET || next == LEX_PIPE || next == LEX_AMPERSAND {
					return TOKEN_TYPE_BUILTIN
				}
			}
			if prev == LEX_COMMA {
				if c != 0 || next == LEX_R_BRACKET {
					return TOKEN_TYPE_BUILTIN
				}
			}
			if prev == LEX_L_BRACKET {
				if next == LEX_COMMA || next == LEX_R_BRACKET {
					return TOKEN_TYPE_BUILTIN
				}
			}
			if prev == LEX_EQUAL {
				if c != 0 || next == LEX_PIPE || next == LEX_AMPERSAND {
					return TOKEN_TYPE_BUILTIN
				}
			}
			if prev == LEX_KEYWORD_EXTENDS {
				if next == LEX_R_ANGLE || next == LEX_R_SHIFT || next == LEX_QUESTION_MARK || next == LEX_PIPE ||
					next == LEX_AMPERSAND {
					return TOKEN_TYPE_BUILTIN
				}
			}
			if prev == LEX_IDENTIFIER {
				c = ts_blanks_before(h, lhs)
				if c - h.src_base >= 6 {
					if match_at(h, c - 6, "unique") && !jsx_name_start(ts_byte_before(h, c - 6)) {
						return TOKEN_TYPE_BUILTIN
					}
				}
			}
		}
	}
	// `new C` - but in `new ns.C` the namespace is an ordinary name (a `.`
	// on the next line has not arrived yet in a line-fed chunk)
	if prev == LEX_KEYWORD_NEW {
		if next != LEX_DOT || h.nl_before {
			return TOKEN_TYPE_CLASS
		}
	}
	// declared type names, before the SCREAMING_CASE constant rule can fire:
	// class/extends heads are Zed's type.class, interface/enum/type names type
	if prev == LEX_KEYWORD_CLASS || prev == LEX_KEYWORD_EXTENDS {
		return TOKEN_TYPE_CLASS
	}
	if prev == LEX_KEYWORD_INTERFACE || prev == LEX_KEYWORD_ENUM || prev == LEX_CTXWORD_TYPE {
		return TOKEN_TYPE
	}
	if prev == LEX_KEYWORD_FUNCTION {
		return TOKEN_FUNCTION
	}
	// Object and type-member keys follow `{`, `,`, or `;` and precede `:`.
	// Also accept `?:` for optional TS members. Ternary `?` does not touch `:`.
	// Use global `rhs` for the end of the already-scanned `next` token.
	// The `rhs` parameter marks the current token's end instead.
	if (prev == LEX_L_BRACE || prev == LEX_COMMA ||
		ecma_has_type_script(h) && prev == LEX_SEMICOLON) && (next == LEX_COLON ||
		ecma_has_type_script(h) && next == LEX_QUESTION_MARK && tsx_byte(h, h.rhs) == ':') {
		return TOKEN_PROPERTY
	}
	if next == LEX_L_PAREN {
		return TOKEN_FUNCTION
	}
	if next == LEX_L_ANGLE {
		if ts_generic_call_ahead(h) {
			return TOKEN_FUNCTION
		}
	}
	// SCREAMING_CASE names are constants - Zed's ^_*[A-Z_][A-Z\d_]*$ rule -
	// unless they sit in a TS type position, and other Uppercase-initial
	// names are types, deliberately
	if is_const_case(h, lhs, rhs) {
		if ecma_has_type_script(h) {
			if ts_type_slot(h, prev, next, lhs) {
				return TOKEN_TYPE
			}
		}
		return TOKEN_CONSTANT
	}
	c = byte_at(h, lhs)
	if is_upper(c) {
		return TOKEN_TYPE
	}
	return TOKEN_VARIABLE
}

// every byte in [A-Z0-9_], with an identifier-start first byte: the token
// reads as a SCREAMING_CASE constant
is_const_case :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	lhs := lhs
	for {
		if lhs >= rhs {
			return true
		}
		c := byte_at(h, lhs)
		ok: {
			if is_upper(c) {
				break ok
			}
			if is_digit(c) {
				break ok
			}
			if c == '_' {
				break ok
			}
			break
		}
		lhs += 1
	}
	return false
}

// classify a single-span token from (prev, cur, next); multi-part kinds
// - strings, templates, comments - are handled by the pipeline itself
classify :: proc(h: ^Lexer, prev, t, next, lhs, rhs: u32) -> u32 {
	next := next
	// the next token must share the line: a line-fed chunk ends before it
	if h.nl_before {
		next = LEX_EOF
	}
	sig_step(h, prev, t, next, lhs, rhs)
	hl := lex_hl_of(t)
	if hl < 254 {
		return hl
	}
	if hl == 255 {
		return ident_hl(h, prev, t, next, lhs, rhs)
	}
	// `#name(` and `#name<T>(` are private methods, like `name(`; other
	// private names are properties
	if t == LEX_HASH_IDENTIFIER {
		if next == LEX_L_ANGLE {
			if ts_generic_call_ahead(h) {
				next = LEX_L_PAREN
			}
		}
		if next == LEX_L_PAREN {
			return TOKEN_FUNCTION_METHOD if prev == LEX_DOT || prev == LEX_QUESTION_MARK_DOT else TOKEN_FUNCTION
		}
		return TOKEN_PROPERTY
	}
	// `:` before a type name and `?` directly before `:` are TypeScript
	// punctuation.special; the word compare only runs for a colon before an
	// identifier - wasm i32.and is eager, and this runs for every such token.
	// A ternary's colon is its own token kind and maps to a delimiter above.
	if ecma_has_type_script(h) {
		if t == LEX_COLON {
			if next == LEX_IDENTIFIER {
				if is_upper(tsx_byte(h, h.lhs)) || is_predefined_type(h, h.lhs, h.rhs) {
					return TOKEN_PUNCTUATION_SPECIAL
				}
			}
		} else if next == LEX_COLON {
			return TOKEN_PUNCTUATION_SPECIAL
		}
	}
	// otherwise `:` is a delimiter and `?` a ternary operator
	return TOKEN_PUNCTUATION_DELIMITER if t == LEX_COLON else TOKEN_OPERATOR
}

hl_ts :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TYPESCRIPT)
	hl_ecma(h, 1)
}

hl_ts_stream :: proc(h: ^Lexer, reset: bool) {
	language_scope(h, LANGUAGE_TYPESCRIPT)
	hl_ecma_stream(h, 1, reset)
}
