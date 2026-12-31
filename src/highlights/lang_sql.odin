// Ported from pierre/packages/highlights/src/langs/sql.wat (Apache-2.0)
#+private
package highlights

Sql_State :: struct {
	sql_plsql: bool,
}

// Lowercase words `sql_word_hl` does not know. Bits 8-9 capture the next name:
// 1 a routine, 2 a package, 3 a type. Bit 10 (`body`) keeps a capture armed.
plsql_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_CONTROL, "if elsif loop while for exit continue return goto raise forall"},
	{TOKEN_KEYWORD_DECLARATION + 256, "procedure function trigger"},
	{TOKEN_KEYWORD_DECLARATION + 512, "package"},
	{TOKEN_KEYWORD_DECLARATION + 768, "type subtype"},
	{TOKEN_KEYWORD_DECLARATION + 1024, "body"},
	{TOKEN_KEYWORD_DECLARATION, "declare cursor constant pragma record varray nocopy deterministic pipelined"},
	{TOKEN_KEYWORD,
		"begin exception is of out replace alter drop grant revoke view index sequence merge minus " +
		"intersect returning bulk collect open fetch close commit rollback savepoint execute " +
		"immediate others row rows only first last next prior start level nulls key references " +
		"constraint unique check each before after instead partition over cross matched current " +
		"authid"},
	{TOKEN_TYPE_BUILTIN,
		"varchar2 nvarchar2 number int pls_integer binary_integer simple_integer timestamp " +
		"interval clob nclob bfile raw long rowid float numeric smallint binary_float " +
		"binary_double sys_refcursor natural positive xmltype"},
	{TOKEN_CONSTANT_BUILTIN,
		"no_data_found too_many_rows dup_val_on_index value_error zero_divide invalid_number " +
		"cursor_already_open"},
	{TOKEN_VARIABLE_SPECIAL, "sql sqlcode sqlerrm sysdate systimestamp"},
}}

@(init, private = "file")
plsql_words_init :: proc "contextless" () {
	keyword_table_init(&plsql_words)
}

sql_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	c: u32
	w: u64
	n := rhs - lhs
	if n - 2 > 6 {
		if n == 9 {
			w = load64(h, lhs) | 0x2020202020202020
			c = byte_at(h, lhs + 8) | ' '
			if w == pack64("timestam") && c == 'p' {
				return TOKEN_TYPE_BUILTIN
			}
			if w == pack64("partitio") && c == 'n' || w == pack64("returnin") && c == 'g' ||
				w == pack64("intersec") && c == 't' {
				return TOKEN_KEYWORD
			}
		}
		if n == 1 {
			if rhs < h.end && (byte_at(h, lhs) | ' ') == 'e' {
				if byte_at(h, rhs) == '\'' {
					return TOKEN_STRING
				}
			}
		}
		return TOKEN_VARIABLE
	}
	w = (load64(h, lhs) | 0x2020202020202020) & (~u64(0) >> (u64((8 - n) << 3) & 63))
	c = u32(w) & 255
	switch c {
	case 'a':
		if w == pack64("all") || w == pack64("alter") || w == pack64("as") || w == pack64("asc") {
			return TOKEN_KEYWORD
		}
		if w == pack64("and") {
			return TOKEN_KEYWORD_OPERATOR
		}
	case 'b':
		if w == pack64("begin") || w == pack64("by") {
			return TOKEN_KEYWORD
		}
		if w == pack64("between") {
			return TOKEN_KEYWORD_OPERATOR
		}
		if w == pack64("bigint") || w == pack64("blob") || w == pack64("boolean") {
			return TOKEN_TYPE_BUILTIN
		}
	case 'c':
		if w == pack64("check") || w == pack64("column") || w == pack64("commit") || w == pack64("create") ||
			w == pack64("cross") {
			return TOKEN_KEYWORD
		}
		if w == pack64("case") {
			return TOKEN_KEYWORD_CONTROL
		}
		if w == pack64("char") {
			return TOKEN_TYPE_BUILTIN
		}
	case 'd':
		if w == pack64("default") || w == pack64("delete") || w == pack64("desc") || w == pack64("distinct") ||
			w == pack64("drop") {
			return TOKEN_KEYWORD
		}
		if w == pack64("date") || w == pack64("decimal") || w == pack64("double") {
			return TOKEN_TYPE_BUILTIN
		}
	case 'e':
		if w == pack64("end") || w == pack64("except") {
			return TOKEN_KEYWORD
		}
		if w == pack64("exists") {
			return TOKEN_KEYWORD_OPERATOR
		}
		if w == pack64("else") {
			return TOKEN_KEYWORD_CONTROL
		}
	case 'f':
		if w == pack64("foreign") || w == pack64("from") || w == pack64("full") || w == pack64("function") {
			return TOKEN_KEYWORD
		}
		if w == pack64("float") {
			return TOKEN_TYPE_BUILTIN
		}
		if w == pack64("false") {
			return TOKEN_BOOLEAN
		}
	case 'g':
		if w == pack64("grant") || w == pack64("group") {
			return TOKEN_KEYWORD
		}
	case 'h':
		if w == pack64("having") {
			return TOKEN_KEYWORD
		}
	case 'i':
		if w == pack64("index") || w == pack64("inner") || w == pack64("insert") || w == pack64("into") {
			return TOKEN_KEYWORD
		}
		if w == pack64("if") {
			return TOKEN_KEYWORD_CONTROL
		}
		if w == pack64("in") || w == pack64("is") {
			return TOKEN_KEYWORD_OPERATOR
		}
		if w == pack64("int") || w == pack64("integer") || w == pack64("interval") {
			return TOKEN_TYPE_BUILTIN
		}
	case 'j':
		if w == pack64("join") {
			return TOKEN_KEYWORD
		}
		if w == pack64("json") || w == pack64("jsonb") {
			return TOKEN_TYPE_BUILTIN
		}
	case 'k':
		if w == pack64("key") {
			return TOKEN_KEYWORD
		}
	case 'l':
		if w == pack64("left") || w == pack64("limit") {
			return TOKEN_KEYWORD
		}
		if w == pack64("like") {
			return TOKEN_KEYWORD_OPERATOR
		}
	case 'n':
		if w == pack64("not") {
			return TOKEN_KEYWORD_OPERATOR
		}
		if w == pack64("nchar") || w == pack64("numeric") {
			return TOKEN_TYPE_BUILTIN
		}
		if w == pack64("null") {
			return TOKEN_CONSTANT_BUILTIN
		}
	case 'o':
		if w == pack64("offset") || w == pack64("on") || w == pack64("order") || w == pack64("outer") ||
			w == pack64("over") {
			return TOKEN_KEYWORD
		}
		if w == pack64("or") {
			return TOKEN_KEYWORD_OPERATOR
		}
	case 'p':
		if w == pack64("primary") {
			return TOKEN_KEYWORD
		}
	case 'r':
		if w == pack64("replace") || w == pack64("returns") || w == pack64("right") || w == pack64("rollback") {
			return TOKEN_KEYWORD
		}
		if w == pack64("real") {
			return TOKEN_TYPE_BUILTIN
		}
	case 's':
		if w == pack64("select") || w == pack64("set") {
			return TOKEN_KEYWORD
		}
		if w == pack64("smallint") {
			return TOKEN_TYPE_BUILTIN
		}
	case 't':
		if w == pack64("table") || w == pack64("to") {
			return TOKEN_KEYWORD
		}
		if w == pack64("then") {
			return TOKEN_KEYWORD_CONTROL
		}
		if w == pack64("text") || w == pack64("time") {
			return TOKEN_TYPE_BUILTIN
		}
		if w == pack64("true") {
			return TOKEN_BOOLEAN
		}
	case 'u':
		if w == pack64("union") || w == pack64("unique") || w == pack64("update") || w == pack64("using") {
			return TOKEN_KEYWORD
		}
		if w == pack64("uuid") {
			return TOKEN_TYPE_BUILTIN
		}
	case 'v':
		if w == pack64("values") || w == pack64("view") {
			return TOKEN_KEYWORD
		}
		if w == pack64("varchar") {
			return TOKEN_TYPE_BUILTIN
		}
	case 'w':
		if w == pack64("where") || w == pack64("with") {
			return TOKEN_KEYWORD
		}
		if w == pack64("when") {
			return TOKEN_KEYWORD_CONTROL
		}
	}
	return TOKEN_VARIABLE
}

plsql_word_hl :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	v := keyword_value(h, &plsql_words, LOWER_SCRATCH, LOWER_SCRATCH + lex_lower_copy(h, lhs, rhs, LOWER_SCRATCH))
	if i32(v) >= 0 {
		return v
	} else {
		// the table holds every 9-byte `sql_word_hl` word, and PL/SQL has no `E'` strings
		return TOKEN_VARIABLE if rhs - lhs - 2 > 6 else sql_word_hl(h, lhs, rhs)
	}
}

// Streaming checkpoints the closer at `h.end`.
plsql_quote :: proc(h: ^Lexer, p: u32) {
	lhs := h.ptr
	close := byte_in_range(h, p)
	if in_set(close, {'(', '[', '{'}) || close == '<' {
		close += (1 if close == '(' else 2)
	}
	h.ptr = p + 1
	for {
		h.ptr = lex_find_byte(h, h.ptr, close)
		if h.ptr + 1 >= h.end {
			h.ptr = h.end
			emit(h, TOKEN_STRING, lhs, h.ptr)
			stream_set_fixed32(h, close | 0x2700, 2, TOKEN_STRING)
			return
		}
		h.ptr += 1
		if byte_at(h, h.ptr) == '\'' {
			break
		}
	}
	h.ptr += 1
	emit(h, TOKEN_STRING, lhs, h.ptr)
}

sql_dollar_string :: proc(h: ^Lexer) -> bool {
	matched: bool
	lhs := h.ptr
	p := lhs + 1
	if p >= h.end {
		return false
	}
	if byte_at(h, p) != '$' && !is_ident_start(byte_at(h, p)) {
		return false
	}
	for p < h.end {
		if byte_at(h, p) == '$' {
			break
		}
		if !is_ident_continue(byte_at(h, p)) {
			return false
		}
		p += 1
	}
	if p >= h.end || byte_at(h, p) != '$' {
		return false
	}
	delimiter := p + 1
	n := delimiter - lhs
	// width mask for the packed compare below; only read when `n` is 8 or less
	mask := ~u64(0) >> (u64((8 - n) << 3) & 63)
	h.ptr = delimiter
	for {
		candidate := lex_find_byte(h, h.ptr, '$')
		// A tag that no longer fits before `h.end` cannot fit at any later
		// candidate either - candidates only move forward - so the first short
		// one ends the search unterminated. This is also the miss case, where
		// `lex_find_byte` returned `h.end` itself.
		if candidate + n > h.end {
			matched = false
			h.ptr = h.end
			break
		}
		matched = true
		if n <= 8 {
			matched = (load64(h, lhs) & mask) == (load64(h, candidate) & mask)
		} else {
			i: u32 = 0
			for i < n {
				if byte_at(h, lhs + i) != byte_at(h, candidate + i) {
					matched = false
					break
				}
				i += 1
			}
		}
		if matched {
			h.ptr = candidate + n
			break
		}
		h.ptr = candidate + 1
	}
	emit(h, TOKEN_STRING, lhs, h.ptr)
	// the delimiter slot holds 32 bytes, so a longer tag resumes on its tail
	if !matched {
		if n > 32 {
			lhs += n - 32
			n = 32
		}
		stream_set_fixed(h, lhs, n, TOKEN_STRING)
	}
	return true
}

// Whether the name at `lhs` follows INTO or TABLE, through blanks and one
// `schema.` qualifier: there a glued `t(a, b)` is the table and its column
// list rather than a call. The walk back stays on the current line, which
// is where every stream chunk starts, so whole-buffer and line-fed runs
// agree without carrying state.
sql_table_before :: proc(h: ^Lexer, lhs: u32) -> bool {
	w: u32
	p := lhs
	if p > h.src_base && byte_at(h, p - 1) == '.' {
		p -= 1
		for p > h.src_base {
			if !is_ident_continue(byte_at(h, p - 1)) {
				break
			}
			p -= 1
		}
	}
	for p > h.src_base {
		w = byte_at(h, p - 1)
		if !is_blank(w) {
			break
		}
		p -= 1
	}
	w = p
	for p > h.src_base {
		if !is_ident_continue(byte_at(h, p - 1)) {
			break
		}
		p -= 1
	}
	w -= p
	return w == 4 && (load32(h, p) | 0x20202020) == pack32("into") ||
		w == 5 && ((load64(h, p) | 0x2020202020) & 0xffffffffff) == pack64("table")
}

// Saved when a chunk ends and loaded when the next one starts.
Sql_Impl_Carry :: struct #packed {
	expect: u32,
}

// Saved when the main loop stops inside a long line.
Sql_Impl_Locals :: struct #packed {
	expect: u32,
	stream_root: bool,
}

// `temp` is 1 when the token is a T-SQL temp table name, `#name` or
// `##name`. The name after the hashes is re-derived from `next` where it is
// scanned, so no position carries between tokens. Only `expect`, the PL/SQL
// name capture, is checkpointed.
hl_sql_impl :: proc(h: ^Lexer) {
	expect: u32
	stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Sql_Impl_Locals)^
		expect = saved.expect
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.sql_impl
			expect = saved.expect
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Sql_Impl_Locals)^ = {expect = expect, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs := h.ptr
		scan_whitespace(h)
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, h.ptr)
		next := byte_at(h, h.ptr + 1) if h.ptr + 1 < h.end else 0
		p: u32
		if h.sql_plsql {
			if c == ':' && next == '=' || c == '.' && next == '.' {
				h.ptr = lhs + 2
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				continue
			}
			if c == '%' && is_ident_start(next) {
				h.ptr = lhs + 1
				lex_scan_ident(h)
				emit(h, TOKEN_KEYWORD, lhs, h.ptr)
				continue
			}
			if c == '$' {
				h.ptr = lhs + 1
				lex_scan_ident(h)
				emit(h, TOKEN_PREPROC, lhs, h.ptr)
				continue
			}
			if c == '&' {
				p = lhs + u32(next == '&') + 1
				if is_ident_start(byte_in_range(h, p)) {
					h.ptr = p
					lex_scan_ident(h)
					emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
					continue
				}
			}
			if c == '<' && next == '<' {
				h.ptr = lhs + 2
				lex_scan_ident(h)
				if h.ptr > lhs + 2 && byte_in_range(h, h.ptr) == '>' && byte_in_range(h, h.ptr + 1) == '>' {
					h.ptr += 2
					emit(h, TOKEN_LABEL, lhs, h.ptr)
					continue
				}
				h.ptr = lhs
			}
			p = lhs + u32((c | ' ') == 'n')
			// Oracle rejects a blank, tab, or line break as the delimiter
			if (byte_in_range(h, p) | ' ') == 'q' && byte_in_range(h, p + 1) == '\'' && byte_in_range(h, p + 2) > ' ' {
				plsql_quote(h, p + 2)
				continue
			}
			// `#` is a name byte in PL/SQL, never a MySQL comment
			if c == '#' {
				h.ptr = lhs + 1
				emit(h, TOKEN_NONE, lhs, h.ptr)
				continue
			}
		}
		// `#` is MySQL's line comment only where no other dialect gives it
		// a meaning: PostgreSQL's `#>`, `#>>` and `#-` are JSON operators,
		// and a `#`/`##` glued to a name is a T-SQL temp table
		temp := false
		if c == '#' {
			if next == '>' || next == '-' {
				h.ptr += 2
				h.ptr += u32(next == '>' && h.ptr < h.end && byte_at(h, h.ptr) == '>')
				emit(h, TOKEN_OPERATOR, lhs, h.ptr)
				continue
			}
			p = h.ptr + (2 if next == '#' else 1)
			temp = p < h.end && is_ident_start(byte_at(h, p))
		}
		if c == '-' && next == '-' || c == '#' && !temp {
			lex_line_comment(h, 2 if c == '-' else 1, TOKEN_COMMENT)
			continue
		}
		if c == '/' && next == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT)
			continue
		}
		if in_set(c, {'"', '\'', '`'}) {
			// SQL has no backslash escapes: a doubled quote is the escape, so
			// `'It''s'` lexes as a close and a reopen that merge into one
			// string span, and `'C:\'` ends at its closing quote. Multiline,
			// so a body left open at a chunk end resumes as common mode 3.
			lex_raw_string(h, c, true, TOKEN_STRING)
			continue
		}
		if c == '$' {
			if sql_dollar_string(h) {
				continue
			}
			if is_digit(next) {
				h.ptr = lhs + 1
				lex_scan_ident(h)
				emit(h, TOKEN_VARIABLE_SPECIAL, lhs, h.ptr)
				continue
			}
		}
		if is_digit(c) || c == '.' && is_digit(next) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		hl: u32
		// A name is a call only with its `(` glued on - `COUNT(*)`, `NOW()` -
		// since `INSERT INTO t (a, b)` and `CREATE TABLE users (` put a
		// column list after a blank; right after INTO or TABLE, through a
		// schema prefix such as `dbo.`, even a glued list belongs to the
		// table. Temp table names skip the keywords.
		if is_ident_start(c) || temp {
			hl = TOKEN_VARIABLE
			if temp {
				h.ptr += (2 if next == '#' else 1)
				lex_scan_ident(h)
			} else {
				lex_scan_ident(h)
				if h.sql_plsql {
					// a member after `.` is never a keyword: `l_tab.first`
					if lhs <= h.src_base || byte_at(h, lhs - 1) != '.' {
						hl = plsql_word_hl(h, lhs, h.ptr)
					}
					if hl > 255 {
						if hl < 1024 {
							expect = hl >> 8
						}
						hl &= 255
					} else if hl != TOKEN_VARIABLE {
						expect = 0
					}
					if expect != 0 && hl == TOKEN_VARIABLE {
						if byte_in_range(h, h.ptr) == '.' {
							hl = TOKEN_NAMESPACE
						} else {
							hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else (TOKEN_NAMESPACE if expect == 2 else TOKEN_TYPE)
							expect = 0
						}
					}
				} else {
					hl = sql_word_hl(h, lhs, h.ptr)
					if hl != TOKEN_VARIABLE {
						// `sql_word_hl` returns string for the `E` of a PostgreSQL `E'...'` escape string
						if hl == TOKEN_STRING {
							emit(h, hl, lhs, h.ptr)
							lex_string(h, '\'', true, hl)
							continue
						}
						if lhs > h.src_base && byte_at(h, lhs - 1) == '.' {
							hl = TOKEN_VARIABLE
						}
					}
				}
			}
			if hl == TOKEN_VARIABLE && h.ptr < h.end && byte_at(h, h.ptr) == '(' {
				if !sql_table_before(h, lhs) {
					hl = TOKEN_FUNCTION
				}
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if in_set(c, {'$', ':', '?', '@'}) {
			h.ptr += 1
			lex_scan_ident(h)
			hl = TOKEN_VARIABLE_SPECIAL
			if h.ptr == lhs + 1 {
				if next == (':' if c == ':' else '>') {
					h.ptr = lhs + 2
					hl = TOKEN_OPERATOR
				}
			}
			emit(h, hl, lhs, h.ptr)
			continue
		}
		if in_set(c, {'(', ')', '[', ']'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_BRACKET, lhs, h.ptr)
			continue
		}
		if in_set(c, {',', '.', ';'}) {
			h.ptr += 1
			emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
			continue
		}
		if c - '<' <= 2 || c - '+' <= 3 || in_set(c, {'!', '%', '&', '*', '/', '^', '|', '~'}) {
			// `next` is 0 at `h.end`, which matches neither
			h.ptr += (2 if next == '=' || next == c || c == '<' && next == '@' else 1)
			emit(h, TOKEN_OPERATOR, lhs, h.ptr)
			continue
		}
		h.ptr += 1
		emit(h, TOKEN_NONE, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.sql_impl, Sql_Impl_Carry{expect = expect})
		h.stream_depth = false
	}
}

hl_sql :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SQL)
	h.sql_plsql = false
	hl_sql_impl(h)
}
