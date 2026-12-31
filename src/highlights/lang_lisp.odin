// Ported from pierre/packages/highlights/src/langs/lisp.wat (Apache-2.0)
#+private
package highlights

// Each group's value is the `lisp_word_hl` result for its words. Words with a
// `*` or `!` cannot sit in the table and are matched directly: `let*`,
// `set!`. `declare` shares its hash features with `deftype` and stays out,
// as do `defconst` and `defrecord`, which share slot bits with `defsubst`
// and `defmethod` in every geometry that fits the range.
lisp_words := Keyword_Table{groups = {
	// definitions, next name is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "defun defmacro defmethod defgeneric define define-syntax define-macro defsubst"},
	// definitions, next name is a variable
	{TOKEN_KEYWORD_DECLARATION + 512, "defvar defparameter defconstant defcustom"},
	// definitions, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 768, "defstruct defclass deftype defpackage defgroup defprotocol"},
	// special forms and macros
	{TOKEN_KEYWORD,
		"if do go or and the cond case loop prog1 prog2 progn setq setf when block catch throw " +
		"unless return dolist dotimes declaim tagbody typecase function eval-when handler-case " +
		"handler-bind return-from in-package use-package ignore-errors unwind-protect " +
		"with-open-file with-slots syntax-rules let-values begin ecase etypecase assert error " +
		"check-type interactive condition-case save-excursion with-current-buffer require provide " +
		"import export quote ns fn defn def"},
	// constants
	{TOKEN_CONSTANT_BUILTIN, "nil true false"},
	// binding forms, keywords whose next list binds names (see `hl_lisp`)
	// parameter list
	{TOKEN_KEYWORD + 1024, "lambda multiple-value-bind destructuring-bind"},
	// let bindings
	{TOKEN_KEYWORD + 2048, "let letrec"},
	{TOKEN_KEYWORD + 3072, "flet labels"},
}}

@(init, private = "file")
lisp_words_init :: proc "contextless" () {
	keyword_table_init(&lisp_words)
}

lisp_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// Token in the low byte; bits 8-9 select the next-name capture:
// 1=function, 2=variable, 3=type; bits 10-11 the binding-list kind a
// binding form arms (see `hl_lisp`). -1 means an ordinary symbol.
lisp_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := rhs - lhs
	if n == 1 {
		// the table needs two bytes; `t` is the one-letter truth constant
		if byte_at(h, lhs) == 't' {
			return TOKEN_CONSTANT_BUILTIN
		}
		return NONE
	}
	g := keyword_value(h, &lisp_words, lhs, rhs)
	if i32(g) < 0 {
		// the wide loads stay inside the input slack; `let*` binds like `let`
		if n == 4 {
			if match_at(h, lhs, "let*") {
				return TOKEN_KEYWORD | 0x800
			}
			if match_at(h, lhs, "set!") {
				return TOKEN_KEYWORD
			}
		}
		if n == 7 && match_at(h, lhs, "declare") {
			return TOKEN_KEYWORD
		}
		return NONE
	}
	return g
}

// whether `c` ends a symbol: whitespace, parentheses, brackets, quotes,
// and the reader characters
lisp_is_delim :: proc(c: u32) -> bool {
	return in_set(c, {'\x00', '\t', '\n', '', '', '\r', ' ', '"', '\'', '(', ')', ',', ';', '[', ']', '`', '{', '}'})
}

// advance `h.ptr` over the symbol that starts at it
lisp_scan_symbol :: proc(h: ^Lexer) {
	for h.ptr < h.end {
		if lisp_is_delim(byte_at(h, h.ptr)) {
			break
		}
		h.ptr += 1
	}
}

// `dc`: bit 0 while active, bit 1 inside a string, list depth from bit 2;
// 1 waits for the datum. Returns the state at `h.end`, or 0 once the datum ends.
lisp_datum_comment :: proc(h: ^Lexer, lhs, dc: u32) -> u32 {
	dc := dc
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		if (dc & 2) != 0 {
			h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, false)
			if h.ptr >= h.end {
				break
			}
			if byte_at(h, h.ptr) == '\\' {
				h.ptr = utf8_span_end(h, h.ptr + 2, h.end)
				continue
			}
			h.ptr += 1
			dc &= ~u32(2)
			if dc != 1 {
				continue
			}
			dc = 0
			break
		}
		if c <= ' ' {
			h.ptr += 1
			continue
		}
		if c == ';' {
			scan_to_line_end(h)
			continue
		}
		if c == '"' {
			h.ptr += 1
			dc |= 2
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			if in_set(c, {'(', '[', '{'}) {
				h.ptr += 1
				dc += 4
				continue
			}
			if dc != 1 {
				h.ptr += 1
				dc -= 4
				if dc != 1 {
					continue
				}
			}
			dc = 0
			break
		}
		if in_set(c, {'\'', ',', '`'}) || c == '#' && lisp_byte(h, h.ptr + 1) == '(' {
			h.ptr += 1
			continue
		}
		if c == '#' && lisp_byte(h, h.ptr + 1) == '\\' {
			h.ptr = utf8_span_end(h, h.ptr + 3, h.end)
		}
		lisp_scan_symbol(h)
		if dc != 1 {
			continue
		}
		dc = 0
		break
	}
	emit(h, TOKEN_COMMENT, lhs, h.ptr)
	return dc
}

// whether `c` is an exponent marker: `e`, or Common Lisp's `s`, `f`, `d`,
// and `l` precision markers (`1.5d0`), in either case
lisp_is_exponent :: proc(c: u32) -> bool {
	return in_set(c, {'D', 'E', 'F', 'L', 'S', 'd', 'e', 'f', 'l', 's'})
}

// whether [lhs,rhs) is a number: an optional sign, digits with at most
// one point or slash, and an optional exponent
lisp_is_number :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	lhs := lhs
	digits: bool
	prev: u32
	c := byte_at(h, lhs)
	if c == '+' || c == '-' {
		lhs += 1
		c = byte_at(h, lhs)
	}
	// a number starts with a digit or a point, which rejects most symbols
	// at once (a byte at `rhs` is a delimiter)
	if !is_digit(c) && c != '.' {
		return false
	}
	for lhs < rhs {
		c = byte_at(h, lhs)
		if is_digit(c) {
			digits = true
		} else {
			// a sign inside the number only follows an exponent marker
			if c != '.' && c != '/' && !lisp_is_exponent(c) && (c != '+' && c != '-' || !lisp_is_exponent(prev)) {
				return false
			}
		}
		prev = c
		lhs += 1
	}
	return digits
}

// Binding lists: the names a parameter or binding list introduces are
// variables (or local functions), not calls, although each one may sit
// right after a `(`. The state is packed into one checkpointed value,
// `bl` in `hl_lisp`:
// bits 0-1  kind of the open list: 0 none, 1 parameter list (after a
// `defun` name, `lambda`, `destructuring-bind`), 2 `let`
// bindings, 3 `flet`/`labels` bindings
// bit 2     inside a flet binding's parameter list
// bits 3-4  elements seen in the current binding, saturating at 3
// bits 5-6  the kind armed for the next `(` while no list is open
// bit 7     right after `(`, where a symbol is the operator of the form
// (the helpers below drop it; `hl_lisp` rewrites it after each)
// bits 8-   bracket depth inside the open list
// One list is tracked at a time: a list opened inside it (a `lambda` in a
// `let` value) lexes as ordinary code.
// `bl` after an opening `(` or `[`: an armed kind opens its list; inside
// one, depth 2 starts a binding and a list at depth 3 is one of its
// elements - a flet binding's second element is its parameter list.
lisp_bind_open :: proc(bl: u32) -> u32 {
	kind := bl & 3
	if kind == 0 {
		kind = (bl >> 5) & 3
		return kind | 256 if kind != 0 else 0
	}
	depth := (bl >> 8) + 1
	if depth == 2 {
		return kind | 512
	}
	if depth == 3 {
		elem := (bl >> 3) & 3
		return (kind | 768) | ((4 if kind == 3 && elem == 1 else 0) | ((elem + 1 if elem < 3 else 3) << 3))
	}
	return (bl & 31) | (depth << 8)
}

// `bl` after a closing `)` or `]`: one level out, leaving a flet
// parameter list on the way back to its binding; a closer also drops an
// armed kind that never opened.
lisp_bind_close :: proc(bl: u32) -> u32 {
	if (bl & 3) == 0 {
		return 0
	}
	depth := (bl >> 8) - 1
	if depth == 0 {
		return 0
	}
	return (bl & (27 if depth == 2 else 31)) | (depth << 8)
}

// The token for a plain symbol at the current binding-list position, or
// -1 to classify it as usual: a variable for every symbol of a parameter
// list, each binding's name, and a flet binding's parameters; a function
// definition for a flet binding's name and a named let's name.
lisp_bind_name :: proc(bl: u32) -> u32 {
	kind := bl & 3
	if kind == 0 {
		return TOKEN_FUNCTION_DEFINITION if (bl & ~u32(128)) == 64 else NONE
	}
	depth := bl >> 8
	if depth == 1 {
		return TOKEN_VARIABLE
	}
	if depth == 2 && (bl & 24) == 0 {
		return TOKEN_FUNCTION_DEFINITION if kind == 3 else TOKEN_VARIABLE
	}
	if depth == 3 && (bl & 4) != 0 {
		return TOKEN_VARIABLE
	}
	return NONE
}

// `bl` after a symbol starting with `c`: inside a list, one more element of
// the current binding; outside, `arm` (when nonzero) arms the next `(`. An
// armed kind survives a `:qualifier` (`defmethod f :before (...)`) and a
// named let's name, and anything else drops it.
lisp_bind_step :: proc(bl, c, arm: u32) -> u32 {
	if (bl & 3) != 0 {
		if (bl >> 8) != 2 {
			return bl
		}
		return bl + 8 if (bl & 24) < 24 else bl
	}
	if arm != 0 {
		return arm << 5
	}
	return bl if c == ':' || (bl & ~u32(128)) == 64 else 0
}

// Saved when a chunk ends and loaded when the next one starts.
Lisp_Carry :: struct #packed {
	expect, bl, dc: u32,
}

// Saved when the main loop stops inside a long line.
Lisp_Locals :: struct #packed {
	expect, bl, dc: u32,
	stream_root: bool,
}

// `expect` is the pending next-name capture from a definition form (bit 2
// marks a `defun`-style definer, whose name is followed by a parameter
// list), and `bl` is the binding-list state described above, including
// the form-head bit; `dc` is the `lisp_datum_comment` state of a `#;` datum
// still open at a chunk end. All are checkpointed.
hl_lisp :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_COMMON_LISP)
	expect, bl, dc: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Lisp_Locals)^
		expect = saved.expect
		bl = saved.bl
		dc = saved.dc
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.lisp
			expect = saved.expect
			bl = saved.bl
			dc = saved.dc
		}
		if dc != 0 {
			dc = lisp_datum_comment(h, h.ptr, dc)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Lisp_Locals)^ = {expect = expect, bl = bl, dc = dc, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := lisp_byte(h, h.ptr + 1)
		if c == ';' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		// `#| ... |#` nests
		if c == '#' && c2 == '|' {
			lex_nested_block_comment(h, pack32("#|"), pack32("|#"), TOKEN_COMMENT)
			continue
		}
		if c == '"' {
			lex_string(h, '"', true, TOKEN_STRING)
			bl &= ~u32(128)
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			// a definition names the symbol after its head; a paren there
			// is an argument list or a `(name options)` spec, whose first
			// symbol is still the name
			if c != '(' && c != ')' {
				expect = 0
			}
			if c == ')' {
				expect = 0
			}
			// bits 0-1 and 5-6 (99): a list is open or armed; with neither,
			// both helpers leave the state empty
			if (bl & 99) != 0 {
				if c == '(' || c == '[' {
					bl = lisp_bind_open(bl)
				}
				if c == ')' || c == ']' {
					bl = lisp_bind_close(bl)
				}
			}
			// the symbol right after `(` is the operator of the form
			bl = (bl & ~u32(128)) | u32(c == '(') << 7
			continue
		}
		// reader macros: quote, quasiquote, unquote, and `#'`, `#(`, `#:sym`,
		// `#+feature`, `#\char`, `#x1F`, `#t`, `#rx"..."`, `#lang`
		if in_set(c, {'\'', ',', '`'}) {
			h.ptr += (2 if c == ',' && c2 == '@' else 1)
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			bl &= ~u32(128)
			continue
		}
		rhs: u32
		if c == '#' {
			h.ptr += 1
			if c2 == ';' {
				h.ptr = lhs + 2
				dc = lisp_datum_comment(h, lhs, 1)
				continue
			}
			if c2 == '\\' {
				// `#\a`, `#\Space`, `#\(`: one character or a name. A line
				// break right after `#\` stays out, so a streamed line
				// ends the same way.
				rhs = lhs + 2
				h.ptr = rhs
				if rhs < h.end && !is_newline(byte_at(h, rhs)) {
					h.ptr = utf8_span_end(h, rhs + 1, h.end)
					lisp_scan_symbol(h)
				}
				emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
				bl &= ~u32(128)
				continue
			}
			// Racket and Scheme booleans: `#t`, `#f`, `#true`, `#false`
			if c2 == 't' || c2 == 'f' {
				lisp_scan_symbol(h)
				rhs = h.ptr - lhs
				if rhs == 2 || rhs == 5 && match_at(h, lhs + 1, "true") ||
					rhs == 6 && match_at(h, lhs + 1, "fals") && byte_at(h, lhs + 5) == 'e' {
					emit(h, TOKEN_BOOLEAN, lhs, h.ptr)
					bl &= ~u32(128)
					continue
				}
				h.ptr = lhs + 1
			}
			// Racket keyword arguments `#:key`, Common Lisp uninterned `#:sym`
			if c2 == ':' {
				h.ptr = lhs + 2
				lisp_scan_symbol(h)
				emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
				bl &= ~u32(128)
				continue
			}
			// Racket regex literals `#rx"..."`, `#px"..."`, `#rx#"..."`
			if (c2 == 'r' || c2 == 'p') && lisp_byte(h, lhs + 2) == 'x' {
				rhs = lhs + 3
				if lisp_byte(h, rhs) == '#' {
					rhs += 1
				}
				if lisp_byte(h, rhs) == '"' {
					emit(h, TOKEN_STRING_REGEX, lhs, rhs)
					h.ptr = rhs
					lex_string(h, '"', true, TOKEN_STRING_REGEX)
					bl &= ~u32(128)
					continue
				}
			}
			// a Racket `#lang racket/base` line
			if lisp_byte(h, lhs + 5) == ' ' && match_at(h, lhs + 1, "lang") {
				scan_to_line_end(h)
				emit(h, TOKEN_PREPROC, lhs, h.ptr)
				bl &= ~u32(128)
				continue
			}
			if in_set(c2 | ' ', {'b', 'o', 'x'}) {
				h.ptr += 1
				lisp_scan_symbol(h)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				bl &= ~u32(128)
				continue
			}
			if c2 == '+' || c2 == '-' {
				h.ptr += 1
				lisp_scan_symbol(h)
				emit(h, TOKEN_PREPROC, lhs, h.ptr)
				bl &= ~u32(128)
				continue
			}
			if c2 == '\'' {
				h.ptr += 1
			}
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			bl &= ~u32(128)
			continue
		}
		// Emacs Lisp escaped character literals `?\(`, `?\\`: the escaped
		// byte is data, never a bracket, and a line break is never taken.
		// A plain `?a` stays a symbol, as Common Lisp's `?x` variables are.
		if c == '?' && c2 == '\\' {
			if lisp_byte(h, h.ptr + 2) > '\r' {
				h.ptr = utf8_span_end(h, h.ptr + 3, h.end)
				emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
				bl &= ~u32(128)
				continue
			}
		}
		// a symbol: keyword, number, definition name, operator, or plain
		arm: u32 = 0
		if c == '|' {
			rhs = scan_find_special(h, lhs + 1, h.end, '|', false, true)
			if lisp_byte(h, rhs) == '|' {
				h.ptr = rhs + 1
				c = 'a'
			}
		}
		lisp_scan_symbol(h)
		if h.ptr == lhs {
			h.ptr += 1
		}
		rhs = h.ptr
		hl: u32
		if c == ':' {
			hl = TOKEN_STRING_SPECIAL_SYMBOL
		} else if lisp_is_number(h, lhs, rhs) {
			hl = TOKEN_NUMBER
		} else if c == '&' {
			hl = TOKEN_KEYWORD
		} else {
			kind := lisp_word_hl(h, lhs, rhs)
			if i32(kind) >= 0 {
				hl = kind & 255
				if (bl & 128) != 0 {
					expect = (kind >> 8) & 3
					// `defun`-style definers, unlike Scheme's
					// `define`, take a parameter list after the name
					if expect == 1 {
						if byte_at(h, lhs + 3) != 'i' {
							expect = 5
						} else {
							// bit 3: a bare name after `define` is a variable
							if rhs - lhs == 6 {
								expect = 9
							}
						}
					}
					arm = kind >> 10
				}
			} else {
				// a name a binding list introduces comes first
				hl = NONE
				if (bl & 99) != 0 {
					hl = lisp_bind_name(bl)
				}
				if i32(hl) < 0 {
					if expect != 0 {
						hl = TOKEN_FUNCTION_DEFINITION if (expect & 3) == 1 else (TOKEN_VARIABLE if (expect & 3) == 2 else TOKEN_TYPE)
						if (expect & 8) != 0 && (bl & 128) == 0 {
							hl = TOKEN_VARIABLE
						}
						if (expect & 4) != 0 && (bl & 128) == 0 {
							arm = 1
						}
						expect = 0
					} else if (bl & 128) != 0 {
						hl = TOKEN_FUNCTION
					} else {
						// `*special*` and `+constant+` by convention
						if rhs - lhs > 2 && c == byte_at(h, rhs - 1) && (c == '*' || c == '+') {
							hl = TOKEN_VARIABLE_SPECIAL if c == '*' else TOKEN_CONSTANT
						} else if is_ident_start(c) {
							hl = TOKEN_TYPE if is_upper(c) else TOKEN_VARIABLE
						} else {
							hl = TOKEN_OPERATOR
						}
					}
				}
			}
		}
		emit(h, hl, lhs, rhs)
		bl &= ~u32(128)
		if (bl & 99) != 0 || arm != 0 {
			bl = lisp_bind_step(bl, c, arm)
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.lisp, Lisp_Carry{expect = expect, bl = bl, dc = dc})
		h.stream_depth = false
	}
}
