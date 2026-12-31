// Ported from pierre/packages/highlights/src/langs/curly.wat (Apache-2.0)
#+private
package highlights

// Group values hold the token in the low byte and the capture for the next
// name in bits 8-10: 1 function, 2 type, 3 namespace, 5 Move abilities,
// 6 a Ballerina service path, 7 an import path. Bit 11 marks a soft
// keyword, a name before `:`, `.`, `,`, or `)`: Cadence `borrow(from: p)`.
move_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "fun"},
	{TOKEN_KEYWORD_DECLARATION + 512, "struct enum schema"},
	{TOKEN_KEYWORD_DECLARATION + 768, "module"},
	{TOKEN_KEYWORD_IMPORT + 1792, "use friend"},
	{TOKEN_KEYWORD_CONTROL, "if else while loop for return abort break continue match"},
	{TOKEN_KEYWORD_DECLARATION, "let const spec"},
	{TOKEN_KEYWORD + 1280, "has"},
	{TOKEN_KEYWORD,
		"public entry native inline mut acquires copy move phantom macro requires ensures " +
		"aborts_if invariant pragma"},
	{TOKEN_KEYWORD_OPERATOR, "as"},
	{TOKEN_TYPE_BUILTIN, "u8 u16 u32 u64 u128 u256 bool address signer vector"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_VARIABLE_SPECIAL, "Self"},
	{TOKEN_FUNCTION, "borrow_global borrow_global_mut move_to move_from exists freeze"},
}}

@(init, private = "file")
move_words_init :: proc "contextless" () {
	keyword_table_init(&move_words)
}

cadence_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "fun"},
	{TOKEN_KEYWORD_DECLARATION + 512, "contract resource struct event interface enum attachment entitlement"},
	{TOKEN_KEYWORD_IMPORT + 1792, "import"},
	{TOKEN_KEYWORD_IMPORT + 2048, "from"},
	{TOKEN_KEYWORD + 2048, "to"},
	{TOKEN_KEYWORD_CONTROL, "if else while for return break continue switch case default emit"},
	{TOKEN_KEYWORD_DECLARATION, "let var init"},
	{TOKEN_KEYWORD,
		"access all account pub priv create destroy auth view transaction prepare execute pre post " +
		"remove attach native"},
	{TOKEN_KEYWORD_OPERATOR, "as in"},
	{TOKEN_TYPE_BUILTIN, "String Int Bool Address UInt8 UInt64 UFix64 Fix64 Void AnyStruct AnyResource"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "nil"},
	{TOKEN_VARIABLE_SPECIAL, "self"},
}}

@(init, private = "file")
cadence_words_init :: proc "contextless" () {
	keyword_table_init(&cadence_words)
}

v_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "fn"},
	{TOKEN_KEYWORD_DECLARATION + 512, "struct interface enum union type"},
	{TOKEN_KEYWORD_DECLARATION + 768, "module"},
	{TOKEN_KEYWORD_IMPORT + 1792, "import"},
	{TOKEN_KEYWORD_CONTROL,
		"if else for match or return break continue goto defer go spawn select lock rlock unsafe " +
		"assert"},
	{TOKEN_KEYWORD_DECLARATION, "const __global"},
	{TOKEN_KEYWORD, "mut pub static shared atomic volatile"},
	{TOKEN_KEYWORD_OPERATOR, "in is as"},
	{TOKEN_TYPE_BUILTIN,
		"int i8 i16 i32 i64 u8 u16 u32 u64 f32 f64 string bool rune byte voidptr isize usize any " +
		"chan map"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "none nil"},
}}

@(init, private = "file")
v_words_init :: proc "contextless" () {
	keyword_table_init(&v_words)
}

chapel_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "proc iter operator"},
	{TOKEN_KEYWORD_DECLARATION + 512, "record class union enum type"},
	{TOKEN_KEYWORD_DECLARATION + 768, "module"},
	{TOKEN_KEYWORD_IMPORT + 768, "use import require"},
	{TOKEN_KEYWORD_CONTROL,
		"if then else for forall coforall foreach do while select when otherwise return yield " +
		"break continue begin cobegin sync serial on local try catch throw defer label"},
	{TOKEN_KEYWORD_DECLARATION, "var const param config ref let"},
	{TOKEN_KEYWORD,
		"public private export extern inline override throws with zip by reduce scan dmapped new " +
		"delete owned shared borrowed unmanaged atomic noinit only out inout"},
	{TOKEN_KEYWORD_OPERATOR, "in as"},
	{TOKEN_TYPE_BUILTIN, "int uint real imag complex bool string bytes void nothing domain range locale"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "nil none"},
	{TOKEN_VARIABLE_SPECIAL, "this super here"},
}}

@(init, private = "file")
chapel_words_init :: proc "contextless" () {
	keyword_table_init(&chapel_words)
}

ballerina_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "function"},
	{TOKEN_KEYWORD_DECLARATION + 512, "type class enum"},
	{TOKEN_KEYWORD_DECLARATION + 1536, "service"},
	{TOKEN_KEYWORD_IMPORT + 1792, "import"},
	{TOKEN_KEYWORD_CONTROL,
		"if else while foreach match return break continue panic check checkpanic fail do on trap " +
		"lock transaction retry rollback commit from select let join order by limit wait fork " +
		"start"},
	{TOKEN_KEYWORD_DECLARATION,
		"var final const resource remote isolated public private listener client configurable " +
		"annotation worker"},
	{TOKEN_KEYWORD, "returns new record object readonly distinct table stream"},
	{TOKEN_KEYWORD_OPERATOR, "in is as typeof"},
	{TOKEN_TYPE_BUILTIN,
		"int float decimal string boolean byte json xml map any anydata error never handle future " +
		"typedesc"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_VARIABLE_SPECIAL, "self"},
}}

@(init, private = "file")
ballerina_words_init :: proc "contextless" () {
	keyword_table_init(&ballerina_words)
}

// Move, Cadence, V, Chapel, and Ballerina share one lexer. Its dialect
// parameter is 0 move, 1 cadence, 2 v, 3 chapel, 4 ballerina.
hl_move :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_MOVE)
	hl_curly_impl(h, 0)
}

hl_cadence :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CADENCE)
	hl_curly_impl(h, 1)
}

hl_v :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_V)
	hl_curly_impl(h, 2)
}

hl_chapel :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CHAPEL)
	hl_curly_impl(h, 3)
}

hl_ballerina :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_BALLERINA)
	hl_curly_impl(h, 4)
}

// The dialect's keyword value for [`lhs`,`rhs`), or -1.
curly_word_hl :: proc(h: ^Lexer, dialect, lhs, rhs: u32) -> u32 {
	// `where` shares a table hash with `while` in Chapel and Ballerina; the
	// wide load stays in the input slack, as in the table's own compare
	if dialect >= 3 && rhs - lhs == 5 && match_at(h, lhs, "where") {
		return TOKEN_KEYWORD_CONTROL if dialect == 4 else TOKEN_KEYWORD
	}
	if dialect == 0 {
		return keyword_value(h, &move_words, lhs, rhs)
	}
	if dialect == 1 {
		return keyword_value(h, &cadence_words, lhs, rhs)
	}
	if dialect == 2 {
		return keyword_value(h, &v_words, lhs, rhs)
	}
	if dialect == 3 {
		return keyword_value(h, &chapel_words, lhs, rhs)
	}
	return keyword_value(h, &ballerina_words, lhs, rhs)
}

// The string state that quote `c` opens in `dialect`, or 0: the quote byte,
// plus 0x100 multiline, 0x200 backslash escapes, 0x400 `${` templates,
// 0x800 `name` templates, 0x1000 a triple quote (set by the caller), and
// 0x2000 Cadence `\(` templates.
curly_quote :: proc(dialect, c: u32) -> u32 {
	// V: `'` and `"` are multiline templates, a backtick quotes a rune
	if dialect == 2 {
		return c | (0x200 if c == '`' else 0xf00)
	}
	if c == '"' {
		return 0x2222 if dialect == 1 else 0x222
	}
	if c == '\'' && dialect == 3 {
		return 0x227
	}
	// Ballerina backtick templates span lines and have no escapes
	if c == '`' && dialect == 4 {
		return 0x560
	}
	return 0
}

// Scan a string body from `h.ptr` with state `str` (see `curly_quote`). The
// bytes since `seg` are not yet emitted. Returns 1 past the closing quote,
// 2 past a template opener (`${` or `\(`, emitted as punctuation.special),
// 3 when an escaped line break ends at `h.end`, and 0 at `h.end` or at the raw
// line break of a single-line string. Inside an interpolation (`nested`),
// a nested string keeps its template openers as text, so one level of
// state is enough. The next stop byte and the next `$` before it are each
// found with one SIMD scan, so the scan stays linear.
curly_string_body :: proc(h: ^Lexer, str, nested, seg: u32) -> u32 {
	seg := seg
	dollar, status: u32
	q := str & 255
	stop := h.ptr
	for {
		if h.ptr >= stop {
			stop = scan_find_special(h, h.ptr, h.end, q, (str & 0x2200) != 0, (str & 0x100) == 0)
			dollar = 0
		}
		if h.ptr > dollar {
			if (str & 0x400) != 0 {
				dollar = scan_find_special(h, h.ptr, stop, '$', false, false)
			} else {
				dollar = stop
			}
		}
		h.ptr = dollar if dollar < stop else stop
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == q {
			if (str & 0x1000) == 0 || byte_in_range(h, h.ptr + 1) == q && byte_in_range(h, h.ptr + 2) == q {
				// the trailing quotes read below `h.end`, so this cannot overshoot
				h.ptr += (3 if (str & 0x1000) != 0 else 1)
				status = 1
				break
			}
			h.ptr += 1
			continue
		}
		if is_newline(c) {
			break
		}
		if c == '\\' {
			if (str & 0x2000) != 0 && nested == 0 && byte_in_range(h, h.ptr + 1) == '(' {
				emit(h, TOKEN_STRING, seg, h.ptr)
				c = h.ptr
				h.ptr += 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, c, h.ptr)
				return 2
			}
			if string_escape_at(h, seg) {
				status = 3
			}
			seg = h.ptr
			if byte_at(h, h.ptr - 1) == 'u' && byte_in_range(h, h.ptr) == '{' {
				h.ptr = scan_hex_run(h, h.ptr + 1, 8)
				h.ptr += u32(byte_in_range(h, h.ptr) == '}')
				emit(h, TOKEN_STRING_ESCAPE, seg, h.ptr)
				seg = h.ptr
			}
			continue
		}
		// `$`: `${` opens a template, and V also reads `name`
		if (str & 0x800) != 0 || byte_in_range(h, h.ptr + 1) == '{' {
			seg = string_dollar_at(h, seg, 16, nested)
			if i32(seg) >= 0 {
				continue
			}
			return 2
		}
		h.ptr += 1
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return status
}

// Saved when a chunk ends and loaded when the next one starts.
Curly_Impl_Carry :: struct #packed {
	expect, member, attr, str, seg, interp, interp_str: u32,
	recv: bool,
}

// Saved when the main loop stops inside a long line.
Curly_Impl_Locals :: struct #packed {
	dialect, expect, member, attr, str, seg, interp, interp_str: u32,
	recv, stream_root: bool,
}

// `str` is the open string's state (see `curly_quote`), with `seg` the start
// of its bytes not yet emitted. `interp` counts the brackets of an open
// template expression, and `interp_str` is the string to return to. `expect`
// is the pending capture of a keyword (see the tables), or 4 for a name
// after a V receiver `fn (r T) name(`; `recv` is 1 inside that receiver.
// All of these are checkpointed between stream chunks.
hl_curly_impl :: proc(h: ^Lexer, dialect: u32) {
	dialect := dialect
	hl, expect, member, attr: u32
	recv: bool
	str, seg, interp, interp_str: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Curly_Impl_Locals)^
		dialect = saved.dialect
		expect = saved.expect
		member = saved.member
		attr = saved.attr
		recv = saved.recv
		str = saved.str
		seg = saved.seg
		interp = saved.interp
		interp_str = saved.interp_str
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.curly_impl
			expect = saved.expect
			member = saved.member
			attr = saved.attr
			recv = saved.recv
			str = saved.str
			seg = saved.seg
			interp = saved.interp
			interp_str = saved.interp_str
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Curly_Impl_Locals)^ = {dialect = dialect, expect = expect, member = member, attr = attr,
				recv = recv, str = str, seg = seg, interp = interp, interp_str = interp_str, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// an open string body; `seg` is zero across a chunk boundary, where
		// the body resumes at the chunk start
		if str != 0 {
			if h.ptr >= h.end {
				seg = 0
				break
			}
			if seg == 0 {
				seg = h.ptr
			}
			status := curly_string_body(h, str, interp, seg)
			seg = h.ptr
			if status == 2 {
				interp_str = str
				interp = 1
				str = 0
				seg = 0
			} else {
				// closed, or a single-line body cut by a raw line break
				if status == 1 || (status | (str & 0x100)) == 0 {
					str = 0
					seg = 0
				}
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		c3 := byte_in_range(h, lhs + 2)
		// a branch that leaves `tail_e` ends any pending capture and clears
		// `member`; one that leaves `tail_m` only clears `member`
		tail_m: {
			tail_e: {
				// `//` and nesting `/*` comments (Ballerina has only `//`); `///`
				// and `/**` are doc comments
				if c == '/' && (c2 == '/' || c2 == '*' && dialect != 4) {
					hl = TOKEN_COMMENT_DOC if c3 == c2 && byte_in_range(h, lhs + 3) != c2 else TOKEN_COMMENT
					if c2 == '/' {
						lex_line_comment(h, 2, hl)
					} else {
						lex_nested_block_comment(h, pack32("/*"), pack32("*/"), hl)
					}
					continue
				}
				if c == '#' {
					// Ballerina `# docs` lines
					if dialect == 4 {
						lex_line_comment(h, 1, TOKEN_COMMENT_DOC)
						continue
					}
					// Move `#[test]`: the next name is an attribute
					if dialect == 0 && c2 == '[' {
						h.ptr = lhs + 2
						emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
						attr = 1
						break tail_m
					}
					// V `#include` and `#flag`, Cadence `#allowAccountLinking`
					if is_ident_start(c2) && dialect - 1 <= 1 {
						lex_line_comment(h, 1, TOKEN_PREPROC)
						continue
					}
					// Chapel `#` counts
					h.ptr = lhs + 1
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					break tail_e
				}
				p: u32
				if c == '@' {
					// Cadence `@R`: a resource type
					if dialect == 1 {
						h.ptr = lhs + 1
						emit(h, TOKEN_OPERATOR, lhs, h.ptr)
						break tail_m
					}
					// V `@[attr]`
					if dialect == 2 && c2 == '[' {
						h.ptr = lhs + 2
						emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
						attr = 1
						break tail_m
					}
					// Move addresses `@0x1` and `@std`, V `@FILE`, and annotations
					// `@http:ServiceConfig` (Ballerina) or `@attr.name` (Chapel)
					if is_ident_continue(c2) {
						h.ptr = lhs + 1
						for {
							scan_ident_run(h, '_')
							if dialect < 3 {
								break
							}
							p = byte_in_range(h, h.ptr)
							if p != ':' && p != '.' || !is_ident_start(byte_in_range(h, h.ptr + 1)) {
								break
							}
							h.ptr += 1
						}
						emit(h,
							TOKEN_CONSTANT if dialect == 0 else (TOKEN_CONSTANT_BUILTIN if dialect == 2 else TOKEN_ATTRIBUTE),
							lhs, h.ptr)
						break tail_m
					}
				}
				// Move `'label` and Ballerina `'quoted` identifiers
				if c == '\'' && is_ident_start(c2) && (dialect == 0 || dialect == 4) {
					h.ptr = lhs + 1
					scan_ident_run(h, '_')
					emit(h, TOKEN_LABEL if dialect == 0 else TOKEN_VARIABLE, lhs, h.ptr)
					break tail_m
				}
				// a string opener is emitted at once; its body is scanned at the top
				// of the loop, where it can also resume after a chunk boundary
				if in_set(c, {'"', '\'', '`'}) {
					str = curly_quote(dialect, c)
					if str != 0 {
						// Chapel `"""` and `'''` strings span lines
						if dialect == 3 && c2 == c && c3 == c {
							str |= 0x1100
							h.ptr += 2
						}
						h.ptr += 1
						emit(h, TOKEN_STRING, lhs, h.ptr)
						seg = h.ptr
						break tail_m
					}
				}
				if is_ident_start(c) {
					lex_scan_ident(h)
					rhs := h.ptr
					c3 = byte_in_range(h, rhs)
					// string prefixes: Move `b"bytes"` and `x"ff"`, V `r'raw'` and
					// `c'text'`, Chapel `b"bytes"`
					if rhs == lhs + 1 && (c3 == '"' || c3 == '\'') {
						str = c3 | (0x100 if c == 'r' else 0x300) if dialect == 2 && (c == 'r' ||
							c == 'c') else (c3 | 0x200 if dialect == 0 && c3 == '"' && (c == 'b' || c == 'x') ||
							dialect == 3 && c == 'b' else 0)
						if str != 0 {
							h.ptr = rhs + 1
							emit(h, TOKEN_STRING, lhs, h.ptr)
							seg = h.ptr
							break tail_m
						}
					}
					p = lex_skip_space_at(h, rhs)
					// the byte after the name's blanks
					c2 = byte_in_range(h, p)
					kind: u32
					// V `if` and `for` compile-time words, Move `x` macro parameters
					if c == '$' {
						kind = NONE
						if rhs > lhs + 1 {
							kind = curly_word_hl(h, dialect, lhs + 1, rhs)
						}
						emit(h, kind & 255 if i32(kind) >= 0 else (TOKEN_FUNCTION if c2 == '(' else TOKEN_VARIABLE),
							lhs, rhs)
						break tail_m
					}
					// after `.`, keywords are field names
					kind = NONE if member == 1 else curly_word_hl(h, dialect, lhs, rhs)
					if i32(kind) > 2047 {
						if in_set(c2, {')', ',', '.', ':'}) ||
							(kind & 255) == TOKEN_KEYWORD_IMPORT && !is_digit(c2) && c2 != '"' {
							kind = NONE
						}
					}
					named: {
						if i32(kind) >= 0 {
							hl = TOKEN_TYPE_BUILTIN if expect == 5 else kind & 255
							if dialect == 0 && hl == TOKEN_TYPE_BUILTIN {
								if expect == 7 || c != 'v' && c3 == ':' && byte_in_range(h, rhs + 1) == ':' {
									hl = TOKEN_NAMESPACE
								}
							}
							// a keyword after a receiver's `)` is a result type
							if expect == 4 {
								expect = 0
							}
							if (kind & 0x700) != 0 {
								expect = (kind >> 8) & 7
							}
							break named
						}
						if attr == 1 {
							hl = TOKEN_ATTRIBUTE
							// 2: inside a V `@[a; b]` list, where `;` starts the next name
							attr = u32(dialect == 2) << 1
							break named
						}
						if expect == 1 {
							// Ballerina `resource function get path()`: the accessor
							hl = TOKEN_KEYWORD
							if dialect == 4 && p > rhs && (is_ident_start(c2) || in_set(c2, {'.', '/', '['})) {
								break named
							}
							// `proc Point.norm()`: the receiver type before the name
							hl = TOKEN_TYPE
							if c3 == '.' {
								break named
							}
							hl = TOKEN_FUNCTION_DEFINITION
							expect = 0
							break named
						}
						if expect == 2 {
							hl = TOKEN_TYPE
							expect = 0
							break named
						}
						// Move `has key, store`
						if expect == 5 {
							hl = TOKEN_TYPE_BUILTIN
							break named
						}
						if (expect & u32((expect & 3) == 3)) != 0 {
							hl = TOKEN_NAMESPACE
							// the path goes on after `::`, `.`, or an import's `/`
							if c3 == '.' || c3 == ':' && byte_in_range(h, rhs + 1) == ':' || c3 == '/' && expect == 7 {
								break named
							}
							// the last segment of an import is a module or a type
							if expect == 7 && is_upper(c) {
								hl = TOKEN_TYPE
							}
							// a list goes on after `,`: `use IO, Math;`
							if c2 == ',' {
								break named
							}
							expect = 0
							break named
						}
						if expect == 4 {
							expect = 0
							hl = TOKEN_FUNCTION_DEFINITION
							if c2 == '(' || c2 == '[' {
								break named
							}
						}
						expect = 0
						// calls, and Move macros `assert!(`
						hl = TOKEN_FUNCTION_METHOD if member == 1 else TOKEN_FUNCTION
						if c2 == '(' {
							break named
						}
						// a generic member call: Move `vector::empty<u64>()`,
						// Cadence `storage.borrow<&T>(`
						if member != 0 && c3 == '<' && !is_upper(c) {
							break named
						}
						hl = TOKEN_FUNCTION
						if c2 == '!' && byte_in_range(h, p + 1) == '(' {
							break named
						}
						// module paths: Move `coin::value`, Ballerina `http:Listener`
						hl = TOKEN_NAMESPACE
						if c3 == ':' {
							p = byte_in_range(h, rhs + 1)
							if dialect == 0 && p == ':' && !is_upper(c) {
								break named
							}
							if dialect == 4 && is_ident_start(p) {
								break named
							}
						}
						hl = TOKEN_CONSTANT
						if lex_is_const_case(h, lhs, rhs) {
							break named
						}
						hl = TOKEN_TYPE
						if is_upper(c) {
							break named
						}
						hl = TOKEN_PROPERTY if member != 0 else TOKEN_VARIABLE
					}
					emit(h, hl, lhs, rhs)
					break tail_m
				}
				// a number keeps a pending capture: `module 0x1::coin`
				if is_digit(c) || c == '.' && is_digit(c2) {
					lex_scan_number(h)
					emit(h, TOKEN_NUMBER, lhs, h.ptr)
					break tail_m
				}
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					h.ptr = lhs + 1
					// Ballerina `{|` closed records
					if dialect == 4 && c == '{' && c2 == '|' {
						h.ptr += 1
					}
					if interp != 0 {
						p = interp_str & 0x2000
						if c == ('(' if p != 0 else '{') {
							interp += 1
						}
						if c == (')' if p != 0 else '}') {
							interp -= 1
							if interp == 0 {
								// the bracket that closes the template returns to the string
								emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
								str = interp_str
								seg = h.ptr
								break tail_e
							}
						}
					}
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					// V `fn (r T) name(`: a paren right after `fn` opens a receiver,
					// and a name after its `)` on the same line may be the method
					if c == '(' && expect == 1 {
						recv = true
					}
					if c == ')' && recv {
						recv = false
						if is_ident_start(byte_in_range(h, lex_skip_space_at(h, h.ptr))) {
							expect = 4
							break tail_m
						}
					}
					if c == '{' || c == '}' {
						recv = false
					}
					attr = 0
					break tail_e
				}
				if c == ',' || c == ';' {
					h.ptr = lhs + 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					if c == ';' {
						recv = false
						if attr == 2 {
							attr = 1
						}
					}
					// lists go on: `has key, store`, `use IO, Math`
					if c == ',' && (expect == 5 || (expect & 3) == 3) {
						break tail_m
					}
					break tail_e
				}
				if c == ':' {
					// V `:=`
					if c2 == '=' {
						h.ptr = lhs + 2
						emit(h, TOKEN_OPERATOR, lhs, h.ptr)
						break tail_e
					}
					h.ptr = lhs + (2 if c2 == ':' else 1)
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					if c2 != ':' {
						break tail_e
					}
					// `::` puts the next name in path position; a namespace capture goes on
					if (expect & 3) != 3 {
						expect = 0
					}
					member = 2
					continue
				}
				// `.` puts the next name in member position and keeps a pending
				// capture (`proc Point.norm`, `import net.http`); `..`, `..<`, and
				// `...` are operators
				if c == '.' {
					if c2 == '.' {
						h.ptr = lhs + (3 if c3 == '.' || c3 == '<' else 2)
						emit(h, TOKEN_OPERATOR, lhs, h.ptr)
						break tail_e
					}
					h.ptr = lhs + 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					member = 1
					continue
				}
				if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					if c == '/' {
						// Ballerina `service /hello/world on`: the service path
						if expect == 6 {
							h.ptr = lhs
							for {
								h.ptr += 1
								scan_ident_run(h, '-')
								if byte_in_range(h, h.ptr) != '/' {
									break
								}
							}
							emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
							break tail_e
						}
						// Cadence storage paths `/storage/vault`
						if dialect == 1 && is_ident_start(c2) {
							h.ptr = lhs + 1
							scan_ident_run(h, '_')
							p = h.ptr - lhs
							if byte_in_range(h, h.ptr) == '/' && (p == 8 && (match_at(h, lhs + 1, "storage") || match_at(h, lhs + 1, "private")) ||
								p == 7 && match_at(h, lhs + 1, "public")) {
								h.ptr += 1
								scan_ident_run(h, '_')
								emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
								break tail_e
							}
							h.ptr = lhs
						}
					}
					// Ballerina `|}` closed records
					if dialect == 4 && c == '|' && c2 == '}' {
						h.ptr = lhs + 2
						emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
						break tail_e
					}
					h.ptr = lhs + 1
					for {
						c2 = byte_in_range(h, h.ptr)
						if !in_set(c2, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
							break
						}
						// a comment opener ends the run
						c3 = byte_in_range(h, h.ptr + 1)
						if c2 == '/' && (c3 == '/' || c3 == '*') {
							break
						}
						h.ptr += 1
					}
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					// an import path goes on after `/`: `import ballerina/http`
					if expect == 7 {
						break tail_m
					}
					break tail_e
				}
				h.ptr = lhs + 1
				emit(h, TOKEN_NONE, lhs, h.ptr)
			}
			expect = 0
		}
		member = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.curly_impl,
			Curly_Impl_Carry{expect = expect, member = member, attr = attr, recv = recv, str = str, seg = seg, interp = interp, interp_str = interp_str})
		h.stream_depth = false
	}
}
