// Ported from pierre/packages/highlights/src/langs/html.wat (Apache-2.0)
#+private
package highlights

Html_State :: struct {
	// Svelte and Astro split HTML ranges at `{`, including inside start tags.
	// Save unfinished attribute state in `h.html_open_tag`:
	// 1 | after-`=` << 1 | open quote << 8 | raw-text kind << 16.
	// Zero means no open tag. The owner clears this before each range,
	// then reads it to resume attributes after the expression.
	html_open_tag: u32,
}

// does [lhs,rhs) name a raw-text element? 1=script 2=style 0=other.
// the OR 0x20 fold is safe: letters fold, digits/dashes already have bit 5
raw_text_kind :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	length := rhs - lhs
	if length - 5 <= 1 {
		// the name's `length` bytes, folded
		w := (load64(h, lhs) | 0x202020202020) & ((u64(1) << (u64(length << 3) & 63)) - 1)
		return u32(w == pack64("script")) | (u32(w == pack64("style")) << 1)
	}
	return 0
}

// is `p` the start of `</script` (kind 1) or `</style` (kind 2), followed by
// a name-ending byte? `p` points at the `<`.
is_raw_text_close :: proc(h: ^Lexer, p, kind: u32) -> bool {
	// bytes p+1.. = "/script" for kind 1, else "/style": `n` bytes with the
	// letters folded (the slash is not)
	n: u32 = 7 if kind == 1 else 6
	tp := p + n + 1
	if tp > h.end {
		return false
	}
	if ((load64(h, p + 1) |
		0x2020202020202000) & ((u64(1) << (u64(n << 3) & 63)) - 1)) != (pack64("/script") if kind == 1 else pack64("/style")) {
		return false
	}
	// the close-tag name must end here: whitespace, `>`, `/`, or input end
	if tp >= h.end {
		return true
	}
	t := byte_at(h, tp)
	return in_set(t, {'\t', '\n', '', '', '\r', ' ', '/', '>'})
}

html_text_kind :: proc(h: ^Lexer, p, length: u32) -> u32 {
	if length == 8 {
		if (load64(h, p) | 0x2020202020202020) == pack64("textarea") {
			return 60
		}
	}
	if length == 5 {
		if ((load64(h, p) | 0x2020202020) & 0xffffffffff) == pack64("title") {
			return 61
		}
	}
	return 0
}

html_rcdata :: proc(h: ^Lexer, kind: u32) {
	length: u32 = 8 if kind == 60 else 5
	from := h.ptr
	for {
		h.ptr = lex_find_either(h, h.ptr, '<', '&')
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) == '&' {
			emit(h, TOKEN_NONE, from, h.ptr)
			from = h.ptr
			if html_entity(h) {
				from = h.ptr
				continue
			}
		} else {
			name := h.ptr + 2
			if byte_at(h, h.ptr + 1) == '/' && name + length <= h.end {
				c := byte_in_range(h, name + length)
				if is_space(c) || in_set(c, {'/', '>'}) {
					if html_text_kind(h, name, length) != 0 {
						break
					}
				}
			}
		}
		h.ptr += 1
	}
	emit(h, TOKEN_NONE, from, h.ptr)
	stream_set_region(h, kind)
}

// scan a character reference at `&`; emits it as string.escape and returns 1,
// or returns 0 leaving `h.ptr` on the `&`
html_entity :: proc(h: ^Lexer) -> bool {
	c: u32
	q := h.ptr + 1
	if q < h.end && byte_at(h, q) == '#' {
		q += 1
	}
	for q < h.end {
		// 32 covers the longest named reference (CounterClockwiseContourIntegral)
		if q - h.ptr > 32 {
			break
		}
		c = byte_at(h, q)
		ok: {
			if is_digit(c) {
				break ok
			}
			if is_letter(c) {
				break ok
			}
			break
		}
		q += 1
	}
	// need at least one name character and a closing `;`
	if q - h.ptr <= (2 if byte_at(h, h.ptr + 1) == '#' else 1) || q >= h.end || byte_at(h, q) != ';' {
		return false
	}
	if byte_at(h, h.ptr + 1) == '#' {
		c = h.ptr + 2
		hex := (byte_at(h, c) | ' ') == 'x'
		c += u32(hex)
		if c >= q {
			return false
		}
		for {
			if !is_digit(byte_at(h, c)) && (!hex || (byte_at(h, c) | ' ') - 'a' > 5) {
				return false
			}
			c += 1
			if c >= q {
				break
			}
		}
	}
	emit(h, TOKEN_STRING_SPECIAL, h.ptr, q + 1)
	h.ptr = q + 1
	return true
}

// `<!--` comment: advance past `-->` (or to `h.end`) and emit the whole token.
// The close scan, the spec's abrupt-closing rule (`<!-->` and `<!--->` are
// complete comments), and the streaming checkpoint are byte-identical to an
// XML comment section, so delegate.
html_comment :: proc(h: ^Lexer, lhs: u32) {
	xml_section(h, lhs, 4, 1, TOKEN_COMMENT)
}

// `<!...>` declaration (`pi` 0) or `<?...?>` processing instruction (`pi` 1)
// at `h.ptr`: emit it as `hl`, advancing past the close (or to `h.end`). A token
// still open at a real chunk end is checkpointed as a fixed-delimiter mode
// so the next chunk keeps its color; a bounded sub-range end is not a
// chunk end and leaves no mode behind.
html_decl :: proc(h: ^Lexer, lhs: u32, pi: bool, hl: u32) {
	p := h.ptr + 2
	for {
		p = lex_find_byte(h, p, '>')
		if p >= h.end {
			break
		}
		if !pi || byte_at(h, p - 1) == '?' {
			break
		}
		p += 1
	}
	h.ptr = p + 1 if p < h.end else h.end
	emit(h, hl, lhs, h.ptr)
	if p >= h.end && h.ptr == h.eof {
		stream_set_fixed32(h, pack32("?>") if pi else '>', u32(pi) + 1, hl)
	}
}

// `c` is the byte after `<`. Framework loops call it with the full `h.end`,
// so a cut inside never stops it and a stream resumes it the same way.
html_bang :: proc(h: ^Lexer, c: u32) {
	c := c
	lhs := h.ptr
	// `<?` ends at the first `?>` on its line, else at the first `>` there,
	// else at the line end: the opener's line alone decides, as in a stream
	if c == '?' {
		scan_to_line_end(h)
		e := h.ptr
		c = e
		p := lhs + 2
		for {
			p = lex_find_either(h, p, '>', '\n')
			if p >= e {
				break
			}
			p += 1
			if c == e {
				c = p
			}
			if byte_at(h, p - 2) == '?' {
				c = p
				break
			}
		}
		h.ptr = c
		emit(h, TOKEN_COMMENT, lhs, h.ptr)
		return
	}
	if lhs + 4 <= h.end && match_at(h, lhs, "<!--") {
		html_comment(h, lhs)
		return
	}
	if lhs + 9 <= h.end && match_at(h, lhs, "<![CDATA") && byte_at(h, lhs + 8) == '[' {
		xml_section(h, lhs, 9, 2, TOKEN_TEXT_LITERAL)
		return
	}
	html_decl(h, lhs, false, TOKEN_TAG_DOCTYPE)
}

// tag / attribute name: ends at whitespace, `=`, `>`, `/`, a quote, or `<`
// (so a stray tag start ends the run) - one byte-set test per byte
html_name_end :: proc(h: ^Lexer, q: u32) -> u32 {
	q := q
	for q < h.end {
		c := byte_at(h, q)
		if in_set(c, {'\t', '\n', '', '', '\r', ' ', '"', '\'', '/', '<', '=', '>'}) {
			break
		}
		q += 1
	}
	return q
}

// unquoted attribute value: ends at whitespace, `>`, `<`, or a quote - `/`
// and `=` are ordinary value bytes per spec, so `href=/foo/bar` stays whole
html_value_end :: proc(h: ^Lexer, q: u32) -> u32 {
	q := q
	for q < h.end {
		c := byte_at(h, q)
		if in_set(c, {'\t', '\n', '', '', '\r', ' ', '"', '\'', '<', '>'}) {
			break
		}
		q += 1
	}
	return q
}

// the rest of a quoted attribute value: scan from `h.ptr` to the closing
// `quote` and emit [`lhs`, after the quote) as one string. Returns `quote`
// when the value is still open at `h.end` (so a chunk end can checkpoint it),
// 0 once it closed. `lhs` is the opening quote, or the chunk start when a
// value left open by the previous chunk resumes.
html_quoted_body :: proc(h: ^Lexer, quote, lhs: u32) -> u32 {
	quote := quote
	p := lex_find_byte(h, h.ptr, quote)
	if p < h.end {
		h.ptr = p + 1
		quote = 0
	} else {
		h.ptr = h.end
	}
	emit(h, TOKEN_STRING, lhs, h.ptr)
	return quote
}

// Raw-text kinds: 1 script, 2 style, and a style whose `lang` attribute
// names a css preprocessor: 14 less, 15 scss, 16 sass (13 + the css.wat
// dialect), 42 stylus. A script is 17 when TypeScript, 18 when its `type`
// is a non-JavaScript `text/` type (plain text). The kind doubles as the stream
// region of a body cut by a chunk end. Bit 6 marks a tag whose `lang` or
// script `type` still waits for its value.
// A raw-text tag's attribute name [`lhs`,`rhs`): `lang`, or `type` on a
// script, sets the waiting mark; any other name clears it.
html_lang_name :: proc(h: ^Lexer, kind, lhs, rhs: u32) -> u32 {
	kind := kind
	if (kind & ~u32(1)) == 60 {
		return kind
	}
	kind &= 63
	if rhs - lhs == 4 {
		w := load32(h, lhs) | 0x20202020
		if w == pack32("lang") && kind != 18 || w == pack32("type") && (kind & ~u32(16)) == 1 {
			kind |= 64
		}
	}
	return kind
}

// The value [`lhs`,`rhs`) of an attribute: after a waiting mark, `less`,
// `scss`, `sass`, or `stylus` (any case) selects that dialect's style kind,
// and `ts`, `typescript`, or a `text/` type a script's kind.
// The mark clears either way; an unterminated value passes an empty range.
html_lang_value :: proc(h: ^Lexer, kind, lhs, rhs: u32) -> u32 {
	kind := kind
	if (kind & 64) == 0 {
		return kind
	}
	kind &= 63
	w := load32(h, lhs) | 0x20202020
	if (kind & ~u32(16)) == 1 {
		p := rhs - lhs
		if p == 2 && (w & 0xffff) == pack32("ts") ||
			p == 10 && (load64(h, lhs) | 0x2020202020202020) == pack64("typescri") &&
				(load16(h, lhs + 8) | 0x2020) == pack32("pt") {
			return 17
		}
		if p < 5 || w != pack32("text") || byte_at(h, lhs + 4) != '/' {
			return kind
		}
		p = lhs + 5
		if p + 2 <= rhs && (load16(h, p) | 0x2020) == pack32("x-") {
			p += 2
		}
		w = load32(h, p) | 0x20202020
		p = rhs - p
		if p >= 4 && w == pack32("type") {
			return 17
		}
		if p >= 4 && (w == pack32("java") || w == pack32("ecma") || w == pack32("babe")) ||
			p >= 3 && (w & 0xffffff) == pack32("jsx") {
			return kind
		}
		return 18
	}
	if rhs - lhs == 6 && w == pack32("styl") && (load16(h, lhs + 4) | 0x2020) == pack32("us") {
		return 42
	}
	if rhs - lhs != 4 {
		return kind
	}
	if w == pack32("less") {
		return 14
	}
	if w == pack32("scss") {
		return 15
	}
	if w == pack32("sass") {
		return 16
	}
	return kind
}

// Scan attributes through `>` or `/>`. Return status in the low byte:
// 1 for `>`, 2 for `/>`, 0 for input end or a stray `<` to reparse.
// Upper bits hold the raw-text kind, refined by a style tag's `lang`.
// `after_eq` marks a pending value. `quote` holds an unfinished value's quote.
//
// At a real chunk end, save stream region `region` with `h.stream_a` = `kind`,
// `h.stream_b` = `after_eq`, and `h.stream_c` = `quote`. The owner's resume hook
// restores these. Bounded Svelte/Astro ranges (12/13) use `h.html_open_tag`
// instead of stream state.
html_attrs :: proc(h: ^Lexer, after_eq, quote, kind, region: u32) -> u32 {
	after_eq := after_eq
	quote := quote
	kind := kind
	if quote != 0 {
		quote = html_quoted_body(h, quote, h.ptr)
	}
	for {
		if h.ptr >= h.end {
			if h.streaming && h.ptr == h.eof {
				stream_set_region(h, region)
				h.stream_a = kind
				h.stream_b = after_eq
				h.stream_c = quote
			} else if region >= 12 {
				h.html_open_tag = (1 | (after_eq << 1)) | ((quote << 8) | (kind << 16))
			}
			return 0
		}
		c := byte_at(h, h.ptr)
		lhs := h.ptr
		// whitespace gap
		if is_space(c) {
			scan_whitespace(h)
			emit_gap(h, lhs, h.ptr)
			continue
		}
		if c == '>' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
			return 1 | ((kind & 63) << 8)
		}
		// the value right after `=`: quoted, or an unquoted run (which may
		// contain `/` and `=`, so this comes before those branches)
		if after_eq != 0 {
			after_eq = 0
			if c == '"' || c == '\'' {
				h.ptr += 1
				quote = html_quoted_body(h, c, lhs)
				if (kind & 64) != 0 {
					kind = html_lang_value(h, kind, lhs + 1, h.ptr - 1 if quote == 0 else lhs + 1)
				}
				continue
			}
			// stray tag start: reparse in TEXT mode
			if c == '<' {
				return 0
			}
			h.ptr = html_value_end(h, h.ptr)
			emit(h, TOKEN_STRING, lhs, h.ptr)
			if (kind & 64) != 0 {
				kind = html_lang_value(h, kind, lhs, h.ptr)
			}
			continue
		}
		if c == '/' {
			// `/>` or a stray slash
			h.ptr += 1
			if h.ptr < h.end && byte_at(h, h.ptr) == '>' {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
				return 2 | ((kind & 63) << 8)
			}
			emit(h, TOKEN_NONE, lhs, h.ptr)
			continue
		}
		if c == '=' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER_HTML, lhs, h.ptr)
			after_eq = 1
			continue
		}
		if c == '"' || c == '\'' {
			h.ptr += 1
			quote = html_quoted_body(h, c, lhs)
			continue
		}
		// stray tag start: reparse in TEXT mode
		if c == '<' {
			return 0
		}
		// attribute name (values were consumed by the `after_eq` branch above);
		// every byte `html_name_end` refuses was taken by a branch above, so the
		// name is never empty
		h.ptr = html_name_end(h, h.ptr)
		emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
		if kind != 0 {
			kind = html_lang_name(h, kind, lhs, h.ptr)
		}
	}
	unreachable()
}

// a style body [`h.ptr`, `h.end`) as css, or as the preprocessor its `lang`
// named (raw-text kinds 14-16 and 42)
html_style_body :: proc(h: ^Lexer, kind: u32) {
	if kind == 42 {
		hl_stylus(h)
		return
	}
	if kind == 14 {
		hl_less(h)
		return
	}
	if kind == 15 {
		hl_scss(h)
		return
	}
	if kind == 16 {
		hl_sass(h)
		return
	}
	hl_css(h)
}

// raw-text body: emit [`h.ptr`, the matching close tag) with the embedded
// lexer, leaving `h.ptr` on the `<` of the close tag
html_raw_text :: proc(h: ^Lexer, kind: u32) {
	if kind >= 60 {
		html_rcdata(h, kind)
		return
	}
	from := h.ptr
	close := 1 if kind - 17 <= 1 else kind
	for {
		h.ptr = lex_find_byte(h, h.ptr, '<')
		if h.ptr >= h.end {
			break
		}
		if is_raw_text_close(h, h.ptr, close) {
			break
		}
		h.ptr += 1
	}
	// hand [from,to) to the embedded language over an `h.end` swap
	to := h.ptr
	save := h.end
	// a body that a host cut before the chunk end is complete (see
	// `stream_set_region`)
	continued := h.streaming && to == h.eof
	if continued {
		stream_set_region(h, kind)
	}
	h.end = to
	h.ptr = from
	if kind == 1 {
		if continued {
			hl_js_stream(h, true)
		} else {
			hl_js(h)
			// the body ended: its leftovers would keep live line states apart
			ecma_reset(h)
		}
	} else if close == 1 {
		if kind == 17 {
			if continued {
				hl_ts_stream(h, true)
			} else {
				hl_ts(h)
				ecma_reset(h)
			}
		} else {
			emit(h, TOKEN_NONE, from, to)
		}
	} else {
		if continued {
			h.stream_depth = false
			h.stream_reset = true
		}
		html_style_body(h, kind)
		if continued {
			h.stream_depth = true
			h.stream_reset = false
		}
	}
	h.end = save
	h.ptr = to
	if continued {
		h.stream_region_started = 1
	}
}

// `<name ...>` start tag at `h.ptr` (a name byte follows the `<`). A raw-text
// body follows a completed script/style tag - `/>` counts too, real html
// ignores the slash on script/style, so does the browser. Leaves `h.ptr`
// after the tag, or on the `<` of the close tag for raw-text elements.
// `region` is the stream region an unfinished tag is checkpointed as.
html_tag :: proc(h: ^Lexer, region: u32) {
	lhs := h.ptr
	h.ptr += 1
	emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
	q := html_name_end(h, h.ptr)
	kind := raw_text_kind(h, h.ptr, q)
	if kind == 0 && region == 9 {
		kind = html_text_kind(h, h.ptr, q - h.ptr)
	}
	emit(h, TOKEN_TAG, h.ptr, q)
	h.ptr = q
	save := h.end
	if kind != 0 && region >= 12 {
		// Astro scripts are TypeScript
		if kind == 1 && region == 13 {
			kind = 17
		}
		h.end = brace_raw_tag_end(h, h.ptr, 0)
	}
	q = html_attrs(h, 0, 0, kind, region)
	h.end = save
	html_tag_end(h, q)
}

// Finish a start tag from its attribute loop's packed result (see
// `html_attrs`): a closed script/style tag is followed by its raw-text body.
html_tag_end :: proc(h: ^Lexer, r: u32) {
	if (r & 3) != 0 && r > 255 {
		html_raw_text(h, r >> 8)
	}
}

// The html main loop over [`h.ptr`, `h.end`). Frameworks that lex html between
// their own constructs call it with their own `region` (svelte 12, astro
// 13) so a start tag cut by a chunk end is resumed by their hook, which
// knows where the html range must stop; the html lexer itself uses 9.
html_lex :: proc(h: ^Lexer, region: u32) {
	for h.ptr < h.end {
		// text run: everything up to the next `<` or `&`
		text_from := h.ptr
		h.ptr = lex_find_either(h, h.ptr, '<', '&')
		emit(h, TOKEN_NONE, text_from, h.ptr)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		lhs := h.ptr
		// character reference
		if c == '&' {
			if !html_entity(h) {
				h.ptr += 1
				emit(h, TOKEN_NONE, lhs, h.ptr)
			}
			continue
		}
		// `<`: comment, declaration, close tag, open tag, or plain text
		c = byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		// `<!--` / `<![CDATA[` / `<!...>` / `<?...?>`
		if c == '!' || c == '?' {
			html_bang(h, c)
			continue
		}
		// `</name ... >`
		if c == '/' {
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
			q := html_name_end(h, h.ptr)
			emit(h, TOKEN_TAG, h.ptr, q)
			h.ptr = q
			html_attrs(h, 0, 0, 0, region)
			continue
		}
		// `<name`: an open tag only when a name really starts here
		if is_letter(c) || c == '_' || c >= 128 {
			html_tag(h, region)
			continue
		}
		// a lone `<`: plain text
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
}

hl_html :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_HTML)
	stream_root: bool
	h.live_entering = false
	lex_emit_leading_continuation(h)
	stream_root = checkpoint_begin(h)
	html_lex(h, 9)
	if stream_root {
		h.stream_depth = false
	}
}

// Finish a resumed start tag from its attribute status.
// Status 0 at chunk end keeps the tag checkpointed and consumes the chunk.
// Status 0 elsewhere abandons the tag at a stray `<` or range bound.
// A closed script/style tag starts its raw-text body, possibly in region 1/2.
// Resume hooks use stream depth 1 for embedded lexers. Reset it here.
html_tag_resume_end :: proc(h: ^Lexer, status, kind: u32) -> bool {
	if status == 0 && h.ptr == h.eof {
		h.stream_depth = false
		return true
	}
	h.stream_region_kind = 0
	h.stream_mode = 0
	if status != 0 && kind != 0 {
		html_raw_text(h, kind)
	}
	h.stream_depth = false
	return false
}

// Continue a start tag checkpointed by `html_attrs` as region `region` from
// the chunk start, within the current [`h.ptr`, `h.end`).
html_tag_resume :: proc(h: ^Lexer, region: u32) -> bool {
	h.stream_depth = true
	r := html_attrs(h, h.stream_b, h.stream_c, h.stream_a, region)
	return html_tag_resume_end(h, r & 3, r >> 8)
}

// Resume stream region 9: a start tag whose attributes continue past
// the previous chunk end. Returns 1 when the region consumed the whole
// chunk, 0 when the language lexer should continue from `h.ptr`.
html_stream_resume_tag :: proc(h: ^Lexer) -> bool {
	return html_tag_resume(h, 9)
}

// Svelte and Astro share this html lexing around `{...}` expressions.
// `astro` (0 or 1) selects the dialect: Svelte's html ranges checkpoint as
// stream region 12 and its expressions as region 7; Astro's as 13 and 8.
// lex [`from`,`to`) as html; a start tag cut by the chunk end is
// checkpointed as region 12 + `astro` so `brace_stream_resume_tag` continues it
brace_html_range :: proc(h: ^Lexer, from, to: u32, astro: bool) {
	if from >= to {
		return
	}
	save := h.end
	h.end = to
	h.ptr = from
	html_lex(h, u32(astro) + 12)
	h.end = save
	h.ptr = to
}

// 1 for `<script`, 2 for `<style`, 0 otherwise. `p` sits on a proven `<`.
// The name ends as in `html_name_end`, so the html lexer agrees on the tag.
brace_raw_kind :: proc(h: ^Lexer, p: u32) -> u32 {
	kind: u32
	q := p + 1
	// `raw_text_kind`'s folded compares at its two lengths; the wide load stays
	// inside the input slack
	w := load64(h, q) | 0x202020202020
	if q + 6 <= h.end && (w & 0xFFFFFFFFFFFF) == pack64("script") {
		kind = 1
	} else if q + 5 <= h.end && (w & 0xFFFFFFFFFF) == pack64("style") {
		kind = 2
	}
	if kind != 0 {
		q += (6 if kind == 1 else 5)
		if q < h.end {
			q = byte_at(h, q)
			if !in_set(q, {'\t', '\n', '', '', '\r', ' ', '"', '\'', '/', '<', '=', '>'}) {
				return 0
			}
		}
	}
	return kind
}

// Svelte and Astro: a script/style tag's attributes from `p` (`quote`: the
// value quote open at `p`) end at a `{` before the tag's `>`, else at `h.end`.
brace_raw_tag_end :: proc(h: ^Lexer, p, quote: u32) -> u32 {
	p := p
	quote := quote
	for p < h.end {
		c := byte_at(h, p)
		if c == '{' {
			break
		}
		if quote != 0 {
			if c == quote {
				quote = 0
			}
		} else {
			if c == '>' {
				break
			}
			if c == '"' || c == '\'' {
				quote = c
			}
		}
		p += 1
	}
	return p if byte_in_range(h, p) == '{' else h.end
}

// The next position at or after `p` where the html range must stop: a `{`
// expression, a `<!` or `<?` construct, or a `<script`/`<style` element (whose
// body must stay opaque to `{`); `h.end` when there is none. The main loop
// and the tag resume share it so both cut html identically.
brace_next_cut :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for {
		p = lex_find_either(h, p, '{', '<')
		if p >= h.end {
			break
		}
		if byte_at(h, p) == '{' {
			break
		}
		c := byte_in_range(h, p + 1)
		if c == '!' || c == '?' {
			break
		}
		if brace_raw_kind(h, p) != 0 {
			break
		}
		p += 1
	}
	return p if p < h.end else h.end
}

// Highlight `{...}` at `from` with `hl_tsx_expression`.
// Svelte emits `{` and directive markers (`#if`, `:else`, `/each`, `@html`)
// as keywords. It lexes the body as TSX with regexes allowed and marks
// braces as punctuation.special. Astro uses TSX for the braces too.
// Return 1 after the closing `}`, or 0 at `h.end`. An unfinished body at
// chunk end uses region 7 + `astro` and preserves `tag`.
brace_expression :: proc(h: ^Lexer, from, tag: u32, astro: bool) -> bool {
	p := from
	if !astro {
		emit(h, TOKEN_PUNCTUATION_SPECIAL, from, from + 1)
		p = from + 1
		if p < h.end {
			c := byte_at(h, p)
			if in_set(c, {'#', '/', ':', '@'}) {
				marker_end := p + 1
				for marker_end < h.end {
					if !is_letter(byte_at(h, marker_end)) {
						break
					}
					marker_end += 1
				}
				emit(h, TOKEN_KEYWORD_CONTROL, p, marker_end)
				p = marker_end
			}
		}
	}
	h.ptr = p
	if hl_tsx_expression(h, 1, u32(astro), u32(astro) + 7, tag) {
		emit(h, TOKEN_PUNCTUATION_BRACKET if astro else TOKEN_PUNCTUATION_SPECIAL, h.ptr, h.ptr + 1)
		h.ptr += 1
		return true
	}
	return false
}

// Resume a start tag at `h.ptr` after a `{` split.
// `tag` holds the packed attribute state from `h.html_open_tag`.
// An expression completes its value. An open quote continues after it.
// Scan attributes to the next split, tag end, stray `<`, or input end.
// Each `{` starts another expression, except inside Astro quoted values
// such as `href="/x/{id}"`, where it stays literal.
brace_tag_rest :: proc(h: ^Lexer, tag: u32, astro: bool) {
	tag := tag
	for {
		quote := (tag >> 8) & 255
		save := h.end
		// an Astro quoted `{` is value text, so the next cut lies beyond it
		r := h.ptr + u32(astro && quote != 0)
		h.end = brace_raw_tag_end(h, r, quote) if (tag >> 16) != 0 else brace_next_cut(h, r)
		h.html_open_tag = 0
		r = html_attrs(h, 0, quote, tag >> 16, u32(astro) + 12)
		h.end = save
		html_tag_end(h, r)
		tag = h.html_open_tag
		h.html_open_tag = 0
		if tag == 0 {
			break
		}
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) != '{' {
			break
		}
		if !astro || (tag & 0xff00) == 0 {
			if !brace_expression(h, h.ptr, tag, astro) {
				break
			}
		}
	}
}

// The `{` at `h.ptr`: an expression - or, in Astro, value text inside a
// quoted attribute value - and when it sits inside a start tag (`tag`
// nonzero) the rest of that tag.
brace_brace :: proc(h: ^Lexer, tag: u32, astro: bool) {
	if astro && (tag & 0xff00) != 0 {
		brace_tag_rest(h, tag, astro)
		return
	}
	if brace_expression(h, h.ptr, tag, astro) {
		if tag != 0 {
			brace_tag_rest(h, tag, astro)
		}
	}
}

// Lex from `h.ptr` to `h.end`: html ranges between cuts, each `{` an expression
// (continuing the start tag it interrupted), and script/style elements,
// comments, and declarations scanned once, opaque to `{` even when their
// text contains braces.
brace_markup :: proc(h: ^Lexer, astro: bool) {
	from := h.ptr
	for {
		p := brace_next_cut(h, from)
		h.html_open_tag = 0
		brace_html_range(h, from, p, astro)
		tag := h.html_open_tag
		h.html_open_tag = 0
		if p >= h.end {
			break
		}
		if byte_at(h, p) == '{' {
			h.ptr = p
			brace_brace(h, tag, astro)
			from = h.ptr
			continue
		}
		h.ptr = p
		if brace_raw_kind(h, p) != 0 {
			html_tag(h, u32(astro) + 12)
			tag = h.html_open_tag
			h.html_open_tag = 0
			if tag != 0 && byte_in_range(h, h.ptr) == '{' {
				brace_brace(h, tag, astro)
			}
		} else {
			html_bang(h, byte_at(h, p + 1))
		}
		from = h.ptr
	}
	h.ptr = h.end
}

// Resume stream region 12 + `astro`: a start tag whose attributes continue
// past the previous chunk end. Returns 1 when the region consumed the
// whole chunk, 0 when the language lexer should continue from `h.ptr`. An
// ordinary tag stops where the html range would have been cut; a
// script/style tag (`h.stream_a` set) only at a `{` before its `>`. A `{`
// cut inside the tag continues it as in the main loop.
brace_stream_resume_tag :: proc(h: ^Lexer, astro: bool) -> bool {
	save := h.end
	h.end = brace_raw_tag_end(h, h.ptr, h.stream_c) if h.stream_a != 0 else brace_next_cut(h, h.ptr)
	h.html_open_tag = 0
	r := html_tag_resume(h, u32(astro) + 12)
	h.end = save
	tag := h.html_open_tag
	h.html_open_tag = 0
	if tag != 0 && h.ptr < h.end && byte_at(h, h.ptr) == '{' {
		brace_brace(h, tag, astro)
		r = h.ptr >= h.end
	}
	return r
}
