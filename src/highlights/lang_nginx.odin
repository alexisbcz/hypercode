// Ported from pierre/packages/highlights/src/langs/nginx.wat (Apache-2.0)
#+private
package highlights

// +256: `rewrite` takes a regex first.
nginx_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION, "http server location upstream events stream mail types map geo split_clients limit_except"},
	{TOKEN_KEYWORD_CONTROL, "if return break"},
	{TOKEN_KEYWORD_CONTROL + 256, "rewrite"},
	{TOKEN_KEYWORD_IMPORT, "include"},
}}

@(init, private = "file")
nginx_words_init :: proc "contextless" () {
	keyword_table_init(&nginx_words)
}

// Digit runs with one dot and up to two unit letters (`512k`, `1h30m`).
// `127.0.0.1` stays text.
nginx_is_size :: proc(h: ^Lexer, lhs, rhs: u32) -> bool {
	lhs := lhs
	dot: bool
	units: u32
	for {
		if lhs >= rhs {
			return true
		}
		c := byte_at(h, lhs)
		lhs += 1
		if is_digit(c) {
			units = 0
			continue
		}
		if c == '.' {
			if dot || units != 0 {
				break
			}
			dot = true
			if lhs < rhs && is_digit(byte_at(h, lhs)) {
				continue
			}
			break
		}
		if !is_letter(c) {
			break
		}
		units += 1
		if units > 2 {
			break
		}
	}
	return false
}

// Saved when a chunk ends and loaded when the next one starts.
Nginx_Carry :: struct #packed {
	expect, open: u32,
}

// Saved when the main loop stops inside a long line.
Nginx_Locals :: struct #packed {
	expect, open, miss: u32,
	stream_root: bool,
}

// `expect`: 0 before a directive, 1 in arguments, 2 before a regex. `open`: the
// quote of a string still open at the chunk end.
hl_nginx :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_NGINX)
	expect, open, miss: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Nginx_Locals)^
		expect = saved.expect
		open = saved.open
		miss = saved.miss
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.nginx
			expect = saved.expect
			open = saved.open
		}
		miss = 0
		if open != 0 {
			if env_quoted(h, open, true, h.ptr) {
				open = 0
			}
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Nginx_Locals)^ = {expect = expect, open = open, miss = miss, stream_root = stream_root}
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
		h.ptr = lhs + 1
		if c == '#' {
			h.ptr = lhs
			lex_line_comment(h, 1, TOKEN_COMMENT)
			continue
		}
		if c == ';' {
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			expect = 0
			continue
		}
		if c == '{' || c == '}' {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			expect = 0
			continue
		}
		if c == '"' || c == '\'' {
			open = 0 if env_quoted(h, c, true, lhs) else c
			expect = 1
			continue
		}
		if c == '$' {
			h.ptr = lhs
			miss = env_dollar(h, h.end, TOKEN_NONE, miss)
			expect = 1
			continue
		}
		if expect == 2 && c != ')' {
			depth: u32 = 0
			h.ptr = lhs
			for h.ptr < h.end {
				c = byte_at(h, h.ptr)
				if c <= ' ' || c == ';' || c == '{' {
					break
				}
				if c == ')' {
					if depth == 0 {
						break
					}
					depth -= 1
				}
				if c == '(' {
					depth += 1
				}
				if c == '\\' && byte_in_range(h, h.ptr + 1) > ' ' {
					h.ptr += 1
				}
				h.ptr += 1
			}
			emit(h, TOKEN_STRING_REGEX, lhs, h.ptr)
			expect = 1
			continue
		}
		if c == '(' || c == ')' {
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		hl: u32
		p: u32
		// a `~` other than `^~` makes the next argument a regex
		if in_set(c, {'!', '=', '~'}) || c == '^' && byte_in_range(h, h.ptr) == '~' {
			hl = u32(c == '~')
			for {
				p = byte_in_range(h, h.ptr)
				if !in_set(p, {'!', '*', '=', '~'}) {
					break
				}
				if p == '~' {
					hl = u32(c != '^')
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			expect = hl + 1
			continue
		}
		for h.ptr < h.end {
			p = byte_at(h, h.ptr)
			if p <= ' ' {
				break
			}
			if in_set(p, {'"', '$', '\'', '(', ')', ';', '{', '}'}) {
				break
			}
			h.ptr += 1
		}
		if expect == 0 && (c == '_' || is_letter(c)) {
			hl = keyword_value(h, &nginx_words, lhs, h.ptr)
			if i32(hl) < 0 {
				hl = TOKEN_KEYWORD
			}
			emit(h, hl & 0xff, lhs, h.ptr)
			expect = 2 if (hl >> 8) != 0 else 1
			continue
		}
		expect = 1
		p = h.ptr - lhs
		hl = TOKEN_NONE
		if is_digit(c) && nginx_is_size(h, lhs, h.ptr) {
			hl = TOKEN_NUMBER
		}
		if p == 2 && match_at(h, lhs, "on") || p == 3 && match_at(h, lhs, "off") {
			hl = TOKEN_BOOLEAN
		}
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.nginx, Nginx_Carry{expect = expect, open = open})
		h.stream_depth = false
	}
}
