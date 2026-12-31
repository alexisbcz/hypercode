// Ported from pierre/packages/highlights/src/langs/java.wat (Apache-2.0)
#+private
package highlights

Java_State :: struct {
	java_apex: bool,
}

// Group order is the dispatch order in `java_word_hl` below. The module
// directives `exports`/`opens`/`requires` stay out: `exports` shares its
// hash features with `extends`, and module descriptors are rare.
java_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL,
		"if do for try case else goto break catch throw while yield assert return switch default " +
		"finally continue"},
	// 2: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 256, "enum class interface"},
	// 3: declaration, next name is a namespace
	{TOKEN_KEYWORD_DECLARATION + 512, "package"},
	// 4: import, next name is a namespace
	{TOKEN_KEYWORD_IMPORT + 512, "import"},
	// 5: declaration and modifiers
	{TOKEN_KEYWORD_DECLARATION,
		"var const final native sealed static throws extends permits private abstract strictfp " +
		"volatile protected public transient implements synchronized"},
	// 6: primitive types
	{TOKEN_TYPE_BUILTIN, "int byte char long void float short double boolean"},
	// 7: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 8: built-in constant
	{TOKEN_CONSTANT_BUILTIN, "null"},
	// 9: special variables
	{TOKEN_VARIABLE_SPECIAL, "this super"},
	// 10: word operators
	{TOKEN_KEYWORD_OPERATOR, "new instanceof"},
	{TOKEN_KEYWORD_DECLARATION + 1280, "record"},
}}

@(init, private = "file")
java_words_init :: proc "contextless" () {
	keyword_table_init(&java_words)
}

// Lowercase. Bits 8-9: the `java_words` captures. Bit 11: a SOQL word, a keyword
// only inside `[...]`. Bit 12: `select` and `find`, which open a query.
// `where` collides with `while` and is matched directly.
apex_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if else for while do try catch finally throw return break continue switch when"},
	{TOKEN_KEYWORD_DECLARATION + 256, "class interface enum trigger"},
	{TOKEN_KEYWORD_DECLARATION,
		"public private protected global static final abstract virtual override transient " +
		"webservice testmethod extends implements with without inherited sharing"},
	{TOKEN_TYPE_BUILTIN,
		"string integer long double decimal boolean id date datetime time blob object list set map " +
		"sobject void"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_VARIABLE_SPECIAL, "this super"},
	{TOKEN_KEYWORD_OPERATOR, "new instanceof"},
	{TOKEN_KEYWORD, "insert update upsert delete undelete merge on before after"},
	{TOKEN_KEYWORD + 6144, "select find"},
	{TOKEN_KEYWORD + 2304, "from"},
	{TOKEN_KEYWORD + 2048,
		"limit order by asc desc group having offset nulls first last typeof includes excludes " +
		"returning"},
	{TOKEN_KEYWORD_OPERATOR + 2048, "and or not in like"},
	{TOKEN_CONSTANT_BUILTIN + 2048, "today yesterday tomorrow"},
}}

@(init, private = "file")
apex_words_init :: proc "contextless" () {
	keyword_table_init(&apex_words)
}

java_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Token in the low byte; bits 8-9 select the next-name capture: 1=type,
// 2=namespace. Bit 10 flags the contextual `record`. -1 means an ordinary
// identifier.
java_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	return keyword_value(h, &java_words, lhs, rhs)
}

// The lowercase copy stays in `LOWER_SCRATCH` for the caller.
apex_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH)
	if n == 5 && match_at(h, LOWER_SCRATCH, "wher") && byte_at(h, LOWER_SCRATCH + 4) == 'e' {
		return TOKEN_KEYWORD | 2048
	}
	return keyword_value(h, &apex_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
}

// Scan a text block body from `h.ptr`, whose bytes from `seg` on are still
// unemitted, through the closing `"""` or to `h.end`. Escapes are emitted as
// string.escape so `\"""` stays inside the block. Returns 1 once the block
// closed and 0 when it runs past `h.end`.
java_text_block_body :: proc(h: ^Lexer, seg: u32) -> bool {
	seg := seg
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, false)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == '"' {
			if java_byte(h, h.ptr + 1) == '"' && java_byte(h, h.ptr + 2) == '"' {
				// both trailing quotes read below `h.end`, so this cannot overshoot
				h.ptr += 3
				emit(h, TOKEN_STRING, seg, h.ptr)
				return true
			}
			h.ptr += 1
			continue
		}
		java_escape_at(h, seg)
		seg = h.ptr
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return false
}

java_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Java_Impl_Carry :: struct #packed {
	expect, soql, str_cont: u32,
	member, after_type, text_block: bool,
}

// Saved when the main loop stops inside a long line.
Java_Impl_Locals :: struct #packed {
	expect, soql, str_cont: u32,
	member, after_type, text_block, stream_root: bool,
}

// `expect` is the pending next-name capture from `java_word_hl`. `after_type`
// is 1 right after a type - a primitive, a capitalized name, or a member
// capitalized name - and rides through the `<`, `>`, `[`, `]`, `,`, `?`,
// and `.` of a generic or array type, so the name before a `(` after it
// is a method definition rather than a call. `member` is 1 after `.` or
// `::`. `text_block` is 1 while a `"""` body is open, also across chunks.
// Apex: `soql` is 1 right after `[`, and n > 1 inside a query with n - 1
// brackets open; `pending` marks the token after `[`.
hl_java_impl :: proc(h: ^Lexer) {
	c2_ident: bool
	lhs, hl, expect: u32
	member, after_type, text_block: bool
	soql: u32
	// the quote of a string left open at an escaped line break, or 0
	str_cont: u32
	stream_root, value2: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Java_Impl_Locals)^
		expect = saved.expect
		member = saved.member
		after_type = saved.after_type
		text_block = saved.text_block
		soql = saved.soql
		str_cont = saved.str_cont
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.java_impl
			expect = saved.expect
			member = saved.member
			after_type = saved.after_type
			text_block = saved.text_block
			soql = saved.soql
			str_cont = saved.str_cont
		}
		str_cont = lex_c_string_resume(h, str_cont)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Java_Impl_Locals)^ = {expect = expect, member = member, after_type = after_type,
				text_block = text_block, soql = soql, str_cont = str_cont, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// an open text block resumes at the top of the loop, so a body cut
		// by a chunk boundary continues from the chunk start
		if text_block {
			if h.ptr >= h.end {
				break
			}
			if java_text_block_body(h, h.ptr) {
				text_block = false
			}
			continue
		}
		// token tails: `plain_tok` ends a pending type, and `tok` emits
		// [`lhs`,`h.ptr`) as `hl` and clears `member`
		tok: {
			plain_tok: {
				gap := h.ptr
				scan_whitespace(h)
				emit_gap(h, gap, h.ptr)
				if h.ptr >= h.end {
					break
				}
				lhs = h.ptr
				c := byte_at(h, h.ptr)
				c2 := java_byte(h, h.ptr + 1)
				c3 := java_byte(h, h.ptr + 2)
				pending := soql == 1
				if pending {
					soql = 0
				}
				if c == '/' && c2 == '/' {
					lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' else TOKEN_COMMENT)
					continue
				}
				if c == '/' && c2 == '*' {
					// `/**` opens Javadoc, but `/**/` is an empty plain comment
					lex_block_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '*' &&
						java_byte(h, h.ptr + 3) != '/' else TOKEN_COMMENT)
					continue
				}
				// a text block opener is emitted at once; its body is scanned at
				// the top of the loop
				if c == '"' && c2 == '"' && c3 == '"' {
					h.ptr += 3
					text_block = true
					hl = TOKEN_STRING
					break plain_tok
				}
				if c == '"' || c == '\'' {
					str_cont = lex_c_string(h, TOKEN_STRING)
					member = false
					after_type = false
					continue
				}
				// annotations, including `@interface`
				value := c == '@'
				c2_ident = is_ident_start(c2)
				if value & c2_ident {
					h.ptr += 1
					lex_scan_ident(h)
					hl = TOKEN_ATTRIBUTE
					break tok
				}
				if is_ident_start(c) {
					lex_scan_ident(h)
					rhs := h.ptr
					kind: u32
					if h.java_apex {
						// a member such as `Trigger.new` is never a keyword
						kind = NONE
						if !member {
							kind = apex_word_hl(h, lhs, rhs)
						}
						if pending && i32(kind) >= 4096 {
							soql = 2
						}
						// in a query Apex types such as `Id` are field names
						if soql > 1 {
							hl = kind & 255
							if i32(kind) < 0 {
								hl = TOKEN_TYPE if expect != 0 else (TOKEN_FUNCTION if java_byte(h,
									rhs) == '(' else TOKEN_VARIABLE)
								expect = 0
							} else {
								expect = (kind >> 8) & 3
								if hl == TOKEN_TYPE_BUILTIN {
									hl = TOKEN_VARIABLE
								}
							}
							emit(h, hl, lhs, rhs)
							member = false
							continue
						}
						// `Trigger.new` names the class
						if i32(kind) > 2047 || i32(kind) > 255 && java_byte(h, rhs) == '.' {
							kind = NONE
						}
						// Apex ignores case, so a lowercase `date` before `=`, `;`,
						// `.`, `)`, or an operator is a variable, not a type
						if kind == TOKEN_TYPE_BUILTIN && c >= 'a' {
							c3 = java_byte(h, lex_skip_space_at(h, rhs))
							if in_set(c3, {'!', '%', '&', ')', '*', '+', '-', '.', '/', ':', ';', '=', '?', '|'}) {
								kind = NONE
							}
						}
						if rhs - lhs == 3 && match_at(h, LOWER_SCRATCH + 1, "et") {
							c3 = java_byte(h, lex_skip_space_at(h, rhs))
							if !member && ((c | ' ') == 'g' || (c | ' ') == 's') && (c3 == ';' || c3 == '{') {
								kind = TOKEN_KEYWORD_DECLARATION
							}
						}
					} else {
						kind = java_word_hl(h, lhs, rhs)
					}
					p: u32
					// `record` heads a declaration only before a name - `record
					// Point(` - so `record : records` and `record.key()` keep it a
					// variable that arms no type capture
					if i32(kind) > 1023 {
						p = lex_skip_space_at(h, rhs)
						kind = kind & 1023 if !member && p > rhs && is_ident_start(java_byte(h, p)) else NONE
					}
					if i32(kind) >= 0 {
						hl = kind & 255
						// a bare keyword either arms the next-name capture or ends
						// it; `Foo.class` names no type
						if !member && (expect != 2 || kind != TOKEN_KEYWORD_DECLARATION) {
							expect = kind >> 8
						}
						after_type = hl == TOKEN_TYPE_BUILTIN
					} else {
						p = lex_skip_space_at(h, rhs)
						if expect != 0 {
							if is_upper(c) {
								expect = 1
							}
							hl = TOKEN_TYPE if expect == 1 else TOKEN_NAMESPACE
							after_type = expect == 1
							// a dotted package keeps its capture: `demo.app`
							if expect == 1 || java_byte(h, p) != '.' {
								expect = 0
							}
						} else if member {
							// `Map.Entry` is a nested type, `obj.field` a field,
							// `obj.call(` a method
							if java_byte(h, p) == '(' {
								hl = TOKEN_FUNCTION_METHOD
								after_type = false
							} else {
								after_type = !h.java_apex && is_upper(c)
								hl = TOKEN_TYPE if after_type else TOKEN_PROPERTY
							}
						} else if java_byte(h, p) == '(' {
							// `Foo(` is a constructor; a lowercase name after
							// a type is the method being declared
							if is_upper(c) {
								hl = TOKEN_TYPE
							} else {
								hl = TOKEN_FUNCTION_DEFINITION if after_type else TOKEN_FUNCTION
							}
							after_type = false
						} else if lex_is_const_case(h, lhs, rhs) {
							hl = TOKEN_CONSTANT
							after_type = false
						} else {
							after_type = is_upper(c)
							hl = TOKEN_TYPE if after_type else TOKEN_VARIABLE
						}
					}
					emit(h, hl, lhs, rhs)
					member = false
					continue
				}
				if is_digit(c) || c == '.' && is_digit(c2) {
					lex_scan_hex_number(h, true)
					lex_decimal_exponent_after_dot(h, lhs)
					emit(h, TOKEN_NUMBER, lhs, h.ptr)
					member = false
					after_type = false
					continue
				}
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					member = false
					// an Apex `[` may open a query; inside one, brackets nest
					if h.java_apex {
						if c == '[' {
							soql = soql + 1 if soql > 1 else 1
						}
						if c == ']' && soql > 1 {
							soql = 0 if soql == 2 else soql - 1
						}
					}
					// array brackets keep a type pending - `int[] read(` - while the
					// others end it along with any declaration head
					if c != '[' && c != ']' {
						after_type = false
						expect = 0
					}
					continue
				}
				if c == ',' || c == ';' {
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					member = false
					expect = 0
					// a comma separates the type arguments of a pending type
					if c == ';' {
						after_type = false
					}
					continue
				}
				if c == ':' && soql > 1 && c2_ident {
					h.ptr += 1
					lex_scan_ident(h)
					emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
					continue
				}
				if c == ':' {
					h.ptr += (2 if c2 == ':' else 1)
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					// `Type::method` references a member
					member = c2 == ':'
					after_type = false
					// a stale capture never crosses `:` onto the name after it
					expect = 0
					continue
				}
				if c == '.' {
					h.ptr += (3 if c2 == '.' && c3 == '.' else 1)
					emit(h, TOKEN_OPERATOR if c2 == '.' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					member = c2 != '.'
					if c2 == '.' {
						after_type = false
					}
					continue
				}
				if java_is_op(c) {
					h.ptr += 1
					if c == '-' && c2 == '>' {
						h.ptr += 1
					} else if c2 == '=' || c == c2 && in_set(c, {'&', '+', '-', '<', '>', '|'}) {
						// two bytes in, so the third is `c3`
						h.ptr += 1
						if c == '>' && (c3 == '>' || c3 == '=') {
							h.ptr += 1
							if java_byte(h, h.ptr) == '=' {
								h.ptr += 1
							}
						}
						if c == '<' && c3 == '=' {
							h.ptr += 1
						}
					}
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					member = false
					// the angles of a generic - `>>` closes two - and a nullable
					// `?` keep the type pending; any other operator ends it
					// so does a spaced one, which type syntax never is - `Foo.MAX >
					// limit()` - and a `>` directly before a name: the explicit type
					// arguments of `Collections.<T>emptyList()`
					if lex_is_type_glue(h, lhs, h.ptr) {
						if gap != lhs || lhs == h.src_base || c == '>' && is_ident_start(java_byte(h, h.ptr)) {
							after_type = false
						}
					} else {
						after_type = false
					}
					continue
				}
				h.ptr += 1
				hl = TOKEN_NONE
			}
			after_type = false
		}
		emit(h, hl, lhs, h.ptr)
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.java_impl,
			Java_Impl_Carry{expect = expect, member = member, after_type = after_type, text_block = text_block, soql = soql, str_cont = str_cont})
		h.stream_depth = false
	}
}

hl_java :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_JAVA)
	h.java_apex = false
	hl_java_impl(h)
}

java_escape_at :: proc(h: ^Lexer, seg: u32) -> bool {
	emit(h, TOKEN_STRING, seg, h.ptr)
	e := lex_c_escape_end(h, h.ptr)
	emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
	h.ptr = e
	return h.ptr == h.end && is_newline(byte_at(h, h.ptr - 1))
}
