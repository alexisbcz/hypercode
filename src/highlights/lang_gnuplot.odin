// Ported from pierre/packages/highlights/src/langs/gnuplot.wat (Apache-2.0)
#+private
package highlights

// Group order is the dispatch order in `hl_gnuplot`. Axis-prefixed `set` options
// (`xlabel`, `y2range`) hold the bare option.
gnuplot_words := Keyword_Table{groups = {
	// 1: an option follows
	{0, "set unset show"},
	// 2: plot modifiers follow
	{0, "plot splot replot fit"},
	// 3: other commands
	{0,
		"load print printerr pause reset call cd clear exit quit help save eval system shell pwd " +
		"reread refresh history bind array import test undefine toggle"},
	// 4: control flow
	{0, "if else do for while break continue in sum"},
	// 5: `set` options
	{0,
		"terminal term output label range tics data zeroaxis key grid style logscale log format " +
		"border origin multiplot samples isosamples view pm3d palette colorbox datafile arrow " +
		"object boxwidth autoscale contour dgrid3d polar parametric margins lmargin rmargin " +
		"tmargin bmargin timefmt table encoding mouse decimalsign dummy angles"},
	// 6: plot modifiers, which are also `set` options
	{0,
		"using with title notitle index every smooth axes via linewidth lw linecolor lc linetype " +
		"lt pointtype pt ps dt linestyle ls fillstyle fs fill rgb font offset size binary matrix"},
	// 7: plot styles
	{0,
		"lines points linespoints lp dots impulses boxes histograms steps errorbars yerrorbars " +
		"xerrorbars filledcurves vectors labels candlesticks"},
	// 8: constants
	{0, "pi NaN"},
	// 9 and 10: abbreviations of groups 1 and 2, commands only
	{0, "se"},
	{0, "sp rep"},
}}

@(init, private = "file")
gnuplot_words_init :: proc "contextless" () {
	keyword_table_init(&gnuplot_words)
}

// Returns 4 when the input ends right after a `\` join, so the comment goes
// on in the next stream chunk.
gnuplot_comment :: proc(h: ^Lexer) -> u32 {
	for {
		lhs := h.ptr
		scan_to_line_end(h)
		emit(h, TOKEN_COMMENT, lhs, h.ptr)
		if h.ptr >= h.end || h.ptr <= lhs {
			break
		}
		if byte_at(h, h.ptr - 1) != '\\' {
			break
		}
		lhs = h.ptr
		h.ptr = lhs + 1 + u32(byte_at(h, lhs) == '\r' && byte_in_range(h, lhs + 1) == '\n')
		emit_gap(h, lhs, h.ptr)
		if h.ptr < h.end {
			continue
		}
		return 4
	}
	return 0
}

// Saved when a chunk ends and loaded when the next one starts.
Gnuplot_Carry :: struct #packed {
	stmt: bool,
	cmd: u32,
}

// Saved when the main loop stops inside a long line.
Gnuplot_Locals :: struct #packed {
	stmt, stream_root: bool,
	cmd: u32,
}

// `stmt`: 1 at a statement start. `cmd`: 1 after `set`, `unset`, or `show`, 2 in
// a plot or fit command (one-letter modifiers count), 3 in a function's
// parameters, 4 at a chunk end inside a joined comment.
hl_gnuplot :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GNUPLOT)
	stmt: bool
	cmd: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Gnuplot_Locals)^
		stmt = saved.stmt
		cmd = saved.cmd
		stream_root = saved.stream_root
	} else {
		stmt = true
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.gnuplot
			stmt = saved.stmt
			cmd = saved.cmd
		}
		if cmd == 4 {
			cmd = gnuplot_comment(h)
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Gnuplot_Locals)^ = {stmt = stmt, cmd = cmd, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		gap := h.ptr
		scan_whitespace(h)
		if lex_gap_has_break(h, gap, h.ptr) {
			stmt = true
			cmd = 0
		}
		emit_gap(h, gap, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		at_stmt := stmt
		stmt = false
		if c == '#' {
			cmd = gnuplot_comment(h)
			continue
		}
		if c == '"' {
			lex_string(h, '"', false, TOKEN_STRING)
			continue
		}
		if c == '\'' {
			lex_raw_string(h, '\'', false, TOKEN_STRING)
			continue
		}
		if c == '`' {
			lex_raw_string(h, '`', false, TOKEN_STRING_SPECIAL)
			continue
		}
		if c == '\\' {
			if docker_line_join(h) {
				continue
			}
		}
		rhs: u32
		p: u32
		if (c == '$' || c == '@') && is_ident_continue(c2) {
			h.ptr = lhs + 1
			scan_ident_run(h, '_')
			emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
			p = lex_skip_space_at(h, h.ptr)
			if at_stmt && byte_in_range(h, p) == '<' && byte_in_range(h, p + 1) == '<' {
				rhs = lex_skip_space_at(h, p + 2)
				if is_ident_start(byte_in_range(h, rhs)) {
					emit_gap(h, h.ptr, p)
					h.ptr = p + 2
					emit(h, TOKEN_OPERATOR, p, h.ptr)
					emit_gap(h, h.ptr, rhs)
					h.ptr = rhs
					scan_ident_run(h, '_')
					emit(h, TOKEN_CONSTANT, rhs, h.ptr)
					// with more text after the delimiter, the main loop lexes the skipped blanks
					p = h.ptr
					stmt = docker_heredoc(h, p, rhs, p - rhs, false)
					if !stmt {
						h.ptr = p
					}
				}
			}
			continue
		}
		if c >= 0x80 || is_letter(c) || c == '_' {
			scan_ident_run(h, '_')
			rhs = h.ptr
			pc := byte_in_range(h, lex_skip_space_at(h, rhs))
			g := keyword_group(h, &gnuplot_words, lhs, rhs)
			if cmd == 1 && g == 0 {
				p = lhs + u32(c == 'm')
				if match_at(h, p, "cb") {
					p += 2
				} else if byte_at(h, p) - 'x' <= 2 {
					p += 1
					p += u32(byte_at(h, p) == '2')
				}
				if p < rhs {
					g = keyword_group(h, &gnuplot_words, p, rhs)
				}
			}
			hl := TOKEN_VARIABLE
			if at_stmt {
				if g == 0 {
					if c == 'p' && rhs == lhs + 1 {
						g = 10
					}
					if rhs == lhs + 5 && match_at(h, lhs, "stat") && byte_at(h, lhs + 4) == 's' {
						g = 11
					}
				}
				if g >= 9 {
					g = g - 8 if pc != '=' && pc != '(' else 0
				}
				if g != 0 && g <= 3 {
					hl = TOKEN_KEYWORD
					cmd = g if g <= 2 else 0
				}
				if g == 0 && pc == '(' {
					hl = TOKEN_FUNCTION_DEFINITION
					cmd = 3
				}
			} else if cmd == 1 {
				if g >= 5 && g <= 6 {
					hl = TOKEN_PROPERTY
				}
				cmd = 0
			} else if cmd == 3 {
				hl = TOKEN_VARIABLE_PARAMETER
			} else {
				if g == 6 {
					hl = TOKEN_ATTRIBUTE
				}
				// `l` and `p` may end an item, but not the `t` in `sin(t)`
				if cmd == 2 && rhs == lhs + 1 && in_set(c, {'l', 'p', 't', 'u', 'w'}) {
					if !in_set(pc, {'!', '%', '&', '(', ')', '*', '+', '-', '/', ':', '<', '=', '>', '?', ']', '^', '|', '~'}) if c == 'l' ||
						c == 'p' else is_ident_continue(pc) || in_set(pc, {'"', '\'', '('}) {
						hl = TOKEN_ATTRIBUTE
					}
				}
				if pc == '(' && hl != TOKEN_ATTRIBUTE {
					hl = TOKEN_FUNCTION
				}
				if g == 7 {
					hl = TOKEN_CONSTANT
				}
			}
			if g == 4 {
				hl = TOKEN_KEYWORD_CONTROL
				// `else if`, `do for`: a statement still starts after the word
				stmt = at_stmt
			}
			if g == 8 {
				hl = TOKEN_CONSTANT_BUILTIN
			}
			emit(h, hl, lhs, rhs)
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		h.ptr = lhs + 1
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			if c == '{' || c == '}' {
				stmt = true
				cmd = 0
			}
			if c == ')' && cmd == 3 {
				cmd = 0
			}
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if in_set(c, {',', ':', ';'}) {
			if c == ';' {
				stmt = true
				cmd = 0
			}
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '.', '/', '<', '=', '>', '?', '^', '|', '~'}) {
			for {
				c = byte_in_range(h, h.ptr)
				if !in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
					break
				}
				h.ptr += 1
			}
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, h.ptr, h.end)
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.gnuplot, Gnuplot_Carry{stmt = stmt, cmd = cmd})
		h.stream_depth = false
	}
}
