// Ported from pierre/packages/highlights/src/langs/nim.wat (Apache-2.0)
#+private
package highlights

// Group values carry the token. Routine words add 256: the next name is a
// definition and its parameter list is marked. Import words add 512: names
// are modules until the statement ends. `raise` shares its hash features
// with `range`, and `export` with `except`, so `hl_nim` matches those two
// directly.
nim_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "proc func method iterator converter macro template"},
	{TOKEN_KEYWORD_DECLARATION, "var let const type"},
	{TOKEN_KEYWORD_IMPORT + 512, "import include from"},
	{TOKEN_KEYWORD_CONTROL, "if when case elif else for while continue break return yield try except finally"},
	{TOKEN_KEYWORD_OPERATOR, "and or xor not div mod shl shr as of in notin is isnot cast"},
	{TOKEN_KEYWORD,
		"addr asm bind block concept defer discard distinct do enum mixin object out ptr ref " +
		"static tuple using"},
	{TOKEN_BOOLEAN, "true false on off"},
	{TOKEN_CONSTANT_BUILTIN, "nil"},
	{TOKEN_VARIABLE_SPECIAL, "result"},
	{TOKEN_TYPE_BUILTIN,
		"int int8 int16 int32 int64 uint uint8 uint16 uint32 uint64 float float32 float64 bool " +
		"char string cstring pointer void auto untyped typed typedesc seq array set openArray " +
		"varargs range byte"},
	// command-call builtins: `echo x` has no `(` to mark it a call
	{TOKEN_FUNCTION, "echo inc dec assert doAssert"},
}}

@(init, private = "file")
nim_words_init :: proc "contextless" () {
	keyword_table_init(&nim_words)
}

// The end of the escape at backslash `p`: `\xHH`, `\uHHHH`, `\u{H..}`, a
// decimal code such as `\65`, or one character. A backslash before a line
// break escapes nothing: Nim strings never continue on the next line.
nim_escape_end :: proc(h: ^Lexer, p: u32) -> u32 {
	if p + 1 < h.end {
		c := byte_at(h, p + 1)
		if is_newline(c) {
			return p + 1
		}
		if (c | ' ') == 'x' {
			return scan_hex_run(h, p + 2, 2)
		}
		q: u32
		if (c | ' ') == 'u' {
			q = p + 2
			if byte_in_range(h, q) != '{' {
				return scan_hex_run(h, q, 4)
			}
			q = scan_hex_run(h, q + 1, 8)
			return q + 1 if byte_in_range(h, q) == '}' else q
		}
		if is_digit(c) {
			q = p + 2
			for is_digit(byte_in_range(h, q)) {
				q += 1
			}
			return q
		}
	}
	return lex_escape_end(h, p)
}

// Scan a raw string body from `h.ptr` and emit [`lhs`, `h.ptr`). `""` is a quote;
// one `"` ends the string, and a line break ends it unterminated.
nim_raw_string :: proc(h: ^Lexer, lhs: u32) {
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, '"', false, true)
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) != '"' {
			break
		}
		h.ptr += 1
		if byte_in_range(h, h.ptr) != '"' {
			break
		}
		h.ptr += 1
	}
	emit(h, TOKEN_STRING, lhs, h.ptr)
}

// Scan a `"""` body from `h.ptr` through its closing quotes - the last three
// of a run of three or more - and emit [`lhs`, `h.ptr`). Return 1 when the
// body runs to `h.end` unclosed.
nim_triple :: proc(h: ^Lexer, lhs: u32) -> bool {
	open := true
	for {
		h.ptr = lex_find_byte(h, h.ptr, '"')
		if h.ptr >= h.end {
			break
		}
		p := h.ptr
		for {
			h.ptr += 1
			if byte_in_range(h, h.ptr) != '"' {
				break
			}
		}
		if h.ptr - p < 3 {
			continue
		}
		open = false
		break
	}
	emit(h, TOKEN_STRING, lhs, h.ptr)
	return open
}

// Scan a `#[ ]#` comment from `h.ptr` and emit [`lhs`, `h.ptr`). `state` is the open
// depth, plus 0x10000 for a `##[ ]##` doc comment, which also takes the `#`
// after its last `]#`. Return the state still open at `h.end`, or 0.
nim_block_comment :: proc(h: ^Lexer, lhs, state: u32) -> u32 {
	doc := state & 0x10000
	depth := lex_nested_scan(h, state & 0xffff, pack32("#["), pack32("]#"))
	if depth == 0 && doc != 0 && byte_in_range(h, h.ptr) == '#' {
		h.ptr += 1
	}
	emit(h, TOKEN_COMMENT_DOC if doc != 0 else TOKEN_COMMENT, lhs, h.ptr)
	return depth | doc if depth != 0 else 0
}

// Saved when a chunk ends and loaded when the next one starts.
Nim_Carry :: struct #packed {
	after_decl, after_dot, triple: bool,
	comment, depth, import_, pragma: u32,
}

// Saved when the main loop stops inside a long line.
Nim_Locals :: struct #packed {
	after_decl, after_dot, triple, stream_root: bool,
	comment, def_end, depth, import_, name_end, pragma: u32,
}

hl_nim :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_NIM)
	// the next name defines a routine
	after_decl: bool
	after_dot: bool
	// a block comment open across chunks (`nim_block_comment` state)
	comment: u32
	// end of a definition name: a `*` there exports it
	def_end: u32
	// open brackets
	depth: u32
	// 1 names are modules until the line ends, 2 after a comma
	import_: u32
	lhs, tok: u32
	// end of the last name, for an adjacent export `*`
	name_end: u32
	// inside `{. .}`: 1 a pragma name is due, 2 after it
	pragma: u32
	// a `"""` string open across chunks
	triple: bool
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Nim_Locals)^
		after_decl = saved.after_decl
		after_dot = saved.after_dot
		comment = saved.comment
		def_end = saved.def_end
		depth = saved.depth
		import_ = saved.import_
		name_end = saved.name_end
		pragma = saved.pragma
		triple = saved.triple
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.nim
			after_decl = saved.after_decl
			after_dot = saved.after_dot
			comment = saved.comment
			depth = saved.depth
			import_ = saved.import_
			pragma = saved.pragma
			triple = saved.triple
		}
		// name positions belong to one chunk
		def_end = 0
		name_end = 0
		if comment != 0 {
			comment = nim_block_comment(h, h.ptr, comment)
		}
		if triple {
			triple = nim_triple(h, h.ptr)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Nim_Locals)^ = {after_decl = after_decl, after_dot = after_dot, comment = comment,
				def_end = def_end, depth = depth, import_ = import_, name_end = name_end, pragma = pragma, triple = triple,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		emit_block: {
			gap := h.ptr
			scan_whitespace(h)
			// an import statement ends at a line break outside brackets unless
			// its last token was a comma
			if import_ == 1 && depth == 0 && lex_gap_has_break(h, gap, h.ptr) {
				import_ = 0
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, h.ptr)
			c2 := byte_in_range(h, h.ptr + 1)
			if c == '#' {
				if c2 == '[' {
					h.ptr += 2
					comment = nim_block_comment(h, lhs, 1)
					continue
				}
				if c2 == '#' && byte_in_range(h, h.ptr + 2) == '[' {
					h.ptr += 3
					comment = nim_block_comment(h, lhs, 0x10001)
					continue
				}
				lex_line_comment(h, 1, TOKEN_COMMENT_DOC if c2 == '#' else TOKEN_COMMENT)
				continue
			}
			// every other token consumes a pending definition or member position
			decl := after_decl
			after_decl = false
			dot := after_dot
			after_dot = false
			// a pending routine head survives only its export marker, its `[...]`
			// generic list, and its name on the way to the `(` of its parameters
			if h.sig_fn_pend && h.sig_fn_angle == 0 {
				if !in_set(c, {'(', '*', '[', '`'}) {
					h.sig_fn_pend = false
				}
			}
			p: u32
			if c == '"' {
				if c2 == '"' && byte_in_range(h, h.ptr + 2) == '"' {
					h.ptr += 3
					triple = nim_triple(h, lhs)
					continue
				}
				// ends at its quote or, unterminated, before the line break
				h.ptr += 1
				for {
					h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, true)
					if h.ptr >= h.end {
						break
					}
					c = byte_at(h, h.ptr)
					if c == '"' {
						h.ptr += 1
						break
					}
					if c != '\\' {
						break
					}
					emit(h, TOKEN_STRING, lhs, h.ptr)
					p = nim_escape_end(h, h.ptr)
					emit(h, TOKEN_STRING_ESCAPE, h.ptr, p)
					h.ptr = p
					lhs = p
				}
				tok = TOKEN_STRING
				break emit_block
			}
			// a character literal: `'a'`, `'\n'`; a lone `'` stays plain
			if c == '\'' {
				h.ptr += 1
				if c2 == '\\' {
					p = nim_escape_end(h, h.ptr)
				} else {
					p = utf8_span_end(h, h.ptr + 1, h.end)
				}
				if byte_in_range(h, p) == '\'' && !in_set(c2, {'\n', '\r', '\''}) {
					emit(h, TOKEN_STRING, lhs, h.ptr)
					emit(h, TOKEN_STRING_ESCAPE if c2 == '\\' else TOKEN_STRING, h.ptr, p)
					h.ptr = p + 1
					emit(h, TOKEN_STRING, p, h.ptr)
				} else {
					emit(h, TOKEN_NONE, lhs, h.ptr)
				}
				continue
			}
			if is_digit(c) {
				lex_scan_number(h)
				// a type suffix: `1'i32`, `0xff'u8`, `2.0'f64`
				if byte_in_range(h, h.ptr) == '\'' && is_ident_start(byte_in_range(h, h.ptr + 1)) {
					h.ptr += 1
					scan_ident_run(h, '_')
				}
				tok = TOKEN_NUMBER
				break emit_block
			}
			if c >= 0x80 || is_letter(c) || c == '_' {
				h.ptr += 1
				scan_ident_run(h, '_')
				// a string right after a name: `r"raw"` is one raw literal; any
				// other name calls a generalized raw literal such as `sql"..."`
				if byte_in_range(h, h.ptr) == '"' {
					p = h.ptr
					if p - lhs != 1 || (c | ' ') != 'r' {
						emit(h, TOKEN_FUNCTION, lhs, p)
						lhs = p
					}
					if byte_in_range(h, p + 1) == '"' && byte_in_range(h, p + 2) == '"' {
						h.ptr = p + 3
						triple = nim_triple(h, lhs)
					} else {
						h.ptr = p + 1
						nim_raw_string(h, lhs)
					}
					continue
				}
				g := NONE
				if !dot {
					g = keyword_value(h, &nim_words, lhs, h.ptr)
					// kept out of the table (see above); wide loads stay inside
					// the input slack
					if g == NONE && h.ptr - lhs == 5 {
						if match_at(h, lhs, "raise") {
							g = TOKEN_KEYWORD_CONTROL
						}
					}
					if g == NONE && h.ptr - lhs == 6 {
						if match_at(h, lhs, "export") {
							g = TOKEN_KEYWORD_IMPORT + 512
						}
					}
				}
				hl := g & 255
				classified: {
					if g != NONE {
						if (g >> 8) == 1 {
							after_decl = true
							h.sig_fn_pend = true
							h.sig_fn_angle = 0
						}
						if (g >> 8) == 2 {
							import_ = 1
						}
						break classified
					}
					name_end = h.ptr
					hl = TOKEN_FUNCTION_DEFINITION
					if decl {
						def_end = h.ptr
						h.sig_fn_pend = true
						h.sig_fn_angle = 0
						break classified
					}
					hl = TOKEN_NAMESPACE
					if import_ != 0 {
						import_ = 1
						break classified
					}
					hl = TOKEN_ATTRIBUTE
					if pragma == 1 {
						pragma = 2
						break classified
					}
					p = u32(byte_in_range(h, h.ptr) == '(')
					if dot {
						hl = TOKEN_FUNCTION_METHOD if p != 0 else TOKEN_PROPERTY
						break classified
					}
					// a name at the top level of a marked routine list after `(`,
					// `,`, or `;` is a parameter
					hl = TOKEN_VARIABLE_PARAMETER
					if sig_active(h) && h.sig_pattern && h.sig_obscure == 0 {
						break classified
					}
					if is_upper(c) {
						hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, h.ptr) else TOKEN_TYPE
						break classified
					}
					hl = TOKEN_FUNCTION if p != 0 else TOKEN_VARIABLE
				}
				emit(h, hl, lhs, h.ptr)
				h.sig_pattern = false
				continue
			}
			// an accent-quoted name: `+`, `type`
			if c == '`' {
				p = scan_find_special(h, h.ptr + 1, h.end, '`', false, true)
				if byte_in_range(h, p) == '`' {
					h.ptr = p + 1
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, lhs + 1)
					emit(h,
						TOKEN_FUNCTION_DEFINITION if decl else (TOKEN_FUNCTION if byte_in_range(h, h.ptr) == '(' else TOKEN_VARIABLE),
						lhs + 1, p)
					emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
					name_end = h.ptr
					if decl {
						def_end = h.ptr
						h.sig_fn_pend = true
						h.sig_fn_angle = 0
					}
					continue
				}
				h.ptr += 1
				tok = TOKEN_NONE
				break emit_block
			}
			// pragmas: `{.inline, raises: [].}`
			if c == '{' && c2 == '.' && byte_in_range(h, h.ptr + 2) != '.' {
				h.ptr += 2
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				pragma = 1
				continue
			}
			if pragma != 0 && c == '.' && c2 == '}' {
				h.ptr += 2
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				pragma = 0
				continue
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				// parameter machine: `(` may open the armed routine list and puts
				// the next name in parameter position; `[` right after the name
				// is a generic list; brackets inside a marked list obscure its
				// top level (types and default values)
				if c == '(' {
					h.sig_parens += 1
					if h.sig_fn_angle == 0 {
						if h.sig_fn_pend {
							sig_mark(h)
						}
						h.sig_fn_pend = false
					}
					h.sig_pattern = true
				} else {
					h.sig_pattern = false
					if c == ')' {
						if sig_active(h) {
							sig_unmark(h)
						}
						if h.sig_parens != 0 {
							h.sig_parens -= 1
						}
					} else if h.sig_fn_pend {
						if c == '[' {
							h.sig_fn_angle += 1
						} else if c == ']' {
							sig_fn_angle_drop(h, 1)
						} else {
							h.sig_fn_pend = false
						}
					} else if sig_active(h) {
						if in_set(c, {'[', '{'}) {
							h.sig_obscure += 1
						} else if h.sig_obscure != 0 {
							h.sig_obscure -= 1
						}
					}
				}
				if in_set(c, {'(', '[', '{'}) {
					depth += 1
				} else if depth != 0 {
					depth -= 1
				}
				h.ptr += 1
				tok = TOKEN_PUNCTUATION_BRACKET
				break emit_block
			}
			if c == ',' || c == ';' {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				// both separate parameters: `(a, b: int; c = 1)`
				h.sig_pattern = true
				if pragma == 2 {
					pragma = 1
				}
				if import_ != 0 {
					import_ = 2 if c == ',' else 0
				}
				continue
			}
			if in_set(c,
				{'!', '$', '%', '&', '*', '+', '-', '.', '/', ':', '<', '=', '>', '?', '@', '\\', '^', '|', '~'}) {
				h.sig_pattern = false
				// an export marker right after a name: `proc run*(`, `field*:
				// int`
				if c == '*' && lhs == name_end && (lhs == def_end ||
					in_set(c2, {'\t', '\n', '\r', ' ', ',', ':', '['})) {
					h.ptr += 1
					tok = TOKEN_PUNCTUATION_SPECIAL
					break emit_block
				}
				for {
					h.ptr += 1
					p = byte_in_range(h, h.ptr)
					if !in_set(p,
						{'!', '$', '%', '&', '*', '+', '-', '.', '/', ':', '<', '=', '>', '?', '@', '\\', '^', '|', '~'}) {
						break
					}
				}
				// a lone `.` or `:` is punctuation
				if h.ptr - lhs == 1 && (c == '.' || c == ':') {
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					after_dot = c == '.'
				} else {
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				}
				continue
			}
			h.ptr += 1
			tok = TOKEN_NONE
		}
		emit(h, tok, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.nim,
			Nim_Carry{after_decl = after_decl, after_dot = after_dot, comment = comment, depth = depth, import_ = import_, pragma = pragma, triple = triple})
		h.stream_depth = false
	}
}
