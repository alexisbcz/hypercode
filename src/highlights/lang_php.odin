// Ported from pierre/packages/highlights/src/langs/php.wat (Apache-2.0)
#+private
package highlights

// Kept between chunks and in every live line state.
Php_Stream :: struct #packed {
	php_streaming_code: u32,
	php_stream_decl: u32,
	php_stream_member: u32,
}

Php_State :: struct {
	// 1 only while `hl_hack` or its stream resume runs, so PHP, Blade, and the
	// templates that share this code never see it
	php_hack: bool,
	php_xhp: u32,
	php_html_open: bool,
}

php_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL,
		"break catch while throw match print isset empty unset return switch elseif foreach " +
		"default finally continue endif endfor endwhile endswitch endforeach enddeclare"},
	{TOKEN_KEYWORD,
		"yield final clone public static global private declare require include abstract readonly " +
		"protected insteadof instanceof require_once include_once"},
	{TOKEN_TYPE_BUILTIN, "array float mixed never string object callable iterable"},
	{TOKEN_BOOLEAN, "false"},
	{TOKEN_KEYWORD_DECLARATION, "class const trait extends function interface namespace implements"},
}}

@(init, private = "file")
php_words_init :: proc "contextless" () {
	keyword_table_init(&php_words)
}

// Hack words that PHP lacks, matched case-sensitively after `php_word_hl` misses.
hack_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "await concurrent"},
	{TOKEN_KEYWORD, "async inout where super using upcast reify internal"},
	{TOKEN_KEYWORD_DECLARATION, "type newtype"},
	{TOKEN_KEYWORD_OPERATOR, "is"},
	{TOKEN_TYPE_BUILTIN,
		"vec dict keyset tuple shape arraykey num nothing noreturn nonnull dynamic this varray " +
		"darray"},
}}

@(init, private = "file")
hack_words_init :: proc "contextless" () {
	keyword_table_init(&hack_words)
}

php_is_open :: proc(h: ^Lexer, p: u32) -> bool {
	if p + 3 > h.end {
		return false
	}
	if !match_at(h, p, "<?") {
		return false
	}
	c := byte_at(h, p + 2)
	if c == '=' {
		return true
	}
	if p + 5 > h.end {
		return false
	}
	if ((load32(h, p + 2) | 0x202020) & 0xffffff) != pack32("php") {
		return false
	}
	return p + 5 == h.end || is_space(byte_at(h, p + 5))
}

php_find_open :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for {
		p = lex_find_byte(h, p, '<')
		if p >= h.end {
			break
		}
		if php_is_open(h, p) {
			return p
		}
		p += 1
	}
	return h.end
}

// A PHP line comment ends at `?>` as well as at a newline; Hack has no `?>`.
php_line_comment :: proc(h: ^Lexer, skip: u32) {
	if h.php_hack {
		lex_line_comment(h, skip, TOKEN_COMMENT)
		return
	}
	lhs := h.ptr
	h.ptr += skip
	if h.ptr > h.end {
		h.ptr = h.end
	}
	line_end := lex_find_either(h, h.ptr, '\n', '\r')
	stop := line_end
	save_end := h.end
	h.end = line_end
	for {
		close := lex_find_byte(h, h.ptr, '?')
		if close >= line_end {
			break
		}
		if close + 1 < line_end && byte_at(h, close + 1) == '>' {
			stop = close
			break
		}
		h.ptr = close + 1
	}
	h.end = save_end
	h.ptr = stop
	emit(h, TOKEN_COMMENT, lhs, h.ptr)
}

// The token for a bare uppercase-first name that is not a call: the class
// before `::` (`User::class`, `Foo::bar()`), a SCREAMING_CASE constant
// (`PHP_EOL`), or a plain name - in Hack, where variables carry `$`, a
// type. Kept out of line so lowercase names - functions, and the
// `self`/`parent`/`static` scopes - pay one compare.
php_upper_name :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	plain := TOKEN_TYPE if h.php_hack else TOKEN_VARIABLE
	if rhs + 1 < h.end && match_at(h, rhs, "::") {
		return TOKEN_TYPE
	}
	// a lowercase second letter rules SCREAMING_CASE out without a scan
	if is_lower(byte_at(h, lhs + 1)) {
		return plain
	}
	if lex_is_const_case(h, lhs, rhs) {
		return TOKEN_CONSTANT
	}
	return plain
}

php_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	w: u64
	n := rhs - lhs
	if n - 2 > 10 {
		return TOKEN_VARIABLE
	}
	switch n {
	case 2:
		w = load64(h, lhs) | 0x2020202020202020
		w &= 0xffff
		if w == pack64("if") || w == pack64("do") {
			return TOKEN_KEYWORD_CONTROL
		}
		if w == pack64("as") || w == pack64("fn") {
			return TOKEN_KEYWORD
		}
		if w == pack64("or") {
			return TOKEN_KEYWORD_OPERATOR
		}
		return TOKEN_VARIABLE
	case 3:
		w = load64(h, lhs) | 0x2020202020202020
		w &= 0xffffff
		if w == pack64("new") || w == pack64("use") || w == pack64("var") {
			return TOKEN_KEYWORD
		}
		if w == pack64("for") || w == pack64("try") {
			return TOKEN_KEYWORD_CONTROL
		}
		if w == pack64("int") {
			return TOKEN_TYPE_BUILTIN
		}
		if w == pack64("and") || w == pack64("xor") {
			return TOKEN_KEYWORD_OPERATOR
		}
		return TOKEN_VARIABLE
	case 4:
		w = load64(h, lhs) | 0x2020202020202020
		w &= 0xffffffff
		if w == pack64("true") {
			return TOKEN_BOOLEAN
		}
		if w == pack64("null") {
			return TOKEN_CONSTANT_BUILTIN
		}
		if w == pack64("else") || w == pack64("case") || w == pack64("echo") || w == pack64("goto") {
			return TOKEN_KEYWORD_CONTROL
		}
		if w == pack64("enum") {
			return TOKEN_KEYWORD_DECLARATION
		}
		if w == pack64("bool") || w == pack64("void") {
			return TOKEN_TYPE_BUILTIN
		}
		return TOKEN_VARIABLE
	}
	v := load128(h, lhs)
	store128(h, LOWER_SCRATCH, vec_or(v, vec_and(vec_le(vec_sub(v, splat('A')), splat(25)), splat(' '))))
	hl := keyword_value(h, &php_words, LOWER_SCRATCH, LOWER_SCRATCH + n)
	return hl if i32(hl) >= 0 else TOKEN_VARIABLE
}

// `p` always sits on a CR, an LF, or `h.end` here (callers land on the result
// of `php_line_end_at`), so consuming one byte plus a CRLF pair is exact.
php_after_line :: proc(h: ^Lexer, p: u32) -> u32 {
	if p < h.end {
		if byte_at(h, p) == '\r' && p + 1 < h.end && byte_at(h, p + 1) == '\n' {
			return p + 2
		}
		return p + 1
	}
	return p
}

php_line_end_at :: proc(h: ^Lexer, p: u32) -> u32 {
	return lex_find_either(h, p, '\n', '\r')
}

php_blanks_at :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		if !is_blank(byte_at(h, p)) {
			break
		}
		p += 1
	}
	return p
}

// The `}` that closes the brace before `p` on the same line and within
// 512 bytes, or 0. The bound keeps a line of unclosed braces linear.
php_brace_end :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	depth: u32
	close := p + 512
	if close > h.end {
		close = h.end
	}
	for p < close {
		c := byte_at(h, p)
		if is_newline(c) {
			break
		}
		if c == '}' {
			if depth == 0 {
				return p
			}
			depth -= 1
		}
		if c == '{' {
			depth += 1
		}
		p += 1
	}
	return 0
}

// The nested code run must not leave stream state for the code around it.
php_brace_code :: proc(h: ^Lexer, open, p, e: u32) {
	emit(h, TOKEN_PUNCTUATION_SPECIAL, open, p)
	h.ptr = p + 1
	scan_ident_run(h, '_')
	if h.ptr == e && byte_at(h, p) == '$' {
		emit(h, TOKEN_VARIABLE, p, e)
	} else {
		h.ptr = p
		save_end := h.end
		h.end = e
		php_code(h, false)
		emit(h, TOKEN_STRING, h.ptr, e)
		h.end = save_end
		h.php_stream_decl = 0
		h.php_stream_member = 0
		h.php_xhp = 0
	}
	h.ptr = e + 1
	emit(h, TOKEN_PUNCTUATION_SPECIAL, e, h.ptr)
}

hack_xhp_name :: proc(h: ^Lexer) {
	for {
		scan_ident_run(h, '-')
		if byte_in_range(h, h.ptr) != ':' {
			break
		}
		if !is_name_start(byte_in_range(h, h.ptr + 1)) {
			break
		}
		h.ptr += 1
	}
}

// `state`: open elements * 4, +1 inside a start tag. Returns the state at `h.end`, 0 once
// the outermost element closes. `state` -1: returns -1 if `<name` starts no operand.
hack_xhp :: proc(h: ^Lexer, state: u32) -> u32 {
	state := state
	c, e: u32
	if i32(state) < 0 {
		c = lex_line_byte_before(h, h.ptr)
		if c == 'n' {
			e = h.ptr
			for e > h.src_base {
				c = byte_at(h, e - 1)
				if !is_blank(c) {
					break
				}
				e -= 1
			}
			e -= 6
			c = u32(i32(e) >= i32(h.src_base) && match_at(h, e, "return"))
			if (c & u32(e > h.src_base)) != 0 {
				c = u32(!is_ident_continue(byte_at(h, e - 1)))
			}
		} else {
			c = u32(c == 0 || in_set(c, {'!', '&', '(', ',', ':', ';', '=', '>', '?', '[', '{', '|', '}'}))
		}
		if c == 0 {
			return NONE
		}
		state = 0
	}
	for {
		lhs: u32
		if (state & 1) != 0 {
			lhs = h.ptr
			scan_whitespace(h)
			emit_gap(h, lhs, h.ptr)
			if h.ptr >= h.end {
				break
			}
			lhs = h.ptr
			c = byte_at(h, lhs)
			if c == '>' {
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
				state -= 1
				continue
			}
			if c == '/' && byte_in_range(h, lhs + 1) == '>' {
				h.ptr = lhs + 2
				emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
				state -= 5
				if state == 0 {
					break
				}
				continue
			}
			if c == '{' {
				e = php_brace_end(h, lhs + 1)
				if e != 0 {
					php_brace_code(h, lhs, lhs + 1, e)
					continue
				}
			}
			if c == '"' || c == '\'' {
				h.ptr = scan_find3(h, lhs + 1, c, '\n', '\r')
				if byte_in_range(h, h.ptr) == c {
					h.ptr += 1
				}
				emit(h, TOKEN_STRING, lhs, h.ptr)
				continue
			}
			if is_name_start(c) {
				hack_xhp_name(h)
				emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
				continue
			}
			h.ptr = utf8_span_end(h, lhs + 1, h.end)
			emit(h, TOKEN_PUNCTUATION_DELIMITER_HTML if c == '=' else TOKEN_NONE, lhs, h.ptr)
			continue
		}
		lhs = h.ptr
		h.ptr = lex_find_either(h, lhs, '<', '{')
		emit(h, TOKEN_NONE, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c = byte_in_range(h, lhs + 1)
		if byte_at(h, lhs) == '{' {
			e = php_brace_end(h, lhs + 1)
			if e != 0 {
				php_brace_code(h, lhs, lhs + 1, e)
			} else {
				h.ptr = lhs + 1
				emit(h, TOKEN_NONE, lhs, h.ptr)
			}
			continue
		}
		if c == '/' {
			h.ptr = lhs + 2
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
			lhs = h.ptr
			hack_xhp_name(h)
			emit(h, TOKEN_TAG, lhs, h.ptr)
			lhs = h.ptr
			h.ptr = lex_skip_space_at(h, lhs)
			emit_gap(h, lhs, h.ptr)
			if byte_in_range(h, h.ptr) == '>' {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, h.ptr - 1, h.ptr)
			}
			state -= 4
			if i32(state) <= 0 {
				break
			}
			continue
		}
		h.ptr = lhs + 1
		if is_name_start(c) {
			emit(h, TOKEN_PUNCTUATION_BRACKET_HTML, lhs, h.ptr)
			lhs = h.ptr
			hack_xhp_name(h)
			emit(h, TOKEN_TAG, lhs, h.ptr)
			state += 5
			continue
		}
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	return state if i32(state) > 0 else 0
}

// `q`: the closing quote, or 0 for a heredoc body. Returns 1 after the quote, 0 at `h.end`;
// a quoted string open at a chunk end becomes mode 14, `h.stream_a` 0, the quote in `h.stream_b`.
php_interp :: proc(h: ^Lexer, q, seg: u32) -> bool {
	seg := seg
	status: bool
	for {
		h.ptr = scan_find3(h, h.ptr, q if q != 0 else '$', '\\', '$')
		if h.ptr >= h.end {
			break
		}
		c := byte_at(h, h.ptr)
		e: u32
		if c == '\\' {
			emit(h, TOKEN_STRING, seg, h.ptr)
			e = lex_escape_end(h, h.ptr)
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, e)
			h.ptr = e
			seg = e
			continue
		}
		if c != '$' {
			h.ptr += 1
			status = true
			break
		}
		lhs := h.ptr
		c = byte_in_range(h, lhs + 1)
		plain: {
			p: u32
			if c == '{' || lhs > seg && byte_at(h, lhs - 1) == '{' {
				open := lhs
				p = lhs + 2
				if c != '{' {
					p = lhs
					open = lhs - 1
				}
				e = php_brace_end(h, p)
				if e == 0 {
					break plain
				}
				emit(h, TOKEN_STRING, seg, open)
				php_brace_code(h, open, p, e)
				seg = h.ptr
				continue
			}
			if !is_name_start(c) {
				break plain
			}
			emit(h, TOKEN_STRING, seg, lhs)
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_VARIABLE, lhs, h.ptr)
			c = byte_in_range(h, h.ptr)
			if c == '-' && byte_in_range(h, h.ptr + 1) == '>' && is_name_start(byte_in_range(h, h.ptr + 2)) {
				p = h.ptr + 2
				emit(h, TOKEN_OPERATOR, h.ptr, p)
				h.ptr = p
				scan_ident_run(h, '_')
				emit(h, TOKEN_PROPERTY, p, h.ptr)
			}
			if c == '[' {
				lhs = h.ptr
				p = lhs + 1
				c = byte_in_range(h, p)
				h.ptr = p + u32(c == '$' || c == '-')
				scan_ident_run(h, '_')
				if h.ptr > p && byte_in_range(h, h.ptr) == ']' {
					emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, p)
					emit(h, TOKEN_VARIABLE if c == '$' else (TOKEN_NUMBER if c == '-' ||
						is_digit(c) else TOKEN_STRING), p, h.ptr)
					p = h.ptr
					h.ptr = p + 1
					emit(h, TOKEN_PUNCTUATION_BRACKET, p, h.ptr)
				} else {
					h.ptr = lhs
				}
			}
			seg = h.ptr
			continue
		}
		h.ptr = lhs + 1
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	if !status && q != 0 && h.streaming && h.ptr == h.eof {
		h.stream_mode = 14
		h.stream_a = 0
		h.stream_b = q
	}
	return status
}

// Emit a heredoc/nowdoc body that starts at `body` and ends at the first
// line whose first non-blank run is the `n`-byte label at `delim` followed
// by a non-identifier byte (`EOT;` closes, `EOTX` does not). `interp` is 1
// for a heredoc, whose body interpolates. Returns 1 with `h.ptr` after the
// label. An unterminated body runs to `h.end` and returns 0; in streaming it
// becomes php-owned stream mode 14 so the next chunk keeps looking for the
// closer. `h.stream_a` holds the label length and `h.stream_b` holds `interp`.
php_heredoc_body :: proc(h: ^Lexer, body, delim, n, interp: u32) -> bool {
	closed: bool
	start: u32
	line := body
	for line < h.end {
		start = php_blanks_at(h, line)
		if line_delimiter_eq(h, start, delim, n) {
			c := start + n
			// the label must not be a prefix of a longer word
			if c >= h.end || !is_ident_continue(byte_at(h, c)) {
				closed = true
				break
			}
		}
		line = php_after_line(h, php_line_end_at(h, line))
	}
	// an unterminated body is the rest of the range
	if !closed {
		line = h.end
	}
	if interp != 0 {
		save_end := h.end
		h.end = line
		h.ptr = body
		php_interp(h, 0, body)
		h.end = save_end
	} else {
		emit(h, TOKEN_STRING, body, line)
	}
	if !closed {
		h.ptr = h.end
		if h.streaming {
			stream_save_line_delimiter(h, delim, n)
			h.stream_mode = 14
			h.stream_a = n
			h.stream_b = interp
		}
		return false
	}
	emit_gap(h, line, start)
	emit(h, TOKEN_STRING, start, start + n)
	h.ptr = start + n
	return true
}

// Resume php-owned stream mode 14: a heredoc/nowdoc body (`h.stream_a` its
// label length) or a quoted string (`h.stream_a` 0) the previous chunk left
// open. Returns 1 when the body still runs past this chunk, 0 with the
// mode cleared and `h.ptr` after the closing label or quote.
php_heredoc_resume :: proc(h: ^Lexer) -> bool {
	if php_heredoc_body(h, h.ptr, DELIMITER, h.stream_a, h.stream_b) if h.stream_a != 0 else php_interp(h, h.stream_b,
		h.ptr) {
		h.stream_mode = 0
		return false
	}
	return true
}

// `<<<ID`, `<<<"ID"` and nowdoc `<<<'ID'`. The body runs to the first line
// whose first non-blank run is the identifier, so everything in between -
// `?>` included - stays literal text instead of closing PHP mode.
// Returns 1 when a heredoc was consumed, 0 to leave `<<<` to the caller.
php_heredoc :: proc(h: ^Lexer) -> bool {
	lhs := h.ptr
	p := php_blanks_at(h, h.ptr + 3)
	if p >= h.end {
		return false
	}
	quote := byte_at(h, p)
	if quote == '"' || quote == '\'' {
		p += 1
	} else {
		quote = 0
	}
	// a label starts with a letter or `_`, never a digit and never `$`
	if p >= h.end {
		return false
	}
	c := byte_at(h, p)
	if !is_letter(c) && c != '_' && c < 128 {
		return false
	}
	delim := p
	for p < h.end {
		c = byte_at(h, p)
		if !is_ident_continue(c) || c == '$' {
			break
		}
		p += 1
	}
	n := p - delim
	if quote != 0 {
		if p >= h.end || byte_at(h, p) != quote {
			return false
		}
		p += 1
	}
	// the opener has to end its line
	start := php_blanks_at(h, p)
	if start < h.end && !is_newline(byte_at(h, start)) {
		return false
	}
	emit(h, TOKEN_OPERATOR, lhs, lhs + 3)
	emit(h, TOKEN_STRING, lhs + 3, p)
	emit_gap(h, p, start)
	body := php_after_line(h, start)
	emit_gap(h, start, body)
	php_heredoc_body(h, body, delim, n, u32(quote != '\''))
	return true
}

// A single-quoted string body from `h.ptr`, `seg` holding its first unemitted
// byte. PHP escapes only `\'` and `\\` here, so regex patterns (`'/\d+/'`)
// and Windows paths stay plain string text. Returns 1 after the closing
// quote, 0 when the body runs to `h.end`; a body that reaches the end of a
// streamed chunk becomes php-owned stream mode 15, resumed by
// `php_stream_resume`, so later lines keep these escape rules.
php_single_body :: proc(h: ^Lexer, seg: u32) -> bool {
	seg := seg
	status: bool
	for {
		h.ptr = scan_find_special(h, h.ptr, h.end, '\'', true, false)
		if h.ptr >= h.end {
			break
		}
		if byte_at(h, h.ptr) == '\'' {
			h.ptr += 1
			status = true
			break
		}
		// a backslash escapes only a quote or another backslash
		c := byte_at(h, h.ptr + 1)
		if h.ptr + 1 < h.end && (c == '\'' || c == '\\') {
			emit(h, TOKEN_STRING, seg, h.ptr)
			seg = h.ptr + 2
			emit(h, TOKEN_STRING_ESCAPE, h.ptr, seg)
			h.ptr = seg
		} else {
			h.ptr += 1
		}
	}
	emit(h, TOKEN_STRING, seg, h.ptr)
	if !status && h.streaming && h.ptr == h.eof {
		h.stream_mode = 15
	}
	return status
}

// PHP code, stopping before a live `?>` delimiter. `resume` is 1 when the
// previous chunk ended inside code: the declaration and member lookahead
// it checkpointed continues into this chunk.
// Hack's `attr`: 1 where a `<<` attribute list expects a name, 2 after one.
// Attribute lists rarely span lines, so any line break since `attr_at` - in
// a gap, comment, or string - ends one, as a line-fed stream sees it.
php_code :: proc(h: ^Lexer, resume: bool) {
	attr, attr_at: u32
	// the name a keyword primes, see below
	decl: u32
	member: u32
	if resume {
		decl = h.php_stream_decl
		member = h.php_stream_member
		if h.php_xhp != 0 {
			h.php_xhp = hack_xhp(h, h.php_xhp)
		}
	}
	for {
		lhs := h.ptr
		scan_whitespace(h)
		if attr != 0 {
			if lex_gap_has_break(h, attr_at, h.ptr) {
				attr = 0
			}
			attr_at = h.ptr
		}
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, h.ptr)
		next := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		if !h.php_hack && c == '?' && next == '>' {
			break
		}
		// a branch to `reset` clears the pending name and member lookahead
		reset: {
			p: u32
			// Hack: a legacy `<?hh` header, and `<<Name, ...>>` attributes
			if h.php_hack && c == '<' {
				p = byte_in_range(h, h.ptr + 2)
				if next == '?' && p == 'h' && byte_in_range(h, h.ptr + 3) == 'h' {
					h.ptr += 4
					emit(h, TOKEN_PREPROC, lhs, h.ptr)
					continue
				}
				if next == '<' && (is_letter(p) || p == '_' || p >= 128) {
					// after a value, `<<` shifts: `1<<BIT`, `x`<<SHIFT >> 2`
					p = lex_line_byte_before(h, lhs)
					if !is_ident_continue(p) && p != ')' && p != ']' {
						h.ptr += 2
						emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
						attr = 1
						attr_at = h.ptr
						break reset
					}
				}
				// never XHP right after a name (`vec<int>`)
				if is_letter(next) && (lhs <= h.src_base || !is_ident_continue(byte_at(h, lhs - 1))) {
					p = hack_xhp(h, NONE)
					if i32(p) >= 0 {
						h.php_xhp = p
						break reset
					}
				}
			}
			if c == '/' && next == '/' || c == '#' && next != '[' {
				php_line_comment(h, 2 if c == '/' else 1)
				continue
			}
			if c == '/' && next == '*' {
				lex_block_comment(h, 2, TOKEN_COMMENT)
				continue
			}
			if c == '<' && next == '<' && h.ptr + 2 < h.end && byte_at(h, h.ptr + 2) == '<' {
				if php_heredoc(h) {
					break reset
				}
			}
			if in_set(c, {'"', '\'', '`'}) {
				if c == '\'' {
					h.ptr += 1
					php_single_body(h, lhs)
				} else {
					h.ptr += 1
					php_interp(h, c, lhs)
				}
				break reset
			}
			if c == '$' {
				h.ptr += 1
				lex_scan_ident(h)
				emit(h, TOKEN_VARIABLE, lhs, h.ptr)
				h.sig_pattern = false
				break reset
			}
			if is_digit(c) || c == '.' && is_digit(next) {
				lex_scan_number(h)
				lex_decimal_exponent_after_dot(h, lhs)
				emit(h, TOKEN_NUMBER, lhs, h.ptr)
				break reset
			}
			hl: u32
			if is_ident_start(c) {
				lex_scan_ident(h)
				hl = php_word_hl(h, lhs, h.ptr)
				if h.php_hack {
					if hl == TOKEN_VARIABLE {
						p = keyword_value(h, &hack_words, lhs, h.ptr)
						if i32(p) >= 0 {
							hl = p
						}
					}
					// `enum class Name` re-arms the name capture, and the builtin
					// type of `const int MAX` cancels it
					if (hl == TOKEN_KEYWORD_DECLARATION || hl == TOKEN_TYPE_BUILTIN) && decl != 6 {
						decl = 0
					}
				}
				if decl != 0 {
					if decl >= 4 {
						if decl == 4 {
							if hl == TOKEN_VARIABLE {
								hl = TOKEN_CONSTANT
								decl = 0
								if is_name_start(byte_in_range(h, lex_skip_space_at(h, h.ptr))) {
									hl = TOKEN_TYPE
									decl = 4
								}
							} else if hl != TOKEN_TYPE_BUILTIN {
								decl = 0
							}
						} else if hl != TOKEN_KEYWORD_DECLARATION {
							if h.ptr < h.end && byte_at(h, h.ptr) == '\\' {
								hl = TOKEN_NAMESPACE
							} else {
								if decl == 7 {
									hl = TOKEN_NAMESPACE
								} else if is_upper(c) {
									hl = php_upper_name(h, lhs, h.ptr)
								}
								decl = 0
							}
						}
					} else {
						// `new` (decl 3) names a class unless a keyword follows
						// (`new class`, `new static`)
						if decl < 3 || hl == TOKEN_VARIABLE {
							hl = TOKEN_FUNCTION_DEFINITION if decl == 1 else TOKEN_TYPE_CLASS
						}
						// in a qualified `new A\B` the segments before `\` are
						// namespaces and the class name is still pending
						if decl == 3 && h.ptr < h.end && byte_at(h, h.ptr) == '\\' {
							hl = TOKEN_NAMESPACE
						} else {
							decl = 0
						}
					}
				} else if member != 0 {
					p = lex_skip_space_at(h, h.ptr)
					hl = TOKEN_FUNCTION_METHOD if p < h.end && byte_at(h, p) == '(' else TOKEN_PROPERTY
					// a class constant after `::` (`Attribute::TARGET_CLASS`)
					if member == 2 {
						if hl == TOKEN_PROPERTY && is_upper(c) {
							if lex_is_const_case(h, lhs, h.ptr) {
								hl = TOKEN_CONSTANT
							}
						}
					}
					member = 0
				} else if hl == TOKEN_VARIABLE {
					p = lex_skip_space_at(h, h.ptr)
					if p < h.end && byte_at(h, p) == '(' {
						hl = TOKEN_FUNCTION
					} else if is_upper(c) {
						hl = php_upper_name(h, lhs, h.ptr)
					}
					// a PHP 8 named call argument - `name:` after `(` or
					// `,`, never `::` - is Zed's argument name capture
					if h.sig_pattern && p < h.end && byte_at(h, p) == ':' &&
						(byte_at(h, p + 1) if p + 1 < h.end else 0) != ':' {
						hl = TOKEN_VARIABLE_PARAMETER
					}
				} else {
					// a declaration keyword primes the name that follows:
					// 1 a function, 2 a class-like, 4 a constant, 7 a
					// namespace; `new` (3) a class, `use` (6) a path
					if hl == TOKEN_KEYWORD_DECLARATION {
						p = h.ptr - lhs
						decl = 1 if p == 8 && (load64(h, lhs) | 0x2020202020202020) == pack64("function") else 2
						if (load32(h, lhs) | 0x20202020) == pack32("cons") {
							decl = 4
						}
						if p == '\t' && (byte_at(h, lhs) | ' ') == 'n' {
							decl = 7
						}
					} else if h.ptr - lhs == 3 {
						p = (load32(h, lhs) | 0x202020) & 0xffffff
						if p == pack32("new") {
							decl = 3
						}
						if p == pack32("use") {
							decl = 6
						}
					}
				}
				if attr == 1 {
					hl = TOKEN_ATTRIBUTE
					attr = 2
				}
				emit(h, hl, lhs, h.ptr)
				h.sig_pattern = false
				continue
			}
			if c == '-' && next == '>' || c == ':' && next == ':' {
				h.ptr += 2
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				decl = 0
				// 2 after `::`, where SCREAMING_CASE names class constants
				member = 2 if c == ':' else 1
				h.sig_pattern = false
				continue
			}
			if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
				// an open paren puts the next bare word in named-argument position
				h.sig_pattern = c == '('
				break reset
			}
			if in_set(c, {',', ':', ';'}) {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				h.sig_pattern = c == ','
				if attr != 0 {
					attr = 1
				}
				break reset
			}
			h.ptr += 1
			hl = TOKEN_ATTRIBUTE if c == '#' && next == '[' else TOKEN_OPERATOR
			// the `>>` that closes a Hack attribute list
			if attr != 0 && c == '>' && next == '>' {
				h.ptr += 1
				hl = TOKEN_ATTRIBUTE
				attr = 0
			}
			emit(h, hl, lhs, h.ptr)
			// `function &name`, the `\` of `new \A\B`, and `const ?int` keep the
			// pending name
			if decl != 0 {
				if !in_set(c, {'&', '?', '\\'}) {
					decl = 0
				}
			}
			member = 0
			continue
		}
		decl = 0
		member = 0
	}
	if h.streaming {
		h.php_stream_decl = decl
		h.php_stream_member = member
	}
}

// Resume the php stream state the previous chunk left: first a heredoc
// body (mode 14) or single-quoted string (mode 15), then - when the chunk
// ended inside PHP code - the code itself up to `?>`. Returns 1 when the
// whole chunk was consumed; on 0 `hl_php` continues from `h.ptr`, in markup
// mode after a `?>`.
php_stream_resume :: proc(h: ^Lexer) -> bool {
	code := h.php_streaming_code == 1
	if h.stream_mode == 14 {
		if php_heredoc_resume(h) {
			return true
		}
		// a heredoc only opens inside code, so its closer continues code
		code = true
	}
	if h.stream_mode == 15 {
		if !php_single_body(h, h.ptr) {
			return true
		}
		h.stream_mode = 0
		code = true
	}
	if !code {
		return false
	}
	php_code(h, true)
	if h.ptr + 1 < h.end && match_at(h, h.ptr, "?>") {
		lhs := h.ptr
		h.ptr += 2
		emit(h, TOKEN_PREPROC, lhs, h.ptr)
		h.php_streaming_code = 2
		return false
	}
	return true
}

// Does the visible text at `p` start markup - a tag, a comment or doctype,
// or a close tag - rather than a bare PHP snippet?
php_looks_like_markup :: proc(h: ^Lexer, p: u32) -> bool {
	if p + 1 >= h.end {
		return false
	}
	if byte_at(h, p) != '<' {
		return false
	}
	c := byte_at(h, p + 1)
	return is_ident_start(c) || c == '!' || c == '/'
}

// Skip every ASCII whitespace byte from `p`, line breaks included, so the
// snippet-versus-markup decision reads the first visible byte wherever
// its line is.
php_skip_whitespace_at :: proc(h: ^Lexer, p: u32) -> u32 {
	p := p
	for p < h.end {
		if !is_space(byte_at(h, p)) {
			break
		}
		p += 1
	}
	return p
}

// `hl_html` starts again after each PHP island: tag, script, and
// style state do not cross it. A modular build must lex each HTML segment
// as a whole body (-1) to match. Only the HTML that ends a stream chunk
// is a stream (`h.php_html_open`), which the next chunk continues.
php_html :: proc(h: ^Lexer) {
	hl_html(h)
}

// A PHP file is markup with `<?php ... ?>` islands; input whose first
// visible line has no opener is a bare code snippet when that line looks
// like PHP (no `<tag` first; any first byte but an uppercase letter, `<`,
// `>`, `&`, or non-ASCII, or one of `$;{}()` in it), else markup. Streaming decides that on the first
// non-blank chunk and keeps the answer in `h.php_streaming_code` - 1 code, 2 markup, 0 undecided - so
// later chunks without an opener stay markup after a `?>`, and blank
// chunks decide nothing, keeping leading empty lines equal to a
// whole-buffer run.
hl_php :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PHP)
	p: u32
	stream_root: bool
	h.live_entering = false
	lex_emit_leading_continuation(h)
	stream_root = checkpoint_begin(h)
	snippet: u32 = 0
	// a `#!` first line is a comment, so a stream decides on the next line
	if h.ptr == h.doc_start && h.ptr + 1 < h.end && match_at(h, h.ptr, "#!") {
		p = h.ptr
		h.ptr = php_line_end_at(h, p)
		emit(h, TOKEN_COMMENT, p, h.ptr)
	}
	out: {
		open := php_find_open(h, h.ptr)
		save_end: u32
		if h.streaming && h.php_streaming_code == 2 {
			if open == h.end {
				php_html(h)
				break out
			}
		} else {
			p = php_skip_whitespace_at(h, h.ptr)
			if p >= h.end {
				emit_gap(h, h.ptr, h.end)
				h.ptr = h.end
				break out
			}
			// a stream sees only the first visible line, so it alone decides snippet or markup
			save_end = php_line_end_at(h, p)
			if open >= save_end {
				if !php_looks_like_markup(h, p) {
					snippet = byte_at(h, p)
					snippet = u32(!is_upper(snippet) && snippet < 0x80 && snippet != '&' && (snippet | 2) != '>')
					for !(snippet != 0 || p >= save_end) {
						snippet = byte_at(h, p)
						snippet = u32(in_set(snippet, {'$', '(', ')', ';', '{', '}'}))
						p += 1
					}
				}
				if snippet == 0 {
					h.php_streaming_code = 2
					if open == h.end {
						php_html(h)
						break out
					}
				}
			}
		}
		for {
			// a snippet has no html or opener before its code
			if snippet == 0 {
				if h.ptr < open {
					save_end = h.end
					h.end = open
					php_html(h)
					h.end = save_end
				}
				if h.ptr >= h.end {
					break
				}
				open = h.ptr
				h.ptr += (3 if byte_at(h, h.ptr + 2) == '=' else 5)
				h.php_html_open = false
				emit(h, TOKEN_PREPROC, open, h.ptr)
			}
			snippet = 0
			php_code(h, false)
			if h.ptr + 1 < h.end && match_at(h, h.ptr, "?>") {
				open = h.ptr
				h.ptr += 2
				emit(h, TOKEN_PREPROC, open, h.ptr)
				h.php_streaming_code = 2
			} else {
				// code only stops at `?>` or `h.end`: the next chunk resumes code
				h.php_streaming_code = 1
				break
			}
			open = php_find_open(h, h.ptr)
		}
	}
	if stream_root {
		h.stream_depth = false
	}
}
