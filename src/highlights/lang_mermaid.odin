// Ported from pierre/packages/highlights/src/langs/mermaid.wat (Apache-2.0)
#+private
package highlights

// +256: the rest of a line that starts with the word is text (`title`,
// `loop`). +512: the rest of the line is a `key:value` list (`style`,
// `classDef`, gitGraph commands).
mermaid_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD,
		"subgraph end direction participant actor as note Note over of left right class click " +
		"callback call href state namespace autonumber activate deactivate create destroy link " +
		"showData x-axis y-axis PK FK UK"},
	{TOKEN_KEYWORD + 256,
		"title section dateFormat axisFormat tickInterval excludes includes todayMarker weekday " +
		"box"},
	{TOKEN_KEYWORD_CONTROL + 256, "loop alt else opt option par and critical break rect"},
	{TOKEN_KEYWORD + 512, "classDef linkStyle commit merge cherry-pick branch checkout"},
}}

@(init, private = "file")
mermaid_words_init :: proc "contextless" () {
	keyword_table_init(&mermaid_words)
}

// Scan a quoted string body from `h.ptr`, after the opening quote, with
// `#quot;` and `#9829;` entity codes as escapes. Mermaid strings have no
// backslash escapes and may span lines. Bytes from `seg` are not yet
// emitted. Returns 1 when the string is still open at `h.end`.
mmd_string :: proc(h: ^Lexer, seg: u32) -> bool {
	seg := seg
	for {
		p := lex_find_either(h, h.ptr, '"', '#')
		h.ptr = p
		if p >= h.end {
			break
		}
		h.ptr = p + 1
		if byte_at(h, p) == '"' {
			emit(h, TOKEN_STRING, seg, h.ptr)
			return false
		}
		scan_ident_run(h, '_')
		if h.ptr > p + 1 && byte_in_range(h, h.ptr) == ';' {
			h.ptr += 1
			emit(h, TOKEN_STRING, seg, p)
			emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
			seg = h.ptr
			continue
		}
		h.ptr = p + 1
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return true
}

// The end of a link arrow at `p` (`-->`, `-.->`, `==>`, `->>+`, `-x`, `--)`,
// and with `wide` the class and entity ends `<|--`, `*--`, `}o--||`), or `p`
// when the run there is no link: a link has two bytes and a shaft byte.
mmd_arrow_end :: proc(h: ^Lexer, p: u32, wide: bool) -> u32 {
	c, last: u32
	shaft: bool
	q := p
	for {
		c = byte_in_range(h, q)
		if in_set(c, {'-', '.', '<', '=', '>', '~'}) {
			// `<` and `>` (0x3c, 0x3e) are heads; the rest are shafts
			shaft = shaft || (c | 2) != '>'
		} else if !wide || !in_set(c, {'*', 'o', '{', '|', '}'}) {
			break
		}
		last = c
		q += 1
		// stop at three heads without a shaft, so a long `<<<` run stays linear
		if !shaft && q - p >= 3 {
			break
		}
	}
	// `--x` and `--o` heads, unless a lowercase word follows (`---other`);
	// sequence `--)` async heads; `->>+` activations
	if (c == 'x' || c == 'o') && (last == '-' || last == '.') && !is_lower(byte_in_range(h, q + 1)) ||
		c == ')' && last == '-' || c == '+' && last == '>' {
		q += 1
	}
	return q if shaft && q - p >= 2 else p
}

// Saved when a chunk ends and loaded when the next one starts.
Mermaid_Carry :: struct #packed {
	kind: u32,
	mid, style, attr, dir, quote: bool,
}

// Saved when the main loop stops inside a long line.
Mermaid_Locals :: struct #packed {
	kind: u32,
	mid, style, attr, dir, quote, stream_root: bool,
}

// `kind`: 0 before the diagram type, 1 a flowchart-like diagram, 2 class and
// entity diagrams (wide arrows, `name(` calls, no node shapes), 3 sequence
// diagrams (no `-` inside names). `mid`: a token precedes on this line.
// `style`: the line is a `key:value` list. `attr`: inside `@{ ... }`.
// `dir`: inside a `%%{ ... }%%` directive. `quote`: a string is open.
hl_mermaid :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_MERMAID)
	lhs, tok, p, q, v, kind: u32
	mid, style, attr, dir, quote, stream_root, value2: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Mermaid_Locals)^
		kind = saved.kind
		mid = saved.mid
		style = saved.style
		attr = saved.attr
		dir = saved.dir
		quote = saved.quote
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.mermaid
			kind = saved.kind
			mid = saved.mid
			style = saved.style
			attr = saved.attr
			dir = saved.dir
			quote = saved.quote
		}
		// YAML front matter between `---` lines at the document start
		p = front_matter_open(h)
		if p != 0 {
			emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr, p)
			q = front_matter_close(h, p)
			markdown_yaml_range(h, p, q)
			if h.streaming && q == h.end {
				stream_set_region(h, 4)
				h.stream_region_started = 1
			} else if h.streaming {
				markdown_clear_embedded_stream(h)
			}
			front_matter_closer(h, q)
		}
		if quote {
			quote = mmd_string(h, h.ptr)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Mermaid_Locals)^ = {kind = kind, mid = mid, style = style, attr = attr, dir = dir,
				quote = quote, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		emit_block: {
			gap := h.ptr
			scan_whitespace(h)
			if lex_gap_has_break(h, gap, h.ptr) {
				mid = false
				style = false
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c := byte_at(h, lhs)
			c2 := byte_in_range(h, lhs + 1)
			h.ptr = lhs + 1
			first := !mid
			mid = true
			// a directive body: JSON-like keys and values up to `}%%`
			if dir {
				if c == '}' && c2 == '%' && byte_in_range(h, lhs + 2) == '%' {
					h.ptr = lhs + 3
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
					dir = false
					continue
				}
				if c == '"' || c == '\'' {
					h.ptr = lhs
					lex_string(h, c, false, TOKEN_STRING)
					continue
				}
				if is_ident_continue(c) {
					scan_ident_run(h, '-')
					tok = TOKEN_NUMBER if is_digit(c) else TOKEN_PROPERTY
					break emit_block
				}
				tok = TOKEN_PUNCTUATION_BRACKET if in_set(c,
					{'(', ')', '[', ']', '{', '}'}) else TOKEN_PUNCTUATION_DELIMITER
				break emit_block
			}
			// `%%` comments and `%%{ ... }%%` directives
			if c == '%' && c2 == '%' {
				if byte_in_range(h, lhs + 2) == '{' {
					h.ptr = lhs + 3
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
					dir = true
					mid = !first
					continue
				}
				h.ptr = lhs
				lex_line_comment(h, 2, TOKEN_COMMENT)
				mid = !first
				continue
			}
			// the first word names the diagram type
			if kind == 0 {
				kind = 1
				if is_ident_start(c) {
					scan_ident_run(h, '-')
					p = h.ptr - lhs
					if p == 9 && match_at(h, lhs, "erDiagra") || p >= 12 && match_at(h, lhs, "classDia") {
						kind = 2
					}
					if p == 15 && match_at(h, lhs, "sequence") {
						kind = 3
					}
					emit(h, TOKEN_KEYWORD_DECLARATION, lhs, h.ptr)
					mid = false
					continue
				}
			}
			if c == '"' {
				quote = mmd_string(h, lhs)
				continue
			}
			// `<<interface>>` and `<<fork>>` annotations
			if c == '<' && c2 == '<' {
				h.ptr = lhs + 2
				scan_ident_run(h, '_')
				if h.ptr > lhs + 2 && byte_in_range(h, h.ptr) == '>' && byte_in_range(h, h.ptr + 1) == '>' {
					h.ptr += 2
					tok = TOKEN_ATTRIBUTE
					break emit_block
				}
				h.ptr = lhs + 1
			}
			// links; a two-byte `--`, `-.`, or `==` opener before a blank takes
			// the text up to the closing arrow as its label
			if in_set(c, {'-', '.', '<', '=', '>', '~'}) || kind == 2 && in_set(c, {'*', 'o', '{', '|', '}'}) {
				p = mmd_arrow_end(h, lhs, kind == 2)
				if p > lhs {
					h.ptr = p
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					if kind == 1 && p - lhs == 2 && byte_in_range(h, p) == ' ' && c != '.' && (c2 == c || c2 == '.') {
						// a `.->` closer is found at its `-`
						q = p
						for {
							q = scan_find3(h, q, '-', '=', '\n')
							v = byte_in_range(h, q)
							if v <= '\n' {
								break
							}
							if v == c && mmd_arrow_end(h, q, false) > q {
								if byte_at(h, q - 1) == '.' {
									q -= 1
								}
								emit(h, TOKEN_STRING, p, q)
								h.ptr = q
								break
							}
							q += 1
						}
					}
					continue
				}
			}
			if c == '|' {
				v = lex_line_byte_before(h, lhs)
				if in_set(v, {'-', '.', '<', '=', '>', '~'}) {
					p = h.ptr
					if byte_in_range(h, p) == '"' {
						q = p
						for {
							q += 1
							tok = byte_in_range(h, q)
							if in_set(tok, {'\x00', '\n', '\r', '"'}) {
								break
							}
						}
						if tok == '"' {
							p = q
						}
					}
					p = scan_find3(h, p, '|', '\n', '\r')
					if byte_in_range(h, p) == '|' {
						emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
						emit(h, TOKEN_STRING, h.ptr, p)
						h.ptr = p + 1
						emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
						continue
					}
				}
			}
			if c == ':' {
				// `:::name` applies a class
				if c2 == ':' && byte_in_range(h, lhs + 2) == ':' {
					h.ptr = lhs + 3
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					p = h.ptr
					scan_ident_run(h, '-')
					emit(h, TOKEN_TYPE, p, h.ptr)
					continue
				}
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				if style || attr {
					continue
				}
				// the rest of the line is a message, description, or value
				p = lex_skip_space_at(h, h.ptr)
				emit_gap(h, h.ptr, p)
				h.ptr = p
				scan_to_line_end(h)
				q = p
				for {
					if q < h.ptr {
						v = byte_at(h, q)
						if is_digit(v) || v == '.' || in_set(v, {'\t', ' '}) {
							q += 1
							continue
						}
					}
					break
				}
				emit(h, TOKEN_NUMBER if q == h.ptr else TOKEN_STRING, p, h.ptr)
				continue
			}
			// `[*]` starts and ends state diagrams
			if c == '[' && c2 == '*' && byte_in_range(h, lhs + 2) == ']' {
				h.ptr = lhs + 3
				tok = TOKEN_CONSTANT_BUILTIN
				break emit_block
			}
			if c == '@' && c2 == '{' {
				h.ptr = lhs + 2
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				attr = true
				continue
			}
			if c == '}' && attr {
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				attr = false
				continue
			}
			// `#f9f` colors in style lists
			if c == '#' && style {
				scan_ident_run(h, '_')
				tok = TOKEN_STRING_SPECIAL
				break emit_block
			}
			punct: {
				shape: {
					if is_ident_continue(c) {
						scan_ident_run(h, '_')
						// `-` joins words (`DELIVERY-ADDRESS`, `cherry-pick`) except
						// in sequence diagrams, where `A-xB` is a link
						for {
							if kind != 3 && byte_in_range(h, h.ptr) == '-' &&
								is_ident_continue(byte_in_range(h, h.ptr + 1)) {
								h.ptr += 1
								scan_ident_run(h, '_')
							} else {
								break
							}
						}
						p = h.ptr
						c2 = byte_in_range(h, p)
						if is_digit(c) {
							emit(h, TOKEN_NUMBER, lhs, p)
							continue
						}
						// values in style lists and `@{ ... }` are never keywords;
						// `style` shares the table hash of `state`
						v = NONE
						if !style && !attr {
							v = TOKEN_KEYWORD | 512 if p - lhs == 5 &&
								match_at(h, lhs, "style") else keyword_value(h, &mermaid_words, lhs, p)
						}
						if i32(v) >= 0 {
							emit(h, v & 255, lhs, p)
							if first && (v >> 8) == 1 {
								h.ptr = lex_skip_space_at(h, p)
								emit_gap(h, p, h.ptr)
								p = h.ptr
								scan_to_line_end(h)
								emit(h, TOKEN_STRING, p, h.ptr)
							}
							style = style || (v >> 8) == 2
							continue
						}
						// `TD`, `LR`, and other directions
						value := p - lhs == 2
						q = load16(h, lhs)
						if value & (q == pack32("TD") || q == pack32("TB") || q == pack32("BT") || q == pack32("RL") ||
							q == pack32("LR")) {
							emit(h, TOKEN_CONSTANT, lhs, p)
							continue
						}
						if c2 == ':' && (style || attr) {
							emit(h, TOKEN_PROPERTY, lhs, p)
							continue
						}
						if kind == 2 {
							emit(h, TOKEN_FUNCTION if c2 == '(' else TOKEN_VARIABLE, lhs, p)
							continue
						}
						emit(h, TOKEN_VARIABLE, lhs, p)
						// a node id glued to its shape: `A[text]`, `B((text))`, `C{text}`, `D>text]`
						if in_set(c2, {'(', '[', '{'}) || c2 == '>' {
							break shape
						}
						continue
					}
					// a bare `[text]` or `(text)` node, as in mindmaps
					if kind == 2 || c != '[' && c != '(' {
						break punct
					}
					p = lhs
				}
				// shape openers `[[`, `[(`, `((`, `{{`, `[/`; the label is one
				// quoted string or runs to the closer of the last opener bracket on
				// this line
				q = p
				for {
					v = byte_in_range(h, q)
					q += 1
					c = byte_in_range(h, q)
					if !in_set(c, {'(', '[', '{'}) {
						break
					}
				}
				if c == '/' || c == '\\' {
					q += 1
				}
				emit(h, TOKEN_PUNCTUATION_BRACKET, p, q)
				h.ptr = q
				if byte_in_range(h, q) == '"' {
					continue
				}
				p = scan_find3(h, q, ')' if v == '(' else ('}' if v == '{' else ']'), '\n', '\r')
				if p > q {
					c = byte_at(h, p - 1)
					if c == '/' || c == '\\' {
						p -= 1
					}
				}
				emit(h, TOKEN_STRING, q, p)
				h.ptr = p
				c = byte_in_range(h, p)
				if c == '/' || c == '\\' {
					h.ptr += 1
				}
				for {
					c = byte_in_range(h, h.ptr)
					if !in_set(c, {')', ']', '}'}) {
						break
					}
					h.ptr += 1
				}
				emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
				continue
			}
			// punctuation
			tok = TOKEN_PUNCTUATION_DELIMITER if c == ',' ||
				c == ';' else (TOKEN_PUNCTUATION_BRACKET if in_set(c,
					{'(', ')', '[', ']', '{', '}'}) else (TOKEN_OPERATOR if in_set(c, {'!', '#', '$', '%', '&', '*', '+', '-', '.', '/', ':', '<', '=', '>', '?', '@', '\\', '^', '|', '~'}) else TOKEN_NONE))
		}
		emit(h, tok, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.mermaid,
			Mermaid_Carry{kind = kind, mid = mid, style = style, attr = attr, dir = dir, quote = quote})
		h.stream_depth = false
	}
}
