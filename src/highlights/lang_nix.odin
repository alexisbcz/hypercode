// Ported from pierre/packages/highlights/src/langs/nix.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `hl_nix`. Every group carries its
// token, so the lookup returns it directly, or -1 for an ordinary name.
nix_words := Keyword_Table{groups = {
	// 1
	{TOKEN_KEYWORD, "let in with rec inherit assert"},
	// 2
	{TOKEN_KEYWORD_CONTROL, "if then else"},
	// 3
	{TOKEN_BOOLEAN, "true false"},
	// 4
	{TOKEN_CONSTANT_BUILTIN, "null"},
	// 5
	{TOKEN_KEYWORD_OPERATOR, "or"},
	// 6
	{TOKEN_NAMESPACE, "builtins"},
	// 7: the built-in functions in scope
	{TOKEN_FUNCTION,
		"import throw abort derivation map toString baseNameOf dirOf removeAttrs fetchTarball " +
		"fetchGit isNull"},
}}

@(init, private = "file")
nix_words_init :: proc "contextless" () {
	keyword_table_init(&nix_words)
}

nix_byte :: proc(h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

// The token of a keyword or built-in, or -1 for an ordinary name.
nix_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	return keyword_value(h, &nix_words, lhs, rhs)
}

// bytes of a path literal: `./src/default.nix`, `/etc/nixos`, `~/x`
nix_is_path_byte :: proc(c: u32) -> bool {
	return is_ident_continue(c) || in_set(c, {'+', '-', '.', '/'})
}

// bytes of an unquoted URI: `https://example.org/a?b=c`
nix_is_uri_byte :: proc(c: u32) -> bool {
	return is_ident_continue(c) ||
		in_set(c, {'!', '%', '&', '\'', '*', '+', ',', '-', '.', '/', ':', '=', '?', '@', '~'})
}

// Whether the bytes at `p` can begin the argument of a function
// application: a name, a literal, an opening bracket, a path, or a search
// path. A lone `.` selects an attribute and a lone `/` divides, so both
// count only when a path follows.
nix_is_arg_at :: proc(h: ^Lexer, p: u32) -> bool {
	c := nix_byte(h, p)
	c2 := nix_byte(h, p + 1)
	if is_ident_start(c) || is_digit(c) || in_set(c, {'"', '(', '[', '{'}) {
		return true
	}
	if c == '\'' {
		return c2 == '\''
	}
	if c == '<' || c == '~' {
		return is_ident_start(c2) || c2 == '/'
	}
	if c == '.' {
		return c2 == '/' || c2 == '.' && nix_byte(h, p + 2) == '/'
	}
	if c == '/' {
		return nix_is_path_byte(c2) && c2 != '/'
	}
	return false
}

// Scan a string body from `h.ptr` with the bytes since `seg` still unemitted.
// `kind` is 1 for a `"` string, whose backslash escapes are emitted
// separately, and 2 for an `''` indented string, whose escapes are
// `'''`, `''$`, and `''\`. Both span lines and carry `${` splices.
// Returns 1 past the closer, 2 past a `${` that opens a splice - emitted
// as punctuation.special, the caller lexes the expression - and 0 at
// `h.end`. `nested` is nonzero when no deeper splice fits, where a nested
// string keeps `${` plain. `$$` is two plain bytes, so `$${` is no splice.
nix_string_body :: proc(h: ^Lexer, kind: u32, nested: bool, seg: u32) -> u32 {
	seg := seg
	e, p: u32
	for {
		// a closer ends at `h.ptr` and an escape [`p`,`e`) branches to the
		// end of `close` or `escape`
		escape: {
			close: {
				if kind == 1 {
					p = scan_find3(h, h.ptr, '"', '\\', '$')
				} else {
					p = lex_find_either(h, h.ptr, '\'', '$')
				}
				if p >= h.end {
					h.ptr = h.end
					break
				}
				h.ptr = p
				c := byte_at(h, p)
				c2 := nix_byte(h, p + 1)
				if c == '"' {
					h.ptr = p + 1
					break close
				}
				if c == '\\' {
					e = lex_escape_end(h, p)
					break escape
				}
				if c == '\'' {
					if c2 != '\'' {
						h.ptr = p + 1
						continue
					}
					c2 = nix_byte(h, p + 2)
					// `'''`, `''$`, and `''\x` escape; any other `''` closes
					if c2 == '\'' || c2 == '$' {
						e = p + 3
					} else if c2 == '\\' {
						e = lex_escape_end(h, p + 2)
					} else {
						h.ptr = p + 2
						break close
					}
					break escape
				}
				// `$`
				if c2 == '{' && !nested {
					emit(h, TOKEN_STRING, seg, p)
					h.ptr = p + 2
					emit(h, TOKEN_PUNCTUATION_SPECIAL, p, h.ptr)
					return 2
				}
				h.ptr = p + u32(c2 == '$') + 1
				continue
			}
			emit(h, TOKEN_STRING, seg, h.ptr)
			return 1
		}
		emit(h, TOKEN_STRING, seg, p)
		emit(h, TOKEN_STRING_ESCAPE, p, e)
		h.ptr = e
		seg = e
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	return 0
}

nix_is_op :: proc(c: u32) -> bool {
	return in_set(c, {'!', '&', '*', '+', '-', '/', ':', '<', '=', '>', '?', '@', '|'})
}

// Saved when a chunk ends and loaded when the next one starts.
Nix_Carry :: struct #packed {
	str_kind, seg, interp, interp_kind, brackets, depth: u32,
	after_value, member, inherit: bool,
}

// Saved when the main loop stops inside a long line.
Nix_Locals :: struct #packed {
	str_kind, seg, interp, interp_kind, brackets, depth: u32,
	after_value, member, inherit, stream_root: bool,
}

// `str_kind` is 1 inside a `"` body and 2 inside an `''` body, with `seg` the
// start of the bytes not yet emitted. Splices nest four deep: `interp`
// counts the braces of each open `${` splice, a byte per level, and
// `interp_kind` the body each returns to, two bits per level, the
// innermost lowest. A splice pushes bracket kind 0 on `brackets`. `after_value`
// is 1 after a value - a name, a literal, or a closer - so the head of an
// application can be told from its arguments; `member` is 1 after `.`;
// `inherit` is 1 from `inherit` to its `;`. `brackets` is a stack of open
// bracket kinds, two bits each - 1 paren, 2 list, 3 braces - and `depth`
// its height: names inside a list are elements, not applications, and a
// name inside braces followed by `,` or `?` is a parameter. All are
// checkpointed.
hl_nix :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_NIX)
	str_kind, seg, interp, interp_kind: u32
	after_value, member, inherit: bool
	brackets, depth: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Nix_Locals)^
		str_kind = saved.str_kind
		seg = saved.seg
		interp = saved.interp
		interp_kind = saved.interp_kind
		after_value = saved.after_value
		member = saved.member
		inherit = saved.inherit
		brackets = saved.brackets
		depth = saved.depth
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.nix
			str_kind = saved.str_kind
			seg = saved.seg
			interp = saved.interp
			interp_kind = saved.interp_kind
			after_value = saved.after_value
			member = saved.member
			inherit = saved.inherit
			brackets = saved.brackets
			depth = saved.depth
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Nix_Locals)^ = {str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind,
				after_value = after_value, member = member, inherit = inherit, brackets = brackets, depth = depth,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		// an open string body; `seg` is zero across a chunk boundary, where
		// the body resumes at the chunk start
		if str_kind != 0 {
			if h.ptr >= h.end {
				seg = 0
				break
			}
			if seg == 0 {
				seg = h.ptr
			}
			status := nix_string_body(h, str_kind, interp >= 0x1000000, seg)
			seg = h.ptr
			if status == 2 {
				interp_kind = (interp_kind << 2) | str_kind
				interp = (interp << 8) | 1
				brackets = brackets << 2
				depth += 1
				str_kind = 0
				seg = 0
				after_value = false
			} else if status == 1 {
				str_kind = 0
				seg = 0
				after_value = true
			}
			continue
		}
		gap := h.ptr
		scan_whitespace(h)
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, h.ptr)
		c2 := nix_byte(h, h.ptr + 1)
		c3 := nix_byte(h, h.ptr + 2)
		top := brackets & 3
		if c == '#' {
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		// string openers are emitted at once; the body is scanned at the top
		// of the loop, where it can also resume after a chunk boundary
		if c == '"' {
			str_kind = 1
			h.ptr += 1
			emit(h, TOKEN_STRING, lhs, h.ptr)
			seg = h.ptr
			member = false
			continue
		}
		if c == '\'' && c2 == '\'' {
			str_kind = 2
			h.ptr += 2
			emit(h, TOKEN_STRING, lhs, h.ptr)
			seg = h.ptr
			member = false
			continue
		}
		// `//` updates, `/x` opens a path
		if c == '/' && c2 == '/' {
			h.ptr += 2
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			after_value = false
			continue
		}
		// paths: `./x`, `../x`, `/x`, `~/x`
		if c == '/' && nix_is_path_byte(c2) || c == '.' && (c2 == '/' || c2 == '.' && c3 == '/') ||
			c == '~' && c2 == '/' {
			// the `~` of a home path is not a path byte itself
			if c == '~' {
				h.ptr += 1
			}
			for h.ptr < h.end {
				if !nix_is_path_byte(byte_at(h, h.ptr)) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
			after_value = true
			member = false
			continue
		}
		p: u32
		// `<nixpkgs>` search paths
		if c == '<' && is_ident_start(c2) {
			p = h.ptr + 1
			for nix_is_path_byte(nix_byte(h, p)) {
				p += 1
			}
			if nix_byte(h, p) == '>' {
				h.ptr = p + 1
				emit(h, TOKEN_STRING_SPECIAL, lhs, h.ptr)
				after_value = true
				continue
			}
		}
		if is_ident_start(c) && c != '$' {
			// names take `-` and `'`: `hello-world`, `x'`
			for {
				scan_ident_run(h, '-')
				if nix_byte(h, h.ptr) != '\'' {
					break
				}
				h.ptr += 1
			}
			rhs := h.ptr
			// `https://...` unquoted URIs
			if nix_byte(h, rhs) == ':' && nix_byte(h, rhs + 1) == '/' && nix_byte(h, rhs + 2) == '/' {
				for h.ptr < h.end {
					if !nix_is_uri_byte(byte_at(h, h.ptr)) {
						break
					}
					h.ptr += 1
				}
				emit(h, TOKEN_STRING, lhs, h.ptr)
				after_value = true
				member = false
				continue
			}
			p = lex_skip_space_at(h, rhs)
			pc := nix_byte(h, p)
			kind := NONE if member || inherit else nix_word_hl(h, lhs, rhs)
			hl: u32
			if i32(kind) >= 0 {
				hl = kind
				// `inherit` names attributes until its `;`
				if hl == TOKEN_KEYWORD && rhs - lhs == 7 && match_at(h, lhs, "inhe") {
					inherit = true
				}
				after_value = hl == TOKEN_BOOLEAN || hl == TOKEN_CONSTANT_BUILTIN
			} else {
				if inherit {
					hl = TOKEN_PROPERTY
				} else {
					// `name =` defines an attribute, `name:` binds a
					// parameter, and so does a name in a `{ a, b ? x }`
					// pattern
					if pc == '=' && nix_byte(h, p + 1) != '=' {
						hl = TOKEN_PROPERTY
					} else if pc == ':' || top == 3 && !member && in_set(pc, {',', '?', '}'}) {
						hl = TOKEN_VARIABLE_PARAMETER
					} else {
						// the head of an application - a name before an
						// argument that no value precedes, outside a
						// list - is the function applied
						if !after_value && top != 2 && nix_is_arg_at(h, p) {
							hl = TOKEN_FUNCTION
						} else {
							hl = TOKEN_PROPERTY if member else TOKEN_VARIABLE
						}
					}
				}
				after_value = true
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			after_value = true
			member = false
			continue
		}
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			h.ptr += 1
			if interp != 0 {
				if c == '{' {
					interp += 1
				}
				if c == '}' {
					interp -= 1
					if (interp & 255) == 0 {
						// the brace matching `${` returns to the string body
						emit(h, TOKEN_PUNCTUATION_SPECIAL, lhs, h.ptr)
						str_kind = interp_kind & 3
						interp_kind = interp_kind >> 2
						interp = interp >> 8
						if depth != 0 {
							brackets = brackets >> 2
							depth -= 1
						}
						seg = h.ptr
						member = false
						continue
					}
				}
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			if in_set(c, {'(', '[', '{'}) {
				brackets = (brackets << 2) | (1 if c == '(' else (2 if c == '[' else 3))
				depth += 1
				after_value = false
			} else {
				if depth != 0 {
					brackets = brackets >> 2
					depth -= 1
				}
				after_value = true
			}
			member = false
			continue
		}
		if c == ';' || c == ',' {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			after_value = false
			member = false
			if c == ';' {
				inherit = false
			}
			continue
		}
		// `...` in a pattern; `.` selects an attribute
		if c == '.' {
			if c2 == '.' && c3 == '.' {
				h.ptr += 3
				emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
				after_value = true
			} else {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				member = true
				after_value = false
			}
			continue
		}
		if nix_is_op(c) {
			for nix_is_op(nix_byte(h, h.ptr)) {
				// a comment opener ends the run
				if nix_byte(h, h.ptr) == '/' && nix_byte(h, h.ptr + 1) == '*' {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			after_value = false
			member = false
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
		member = false
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.nix,
			Nix_Carry{str_kind = str_kind, seg = seg, interp = interp, interp_kind = interp_kind, after_value = after_value, member = member, inherit = inherit, brackets = brackets, depth = depth})
		h.stream_depth = false
	}
}
