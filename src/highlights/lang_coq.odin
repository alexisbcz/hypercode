// Ported from pierre/packages/highlights/src/langs/coq.wat (Apache-2.0)
#+private
package highlights

// The high byte primes the next name: 1 a function definition, 2 a type
// and then its constructors, 3 a namespace, 4 namespaces until the
// sentence ends. Other vernacular commands are found by shape: a
// capitalized word that starts a sentence.
coq_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256,
		"Theorem Lemma Definition Fixpoint CoFixpoint Function Example Corollary Fact Remark " +
		"Proposition Instance Let Ltac"},
	{TOKEN_KEYWORD_DECLARATION + 512, "Inductive CoInductive Record Structure Class Variant"},
	{TOKEN_KEYWORD_IMPORT + 768, "Module Section End"},
	{TOKEN_KEYWORD_IMPORT + 1024, "Require Import Export From"},
	{TOKEN_KEYWORD, "Scope Implicit Arguments Proof as struct where at using"},
	{TOKEN_KEYWORD_CONTROL,
		"forall exists fun match with end let in if then else return fix by intros intro apply " +
		"eapply rewrite simpl reflexivity induction destruct auto eauto trivial exact split lia " +
		"ring assumption constructor discriminate congruence unfold subst symmetry specialize " +
		"generalize clear pose set assert left right exfalso contradiction tauto easy now try " +
		"repeat first solve do case remember f_equal cbn refine change admit"},
	{TOKEN_TYPE_BUILTIN, "Type Prop Set nat bool list option"},
	{TOKEN_CONSTANT_BUILTIN, "True False None Some nil"},
	{TOKEN_BOOLEAN, "true false"},
}}

@(init, private = "file")
coq_words_init :: proc "contextless" () {
	keyword_table_init(&coq_words)
}

// Match the tactics whose first-two/last/length hashes collide with
// `induction` and `repeat` in the shared perfect hash.
coq_word_kind :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	w := load64(h, lhs)
	if rhs - lhs == 9 && byte_at(h, lhs + 8) == 'n' && (w == pack64("inversio") || w == pack64("injectio") ||
		w == pack64("intuitio")) {
		return TOKEN_KEYWORD_CONTROL
	}
	if rhs - lhs == 6 && (w & 0xffffffffffff) == pack64("revert") {
		return TOKEN_KEYWORD_CONTROL
	}
	return keyword_value(h, &coq_words, lhs, rhs)
}

// `s` is the depth times 4, plus 2 for a doc comment and 1 inside a string;
// returns it at `h.end`, or 0 once the comment closes.
coq_comment :: proc(h: ^Lexer, s: u32) -> u32 {
	s := s
	for {
		if (s & 1) != 0 {
			h.ptr = lex_find_byte(h, h.ptr, '"')
			if h.ptr >= h.end {
				break
			}
			h.ptr += 1
			s = s ~ 1
			continue
		}
		// wide loads may read the input slack past `h.end`
		for h.ptr < h.end {
			w := load128(h, h.ptr)
			w1 := load128(h, h.ptr + 1)
			mask := bitmask(vec_or(vec_or(vec_and(vec_eq(w, splat('(')), vec_eq(w1, splat('*'))), vec_and(vec_eq(w, splat('*')), vec_eq(w1, splat(')')))),
				vec_eq(w, splat('"'))))
			if mask != 0 {
				h.ptr += trailing_zeros(mask)
				break
			}
			h.ptr += 16
		}
		if h.ptr >= h.end {
			h.ptr = h.end
			break
		}
		c := byte_at(h, h.ptr)
		if c == '"' {
			h.ptr += 1
			s |= 1
			continue
		}
		// a pair whose second byte is at or past `h.end` lies in the slack
		if h.ptr + 1 >= h.end {
			h.ptr = h.end
			break
		}
		h.ptr += 2
		s += (4 if c == '(' else ~u32(3))
		if s >= 4 {
			continue
		}
		s = 0
		break
	}
	return s
}

// Saved when a chunk ends and loaded when the next one starts.
Coq_Carry :: struct #packed {
	expect, mid, open: u32,
	attr: bool,
}

// Saved when the main loop stops inside a long line.
Coq_Locals :: struct #packed {
	expect, mid, open: u32,
	attr, stream_root: bool,
}

// `expect` is the pending name: 1 a function definition, 2 a type, 3 a
// namespace, 4 namespaces until the sentence ends (`Require Import`), 6
// inside an inductive or record body, 7 a constructor after `:=` or `|`
// there. `mid` is 0 at a sentence start, where a capitalized word is a
// vernacular command, 2 inside the command's leading words (`Hint
// Resolve`, `Local Open Scope`), and 1 elsewhere. `attr` is 1 inside
// `#[...]`; `open` is the `coq_comment` state of a comment open across a
// chunk boundary. All are checkpointed.
hl_coq :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_COQ)
	lhs, hl, expect, mid: u32
	attr: bool
	open: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Coq_Locals)^
		expect = saved.expect
		mid = saved.mid
		attr = saved.attr
		open = saved.open
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.coq
			expect = saved.expect
			mid = saved.mid
			attr = saved.attr
			open = saved.open
		}
		if open != 0 {
			lhs = h.ptr
			hl = TOKEN_COMMENT_DOC if (open & 2) != 0 else TOKEN_COMMENT
			open = coq_comment(h, open)
			emit(h, hl, lhs, h.ptr)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Coq_Locals)^ = {expect = expect, mid = mid, attr = attr, open = open,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		kind: u32
		// `(* ... *)` nests; `(** ... *)` documents
		if c == '(' && c2 == '*' {
			kind = u32(byte_in_range(h, lhs + 2) == '*' && byte_in_range(h, lhs + 3) != ')')
			h.ptr = lhs + 2
			open = coq_comment(h, 4 | (kind << 1))
			emit(h, TOKEN_COMMENT_DOC if kind != 0 else TOKEN_COMMENT, lhs, h.ptr)
			continue
		}
		// a doubled `""` escapes a quote: two adjacent strings
		if c == '"' {
			lex_raw_string(h, '"', true, TOKEN_STRING)
			mid = 1
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			mid = 1
			continue
		}
		rhs: u32
		// names continue with primes (`n'`); a 0xe2 lead byte starts a
		// notation such as `→` or `∀`
		if is_ident_start(c) && c != '$' && c != 0xe2 {
			scan_ident_run(h, '\'')
			rhs = h.ptr
			kind = coq_word_kind(h, lhs, rhs)
			cap_ := is_upper(c)
			hl = TOKEN_VARIABLE
			classified: {
				// a branch that leaves `mid1` also sets `mid` to 1
				mid1: {
					if attr {
						hl = TOKEN_ATTRIBUTE
						break classified
					}
					if i32(kind) > 255 {
						hl = kind & 255
						expect = kind >> 8
						break mid1
					}
					if expect - 1 <= 2 {
						hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else (TOKEN_TYPE if expect == 2 else TOKEN_NAMESPACE)
						expect = 6 if expect == 2 else 0
						break mid1
					}
					if expect == 7 {
						hl = TOKEN_CONSTRUCTOR
						expect = 6
						break mid1
					}
					if mid == 0 && cap_ {
						hl = TOKEN_KEYWORD
						mid = 2
						break classified
					}
					if expect == 4 {
						hl = TOKEN_NAMESPACE
						break classified
					}
					if i32(kind) >= 0 {
						hl = kind
						break mid1
					}
					// `Hint Resolve x`: a capitalized word between a command and
					// another word belongs to the command
					if mid == 2 && cap_ && rhs - lhs > 1 &&
						is_ident_start(byte_in_range(h, lex_skip_space_at(h, rhs))) {
						hl = TOKEN_KEYWORD
						break classified
					}
					if byte_in_range(h, rhs) == '.' && is_ident_start(byte_in_range(h, rhs + 1)) {
						hl = TOKEN_NAMESPACE
					}
				}
				mid = 1
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		// a `.` before a blank or the end closes the sentence
		if c == '.' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			mid = 1
			if c2 == 0 || is_space(c2) {
				mid = 0
				expect = 0
			}
			continue
		}
		if c == '#' && c2 == '[' {
			h.ptr = lhs + 2
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			attr = true
			continue
		}
		if attr && c == ']' {
			h.ptr = lhs + 1
			emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
			attr = false
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		hl = TOKEN_OPERATOR
		kind = 0
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if c == ',' || c == ';' {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'!', '$', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '\\', '^', '|', '~'}) ||
			c == '@' {
			for h.ptr < h.end {
				c2 = byte_at(h, h.ptr)
				if !in_set(c2, {'!', '$', '%', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '\\', '^', '|', '~'}) &&
					c2 != '@' {
					break
				}
				h.ptr += 1
			}
			rhs = h.ptr - lhs
			if rhs == 1 && c == ':' {
				hl = TOKEN_PUNCTUATION_DELIMITER
			}
			// proof bullets start a sentence
			if mid == 0 && in_set(c, {'*', '+', '-', '|'}) {
				hl = TOKEN_PUNCTUATION_LIST_MARKER
			}
			// `:=` and `|` precede a constructor
			kind = u32(rhs == 1 && c == '|' || rhs == 2 && match_at(h, lhs, ":="))
		}
		if expect >= 6 {
			expect = kind + 6
		}
		if expect - 1 <= 2 {
			expect = 0
		}
		// bullets and focus braces keep the sentence start
		if mid != 0 || hl != TOKEN_PUNCTUATION_LIST_MARKER && c != '{' && c != '}' {
			mid = 1
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.coq, Coq_Carry{expect = expect, mid = mid, attr = attr, open = open})
		h.stream_depth = false
	}
}
