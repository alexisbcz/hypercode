// Ported from pierre/packages/highlights/src/langs/tsrx.wat (Apache-2.0)
#+private
package highlights

// the first `length` bytes at `p` as a little-endian word, `length` <= 8. The load
// may pass `h.end` into the buffer slack; the mask drops those bytes
tsrx_word :: proc(h: ^Lexer, p, length: u32) -> u64 {
	if length >= 8 {
		return load64(h, p)
	}
	return load64(h, p) & ((u64(1) << (u64(length << 3) & 63)) - 1)
}

// identifier byte: [A-Za-z0-9_$]
tsrx_ident_byte :: proc(c: u32) -> bool {
	return jsx_name_start(c) || is_digit(c)
}

// the directive word [lhs,rhs) - the bytes after an `@` - as the keyword
// kind it acts like. if/for/switch/try/case/default/catch keep their own
// kind, so the scanner's paren and brace bookkeeping and the parameter
// machine treat `@if (x) {` and `@catch (e) {` like the plain statements.
// else/empty/pending are clause heads that a block follows, so they share
// keyword_else. Any other word returns `lex`.invalid
tsrx_directive_kind :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	// eight of the words are JavaScript keywords: the keyword table names them
	k := is_keyword(h, lhs, rhs)
	if lex_is(k, .Tsrx_Directive) {
		return k
	}
	length := rhs - lhs
	if length == 5 && tsrx_word(h, lhs, 5) == pack64("empty") ||
		length == 7 && tsrx_word(h, lhs, 7) == pack64("pending") {
		return LEX_KEYWORD_ELSE
	}
	return LEX_INVALID
}

// do the identifier bytes at `p` - right after an `@` in template text -
// spell a directive word? pure lookahead
tsrx_directive_at :: proc(h: ^Lexer, p: u32) -> bool {
	e := p
	for e < h.end {
		if !tsrx_ident_byte(byte_at(h, e)) {
			break
		}
		e += 1
	}
	return tsrx_directive_kind(h, p, e) != LEX_INVALID
}

// TSRX declaration words the keyword table does not hold. `fragment`
// before a name, `(`, or `<` heads a component and reads like `function`;
// `module` before a name declares a submodule and reads like `namespace`.
// Both are reserved identifiers, so anywhere else they stay identifiers
tsrx_word_kind :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	length := rhs - lhs
	if length == 8 {
		if !match_at(h, lhs, "fragment") {
			return LEX_IDENTIFIER
		}
	} else {
		if length != 6 {
			return LEX_IDENTIFIER
		}
		if tsrx_word(h, lhs, 6) != pack64("module") {
			return LEX_IDENTIFIER
		}
	}
	c := tsx_byte(h, lex_skip_space_at(h, rhs))
	if length == 8 {
		if jsx_name_start(c) || c == '(' || c == '<' {
			return LEX_KEYWORD_FUNCTION
		}
		return LEX_IDENTIFIER
	}
	if jsx_name_start(c) {
		return LEX_CTXWORD_NAMESPACE
	}
	return LEX_IDENTIFIER
}

// `index` or `key`: the clause words of a `@for` head
tsrx_for_clause_word :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	length := rhs - lhs
	if length == 5 {
		return tsrx_word(h, lhs, 5) == pack64("index")
	}
	if length == 3 {
		return tsrx_word(h, lhs, 3) == pack64("key")
	}
	return false
}

// does the tag name [lhs,rhs) open a raw-text element? 1 script, 2 style,
// 0 other. Exact lowercase: `<Style>` is a component
tsrx_raw_kind :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	length := rhs - lhs
	if length == 6 {
		if tsrx_word(h, lhs, 6) == pack64("script") {
			return 1
		}
	}
	if length == 5 {
		if tsrx_word(h, lhs, 5) == pack64("style") {
			return 2
		}
	}
	return 0
}

// is `p` the `<` of `</script` (kind 1) or `</style` (kind 2), with the
// name ending there: whitespace, `>`, `/`, or the input end?
tsrx_raw_close :: proc(h: ^Lexer, p, kind: u32) -> bool {
	n: u32 = 8 if kind == 1 else 7
	if p + n > h.end {
		return false
	}
	if !match_at(h, p, "</") {
		return false
	}
	// the name after `</`: `script` for kind 1, `style` for kind 2
	if tsrx_word(h, p + 2, n - 2) != (pack64("script") if kind == 1 else pack64("style")) {
		return false
	}
	if p + n >= h.end {
		return true
	}
	c := byte_at(h, p + n)
	return in_set(c, {'\t', '\n', '', '', '\r', ' ', '/', '>'})
}

// the next byte at or after `p` that ends a TSRX text run - `<` `{` `&`
// `@` `/` or LF - else `h.end`. 16 bytes per step, like `scan_find3`
tsrx_content_find :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	if p >= h.end {
		return h.end
	}
	for {
		w := load128(h, p)
		mask := bitmask(vec_or(vec_or(vec_or(vec_eq(w, splat('<')), vec_eq(w, splat('{'))), vec_or(vec_eq(w, splat('&')), vec_eq(w, splat('@')))),
			vec_or(vec_eq(w, splat('/')), vec_eq(w, splat('\n')))))
		if mask != 0 {
			p += trailing_zeros(mask)
			break
		}
		p += 16
		if p >= h.end {
			break
		}
	}
	return p if p < h.end else h.end
}

// only blanks between `bound` and `p`, or since the last line break before
// `p`: where a `//` starts a comment in template text. `bound` is the start
// of the text run, or the end of the last comment in it
tsrx_at_boundary :: proc(h: ^Lexer, bound, p: u32) -> bool {
	p := p
	for p > bound {
		c := byte_at(h, p - 1)
		if is_newline(c) {
			return true
		}
		if !is_blank(c) {
			return false
		}
		p -= 1
	}
	return true
}

// `finally` after the blanks at `p`, itself followed by blanks and `{`: the
// bare clause head of a template `@try`. Returns its position, else 0
tsrx_finally_ahead :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	p = jsx_space_end_at(h, p)
	if p + 7 > h.end {
		return 0
	}
	if tsrx_word(h, p, 7) != pack64("finally") {
		return 0
	}
	q := p + 7
	if tsrx_ident_byte(tsx_byte(h, q)) {
		return 0
	}
	return p if tsx_byte(h, jsx_space_end_at(h, q)) == '{' else 0
}

// one step inside a `<style>` body (mode 6): CSS up to `</style`, then
// the close tag. The CSS lexer's resumable state lives in the stack
// entry's target field, so a body cut by a chunk end continues in the
// next chunk with the same state a whole-buffer run reaches there
tsrx_style_step :: proc(h: ^Lexer) {
	found: bool
	from := h.ptr
	p := from
	for {
		p = lex_find_byte(h, p, '<')
		if p >= h.end {
			break
		}
		if tsrx_raw_close(h, p, 2) {
			found = true
			break
		}
		p += 1
	}
	if p > from {
		slot := jsx_top_slot(h)
		save_ptr := h.ptr
		save_end := h.end
		save_streaming := h.streaming
		save_dialect := h.css_dialect
		h.ptr = from
		h.end = p
		h.streaming = false
		h.css_dialect = 0
		h.jsx_stack[slot + 1] = hl_css_impl(h, h.jsx_stack[slot + 1])
		h.css_dialect = save_dialect
		h.streaming = save_streaming
		h.end = save_end
		h.ptr = save_ptr
	}
	h.ptr = p
	if !found {
		return
	}
	h.ptr = p + 2
	emit(h, TOKEN_PUNCTUATION_BRACKET_JSX, p, h.ptr)
	jsx_emit_name(h)
	jsx_close_tail_step(h)
}

// emit a `@{` statement-container opener - the scanner's two-byte
// l_brace: the `@` keeps the directive color, the `{` is an ordinary
// bracket like the `}` that closes it
tsrx_emit_container_open :: proc(h: ^Lexer, lhs, rhs: u32) {
	emit(h, TOKEN_KEYWORD_CONTROL, lhs, lhs + 1)
	emit(h, TOKEN_PUNCTUATION_BRACKET, lhs + 1, rhs)
}

hl_tsrx :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TSRX)
	hl_ecma(h, 7)
}

hl_tsrx_stream :: proc(h: ^Lexer, reset: bool) {
	language_scope(h, LANGUAGE_TSRX)
	hl_ecma_stream(h, 7, reset)
}
