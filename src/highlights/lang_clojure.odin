// Ported from pierre/packages/highlights/src/langs/clojure.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `clj_word_hl`. The high byte of a
// declaration value names what the next symbol is: 1 a function, 2 a
// variable, 3 a type, 4 a namespace. `defonce`, `declare`, `defrecord`,
// `if-let`, and `when-let` share hash features with table words and are
// matched directly; `refer` is left out for the same reason.
clojure_words := Keyword_Table{groups = {
	// 1: the next symbol is a function
	{TOKEN_KEYWORD_DECLARATION + 256, "defn defn- defmacro defmulti defmethod definline"},
	// 2: a variable
	{TOKEN_KEYWORD_DECLARATION + 512, "def"},
	// 3: a type
	{TOKEN_KEYWORD_DECLARATION + 768, "deftype defprotocol definterface defstruct"},
	// 4: a namespace
	{TOKEN_KEYWORD_DECLARATION + 1024, "ns in-ns"},
	// 5: control flow
	{TOKEN_KEYWORD_CONTROL,
		"if if-not if-some when when-not when-some when-first cond condp case loop recur for doseq " +
		"dotimes while try catch finally throw do"},
	// 6: special forms and core macros
	{TOKEN_KEYWORD, "fn let letfn binding import require use set! var quote new doto comment"},
	// 7: word operators
	{TOKEN_KEYWORD_OPERATOR, "and or not"},
	// 8: booleans
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "nil"},
}}

@(init, private = "file")
clojure_words_init :: proc "contextless" () {
	keyword_table_init(&clojure_words)
}

// Token in the low byte and the next-symbol capture in the high byte,
// or -1 for an ordinary symbol. The direct matches read eight bytes,
// which stay inside the input slack.
clj_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	n := rhs - lhs
	v := keyword_value(h, &clojure_words, lhs, rhs)
	if i32(v) >= 0 {
		return v
	}
	if n == 6 {
		if match_at(h, lhs, "if-let") {
			return TOKEN_KEYWORD_CONTROL
		}
	}
	if n == 7 {
		v = NONE
		if match_at(h, lhs, "defonce") {
			v = TOKEN_KEYWORD_DECLARATION | 512
		}
		if match_at(h, lhs, "declare") {
			v = TOKEN_KEYWORD_DECLARATION | 256
		}
		return v
	}
	if n == 8 {
		if match_at(h, lhs, "when-let") {
			return TOKEN_KEYWORD_CONTROL
		}
	}
	if n == 9 {
		if match_at(h, lhs, "defrecor") && byte_at(h, lhs + 8) == 'd' {
			return TOKEN_KEYWORD_DECLARATION | 768
		}
	}
	return NONE
}

// whether `c` ends a symbol: whitespace, brackets, quotes, and the reader
// characters that never join a name
clj_is_delim :: proc(c: u32) -> bool {
	return in_set(c,
		{'\x00', '\t', '\n', '', '', '\r', ' ', '"', '(', ')', ',', ';', '@', '[', '\\', ']', '^', '`', '{', '}', '~'})
}

// advance `h.ptr` over the symbol that starts at it
clj_scan_symbol :: proc(h: ^Lexer) {
	for h.ptr < h.end {
		if clj_is_delim(byte_at(h, h.ptr)) {
			break
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
	}
}

// The offset of the first `b` strictly inside the symbol [lhs,rhs), or 0
// when there is none: with `/` it splits a namespace-qualified symbol (a
// `/` alone or at either end is part of an ordinary symbol), and with `.`
// it marks the shape of a namespace name.
clj_find_inside :: proc(h: ^Lexer, lhs, rhs, b: u32) -> u32 {
	p := lhs + 1
	for p + 1 < rhs {
		if byte_at(h, p) == b {
			return p - lhs
		}
		p += 1
	}
	return 0
}

// Saved when a chunk ends and loaded when the next one starts.
Clojure_Carry :: struct #packed {
	expect: u32,
	head: bool,
}

// Saved when the main loop stops inside a long line.
Clojure_Locals :: struct #packed {
	expect: u32,
	head, stream_root: bool,
}

// `expect` is the pending next-symbol capture from a definition form in
// its low three bits, and above them the bracket depth inside `^{...}`
// metadata, which leaves the capture pending (the capture is only
// written at depth zero). `head` is 1 right after `(`, where the symbol is
// the operator of the form. Both are checkpointed.
hl_clojure :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CLOJURE)
	expect: u32
	head, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Clojure_Locals)^
		expect = saved.expect
		head = saved.head
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.clojure
			expect = saved.expect
			head = saved.head
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Clojure_Locals)^ = {expect = expect, head = head, stream_root = stream_root}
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
		c2 := byte_in_range(h, h.ptr + 1)
		if c == ';' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '"' {
			lex_string(h, '"', true, TOKEN_STRING)
			head = false
			continue
		}
		// `\a`, `\newline`, `é`: a character literal
		if c == '\\' && c2 > ' ' {
			h.ptr = utf8_span_end(h, h.ptr + 2, h.end)
			clj_scan_symbol(h)
			emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
			head = false
			continue
		}
		// `:kw`, `::kw`, `:ns/kw`
		if c == ':' && !clj_is_delim(c2) {
			h.ptr += 1
			clj_scan_symbol(h)
			emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
			head = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			head = c == '('
			// inside `^{...}` metadata only the nesting is tracked, so a
			// definition name after the map is still pending
			if expect >= 8 {
				expect += (8 if in_set(c, {'(', '[', '{'}) else ~u32(7))
				continue
			}
			// a definition names the symbol after its head; any bracket
			// other than that `(` ends the capture
			if c != '(' {
				expect = 0
			}
			continue
		}
		// `^{...}` metadata map, as in `(defn ^{:private true} name ...)`
		if c == '^' && c2 == '{' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs + 1, h.ptr)
			expect += 8
			continue
		}
		// reader macros: quote, syntax-quote, unquote, deref, metadata
		if in_set(c, {'\'', '@', '^', '`', '~'}) {
			h.ptr += (2 if c == '~' && c2 == '@' else 1)
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			continue
		}
		if c == '#' {
			// `#"regex"`
			if c2 == '"' {
				h.ptr += 1
				emit(h, TOKEN_STRING_REGEX, lhs, h.ptr)
				lex_string(h, '"', true, TOKEN_STRING_REGEX)
				head = false
				continue
			}
			// `#!` shebang line
			if c2 == '!' {
				lex_line_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			// `##Inf`, `##NaN`
			if c2 == '#' {
				h.ptr += 2
				clj_scan_symbol(h)
				emit(h, TOKEN_CONSTANT_BUILTIN, lhs, h.ptr)
				head = false
				continue
			}
			// `#:ns{...}` and `#::{...}` namespaced maps
			if c2 == ':' {
				h.ptr += 1
				clj_scan_symbol(h)
				emit(h, TOKEN_STRING_SPECIAL_SYMBOL, lhs, h.ptr)
				continue
			}
			// `#(`, `#{`, `#'`, `#_`, `#?`, `#?@`
			if in_set(c2, {'\'', '?', '_'}) {
				h.ptr += 2
				if c2 == '?' && byte_in_range(h, h.ptr) == '@' {
					h.ptr += 1
				}
				emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
				continue
			}
			// `#inst "..."`, `#uuid "..."` tagged literals
			if is_letter(c2) || c2 == '_' || c2 >= 128 {
				h.ptr += 1
				clj_scan_symbol(h)
				emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
				head = false
				continue
			}
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			continue
		}
		// `,` is whitespace to the reader
		if c == ',' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		// a symbol: number, keyword, definition name, operator, or plain
		clj_scan_symbol(h)
		if h.ptr == lhs {
			h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		}
		rhs := h.ptr
		// a symbol starting with a digit, or a sign and a digit, is a number
		if is_digit(c) || (c == '+' || c == '-') && is_digit(c2) {
			emit(h, TOKEN_NUMBER, lhs, rhs)
			head = false
			continue
		}
		// `%`, `%1`, `%&` inside `#(...)`
		if c == '%' {
			emit(h, TOKEN_VARIABLE_SPECIAL, lhs, rhs)
			head = false
			continue
		}
		// `&` rest parameters
		if c == '&' && rhs - lhs == 1 {
			emit(h, TOKEN_KEYWORD, lhs, rhs)
			head = false
			continue
		}
		// `.method` and `.-field` interop
		if c == '.' && rhs - lhs > 1 {
			emit(h, TOKEN_PROPERTY if c2 == '-' else TOKEN_FUNCTION_METHOD, lhs, rhs)
			head = false
			continue
		}
		kind := clj_word_hl(h, lhs, rhs)
		hl: u32
		if i32(kind) >= 0 {
			hl = kind & 255
			if head && expect < 8 {
				expect = kind >> 8
			}
			emit(h, hl, lhs, rhs)
			head = false
			continue
		}
		if expect - 1 <= 6 {
			hl = TOKEN_FUNCTION_DEFINITION
			if expect == 2 {
				hl = TOKEN_VARIABLE
			}
			if expect == 3 {
				hl = TOKEN_TYPE
			}
			if expect == 4 {
				hl = TOKEN_NAMESPACE
			}
			expect = 0
			emit(h, hl, lhs, rhs)
			head = false
			continue
		}
		// `ns/name`: the namespace or class, the slash, then the name
		q := clj_find_inside(h, lhs, rhs, '/')
		if q != 0 {
			q = lhs + q
			emit(h, TOKEN_TYPE if is_upper(c) else TOKEN_NAMESPACE, lhs, q)
			emit(h, TOKEN_PUNCTUATION_DELIMITER, q, q + 1)
			lhs = q + 1
			c = byte_at(h, lhs)
		}
		// `Foo` and `Foo.` name classes wherever they stand; a dotted
		// lowercase symbol such as `clojure.string` names a namespace
		if is_upper(c) {
			hl = TOKEN_TYPE
		} else {
			kind = u32(is_ident_start(c))
			if (clj_find_inside(h, lhs, rhs, '.') if kind != 0 else 0) != 0 {
				hl = TOKEN_NAMESPACE
			} else if head {
				hl = TOKEN_FUNCTION
			} else {
				// `*dynamic*` by convention
				if c == '*' && rhs - lhs > 2 && byte_at(h, rhs - 1) == '*' {
					hl = TOKEN_VARIABLE_SPECIAL
				} else {
					hl = TOKEN_VARIABLE if kind != 0 else TOKEN_OPERATOR
				}
			}
		}
		emit(h, hl, lhs, rhs)
		head = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.clojure, Clojure_Carry{expect = expect, head = head})
		h.stream_depth = false
	}
}
