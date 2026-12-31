// Ported from pierre/packages/highlights/src/langs/css.wat (Apache-2.0)
#+private
package highlights

Css_State :: struct {
	// The preprocessor dialect the shared lexer runs as: 0 css, 1 less, 2
	// scss, 3 the indented sass syntax, 4 stylus, which is also indented. Set
	// by the entry wrappers on every call, so it needs no checkpoint.
	css_dialect: u32,
	// 1 only in `hl_stylus_impl`, the build's copy of `hl_css_impl` for stylus.
	// WARNING: guard stylus-only code in `hl_css_impl` with this, not
	// `h.css_dialect`. Binaryen then drops it from the css copy; left in, it
	// slowed css and less 2-3%.
	css_stylus: bool,
}

css_pseudo := Keyword_Table{groups = {
	{0,
		"hover focus focus-visible focus-within active visited link first-child last-child " +
		"only-child nth-child nth-of-type nth-last-child first-of-type last-of-type not is where " +
		"has checked disabled enabled empty root target before after placeholder selection host " +
		"read-only required invalid indeterminate"},
}}

@(init, private = "file")
css_pseudo_init :: proc "contextless" () {
	keyword_table_init(&css_pseudo)
}

// Stylus words. +256 marks property names without a `-`, which may drop
// their colon (`margin 0 auto`); dashed names need no entry.
stylus_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if else unless for return"},
	{TOKEN_KEYWORD_OPERATOR, "in and or not is isnt"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_PROPERTY + 256,
		"color display margin padding width height border background position top left right " +
		"bottom float clear overflow opacity cursor content transition transform animation outline " +
		"visibility flex grid gap order filter font fill stroke zoom resize inset clip columns"},
}}

@(init, private = "file")
stylus_words_init :: proc "contextless" () {
	keyword_table_init(&stylus_words)
}

// identifier-start: a-z A-Z `_` and any byte >= 128 - leading `-` is resolved by
// the callers, which must split `-2px` from `-webkit-x` and `--custom`
css_ident_start :: proc(c: u32) -> bool {
	return is_letter(c) || c == '_' || c >= 128
}

// advance `h.ptr` over identifier-continuation bytes, bounded by `h.end`. A
// backslash escape continues the name, as in compiled utility classes
// (`.md\:flex`, `.w-1\/2`, `.\32xl`): up to six hex digits and one
// optional blank, or any single character. A backslash before a line
// break or `h.end` is not an escape and ends the name.
css_scan_ident :: proc(h: ^Lexer) {
	for {
		scan_ident_run(h, '-')
		if h.ptr + 1 >= h.end {
			break
		}
		if byte_at(h, h.ptr) != '\\' {
			break
		}
		if byte_at(h, h.ptr + 1) - 10 <= 3 {
			break
		}
		e := scan_hex_run(h, h.ptr + 1, 6)
		if e == h.ptr + 1 {
			e = utf8_span_end(h, h.ptr + 2, h.end)
		} else if e < h.end && is_blank(byte_at(h, e)) {
			e += 1
		}
		h.ptr = e
	}
}

// loose numeric tail + unit; the first byte, and any sign, is already
// consumed. Digits, dots, exponents, then `%` or one trailing identifier run so
// `1.5rem` / `80%` / `10px` / `1e-2s` are each a single number token.
css_scan_number :: proc(h: ^Lexer) {
	c, prev: u32
	for h.ptr < h.end {
		c = byte_at(h, h.ptr)
		consume: {
			if is_digit(c) {
				break consume
			}
			if c == '.' {
				break consume
			}
			if (c | ' ') == 'e' {
				break consume
			}
			if (c == '+' || c == '-') && (prev | 32) == 'e' {
				break consume
			}
			break
		}
		prev = c
		h.ptr += 1
	}
	// unit: `%` or an identifier run - `2n+1` stays `2n`
	// then `+` then `1`, and `1-2` never glues into one token
	if h.ptr < h.end {
		c = byte_at(h, h.ptr)
		if c == '%' {
			h.ptr += 1
		} else if css_ident_start(c) {
			css_scan_ident(h)
		}
	}
}

// Scan a quoted string as `token`.string with separate escape spans.
// A raw CR/LF ends an invalid string without consuming the line break.
// An escaped line break continues the string. Scan 16 bytes per step.
// Skip the opening quote, or pass zero to resume a template part.
// Return 1 if the body remains open at the range end.
css_string :: proc(h: ^Lexer, q: u32, skip: bool) -> bool {
	open := true
	seg := h.ptr
	h.ptr += u32(skip)
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, q, true, true)
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == q {
			h.ptr += 1
			open = false
			break
		}
		if is_newline(c) {
			open = false
			break
		}
		// Scan up to six hex digits or one escaped character, bounded by `h.end`.
		// Keep escaped UTF-8 characters whole. Splitting a code point would
		// corrupt the decoded output. Escaped LF and CRLF continue the string.
		emit(h, TOKEN_STRING, seg, h.ptr)
		e := scan_hex_run(h, h.ptr + 1, 6)
		if e == h.ptr + 1 {
			e = lex_escape_end(h, h.ptr)
		} else {
			e = utf8_span_end(h, e, h.end)
		}
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = h.ptr
		// an escaped line break that ends a streamed chunk keeps the string
		// open; `hl_css_impl` resumes it with css escapes in the next chunk
		if h.streaming && h.ptr == h.end && is_newline(byte_at(h, h.ptr - 1)) {
			h.stream_mode = 17
			h.stream_a = q
		}
	}
	// a host can end a chunk inside a string, at a template expression in a
	// style body; the next chunk resumes it too
	if open && h.streaming && h.ptr == h.eof {
		h.stream_mode = 17
		h.stream_a = q
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return open
}

// whether [`lhs`,`rhs`) is a media/supports query operator:
// `and` / `or` / `not` / `only` - plus, in scss and sass, the control
// words `if` / `in` / `to` / `from` / `through`. wide loads may read past
// `rhs`, always inside the input buffer or its slack; masks drop the
// extra bytes
css_is_query_op :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	length := rhs - lhs
	w := load32(h, lhs)
	if length == 2 {
		w &= 0xffff
		return w == pack32("or") || h.css_dialect >= 2 && (w == pack32("if") || w == pack32("in") || w == pack32("to"))
	}
	if length == 3 {
		w &= 0xffffff
		return w == pack32("and") || w == pack32("not")
	}
	if length == 4 {
		return w == pack32("only") || h.css_dialect >= 2 && w == pack32("from")
	}
	if length == 7 && h.css_dialect >= 2 {
		return match_at(h, lhs, "through")
	}
	return false
}

// Classify a statement without emitting tokens. Return 1 at `{` for a
// selector, or 0 at `;` or `}` for a declaration. Skip comments and
// strings, ending strings at raw newlines as `css_string` does.
// At `h.end`, use `css_decide_at_end`. `depth` counts open `{` blocks.
css_decide :: proc(h: ^Lexer, depth: u32) -> bool {
	c, q: u32
	// first `:` seen: 1 before a blank or `h.end`, 2 otherwise
	colon: u32
	// `#{` / `@{` interpolations still open
	interp: u32
	// less: 0 unknown, -1 no mixin head, else where to find its `)`
	from: u32
	p := h.ptr
	// the current line end, also used by streamed calls
	// Live documents expose one line at a time. Whole-input decisions must
	// use that same lookahead so a later delimiter cannot change this line.
	stop := h.end
	// fast path: inside a block, `name: ` (a name, a colon, then a blank)
	// can only open a declaration, so skip the scan to the delimiter
	if depth != 0 {
		c = byte_at(h, p)
		if css_ident_start(c) || c == '-' {
			q = h.ptr
			scan_ident_run(h, '-')
			p = h.ptr
			h.ptr = q
			if p + 1 < stop && match_at(h, p, ": ") {
				return false
			}
			p = h.ptr
		}
	}
	scan: for p < stop {
		// Stop on a delimiter or line break without rescanning the line for
		// every declaration in a minified stylesheet.
		for {
			w := load128(h, p)
			mask := bitmask(vec_or(vec_or(vec_eq(w, splat('\n')), vec_eq(w, splat('\r'))),
				vec_or(vec_or(vec_or(vec_eq(w, splat('{')), vec_eq(w, splat('}'))), vec_or(vec_eq(w, splat(';')), vec_eq(w, splat('/')))), vec_or(vec_or(vec_eq(w, splat('"')), vec_eq(w, splat('\''))), vec_eq(w, splat(':'))))))
			rem := stop - p
			if rem < 16 {
				mask &= ((u32(1) << (rem & 31)) - 1)
			}
			if mask != 0 {
				p += trailing_zeros(mask)
				break
			}
			if rem <= 16 {
				break scan
			}
			p += 16
		}
		c = byte_at(h, p)
		if in_set(c, {'\n', '\r'}) {
			stop = p
			break
		}
		if c == '{' {
			// the brace of a `#{}` or `@{}` interpolation is not structural:
			// skip to its closer and keep looking
			if p > h.ptr && (byte_at(h, p - 1) == '#' && h.css_dialect >= 2 ||
				byte_at(h, p - 1) == '@' && h.css_dialect == 1) {
				// count it instead of searching ahead for its closer: a search
				// past this line or past later `;` would rescan the rest of
				// the input at every statement start of an unclosed `#{`
				interp += 1
				p += 1
				continue
			}
			return true
		}
		if c == '}' && interp != 0 {
			interp -= 1
			p += 1
			continue
		}
		if c == '}' || c == ';' {
			// less `.m(@a; @b)`: `from` is where the `)` search resumes, so each byte is searched once
			if h.css_dialect == 1 && c == ';' {
				if from == 0 && (byte_at(h, h.ptr) == '.' || byte_at(h, h.ptr) == '#') {
					from = scan_find_special(h, h.ptr, p, '(', false, false)
					if from >= p {
						from = NONE
					}
				}
				if from != NONE && from != 0 {
					if scan_find_special(h, from, p, ')', false, false) >= p {
						from = p
						p += 1
						continue
					}
				}
			}
			return false
		}
		if c == ':' {
			// only the first colon shapes the chunk-end guess: `: ` opens a
			// declaration value, `:x` names a pseudo-class
			if colon == 0 {
				c = byte_at(h, p + 1) if p + 1 < stop else 32
				colon = 1 if is_space(c) else 2
			}
			p += 1
			continue
		}
		if c == '/' {
			if p + 1 < h.end && byte_at(h, p + 1) == '*' {
				// skip the comment body, hopping star to star instead of
				// testing every byte; an unterminated comment stops at `h.end`
				p += 2
				for {
					p = scan_find_special(h, p, stop, '*', false, true)
					if p >= stop {
						break
					}
					c = byte_at(h, p)
					if in_set(c, {'\n', '\r'}) {
						stop = p
						break scan
					}
					if p + 1 < stop && byte_at(h, p + 1) == '/' {
						p += 2
						break
					}
					p += 1
				}
			} else {
				// `//` opens a line comment in every preprocessor dialect
				if h.css_dialect != 0 && p + 1 < stop && byte_at(h, p + 1) == '/' {
					p = scan_find_special(h, p, stop, '\n', false, true)
				} else {
					p += 1
				}
			}
			continue
		}
		// skip a quoted string, hopping 16 bytes per step to the next quote,
		// backslash, or newline - the same three stop classes the scalar loop
		// tested, so a `\` still swallows one byte and a raw CR/LF still ends
		// the string unconsumed
		q = c
		p += 1
		for {
			p = scan_find_special(h, p, stop, q, true, true)
			if p >= stop {
				break
			}
			c = byte_at(h, p)
			if c == q {
				p += 1
				break
			}
			if is_newline(c) {
				break
			}
			// an escaped line break continues the string on the next line,
			// which a line-fed run cannot see yet: stop at it
			c = byte_in_range(h, p + 1)
			if in_set(c, {'\n', '\r'}) {
				stop = p + 1
				break scan
			}
			p += 2
		}
	}
	return css_decide_at_end(h, depth, colon, stop)
}

// Decide unfinished statements from this line's shape. Inside a block, `name:x`
// is a selector only when `x` is in `css_pseudo` or `::` follows, else a declaration.
// Without a colon, leave the selector open for a brace on a later line.
css_decide_at_end :: proc(h: ^Lexer, depth, colon, stop: u32) -> bool {
	c: u32
	if colon == 0 {
		return true
	}
	if colon == 1 {
		return false
	}
	if depth == 0 {
		return true
	}
	// A selector prefix before the colon rules out a property name.
	p := h.ptr
	for p < stop {
		c = byte_at(h, p)
		if !css_ident_start(c) && c != '-' && !is_digit(c) {
			break
		}
		p += 1
	}
	for p < stop {
		c = byte_at(h, p)
		if is_newline(c) {
			break
		}
		if !is_space(c) {
			break
		}
		p += 1
	}
	if byte_at(h, p) != ':' {
		return true
	}
	p += 1
	if byte_at(h, p) == ':' {
		return true
	}
	q := p
	for q < stop {
		c = byte_at(h, q)
		if !is_lower(c) && c != '-' {
			break
		}
		q += 1
	}
	return keyword_group(h, &css_pseudo, p, q) != 0
}

// Classify the Stylus statement shapes css has no syntax for: a control
// keyword, a mixin `name(`, an assignment `name = value`, or a property
// without its colon inside a block. Emits the first word of the first
// three, then returns the mode to go on in: 1 a condition, 2 a property,
// 3 a value. Returns -1 to leave the statement to `css_decide`.
stylus_start :: proc(h: ^Lexer, c, nested: u32) -> u32 {
	c := c
	if !css_ident_start(c) && c != '-' && c != '$' {
		return NONE
	}
	lhs := h.ptr
	h.ptr = lhs + 1
	css_scan_ident(h)
	p := h.ptr
	q := lex_skip_space_at(h, p)
	c = byte_in_range(h, q)
	// the byte after the one at `q`
	c2 := byte_in_range(h, q + 1)
	v := u32(c2 != '=') if c == '=' else u32(c2 == '=' && in_set(c, {'%', '*', '+', '-', '/', ':', '?'}))
	if v != 0 {
		emit(h, TOKEN_VARIABLE, lhs, p)
		emit_gap(h, p, q)
		h.ptr = q + (2 - u32(c == '='))
		emit(h, TOKEN_OPERATOR, q, h.ptr)
		return 3
	}
	if c == '(' && q == p {
		emit(h, TOKEN_FUNCTION, lhs, p)
		return 3
	}
	v = keyword_value(h, &stylus_words, lhs, p)
	if v == TOKEN_KEYWORD_CONTROL {
		emit(h, v, lhs, p)
		return 1
	}
	h.ptr = lhs
	v = u32(i32(v) >= 256 || scan_find_special(h, lhs, p, '-', false, false) < p)
	// `c2` can start a name
	name := css_ident_start(c2)
	// `a:hover` is a selector unless a property name precedes the colon
	if c == ':' && q == p && v == 0 && name {
		return 0
	}
	// a selector shape after the name makes it a selector: `my-card .title`
	return 2 if ((nested & u32(q > p)) & (u32(c > '\r' && !in_set(c, {'&', '*', '+', ',', '>', '[', '{', '~'}) && (c != '.' ||
		!name)) & v)) != 0 else NONE
}

// The entry points: css proper, and the four preprocessor dialects that
// share its lexer with a few extra forms - `//` comments, `var` and
// `@var` variables, `#{}`, `@{}`, and `{}` interpolation, placeholder
// selectors, mixin heads, and, for the indented syntaxes,
// line-terminated statements.
hl_css :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CSS)
	h.css_dialect = 0
	hl_css_impl(h, 0)
}

hl_less :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_LESS)
	h.css_dialect = 1
	hl_css_impl(h, 0)
}

hl_scss :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SCSS)
	h.css_dialect = 2
	hl_css_impl(h, 0)
}

hl_sass :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SASS)
	h.css_dialect = 3
	hl_css_impl(h, 0)
}

hl_stylus :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_STYLUS)
	h.css_dialect = 4
	hl_stylus_impl(h, false)
}

// Saved when a chunk ends and loaded when the next one starts.
Css_Impl_Carry :: struct #packed {
	span, mode, attr, depth, interp, interp_mode, fn_prelude: u32,
	decide, namespace: bool,
}

// Saved when the main loop stops inside a long line.
Css_Impl_Locals :: struct #packed {
	state, span, mode, attr, depth, interp, interp_mode, fn_prelude: u32,
	decide, namespace, stream_root: bool,
}

// A nonzero state highlights a JS template part. Bits 0..1 hold the mode,
// bit 2 the statement decision, bits 3..4 the attribute state, bit 5 the
// namespace flag, bits 6..7 an open comment or quote, bit 8 marks CSS,
// and the remaining bits hold block depth. Zero uses normal CSS streaming.
hl_css_impl :: proc(h: ^Lexer, state: u32) -> u32 {
	state := state
	span: u32
	// 0 selector, 1 at-prelude, 2 property, 3 value
	mode: u32
	// 1 at a statement start: classify before dispatching
	decide: bool
	// selector-mode attr selector: 1 before `=`, 2 after
	attr: u32
	// @namespace prelude still expects its optional name
	namespace: bool
	// `{` blocks still open, for the chunk-end decider
	depth: u32
	// braces open inside a `#{}` or `@{}` interpolation
	interp: u32
	// the mode to restore when it closes
	interp_mode: u32
	// the prelude names a mixin or function next; in selector mode, the open `(` count
	fn_prelude: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Css_Impl_Locals)^
		state = saved.state
		span = saved.span
		mode = saved.mode
		decide = saved.decide
		attr = saved.attr
		namespace = saved.namespace
		depth = saved.depth
		interp = saved.interp
		interp_mode = saved.interp_mode
		fn_prelude = saved.fn_prelude
		stream_root = saved.stream_root
	} else {
		decide = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.css_impl
			span = saved.span
			mode = saved.mode
			decide = saved.decide
			attr = saved.attr
			namespace = saved.namespace
			depth = saved.depth
			interp = saved.interp
			interp_mode = saved.interp_mode
			fn_prelude = saved.fn_prelude
		}
		if state != 0 {
			mode = state & 3
			decide = ((state >> 2) & 1) != 0
			attr = (state >> 3) & 3
			namespace = ((state >> 5) & 1) != 0
			span = (state >> 6) & 3
			depth = state >> 9
		}
		// a string `css_string` left open at the previous chunk end; a template
		// part resumes its own through `span`
		if h.stream_mode == 17 {
			h.stream_mode = 0
			if span == 0 {
				css_string(h, h.stream_a, false)
			}
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Css_Impl_Locals)^ = {state = state, span = span, mode = mode, decide = decide, attr = attr,
				namespace = namespace, depth = depth, interp = interp, interp_mode = interp_mode, fn_prelude = fn_prelude,
				stream_root = stream_root}
			h.live_suspended = true
			return 0
		}
		lhs: u32
		if span != 0 {
			lhs = h.ptr
			if span == 1 {
				lex_block_comment(h, 0, TOKEN_COMMENT)
				if h.ptr - lhs < 2 || !match_at(h, h.ptr - 2, "*/") {
					break
				}
			} else if css_string(h, 34 if span == 2 else 39, false) {
				break
			}
			span = 0
		}
		gap := h.ptr
		scan_whitespace(h)
		// the indented syntaxes end a statement at its line break
		if h.css_dialect == 3 || h.css_stylus {
			if scan_find_special(h, gap, h.ptr, '\n', false, true) < h.ptr {
				decide = true
			}
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, h.ptr)
		c2 := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		// block comments, in any mode - also while a decision is pending
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			if state != 0 && (h.ptr - lhs < 4 || !match_at(h, h.ptr - 2, "*/")) {
				span = 1
				break
			}
			continue
		}
		// line comments in every preprocessor dialect
		if h.css_dialect != 0 && c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		mid: u32
		p: u32
		// statement start: at-rule, or the selector/declaration look-ahead
		if decide {
			decide = false
			attr = 0
			namespace = false
			fn_prelude = 0
			// the indented syntax: 1 when the statement is indented
			// the indented syntax nests by indentation: a statement that
			// does not start its line sits inside a block
			sass_depth := (h.css_dialect == 3 || h.css_stylus) && h.ptr > h.src_base && is_blank(byte_at(h, h.ptr - 1))
			// sass `=name` defines a mixin and `+name` includes one
			if h.css_dialect == 3 && (c == '=' || c == '+') && css_ident_start(c2) {
				h.ptr += 1
				emit(h, TOKEN_KEYWORD, lhs, h.ptr)
				mode = 1
				fn_prelude = 1
				continue
			}
			if c == '@' && c2 != '{' {
				mode = 1
				h.ptr += 1
				css_scan_ident(h)
				// less `@name: value` declares a variable, and `@name()`
				// calls a detached ruleset (whose parentheses are always
				// empty, which no real at-rule is)
				if h.css_dialect == 1 {
					p = lex_skip_space_at(h, h.ptr)
					if p < h.end && byte_at(h, p) == ':' || h.ptr + 1 < h.end && match_at(h, h.ptr, "()") {
						emit(h, TOKEN_VARIABLE, lhs, h.ptr)
						mode = 2
						continue
					}
				}
				namespace = h.ptr - lhs == 10 && (load64(h, lhs + 1) | 0x2020202020202020) == pack64("namespac") &&
					(byte_at(h, lhs + 9) | ' ') == 'e'
				// scss `@include`, `@mixin`, and `@function` name a mixin or
				// function next; `@extend` names a selector
				if h.css_dialect >= 2 {
					mid = h.ptr - lhs
					fn_prelude = u32(mid == 8 && match_at(h, lhs, "@include") ||
						mid == 6 && match_at(h, lhs, "@mixin") || mid == 9 && match_at(h, lhs + 1, "function"))
					if mid == 7 && match_at(h, lhs, "@extend") {
						mode = 0
					}
					if mid == 8 && match_at(h, lhs, "@at-root") {
						mode = u32(h.ptr + 1 < h.end && match_at(h, h.ptr, " ("))
					}
				}
				emit(h, TOKEN_KEYWORD, lhs, h.ptr)
				continue
			} else {
				css_statement: {
					// stylus statement shapes css has no syntax for
					if h.css_stylus {
						p = stylus_start(h, c, depth | u32(sass_depth))
						if i32(p) >= 0 {
							mode = p
							if h.ptr > lhs {
								continue
							}
							break css_statement
						}
					}
					mode = 0 if c == '&' || css_decide(h, depth | u32(sass_depth)) else 2
				}
			}
		}
		// `#{...}` in scss and sass, `@{...}` in less: an expression
		// interpolated into any context; its braces are tracked so the
		// closing one restores the surrounding mode
		if interp != 0 {
			if c == '{' {
				interp += 1
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				continue
			}
			if c == '}' {
				interp -= 1
				h.ptr += 1
				if interp != 0 {
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				} else {
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
					mode = interp_mode
				}
				continue
			}
		}
		if c2 == '{' && (c == '#' && h.css_dialect >= 2 || c == '@' && h.css_dialect == 1) {
			h.ptr += 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			if interp == 0 {
				interp_mode = mode
			}
			interp += 1
			mode = 3
			continue
		}
		// `var` in scss and sass, `@var` and `@@var` in less, in any mode
		if c == '$' && h.css_dialect >= 2 && css_ident_start(c2) ||
			c == '@' && h.css_dialect == 1 && (css_ident_start(c2) || c2 == '@') {
			h.ptr += (2 if c2 == '@' else 1)
			css_scan_ident(h)
			emit(h, TOKEN_VARIABLE, lhs, h.ptr)
			continue
		}
		// `%placeholder` selectors in scss and sass
		if c == '%' && css_ident_start(c2) && h.css_dialect >= 2 && mode <= 1 {
			h.ptr += 1
			css_scan_ident(h)
			emit(h, TOKEN_SELECTOR_CLASS, lhs, h.ptr)
			continue
		}
		// structural bytes end statements in any mode
		if c == '{' {
			// stylus interpolates a `{...}` glued to a `-`: `.col-{i}`,
			// `-webkit-{prop}`. `.a{` and `print{` open blocks.
			if h.css_stylus {
				if lhs > h.src_base && byte_at(h, lhs - 1) == '-' {
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
					// an open interpolation took this `{` above
					interp_mode = mode
					interp = 1
					mode = 3
					continue
				}
			}
			decide = true
			depth += 1
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == '}' {
			decide = true
			if depth != 0 {
				depth -= 1
			}
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if c == ';' {
			decide = fn_prelude == 0 if mode == 0 else true
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		// quoted strings, in any mode
		if c == '"' || c == '\'' {
			p = u32(css_string(h, c, true))
			if attr == 2 {
				mid = lex_skip_space_at(h, h.ptr)
				if mid + 1 < h.end && ((load16(h, mid) | 0x20) == pack32("i]") ||
					(load16(h, mid) | 0x20) == pack32("s]")) {
					emit_gap(h, h.ptr, mid)
					h.ptr = mid + 1
					emit(h, TOKEN_KEYWORD, mid, h.ptr)
				}
			}
			if (u32(state != 0) & p) != 0 {
				span = 2 if c == '"' else 3
				break
			}
			continue
		}
		misc: {
			// ---- selector mode ----
			if mode == 0 {
				// `&-suffix` and `&__elem` extend the parent selector
				if h.css_dialect != 0 && c == '&' && (css_ident_start(c2) || c2 == '-') {
					h.ptr += 1
					css_scan_ident(h)
					emit(h, TOKEN_SELECTOR_CLASS, lhs, h.ptr)
					continue
				}
				// element name / attr-selector name / unquoted attr value;
				// less guards read `when`
				if css_ident_start(c) {
					css_scan_ident(h)
					if h.css_dialect == 1 && h.ptr - lhs == 4 && match_at(h, lhs, "when") {
						emit(h, TOKEN_KEYWORD_OPERATOR, lhs, h.ptr)
						mode = 3
						continue
					}
					emit(h, (TOKEN_NAMESPACE if h.ptr < h.end &&
						byte_at(h, h.ptr) == '|' else TOKEN_TAG) if attr == 0 else (TOKEN_ATTRIBUTE if attr == 1 else TOKEN_STRING),
							lhs, h.ptr)
					continue
				}
				// `.class` - the dot rides along in the span
				if c == '.' {
					h.ptr += 1
					css_scan_ident(h)
					emit(h, TOKEN_SELECTOR_CLASS if h.ptr - lhs > 1 else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					continue
				}
				// `#id`
				if c == '#' {
					h.ptr += 1
					css_scan_ident(h)
					emit(h, TOKEN_SELECTOR_ID if h.ptr - lhs > 1 else TOKEN_NONE, lhs, h.ptr)
					continue
				}
				// `:pseudo` / `::pseudo` - colons ride along; a bare colon is a
				// plain delimiter
				if c == ':' {
					h.ptr += 1
					if h.ptr < h.end && byte_at(h, h.ptr) == ':' {
						h.ptr += 1
					}
					mid = h.ptr
					css_scan_ident(h)
					emit(h, TOKEN_SELECTOR_PSEUDO if h.ptr > mid else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					continue
				}
				// numbers: keyframes steps `50%`, nth arguments `2n+1`
				if is_digit(c) {
					h.ptr += 1
					css_scan_number(h)
					emit(h, TOKEN_NUMBER, lhs, h.ptr)
					continue
				}
				// brackets; `[` / `]` also drive the attr-selector state
				if c == '[' {
					attr = 1
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					continue
				}
				if c == ']' {
					attr = 0
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					continue
				}
				if c == '(' || c == ')' {
					// a less `.m(@a; @b)` parameter `;` must end no statement
					fn_prelude = fn_prelude + 1 if c == '(' else fn_prelude - u32(fn_prelude != 0)
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					continue
				}
				// `=` flips the attr selector to its value side
				if c == '=' {
					if attr != 0 {
						attr = 2
					}
					h.ptr += 1
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					continue
				}
				if c == ',' {
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					continue
				}
				// combinators and attr-match operators
				if in_set(c, {'$', '&', '*', '+', '-', '>', '^', '|', '~'}) {
					h.ptr += 1
					emit(h, TOKEN_OPERATOR, lhs, h.ptr)
					continue
				}
				break misc
			}
			// ---- declaration property side ----
			if mode == 2 {
				// less mixin calls: `.mixin();`, `#ns > .mixin;`
				if h.css_dialect == 1 && (c == '.' || c == '#') && css_ident_start(c2) {
					h.ptr += 1
					css_scan_ident(h)
					emit(h, TOKEN_SELECTOR_CLASS if c == '.' else TOKEN_SELECTOR_ID, lhs, h.ptr)
					continue
				}
				if css_ident_start(c) || c == '-' {
					css_scan_ident(h)
					emit(h, TOKEN_VARIABLE if c == '-' && c2 == '-' else TOKEN_PROPERTY, lhs, h.ptr)
					// a stylus property may skip its colon
					if h.css_stylus {
						mode = 3
					}
					continue
				}
				if c == ':' {
					mode = 3
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					continue
				}
			}
			// anything else on the property side falls through to the shared
			// value dispatch below, which covers brackets, numbers, and stray
			// operators without a second copy
			// ---- value / at-rule prelude (and property-side leftovers) ----
			// identifiers, including `-webkit-x` and `--custom`
			if css_ident_start(c) || c == '-' && (css_ident_start(c2) || c2 == '-') {
				css_scan_ident(h)
				// `--custom` inside var() and anywhere in a value
				if c == '-' && c2 == '-' {
					emit(h, TOKEN_VARIABLE, lhs, h.ptr)
					continue
				}
				// stylus `if`, `unless`, `and`, `is`, `true` in expressions
				if h.css_stylus {
					p = keyword_value(h, &stylus_words, lhs, h.ptr)
					if p < 256 {
						emit(h, p, lhs, h.ptr)
						continue
					}
				}
				// in an at-rule prelude the query operators and/or/not/only can
				// be glued to a `(` in minified css - they are operators, so
				// this must run before the identifier-glued-to-`(` function rule
				if mode == 1 && css_is_query_op(h, lhs, h.ptr) {
					emit(h, TOKEN_KEYWORD_OPERATOR, lhs, h.ptr)
					continue
				}
				// the mixin or function a scss `@include`, `@mixin`, or
				// `@function` - or a sass `=` or `+` line - names, with or
				// without an argument list
				if (u32(mode == 1) & fn_prelude) != 0 {
					fn_prelude = 0
					emit(h, TOKEN_FUNCTION, lhs, h.ptr)
					continue
				}
				// an identifier glued to `(` is a function name; url? gets special
				// treatment: its unquoted body is one constant.builtin token,
				// the kind Zed gives css plain values
				if h.ptr < h.end && byte_at(h, h.ptr) == '(' {
					if h.ptr - lhs == 3 && (load32(h, lhs) | 0x20202020) == pack32("url(") {
						emit(h, TOKEN_FUNCTION, lhs, h.ptr)
						lhs = h.ptr
						h.ptr += 1
						emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
						// peek past blanks on this line: quoted bodies go back
						// to the main loop; anything else up to the `)` is the
						// raw url
						p = h.ptr
						for p < h.end {
							c2 = byte_at(h, p)
							if !is_blank(c2) {
								break
							}
							p += 1
						}
						if p < h.end && !in_set(c2, {'\n', '\r', '"', '\'', ')'}) {
							emit_gap(h, h.ptr, p)
							h.ptr = p
							lhs = p
							// the unquoted body runs to whitespace, a quote, or `)`.
							// WARNING: keep this scan inline. As a helper, both
							// lexer copies call it, Binaryen stops inlining it,
							// and css gets ~1% slower.
							for h.ptr < h.end {
								url_w := load128(h, h.ptr)
								url_mask := bitmask(vec_or(vec_or(vec_le(vec_sub(url_w, splat('\t')), splat(4)), vec_eq(url_w, splat(' '))),
									vec_or(vec_or(vec_eq(url_w, splat('"')), vec_eq(url_w, splat('\''))), vec_eq(url_w, splat(')')))))
								url_rem := h.end - h.ptr
								if url_rem < 16 {
									url_mask &= ((u32(1) << (url_rem & 31)) - 1)
								}
								if url_mask != 0 {
									h.ptr += trailing_zeros(url_mask)
									break
								}
								if url_rem <= 16 {
									h.ptr = h.end
									break
								}
								h.ptr += 16
							}
							emit(h, TOKEN_CONSTANT_BUILTIN, lhs, h.ptr)
						}
						continue
					}
					emit(h, TOKEN_FUNCTION, lhs, h.ptr)
					continue
				}
				if mode == 1 && namespace {
					namespace = false
					emit(h, TOKEN_NAMESPACE, lhs, h.ptr)
					continue
				}
				// at-rule prelude: a feature name directly before `:` is a
				// property, the query operators and/or/not/only are Zed's
				// keyword.operator, everything else is a value keyword
				if mode == 1 {
					// blanks on this line only, as a line-fed run sees
					p = h.ptr
					for p < h.end {
						c2 = byte_at(h, p)
						if !is_blank(c2) {
							break
						}
						p += 1
					}
					if p < h.end && c2 == ':' {
						emit(h, TOKEN_PROPERTY, lhs, h.ptr)
						continue
					}
					if css_is_query_op(h, lhs, h.ptr) {
						emit(h, TOKEN_KEYWORD_OPERATOR, lhs, h.ptr)
						continue
					}
				}
				emit(h, TOKEN_CONSTANT_BUILTIN, lhs, h.ptr)
				continue
			}
			// numbers with their unit: `1.5rem` `80%` `.5s` `-2px` `+1e2`
			if is_digit(c) {
				h.ptr += 1
				css_scan_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				continue
			}
			if c == '.' && is_digit(c2) {
				h.ptr += 1
				css_scan_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				continue
			}
			if (c == '+' || c == '-') && (is_digit(c2) ||
				c2 == '.' && h.ptr + 2 < h.end && is_digit(byte_at(h, h.ptr + 2))) {
				h.ptr += 1
				css_scan_number(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				continue
			}
			// `#hex` colors, 3/4/6/8 digits - the identifier scan eats hex digits
			if c == '#' {
				h.ptr += 1
				css_scan_ident(h)
				emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
				continue
			}
			// `!important` - the bang rides along; a bare `!` is an operator
			if c == '!' {
				h.ptr += 1
				mid = h.ptr
				css_scan_ident(h)
				emit(h, TOKEN_KEYWORD if h.ptr > mid else TOKEN_OPERATOR, lhs, h.ptr)
				continue
			}
			// delimiters and brackets
			if c == ',' || c == ':' {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				continue
			}
			if in_set(c, {'(', ')', '[', ']'}) {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				continue
			}
			// value operators: calc arithmetic, font shorthand `/`, media ranges
			if in_set(c, {'*', '+', '-', '/', '<', '=', '>', '^', '~'}) {
				h.ptr += 1
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				continue
			}
		}
		// anything unclassified: one plain byte
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.css_impl,
			Css_Impl_Carry{span = span, mode = mode, decide = decide, attr = attr, namespace = namespace, depth = depth, interp = interp, interp_mode = interp_mode, fn_prelude = fn_prelude})
		h.stream_depth = false
	}
	return 256 |
		(mode |
			((u32(decide) << 2) |
				((attr << 3) | ((u32(namespace) << 5) | ((span << 6) | (depth << 9)))))) if state != 0 else 0
}

hl_stylus_impl :: proc(h: ^Lexer, state: bool) -> u32 {
	saved_css_stylus := h.css_stylus
	h.css_stylus = true
	defer h.css_stylus = saved_css_stylus
	saved_css_dialect := h.css_dialect
	h.css_dialect = 4
	defer h.css_dialect = saved_css_dialect
	return hl_css_impl(h, u32(state))
}
