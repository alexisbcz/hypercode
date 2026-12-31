// Ported from pierre/packages/highlights/src/langs/gherkin.wat (Apache-2.0)
#+private
package highlights

// group 1 opens a section with `:` right after it; group 2 starts a step
gherkin_words := Keyword_Table{groups = {
	{0, "Feature Background Rule Scenario Example Examples Scenarios Ability"},
	{0, "Given When Then And But"},
}}

@(init, private = "file")
gherkin_words_init :: proc "contextless" () {
	keyword_table_init(&gherkin_words)
}

// Saved when the main loop stops inside a long line.
Gherkin_Locals :: struct #packed {
	head, row, stream_root: bool,
	no_gt: u32,
}

// `head`: 1 at a line start. `row`: 1 in a table row. Doc strings span lines
// through the shared line-delimiter stream mode.
hl_gherkin :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GHERKIN)
	head, row: bool
	no_gt: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Gherkin_Locals)^
		head = saved.head
		row = saved.row
		no_gt = saved.no_gt
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		head = true
		row = false
		no_gt = 0
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Gherkin_Locals)^ = {head = head, row = row, no_gt = no_gt, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			head = true
			row = false
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		p: u32
		if head {
			head = false
			if c == '#' {
				lex_line_comment(h, 1, TOKEN_COMMENT)
				continue
			}
			row = c == '|'
			if (c == '"' || c == '`') && c2 == c && byte_in_range(h, lhs + 2) == c {
				scan_to_line_end(h)
				emit(h, TOKEN_STRING, lhs, h.ptr)
				head = docker_heredoc(h, h.ptr, lhs, 3, true)
				continue
			}
			if c == '*' && is_blank(c2) {
				h.ptr = lhs + 1
				emit(h, TOKEN_KEYWORD, lhs, h.ptr)
				continue
			}
			if is_name_start(c) {
				scan_ident_run(h, '-')
				rhs := h.ptr
				g := keyword_group(h, &gherkin_words, lhs, rhs)
				c2 = byte_in_range(h, rhs)
				if g == 1 {
					if c2 == ' ' && (match_at(h, rhs, " Outline") || match_at(h, rhs + 1, "Template")) {
						p = rhs + (8 if byte_at(h, rhs + 1) == 'O' else 9)
						if p <= h.end {
							rhs = p
							c2 = byte_in_range(h, rhs)
						}
					}
					if c2 == ':' {
						h.ptr = rhs + 1
						emit(h, TOKEN_KEYWORD_DECLARATION, lhs, h.ptr)
						p = lex_skip_space_at(h, h.ptr)
						emit_gap(h, h.ptr, p)
						h.ptr = p
						scan_to_line_end(h)
						emit(h, TOKEN_TITLE, p, h.ptr)
						continue
					}
					h.ptr = rhs
				}
				if g == 2 && !is_ident_continue(c2) {
					emit(h, TOKEN_KEYWORD, lhs, rhs)
					continue
				}
				emit(h, TOKEN_NONE, lhs, rhs)
				continue
			}
		}
		if c == '@' {
			h.ptr = lhs + 1
			scan_ident_run(h, '-')
			emit(h, TOKEN_ATTRIBUTE, lhs, h.ptr)
			continue
		}
		// words take in their apostrophes, so a quote here opens a one-line string
		if c == '"' || c == '\'' {
			h.ptr = lhs + 1
			bicep_string_body(h, c, lhs, TOKEN_STRING, 1)
			continue
		}
		if c == '<' {
			// `no_gt`: where a `>` search failed, so later `<` before it do not search again
			if lhs >= no_gt && is_ident_start(c2) {
				p = scan_find_special(h, lhs + 1, h.end, '>', false, true)
				if byte_in_range(h, p) == '>' {
					h.ptr = p + 1
					emit(h, TOKEN_VARIABLE, lhs, h.ptr)
					continue
				}
				no_gt = p
			}
		}
		if row {
			if c == '|' {
				h.ptr = lhs + 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				continue
			}
			if c == '\\' && in_set(c2, {'\\', 'n', '|'}) {
				h.ptr = lhs + 2
				emit(h, TOKEN_STRING_ESCAPE, lhs, h.ptr)
				continue
			}
		}
		if is_digit(c) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		if is_name_start(c) {
			scan_ident_run(h, '\'')
			emit(h, TOKEN_NONE, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		h.stream_depth = false
	}
}
