// Ported from pierre/packages/highlights/src/langs/csv.wat (Apache-2.0)
#+private
package highlights

hl_csv :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CSV)
	hl_csv_impl(h, ',', true)
}

// TSV (IANA text/tab-separated-values) has no quoting: a quote is data.
hl_tsv :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TSV)
	hl_csv_impl(h, 9, false)
}

// Rainbow columns: field `col` takes entry `col` mod 8 of a cycle of token
// kinds that most bundled themes color differently, so adjacent columns
// stay apart without a parser for the cell contents.
csv_column_tok :: proc(col: u32) -> u32 {
	// one token byte per column, lowest byte first; i64.shr_u takes its
	// count mod 64, so the shift selects byte `col` mod 8
	return u32((((u64(TOKEN_STRING) | (u64(TOKEN_TYPE) << 8)) | ((u64(TOKEN_KEYWORD) << 16) | (u64(TOKEN_NUMBER) << 24))) |
		(((u64(TOKEN_FUNCTION) << 32) | (u64(TOKEN_OPERATOR) << 40)) |
			((u64(TOKEN_PROPERTY) << 48) | (u64(TOKEN_VARIABLE_SPECIAL) << 56)))) >> (u64(col << 3) & 63)) & 255
}

// Saved when a chunk ends and loaded when the next one starts.
Csv_Impl_Carry :: struct #packed {
	col: u32,
	quoted: bool,
}

// Saved when the main loop stops inside a long line.
Csv_Impl_Locals :: struct #packed {
	delim, col: u32,
	quoting, quoted, stream_root: bool,
}

// Delimiter-separated values. Each field takes its column's color and each
// delimiter is punctuation. With `quoting` (RFC 4180), a field that starts
// with `"` runs to the next lone `"`, across delimiters and line breaks; a
// doubled `""` inside it is an escape. `col` and `quoted` carry over between
// stream chunks, so a quoted line break keeps the next line's columns.
hl_csv_impl :: proc(h: ^Lexer, delim: u32, quoting: bool) {
	delim := delim
	quoting := quoting
	col: u32
	quoted, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Csv_Impl_Locals)^
		delim = saved.delim
		quoting = saved.quoting
		col = saved.col
		quoted = saved.quoted
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.csv_impl
			col = saved.col
			quoted = saved.quoted
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Csv_Impl_Locals)^ = {delim = delim, quoting = quoting, col = col, quoted = quoted,
				stream_root = stream_root}
			h.live_suspended = true
			return
		}
		if h.ptr >= h.end {
			break
		}
		lhs := h.ptr
		tok := csv_column_tok(col)
		c := byte_at(h, h.ptr)
		next: {
			p: u32
			if quoted {
				p = scan_find_special(h, h.ptr, h.end, '"', false, true)
				emit(h, tok, lhs, p)
				h.ptr = p
				if p >= h.end {
					break
				}
				// a line break inside quotes continues the field on the next line
				if byte_at(h, p) != '"' {
					h.ptr = p + 1
					emit_gap(h, p, h.ptr)
					break next
				}
				if p + 1 < h.end && byte_at(h, p + 1) == '"' {
					h.ptr = p + 2
					emit(h, TOKEN_STRING_ESCAPE, p, h.ptr)
					break next
				}
				h.ptr = p + 1
				emit(h, tok, p, h.ptr)
				quoted = false
				break next
			}
			if c == delim {
				h.ptr += 1
				emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
				col += 1
				break next
			}
			// LF, CRLF, or a lone CR ends the record. Live documents split
			// lines at a lone CR too, so every mode resets the column there.
			if is_newline(c) {
				h.ptr += 1
				if c == '\r' && h.ptr < h.end && byte_at(h, h.ptr) == '\n' {
					h.ptr += 1
				}
				emit_gap(h, lhs, h.ptr)
				col = 0
				break next
			}
			if quoting && c == '"' {
				h.ptr += 1
				emit(h, tok, lhs, h.ptr)
				quoted = true
				break next
			}
			// unquoted text, or stray text after a closing quote, runs to the
			// delimiter or the line break
			p = scan_find3(h, h.ptr, delim, '\n', '\r')
			emit(h, tok, lhs, p)
			h.ptr = p
		}
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.csv_impl, Csv_Impl_Carry{col = col, quoted = quoted})
		h.stream_depth = false
	}
}
