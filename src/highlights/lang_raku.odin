// Ported from pierre/packages/highlights/src/langs/raku.wat (Apache-2.0)
#+private
package highlights

// Each value is the word's token; the high byte is what the next name is
// (see `decl` in `hl_raku`): 1 a routine, 2 a type, 3 a module, 5 a trait,
// 7 a regex routine, whose `{` opens a regex body, 8 a term.
raku_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION, "my our has state constant unit anon"},
	{TOKEN_KEYWORD_DECLARATION + 256, "sub method submethod multi proto"},
	{TOKEN_KEYWORD_DECLARATION + 512, "class role grammar module package enum subset"},
	{TOKEN_KEYWORD_DECLARATION + 1792, "token rule regex"},
	{TOKEN_KEYWORD_IMPORT + 768, "use need import require"},
	{TOKEN_KEYWORD_CONTROL,
		"if elsif else unless given when default for while until loop repeat last next redo return " +
		"gather take start react whenever supply emit try with without orwith do once quietly lazy"},
	{TOKEN_KEYWORD,
		"BEGIN END ENTER LEAVE CATCH CONTROL INIT FIRST NEXT LAST KEEP UNDO PRE POST CHECK QUIT " +
		"CLOSE of"},
	{TOKEN_KEYWORD + 1280, "is does but"},
	{TOKEN_KEYWORD_OPERATOR, "and or not xor andthen orelse eq ne lt le gt ge leg cmp xx div mod gcd lcm before after"},
	{TOKEN_BOOLEAN, "True False"},
	{TOKEN_CONSTANT_BUILTIN, "Nil pi tau"},
	{TOKEN_FUNCTION + 2048, "now time rand"},
	{TOKEN_VARIABLE_SPECIAL, "self"},
}}

@(init, private = "file")
raku_words_init :: proc "contextless" () {
	keyword_table_init(&raku_words)
}

// 1 when the UTF-8 code point at `p` is an operator: a Latin-1 symbol but
// `ª µ º` (`« » ² ¬`), `×`, `÷`, or a character of U+2000-U+22FF
// (punctuation, arrows, math: `∈ ∘ …`).
raku_is_op :: proc(h: ^Lexer, p: u32) -> bool {
	b0 := byte_in_range(h, p)
	b1 := byte_in_range(h, p + 1)
	return b0 == 0xe2 && b1 - 0x80 <= 0x0b ||
		b0 == 0xc2 && b1 - 0xa1 <= 0x1e && b1 != 0xaa && b1 != 0xb5 && b1 != 0xba || b0 == 0xc3 && (b1 | 0x20) == 0xb7
}

// The end of the name at `p`: letters, digits, `_`, a `-` or `'` before a
// letter (`is-done`, `isn't`), `::` before a name (`Foo::Bar`), and
// non-ASCII characters that are not operators.
raku_name :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for {
		c := byte_in_range(h, p)
		c2 := byte_in_range(h, p + 1)
		if c >= 0x80 {
			if p >= h.end {
				break
			}
			if raku_is_op(h, p) {
				break
			}
			p = utf8_span_end(h, p + 1, h.end)
			continue
		}
		if is_ident_continue(c) && c != '$' {
			p += 1
			continue
		}
		if (c == '-' || c == '\'') && is_letter(c2) {
			p += 2
			continue
		}
		if c != ':' || c2 != ':' || !is_name_start(byte_in_range(h, p + 2)) {
			break
		}
		p += 2
	}
	return p
}

// 1 when the token at `lhs` touches the token before it: no blank between
// them, and not at a chunk start, which a line-fed stream cannot see past.
raku_glued :: proc(h: ^Lexer, lhs, gap: u32) -> bool {
	return lhs == gap && lhs > h.src_base
}

// Scan a quoted body from `h.ptr` up to the `close` byte at nesting depth
// zero; `open` nests (zero when none), and `depth` is the nesting already
// open. `flags`: 1 interpolates `x` and `@x[`, 2 colors a regex, 4 a
// comment, which has no escapes, and 8 stops at a `{` code block. In a
// body without 1 or 2 a `\` escapes only the delimiters and `\`.
// Returns 1 past the closer, 2 at a code block's `{`, or 0 at `h.end`, plus
// four times the nesting depth still open.
raku_body :: proc(h: ^Lexer, close, open, depth, flags: u32) -> u32 {
	depth := depth
	status: u32
	hl := TOKEN_COMMENT if (flags & 4) != 0 else (TOKEN_STRING_REGEX if (flags & 2) != 0 else TOKEN_STRING)
	seg := h.ptr
	stop := h.ptr
	mark := h.ptr
	for {
		// the opener search stops at the closer found first, so each byte is read once
		if h.ptr >= stop {
			stop = scan_find_special(h, h.ptr, h.end, close, (flags & 4) == 0, false)
			mark = 0
		}
		e: u32
		if h.ptr > mark {
			e = h.end
			h.end = stop
			mark = scan_find3(h, h.ptr, open if open != 0 else ('{' if (flags & 8) != 0 else close),
				'$' if (flags & 1) != 0 else close, '@' if (flags & 1) != 0 else close)
			h.end = e
		}
		h.ptr = mark if mark < stop else stop
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		c2 := byte_in_range(h, h.ptr + 1)
		if c == close {
			h.ptr += 1
			if depth != 0 {
				depth -= 1
				continue
			}
			status = 1
			break
		}
		if open != 0 && c == open {
			depth += 1
			h.ptr += 1
			continue
		}
		if c == '{' {
			status = 2
			break
		}
		if c == '\\' {
			if ((flags & 3) | u32(c2 == '\\' || c2 == close || c2 == open)) == 0 {
				h.ptr += 1
				continue
			}
			emit(h, hl, seg, h.ptr)
			e = lex_escape_end(h, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = e
			continue
		}
		// `x`, `$!x`, `$.x`, `$*X`, and `@x` before a subscript
		e = h.ptr + 1
		if c == '$' && in_set(c2, {'!', '*', '.', ':', '=', '?', '^', '~'}) {
			e += 1
		}
		if is_name_start(byte_in_range(h, e)) {
			e = raku_name(h, e)
			c2 = byte_in_range(h, e)
			if c == '$' || in_set(c2, {'(', ')', '<', '>', '[', ']', '{', '}'}) {
				emit(h, hl, seg, h.ptr)
				emit(h, TOKEN_VARIABLE, h.ptr, e)
				h.ptr = e
				seg = e
				continue
			}
		}
		h.ptr += 1
	}
	emit(h, hl, seg, h.ptr)
	return status | (depth << 2)
}

// Saved when a chunk ends and loaded when the next one starts.
Raku_Carry :: struct #packed {
	operand, line_head: bool,
	decl, pod, sq, s_depth, hd_len, hd_delim, bits: u32,
}

// Saved when the main loop stops inside a long line.
Raku_Locals :: struct #packed {
	operand, line_head, stream_root: bool,
	decl, pod, sq, s_depth, hd_len, hd_delim, bits: u32,
}

// `sq` describes an open quoted body: its closer, its opener << 8, and its
// flags << 16 (see `raku_body`; 16 marks a second body to follow, as in
// `s/a/b/`), with `s_depth` its open nesting. `operand` is 1 where a term
// may start, so `/` and `<` open a regex and quote words. `decl` is what
// the next name is: 1 a routine, 2 a type, 3 a module, 4 none but a `{`
// opens a regex body, 5 a trait, 6 a method after `.`, 7 a regex routine.
// `line_head` is 1 until the first token of a line, where Pod counts. `pod`
// is 1 on a Pod paragraph line, 2 when the next line may continue it,
// and 3 after `=finish`. A heredoc opener leaves `hd_len` and `hd_delim`
// pending until the line break. `bits` holds one bit per open `{`, set
// for a code block inside a `"` string, whose `}` returns to the string.
hl_raku :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_RAKU)
	lhs, hl: u32
	operand: bool
	decl: u32
	line_head: bool
	pod, sq, s_depth, hd_len, hd_delim, bits: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Raku_Locals)^
		operand = saved.operand
		decl = saved.decl
		line_head = saved.line_head
		pod = saved.pod
		sq = saved.sq
		s_depth = saved.s_depth
		hd_len = saved.hd_len
		hd_delim = saved.hd_delim
		bits = saved.bits
		stream_root = saved.stream_root
	} else {
		line_head = true
		operand = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.raku
			operand = saved.operand
			decl = saved.decl
			line_head = saved.line_head
			pod = saved.pod
			sq = saved.sq
			s_depth = saved.s_depth
			hd_len = saved.hd_len
			hd_delim = saved.hd_delim
			bits = saved.bits
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Raku_Locals)^ = {operand = operand, decl = decl, line_head = line_head, pod = pod, sq = sq,
				s_depth = s_depth, hd_len = hd_len, hd_delim = hd_delim, bits = bits, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// token tails, innermost first: `literal` opens a quoted body,
		// `value_tok` and `op_tok` set what may follow, and `tok` emits
		// [`lhs`,`h.ptr`) as `hl`
		tok: {
			op_tok: {
				value_tok: {
					literal: {
						gap := h.ptr
						// everything after `=finish` is Pod
						if pod == 3 {
							h.ptr = h.end
							emit(h, TOKEN_COMMENT_DOC, gap, h.ptr)
							break
						}
						c: u32
						if hd_len != 0 && sq == 0 {
							// the pending heredoc body starts after this line's break
							h.ptr = lex_skip_space_at(h, h.ptr)
							c = byte_in_range(h, h.ptr)
							if in_set(c, {'\n', '\r'}) {
								h.ptr += 1
								if c == '\r' && byte_in_range(h, h.ptr) == '\n' {
									h.ptr += 1
								}
								emit_gap(h, gap, h.ptr)
								perl_line_delimited(h, hd_delim, hd_len, 1, TOKEN_STRING)
								hd_len = 0
								line_head = true
								operand = true
								continue
							}
						}
						c2: u32
						// an open quoted body
						if sq != 0 {
							if h.ptr >= h.end {
								break
							}
							c = raku_body(h, sq & 255, (sq >> 8) & 255, s_depth, sq >> 16)
							s_depth = c >> 2
							if (c & 2) != 0 {
								lhs = h.ptr
								h.ptr = lhs + 1
								emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
								bits = (bits << 1) | 1
								sq = 0
								operand = true
								continue
							}
							if (c & 1) != 0 {
								operand = false
								if (sq & 0x100000) == 0 {
									sq = 0
									continue
								}
								// `s{a}{b}` opens its second body with fresh brackets;
								// `s/a/b/` continues to the next closer
								sq = sq ~ 0x100000
								if (sq & 0xff00) == 0 {
									continue
								}
								lhs = h.ptr
								h.ptr = lex_skip_space_at(h, h.ptr)
								emit_gap(h, lhs, h.ptr)
								lhs = h.ptr
								c = byte_in_range(h, lhs)
								c2 = perl_closer(c)
								if c == c2 || lhs >= h.end {
									sq = 0
									continue
								}
								sq = (sq & 0xff0000) | (c2 | (c << 8))
								h.ptr = lhs + 1
								emit(h, TOKEN_STRING_REGEX, lhs, h.ptr)
							}
							continue
						}
						scan_whitespace(h)
						p: u32
						if lex_gap_has_break(h, gap, h.ptr) {
							line_head = true
							hd_len = 0
							// a blank line ends a Pod paragraph, as a line-fed stream sees it
							if pod != 0 {
								p = lex_find_either(h, gap, '\n', '\r')
								p += u32(byte_at(h, p) == '\r' && byte_in_range(h, p + 1) == '\n') + 1
								pod = 0 if lex_gap_has_break(h, p, h.ptr) else u32(pod == 1) << 1
							}
						}
						emit_gap(h, gap, h.ptr)
						if h.ptr >= h.end {
							break
						}
						lhs = h.ptr
						c = byte_at(h, h.ptr)
						c2 = byte_in_range(h, h.ptr + 1)
						c3 := byte_in_range(h, h.ptr + 2)
						at_head := line_head
						line_head = false
						kind: u32
						// Pod: `=begin NAME` runs to `=end NAME`, `=finish` to the end, and
						// other directives (`=head1`, `=item`, `=for`) to a blank line
						if at_head && c == '=' && is_name_start(c2) {
							p = raku_name(h, lhs + 1)
							kind = p - lhs
							c = load32(h, lhs + 1)
							if kind == 7 && c == pack32("fini") {
								pod = 3
								continue
							}
							line_head = true
							operand = true
							if kind == 6 && c == pack32("begi") {
								p = lex_skip_space_at(h, p)
								kind = raku_name(h, p) - p
								if kind > 27 {
									kind = 27
								}
								store32(h, DELIMITER, pack32("=end"))
								store8(h, DELIMITER + 4, 32)
								copy_bytes(h, DELIMITER + 5, p, kind)
								perl_line_delimited(h, DELIMITER, kind + 5, 5, TOKEN_COMMENT_DOC)
								continue
							}
							lex_line_comment(h, 0, TOKEN_COMMENT_DOC)
							pod = 1
							continue
						}
						// a line that continues a Pod paragraph
						if at_head && pod == 2 {
							lex_line_comment(h, 0, TOKEN_COMMENT_DOC)
							pod = 1
							line_head = true
							continue
						}
						pod = 0
						// comments: `#|` and `#=` document a declaration, and ` #`( ) `
						// embeds a comment in any bracket pair
						if c == '#' {
							if c2 == '`' {
								c = perl_closer(c3)
								if c != c3 {
									h.ptr = lhs + 3
									sq = (c | (c3 << 8)) | 0x40000
									line_head = at_head
									break literal
								}
							}
							lex_line_comment(h, 1, TOKEN_COMMENT_DOC if c2 == '|' || c2 == '=' else TOKEN_COMMENT)
							line_head = at_head
							continue
						}
						// strings, `/regex/` and `<quote words>` where a term may start
						h.ptr = lhs + 1
						if c == '"' {
							sq = 0x090022
							break literal
						}
						if c == '\'' {
							sq = 39
							break literal
						}
						if operand {
							if c == '/' {
								sq = 0x02002f
								break literal
							}
							if c == '<' && c2 != '<' && c2 != '=' {
								sq = 0x3c3e
								break literal
							}
						}
						// a glued subscript or pair value: `%h<key>`, `$<name>`, `:a<b>`
						if c == '<' && raku_glued(h, lhs, gap) && is_name_start(c2) {
							p = raku_name(h, h.ptr)
							if byte_in_range(h, p) == '>' {
								h.ptr = p + 1
								hl = TOKEN_STRING
								break value_tok
							}
						}
						// `｢...｣` quotes without escapes
						if c == 0xef && c2 == 0xbd && c3 == 0xa2 {
							h.ptr = lhs + 3
							kind = 0
							for {
								h.ptr = lex_find_byte(h, h.ptr, 0xa3)
								if h.ptr >= h.end {
									break
								}
								h.ptr += 1
								kind = u32(match_at(h, h.ptr - 3, "\xef\xbd"))
								if kind != 0 {
									break
								}
							}
							emit(h, TOKEN_STRING, lhs, h.ptr)
							if kind == 0 {
								stream_set_fixed32(h, 0xa3bdef, 3, TOKEN_STRING)
							}
							operand = false
							continue
						}
						// sigils with twigils: `x` @a %h &f $.attr $!priv $*DYN $?FILE $^a $:n`
						if c == '$' || c == '@' || operand && (c == '%' || c == '&') {
							p = h.ptr
							hl = TOKEN_VARIABLE
							if in_set(c2, {'!', '*', '.', ':', '=', '?', '^', '~'}) && is_name_start(c3) {
								p += 1
								hl = TOKEN_VARIABLE_SPECIAL
								if c2 == '!' || c2 == '.' {
									hl = TOKEN_PROPERTY
								}
								if c2 == '^' || c2 == ':' {
									hl = TOKEN_VARIABLE_PARAMETER
								}
							}
							if is_name_start(byte_in_range(h, p)) {
								h.ptr = raku_name(h, p)
								if c == '&' {
									hl = TOKEN_FUNCTION
								}
								if h.ptr == lhs + 2 && c2 == '_' {
									hl = TOKEN_VARIABLE_SPECIAL
								}
								break value_tok
							}
							// `$/`, `$!`, `$0`, and a bare sigil
							if c == '$' && (c2 == '!' || c2 == '/' || is_digit(c2)) {
								h.ptr = lhs + 2
							}
							hl = TOKEN_VARIABLE_SPECIAL
							if c != '&' {
								break value_tok
							}
						}
						if c >= 0x80 {
							if raku_is_op(h, lhs) {
								h.ptr = utf8_span_end(h, h.ptr, h.end)
								hl = TOKEN_OPERATOR
								break op_tok
							}
						}
						if is_name_start(c) {
							rhs := raku_name(h, lhs)
							h.ptr = rhs
							if decl == 6 {
								decl = 0
								hl = TOKEN_FUNCTION_METHOD
								break value_tok
							}
							kind = keyword_value(h, &raku_words, lhs, rhs)
							word: {
								// quote-like words with adverbs: `q:to/END/`, `qq{}`, `m:i//`,
								// `rx//`, `s///`, `tr///`
								hl = rhs - lhs
								if hl > 3 {
									break word
								}
								c = load32(h, lhs) & (NONE >> (((4 - hl) << 3) & 31))
								hl = 0x0100 if c == pack32("qq") || c == pack32("qqw") ||
									c == pack32("qqx") else (0x0000 if c == 'q' || c == 'Q' || c == pack32("qw") ||
										c == pack32("qx") else (0x0200 if c == 'm' ||
											c == pack32("rx") else (0x1200 if c == 's' || c == 'S' ||
												c == pack32("tr") || c == pack32("TR") else NONE)))
								if i32(hl) < 0 {
									break word
								}
								// adverbs; `:to` and `:heredoc` make a heredoc
								c2 = 0
								p = rhs
								for byte_in_range(h, p) == ':' {
									if !is_name_start(byte_in_range(h, p + 1)) {
										break
									}
									c3 = raku_name(h, p + 1)
									if c3 - p == 3 && match_at(h, p + 1, "to") ||
										c3 - p == 8 && match_at(h, p + 1, "heredoc") {
										c2 = 1
									}
									p = c3
								}
								c = byte_in_range(h, p)
								if p >= h.end || c <= ' ' || c >= 128 || is_ident_continue(c) ||
									in_set(c, {'#', '(', ')', ',', ':', ';', '=', ']', '}'}) {
									break word
								}
								c3 = perl_closer(c)
								// a heredoc's terminator word sits on this line; its body starts on the next
								if c2 != 0 {
									hd_delim = p + 1
									h.ptr = scan_find_special(h, hd_delim, h.end, c3, false, true)
									if byte_in_range(h, h.ptr) == c3 {
										hd_len = h.ptr - hd_delim
										// a longer terminator cannot be checkpointed (see `stream_set_line`)
										if hd_len > 32 {
											hd_len = 0
										}
										// a quoted body after the opener can cross a chunk end
										// before the heredoc body starts, so keep a copy
										copy_bytes(h, DELIMITER, hd_delim, hd_len)
										hd_delim = DELIMITER
										h.ptr += 1
										hl = TOKEN_STRING
										break value_tok
									}
								}
								h.ptr = p + 1
								sq = (c3 | ((0 if c == c3 else c) << 8)) | (hl << 8)
								break literal
							}
							p = lex_skip_space_at(h, rhs)
							c3 = byte_in_range(h, p)
							// a declarator wins over a pending name
							if decl != 0 && decl != 4 && (kind & 255) != TOKEN_KEYWORD_DECLARATION {
								hl = TOKEN_FUNCTION_DEFINITION
								c = decl
								decl = u32(c == 7) << 2
								if c == 1 {
									break tok
								}
								if c == 7 {
									break tok
								}
								hl = TOKEN_TYPE
								if c == 2 {
									break value_tok
								}
								hl = TOKEN_NAMESPACE
								if c == 3 {
									// `use v6.d`
									for byte_in_range(h, h.ptr) == '.' {
										if !is_ident_continue(byte_in_range(h, h.ptr + 1)) {
											break
										}
										h.ptr = raku_name(h, h.ptr + 1)
									}
									break op_tok
								}
								// a trait: `is rw`, `does Role`
								if c == 5 {
									hl = TOKEN_ATTRIBUTE if byte_at(h, lhs) >= 'a' else TOKEN_TYPE
									break value_tok
								}
							}
							// a pair key before `=>`
							if c3 == '=' && byte_in_range(h, p + 1) == '>' {
								hl = TOKEN_STRING_SPECIAL_SYMBOL
								break value_tok
							}
							if i32(kind) >= 0 {
								hl = kind & 255
								decl = kind >> 8
								// a trait follows a term; `is` before a term is the Test function
								if decl == 5 {
									if operand {
										decl = 0
										hl = TOKEN_FUNCTION
										break op_tok
									}
								}
								if decl == 8 {
									decl = 0
									break value_tok
								}
								if hl == TOKEN_BOOLEAN || hl == TOKEN_CONSTANT_BUILTIN || hl == TOKEN_VARIABLE_SPECIAL {
									break value_tok
								}
								break op_tok
							}
							decl = 0
							// the repetition operator `x`, too short for the table, and
							// `where`, whose hash `while` has
							if rhs == lhs + 1 {
								c = byte_at(h, lhs)
								hl = TOKEN_KEYWORD_OPERATOR
								if c == 'x' {
									break op_tok
								}
								hl = TOKEN_CONSTANT_BUILTIN
								if c == 'e' || c == 'i' {
									break value_tok
								}
							}
							hl = TOKEN_KEYWORD
							if rhs == lhs + 5 && match_at(h, lhs, "where") {
								break op_tok
							}
							hl = TOKEN_CONSTANT
							if lex_is_const_case(h, lhs, rhs) {
								break value_tok
							}
							hl = TOKEN_TYPE
							if is_upper(byte_at(h, lhs)) {
								break value_tok
							}
							// any other name calls a routine, which takes its arguments as terms
							hl = TOKEN_FUNCTION
							break op_tok
						}
						if is_digit(c) || c == '.' && is_digit(c2) {
							h.ptr = lhs
							lex_scan_number(h)
							hl = TOKEN_NUMBER
							break value_tok
						}
						// pairs: `:name`, `:!flag`, `:`x`
						if c == ':' {
							// a type smiley: `Int:D`, `Str:U`
							if raku_glued(h, lhs, gap) && !operand && (c2 == 'D' ||
								c2 == 'U') && !is_ident_continue(c3) {
								h.ptr = lhs + 2
								hl = TOKEN_TYPE
								break value_tok
							}
							hl = TOKEN_STRING_SPECIAL_SYMBOL
							if is_name_start(c2) {
								h.ptr = raku_name(h, h.ptr)
								break value_tok
							}
							if c2 == '!' && is_name_start(c3) {
								h.ptr = raku_name(h, lhs + 2)
								break value_tok
							}
							if c2 == '$' || c2 == '@' {
								break tok
							}
							// `:=` binds; `::` qualifies
							h.ptr += u32(c2 == '=' || c2 == ':')
							hl = TOKEN_OPERATOR
							break op_tok
						}
						// `.method`, `.^meta`, `.?maybe`
						if c == '.' {
							if in_set(c2, {'!', '*', '+', '?', '^'}) {
								if is_name_start(c3) {
									h.ptr = lhs + 2
								}
							}
							if is_name_start(byte_in_range(h, h.ptr)) {
								emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
								decl = 6
								continue
							}
						}
						// `[+]` reduces with an operator
						if operand && c == '[' {
							p = lhs + u32(c2 == '\\') + 1
							for {
								c3 = byte_in_range(h, p)
								if !perl_is_op(c3) {
									break
								}
								p += 1
							}
							if c3 == ']' && p > lhs + 1 {
								h.ptr = p + 1
								hl = TOKEN_OPERATOR
								break op_tok
							}
						}
						if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
							hl = TOKEN_PUNCTUATION_BRACKET
							if c == '{' {
								if decl == 4 {
									sq = 0x027b7d
									break literal
								}
								bits = bits << 1
							}
							decl = 0
							if c == '}' {
								p = bits & 1
								bits = bits >> 1
								// the `}` of a code block returns to its string
								if p != 0 {
									emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
									sq = 0x090022
									s_depth = 0
									continue
								}
							}
							if in_set(c, {'(', '[', '{'}) {
								break op_tok
							}
							break value_tok
						}
						if c == ',' || c == ';' {
							decl = 0
							hl = TOKEN_PUNCTUATION_DELIMITER
							break op_tok
						}
						if perl_is_op(c) {
							for {
								c3 = byte_in_range(h, h.ptr)
								if !perl_is_op(c3) {
									break
								}
								// a regex opener ends the run, but `//` is defined-or
								if c3 == '/' && (h.ptr != lhs + 1 || c != '/') {
									break
								}
								if c3 == '%' {
									if operand && is_name_start(byte_in_range(h, h.ptr + 1)) {
										break
									}
								}
								// so does a method call: `>>.say`
								if c3 == '.' && is_name_start(byte_in_range(h, h.ptr + 1)) {
									break
								}
								h.ptr += 1
							}
							decl = 0
							hl = TOKEN_OPERATOR
							break op_tok
						}
						hl = TOKEN_NONE
						break op_tok
					}
					// a quoted-body opener colored by its flags; the body is scanned at
					// the top of the loop
					hl = TOKEN_COMMENT if (sq & 0x40000) != 0 else (TOKEN_STRING_REGEX if (sq & 0x20000) != 0 else TOKEN_STRING)
					s_depth = 0
					decl = 0
					break tok
				}
				// a value token: a `/` next divides
				operand = false
				break tok
			}
			// a punctuation or operator token: a term may start next
			operand = true
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.raku,
			Raku_Carry{operand = operand, decl = decl, line_head = line_head, pod = pod, sq = sq, s_depth = s_depth, hd_len = hd_len, hd_delim = hd_delim, bits = bits})
		h.stream_depth = false
	}
}
