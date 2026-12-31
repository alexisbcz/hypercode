// Ported from pierre/packages/highlights/src/langs/imba.wat (Apache-2.0)
#+private
package highlights

// Token in the low seven bits. Bits 7-8: a `/` after the word is 0 a regex,
// 1 a division. Bits 9-11: the next name is 1 a function, 2 a class, 3 a
// property; 4 starts a style block; 5 opens `do` parameters.
imba_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"if elif else unless for in of while until loop switch when then try catch finally return " +
		"break continue await yield throw"},
	{TOKEN_KEYWORD_CONTROL + 2560, "do"},
	{TOKEN_KEYWORD_DECLARATION + 512, "def get set"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "class tag"},
	{TOKEN_KEYWORD_DECLARATION + 1536, "prop attr"},
	{TOKEN_KEYWORD_DECLARATION + 2048, "css"},
	{TOKEN_KEYWORD_DECLARATION, "extend let const var static declare"},
	{TOKEN_KEYWORD_IMPORT, "import export from as default"},
	{TOKEN_KEYWORD_OPERATOR, "new delete typeof isa and or not is isnt"},
	{TOKEN_BOOLEAN + 128, "true false yes no"},
	{TOKEN_CONSTANT_BUILTIN + 128, "null undefined"},
	{TOKEN_VARIABLE_SPECIAL + 128, "self this super global"},
}}

@(init, private = "file")
imba_words_init :: proc "contextless" () {
	keyword_table_init(&imba_words)
}

// Scan an Imba name from `h.ptr`: identifier bytes and inner dashes
// (`app-header`), but not a trailing dash (`x--`).
imba_name :: proc(h: ^Lexer) {
	scan_ident_run(h, '-')
	for byte_at(h, h.ptr - 1) == '-' {
		h.ptr -= 1
	}
}

// `lq`: the quote byte, plus 256 for `'''` or `"""`. Double quotes and
// backticks interpolate `{...}`. Returns 1 past the closer, 2 past `{`, 0
// at `h.end`.
imba_literal :: proc(h: ^Lexer, lq: u32) -> u32 {
	q := lq & 255
	seg := h.ptr
	for {
		h.ptr = scan_find3(h, h.ptr, q, '\\', q if q == 39 else '{')
		if h.ptr >= h.end {
			emit(h, TOKEN_STRING, seg, h.ptr)
			return 0
		}
		c := byte_at(h, h.ptr)
		if c == '\\' {
			emit(h, TOKEN_STRING, seg, h.ptr)
			e := lex_escape_end(h, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = e
			continue
		}
		if c == '{' {
			emit(h, TOKEN_STRING, seg, h.ptr)
			seg = h.ptr
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, seg, h.ptr)
			return 2
		}
		h.ptr += 1
		if (lq >> 8) != 0 {
			if byte_in_range(h, h.ptr) != q || byte_in_range(h, h.ptr + 1) != q {
				continue
			}
			h.ptr += 2
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		return 1
	}
}

// One token of a style block or of `[...]` tag modifiers, as Imba reads
// them: a name before `:` is a property (`bg@hover:`), and the values run to
// the next property. `value`: 0 in the selector before the first property.
// Returns the new `value`.
imba_css :: proc(h: ^Lexer, value: bool) -> bool {
	hl: u32
	lhs := h.ptr
	c := byte_at(h, lhs)
	c2 := byte_in_range(h, lhs + 1)
	p := lhs
	for p < h.end {
		hl = byte_at(h, p)
		if !in_set(hl, LETTERS | DIGITS | Byte_Set{'!', '$', '%', '-', '.', '@', '^', '_'}) {
			break
		}
		p += 1
	}
	if p > lhs && byte_in_range(h, p) == ':' && byte_in_range(h, p + 1) != ':' {
		emit(h, TOKEN_PROPERTY, lhs, p)
		h.ptr = p + 1
		emit(h, TOKEN_PUNCTUATION_DELIMITER, p, h.ptr)
		return true
	}
	h.ptr = lhs + 1
	emit_block: {
		if value {
			if is_digit(c) || (c == '.' || c == '-') && is_digit(c2) {
				lex_scan_number(h)
				if byte_in_range(h, h.ptr) == '%' {
					h.ptr += 1
				}
				hl = TOKEN_NUMBER
				break emit_block
			}
			if c == '#' {
				lex_scan_ident(h)
				hl = TOKEN_STRING_SPECIAL
				break emit_block
			}
			if c == '$' || c == '-' && c2 == '-' {
				imba_name(h)
				if h.ptr == lhs {
					h.ptr = lhs + 2
				}
				hl = TOKEN_VARIABLE
				break emit_block
			}
			if is_ident_start(c) {
				imba_name(h)
				hl = TOKEN_FUNCTION if byte_in_range(h, h.ptr) == '(' else TOKEN_CONSTANT_BUILTIN
				break emit_block
			}
		} else {
			if c == '.' || c == '%' {
				imba_name(h)
				hl = TOKEN_SELECTOR_CLASS
				break emit_block
			}
			if c == '#' {
				imba_name(h)
				hl = TOKEN_SELECTOR_ID
				break emit_block
			}
			if c == '@' || c == ':' {
				if c2 == ':' {
					h.ptr += 1
				}
				imba_name(h)
				hl = TOKEN_SELECTOR_PSEUDO
				break emit_block
			}
			if is_ident_start(c) {
				imba_name(h)
				hl = TOKEN_TAG
				break emit_block
			}
		}
		hl = TOKEN_PUNCTUATION_BRACKET
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			break emit_block
		}
		hl = TOKEN_PUNCTUATION_DELIMITER
		if c == ',' || c == ';' {
			break emit_block
		}
		hl = TOKEN_OPERATOR
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
			break emit_block
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		hl = TOKEN_NONE
	}
	emit(h, hl, lhs, h.ptr)
	return value
}

// Saved when a chunk ends and loaded when the next one starts.
Imba_Carry :: struct #packed {
	lq, iq, depth, css, tag, indent, prev, decl, params: u32,
	bol, member, param, value: bool,
}

// Saved when the main loop stops inside a long line.
Imba_Locals :: struct #packed {
	lq, iq, depth, css, tag, indent, prev, decl, params: u32,
	bol, member, param, value, stream_root: bool,
}

// State that crosses lines: `lq` the open string (see `imba_literal`), `iq` the
// string an interpolation suspends, `depth` its open braces, `css` the indent
// + 1 of the open style block, and `tag` the open tag literal: bits 0-1 are 1
// at an attribute, 2 in an attribute value, 3 before the tag name; bit 2 is
// set inside `[...]` modifiers; bits 8+ count the value's open brackets.
// Each line resets `prev` (a `/` is 0 a regex, 1 a division, 2 a regex only
// when spaced), `member`, `decl` (what the next name declares), `params` (1 a
// `(` list, 2 a `|` list, 3 to the line end, 4 before a list) with `param`
// (the next name is one), `value` (past the first property of a style line),
// and `indent`. A string that spans lines keeps them, so they are saved too.
hl_imba :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_IMBA)
	hl, lhs, lq, iq, depth, css, tag: u32
	bol: bool
	indent, prev: u32
	member: bool
	decl, params: u32
	param, value, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Imba_Locals)^
		lq = saved.lq
		iq = saved.iq
		depth = saved.depth
		css = saved.css
		tag = saved.tag
		bol = saved.bol
		indent = saved.indent
		prev = saved.prev
		member = saved.member
		decl = saved.decl
		params = saved.params
		param = saved.param
		value = saved.value
		stream_root = saved.stream_root
	} else {
		bol = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.imba
			lq = saved.lq
			iq = saved.iq
			depth = saved.depth
			css = saved.css
			tag = saved.tag
			bol = saved.bol
			indent = saved.indent
			prev = saved.prev
			member = saved.member
			decl = saved.decl
			params = saved.params
			param = saved.param
			value = saved.value
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Imba_Locals)^ = {lq = lq, iq = iq, depth = depth, css = css, tag = tag, bol = bol,
				indent = indent, prev = prev, member = member, decl = decl, params = params, param = param, value = value,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		tok: {
			v: u32
			if lq != 0 {
				if h.ptr >= h.end {
					break
				}
				v = imba_literal(h, lq)
				if v == 0 {
					break
				}
				if v == 2 {
					iq = lq
					depth = 0
					prev = 0
				} else {
					prev = 1
				}
				lq = 0
				continue
			}
			gap := h.ptr
			scan_whitespace(h)
			emit_gap(h, gap, h.ptr)
			// a blank ends an attribute value
			if h.ptr > gap && (tag & ~u32(252)) == 2 {
				tag = tag ~ 3
			}
			if lex_gap_has_break(h, gap, h.ptr) {
				bol = true
			}
			if h.ptr >= h.end {
				break
			}
			c: u32
			p: u32
			// the first token of a line: its indent may close a style block
			if bol {
				p = h.ptr
				for p > gap {
					c = byte_at(h, p - 1)
					if in_set(c, {'\n', '\r'}) {
						break
					}
					p -= 1
				}
				indent = h.ptr - p
				if indent < css {
					css = 0
				}
				bol = false
				prev = 0
				member = false
				decl = 0
				params = 0
				param = false
				value = false
			}
			lhs = h.ptr
			c = byte_at(h, lhs)
			c2 := byte_in_range(h, lhs + 1)
			h.ptr = lhs + 1
			// comments: `# `, `###` blocks, `//`, `/* */`
			if c == '#' && (is_space(c2) || c2 == '#' || c2 == '!' || h.ptr >= h.end) ||
				c == '/' && (c2 == '/' || c2 == '*') {
				h.ptr = lhs
				if c2 == '*' {
					lex_block_comment(h, 2, TOKEN_COMMENT)
					continue
				}
				if c2 == '#' && byte_in_range(h, lhs + 2) == '#' {
					p = lhs + 3
					v = 0
					for {
						p = lex_find_byte(h, p, '#')
						if p >= h.end {
							break
						}
						if byte_in_range(h, p + 1) == '#' && byte_in_range(h, p + 2) == '#' {
							p += 3
							v = 1
							break
						}
						p += 1
					}
					h.ptr = p
					emit(h, TOKEN_COMMENT, lhs, h.ptr)
					if v == 0 {
						stream_set_fixed32(h, pack32("###"), 3, TOKEN_COMMENT)
					}
					continue
				}
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			if iq != 0 && c == '}' {
				if depth == 0 {
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
					lq = iq
					iq = 0
					continue
				}
				depth -= 1
			}
			// inside a tag literal, before its name or at an attribute
			if (tag & 4) != 0 {
				if c == ']' {
					tag = tag ~ 4
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					continue
				}
				if c != '"' && c != '\'' {
					h.ptr = lhs
					imba_css(h, true)
					continue
				}
			}
			if (tag & 1) != 0 {
				v = tag & 3
				tag = (tag & ~u32(3)) | 1
				if c == '>' {
					tag = 0
					prev = 1
					hl = TOKEN_PUNCTUATION_BRACKET_HTML
					break tok
				}
				if c == '[' {
					tag |= 4
					hl = TOKEN_PUNCTUATION_BRACKET
					break tok
				}
				if c == '{' || c == '(' {
					tag = 0x102
					prev = 0
					hl = TOKEN_PUNCTUATION_BRACKET
					break tok
				}
				if c == '=' {
					tag = 2
					prev = 0
					hl = TOKEN_OPERATOR
					break tok
				}
				// `.class`, `%mixin`, `#id`, `ref`, and `@event.modifier`
				if is_ident_continue(c2) && in_set(c, {'#', '$', '%', '.', '@'}) {
					hl = TOKEN_SELECTOR_CLASS
					if c == '#' {
						hl = TOKEN_SELECTOR_ID
					}
					if c == '$' {
						hl = TOKEN_VARIABLE_SPECIAL
					}
					if c == '@' {
						hl = TOKEN_ATTRIBUTE
					}
					for {
						imba_name(h)
						if c != '@' || byte_in_range(h, h.ptr) != '.' {
							break
						}
						h.ptr += 1
					}
					break tok
				}
				if is_ident_start(c) {
					imba_name(h)
					hl = TOKEN_TAG if v == 3 else TOKEN_ATTRIBUTE
					break tok
				}
			}
			// a style block's line
			if css != 0 && c != '"' && c != '\'' {
				h.ptr = lhs
				value = imba_css(h, value)
				continue
			}
			if in_set(c, {'"', '\'', '`'}) {
				lq = c
				if c2 == c && byte_in_range(h, lhs + 2) == c {
					h.ptr = lhs + 3
					lq = c | 256
				}
				hl = TOKEN_STRING
				break tok
			}
			if c == '/' {
				if prev == 0 || prev == 2 && lhs > gap && !is_space(c2) {
					h.ptr = lhs
					if coffee_regex(h) || prev == 0 {
						hl = TOKEN_STRING_REGEX
						prev = 1
						break tok
					}
					h.ptr = lhs + 1
				}
			}
			if is_digit(c) || c == '.' && is_digit(c2) {
				h.ptr = lhs
				lex_scan_number(h)
				// a unit: `10px`, `2s`, `50%`
				if byte_in_range(h, h.ptr) == '%' {
					h.ptr += 1
				}
				hl = TOKEN_NUMBER
				prev = 1
				break tok
			}
			// `@name` instance variables and decorators, `#name` private names
			if (c == '@' || c == '#') && is_ident_start(c2) {
				imba_name(h)
				hl = TOKEN_VARIABLE_SPECIAL
				prev = 1
				member = false
				break tok
			}
			if is_ident_start(c) {
				imba_name(h)
				// the `!` call suffix
				if byte_in_range(h, h.ptr) == '!' && byte_in_range(h, h.ptr + 1) != '=' {
					h.ptr += 1
				}
				prev = 2
				p = lex_skip_space_at(h, h.ptr)
				c2 = byte_in_range(h, p)
				v = NONE
				if !member {
					v = keyword_value(h, &imba_words, lhs, h.ptr)
				}
				// a declaring word needs a name after it, and `css` a blank
				hl = v >> 9
				if hl - 1 <= 3 {
					if !(p > h.ptr && c2 != '=' && c2 != ':' if hl == 4 else is_ident_start(c2)) {
						v = NONE
					}
				}
				if v != NONE {
					hl = v & 127
					prev = (v >> 7) & 3
					decl = v >> 9
					if decl == 4 {
						css = indent + 1
						value = false
					}
					if decl == 5 {
						params = 4
					}
					param = false
					break tok
				}
				named: {
					hl = TOKEN_FUNCTION_DEFINITION
					if decl == 1 {
						params = 4 if byte_in_range(h, h.ptr) == '(' else 3
						break named
					}
					hl = TOKEN_TYPE_CLASS
					if decl == 2 {
						break named
					}
					hl = TOKEN_PROPERTY
					if decl == 3 {
						break named
					}
					hl = TOKEN_VARIABLE_PARAMETER
					if param {
						break named
					}
					// an object key
					hl = TOKEN_PROPERTY
					if !member && byte_in_range(h, h.ptr) == ':' && byte_in_range(h, h.ptr + 1) != ':' {
						break named
					}
					// a call: `name(` or the `!` suffix
					p = u32(byte_in_range(h, h.ptr) == '(' || byte_at(h, h.ptr - 1) == '!')
					if member {
						if p != 0 {
							hl = TOKEN_FUNCTION_METHOD
						}
						break named
					}
					hl = TOKEN_CONSTANT
					if lex_is_const_case(h, lhs, h.ptr) {
						break named
					}
					hl = TOKEN_TYPE
					if is_upper(c) {
						break named
					}
					hl = TOKEN_FUNCTION
					if p != 0 {
						break named
					}
					hl = TOKEN_VARIABLE_SPECIAL if c == '$' else TOKEN_VARIABLE
				}
				param = decl == 1
				// after a class name, `<` names the superclass
				decl = 6 if decl == 2 else 0
				member = false
				break tok
			}
			// a `:symbol`
			if c == ':' && is_ident_start(c2) && (prev == 0 || lhs > gap) {
				imba_name(h)
				hl = TOKEN_STRING_SPECIAL_SYMBOL
				prev = 1
				break tok
			}
			// a `\Type` annotation runs to a blank or a closing delimiter
			if c == '\\' {
				for h.ptr < h.end {
					c = byte_at(h, h.ptr)
					if is_space(c) || in_set(c, {')', ',', '.', '=', ']', '}'}) {
						break
					}
					h.ptr += 1
				}
				h.ptr = utf8_span_end(h, h.ptr, h.end)
				hl = TOKEN_TYPE
				prev = 1
				break tok
			}
			// `<` before a name, `.`, `#`, `{`, or `[` opens a tag in operand position
			if c == '<' && (prev == 0 || prev == 2 && lhs > gap) {
				if is_ident_start(c2) || in_set(c2, {'#', '%', '.', '@', '[', '{'}) || c2 == '>' {
					tag = 3
					hl = TOKEN_PUNCTUATION_BRACKET_HTML
					break tok
				}
			}
			v = prev
			prev = 0
			if decl == 6 && c == '<' {
				decl = 2
				hl = TOKEN_OPERATOR
				break tok
			}
			decl = 0
			member = false
			hl = TOKEN_PUNCTUATION_BRACKET
			// `|x, y|` parameters
			if c == '|' && params >= 2 {
				param = params == 4
				params = 2 if param else 0
				break tok
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				if iq != 0 && c == '{' {
					depth += 1
				}
				// an attribute value's brackets
				if (tag & 3) == 2 {
					if in_set(c, {'(', '[', '{'}) {
						tag += 256
					} else if tag >= 256 {
						tag -= 256
					}
				}
				if in_set(c, {')', ']', '}'}) {
					prev = 2
					if params == 1 {
						params = 0
					}
				}
				if c == '(' && params == 4 {
					params = 1
					param = true
				}
				break tok
			}
			if params == 4 {
				params = 0
			}
			param = false
			// a tag ends at `>` outside its attribute value's brackets
			if c == '>' && tag == 2 {
				tag = 0
				prev = 1
				hl = TOKEN_PUNCTUATION_BRACKET_HTML
				break tok
			}
			hl = TOKEN_PUNCTUATION_DELIMITER
			if c == ',' || c == ';' {
				param = params != 0
				break tok
			}
			if c == '.' {
				if c2 == '.' {
					h.ptr += u32(byte_in_range(h, lhs + 2) == '.') + 1
					hl = TOKEN_OPERATOR
					break tok
				}
				member = true
				break tok
			}
			if c == ':' {
				break tok
			}
			if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
				for {
					c = byte_in_range(h, h.ptr)
					if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
						break
					}
					h.ptr += 1
				}
				// `?.` keeps the operand before it
				if byte_in_range(h, h.ptr) == '.' {
					prev = v
				}
				hl = TOKEN_OPERATOR
				break tok
			}
			h.ptr = utf8_span_end(h, h.ptr, h.end)
			hl = TOKEN_NONE
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.imba,
			Imba_Carry{lq = lq, iq = iq, depth = depth, css = css, tag = tag, bol = bol, indent = indent, prev = prev, member = member, decl = decl, params = params, param = param, value = value})
		h.stream_depth = false
	}
}
