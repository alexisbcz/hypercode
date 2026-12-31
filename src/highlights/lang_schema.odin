// Ported from pierre/packages/highlights/src/langs/schema.wat (Apache-2.0)
#+private
package highlights

// Each value is the token in the low byte and the next-name capture in
// bits 8-9: 1 type, 2 function, 3 namespace. Bit 10 marks a declaration
// whose `{` block lists cases, which are constants.
wit_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "interface world record resource type"},
	{TOKEN_KEYWORD_DECLARATION + 1280, "variant enum flags"},
	{TOKEN_KEYWORD_DECLARATION + 768, "package"},
	{TOKEN_KEYWORD_DECLARATION, "func constructor"},
	{TOKEN_KEYWORD_IMPORT, "use import export include"},
	{TOKEN_KEYWORD, "with as from static async"},
	{TOKEN_TYPE_BUILTIN, "bool char string float32 float64 borrow own result option list tuple future stream"},
}}

@(init, private = "file")
wit_words_init :: proc "contextless" () {
	keyword_table_init(&wit_words)
}

smithy_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256,
		"structure service operation resource union list set map string blob boolean byte short " +
		"integer long float double bigInteger bigDecimal timestamp document"},
	{TOKEN_KEYWORD_DECLARATION + 1280, "enum intEnum"},
	{TOKEN_KEYWORD_DECLARATION + 768, "namespace"},
	{TOKEN_KEYWORD_IMPORT, "use"},
	{TOKEN_KEYWORD, "metadata apply with for"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
}}

@(init, private = "file")
smithy_words_init :: proc "contextless" () {
	keyword_table_init(&smithy_words)
}

pkl_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "class typealias"},
	{TOKEN_KEYWORD_DECLARATION + 512, "function"},
	{TOKEN_KEYWORD_DECLARATION + 768, "module"},
	{TOKEN_KEYWORD_IMPORT, "import"},
	{TOKEN_KEYWORD, "amends extends local hidden const fixed abstract open external new let throw trace read"},
	{TOKEN_KEYWORD_CONTROL, "when for in if else"},
	{TOKEN_KEYWORD_OPERATOR, "is as"},
	{TOKEN_VARIABLE_SPECIAL, "this outer super"},
	{TOKEN_TYPE_BUILTIN, "unknown nothing"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
}}

@(init, private = "file")
pkl_words_init :: proc "contextless" () {
	keyword_table_init(&pkl_words)
}

cue_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 768, "package"},
	{TOKEN_KEYWORD_IMPORT, "import"},
	{TOKEN_KEYWORD, "let"},
	{TOKEN_KEYWORD_CONTROL, "for in if"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_TYPE_BUILTIN,
		"bool int int8 int16 int32 int64 int128 uint uint8 uint16 uint32 uint64 uint128 float " +
		"float32 float64 string bytes number rune"},
}}

@(init, private = "file")
cue_words_init :: proc "contextless" () {
	keyword_table_init(&cue_words)
}

zs_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION, "val var global static zenConstructor"},
	{TOKEN_KEYWORD_DECLARATION + 512, "function"},
	{TOKEN_KEYWORD_DECLARATION + 256, "zenClass"},
	{TOKEN_KEYWORD_IMPORT + 768, "import"},
	{TOKEN_KEYWORD_CONTROL, "if else for while return break continue in"},
	{TOKEN_KEYWORD_OPERATOR + 256, "as"},
	{TOKEN_KEYWORD_OPERATOR, "has instanceof to"},
	{TOKEN_VARIABLE_SPECIAL, "this"},
	{TOKEN_TYPE_BUILTIN, "void bool byte short int long float double string any"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "null"},
	{TOKEN_PREPROC, "#loader #priority #modloaded #norun #debug #ignoreBracketErrors"},
}}

@(init, private = "file")
zs_words_init :: proc "contextless" () {
	keyword_table_init(&zs_words)
}

// WIT, Smithy, Pkl, CUE, and ZenScript: curly-brace declaration languages
// with one lexer. `d` selects the dialect: 0 WIT, 1 Smithy, 2 Pkl, 3 CUE,
// 4 ZenScript.
hl_wit :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_WIT)
	hl_schema_impl(h, 0)
}

hl_smithy :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SMITHY)
	hl_schema_impl(h, 1)
}

hl_pkl :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PKL)
	hl_schema_impl(h, 2)
}

hl_cue :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CUE)
	hl_schema_impl(h, 3)
}

hl_zenscript :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_ZENSCRIPT)
	hl_schema_impl(h, 4)
}

// The keyword table value of [lhs,rhs) for dialect `d`, or -1.
schema_word :: proc(h: ^Lexer, d, lhs, rhs: u32) -> u32 {
	if d == 0 {
		return keyword_value(h, &wit_words, lhs, rhs)
	}
	if d == 1 {
		return keyword_value(h, &smithy_words, lhs, rhs)
	}
	if d == 2 {
		return keyword_value(h, &pkl_words, lhs, rhs)
	}
	if d == 3 {
		return keyword_value(h, &cue_words, lhs, rhs)
	}
	return keyword_value(h, &zs_words, lhs, rhs)
}

// Whether `h_` `#` bytes start at `p`, as Pkl and CUE custom string
// delimiters need after a closing quote or a backslash.
schema_hashes :: proc(h: ^Lexer, p, h_: u32) -> bool {
	p := p
	h_ := h_
	for h_ != 0 {
		if byte_in_range(h, p) != '#' {
			return false
		}
		p += 1
		h_ -= 1
	}
	return true
}

// Scan the body of the string that `str` describes from `h.ptr`: the quote in
// the low byte, bit 8 for a triple quote, and the `#` count above. Emit
// text as string and escapes as string.escape. Return 0 after the closing
// delimiter or at the line break that ends a one-line string, `str` when
// the body continues in the next chunk, or -1 at an interpolation `\(`
// that `interp` allows, with `h.ptr` left on the backslash.
schema_string_body :: proc(h: ^Lexer, str: u32, interp: bool) -> u32 {
	cont: bool
	q := str & 255
	triple := ((str >> 8) & 1) != 0
	h_ := str >> 9
	seg := h.ptr
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, q, true, !triple)
		if h.ptr >= h.end {
			emit(h, TOKEN_STRING, seg, h.ptr)
			// a one-line string continues only after an escaped line break
			return str if triple || cont && h.ptr == seg else 0
		}
		c := byte_at(h, h.ptr)
		p: u32
		if c == q {
			p = h.ptr + 1
			if triple {
				p = p + 2 if byte_in_range(h, p) == q && byte_in_range(h, p + 1) == q else 0
			}
			if p != 0 && schema_hashes(h, p, h_) {
				h.ptr = p + h_
				break
			}
			h.ptr += 1
			continue
		}
		// a raw line break ends a one-line string, unconsumed
		if c != '\\' {
			break
		}
		p = h.ptr + 1
		if !schema_hashes(h, p, h_) {
			h.ptr = p
			continue
		}
		p += h_
		emit(h, TOKEN_STRING, seg, h.ptr)
		c = byte_in_range(h, p)
		if interp && c == '(' {
			return NONE
		}
		e := lex_escape_end(h, p - 1)
		// `\u{1F600}`, `A`, `\U0001F600`, `\x41`
		if (c | ' ') == 'u' || c == 'x' {
			p += 1
			if byte_in_range(h, p) == '{' {
				p = scan_hex_run(h, p + 1, 8)
				p += u32(byte_in_range(h, p) == '}')
			} else {
				p = scan_hex_run(h, p, 2 if c == 'x' else (8 if c == 'U' else 4))
			}
			if p > e {
				e = p
			}
		}
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = e
		c = byte_at(h, e - 1)
		cont = is_newline(c)
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return 0
}

// Saved when a chunk ends and loaded when the next one starts.
Schema_Impl_Carry :: struct #packed {
	str, interp, expect, ctx, paren, angle, block, opens: u32,
}

// Saved when the main loop stops inside a long line.
Schema_Impl_Locals :: struct #packed {
	d, str, interp, expect, ctx, paren, angle, block, opens: u32,
	stream_root: bool,
}

// `str` is an open string body (see `schema_string_body`), resumed at the top
// of the loop. `interp` holds an open `\(` interpolation: its paren depth
// in the low byte and the enclosing string above, restored at the
// closing `)`. `ctx` is 1 after `.`, 2 in a type position (after `:` in
// WIT, Smithy, and Pkl, or after a WIT operator), and `expect` the next-name
// capture of a keyword. `opens` marks a case declaration until its `{`, and
// `block` that case block. `angle` counts WIT `<` brackets.
hl_schema_impl :: proc(h: ^Lexer, d: u32) {
	d := d
	lhs, hl, str, interp, expect, ctx, paren, angle: u32
	block, opens: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Schema_Impl_Locals)^
		d = saved.d
		str = saved.str
		interp = saved.interp
		expect = saved.expect
		ctx = saved.ctx
		paren = saved.paren
		angle = saved.angle
		block = saved.block
		opens = saved.opens
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.schema_impl
			str = saved.str
			interp = saved.interp
			expect = saved.expect
			ctx = saved.ctx
			paren = saved.paren
			angle = saved.angle
			block = saved.block
			opens = saved.opens
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Schema_Impl_Locals)^ = {d = d, str = str, interp = interp, expect = expect, ctx = ctx,
				paren = paren, angle = angle, block = block, opens = opens, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		p: u32
		if str != 0 {
			if h.ptr >= h.end {
				break
			}
			p = schema_string_body(h, str, interp == 0 && d - 2 <= 1)
			ctx = 0
			if i32(p) >= 0 {
				str = p
				continue
			}
			// `\(` or `\#(`: its `)` returns to this string
			lhs = h.ptr
			h.ptr = lhs + (str >> 9) + 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			interp = 1 | (str << 8)
			str = 0
			continue
		}
		nctx: u32 = 0
		emit_block: {
			c: u32
			c2: u32
			gap: u32
			rhs: u32
			g: u32
			word: {
				gap = h.ptr
				scan_whitespace(h)
				emit_gap(h, gap, h.ptr)
				if h.ptr >= h.end {
					break
				}
				lhs = h.ptr
				c = byte_at(h, lhs)
				c2 = byte_in_range(h, lhs + 1)
				h.ptr = lhs + 1
				if c == '/' {
					if c2 == '/' {
						h.ptr = lhs
						lex_line_comment(h, 2, TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 2) == '/' else TOKEN_COMMENT)
						continue
					}
					// Smithy and CUE have no block comments
					if c2 == '*' && d != 1 && d != 3 {
						h.ptr = lhs
						lex_block_comment(h, 2, TOKEN_COMMENT)
						continue
					}
				}
				// strings: `"`, `'` in CUE and ZenScript, triple quotes in Smithy,
				// Pkl, and CUE, and `#"…"#` custom delimiters in Pkl and CUE
				p = lhs
				if c == '#' && d - 2 <= 1 {
					for {
						p += 1
						if byte_in_range(h, p) != '#' {
							break
						}
					}
				}
				g = byte_in_range(h, p)
				if d != 0 && (g == '"' || g == '\'' && d >= 3) {
					c = u32(d - 1 < 3 && byte_in_range(h, p + 1) == g && byte_in_range(h, p + 2) == g)
					rhs = p - lhs
					if rhs > 255 {
						rhs = 255
					}
					h.ptr = p + (c << 1) + 1
					emit(h, TOKEN_STRING, lhs, h.ptr)
					str = g | ((c << 8) | (rhs << 9))
					ctx = 0
					continue
				}
				if c == '#' {
					// CUE definitions: `#Service`
					if d == 3 && is_name_start(c2) {
						lex_scan_ident(h)
						hl = TOKEN_TYPE
						break emit_block
					}
					// ZenScript: a known preprocessor line, else a comment
					if d == 4 {
						lex_scan_ident(h)
						hl = TOKEN_PREPROC if schema_word(h, d, lhs, h.ptr) == TOKEN_PREPROC else TOKEN_COMMENT
						h.ptr = lhs
						lex_line_comment(h, 0, hl)
						continue
					}
					if p > lhs + 2 {
						h.ptr = p - 1
					}
					nctx = 2
					hl = TOKEN_PUNCTUATION_DELIMITER
					break emit_block
				}
				if d == 3 {
					if c == '_' {
						// bottom `_|_` and hidden definitions `_#Name`
						if c2 == '|' && byte_in_range(h, lhs + 2) == '_' {
							h.ptr = lhs + 3
							hl = TOKEN_CONSTANT_BUILTIN
							break emit_block
						}
						if c2 == '#' {
							h.ptr = lhs + 2
							lex_scan_ident(h)
							hl = TOKEN_TYPE
							break emit_block
						}
					}
				}
				if c == '@' {
					hl = TOKEN_PUNCTUATION_DELIMITER
					if !is_name_start(c2) {
						break emit_block
					}
					// Smithy traits may use shape ids: `@smithy.api#required`
					scan_ident_run(h, '.' if d == 1 else '$')
					if d == 1 && byte_in_range(h, h.ptr) == '#' {
						h.ptr += 1
						scan_ident_run(h, '.')
					}
					hl = TOKEN_ATTRIBUTE
					break emit_block
				}
				// Smithy `version`: "2"` control statements and `member` targets
				if c == '$' && d == 1 {
					scan_ident_run(h, '_')
					hl = TOKEN_PREPROC if byte_in_range(h, lex_skip_space_at(h, h.ptr)) == ':' else TOKEN_PROPERTY
					break emit_block
				}
				// WIT `%keyword` names and Pkl backquoted names
				if c == '%' && d == 0 {
					if is_name_start(c2) {
						c = '_'
					}
				}
				if c == '`' && d == 2 {
					h.ptr = scan_find_special(h, h.ptr, h.end, 96, false, true)
					h.ptr += u32(byte_in_range(h, h.ptr) == '`')
					break word
				}
				if is_ident_start(c) {
					h.ptr = lhs
					if d == 0 {
						// kebab-case: `input-stream` is one name, `x->` is not
						h.ptr = lhs + 1
						scan_ident_run(h, '-')
						for {
							if byte_at(h, h.ptr - 1) == '-' {
								h.ptr -= 1
							} else {
								break
							}
						}
						break word
					}
					if d == 1 {
						// a dotted Smithy namespace is one name
						scan_ident_run(h, '_')
						if byte_in_range(h, h.ptr) == '.' {
							scan_ident_run(h, '.')
							nctx = 3
						}
						break word
					}
					lex_scan_ident(h)
					break word
				}
				if is_digit(c) || c == '.' && is_digit(c2) {
					h.ptr = lhs
					lex_scan_number(h)
					hl = TOKEN_NUMBER
					break emit_block
				}
				// ZenScript bracket handlers: `<minecraft:dirt:1>` is one token
				if d == 4 && c == '<' && is_name_start(c2) {
					p = h.ptr
					g = 0
					for {
						c2 = byte_in_range(h, p)
						if c2 <= ' ' {
							break
						}
						if c2 == '<' {
							break
						}
						if c2 == '>' {
							if g == 0 {
								break
							}
							h.ptr = p + 1
							hl = TOKEN_STRING_SPECIAL
							break emit_block
						}
						g |= u32(c2 == ':')
						p += 1
					}
				}
				// punctuation and operators end a pending capture, except a dot
				// inside a dotted namespace
				p = expect
				expect = 0
				hl = TOKEN_PUNCTUATION_BRACKET
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					if c == '(' {
						paren += 1
						if interp != 0 && (interp & 255) < 255 {
							interp += 1
						}
					}
					if c == ')' {
						if (interp & 255) == 1 {
							str = interp >> 8
							interp = 0
							hl = TOKEN_PUNCTUATION_SPECIAL
							break emit_block
						}
						if interp != 0 {
							interp -= 1
						}
						if paren != 0 {
							paren -= 1
						}
					}
					if c == '{' {
						// WIT `use a.{b, c}` lists types
						block = 2 if ctx == 1 else opens
						opens = 0
						angle = 0
					}
					if c == '}' {
						block = 0
						opens = 0
						angle = 0
					}
					break emit_block
				}
				if d == 0 && (c == '<' || c == '>') {
					angle = angle + 1 if c == '<' else angle - u32(angle != 0)
					break emit_block
				}
				hl = TOKEN_PUNCTUATION_DELIMITER
				if c == '.' {
					if c2 == '.' {
						h.ptr = lhs + u32(byte_in_range(h, lhs + 2) == '.') + 2
						hl = TOKEN_OPERATOR
						break emit_block
					}
					nctx = 1
					if p == 3 {
						expect = 3
					}
					break emit_block
				}
				if c == ':' {
					if c2 == '=' {
						h.ptr = lhs + 2
						hl = TOKEN_OPERATOR
						break emit_block
					}
					// WIT `wasi:http` continues a package path
					nctx = 3 if d == 0 && is_name_start(c2) else u32(d <= 2) << 1
					break emit_block
				}
				if c == ',' || c == ';' {
					if c == ';' {
						opens = 0
						angle = 0
					}
					break emit_block
				}
				if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					// stop before a comment: `=//`
					for {
						c = byte_in_range(h, h.ptr)
						if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
							break
						}
						if c == '/' && (byte_in_range(h, h.ptr + 1) == '/' || byte_in_range(h, h.ptr + 1) == '*') {
							break
						}
						h.ptr += 1
					}
					// WIT `->` and `=` lead to a type, `/` to an interface name
					if d == 0 {
						nctx = 3 if byte_at(h, lhs) == '/' else 2
					}
					hl = TOKEN_OPERATOR
					break emit_block
				}
				h.ptr = utf8_span_end(h, h.ptr, h.end)
				hl = TOKEN_NONE
				break emit_block
			}
			// a name in [lhs,ptr); `nctx` 3 marks a dotted Smithy name
			rhs = h.ptr
			p = lex_skip_space_at(h, rhs)
			c2 = byte_in_range(h, p)
			g = nctx
			nctx = 0
			classified: {
				// a member after `.`, unless it continues a dotted namespace
				if ctx == 1 && expect != 3 {
					hl = TOKEN_FUNCTION if c2 == '(' else TOKEN_PROPERTY
					break classified
				}
				hl = TOKEN_NAMESPACE
				if ctx == 3 {
					break classified
				}
				// a label: `name:`, CUE `name?:` and `name!:`; not in ZenScript,
				// where `:` is part of `? :`
				gap = u32(d != 4 && (c2 == ':' || d == 3 && (c2 == '?' || c2 == '!') && byte_in_range(h, p + 1) == ':'))
				// a function name after `function` may be a type keyword: `double`
				if (gap | u32(expect == 2)) == 0 {
					hl = schema_word(h, d, lhs, rhs)
					if i32(hl) >= 0 {
						// `module.output` is a reference, not a declaration
						if c2 != '.' {
							expect = (hl >> 8) & 3
						}
						opens |= (hl >> 10)
						hl &= 255
						break classified
					}
				}
				c = byte_at(h, lhs)
				rhs = u32(is_upper(c))
				if expect != 0 {
					hl = TOKEN_FUNCTION_DEFINITION if expect == 2 else (TOKEN_TYPE if expect == 1 ||
						rhs != 0 else TOKEN_NAMESPACE)
					if expect != 3 || c2 != '.' {
						expect = 0
					}
					break classified
				}
				if gap != 0 {
					if d == 0 {
						// `wasi:http` names a package; `name: func` a function
						hl = TOKEN_NAMESPACE
						if byte_at(h, h.ptr) == ':' && is_name_start(byte_in_range(h, h.ptr + 1)) {
							break classified
						}
						p = load32(h, lex_skip_space_at(h, p + 1))
						hl = TOKEN_FUNCTION_DEFINITION
						if p == pack32("func") || p == pack32("stat") || p == pack32("asyn") {
							break classified
						}
					}
					hl = TOKEN_VARIABLE_PARAMETER if paren != 0 else TOKEN_PROPERTY
					break classified
				}
				hl = TOKEN_NAMESPACE
				// WIT `wasi:http/types@0.2.0`, Smithy `smithy.api#String`
				if d == 0 && (c2 == '/' || c2 == '@') {
					break classified
				}
				if d == 1 && (g == 3 || byte_in_range(h, h.ptr) == '#') {
					break classified
				}
				hl = TOKEN_TYPE_BUILTIN
				// CUE top `_`; WIT `u8`, `s64`, `f32`
				if d == 3 && c == '_' && h.ptr == lhs + 1 {
					break classified
				}
				if d == 0 && h.ptr - lhs <= 3 && is_digit(byte_at(h, lhs + 1)) && is_digit(byte_at(h, h.ptr - 1)) &&
					in_set(c, {'f', 's', 'u'}) {
					break classified
				}
				hl = TOKEN_CONSTANT
				if block == 1 && paren == 0 && ctx != 2 {
					break classified
				}
				if lex_is_const_case(h, lhs, h.ptr) {
					break classified
				}
				hl = TOKEN_TYPE
				if (rhs & u32(d != 3)) != 0 {
					break classified
				}
				hl = TOKEN_FUNCTION
				if c2 == '(' {
					break classified
				}
				hl = TOKEN_TYPE
				if ctx == 2 || angle != 0 || d == 0 && block != 0 {
					break classified
				}
				// Pkl members: `name = value`, `name { … }`
				hl = TOKEN_PROPERTY
				if d == 2 && (c2 == '{' || c2 == '=' && byte_in_range(h, p + 1) != '=') {
					break classified
				}
				hl = TOKEN_VARIABLE
			}
		}
		emit(h, hl, lhs, h.ptr)
		ctx = nctx
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.schema_impl,
			Schema_Impl_Carry{str = str, interp = interp, expect = expect, ctx = ctx, paren = paren, angle = angle, block = block, opens = opens})
		h.stream_depth = false
	}
}
