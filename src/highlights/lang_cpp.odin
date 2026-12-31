// Ported from pierre/packages/highlights/src/langs/cpp.wat (Apache-2.0)
#+private
package highlights

// group order is the dispatch order in `cpp_word_hl` below
cpp_words := Keyword_Table{groups = {
	// 1: control - `continue` lives in `cpp_word_hl` instead
	{TOKEN_KEYWORD_CONTROL,
		"if do for try else case goto while break catch throw switch return default co_await " +
		"co_yield co_return"},
	// 2: declaration, next name is a class type
	{TOKEN_KEYWORD_DECLARATION + 256, "class union struct"},
	// 3: declaration, next name is a type
	{TOKEN_KEYWORD_DECLARATION + 512, "enum using typedef concept"},
	// 4: declaration, next name is a namespace
	{TOKEN_KEYWORD_DECLARATION + 768, "namespace"},
	// 5: declaration
	{TOKEN_KEYWORD_DECLARATION, "extern inline static register template"},
	// 6: modules
	{TOKEN_KEYWORD_IMPORT, "import module export"},
	// 7: primitive types - `char32_t` lives in `cpp_word_hl` instead
	{TOKEN_TYPE_BUILTIN, "int auto bool char long void float short double signed char8_t wchar_t char16_t unsigned"},
	// 8: booleans
	{TOKEN_BOOLEAN, "true false"},
	// 9: built-in constant
	{TOKEN_CONSTANT_BUILTIN, "nullptr"},
	// 10: special variable
	{TOKEN_VARIABLE_SPECIAL, "this"},
	// 11: alternative operator spellings
	{TOKEN_OPERATOR, "or and not xor bitor compl or_eq and_eq bitand not_eq xor_eq"},
	// 12: remaining keywords, including casts and specifiers
	{TOKEN_KEYWORD,
		"asm new const final delete friend public sizeof typeid alignas alignof mutable private " +
		"virtual decltype explicit noexcept operator override requires typename volatile consteval " +
		"constexpr constinit protected const_cast static_cast dynamic_cast thread_local " +
		"static_assert reinterpret_cast"},
}}

@(init, private = "file")
cpp_words_init :: proc "contextless" () {
	keyword_table_init(&cpp_words)
}

cuda_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD, "__global__ __host__ __constant__ __managed__ __forceinline__ __launch_bounds__ __align__"},
	{TOKEN_VARIABLE_SPECIAL, "threadIdx blockIdx blockDim gridDim warpSize"},
	{TOKEN_TYPE_BUILTIN, "dim3 uint3 int2 int3 int4 float2 float3 float4 double2 cudaError_t cudaStream_t"},
	{TOKEN_FUNCTION,
		"__syncthreads __syncwarp __threadfence __threadfence_block __threadfence_system " +
		"__shfl_sync atomicAdd atomicCAS"},
}}

@(init, private = "file")
cuda_words_init :: proc "contextless" () {
	keyword_table_init(&cuda_words)
}

// A bounded byte read for prefix and operator lookahead.
cpp_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

cpp_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '#', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'})
}

// C++ numeric preprocessing token: radix digits, digit separators,
// exponents and user-defined/type suffixes stay in one allocation-free run.
cpp_scan_number :: proc(h: ^Lexer) {
	prev: u32
	dot: bool
	for h.ptr < h.end {
		c := byte_at(h, h.ptr)
		take: {
			if is_ident_continue(c) {
				break take
			}
			if c == '\'' {
				break take
			}
			if c == '.' && !dot {
				dot = true
				break take
			}
			if c != '+' && c != '-' || (prev | 32) != 'e' && (prev | 32) != 'p' {
				break
			}
		}
		prev = c
		h.ptr += 1
	}
}

// Return quote-offset+1 in the low byte and bit 8 for a raw literal.
// Zero means the bytes begin an ordinary identifier instead.
// `c`, `n`, and `c3` are the bounded bytes at `p`, `p`+1, and `p`+2.
cpp_string_kind :: proc(h: ^Lexer, p, c, n, c3: u32) -> u32 {
	if c == '"' || c == '\'' {
		return 1
	}
	if c == 'R' && n == 34 {
		return 258
	}
	if c == 'u' && n == '8' {
		if c3 == '"' || c3 == '\'' {
			return 3
		}
		if c3 == 'R' && cpp_byte(h, p + 3) == '"' {
			return 260
		}
		return 0
	}
	if in_set(c, {'L', 'U', 'u'}) && (n == 34 || n == 39 || n == 'R' && c3 == '"') {
		return 259 if n == 'R' else 2
	}
	return 0
}

// Emit a prefixed ordinary or raw literal. Ordinary strings use a 16-byte
// scan and split C++ escape forms; raw strings hop to each `)` candidate
// with SIMD and verify their exact, at-most-16-byte delimiter. Returns the
// quote byte when the chunk ended inside an ordinary literal right after an
// escaped line break, so the caller can resume it in the next chunk, and
// 0 otherwise.
cpp_string :: proc(h: ^Lexer, lhs, kind: u32) -> u32 {
	q: u32
	quote := lhs + ((kind & 255) - 1)
	ordinary: {
		if (kind & 256) != 0 {
			// Read the raw delimiter up to its opening `(`.
			d := quote + 1
			p := d
			for {
				if p >= h.end {
					break ordinary
				}
				c := byte_at(h, p)
				if c == '(' {
					break
				}
				if c <= ' ' || c == ')' || c == '\\' || p - d >= 16 {
					break ordinary
				}
				p += 1
			}
			dlen := p - d
			h.ptr = p + 1
			for {
				q = lex_find_byte(h, h.ptr, ')')
				h.ptr = q
				if q >= h.end {
					break
				}
				if q + dlen + 2 <= h.end {
					match_ := true
					k: u32 = 0
					for k < dlen {
						if byte_at(h, q + 1 + k) != byte_at(h, d + k) {
							match_ = false
							break
						}
						k += 1
					}
					if match_ && byte_at(h, q + dlen + 1) == '"' {
						h.ptr = q + dlen + 2
						if is_ident_start(cpp_byte(h, h.ptr)) {
							lex_scan_ident(h)
						}
						emit(h, TOKEN_STRING, lhs, h.ptr)
						return 0
					}
				}
				h.ptr = q + 1
			}
			emit(h, TOKEN_STRING, lhs, h.ptr)
			if h.ptr == h.end {
				store8(h, DELIMITER, ')')
				copy_bytes(h, DELIMITER + 1, d, dlen)
				store8(h, DELIMITER + 1 + dlen, 34)
				stream_set_fixed(h, DELIMITER, dlen + 2, TOKEN_STRING)
			}
			return 0
		}
	}
	// An invalid raw prefix falls back to an ordinary quoted literal. This is
	// lenient, bounded, and still colors its leading R/u8R prefix as string.
	q = byte_at(h, quote)
	h.ptr = quote + 1
	return q if lex_c_string_body(h, q, TOKEN_NUMBER if q == '\'' else TOKEN_STRING, lhs, true) == 2 else 0
}

// Advance `h.ptr` over the rest of a directive's logical line: physical lines
// joined by a backslash before the line break. `lhs` bounds the byte-before
// read. Returns 1 when the scan stopped at `h.end` right after such a join,
// so the next streaming chunk still belongs to the directive (3 inside a
// `//` comment), and 2 with `h.ptr` at a `/*` that a physical line leaves open.
// `cmt` is 2 inside a spliced `//` comment, where `/*` opens nothing.
cpp_directive_scan :: proc(h: ^Lexer, lhs, cmt: u32) -> u32 {
	cmt := cmt
	joined: u32
	for {
		line := h.ptr
		scan_to_line_end(h)
		if cmt == 0 {
			cmt = c_directive_comment(h, line)
			if cmt == 1 {
				return 2
			}
		}
		if h.ptr >= h.end {
			return u32(h.ptr == joined) * (cmt + 1)
		}
		if h.ptr == lhs || byte_at(h, h.ptr - 1) != '\\' {
			break
		}
		h.ptr += u32(byte_at(h, h.ptr) == '\r')
		h.ptr += u32(cpp_byte(h, h.ptr) == '\n')
		joined = h.ptr
	}
	return 0
}

// `state`: 0 after the `#` at `lhs`, else the `cont_directive` a chunk resumes. Returns the new one.
cpp_directive :: proc(h: ^Lexer, lhs, state: u32) -> u32 {
	lhs := lhs
	if state >= 256 {
		return c_line_comment(h, lhs, state & 255, false)
	}
	cont := cpp_directive_scan(h, lhs, state & 2)
	if state == 0 {
		p := scan_find_special(h, lhs, h.ptr, '\n', false, false)
		p = p + 1 if p < h.ptr else h.ptr
		if lex_emit_include_directive(h, lhs, p) {
			lhs = p
		}
	}
	emit(h, TOKEN_PREPROC, lhs, h.ptr)
	if cont == 2 {
		cont = 0
		lex_block_comment(h, 2, TOKEN_COMMENT)
	}
	return cont
}

// Token in the low byte; the high byte selects the next-name capture:
// 1=type.class, 2=type, 3=namespace. -1 means an ordinary identifier.
// `continue` and `char32_t` hash identically to `alignof` and `char16_t` in
// every bit the table can use - first two bytes, last byte, and length - so
// each takes one exact eight-byte compare here instead. Input sentinel slack
// keeps the unaligned i64 loads safe.
cpp_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	if rhs - lhs == 8 {
		if match_at(h, lhs, "continue") {
			return TOKEN_KEYWORD_CONTROL
		}
		if match_at(h, lhs, "char32_t") {
			return TOKEN_TYPE_BUILTIN
		}
	}
	return keyword_value(h, &cpp_words, lhs, rhs)
}

hl_cpp :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CPP)
	hl_cpp_impl(h, false)
}

// Saved when a chunk ends and loaded when the next one starts.
Cpp_Impl_Carry :: struct #packed {
	mid_line: bool,
	expect_type, member, str_cont, cont_directive: u32,
}

// Saved when the main loop stops inside a long line.
Cpp_Impl_Locals :: struct #packed {
	cuda, mid_line, stream_root: bool,
	expect_type, member, str_cont, cont_directive: u32,
}

hl_cpp_impl :: proc(h: ^Lexer, cuda: bool) {
	cuda := cuda
	// 1 once a token sits on the current physical line: a `#` opens a
	// directive only while it is 0. Zero at a fresh start and checkpointed
	// between chunks, so a resumed line keeps its position.
	mid_line: bool
	expect_type: u32
	// 1 after ./->, 2 after ::
	member: u32
	// the quote byte of an ordinary literal the previous chunk left open at
	// an escaped line break, or 0
	str_cont: u32
	// 1 when the previous chunk ended inside a backslash-continued directive,
	// 256 + the token of a `//` comment that splices in the next line
	cont_directive: u32
	stream_root, value2: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Cpp_Impl_Locals)^
		cuda = saved.cuda
		mid_line = saved.mid_line
		expect_type = saved.expect_type
		member = saved.member
		str_cont = saved.str_cont
		cont_directive = saved.cont_directive
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.cpp_impl
			mid_line = saved.mid_line
			expect_type = saved.expect_type
			member = saved.member
			str_cont = saved.str_cont
			cont_directive = saved.cont_directive
		}
		// Resume a construct left open at an escaped line break: the literal
		// continues with C++ escape rules, or the directive owns this line too.
		if str_cont != 0 {
			str_cont = str_cont if lex_c_string_body(h, str_cont, TOKEN_NUMBER if str_cont == 39 else TOKEN_STRING,
				h.ptr, true) == 2 else 0
		}
		if cont_directive != 0 {
			cont_directive = cpp_directive(h, h.ptr, cont_directive)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Cpp_Impl_Locals)^ = {cuda = cuda, mid_line = mid_line, expect_type = expect_type,
				member = member, str_cont = str_cont, cont_directive = cont_directive, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// Whitespace remains a gap; a physical newline inside it puts the
		// next token at a line start. The search stops at `h.ptr` so a long
		// line is scanned once, not once per token.
		gap := h.ptr
		scan_whitespace(h)
		if scan_find_special(h, gap, h.ptr, '\n', false, true) < h.ptr {
			mid_line = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := cpp_byte(h, h.ptr + 1)
		c3 := cpp_byte(h, h.ptr + 2)
		// shared tails: `tail_type` also clears `expect_type`, `tail0` also
		// clears `member`, and every tail sets `mid_line`
		tail: {
			tail0: {
				tail_type: {
					// comments, including Doxygen-style documentation comments
					if c == '/' && c2 == '/' {
						cont_directive = c_line_comment_from(h, TOKEN_COMMENT_DOC if c3 == '/' ||
							c3 == '!' else TOKEN_COMMENT)
						continue
					}
					if c == '/' && c2 == '*' {
						lex_block_comment(h, 2, TOKEN_COMMENT_DOC if c3 == '!' ||
							c3 == '*' && cpp_byte(h, lhs + 3) != '/' else TOKEN_COMMENT)
						continue
					}
					// A directive owns its logical line, including escaped newlines.
					if !mid_line && c == '#' {
						h.ptr += 1
						cont_directive = cpp_directive(h, lhs, 0)
						break tail_type
					}
					// ordinary/prefixed/raw strings and character literals
					kind := cpp_string_kind(h, lhs, c, c2, c3)
					if kind != 0 {
						str_cont = cpp_string(h, lhs, kind)
						break tail_type
					}
					// identifiers and contextual function/type/member heuristics
					if is_ident_start(c) {
						lex_scan_ident(h)
						rhs := h.ptr
						// A name glued to a closing `"` is a user-defined-literal suffix
						// (`R"(…)"_json`). Literals lexed here absorb it themselves; this
						// covers a multi-line raw string that a stream chunk closed
						// through the shared fixed-delimiter resume.
						if lhs > h.src_base && byte_at(h, lhs - 1) == '"' {
							emit(h, TOKEN_STRING, lhs, rhs)
							break tail_type
						}
						kind = cpp_word_hl(h, lhs, rhs)
						if cuda && i32(kind) < 0 {
							kind = keyword_value(h, &cuda_words, lhs, rhs)
							// These qualifiers collide under the table's prefix/suffix hash.
							if rhs - lhs == 10 && match_at(h, lhs + 8, "__") && (match_at(h, lhs, "__device") ||
								match_at(h, lhs, "__shared")) {
								kind = TOKEN_KEYWORD
							}
							if rhs - lhs == 12 && (match_at(h, lhs, "__restrict__") ||
								match_at(h, lhs, "__noinline__")) {
								kind = TOKEN_KEYWORD
							}
							if rhs - lhs == 11 && match_at(h, lhs, "cudaEvent_t") {
								kind = TOKEN_TYPE_BUILTIN
							}
						}
						hl: u32
						if i32(kind) >= 0 {
							hl = kind & 255
							if (kind >> 8) != 0 {
								expect_type = kind >> 8
							}
						} else {
							p := lex_skip_space_at(h, rhs)
							// the two bytes after the name: `(`, `::`, and a label `:`
							c2 = cpp_byte(h, p)
							c3 = u32(c2 == ':' && cpp_byte(h, p + 1) == ':')
							if expect_type != 0 {
								// a qualifier (`std` in `using std::vector`, `a` in
								// `namespace a::b`) is a namespace and passes the capture
								// on to the path's last segment
								if c3 != 0 {
									hl = TOKEN_NAMESPACE
								} else {
									hl = TOKEN_TYPE_CLASS if expect_type == 1 else (TOKEN_NAMESPACE if expect_type == 3 else TOKEN_TYPE)
									expect_type = 0
								}
							} else if c2 == '(' || cuda && p + 3 <= h.end && match_at(h, p, "<<<") {
								hl = TOKEN_FUNCTION_METHOD if member != 0 else TOKEN_FUNCTION
							} else if member == 1 {
								hl = TOKEN_PROPERTY
							} else if member == 2 || c3 != 0 {
								hl = TOKEN_NAMESPACE if c3 != 0 else TOKEN_TYPE
							} else {
								value: bool
								if c2 == ':' {
									c = lex_line_byte_before(h, lhs)
									// 0 at the line start; `;` | 0x40 is `{`
									value = c == 0 || c == '}' || (c | 0x40) == '{'
								} else {
									value = false
								}
								if value {
									hl = TOKEN_LABEL
								} else if lex_is_const_case(h, lhs, rhs) {
									hl = TOKEN_CONSTANT
								} else if is_upper(byte_at(h, lhs)) {
									hl = TOKEN_TYPE
								} else {
									hl = TOKEN_VARIABLE
								}
							}
						}
						emit(h, hl, lhs, rhs)
						break tail0
					}
					// numeric literals, including .5, binary/hex floats and separators
					if is_digit(c) || c == '.' && is_digit(c2) {
						cpp_scan_number(h)
						emit(h, TOKEN_NUMBER, lhs, h.ptr)
						break tail0
					}
					// brackets
					if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
						h.ptr += 1
						emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
						if c == '{' || c == '}' {
							expect_type = 0
						}
						break tail0
					}
					// scope/member delimiters and ellipsis/pointer-to-member operators
					if c == ':' {
						h.ptr += (2 if c2 == ':' else 1)
						emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
						member = 2 if c2 == ':' else 0
						break tail
					}
					if c == '.' {
						if c2 == '*' || c2 == '.' && c3 == '.' {
							h.ptr += (3 if c2 == '.' else 2)
							emit(h, TOKEN_OPERATOR, lhs, h.ptr)
							member = 0
						} else {
							h.ptr += 1
							emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
							member = 1
						}
						break tail
					}
					if c == ',' || c == ';' {
						h.ptr += 1
						emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
						if c == ';' {
							expect_type = 0
						}
						break tail0
					}
					// Operators consume one valid compound form, leaving a following `/`
					// visible to the next iteration so it can still open a comment.
					if cpp_is_op(c) {
						h.ptr += 1
						member = 0
						if c == '-' && c2 == '>' {
							h.ptr += 1
							if c3 == '*' {
								h.ptr += 1
							}
							member = 1
						} else if c == '<' && c2 == '=' && c3 == '>' {
							h.ptr += 2
						} else if c2 == '=' || c == c2 {
							h.ptr += 1
							if (c == '<' || c == '>') && c3 == '=' {
								h.ptr += 1
							}
						}
						emit(h, TOKEN_OPERATOR, lhs, h.ptr)
						break tail
					}
					// Unknown bytes are plain; batch until the next recognized byte class.
					h.ptr += 1
					for h.ptr < h.end {
						c = byte_at(h, h.ptr)
						if is_space(c) || is_ident_start(c) || is_digit(c) || cpp_is_op(c) ||
							in_set(c, {'"', '\'', '(', ')', ',', '.', ':', ';', '[', ']', '{', '}'}) {
							break
						}
						h.ptr += 1
					}
					emit(h, TOKEN_NONE, lhs, h.ptr)
					break tail0
				}
				expect_type = 0
			}
			member = 0
		}
		mid_line = true
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.cpp_impl,
			Cpp_Impl_Carry{mid_line = mid_line, expect_type = expect_type, member = member, str_cont = str_cont, cont_directive = cont_directive})
		h.stream_depth = false
	}
}
