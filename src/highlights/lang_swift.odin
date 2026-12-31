// Ported from pierre/packages/highlights/src/langs/swift.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `swift_word_hl` below. `where` is
// absent on purpose: the table hash sees only the first two bytes, the last
// byte, and the length, which are identical for `while`, so the two words
// can never share a table and `where` is matched directly in `swift_word_hl`.
swift_words := Keyword_Table{groups = {
	// 1: control
	{TOKEN_KEYWORD_CONTROL, "do try case else defer break throw async await repeat return default continue fallthrough"},
	// 2: declaration, next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "func"},
	// 3: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "enum class actor struct protocol typealias extension associatedtype"},
	// 4: declaration
	{TOKEN_KEYWORD_DECLARATION, "let var deinit subscript"},
	// 5: import
	{TOKEN_KEYWORD_IMPORT, "import"},
	// 6: operator keywords
	{TOKEN_KEYWORD_OPERATOR, "in is as"},
	// 7: built-in types
	{TOKEN_TYPE_BUILTIN, "Int Bool Void Float Double String"},
	// 8: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 9: built-in constant
	{TOKEN_CONSTANT_BUILTIN, "nil"},
	// 10: special variables
	{TOKEN_VARIABLE_SPECIAL, "self super"},
	// 11: modifiers
	{TOKEN_KEYWORD,
		"final inout static public throws private unowned internal mutating override rethrows " +
		"fileprivate"},
	// 12: control that opens a condition
	{TOKEN_KEYWORD_CONTROL + 1024, "if for guard while catch switch"},
	// 13: soft modifiers, keywords only before a word
	{TOKEN_KEYWORD + 2048, "any some lazy weak open indirect required convenience nonisolated"},
}}

@(init, private = "file")
swift_words_init :: proc "contextless" () {
	keyword_table_init(&swift_words)
}

// Token in the low byte; bits 8-9 select the next-name capture:
// 1=function, 2=type. Bit 10 marks a word whose condition runs to the
// next `{`, where a name before `{` is no trailing-closure call, and bit
// 11 a soft modifier: `var open = true` names a variable.
swift_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	hl := keyword_value(h, &swift_words, lhs, rhs)
	if hl == NONE {
		// the one word the table cannot hold; the wide load stays inside the
		// input slack, as in the table's own compare
		if rhs - lhs == 5 && match_at(h, lhs, "where") {
			return TOKEN_KEYWORD
		}
	}
	return hl
}

// The opener of a hash-delimited or triple-quoted string at `h.ptr` - the
// hashes and the quote or quotes - emitted as string. Returns the hash
// count plus one, shifted left once, with the triple flag in bit zero:
// `hl_swift` keeps that in a checkpointed local while the body is open, so
// a body crossing a chunk boundary resumes from the local rather than
// from the 32-byte stream delimiter, which cannot hold long hash runs.
swift_hash_open :: proc(h: ^Lexer) -> u32 {
	hashes: u32
	lhs := h.ptr
	for byte_in_range(h, h.ptr) == '#' {
		hashes += 1
		h.ptr += 1
	}
	// the caller proved the byte here is a quote, and the two after it are
	// read through `byte_in_range`, so the cursor lands at most on `h.end`
	triple := byte_in_range(h, h.ptr + 1) == '"' && byte_in_range(h, h.ptr + 2) == '"'
	h.ptr += (3 if triple else 1)
	emit(h, TOKEN_STRING, lhs, h.ptr)
	return ((hashes + 1) << 1) | u32(triple)
}

// Advance `h.ptr` through a hash-delimited or triple-quoted body to just past
// its closing quote or quotes and `hashes` hashes, or to `h.end`. An escape
// uses the same hash count as the delimiter, so its quote cannot close
// the body. Returns 1 when the body closed, and 2 with `h.ptr` at the
// backslash of an interpolation (`\(` or `\#(`).
swift_hash_body :: proc(h: ^Lexer, hashes: u32, triple: bool) -> u32 {
	for {
		h.ptr = lex_find_either(h, h.ptr, '"', '\\')
		if h.ptr >= h.end {
			break
		}
		q: u32
		seen: u32
		if byte_at(h, h.ptr) == '\\' {
			h.ptr += 1
			q = h.ptr
			seen = 0
			for seen < hashes {
				if byte_in_range(h, q) != '#' {
					break
				}
				seen += 1
				q += 1
			}
			if seen == hashes {
				if byte_in_range(h, q) == '(' {
					h.ptr -= 1
					return 2
				}
				h.ptr = utf8_span_end(h, q + 1, h.end)
			}
			continue
		}
		if !triple || byte_in_range(h, h.ptr + 1) == '"' && byte_in_range(h, h.ptr + 2) == '"' {
			q = h.ptr + (3 if triple else 1)
			seen = 0
			for seen < hashes {
				if byte_in_range(h, q) != '#' {
					break
				}
				seen += 1
				q += 1
			}
			if seen == hashes {
				h.ptr = q
				return 1
			}
		}
		h.ptr += 1
	}
	return 0
}

swift_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// Whether a word starts after the blanks at `p` on the same line, as a soft
// modifier needs: `open class`, `some View`, `[weak self]`. The blank skip
// is local: another call site of a shared scan helper in `hl_swift` could
// stop the engine inlining the hot one.
swift_word_follows :: proc(h: ^Lexer, p: u32) -> bool {
	p := p
	c: u32
	for {
		c = byte_in_range(h, p)
		if !is_blank(c) {
			break
		}
		p += 1
	}
	return is_ident_start(c)
}

// Whether the name [lhs,rhs), with `p` its next non-blank byte, is called
// by something other than a plain `(`: a failable `init?(`/`init!(` head,
// or a trailing closure - `items.forEach {`, `withAnimation {`. A
// condition's `{` (`cond`) opens its body instead, a capitalized name before
// `{` is a type, and `get`/`set`/`didSet`/`willSet` open accessor blocks.
swift_call_ahead :: proc(h: ^Lexer, lhs, rhs, p: u32, member: bool, cond: u32) -> bool {
	c := byte_in_range(h, p)
	n := rhs - lhs
	if c == '?' || c == '!' {
		return !member && byte_in_range(h, p + 1) == '(' && n == 4 && match_at(h, lhs, "init")
	}
	if c != '{' || cond != 0 {
		return false
	}
	if member {
		return true
	}
	if is_upper(byte_at(h, lhs)) {
		return false
	}
	if n == 3 {
		c = load32(h, lhs) & 0xffffff
		return c != pack32("get") && c != pack32("set")
	}
	if n == 6 {
		return !match_at(h, lhs, "didSet")
	}
	if n == 7 {
		return !match_at(h, lhs, "willSet")
	}
	return true
}

// Saved when a chunk ends and loaded when the next one starts.
Swift_Carry :: struct #packed {
	expect, seg, interp, raw_open, cond, cond_paren, nest: u32,
	member, string_mode: bool,
}

// Saved when the main loop stops inside a long line.
Swift_Locals :: struct #packed {
	expect, seg, interp, raw_open, cond, cond_paren, nest, regex_stop: u32,
	member, string_mode, stream_root: bool,
}

// `string_mode` marks an open `"` body with `seg` the start of its bytes not
// yet emitted - zero across a chunk boundary, where the body resumes at
// the chunk start; `interp` counts parens inside a `\(` interpolation;
// `nest` stacks one byte per open interpolation (enclosing paren count,
// string to resume: 1 for `"`, else its `raw_open`); `raw_open` holds an open hash-delimited or triple-quoted body as packed by
// `swift_hash_open`, or minus the hash count of an open multi-line `#/` regex; `cond` marks open conditions by paren/bracket depth
// (`cond_paren`). A closure argument can have its own condition without
// clearing the enclosing one. All are
// checkpointed between stream chunks.
hl_swift :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SWIFT)
	p, hl, expect: u32
	member: bool
	seg, interp: u32
	string_mode: bool
	raw_open, cond, cond_paren, nest, regex_stop: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Swift_Locals)^
		expect = saved.expect
		member = saved.member
		seg = saved.seg
		interp = saved.interp
		string_mode = saved.string_mode
		raw_open = saved.raw_open
		cond = saved.cond
		cond_paren = saved.cond_paren
		nest = saved.nest
		regex_stop = saved.regex_stop
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.swift
			expect = saved.expect
			member = saved.member
			seg = saved.seg
			interp = saved.interp
			string_mode = saved.string_mode
			raw_open = saved.raw_open
			cond = saved.cond
			cond_paren = saved.cond_paren
			nest = saved.nest
		}
		// positions before `regex_stop` failed a regex scan on this line
		regex_stop = 0
	}
	next: for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Swift_Locals)^ = {expect = expect, member = member, seg = seg, interp = interp,
				string_mode = string_mode, raw_open = raw_open, cond = cond, cond_paren = cond_paren, nest = nest,
				regex_stop = regex_stop, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs: u32
		e: u32
		// a hash-delimited or triple-quoted body left open by its opener or
		// by the previous chunk
		if raw_open != 0 && h.ptr < h.end {
			lhs = h.ptr
			if i32(raw_open) < 0 {
				for {
					h.ptr = lex_find_byte(h, h.ptr, '/')
					if h.ptr >= h.end {
						break
					}
					h.ptr += 1
					p = h.ptr
					for {
						if p - h.ptr < 0 - raw_open && byte_in_range(h, p) == '#' {
							p += 1
						} else {
							break
						}
					}
					if p - h.ptr != 0 - raw_open {
						continue
					}
					h.ptr = p
					raw_open = 0
					break
				}
				emit(h, TOKEN_STRING_REGEX, lhs, h.ptr)
				continue
			}
			e = swift_hash_body(h, (raw_open >> 1) - 1, (raw_open & 1) != 0)
			if e == 1 {
				raw_open = 0
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			if e == 2 {
				lhs = h.ptr
				h.ptr = lhs + (raw_open >> 1) + 1
				// a full `nest` keeps the interpolation as string text
				if nest < 0x1000000 && interp < 16 && raw_open < 16 {
					emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
					nest = (nest << 8) | ((raw_open << 4) | interp)
					interp = 1
					raw_open = 0
					member = false
				} else {
					emit(h, TOKEN_STRING, lhs, h.ptr)
				}
			}
			continue
		}
		c: u32
		if string_mode {
			// a body continued past a chunk boundary by an escaped line
			// break has nothing pending yet: keep the mode until the next
			// chunk starts
			if seg == 0 {
				if h.ptr >= h.end {
					break
				}
				seg = h.ptr
			}
			string_mode = false
			opened_interp := false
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
				if is_newline(c) {
					break
				}
				if c == '\\' {
					if nest < 0x1000000 && interp < 16 && byte_in_range(h, h.ptr + 1) == '(' {
						emit(h, TOKEN_STRING, seg, h.ptr)
						// the `(` was read below `h.end`, so `\(` cannot pass it
						e = h.ptr + 2
						emit(h, TOKEN_PUNCTUATION_SPECIAL, h.ptr, e)
						h.ptr = e
						nest = (nest << 8) | (16 | interp)
						interp = 1
						opened_interp = true
						break
					}
					e = u32(string_escape_at(h, seg))
					seg = h.ptr
					// an escaped line break ending at `h.end` continues the
					// string in the next chunk
					if e != 0 {
						string_mode = true
						seg = 0
						break
					}
					continue
				}
				h.ptr += 1
			}
			if !opened_interp && seg != 0 {
				emit(h, TOKEN_STRING, seg, h.ptr)
				seg = 0
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c = byte_at(h, h.ptr)
		c2 := byte_in_range(h, h.ptr + 1)
		c3 := byte_in_range(h, h.ptr + 2)
		rhs: u32
		kind: u32
		// both regex forms reach `regex_scan` with the body start in `p` and the hash count in `hl`
		not_regex: {
			regex_scan: {
				if c == '/' {
					if c2 == '/' {
						lex_line_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '/' else TOKEN_COMMENT)
						continue
					}
					if c2 == '*' {
						lex_nested_block_comment(h, pack32("/*"), pack32("*/"),
							TOKEN_COMMENT_DOC if c3 == '*' else TOKEN_COMMENT)
						continue
					}
					if lhs >= regex_stop && !is_blank(c2) {
						p = lhs
						e = 0
						for p > h.src_base {
							p -= 1
							e = byte_at(h, p)
							if !is_blank(e) {
								break
							}
						}
						if is_ident_start(e) {
							rhs = p + 1
							for p > h.src_base {
								kind = byte_at(h, p - 1)
								if !is_ident_start(kind) && !is_digit(kind) {
									break
								}
								p -= 1
							}
							kind = keyword_value(h, &swift_words, p, rhs) & 255
							if kind == TOKEN_KEYWORD_CONTROL || kind == TOKEN_KEYWORD_OPERATOR {
								e = 0
							}
						}
						p = lhs + 1
						hl = 0
						if !is_ident_start(e) && !is_digit(e) && !in_set(e, {'"', ')', ']', '`', '}'}) {
							break regex_scan
						}
					}
				}
				// a longer `#` run is emitted whole, so it is scanned once
				if c == '#' {
					p = lhs + 1
					for {
						if byte_in_range(h, p) == '#' {
							p += 1
						} else {
							break
						}
					}
					e = byte_in_range(h, p)
					if e == '"' {
						raw_open = swift_hash_open(h)
						member = false
						continue
					}
					if e == '/' && lhs >= regex_stop {
						hl = p - lhs
						p += 1
						e = byte_in_range(h, p)
						if e == 0 || is_newline(e) {
							h.ptr = p
							emit(h, TOKEN_STRING_REGEX, lhs, p)
							raw_open = 0 - hl
							member = false
							continue
						}
						break regex_scan
					}
					if p > lhs + 1 {
						h.ptr = p
						emit(h, TOKEN_NONE, lhs, p)
						member = false
						continue
					}
				}
				break not_regex
			}
			// a failure marks the bytes up to its stop in `regex_stop`, so each is scanned once
			for {
				e = byte_in_range(h, p)
				if e == 0 || is_newline(e) {
					break
				}
				p += 1
				if e == '\\' {
					e = byte_in_range(h, p)
					if e == 0 || is_newline(e) {
						continue
					}
					p += 1
					continue
				}
				if e != '/' {
					continue
				}
				if hl == 0 {
					e = byte_at(h, p - 2)
					if is_blank(e) {
						break
					}
				}
				rhs = p
				for {
					if rhs - p < hl && byte_in_range(h, rhs) == '#' {
						rhs += 1
					} else {
						break
					}
				}
				if rhs - p != hl {
					continue
				}
				h.ptr = rhs
				emit(h, TOKEN_STRING_REGEX, lhs, rhs)
				member = false
				continue next
			}
			regex_stop = p
			continue
		}
		if c == '"' && c2 == '"' && c3 == '"' {
			raw_open = swift_hash_open(h)
			member = false
			continue
		}
		if c == '"' {
			seg = h.ptr
			h.ptr += 1
			string_mode = true
			member = false
			continue
		}
		if c == '@' {
			h.ptr += 1
			lex_scan_ident(h)
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			continue
		}
		if c == '#' && is_ident_start(c2) {
			h.ptr += 1
			lex_scan_ident(h)
			emit(h, TOKEN_PREPROC, lhs, h.ptr)
			continue
		}
		if is_ident_start(c) {
			// a pending func head outside its generic angles expects only the
			// opening paren; another identifier here is stale context
			if h.sig_fn_pend && h.sig_fn_angle == 0 {
				h.sig_fn_pend = false
			}
			lex_scan_ident(h)
			rhs = h.ptr
			kind = swift_word_hl(h, lhs, rhs)
			if i32(kind) > 2047 {
				if !swift_word_follows(h, rhs) {
					kind = NONE
				}
			}
			if i32(kind) >= 0 {
				hl = kind & 255
				if (kind & 0x300) != 0 {
					expect = (kind >> 8) & 3
				} else {
					// `let`/`var` end a pending type capture: `class var
					// shared`; `subscript(` opens a parameter list, like a
					// func head
					if kind == TOKEN_KEYWORD_DECLARATION {
						expect = 0
						if rhs - lhs == 9 && match_at(h, lhs, "subscrip") {
							h.sig_fn_pend = true
							h.sig_fn_angle = 0
						}
					}
				}
				if (kind & 1024) != 0 && cond_paren < 32 {
					cond |= (u32(1) << (cond_paren & 31))
				}
			} else {
				p = lex_skip_space_at(h, rhs)
				if expect != 0 {
					hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else TOKEN_TYPE
					// a func name arms the parameter machine for the paren
					// after its optional generic angles
					if expect == 1 {
						h.sig_fn_pend = true
						h.sig_fn_angle = 0
					}
					expect = 0
				} else {
					c2 = byte_in_range(h, p)
					if c2 == '(' ||
						in_set(c2, {'!', '?', '{'}) &&
							swift_call_ahead(h, lhs, rhs, p, member,
								cond & (u32(1) << (cond_paren & 31)) if cond_paren < 32 else 0) {
						hl = TOKEN_FUNCTION_METHOD if member else TOKEN_FUNCTION
						// a bare `init(` or `init?(` head opens a parameter list too
						if !member && rhs - lhs == 4 && match_at(h, lhs, "init") {
							h.sig_fn_pend = true
							h.sig_fn_angle = 0
						}
					} else if member {
						hl = TOKEN_PROPERTY
					} else {
						// names at the top level of a marked list are
						// parameters - Zed captures both the external
						// label and the internal name - except the `_`
						// wildcard label; an identifier keeps the
						// position so a label-name pair both match
						if sig_active(h) && h.sig_pattern && h.sig_obscure == 0 && (rhs - lhs != 1 || c != '_') {
							hl = TOKEN_VARIABLE_PARAMETER
						} else if lex_is_const_case(h, lhs, rhs) {
							hl = TOKEN_CONSTANT
						} else if is_upper(byte_at(h, lhs)) {
							hl = TOKEN_TYPE
						} else {
							hl = TOKEN_VARIABLE
						}
					}
				}
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		// Swift has no `.5` literal, so after a member `.` a number is a tuple index
		if is_digit(c) {
			if member {
				for {
					h.ptr += 1
					if !is_digit(byte_in_range(h, h.ptr)) {
						break
					}
				}
			} else {
				lex_scan_hex_number(h, true)
			}
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			member = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			if c == ')' && interp == 1 {
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				e = nest & 255
				nest = nest >> 8
				interp = e & 15
				e = e >> 4
				if e == 1 {
					seg = h.ptr
					string_mode = true
				} else {
					raw_open = e
				}
				member = false
				continue
			}
			if interp != 0 {
				if c == '(' {
					interp += 1
				}
				if c == ')' {
					interp -= 1
				}
			}
			if cond_paren < 32 && in_set(c, {')', ']', '{', '}'}) {
				cond &= ~(u32(1) << (cond_paren & 31))
			}
			if c == '(' || c == '[' {
				cond_paren += 1
			}
			if cond_paren != 0 && (c == ')' || c == ']') {
				cond_paren -= 1
			}
			// parameter machine: a paren may open the armed func list and
			// puts the next name in parameter position; other brackets
			// inside a marked list obscure its top level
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
				p = u32(sig_active(h))
				if c == ')' {
					if p != 0 {
						sig_unmark(h)
					}
					if h.sig_parens > 0 {
						h.sig_parens -= 1
					}
				} else {
					if h.sig_fn_pend && h.sig_fn_angle == 0 {
						h.sig_fn_pend = false
					}
					if p != 0 {
						if c == '[' || c == '{' {
							h.sig_obscure += 1
						} else if h.sig_obscure > 0 {
							h.sig_obscure -= 1
						}
					}
				}
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			member = false
			continue
		}
		if in_set(c, {',', ':', ';'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = false
			// a comma returns to parameter position; `:`/`;` leave it, and a
			// top-level `;` proves the marked list was not a parameter list
			h.sig_pattern = c == ','
			if c == ';' {
				if cond_paren < 32 {
					cond &= ~(u32(1) << (cond_paren & 31))
				}
				if sig_active(h) && h.sig_obscure == 0 {
					sig_unmark(h)
				}
			}
			continue
		}
		if c == '.' {
			h.ptr += 1
			if c2 == '.' {
				h.ptr += 1
				if byte_in_range(h, h.ptr) == '.' {
					h.ptr += 1
				}
			}
			emit(h, TOKEN_OPERATOR if c2 == '.' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			member = c2 != '.'
			h.sig_pattern = false
			continue
		}
		if swift_is_op(c) {
			for {
				c3 = byte_in_range(h, h.ptr)
				if !swift_is_op(c3) {
					break
				}
				// a comment opener ends the run
				e = byte_in_range(h, h.ptr + 1)
				if c3 == '/' && (e == '/' || e == '*') {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			member = false
			if expect == 1 {
				// an operator function's name: `static func == (lhs:`
				expect = 0
				h.sig_fn_pend = true
				h.sig_fn_angle = 0
			} else {
				// a pending func head rides `<`/`>` generic operators, and
				// `init?(` keeps its head across the `?`
				if h.sig_fn_pend {
					if h.ptr - lhs != 1 || c != '?' && c != '!' || byte_in_range(h, h.ptr) != '(' {
						sig_angle_ops(h, lhs, h.ptr)
					}
				}
			}
			h.sig_pattern = false
			continue
		}
		if c == '`' {
			h.ptr += 1
			lex_scan_ident(h)
			if byte_in_range(h, h.ptr) == '`' {
				h.ptr += 1
				hl = TOKEN_PROPERTY if member else TOKEN_VARIABLE
				if expect != 0 {
					hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else TOKEN_TYPE
					if expect == 1 {
						h.sig_fn_pend = true
						h.sig_fn_angle = 0
					}
					expect = 0
				}
				emit(h, hl, lhs, h.ptr)
				member = false
				continue
			}
			h.ptr = lhs
		}
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.swift,
			Swift_Carry{expect = expect, member = member, seg = seg, interp = interp, string_mode = string_mode, raw_open = raw_open, cond = cond, cond_paren = cond_paren, nest = nest})
		h.stream_depth = false
	}
}
