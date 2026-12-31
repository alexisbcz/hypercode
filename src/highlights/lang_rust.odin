// Ported from pierre/packages/highlights/src/langs/rust.wat (Apache-2.0)
#+private
package highlights

Rust_State :: struct {
	// 1 only in `hl_cairo`, the build's copy of `hl_rust` for Cairo.
	// Guard Cairo-only code in `hl_rust` with this global. Binaryen
	// then drops it from the Rust copy, so Rust keeps its speed.
	rust_cairo: bool,
}

// Cairo words that Rust lacks
cairo_words := Keyword_Table{groups = {
	{TOKEN_TYPE_BUILTIN, "felt252 u128 u256 i128 bytes31 ContractAddress ClassHash ByteArray"},
	{TOKEN_KEYWORD, "nopanic of"},
}}

@(init, private = "file")
cairo_words_init :: proc "contextless" () {
	keyword_table_init(&cairo_words)
}

// `where` is absent on purpose: the table hash sees only the first two
// bytes, the last byte, and the length, which are identical for `while`,
// so the two words can never share a table and `where` is matched
// directly in `hl_rust`.
rust_words := Keyword_Table{groups = {
	// 1: declaration, next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "fn"},
	// 2: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "mod type enum trait union struct"},
	// 3: import
	{TOKEN_KEYWORD_IMPORT, "use crate super extern"},
	// 4: control
	{TOKEN_KEYWORD_CONTROL, "if for else loop await break match while return continue"},
	// 5: declaration
	{TOKEN_KEYWORD_DECLARATION, "let impl const static"},
	// 6: bare keywords
	{TOKEN_KEYWORD, "dyn mut pub ref move async unsafe"},
	// 7: word operators
	{TOKEN_KEYWORD_OPERATOR, "as in"},
	// 8: primitive types
	{TOKEN_TYPE_BUILTIN, "i8 u8 i16 u16 i32 u32 i64 u64 f32 f64 str bool char isize usize"},
	// 9: booleans
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_VARIABLE_SPECIAL, "self Self"},
}}

@(init, private = "file")
rust_words_init :: proc "contextless" () {
	keyword_table_init(&rust_words)
}

rust_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// The opener of a raw string at `h.ptr` - the `r`/`br`/`cr` prefix of
// `prefix` bytes, the hashes, and the quote - emitted as string. Returns 0
// with `h.ptr` unmoved when no quote follows the hashes, -2 with `h.ptr` past the
// `r#` of a raw identifier, else the hash count plus one: `hl_rust` keeps that in a checkpointed local while the body is
// open, so a body crossing a chunk boundary resumes from the local rather
// than from the 32-byte stream delimiter, which cannot hold long hash runs.
rust_raw_open :: proc(h: ^Lexer, prefix: u32) -> u32 {
	prefix := prefix
	p := h.ptr + prefix
	for rust_byte(h, p) == '#' {
		p += 1
	}
	if rust_byte(h, p) != '"' {
		if p == h.ptr + 2 && prefix == 1 {
			if is_ident_start(rust_byte(h, p)) {
				h.ptr = p
				return ~u32(1)
			}
		}
		return 0
	}
	// the quote is below `h.end`, so the cursor lands at most on `h.end`
	p += 1
	emit(h, TOKEN_STRING, h.ptr, p)
	prefix = p - h.ptr - prefix
	h.ptr = p
	return prefix
}

// Advance `h.ptr` through a raw string body to just past its closing quote
// and `hashes` hashes, or to `h.end`: hop between quotes with SIMD and count
// hashes only at each candidate. Returns 1 when the body closed.
rust_raw_body :: proc(h: ^Lexer, hashes: u32) -> bool {
	for {
		h.ptr = lex_find_byte(h, h.ptr, '"')
		if h.ptr >= h.end {
			break
		}
		q := h.ptr + 1
		seen: u32 = 0
		for seen < hashes {
			if rust_byte(h, q) != '#' {
				break
			}
			seen += 1
			q += 1
		}
		if seen == hashes {
			h.ptr = q
			return true
		}
		h.ptr += 1
	}
	return false
}

// Bytes from `seg` are not yet emitted. Returns 1 after the closing quote.
rust_string_body :: proc(h: ^Lexer, quote, seg: u32) -> bool {
	seg := seg
	closed: bool
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, quote, true, quote == '\'')
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			h.ptr += 1
			closed = true
			break
		}
		if c != '\\' {
			break
		}
		c = rust_byte(h, h.ptr + 1)
		if quote == '\'' && is_newline(c) {
			h.ptr += 1
			break
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		e := h.ptr + 2
		if c == 'x' {
			e = scan_hex_run(h, e, 2)
		} else if c == 'u' && rust_byte(h, e) == '{' {
			e = scan_hex_run(h, e + 1, 6)
			if rust_byte(h, e) == '}' {
				e += 1
			}
		} else {
			e = lex_escape_end(h, h.ptr)
		}
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return closed
}

rust_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '^', '|'})
}

// Saved when a chunk ends and loaded when the next one starts.
Rust_Carry :: struct #packed {
	expect, member, raw_open: u32,
	attr: bool,
}

// Saved when the main loop stops inside a long line.
Rust_Locals :: struct #packed {
	expect, member, raw_open: u32,
	attr, stream_root: bool,
}

hl_rust :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_RUST)
	lhs, kind, hl, expect, member: u32
	attr: bool
	raw_open: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Rust_Locals)^
		expect = saved.expect
		member = saved.member
		attr = saved.attr
		raw_open = saved.raw_open
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.rust
			expect = saved.expect
			member = saved.member
			attr = saved.attr
			raw_open = saved.raw_open
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Rust_Locals)^ = {expect = expect, member = member, attr = attr, raw_open = raw_open,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// a string body left open by the previous chunk: `raw_open` is -1 for
		// a `"` string, else the raw string's hash count plus one
		if raw_open != 0 && h.ptr < h.end {
			lhs = h.ptr
			if i32(raw_open) < 0 {
				if rust_string_body(h, '"', lhs) {
					raw_open = 0
				}
			} else {
				if rust_raw_body(h, raw_open - 1) {
					raw_open = 0
				}
				emit(h, TOKEN_STRING, lhs, h.ptr)
			}
			continue
		}
		// token tails: `op_tok` leaves parameter position, and `tok` emits
		// [`lhs`,`h.ptr`) as `hl` and clears `member` and `expect`
		tok: {
			op_tok: {
				gap := h.ptr
				scan_whitespace(h)
				emit_gap(h, gap, h.ptr)
				if h.ptr >= h.end {
					break
				}
				lhs = h.ptr
				c := byte_at(h, h.ptr)
				c2 := rust_byte(h, h.ptr + 1)
				c3 := rust_byte(h, h.ptr + 2)
				p: u32
				// `//` and nesting `/*` comments; `///`, `//!`, `/**`, and `/*!` are
				// doc comments, but `////`, `/***`, and `/**/` are not
				if c == '/' && (c2 == '/' || c2 == '*') {
					p = rust_byte(h, h.ptr + 3)
					hl = TOKEN_COMMENT_DOC if c3 == c2 && p != c2 && p != '/' || c3 == '!' else TOKEN_COMMENT
					if c2 == '/' {
						lex_line_comment(h, 2, hl)
					} else {
						lex_nested_block_comment(h, pack32("/*"), pack32("*/"), hl)
					}
					continue
				}
				// a raw string prefix: `r` is one byte, `br` and `cr` two
				p = 1 if c == 'r' else u32((c == 'b' || c == 'c') && c2 == 'r') << 1
				if p != 0 {
					raw_open = rust_raw_open(h, p)
					if raw_open != 0 {
						if raw_open != ~u32(1) {
							member = 0
							continue
						}
						raw_open = 0
						c = byte_at(h, h.ptr)
					}
				}
				no_str: {
					str: {
						if (c == 'b' || c == 'c') && (c2 == '"' || c2 == '\'') {
							h.ptr += 1
							emit(h, TOKEN_STRING, lhs, h.ptr)
							lhs = h.ptr
							p = c2
							break str
						}
						if c == '"' {
							p = 34
							break str
						}
						if c == '\'' {
							// Cairo has no lifetimes: `'bad value'` is a short string
							if h.rust_cairo {
								p = 39
								break str
							}
							p = h.ptr + 1
							for is_ident_continue(rust_byte(h, p)) {
								p += 1
							}
							if p > h.ptr + 1 && rust_byte(h, p) != '\'' {
								h.ptr = p
								emit(h, TOKEN_LABEL, lhs, h.ptr)
								member = 0
								continue
							}
							p = 39
							break str
						}
						break no_str
					}
					h.ptr += 1
					raw_open = 0 - u32((p == '"') & !rust_string_body(h, p, lhs))
					member = 0
					continue
				}
				if c == '#' && (c2 == '[' || c2 == '!' && c3 == '[') {
					h.ptr += (2 if c2 == '!' else 1)
					emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
					attr = true
					continue
				}
				if is_ident_start(c) {
					// a pending fn head outside its type parameters expects only the
					// opening paren; any other identifier here is stale context
					if h.sig_fn_pend && h.sig_fn_angle == 0 {
						h.sig_fn_pend = false
					}
					lex_scan_ident(h)
					rhs := h.ptr
					if attr {
						hl = TOKEN_ATTRIBUTE
						attr = rhs + 1 < h.end && match_at(h, rhs, "::")
					} else {
						// Token in the low byte; bit 8 expects a function name and
						// bit 9 a type. Keep this lookup inline; a shared
						// helper has two callers with `hl_cairo`, and Binaryen then
						// stops inlining it into `hl_rust`.
						word: {
							kind = keyword_value(h, &rust_words, lhs, rhs)
							if kind == NONE {
								if h.rust_cairo {
									kind = keyword_value(h, &cairo_words, lhs, rhs)
								}
								// the one word the table cannot hold; the wide load
								// stays inside the input slack, as in the table's
								// own compare
								if rhs - lhs == 5 && match_at(h, lhs, "where") {
									kind = TOKEN_KEYWORD
									break word
								}
							}
							kind = kind
						}
						if i32(kind) >= 0 {
							hl = kind & 255
							if (kind >> 8) != 0 {
								expect = kind >> 8
							}
						} else {
							p = lex_skip_space_at(h, rhs)
							pc := rust_byte(h, p)
							if expect != 0 {
								hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else TOKEN_TYPE
								// an fn name arms the parameter machine for the paren
								// after its optional type-parameter angles
								if expect == 1 {
									h.sig_fn_pend = true
									h.sig_fn_angle = 0
								}
								expect = 0
							} else {
								// a macro name ends in `!`, but `a != b` is an operator
								if pc == '!' && rust_byte(h, p + 1) != '=' {
									hl = TOKEN_FUNCTION
								} else {
									// a call after `.` is a method; after `::` it is
									// a path to a plain function
									if pc == '(' {
										hl = TOKEN_FUNCTION_METHOD if member == 1 else TOKEN_FUNCTION
										hl = TOKEN_PUNCTUATION_SPECIAL if match_at(h, lhs, "$(") else hl
									} else if member != 0 {
										// after `::` a capitalised name is a type
										// - or a SCREAMING_CASE constant - rather
										// than a field; after `.` it is a field
										if member == 2 && is_upper(c) {
											hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, rhs) else TOKEN_TYPE
										} else {
											hl = TOKEN_PROPERTY
										}
									} else {
										// a name in parameter position at the top
										// level of a marked fn list with a `:`
										// annotation ahead - never `::` - is a
										// parameter (Zed's parameter capture)
										if sig_active(h) && h.sig_pattern && h.sig_obscure == 0 && pc == ':' &&
											rust_byte(h, p + 1) != ':' {
											hl = TOKEN_VARIABLE_PARAMETER
										} else if lex_is_const_case(h, lhs, rhs) {
											hl = TOKEN_CONSTANT
										} else if is_upper(c) {
											hl = TOKEN_TYPE
										} else {
											hl = TOKEN_VARIABLE
										}
									}
								}
							}
							// a lowercase segment glued to `::` names a module:
							// `std::fs::read`, `use std::collections::HashMap`,
							// `impl fmt::Display`. A capitalised one stays a type,
							// and `collect::<T>` is a turbofish, not a path
							if rhs + 1 < h.end && match_at(h, rhs, "::") {
								if rust_byte(h, rhs + 2) != '<' {
									if !is_upper(c) {
										hl = TOKEN_NAMESPACE
									}
								} else if hl == TOKEN_PROPERTY {
									hl = TOKEN_FUNCTION_METHOD if member == 1 else TOKEN_FUNCTION
								}
							}
						}
					}
					emit(h, hl, lhs, rhs)
					// only a `mut` binding modifier keeps the next name in position
					h.sig_pattern = h.sig_pattern && rhs - lhs == 3 && match_at(h, lhs, "mut")
					member = 0
					continue
				}
				// a declaration keyword names only the identifier right after it;
				// any other token below - `fn(i32)` types, punctuation, operators -
				// drops the pending capture so it cannot leak onto a later name
				// Rust has no `.5` floats, so a `.` always reaches the delimiter
				// below, and after it a tuple index `pair.0`, `x.0.1` is just its
				// digits: the next `.` is another field access, not a fraction
				if is_digit(c) {
					if member == 1 {
						for {
							h.ptr += 1
							if !is_digit(rust_byte(h, h.ptr)) {
								break
							}
						}
					} else {
						lex_scan_number(h)
					}
					hl = TOKEN_NUMBER
					break tok
				}
				if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
					// parameter machine: a paren may open the armed fn list and puts
					// the next name in parameter position; other brackets inside a
					// marked list obscure its top level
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
							if h.sig_parens > 0 {
								h.sig_parens -= 1
							}
						} else {
							if h.sig_fn_pend && h.sig_fn_angle == 0 {
								h.sig_fn_pend = false
							}
							if sig_active(h) {
								if c == '[' || c == '{' {
									h.sig_obscure += 1
								} else if h.sig_obscure > 0 {
									h.sig_obscure -= 1
								}
							}
						}
					}
					h.ptr += 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
					if !attr {
						member = 0
					}
					expect = 0
					continue
				}
				if c == ',' || c == ';' {
					h.ptr += 1
					// a comma returns to parameter position; a top-level `;` proves
					// the marked list was not a parameter list after all
					h.sig_pattern = c == ','
					if c == ';' && sig_active(h) && h.sig_obscure == 0 {
						sig_unmark(h)
					}
					hl = TOKEN_PUNCTUATION_DELIMITER
					break tok
				}
				if c == ':' {
					h.ptr += (2 if c2 == ':' else 1)
					emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					// `::` puts the next name in path position, two, as opposed to
					// the field position, one, after `.`
					member = 2 if c2 == ':' else 0
					expect = 0
					h.sig_pattern = false
					continue
				}
				if c == '.' {
					h.ptr += (2 if c2 == '.' else 1)
					if c2 == '.' && rust_byte(h, h.ptr) == '=' {
						h.ptr += 1
					}
					emit(h, TOKEN_OPERATOR if c2 == '.' else TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
					member = u32(c2 != '.')
					expect = 0
					h.sig_pattern = false
					continue
				}
				if rust_is_op(c) {
					h.ptr += 1
					if c2 == '=' || c == c2 && in_set(c, {'&', '<', '>', '|'}) {
						h.ptr += 1
						if (c == '<' || c == '>') && rust_byte(h, h.ptr) == '=' {
							h.ptr += 1
						}
					}
					// a pending fn head rides `<`/`>` type-parameter operators
					if h.sig_fn_pend {
						sig_angle_ops(h, lhs, h.ptr)
					}
					hl = TOKEN_OPERATOR
					break op_tok
				}
				h.ptr += 1
				// Cairo `@T` snapshots
				hl = TOKEN_OPERATOR if h.rust_cairo && c == '@' else TOKEN_NONE
				break tok
			}
			h.sig_pattern = false
		}
		emit(h, hl, lhs, h.ptr)
		member = 0
		expect = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.rust,
			Rust_Carry{expect = expect, member = member, attr = attr, raw_open = raw_open})
		h.stream_depth = false
	}
}

hl_cairo :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CAIRO)
	saved_rust_cairo := h.rust_cairo
	h.rust_cairo = true
	defer h.rust_cairo = saved_rust_cairo
	hl_rust(h)
}
