// Ported from pierre/packages/highlights/src/langs/jsx.wat (Apache-2.0)
#+private
package highlights

Jsx_State :: struct {
	// ---- JSX ----
	// Set while `tsx_expression_end` drives the markup steps below to find where
	// an expression ends: the steps then move the cursor and the mode stack
	// exactly as when lexing, but emit nothing and leave the stream modes alone
	jsx_mute: bool,
	// MDX sets this to 1 while it resumes a JSX tag that an earlier chunk left
	// open. When the root tag ends, the markup steps store the end here and
	// move `h.end` to it, so the lexer stops where whole input bounds the tag.
	jsx_root_end: u32,
	jsx_stack: [1024]u32,
}

// Markup scanner and mode stack shared by JSX and TSX.
// Modes:
// 1 TAG: scan attributes. TSRX stores the raw-text kind in target until `>`.
// 2 CONTENT: scan children between `>` and the closing tag.
// 3 CONTAINER: tokenize an expression until braceDepth returns to target.
// TSRX also uses:
// 4 DIRECTIVE: tokenize through the matching `}` or a bare element body.
// 5 SCRIPT: tokenize until the scanner reports `</script`.
// 6 STYLE: scan CSS. The target field stores its resumable state.
// 7 CLOSE TAIL: finish `</{expr}>` after its expression.
//
// Count pushes beyond the 512-entry capacity without storing them.
// This keeps pushes and pops balanced. Clamp reads to the deepest stored
// entry until the depth returns below capacity, as in `brk_push`.
jsx_push :: proc(h: ^Lexer, mode, target: u32) {
	if h.jsx_sp < 512 {
		h.jsx_stack[h.jsx_sp * 2] = mode
		h.jsx_stack[h.jsx_sp * 2 + 1] = target
	}
	h.jsx_sp += 1
}

// address of the top entry, clamped to the last stored one (`h.jsx_sp` > 0)
jsx_top_slot :: proc(h: ^Lexer) -> u32 {
	i := h.jsx_sp - 1
	if i > 511 {
		i = 511
	}
	return i * 2
}

jsx_top_mode :: proc(h: ^Lexer) -> u32 {
	if h.jsx_sp == 0 {
		return 0
	}
	return h.jsx_stack[jsx_top_slot(h)]
}

jsx_top_target :: proc(h: ^Lexer) -> u32 {
	if h.jsx_sp == 0 {
		return 0
	}
	return h.jsx_stack[jsx_top_slot(h) + 1]
}

// modes that scan bytes rather than tokens: TAG, CONTENT, STYLE, CLOSE TAIL
jsx_byte_mode :: proc(mode: u32) -> bool {
	return mode - 1 <= 1 || mode >= 6
}

// pop one element. Whatever completed - an element or a container - is an
// ended expression, so the following tokens must see it as one (identifier):
// also INSIDE a container, or `{<b/> / 2}` would read the `/` as a regexp
jsx_pop :: proc(h: ^Lexer) {
	if h.jsx_sp != 0 {
		h.jsx_sp -= 1
	}
	h.prev_tok = LEX_IDENTIFIER
	h.lto = LEX_IDENTIFIER
	// TSRX: an element in statement position ends its statement, so the
	// pipeline sees a statement start after it and a `<tag` sibling opens
	// the next element; the scanner keeps the ended-expression view for
	// `/`. A directive whose body was that bare element ends with it
	if ecma_has_tsrx(h) {
		h.prev_tok = LEX_EOF
		if jsx_top_mode(h) == 4 && h.brace_depth == jsx_top_target(h) {
			h.jsx_sp -= 1
		}
	}
}

// `emit` and `emit_gap` for the markup steps, silenced by `h.jsx_mute`
jsx_emit :: proc(h: ^Lexer, hl, lhs, rhs: u32) {
	if !h.jsx_mute {
		emit(h, hl, lhs, rhs)
	}
}

jsx_gap :: proc(h: ^Lexer, lhs, rhs: u32) {
	if !h.jsx_mute {
		emit_gap(h, lhs, rhs)
	}
}

// [A-Za-z_$]
jsx_name_start :: proc(c: u32) -> bool {
	return is_letter(c) || c == '_' || c == '$'
}

// tag-name continue: [A-Za-z0-9_$.:-]
jsx_name_cont :: proc(c: u32) -> bool {
	return in_set(c, LETTERS | DIGITS | Byte_Set{'$', '-', '.', ':', '_'})
}

// `p` past a tag-name run
jsx_name_end_at :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		if !jsx_name_cont(byte_at(h, p)) {
			break
		}
		p += 1
	}
	return p
}

// `p` past blanks and line breaks
jsx_space_end_at :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		c := byte_at(h, p)
		if !is_space(c) {
			break
		}
		p += 1
	}
	return p
}

// Check whether `<` at `p` can open JSX without consuming input.
// Accept `<>` or a name followed by `>`, `/`, `{`, a quote, or another name.
// TypeScript also accepts type arguments, such as `<Select<Option>`.
// Reject arrow type parameters after an optional `const`: a name followed
// by `,` or `=`, or by `extends` then anything except `=`, `>`, or `/`.
jsx_validate :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	if p >= h.end {
		return false
	}
	c := byte_at(h, p)
	if c == '>' {
		return true
	}
	// TSRX dynamic tag `<{expr}`
	if ecma_has_tsrx(h) && c == '{' {
		return true
	}
	if !jsx_name_start(c) {
		return false
	}
	name := p
	p = jsx_name_end_at(h, p + 1)
	if ecma_has_type_script(h) {
		// `<const T`: judge the name after the modifier
		if p - name == 5 && match_at(h, name, "cons") && byte_at(h, name + 4) == 't' {
			c = lex_skip_space_at(h, p)
			if c > p && jsx_name_start(tsx_byte(h, c)) {
				p = jsx_name_end_at(h, c)
			}
		}
		p = lex_skip_space_at(h, p)
		c = tsx_byte(h, p)
		if c == ',' || c == '=' {
			return false
		}
		if c == '<' {
			return true
		}
		if p + 7 <= h.end && match_at(h, p, "extends") {
			if !jsx_name_cont(tsx_byte(h, p + 7)) {
				c = tsx_byte(h, lex_skip_space_at(h, p + 7))
				if !in_set(c, {'/', '=', '>'}) {
					return false
				}
			}
		}
	} else {
		p = lex_skip_space_at(h, p)
	}
	// a line-fed chunk ends at a line break, so the tag may go on there
	c = tsx_byte(h, p)
	if c == 0 || is_newline(c) {
		return true
	}
	return in_set(c, {'/', '>', '{'}) || jsx_name_start(c) || c == '"' || c == '\''
}

// scan + emit the tag name at `h.ptr`: lowercase simple names are `tag.jsx`,
// Capitalized or dotted names are `tag.component.jsx` - Zed's tsx captures.
// empty names - fragments - emit nothing. Returns the TSRX raw-text kind
// of the name - 1 script, 2 style - else 0
jsx_emit_name :: proc(h: ^Lexer) -> u32 {
	dotted: bool
	kind: u32
	from := h.ptr
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		if !jsx_name_cont(c) {
			break
		}
		if c == '.' {
			dotted = true
		}
		h.ptr += 1
	}
	if h.ptr > from {
		jsx_emit(h, TOKEN_TAG_COMPONENT_JSX if dotted || is_upper(byte_at(h, from)) else TOKEN_TAG_JSX, from, h.ptr)
		if ecma_has_tsrx(h) {
			kind = tsrx_raw_kind(h, from, h.ptr)
		}
	}
	return kind
}

// a `{` at `h.ptr` opens an expression container: pull the l_brace through the
// tokenizer so brace/template bookkeeping stays consistent, then let the
// token pipeline run until braceDepth returns to the recorded target
jsx_open_container :: proc(h: ^Lexer) {
	next_token(h)
	// a TSRX `@{` statement container - the two-byte l_brace - splits into
	// its directive `@` and an ordinary `{`
	if h.rhs - h.lhs == 2 {
		tsrx_emit_container_open(h, h.lhs, h.rhs)
	} else {
		jsx_emit(h, TOKEN_PUNCTUATION_BRACKET, h.lhs, h.rhs)
	}
	jsx_push(h, 3, h.brace_depth - 1)
	h.prev_tok = LEX_L_BRACE
}

// Scan whitespace and one attribute or tag end. Always advance `h.ptr`
// or change mode. For `<Select<Option> ...>`, store type-argument depth
// in target above the TSRX raw-text kind, in steps of 256.
// This prevents a type argument's `>` from opening the tag across chunks.
// Names in the type-argument list are types.
jsx_tag_step :: proc(h: ^Lexer) {
	q: u32
	from := h.ptr
	h.ptr = jsx_space_end_at(h, h.ptr)
	jsx_gap(h, from, h.ptr)
	if h.ptr >= h.end {
		return
	}
	from = h.ptr
	c := byte_at(h, h.ptr)
	// the TAG entry: this step runs only in mode 1, so the stack is not empty
	slot := jsx_top_slot(h)
	// `>` - closes an open type-argument list, else the tag opens: children
	// follow. A TSRX raw-text element - the open tag recorded its kind in the
	// entry's target field - takes the style body mode with a fresh CSS
	// state, or the script body mode with the token pipeline at a statement
	// start
	if c == '>' {
		h.ptr += 1
		q = h.jsx_stack[slot + 1]
		if q >= 256 {
			jsx_emit(h, TOKEN_PUNCTUATION_BRACKET, from, h.ptr)
			h.jsx_stack[slot + 1] = q - 256
			return
		}
		jsx_emit(h, TOKEN_PUNCTUATION_BRACKET_JSX, from, h.ptr)
		h.jsx_stack[slot] = 2
		if q == 2 {
			h.jsx_stack[slot] = 6
			h.jsx_stack[slot + 1] = 260
		}
		if q == 1 {
			h.jsx_stack[slot] = 5
			h.jsx_stack[slot + 1] = 0
			h.prev_tok = LEX_EOF
			h.lto = LEX_EOF
		}
		return
	}
	// TS: `<` opens a type-argument list
	if c == '<' && ecma_has_type_script(h) {
		h.ptr += 1
		jsx_emit(h, TOKEN_PUNCTUATION_BRACKET, from, h.ptr)
		h.jsx_stack[slot + 1] = h.jsx_stack[slot + 1] + 256
		return
	}
	if c == '/' {
		q = tsx_byte(h, h.ptr + 1)
		// `/>` - self-closing
		if q == '>' {
			h.ptr += 2
			jsx_emit(h, TOKEN_PUNCTUATION_BRACKET_JSX, from, h.ptr)
			jsx_pop(h)
			return
		}
		// `// ...` between attributes runs to the line end
		if q == '/' {
			scan_to_line_end(h)
			jsx_emit(h, TOKEN_COMMENT, from, h.ptr)
			return
		}
		// `/* ... */`; still open at a chunk end, the next chunk resumes it
		// through `tsx_resume`, which returns to this tag mode
		if q == '*' {
			h.ptr += 2
			scan_block_comment_end(h)
			jsx_emit(h, TOKEN_COMMENT, from, h.ptr)
			if h.tsx_streaming && !h.jsx_mute {
				if block_comment_open(h, from, h.ptr) {
					h.tsx_stream_mode = 2
				}
			}
			return
		}
	}
	// `{` - spread attribute or expression value
	if c == '{' {
		jsx_open_container(h)
		return
	}
	// quoted attribute value (may span lines; no escapes in JSX strings)
	if c == '"' || c == '\'' {
		q = c
		h.ptr = scan_find3(h, h.ptr + 1, q, q, q)
		if h.ptr < h.end {
			h.ptr += 1
		} else if h.tsx_streaming && !h.jsx_mute {
			h.tsx_stream_mode = 6 if q == 34 else 7
		}
		jsx_emit(h, TOKEN_STRING, from, h.ptr)
		return
	}
	// `=` between an attribute name and its value; `=>` of a function type
	// inside type arguments must not close the list
	if c == '=' {
		h.ptr += 1
		if tsx_byte(h, h.ptr) == '>' {
			if h.jsx_stack[slot + 1] >= 256 {
				h.ptr += 1
				jsx_emit(h, TOKEN_OPERATOR, from, h.ptr)
				return
			}
		}
		jsx_emit(h, TOKEN_PUNCTUATION_DELIMITER_JSX, from, h.ptr)
		return
	}
	// attribute name, or a type name inside type arguments
	if jsx_name_start(c) {
		for {
			h.ptr += 1
			if h.ptr >= h.end {
				break
			}
			if !jsx_name_cont(byte_at(h, h.ptr)) {
				break
			}
		}
		jsx_emit(h, TOKEN_TYPE if h.jsx_stack[slot + 1] >= 256 else TOKEN_ATTRIBUTE_JSX, from, h.ptr)
		return
	}
	// anything else: one lenient plain byte; a `,` between type arguments
	// is a delimiter
	h.ptr += 1
	jsx_emit(h, TOKEN_PUNCTUATION_DELIMITER if c == ',' && h.jsx_stack[slot + 1] >= 256 else TOKEN_NONE, from, h.ptr)
}

// the lenient tail of a close tag after its name: whitespace, then `>`;
// any other byte ends it early. Returns 1 once the tag ended, 0 at the
// input end; the caller pops the element
jsx_close_tag_tail :: proc(h: ^Lexer) -> bool {
	seg := h.ptr
	h.ptr = jsx_space_end_at(h, h.ptr)
	jsx_gap(h, seg, h.ptr)
	if h.ptr >= h.end {
		return false
	}
	if byte_at(h, h.ptr) == '>' {
		h.ptr += 1
		jsx_emit(h, TOKEN_PUNCTUATION_BRACKET_JSX, h.ptr - 1, h.ptr)
	}
	return true
}

// a tail cut at the input end waits in mode 7 (CLOSE TAIL)
jsx_close_tail_step :: proc(h: ^Lexer) {
	if jsx_close_tag_tail(h) {
		jsx_pop(h)
	} else {
		h.jsx_stack[jsx_top_slot(h)] = 7
	}
}

// The outermost element's start tag is complete: it closed with `/>`, or
// its `>` switched it to children. `m` is the top mode.
jsx_root_done :: proc(h: ^Lexer, m: u32) -> bool {
	return h.jsx_sp == 0 || h.jsx_sp == 1 && m == 2
}

// Run markup steps from mode `m` until the stack leaves markup mode
// or input ends. The lexer and `tsx_expression_end` share this loop.
// Use one call per markup region instead of per attribute or text run.
jsx_run_bytes :: proc(h: ^Lexer, m: u32) {
	m := m
	for {
		if m == 1 {
			jsx_tag_step(h)
		} else if m == 2 {
			jsx_content_step(h)
		} else if m == 6 {
			tsrx_style_step(h)
		} else {
			jsx_close_tail_step(h)
		}
		m = jsx_top_mode(h)
		if h.jsx_root_end == 1 {
			if jsx_root_done(h, m) {
				h.jsx_root_end = h.ptr
				h.end = h.ptr
				return
			}
		}
		if !jsx_byte_mode(m) || h.ptr >= h.end {
			break
		}
	}
}

// one step between `>` and the closing tag: a text run, then one structural
// item - a child tag, a close tag, a `{...}` container, or a stray byte.
// TSRX text also stops at `@{` containers, `@if`-style directive heads, a
// bare `finally {` clause head, and JavaScript comments: `/* */` anywhere,
// `//` where only blanks precede it since the run start or the line start
jsx_content_step :: proc(h: ^Lexer) {
	act, c, c2: u32
	tsrx := ecma_has_tsrx(h)
	seg := h.ptr
	bound := h.ptr
	// text run up to `<` or `{`, hopping plain text 16 bytes per step;
	// `&entity;` gets a string.special span
	text_done: {
		p: u32
		// TSRX: `finally {` as the first word of the run heads a try clause; the
		// blanks before it are text, as they are when the run holds no clause
		if tsrx {
			p = tsrx_finally_ahead(h, h.ptr)
			if p != 0 {
				h.ptr = p
				act = 2
				break text_done
			}
		}
		for {
			if tsrx {
				h.ptr = tsrx_content_find(h, h.ptr)
			} else {
				h.ptr = scan_find3(h, h.ptr, '<', '{', '&')
			}
			if h.ptr >= h.end {
				break
			}
			c = byte_at(h, h.ptr)
			if c == '<' || c == '{' {
				break
			}
			if c == '&' {
				p = h.ptr + 1
				for p < h.end {
					c2 = byte_at(h, p)
					if !is_letter(c2) && !is_digit(c2) && c2 != '#' {
						break
					}
					p += 1
				}
				if p > h.ptr + 1 && p < h.end && tsx_byte(h, p) == ';' {
					jsx_emit(h, TOKEN_TEXT_JSX, seg, h.ptr)
					jsx_emit(h, TOKEN_STRING_SPECIAL, h.ptr, p + 1)
					h.ptr = p + 1
					seg = h.ptr
				} else {
					// a bare `&`: plain text
					h.ptr += 1
				}
				continue
			}
			// TSRX text specials: LF, `@`, `/`
			if c == '\n' {
				// `finally {` after a line's indentation heads a try clause
				p = tsrx_finally_ahead(h, h.ptr + 1)
				if p != 0 {
					h.ptr = p
					act = 2
					break
				}
				h.ptr += 1
				continue
			}
			if c == '@' {
				if tsx_byte(h, h.ptr + 1) == '{' {
					act = 1
					break
				}
				if tsrx_directive_at(h, h.ptr + 1) {
					act = 2
					break
				}
				h.ptr += 1
				continue
			}
			// `/`: a block comment anywhere, a line comment at a boundary
			c2 = tsx_byte(h, h.ptr + 1)
			if c2 == '*' {
				jsx_emit(h, TOKEN_TEXT_JSX, seg, h.ptr)
				seg = h.ptr
				h.ptr += 2
				scan_block_comment_end(h)
				jsx_emit(h, TOKEN_COMMENT, seg, h.ptr)
				// open at the chunk end: the next chunk resumes the comment
				if h.tsx_streaming && block_comment_open(h, seg, h.ptr) {
					h.tsx_stream_mode = 2
				}
				seg = h.ptr
				bound = h.ptr
				continue
			}
			if c2 == '/' && tsrx_at_boundary(h, bound, h.ptr) {
				jsx_emit(h, TOKEN_TEXT_JSX, seg, h.ptr)
				seg = h.ptr
				scan_to_line_end(h)
				jsx_emit(h, TOKEN_COMMENT, seg, h.ptr)
				seg = h.ptr
				bound = h.ptr
				continue
			}
			h.ptr += 1
		}
	}
	jsx_emit(h, TOKEN_TEXT_JSX, seg, h.ptr)
	if h.ptr >= h.end {
		return
	}
	// TSRX: a directive head the token pipeline scans
	if act == 2 {
		jsx_push(h, 4, h.brace_depth)
		return
	}
	// a `{` container, or a TSRX `@{` one
	if act == 1 || c == '{' {
		jsx_open_container(h)
		return
	}
	// `<...`
	seg = h.ptr
	c2 = tsx_byte(h, h.ptr + 1)
	// `</name >` closes this element
	if c2 == '/' {
		h.ptr += 2
		jsx_emit(h, TOKEN_PUNCTUATION_BRACKET_JSX, seg, h.ptr)
		jsx_emit_name(h)
		// TSRX dynamic close tag `</{expr}>`: the tail waits for its container
		if tsrx && tsx_byte(h, h.ptr) == '{' {
			h.jsx_stack[jsx_top_slot(h)] = 7
			jsx_open_container(h)
			return
		}
		jsx_close_tail_step(h)
		return
	}
	// `<name` / `<>` opens a child; TSRX also `<{expr}`
	if jsx_name_start(c2) || c2 == '>' || tsrx && c2 == '{' {
		h.ptr += 1
		jsx_emit(h, TOKEN_PUNCTUATION_BRACKET_JSX, seg, h.ptr)
		jsx_push(h, 1, jsx_emit_name(h))
		return
	}
	// a stray `<`: plain text
	h.ptr += 1
	jsx_emit(h, TOKEN_TEXT_JSX, seg, h.ptr)
}

hl_jsx :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_JSX)
	hl_ecma(h, 2)
}

hl_jsx_stream :: proc(h: ^Lexer, reset: bool) {
	language_scope(h, LANGUAGE_JSX)
	hl_ecma_stream(h, 2, reset)
}
