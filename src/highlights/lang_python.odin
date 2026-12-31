// Ported from pierre/packages/highlights/src/langs/python.wat (Apache-2.0)
#+private
package highlights

Python_State :: struct {
	// 1 only in `hl_mojo` and `mojo_word_hl`, the build's copies of `hl_python` and
	// `py_word_hl` for Mojo. Guard Mojo-only code in them with this global.
	// Binaryen then drops it from the Python copies, so Python keeps its speed.
	py_mojo: bool,
}

// group order is the dispatch order in `py_word_hl` below; def and class keep
// dedicated groups so the caller can prime the next name as a definition.
// raise is missing on purpose: it shares its hash features (first two
// bytes, last byte, length) with range, so no table geometry holds both;
// `py_word_hl` matches it with a direct compare instead. match and case are
// soft keywords and live in `py_soft_keyword`, which needs the line position.
py_words := Keyword_Table{groups = {
	// 1: booleans
	{TOKEN_BOOLEAN, "True False"},
	// 2: built-in constants
	{TOKEN_CONSTANT_BUILTIN, "None Ellipsis NotImplemented"},
	// 3: special variables
	{TOKEN_VARIABLE_SPECIAL, "self cls"},
	// 4: decl, next name a function
	{TOKEN_KEYWORD_DECLARATION + 256, "def"},
	// 5: decl, next name a class
	{TOKEN_KEYWORD_DECLARATION + 512, "class"},
	// 6: import
	{TOKEN_KEYWORD_IMPORT, "from import"},
	// 7: operator keywords
	{TOKEN_KEYWORD_OPERATOR, "and in is not or"},
	// 8: control keywords
	{TOKEN_KEYWORD_CONTROL,
		"as assert async await break continue del elif else except finally for global if lambda " +
		"nonlocal pass return try while with yield"},
	// 9: built-in types
	{TOKEN_TYPE_BUILTIN,
		"bool bytearray bytes complex dict float frozenset int list memoryview object range set " +
		"slice str tuple type"},
	// 10: built-in functions
	{TOKEN_FUNCTION,
		"abs all any callable enumerate filter getattr input isinstance iter len map max min next " +
		"open pow print repr round sorted sum super zip"},
}}

@(init, private = "file")
py_words_init :: proc "contextless" () {
	keyword_table_init(&py_words)
}

// Mojo words that Python lacks, after the compiler's keyword table
// (TokenKinds.def) and function effects (Signatures.cpp) as of Mojo 1.3.
// The high byte primes the next name as in `py_words`, plus:
// 3: a binding word or argument convention; the next name keeps its
// line-head and parameter position (`var x: T`, `out self`)
// 4: an argument convention, a keyword only in parameter position before
// a name, so `out = 1` and `def f(imm: Int)` keep plain names
// 5: `alias`, a keyword only at a statement head before a name
// 6: a function effect, a keyword only right after the `)` of a
// signature or function type or after another effect
// 5 and 6 are resolved in `hl_python`, which knows the line head. Unreserved
// words take 4-6 so they stay usable as names. `fn` is still reserved
// ("removed; use def"); `alias` (removed in 1.1), the `read` convention (an
// error since 1.1, now `imm`), `owned`/`inout`/`borrowed`, and the
// `capturing`/`escaping` effects are kept for older code. `match` and
// `case` are hard keywords in Mojo, not Python's soft keywords.
mojo_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "fn"},
	{TOKEN_KEYWORD_DECLARATION + 512, "struct trait enum union __enum __union __extension"},
	{TOKEN_KEYWORD_DECLARATION + 768, "var comptime"},
	{TOKEN_KEYWORD_DECLARATION + 1280, "alias"},
	{TOKEN_KEYWORD + 768, "ref"},
	{TOKEN_KEYWORD + 1024, "mut out imm read deinit owned inout borrowed"},
	{TOKEN_KEYWORD + 1536, "raises thin abi register_passable capturing escaping"},
	{TOKEN_KEYWORD, "where __mlir_type __mlir_op __mlir_attr __mlir_region"},
	{TOKEN_KEYWORD_CONTROL, "guard __guard match case __match __async __await"},
	{TOKEN_VARIABLE_SPECIAL, "Self"},
	{TOKEN_TYPE_BUILTIN,
		"Int Int8 Int16 Int32 Int64 Int128 Int256 UInt UInt8 UInt16 UInt32 UInt64 UInt128 UInt256 " +
		"Float16 BFloat16 Float32 Float64 Bool Byte String StringLiteral StringSpan StringSlice " +
		"Scalar SIMD DType List Dict Set Tuple Optional Span Pointer UnsafePointer Error NoneType " +
		"Array IntLiteral FloatLiteral Origin Variant AnyType"},
	{TOKEN_FUNCTION, "type_of origin_of conforms_to rebind"},
}}

@(init, private = "file")
mojo_words_init :: proc "contextless" () {
	keyword_table_init(&mojo_words)
}

// Scan a Python string body. `seg` includes the prefix and opening quote for
// a new literal and starts at `h.ptr` when resuming a stream chunk. `depth` is
// the number of f-string replacement fields open at `h.ptr` - zero outside
// f-strings. Returns the status in the low two bits - one after the closing
// quote, two after a continued line, zero otherwise - and the field depth
// still open at `h.ptr` in the bits above, so a stream chunk can checkpoint it.
// Godot resource strings can span lines without triple quotes. `hex_u` is
// the digit count of \U: 8 enables the Python escapes, 6 the Godot ones.
// Keep it under 500 optimized bytes (488 now): V8 does not inline larger.
py_string_body :: proc(h: ^Lexer, quote: u32, raw: bool, format, triple, multiline, hex_u, seg, depth: u32) -> u32 {
	format := format
	seg := seg
	depth := depth
	status, stop, sp: u32
	for {
		// Every byte before the next quote, backslash, or (single-quoted
		// only) line break is plain body: hop 16 bytes per step. Inside an
		// f-string the hop stops at the next brace as well. Both stops are
		// kept until passed so each byte is scanned once.
		if h.ptr >= sp {
			sp = scan_find_special(h, h.ptr, h.end, quote, true, multiline == 0)
		}
		e: u32
		if format != 0 {
			if h.ptr >= stop {
				e = h.end
				h.end = sp
				stop = lex_find_either(h, h.ptr, '{', '}')
				h.end = e
			}
			h.ptr = stop
		} else {
			h.ptr = sp
		}
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		if c == quote {
			if triple != 0 {
				if h.ptr + 2 < h.end && load16(h, h.ptr + 1) == quote * 0x101 {
					h.ptr += 3
					status = 1
					break
				}
			} else {
				// PEP 701: inside a field the quote toggles a nested string,
				// whose braces are plain; `format` is unused once the string ends
				h.ptr += 1
				format = format ~ 1
				if depth != 0 {
					continue
				}
				status = 1
				break
			}
		}
		// the scan stops at a line break only when it ends the string
		if is_newline(c) {
			break
		}
		// A backslash escapes the next character, or continues the line when
		// it precedes LF or CRLF. Raw literals keep the bytes as plain body
		// but still continue the line, so both kinds share the span end.
		if c == '\\' {
			e = lex_escape_end(h, h.ptr)
			if !raw {
				if h.ptr + 1 < h.end {
					c = byte_at(h, h.ptr + 1)
					if (c | ' ') == 'u' || c == 'x' && hex_u == 8 {
						e = scan_hex_run(h, e, 4 if c == 'u' else (2 if c == 'x' else hex_u))
					} else if hex_u == 8 && (c == 'N' || c - '0' <= 7) {
						e = lex_c_escape_end(h, h.ptr)
					}
				}
				emit(h, TOKEN_STRING, seg, h.ptr)
				emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
				seg = e
			}
			h.ptr = e
			if h.ptr == h.end && is_newline(byte_at(h, h.ptr - 1)) {
				status = 2
			}
			continue
		}
		if (format & u32(c == '{' || c == '}')) != 0 {
			// outside a replacement field a doubled brace is a literal
			// brace; inside one `{` nests a display or a nested format field
			// and `}` closes, so `{w}}` ends two fields, not one plus `}}`
			if depth == 0 && h.ptr + 1 < h.end && byte_at(h, h.ptr + 1) == c {
				h.ptr += 2
				continue
			}
			if c == '{' {
				depth += 1
			} else if depth != 0 {
				depth -= 1
			}
			emit(h, TOKEN_STRING, seg, h.ptr)
			e = h.ptr
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, e, h.ptr)
			seg = h.ptr
			continue
		}
		h.ptr += 1
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return status | (depth << 2)
}

// Python string literal at `h.ptr`, including a 0-2 byte prefix. Triple quotes
// are multiline; raw literals retain backslashes and f-string braces are
// surfaced without attempting to recursively parse their expressions.
py_string :: proc(h: ^Lexer, prefix, quote: u32, raw, format: bool) {
	triple: bool
	seg := h.ptr
	h.ptr += prefix
	if h.ptr + 2 < h.end && byte_at(h, h.ptr + 1) == quote && byte_at(h, h.ptr + 2) == quote {
		triple = true
		h.ptr += 3
	} else {
		h.ptr += 1
	}
	status := py_string_body(h, quote, raw, u32(format), u32(triple), u32(triple), 8, seg, 0)
	// a triple-quoted string spans chunks until its closing quotes; a
	// single-quoted one only when the chunk ended in an escaped line break
	if h.streaming && h.ptr == h.end && (status & 3) != 1 && (triple || (status & 3) == 2) {
		h.stream_mode = 10
		h.stream_a = quote
		h.stream_b = u32(raw) | ((u32(format) << 1) | (u32(triple) << 2))
		h.stream_c = status >> 2
	}
}

// Resume a string the previous chunk left open (mode 10: `h.stream_a` quote,
// `h.stream_b` raw/format/triple flags, `h.stream_c` open f-string field depth).
// Returns 1 when the string still runs past this chunk.
py_stream_resume :: proc(h: ^Lexer) -> bool {
	if h.stream_mode != 10 {
		return false
	}
	flags := h.stream_b
	status := py_string_body(h, h.stream_a, (flags & 1) != 0, (flags >> 1) & 1, (flags >> 2) & 1, (flags >> 2) & 1, 8,
		h.ptr, h.stream_c)
	h.stream_c = status >> 2
	status &= 3
	if status == 1 {
		h.stream_mode = 0
		return false
	}
	if h.ptr == h.end && (((flags >> 2) & 1) != 0 || status == 2) {
		return true
	}
	h.stream_mode = 0
	return false
}

// Token in the low byte; the high byte primes the next name: 1=def, 2=class,
// and in Mojo 3 keeps the line head and parameter position, while 5 and 6
// ask the caller to check the word's position (see `mojo_words`).
py_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	hl := keyword_value(h, &py_words, lhs, rhs)
	if hl == NONE {
		// raise, kept out of the table (see above); wide loads stay inside
		// the input buffer slack
		if rhs - lhs == 5 && match_at(h, lhs, "raise") {
			return TOKEN_KEYWORD_CONTROL
		}
		if h.py_mojo {
			hl = keyword_value(h, &mojo_words, lhs, rhs)
			// an argument convention reads as a keyword only at the top
			// level of a marked parameter list, before the argument's name,
			// which may be an escaped `name`
			if (hl >> 8) == 4 {
				q := lex_skip_space_at(h, rhs)
				hl = TOKEN_KEYWORD | 768 if sig_active(h) && h.sig_pattern && h.sig_obscure == 0 && q < h.end && (is_ident_start(byte_at(h, q)) ||
					byte_at(h, q) == '`') else NONE
			}
			if hl != NONE {
				return hl
			}
		}
		return TOKEN_NONE
	}
	return hl
}

// The soft keywords `match` and `case` open a statement only at the head
// of a line with a subject or pattern after them; `re.match(p, s)` and
// `match = 3` keep them as ordinary names. The caller checks the line
// position; this checks the word [lhs,rhs) and the byte after any blanks.
py_soft_keyword :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	rhs := rhs
	n := rhs - lhs
	if (n != 5 || !match_at(h, lhs, "match")) && (n != 4 || !match_at(h, lhs, "case")) {
		return false
	}
	rhs = lex_skip_space_at(h, rhs)
	if rhs >= h.end {
		return false
	}
	c := byte_at(h, rhs)
	// a subject or pattern starts with a name, number, string, bracket,
	// unary minus, or splat star
	return c >= 0x80 || is_letter(c) || c == '_' || is_digit(c) || in_set(c, {'"', '\'', '(', '*', '-', '[', '{'})
}

py_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '@', '^', '|', '~'})
}

// Saved when a chunk ends and loaded when the next one starts.
Python_Carry :: struct #packed {
	after_decl, brack_depth, g, effect_end, ref_brack: u32,
	after_dot, annot_name, line_head, type_next: bool,
}

// Saved when the main loop stops inside a long line.
Python_Locals :: struct #packed {
	after_decl, brack_depth, g, effect_end, ref_brack: u32,
	after_dot, annot_name, line_head, type_next, stream_root: bool,
}

hl_python :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PYTHON)
	// 1 = def, 2 = class
	after_decl: u32
	after_dot: bool
	// the previous token can take a `: type` annotation
	annot_name: bool
	// open `[`/`{` nesting times 2, plus 1 between `lambda` and the `:` that
	// ends its head - no annotations in either
	brack_depth: u32
	g: u32
	line_head, type_next: bool
	// Mojo: the end of the last function effect word
	effect_end: u32
	// Mojo: `h.sig_obscure` inside the `[` of `ref[origin]`
	ref_brack: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Python_Locals)^
		after_decl = saved.after_decl
		after_dot = saved.after_dot
		annot_name = saved.annot_name
		brack_depth = saved.brack_depth
		g = saved.g
		line_head = saved.line_head
		type_next = saved.type_next
		effect_end = saved.effect_end
		ref_brack = saved.ref_brack
		stream_root = saved.stream_root
	} else {
		// set before the checkpoint so a stream chunk restores the saved value
		line_head = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.python
			after_decl = saved.after_decl
			after_dot = saved.after_dot
			annot_name = saved.annot_name
			brack_depth = saved.brack_depth
			g = saved.g
			line_head = saved.line_head
			type_next = saved.type_next
			effect_end = saved.effect_end
			ref_brack = saved.ref_brack
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Python_Locals)^ = {after_decl = after_decl, after_dot = after_dot, annot_name = annot_name,
				brack_depth = brack_depth, g = g, line_head = line_head, type_next = type_next, effect_end = effect_end,
				ref_brack = ref_brack, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// a token that branches to `plain` clears the annotation position,
		// the line head, and a member access
		plain: {
			gap := h.ptr
			scan_whitespace(h)
			// The gap crossed a line break when a CR/LF sits before the new `h.ptr`.
			// A backslash right before the break continues the statement, so
			// neither the line head nor a pending annotation changes; otherwise
			// the next token starts a line and an armed annotation lapses.
			q := scan_find_special(h, gap, h.ptr, '\n', false, true)
			if q < h.ptr {
				if q != gap || gap <= h.src_base || byte_at(h, gap - 1) != '\\' {
					line_head = true
					type_next = false
					// effects never span lines; a stream chunk may reuse this
					// address for a later line
					effect_end = 0
				} else {
					q += (2 if match_at(h, q, "\r\n") else 1)
					if scan_find_special(h, q, h.ptr, '\n', false, true) < h.ptr {
						line_head = true
						type_next = false
						effect_end = 0
					}
				}
			}
			emit_gap(h, gap, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs := h.ptr
			c := byte_at(h, h.ptr)
			c2 := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
			// a pending `def` head survives only its `[...]` type-parameter list
			// and comments on the way to the `(` of its parameter list
			if h.sig_fn_pend && h.sig_fn_angle == 0 {
				if !in_set(c, {'#', '(', '['}) {
					h.sig_fn_pend = false
				}
			}
			if c == '#' {
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			if line_head && c == '@' {
				h.ptr += 1
				for h.ptr < h.end {
					c = byte_at(h, h.ptr)
					if !is_ident_continue(c) && c != '.' {
						break
					}
					h.ptr += 1
				}
				emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
				annot_name = false
				line_head = false
				continue
			}
			if c == '"' || c == '\'' {
				py_string(h, 0, c, false, false)
				break plain
			}
			p: u32
			if is_digit(c) || c == '.' && is_digit(c2) {
				lex_scan_number(h)
				if h.ptr < h.end && byte_at(h, h.ptr) == '.' {
					p = lhs
					for {
						if p >= h.ptr {
							h.ptr += 1
							if h.ptr < h.end && (byte_at(h, h.ptr) & 0xdf) == 'E' {
								lex_scan_number_body(h, false)
							}
							if h.ptr < h.end && (byte_at(h, h.ptr) & 0xdf) == 'J' {
								h.ptr += 1
							}
							break
						}
						c = byte_at(h, p)
						if !is_digit(c) && c != '_' {
							break
						}
						p += 1
					}
				}
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				type_next = false
				break plain
			}
			hl: u32
			if is_ident_start(c) {
				// Recognize case-insensitive r/u/b/f/t prefixes and the two-byte
				// raw ones; 3.14 t-strings format like f-strings. The quote is
				// tested first: it rules out almost every name.
				c |= ' '
				if c2 == '"' || c2 == '\'' {
					if in_set(c, {'b', 'f', 'r', 't', 'u'}) {
						py_string(h, 1, c2, c == 'r', c == 'f' || c == 't')
						break plain
					}
				} else if lhs + 2 < h.end && (byte_at(h, lhs + 2) == '"' || byte_at(h, lhs + 2) == '\'') {
					p = load16(h, lhs) | 0x2020
					if p == pack32("br") || p == pack32("rb") || p == pack32("fr") || p == pack32("rf") ||
						p == pack32("tr") || p == pack32("rt") {
						py_string(h, 2, byte_at(h, lhs + 2), true, p != pack32("br") && p != pack32("rb"))
						break plain
					}
				}
				lex_scan_ident(h)
				// a member name is never a keyword or builtin: `re.match` and
				// `obj.print` are attribute accesses
				// In Mojo the name after `def` or a type declaration is never a
				// keyword either: `def union(self)` is a method named `union`
				if after_dot || h.py_mojo && after_decl != 0 {
					g = 0
				} else {
					g = py_word_hl(h, lhs, h.ptr)
				}
				// Mojo words that depend on their position. `alias X = ...` needs
				// a statement head and a name after it, so `var alias = 1` and
				// `f(alias)` keep a plain name. A function effect (`raises`,
				// `thin`, `abi(.c)`) follows the `)` of a signature or function
				// type on the same line, or another effect; elsewhere, as in
				// `var thin = 1`, it is a plain name.
				if h.py_mojo {
					q = g >> 8
					if q == 5 {
						p = lex_skip_space_at(h, h.ptr)
						g = TOKEN_KEYWORD_DECLARATION | 768 if line_head && p < h.end &&
							is_ident_start(byte_at(h, p)) else 0
					}
					if q == 6 {
						g = TOKEN_KEYWORD if !line_head && gap > h.src_base && (gap == effect_end ||
							byte_at(h, gap - 1) == ')') else 0
						if g != 0 {
							effect_end = h.ptr
						}
					}
				}
				hl = g & 255
				if hl == TOKEN_NONE {
					if line_head && py_soft_keyword(h, lhs, h.ptr) {
						hl = TOKEN_KEYWORD_CONTROL
					} else if after_decl != 0 {
						hl = TOKEN_TYPE_CLASS if after_decl == 2 else TOKEN_FUNCTION_DEFINITION
						// a `def` name arms the parameter machine for its `(`
						if after_decl == 1 {
							h.sig_fn_pend = true
							h.sig_fn_angle = 0
						}
					} else if after_dot {
						q = lex_skip_space_at(h, h.ptr)
						hl = TOKEN_FUNCTION_METHOD if q < h.end && byte_at(h, q) == '(' else TOKEN_PROPERTY
					} else {
						// a name at the top level of a marked `def` list after
						// `(`, `,`, or a splat star is a parameter (Zed's
						// function_definition parameters captures); self/cls
						// return variable.special above, matching Zed
						if sig_active(h) && h.sig_pattern && h.sig_obscure == 0 {
							hl = TOKEN_VARIABLE_PARAMETER
						} else if lex_is_const_case(h, lhs, h.ptr) {
							hl = TOKEN_CONSTANT
						} else if type_next || is_upper(byte_at(h, lhs)) {
							hl = TOKEN_TYPE
						} else {
							q = lex_skip_space_at(h, h.ptr)
							hl = TOKEN_FUNCTION if q < h.end && byte_at(h, q) == '(' else TOKEN_VARIABLE
						}
					}
				}
				emit(h, hl, lhs, h.ptr)
				// Annotation position: a bare name (no table hit, not a soft
				// keyword) or self/cls that starts its line or is a parameter,
				// or a member that continues such a name (`self.x: int`).
				annot_name = (g == 0 && hl != TOKEN_KEYWORD_CONTROL ||
					hl == TOKEN_VARIABLE_SPECIAL) && (hl == TOKEN_VARIABLE_PARAMETER || line_head ||
					after_dot && annot_name)
				if h.ptr - lhs == 6 && match_at(h, lhs, "lambda") {
					brack_depth |= 1
				}
				after_decl = g >> 8
				after_dot = false
				type_next = false
				// Mojo `var`, `comptime`, `ref`, and argument conventions leave
				// the next name where they stood: `var x: T` at a line head
				// takes an annotation, `mut self` stays a parameter
				if h.py_mojo && after_decl == 3 {
					after_decl = 0
					continue
				}
				line_head = false
				h.sig_pattern = false
				continue
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				// parameter machine: `(` may open the armed `def` list and puts
				// the next name in parameter position; `[` right after the name
				// is a PEP 695 type-parameter list; brackets inside a marked
				// list obscure its top level (defaults, annotations, subscripts)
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
					} else if h.sig_fn_pend {
						if c == '[' {
							h.sig_fn_angle += 1
						} else if c == ']' {
							sig_fn_angle_drop(h, 1)
						} else {
							h.sig_fn_pend = false
						}
					} else if sig_active(h) {
						if c == '[' || c == '{' {
							h.sig_obscure += 1
						} else if h.sig_obscure > 0 {
							h.sig_obscure -= 1
						}
					}
				}
				// dict displays, comprehensions, and subscripts use `:` for keys
				// and slices, never for annotations
				if c == '[' || c == '{' {
					brack_depth += 2
				} else if brack_depth > 1 && (c == ']' || c == '}') {
					brack_depth -= 2
				}
				if h.py_mojo {
					// a Mojo function type `def(Int) thin -> None` names nothing
					after_decl = 0
					// `ref[origin] x`: the name after the origin is still a
					// parameter; `g` still holds `ref` when its `[` arrives
					if c == '[' && sig_active(h) && g == (TOKEN_KEYWORD | 768) {
						ref_brack = h.sig_obscure
					}
					if c == ']' && ref_brack != 0 && h.sig_obscure == ref_brack - 1 {
						h.sig_pattern = true
						ref_brack = 0
					}
				}
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				break plain
			}
			if c == '.' || c == ',' || c == ':' && c2 != '=' || c == ';' {
				h.ptr += 1
				// `...` (Ellipsis) is one token and starts no member access, so
				// the `def` after a `def f(): ...` stub is still a keyword
				p = u32(c == '.' && c2 == '.' && h.ptr + 1 < h.end && byte_at(h, h.ptr + 1) == '.')
				h.ptr += (p << 1)
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				// `g` holds the last word's token
				after_dot = c == '.' && p == 0 && g != TOKEN_KEYWORD_IMPORT
				// `:` arms a type annotation only after a name in annotation
				// position outside brackets and lambda heads: dict values,
				// slice bounds, and lambda bodies stay plain
				type_next = c == ':' && annot_name && brack_depth == 0
				if c == ':' {
					brack_depth &= ~u32(1)
				}
				// a member access continues an annotated attribute chain
				if c != '.' {
					annot_name = false
				}
				line_head = false
				// a comma returns to parameter position; `.`/`:`/`;` leave it
				h.sig_pattern = c == ','
				continue
			}
			if py_is_op(c) || c == ':' {
				h.ptr += 1
				if h.ptr < h.end && (c2 == '=' || c == c2 || c == '-' && c2 == '>') {
					h.ptr += 1
					if h.ptr < h.end && (byte_at(h, h.ptr) == '=' || c == '/' && byte_at(h, h.ptr) == '/') {
						h.ptr += 1
					}
				}
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				type_next = c == '-' && c2 == '>'
				// a splat star after `(` or `,` keeps parameter position, so
				// `*args` and `**kwargs` names still read as parameters
				h.sig_pattern = h.sig_pattern && c == '*'
				break plain
			}
			// Mojo backtick (escaped) names such as __mlir_op.`index.add` and
			// `my value` end on the same line; a lone backtick stays plain
			if h.py_mojo && c == '`' {
				q = lhs + 1
				for q < h.end {
					c2 = byte_at(h, q)
					if in_set(c2, {'\n', '\r', '`'}) {
						break
					}
					q += 1
				}
				if q < h.end && byte_at(h, q) == '`' {
					h.ptr = q + 1
					// a backtick name is a member after `.` and a parameter
					// where a plain name would be one
					hl = TOKEN_PROPERTY if after_dot else (TOKEN_VARIABLE_PARAMETER if sig_active(h) &&
						h.sig_pattern && h.sig_obscure == 0 else TOKEN_VARIABLE)
					// after `def` or `struct` it is the declared name, as a plain
					// name would be: `struct `S`:` and `def `f`(x):`
					if after_decl != 0 {
						hl = TOKEN_TYPE_CLASS if after_decl == 2 else TOKEN_FUNCTION_DEFINITION
						if after_decl == 1 {
							h.sig_fn_pend = true
							h.sig_fn_angle = 0
						}
						after_decl = 0
					}
					emit(h, hl, lhs, h.ptr)
					h.sig_pattern = false
					break plain
				}
			}
			h.ptr += 1
			emit(h, TOKEN_NONE, lhs, h.ptr)
		}
		annot_name = false
		after_dot = false
		line_head = false
		g = 0
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.python,
			Python_Carry{after_decl = after_decl, after_dot = after_dot, annot_name = annot_name, brack_depth = brack_depth, g = g, line_head = line_head, type_next = type_next, effect_end = effect_end, ref_brack = ref_brack})
		h.stream_depth = false
	}
}

mojo_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	saved_py_mojo := h.py_mojo
	h.py_mojo = true
	defer h.py_mojo = saved_py_mojo
	return py_word_hl(h, lhs, rhs)
}

hl_mojo :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_MOJO)
	saved_py_mojo := h.py_mojo
	h.py_mojo = true
	defer h.py_mojo = saved_py_mojo
	hl_python(h)
}
