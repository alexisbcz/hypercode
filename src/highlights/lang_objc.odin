// Ported from pierre/packages/highlights/src/langs/objc.wat (Apache-2.0)
#+private
package highlights

// Each group's value is its token with the group number in the high byte.
// Group 1 holds the words that follow `@`; group 6 the property
// attributes, which are keywords only inside the parens after `@property`.
// Everything C keeps its classification from c.wat.
objc_words := Keyword_Table{groups = {
	// 1: compiler directives after `@`
	{TOKEN_KEYWORD + 256,
		"end try defs catch class throw encode import public dynamic finally package private " +
		"optional property protocol required selector available interface protected synthesize " +
		"synchronized autoreleasepool implementation compatibility_alias"},
	// 2: built-in types
	{TOKEN_TYPE_BUILTIN + 512, "id SEL IMP BOOL Class instancetype"},
	// 3: built-in constants
	{TOKEN_CONSTANT_BUILTIN + 768, "NO YES nil Nil"},
	// 4: special variables
	{TOKEN_VARIABLE_SPECIAL + 1024, "self _cmd super"},
	// 5: qualifiers and ownership keywords
	{TOKEN_KEYWORD + 1280,
		"in out inout byref bycopy oneway __weak __block __bridge __kindof __strong IBAction " +
		"IBOutlet nonnull nullable _Nonnull _Nullable __nonnull __nullable __autoreleasing " +
		"__bridge_retained __bridge_transfer __unsafe_unretained null_resettable null_unspecified"},
	// 6: property attributes
	{TOKEN_KEYWORD + 1536,
		"copy weak atomic assign getter retain setter strong readonly readwrite nonatomic " +
		"unsafe_unretained"},
}}

@(init, private = "file")
objc_words_init :: proc "contextless" () {
	keyword_table_init(&objc_words)
}

objc_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Token in the low byte; bit 8 marks a directive that names a type next -
// `@interface`, `@implementation`, `@protocol`, `@class` - and bit 9 the
// `@property` directive, and bit 10 a boxed constant (`@YES`). `at` is 1
// when the word followed `@`, `prop_attrs` when it sits in a property
// attribute list. -1 means the word is left to c.wat's classification.
objc_word_hl :: proc(h: ^Lexer, lhs, rhs: u32, at, prop_attrs: bool) -> u32 {
	n := keyword_value(h, &objc_words, lhs, rhs)
	// the group, or a large number for a miss
	g := n >> 8
	if at {
		n = rhs - lhs
		// @interface, @implementation, @protocol, and @class name a type
		if g == 1 {
			if n == 9 && match_at(h, lhs, "interfac") || n == 14 && match_at(h, lhs, "implemen") ||
				n == 8 && match_at(h, lhs, "protocol") || n == 5 && match_at(h, lhs, "clas") {
				return TOKEN_KEYWORD | 256
			}
			if n == 8 && match_at(h, lhs, "property") {
				return TOKEN_KEYWORD | 512
			}
		}
		if g == 3 {
			return TOKEN_CONSTANT_BUILTIN | 1024
		}
		if n == 4 && match_at(h, lhs, "true") || n == 5 && match_at(h, lhs, "fals") && byte_at(h, lhs + 4) == 'e' {
			return TOKEN_BOOLEAN | 1024
		}
		// any other `@word` is a directive too
		return TOKEN_KEYWORD
	}
	// directive words need their `@`; property attributes their list
	if g == 1 || g > 6 || g == 6 && !prop_attrs {
		return NONE
	}
	return n & 255
}

// Saved when a chunk ends and loaded when the next one starts.
Objc_Carry :: struct #packed {
	mid_line, expect_type, prop_attrs, decl_head, member, decl_colon: bool,
	parens, brackets, str_cont: u32,
}

// Saved when the main loop stops inside a long line.
Objc_Locals :: struct #packed {
	mid_line, expect_type, prop_attrs, decl_head, member, decl_colon, stream_root: bool,
	parens, brackets, str_cont: u32,
}

// `mid_line` is 1 once a token sits on the current line, so `#` opens a
// directive only at a line start. `expect_type` is 1 after a directive that
// names a class or protocol. `prop_attrs` is 1 inside the parens after
// `@property`. `decl_head` is 1 from a line-opening `-` or `+` to the `{`
// or `;` of the method it declares, with `parens` the paren depth inside
// it and `decl_colon` set once a selector part appeared, so the parts at
// depth zero are the definition and a colon-less name the whole. `brackets`
// counts open `[` of message sends, where a name glued to `:` or ending
// the send is the method. `member` is 1 after `.` or `->`. All are
// checkpointed.
hl_objc :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_OBJECTIVE_C)
	mid_line, expect_type, prop_attrs, decl_head: bool
	parens, brackets: u32
	member, decl_colon: bool
	// the quote of a string the previous chunk left open at an escaped line
	// break, or 0: it resumes with C escape rules (`lex_c_string_resume`)
	str_cont: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Objc_Locals)^
		mid_line = saved.mid_line
		expect_type = saved.expect_type
		prop_attrs = saved.prop_attrs
		decl_head = saved.decl_head
		parens = saved.parens
		brackets = saved.brackets
		member = saved.member
		decl_colon = saved.decl_colon
		str_cont = saved.str_cont
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.objc
			mid_line = saved.mid_line
			expect_type = saved.expect_type
			prop_attrs = saved.prop_attrs
			decl_head = saved.decl_head
			parens = saved.parens
			brackets = saved.brackets
			member = saved.member
			decl_colon = saved.decl_colon
			str_cont = saved.str_cont
		}
		// 256 + token: a `//` comment spliced onto this line
		str_cont = c_line_comment(h, h.ptr, str_cont & 255, false) if str_cont >= 256 else lex_c_string_resume(h,
			str_cont)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Objc_Locals)^ = {mid_line = mid_line, expect_type = expect_type, prop_attrs = prop_attrs,
				decl_head = decl_head, parens = parens, brackets = brackets, member = member, decl_colon = decl_colon,
				str_cont = str_cont, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		// the byte before the gap counts too: a body a host starts at a
		// line start has an empty gap
		nl := scan_find_special(h, gap - u32(gap > h.src_base), h.ptr, '\n', false, true) < h.ptr
		if nl {
			mid_line = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := objc_byte(h, h.ptr + 1)
		c3 := objc_byte(h, h.ptr + 2)
		// the byte before this token on the same line, or 0 at a line start;
		// a line-fed chunk cannot look back past its start either
		prev := byte_at(h, gap - 1) if !nl && gap > h.src_base else 0
		if c == '/' && c2 == '/' {
			str_cont = c_line_comment_from(h, TOKEN_COMMENT_DOC if c3 == '/' || c3 == '!' else TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '!' ||
				c3 == '*' && objc_byte(h, h.ptr + 3) != '/' else TOKEN_COMMENT)
			continue
		}
		// a directive owns its line; `#import` splits off its header path
		if !mid_line && c == '#' {
			c_directive(h, lhs)
			mid_line = true
			continue
		}
		mid_line = true
		// a branch that leaves `tail0` clears `member`
		tail0: {
			kind: u32
			// `@"literal"`, `@(box)`, `@[array]`, `@{dict}`, `@42`, and `@word`
			if c == '@' {
				if c2 == '"' {
					h.ptr += 1
					emit(h, TOKEN_STRING, lhs, h.ptr)
					str_cont = lex_c_string(h, TOKEN_STRING)
					break tail0
				}
				if is_ident_start(c2) {
					h.ptr += 1
					lex_scan_ident(h)
					kind = objc_word_hl(h, lhs + 1, h.ptr, true, false)
					if (kind & 1024) != 0 {
						lhs += 1
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs - 1, lhs)
					}
					emit(h, kind & 255, lhs, h.ptr)
					expect_type = ((kind >> 8) & 1) != 0
					// `@property (attrs)`: the attribute list follows
					prop_attrs = ((kind >> 9) & 1) != 0
					break tail0
				}
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				break tail0
			}
			// strings and character literals, with C prefixes
			if c == '"' || c == '\'' {
				str_cont = lex_c_string(h, TOKEN_STRING)
				break tail0
			}
			if is_ident_start(c) {
				lex_scan_ident(h)
				rhs := h.ptr
				// the byte after the name, 0 at the range end, and after its blanks
				c2 = objc_byte(h, rhs)
				p := lex_skip_space_at(h, rhs)
				c3 = objc_byte(h, p)
				if rhs - lhs == 1 && in_set(c, {'L', 'U', 'u'}) && (c2 == '"' || c2 == '\'') {
					emit(h, TOKEN_STRING, lhs, rhs)
					str_cont = lex_c_string(h, TOKEN_STRING)
					break tail0
				}
				kind = NONE if member else objc_word_hl(h, lhs, rhs, false, prop_attrs)
				hl: u32
				if i32(kind) >= 0 {
					hl = kind
				} else if expect_type {
					hl = TOKEN_TYPE
					expect_type = false
				} else {
					// a selector part is glued to its colon; the last part of
					// a unary send follows the receiver or a nested send
					if c2 == ':' && objc_byte(h, rhs + 1) != ':' {
						hl = TOKEN_FUNCTION_DEFINITION if decl_head && parens == 0 else TOKEN_FUNCTION_METHOD
						if decl_head {
							decl_colon = true
						}
					} else {
						// a unary method has no colon: its name ends the head
						if decl_head && parens == 0 && !decl_colon && (c3 == ';' || c3 == '{') {
							hl = TOKEN_FUNCTION_DEFINITION
						} else if brackets != 0 && c3 == ']' && gap < lhs && (is_ident_continue(prev) || prev == ']' ||
							prev == ')') {
							hl = TOKEN_FUNCTION_METHOD
						} else if member {
							hl = TOKEN_FUNCTION_METHOD if c3 == '(' else TOKEN_PROPERTY
						} else {
							hl = c_word_hl(h, lhs, rhs)
						}
					}
				}
				emit(h, hl, lhs, rhs)
				break tail0
			}
			if is_digit(c) || c == '.' && is_digit(c2) {
				c_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				break tail0
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				if c == '(' {
					parens += 1
				}
				if c == ')' {
					if parens != 0 {
						parens -= 1
					}
					if parens == 0 {
						prop_attrs = false
					}
				}
				if c == '[' {
					brackets += 1
				}
				if c == ']' && brackets != 0 {
					brackets -= 1
				}
				if c == '{' || c == '}' {
					decl_head = false
					parens = 0
					expect_type = false
				}
				break tail0
			}
			if in_set(c, {',', ':', ';'}) {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				if c == ';' {
					decl_head = false
					expect_type = false
				}
				break tail0
			}
			if c == '.' || c == '-' && c2 == '>' {
				h.ptr += (2 if c == '-' else 1)
				emit(h, TOKEN_OPERATOR if c == '-' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = true
				continue
			}
			// a `-` or `+` opening a line before `(` declares a method
			if (c == '-' || c == '+') && prev == 0 && objc_byte(h, lex_skip_space_at(h, h.ptr + 1)) == '(' {
				h.ptr += 1
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				decl_head = true
				decl_colon = false
				parens = 0
				break tail0
			}
			if c_is_op(c) {
				h.ptr += 1
				if c2 == '=' || c == c2 && in_set(c, {'&', '+', '-', '<', '>', '|'}) {
					h.ptr += 1
					if (c == '<' || c == '>') && c3 == '=' {
						h.ptr += 1
					}
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				break tail0
			}
			h.ptr += 1
			emit(h, TOKEN_NONE, lhs, h.ptr)
		}
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.objc,
			Objc_Carry{mid_line = mid_line, expect_type = expect_type, prop_attrs = prop_attrs, decl_head = decl_head, parens = parens, brackets = brackets, member = member, decl_colon = decl_colon, str_cont = str_cont})
		h.stream_depth = false
	}
}
