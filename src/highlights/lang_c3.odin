// Ported from pierre/packages/highlights/src/langs/c3.wat (Apache-2.0)
#+private
package highlights

// Each group's value is its token, with the next-name capture in the high
// byte (see `c3_word_hl`). Group 8 holds the compile-time words that only
// exist behind a `$` - `sizeof`, `vaarg` - and is accepted only there,
// marked by bit 10 of its value; `vaconst` and `vasplat` share their
// hash features with `vacount` and get direct compares instead.
c3_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL,
		"if do asm for try case else break catch defer while assert return switch default foreach " +
		"continue nextcase foreach_r"},
	// 2: declaration, a function head follows
	{TOKEN_KEYWORD_DECLARATION + 256, "fn macro"},
	// 3: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "def enum alias union struct attrdef typedef distinct faultdef bitstruct interface"},
	// 4: declaration, next name is a namespace
	{TOKEN_KEYWORD_DECLARATION + 768, "module"},
	// 5: import
	{TOKEN_KEYWORD_IMPORT + 768, "import"},
	// 6: declaration
	{TOKEN_KEYWORD_DECLARATION, "var const extern inline static tlocal"},
	// 7: built-in types
	{TOKEN_TYPE_BUILTIN,
		"any int isz usz bool char iptr long uint uptr void fault float ichar short ulong double " +
		"int128 typeid ushort float16 uint128 anyfault bfloat16 float128"},
	// 8: compile-time only words, valid behind `$`
	{TOKEN_KEYWORD + 1024,
		"or and eval exec echo embed endif error varef vaarg checks concat vatype vaexpr append " +
		"endfor kindof nameof sizeof typeof alignof defined feature include qnameof vacount " +
		"offsetof evaltype is_const typefrom extnameof stringify endswitch endforeach"},
	// 9: booleans
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
}}

@(init, private = "file")
c3_words_init :: proc "contextless" () {
	keyword_table_init(&c3_words)
}

c3_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Token in the low byte; the high byte selects the next-name capture:
// 1=function head, 2=type, 3=namespace. `ct` is 1 when the word followed
// `$`, where every keyword and compile-time word is a keyword and any
// other name a compile-time variable. -1 means an ordinary identifier.
c3_word_hl :: proc(h: ^Lexer, lhs, rhs: u32, ct: bool) -> u32 {
	g := keyword_value(h, &c3_words, lhs, rhs)
	if ct {
		if g == TOKEN_KEYWORD_CONTROL {
			return g
		}
		if i32(g) >= 0 {
			return TOKEN_KEYWORD
		}
		// the two words the table cannot hold; the wide load stays inside
		// the input slack, as in the table's own compare
		if rhs - lhs == 7 {
			w := load64(h, lhs) & 0x00ffffffffffffff
			if w == pack64("vaconst") || w == pack64("vasplat") {
				return TOKEN_KEYWORD
			}
		}
		return TOKEN_VARIABLE_SPECIAL
	}
	// a miss is -1 already; compile-time words need their `$`
	return NONE if (g & 1024) != 0 else g
}

c3_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
C3_Carry :: struct #packed {
	expect, member, str_cont: u32,
}

// Saved when the main loop stops inside a long line.
C3_Locals :: struct #packed {
	expect, member, str_cont: u32,
	stream_root: bool,
}

// `expect` is the pending capture from `c3_word_hl`: 1 while a function head
// is open - its return type and receiver are types, the name before `(`
// the definition - 2 for a type name and 3 for a dotted module path.
// `member` is 1 after `.` and 2 after `::`. `str_cont` is the quote of a
// literal left open at an escaped line break. All are checkpointed.
hl_c3 :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_C3)
	expect, member, str_cont: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, C3_Locals)^
		expect = saved.expect
		member = saved.member
		str_cont = saved.str_cont
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.c3
			expect = saved.expect
			member = saved.member
			str_cont = saved.str_cont
		}
		str_cont = lex_c_string_resume(h, str_cont)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, C3_Locals)^ = {expect = expect, member = member, str_cont = str_cont,
				stream_root = stream_root}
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
		c2 := c3_byte(h, h.ptr + 1)
		c3 := c3_byte(h, h.ptr + 2)
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' else TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			// C3 block comments nest
			lex_nested_block_comment(h, pack32("/*"), pack32("*/"), TOKEN_COMMENT)
			continue
		}
		// `<* ... *>` documents and constrains the declaration that follows
		if c == '<' && c2 == '*' {
			lex_nested_block_comment(h, pack32("<*"), pack32("*>"), TOKEN_COMMENT_DOC)
			continue
		}
		if c == '"' || c == '\'' {
			str_cont = lex_c_string(h, TOKEN_STRING)
			member = 0
			continue
		}
		// raw strings span lines and have no escapes
		if c == '`' {
			lex_raw_string(h, '`', true, TOKEN_STRING)
			member = 0
			continue
		}
		// `@attribute` and `@macro_call(...)`
		if c == '@' && is_ident_start(c2) {
			h.ptr += 1
			lex_scan_ident(h)
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			member = 0
			continue
		}
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			// `x"..."` and `b64"..."` are byte strings
			if c3_byte(h, rhs) == '"' && (rhs - lhs == 1 && c == 'x' || rhs - lhs == 3 && match_at(h, lhs, "b64")) {
				emit(h, TOKEN_STRING, lhs, rhs)
				lex_string(h, '"', false, TOKEN_STRING)
				member = 0
				continue
			}
			p := lex_skip_space_at(h, rhs)
			// the byte after the name's blanks
			c2 = c3_byte(h, p)
			// `if`, `sizeof`, and `type` are compile-time words
			if c == '$' {
				emit(h, c3_word_hl(h, lhs + 1, rhs, true), lhs, rhs)
				member = 0
				continue
			}
			kind := NONE if member == 1 else c3_word_hl(h, lhs, rhs, false)
			hl: u32
			if i32(kind) >= 0 {
				hl = kind & 255
				// a keyword either arms a capture or ends it; a function
				// head keeps its return type keyword - `fn void main(`
				if expect != 1 || hl != TOKEN_TYPE_BUILTIN {
					expect = kind >> 8
				}
			} else if expect == 1 {
				// the name before `(` is the definition; anything
				// earlier is its return type, receiver, or module
				if c2 == '(' {
					hl = TOKEN_FUNCTION_DEFINITION
					expect = 0
				} else {
					hl = TOKEN_NAMESPACE if c2 == ':' else TOKEN_TYPE
				}
			} else if expect != 0 {
				hl = TOKEN_TYPE if expect == 2 else TOKEN_NAMESPACE
				// a `::` path keeps its capture
				if expect == 2 || c2 != ':' {
					expect = 0
				}
			} else if c2 == '(' {
				hl = TOKEN_FUNCTION_METHOD if member == 1 else TOKEN_FUNCTION
				// `Foo(` and `Foo{` build a struct
				if is_upper(byte_at(h, lhs)) {
					hl = TOKEN_TYPE
				}
			} else if member == 1 {
				hl = TOKEN_PROPERTY
			} else if lex_is_const_case(h, lhs, rhs) {
				hl = TOKEN_CONSTANT
			} else if is_upper(byte_at(h, lhs)) {
				hl = TOKEN_TYPE
			} else {
				// `io::` names a module
				hl = TOKEN_NAMESPACE if c2 == ':' && c3_byte(h, p + 1) == ':' else TOKEN_VARIABLE
			}
			emit(h, hl, lhs, rhs)
			member = 0
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = 0
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			member = 0
			// a function head survives its generic braces: `fn List{int}.push(`
			if expect != 1 || c == '(' || c == ')' {
				expect = 0
			}
			continue
		}
		if c == ',' || c == ';' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = 0
			expect = 0
			continue
		}
		if c == ':' {
			h.ptr += (2 if c2 == ':' else 1)
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = 2 if c2 == ':' else 0
			continue
		}
		if c == '.' {
			h.ptr += 1
			if c2 == '.' {
				h.ptr += 1
				if c3 == '.' {
					h.ptr += 1
				}
			}
			emit(h, TOKEN_OPERATOR if c2 == '.' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = u32(c2 != '.')
			continue
		}
		if c3_is_op(c) {
			h.ptr += 1
			if c2 == '=' || c == c2 && in_set(c, {'!', '&', '+', '-', '<', '>', '?', '|'}) {
				h.ptr += 1
				if (c == '<' || c == '>') && c3_byte(h, h.ptr) == '=' {
					h.ptr += 1
				}
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = 0
			continue
		}
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.c3, C3_Carry{expect = expect, member = member, str_cont = str_cont})
		h.stream_depth = false
	}
}
