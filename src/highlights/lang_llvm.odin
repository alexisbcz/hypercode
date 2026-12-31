// Ported from pierre/packages/highlights/src/langs/llvm.wat (Apache-2.0)
#+private
package highlights

// Instructions are keywords and terminators control keywords. Linkage,
// flags, and the function and parameter attributes are attributes, as
// LLVM names them. Integer types `iN`, the vector `x`, and the `c"..."`
// prefix are matched by shape in `hl_llvm`; the hash twins `fptoui`, `norecurse`,
// `optsize`, `contract`, and `disjoint` in `llvm_word_hl`.
llvm_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION,
		"asm type alias define global module target triple declare constant attributes datalayout " +
		"source_filename"},
	{TOKEN_KEYWORD_CONTROL, "br ret invoke resume switch callbr catchret cleanupret indirectbr catchswitch unreachable"},
	{TOKEN_KEYWORD,
		"or add and mul phi shl sub xor ashr call fadd fcmp fdiv fmul fneg frem fsub icmp load " +
		"lshr sdiv sext srem udiv urem zext fence fpext store trunc alloca fptosi freeze select " +
		"sitofp uitofp va_arg bitcast cmpxchg fptrunc catchpad inttoptr ptrtoint atomicrmw " +
		"cleanuppad landingpad insertvalue extractvalue addrspacecast getelementptr insertelement " +
		"shufflevector extractelement"},
	{TOKEN_TYPE_BUILTIN,
		"ptr half void float label token bfloat double fp128 opaque metadata x86_amx x86_fp80 " +
		"ppc_fp128"},
	{TOKEN_KEYWORD_OPERATOR, "eq ne oeq oge ogt ole olt one ord sge sgt sle slt ueq uge ugt ule ult une uno"},
	{TOKEN_ATTRIBUTE,
		"to any nsw nuw ssp sret tail cold fast nnan ninf weak read align byval catch exact write " +
		"common comdat fastcc hidden atomic inreg nofree nosync memory argmem private noalias " +
		"noundef nonnull uwtable acquire release acq_rel seq_cst zeroext signext section cleanup " +
		"returned volatile inbounds internal external musttail noinline readonly readnone optnone " +
		"distinct nounwind noreturn addrspace dso_local nocapture writeonly monotonic readwrite " +
		"weak_odr willreturn convergent sspstrong personality linkonce_odr alwaysinline " +
		"mustprogress thread_local unnamed_addr speculatable dereferenceable inaccessiblemem " +
		"local_unnamed_addr nsz afn arcp nneg immarg minsize reassoc inlinehint nocallback"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_CONSTANT_BUILTIN, "none null undef poison zeroinitializer"},
}}

@(init, private = "file")
llvm_words_init :: proc "contextless" () {
	keyword_table_init(&llvm_words)
}

llvm_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	// check the hash twins only after a table miss
	v := keyword_value(h, &llvm_words, lhs, rhs)
	if i32(v) >= 0 {
		return v
	}
	n := rhs - lhs
	// the wide loads stay inside the input slack
	if n == 6 && match_at(h, lhs, "fptoui") {
		return TOKEN_KEYWORD
	}
	if n == 9 && match_at(h, lhs, "norecurs") && byte_at(h, lhs + 8) == 'e' || n == 7 && match_at(h, lhs, "optsize") ||
		n == 8 && (match_at(h, lhs, "contract") || match_at(h, lhs, "disjoint")) {
		return TOKEN_ATTRIBUTE
	}
	return NONE
}

// Advance `h.ptr` over a name: [-$._A-Za-z0-9] and UTF-8 bytes.
llvm_name :: proc(h: ^Lexer) {
	for {
		scan_ident_run(h, '.')
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) != '-' && byte_at(h, h.ptr) != '$' {
			break
		}
		h.ptr += 1
	}
}

// A one-line string from the quote at `h.ptr`. `\\` and `\` with two hex
// digits are escapes; any other backslash is text.
llvm_string :: proc(h: ^Lexer) {
	seg := h.ptr
	h.ptr += 1
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, '"', true, true)
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) == '"' {
			h.ptr += 1
			break
		}
		// a raw line break ends an unterminated string
		if byte_at(h, h.ptr) != '\\' {
			break
		}
		e := h.ptr + 2
		if byte_in_range(h, e - 1) != '\\' {
			e += 1
			if scan_hex_run(h, h.ptr + 1, 2) != e {
				h.ptr += 1
				continue
			}
		}
		emit(h, TOKEN_STRING, seg, h.ptr)
		emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
}

// Saved when the main loop stops inside a long line.
Llvm_Locals :: struct #packed {
	stream_root: bool,
}

// Sigils name values: `%local`, `@global` (a function before `(`),
// `comdat`, `#0` attribute groups, and `!0`/`!dbg` metadata (a node type
// before `(`). Words ending in `:` are labels at a line start and
// metadata fields elsewhere. The lexer keeps no state between lines.
hl_llvm :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_LLVM)
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Llvm_Locals)^
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Llvm_Locals)^ = {stream_root = stream_root}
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
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == ';' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '"' {
			llvm_string(h)
			continue
		}
		hl := NONE
		if c == '%' {
			hl = TOKEN_VARIABLE
		}
		if c == '@' || c == '$' {
			hl = TOKEN_VARIABLE_SPECIAL
		}
		if c == '#' {
			hl = TOKEN_ATTRIBUTE
		}
		if c == '!' {
			hl = TOKEN_CONSTANT
		}
		if i32(hl) >= 0 {
			h.ptr = lhs + 1
			// `%"a b"` and `@"x"` quote a name; `!"..."` is a metadata string
			if c2 == '"' && c != '!' {
				h.ptr = scan_find_special(h, h.ptr + 1, h.end, '"', false, true)
				if byte_in_range(h, h.ptr) == '"' {
					h.ptr += 1
				}
			} else {
				llvm_name(h)
			}
			if byte_in_range(h, lex_skip_space_at(h, h.ptr)) == '(' {
				if c == '@' {
					hl = TOKEN_FUNCTION
				}
				if c == '!' {
					hl = TOKEN_TYPE
				}
			}
			// a bare `!` opens a metadata tuple `!{...}` or string `!"..."`
			if h.ptr == lhs + 1 {
				hl = TOKEN_PUNCTUATION_SPECIAL
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if is_digit(c) || c == '-' && is_digit(c2) {
			// a numbered block `3:` opens its line like a named label
			if lex_line_byte_before(h, lhs) == 0 {
				llvm_name(h)
				if byte_in_range(h, h.ptr) == ':' {
					emit(h, TOKEN_LABEL, lhs, h.ptr)
					continue
				}
			}
			h.ptr = lhs + u32(c == '-')
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if c >= 0x80 || is_letter(c) || c == '_' {
			// `c"..."` is a byte-array constant
			if c == 'c' && c2 == '"' {
				h.ptr = lhs + 1
				emit(h, TOKEN_STRING, lhs, h.ptr)
				llvm_string(h)
				continue
			}
			llvm_name(h)
			rhs := h.ptr
			classified: {
				if byte_in_range(h, rhs) == ':' {
					hl = TOKEN_PROPERTY if lex_line_byte_before(h, lhs) != 0 else TOKEN_LABEL
					break classified
				}
				hl = llvm_word_hl(h, lhs, rhs)
				if i32(hl) >= 0 {
					break classified
				}
				// `<4 x i32>` and `[2 x i8]`
				if c == 'x' && rhs == lhs + 1 {
					hl = TOKEN_KEYWORD_OPERATOR
					break classified
				}
				// `i1`, `i32`, and any other integer width
				if c == 'i' && is_digit(c2) {
					hl = TOKEN_TYPE_BUILTIN
					c2 = lhs + 1
					for c2 < rhs {
						if !is_digit(byte_at(h, c2)) {
							hl = TOKEN_NONE
							break
						}
						c2 += 1
					}
					break classified
				}
				hl = TOKEN_NONE
				if match_at(h, lhs, "DW_") || match_at(h, lhs, "DIFl") || match_at(h, lhs, "DISP") {
					hl = TOKEN_CONSTANT_BUILTIN
				}
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		h.ptr = lhs + 1
		hl = TOKEN_NONE
		// `| 2` maps only `<` and `>` onto `>`
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) || (c | 2) == '>' {
			hl = TOKEN_PUNCTUATION_BRACKET
		}
		if c == ',' || c == ':' {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if c == '=' || c == '*' {
			hl = TOKEN_OPERATOR
		}
		if c == '.' && c2 == '.' && byte_in_range(h, lhs + 2) == '.' {
			h.ptr = lhs + 3
			hl = TOKEN_OPERATOR
		}
		if hl == 0 {
			h.ptr = utf8_span_end(h, h.ptr, h.end)
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		h.stream_depth = false
	}
}
