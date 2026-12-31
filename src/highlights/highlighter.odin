// Ported from pierre/packages/highlights/{src/highlights.wat,src/emitter.wat,lib/highlighter.ts,lib/tokens.ts} (Apache-2.0)
// Whole texts and append-only streams. Documents under edit use Live_Tokenizer.
package highlights

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// The scratch state of a lexer run. Reuse one for many texts; use one per thread at a time.
Highlighter :: struct {
	lexer: Lexer,
}

highlighter_create :: proc(allocator := context.allocator) -> ^Highlighter {
	h := new(Highlighter, allocator)
	lexer_init(&h.lexer, allocator)
	return h
}

highlighter_destroy :: proc(h: ^Highlighter) {
	if h == nil do return
	allocator := h.lexer.buffer.allocator
	lexer_deinit(&h.lexer)
	free(h, allocator)
}

// The runs of several lines. The caller owns it, see `line_tokens_destroy`.
Line_Tokens :: struct {
	runs:  []Token_Run, // of all lines, in order
	lines: []u32, // for each line, the index after its last run
}

line_tokens_destroy :: proc(t: ^Line_Tokens, allocator := context.allocator) {
	delete(t.runs, allocator)
	delete(t.lines, allocator)
	t^ = {}
}

line_tokens_get :: proc(t: Line_Tokens, line: int) -> []Token_Run {
	return t.runs[t.lines[line - 1] if line > 0 else 0:t.lines[line]]
}

// Tokenizes a whole text. Lines end at LF or CRLF; the text after the last LF is a line too.
highlight :: proc {
	highlight_utf16,
	highlight_utf8,
}

highlight_utf16 :: proc(h: ^Highlighter, language: Language_Id, text: []u16, allocator := context.allocator) -> Line_Tokens {
	input_begin(&h.lexer)
	pending: u16
	input_append_utf16(&h.lexer, text, &pending)
	input_end(&h.lexer, pending)
	lex_all(&h.lexer, language)
	return records_to_lines(&h.lexer, allocator)
}

highlight_utf8 :: proc(h: ^Highlighter, language: Language_Id, text: string, allocator := context.allocator) -> Line_Tokens {
	input_begin(&h.lexer)
	input_append_valid(&h.lexer, text)
	input_end(&h.lexer)
	lex_all(&h.lexer, language)
	return records_to_lines(&h.lexer, allocator)
}

// How HTML output shows a token type. The zero value adds no markup.
Html_Style :: struct {
	color:         u32, // 0xRRGGBBAA; 0 inherits
	weight:        u16, // 100 to 900; 0 inherits
	italic:        bool,
	strikethrough: bool, // tells styles apart; the text decoration itself comes with .Markup_Strikethrough
}

Html_Theme :: struct {
	foreground, background: u32, // 0xRRGGBBAA; 0 leaves the property out
	styles:                 [Token_Type]Html_Style,
}

// HTML with inline styles, for "copy with syntax highlighting". The caller owns the string.
highlight_html :: proc(
	h: ^Highlighter,
	language: Language_Id,
	text: []u16,
	theme: ^Html_Theme,
	allocator := context.allocator,
) -> string {
	input_begin(&h.lexer)
	pending: u16
	input_append_utf16(&h.lexer, text, &pending)
	input_end(&h.lexer, pending)
	lex_all(&h.lexer, language)

	b := strings.builder_make(allocator)
	strings.write_string(&b, `<pre class="highlights" style="`)
	if theme.background != 0 {
		strings.write_string(&b, "background-color:")
		write_color(&b, theme.background)
		strings.write_byte(&b, ';')
	}
	if theme.foreground != 0 {
		strings.write_string(&b, "color:")
		write_color(&b, theme.foreground)
	}
	strings.write_string(&b, `"><code>`)
	source := input_text(&h.lexer)
	open: Html_Style // the style of the open span
	start: u32
	for record in h.lexer.records {
		if record.end <= start do continue
		type := Token_Type(record.token)
		if style := theme.styles[type]; style != open {
			if open != {} do strings.write_string(&b, "</span>")
			open = style
			if style != {} do write_span(&b, style, type)
		}
		write_escaped(&b, source[start:record.end])
		start = record.end
	}
	if open != {} do strings.write_string(&b, "</span>")
	strings.write_string(&b, "</code></pre>")
	return strings.to_string(b)
}

@(private = "file")
write_color :: proc(b: ^strings.Builder, color: u32) {
	if color & 0xff == 0xff {
		fmt.sbprintf(b, "#%06x", color >> 8)
	} else {
		fmt.sbprintf(b, "#%08x", color)
	}
}

@(private = "file")
write_span :: proc(b: ^strings.Builder, style: Html_Style, type: Token_Type) {
	strings.write_string(b, `<span style="color:`)
	if style.color != 0 {
		write_color(b, style.color)
	} else {
		strings.write_string(b, "inherit")
	}
	if style.italic do strings.write_string(b, ";font-style:italic")
	if style.weight != 0 do fmt.sbprintf(b, ";font-weight:%d", style.weight)
	if type == .Markup_Strikethrough do strings.write_string(b, ";text-decoration:line-through")
	strings.write_string(b, `">`)
}

@(private = "file")
write_escaped :: proc(b: ^strings.Builder, text: string) {
	from := 0
	for i in 0 ..< len(text) {
		entity: string
		switch text[i] {
		case '&':
			entity = "&amp;"
		case '<':
			entity = "&lt;"
		case '>':
			entity = "&gt;"
		case:
			continue
		}
		strings.write_string(b, text[from:i])
		strings.write_string(b, entity)
		from = i + 1
	}
	strings.write_string(b, text[from:])
}

// Tokenizes text that only grows, such as the output of a model. Lines appear once their LF arrives.
Stream_Tokenizer :: struct {
	lexer:     Lexer,
	language:  Language_Id,
	started:   bool,
	tail:      [dynamic]u8, // UTF-8 of the unfinished line; may end inside a code point
	surrogate: u16, // a high surrogate waiting for the next UTF-16 chunk
}

stream_tokenizer_create :: proc(language: Language_Id, allocator := context.allocator) -> ^Stream_Tokenizer {
	t := new(Stream_Tokenizer, allocator)
	lexer_init(&t.lexer, allocator)
	t.language = language
	t.tail.allocator = allocator
	return t
}

stream_tokenizer_destroy :: proc(t: ^Stream_Tokenizer) {
	if t == nil do return
	allocator := t.tail.allocator
	lexer_deinit(&t.lexer)
	delete(t.tail)
	free(t, allocator)
}

// Appends text and returns the lines it completes. Chunks may split code points; both forms can be mixed.
stream_tokenizer_push :: proc {
	stream_tokenizer_push_utf16,
	stream_tokenizer_push_utf8,
}

stream_tokenizer_push_utf16 :: proc(t: ^Stream_Tokenizer, chunk: []u16, allocator := context.allocator) -> Line_Tokens {
	if len(chunk) == 0 do return {}
	// The lexer's buffer is free between runs: encode there, then move the bytes.
	input_begin(&t.lexer)
	input_append_utf16(&t.lexer, chunk, &t.surrogate)
	append(&t.tail, ..t.lexer.buffer[INPUT:])
	return stream_complete_lines(t, allocator)
}

stream_tokenizer_push_utf8 :: proc(t: ^Stream_Tokenizer, chunk: string, allocator := context.allocator) -> Line_Tokens {
	if len(chunk) == 0 do return {}
	stream_flush_surrogate(t)
	append(&t.tail, chunk)
	return stream_complete_lines(t, allocator)
}

// Returns the remaining text as the last lines. The next push starts a new text.
stream_tokenizer_end :: proc(t: ^Stream_Tokenizer, allocator := context.allocator) -> Line_Tokens {
	stream_flush_surrogate(t)
	lines := stream_lex(t, string(t.tail[:]), allocator)
	clear(&t.tail)
	t.started = false
	return lines
}

@(private = "file")
stream_flush_surrogate :: proc(t: ^Stream_Tokenizer) {
	if t.surrogate != 0 do append(&t.tail, "\ufffd")
	t.surrogate = 0
}

@(private = "file")
stream_complete_lines :: proc(t: ^Stream_Tokenizer, allocator: mem.Allocator) -> Line_Tokens {
	size := strings.last_index_byte(string(t.tail[:]), '\n') + 1
	if size == 0 do return {}
	lines := stream_lex(t, string(t.tail[:size]), allocator)
	lines.lines = lines.lines[:len(lines.lines) - 1] // the text after the last LF belongs to the next chunk
	remove_range(&t.tail, 0, size)
	return lines
}

@(private = "file")
stream_lex :: proc(t: ^Stream_Tokenizer, text: string, allocator: mem.Allocator) -> Line_Tokens {
	h := &t.lexer
	input_begin(h)
	input_append_valid(h, text)
	input_end(h)
	h.language = t.language
	chunk_begin(h, !t.started)
	stream_chunk(h, t.language, !t.started)
	chunk_end(h)
	t.started = true
	return records_to_lines(h, allocator)
}

// --- lexer runs ---

@(private)
lex_all :: proc(h: ^Lexer, language: Language_Id) {
	lexer_reset(h)
	h.doc_start = INPUT
	h.streaming, h.stream_reset, h.stream_depth = false, false, false
	h.language = language
	records_begin(h, true)
	sig_reset(h)
	highlight_lang(h, language)
}

// Starts a chunk of a stream whose input is ready. `reset`: it is the first of its text.
@(private)
chunk_begin :: proc(h: ^Lexer, reset: bool) {
	h.doc_start = INPUT if reset else 0
	h.streaming, h.stream_reset, h.stream_depth = true, reset, false
	if reset do lexer_reset(h)
	records_begin(h, reset)
}

@(private)
chunk_end :: proc(h: ^Lexer) {
	records_end(h)
	h.streaming, h.stream_depth = false, false
}

// Appends UTF-8 input; invalid sequences become U+FFFD.
@(private)
input_append_valid :: proc(h: ^Lexer, text: string) {
	if utf8.valid_string(text) {
		input_append(h, text)
		return
	}
	for r in text {
		bytes, n := utf8.encode_rune(r)
		append(&h.buffer, ..bytes[:n])
	}
}

// The UTF-16 length of UTF-8 bytes: one unit for each byte that is not a continuation byte, and a
// second one for each four-byte lead.
@(private)
utf16_length :: proc(bytes: []u8) -> u32 {
	n: u32
	i := 0
	for ; i + 16 <= len(bytes); i += 16 {
		v := mem_load_vec(bytes[i:])
		n += 16 - count_ones(bitmask(vec_eq(v & splat(0xc0), splat(0x80))))
		n += count_ones(bitmask(vec_ge(v, splat(0xf0))))
	}
	for b in bytes[i:] do n += u32(b & 0xc0 != 0x80) + u32(b >= 0xf0)
	return n
}

// Splits the records at line ends and converts their byte offsets.
@(private = "file")
records_to_lines :: proc(h: ^Lexer, allocator: mem.Allocator) -> Line_Tokens {
	runs := make([dynamic]Token_Run, 0, len(h.records) + 16, allocator)
	lines := make([dynamic]u32, allocator)
	source := transmute([]u8)input_text(h)
	first := 0 // the line's first run
	p := 0
	column: u32
	for record in h.records {
		end := min(int(record.end), len(source))
		for end < len(source) && source[end] & 0xc0 == 0x80 do end += 1
		for p < end {
			stop := strings.index_byte(string(source[p:end]), '\n')
			segment := source[p:end] if stop < 0 else source[p:][:stop]
			column += utf16_length(segment)
			p += len(segment)
			line_add_run(&runs, first, column, record)
			if stop < 0 do break
			if p > 0 && source[p - 1] == '\r' && column > 0 do line_trim(&runs, first, column - 1)
			p += 1
			append(&lines, u32(len(runs)))
			first = len(runs)
			column = 0
		}
	}
	append(&lines, u32(len(runs)))
	shrink(&runs)
	shrink(&lines)
	return {runs[:], lines[:]}
}

// Extends the line that starts at runs[first] to `column` with the record's token.
@(private)
line_add_run :: proc(runs: ^[dynamic]Token_Run, first: int, column: u32, record: Record) {
	type := Token_Type(record.token)
	if n := len(runs); n > first {
		last := &runs[n - 1]
		if column <= last.end do return
		if last.type == type && last.language == record.language {
			last.end = column
			return
		}
	} else if column == 0 {
		return
	}
	append(runs, Token_Run{column, type, record.language})
}

@(private = "file")
line_trim :: proc(runs: ^[dynamic]Token_Run, first: int, column: u32) {
	for len(runs) > first {
		n := len(runs)
		before := runs[n - 2].end if n - 1 > first else 0
		if column > before {
			runs[n - 1].end = min(runs[n - 1].end, column)
			return
		}
		pop(runs)
	}
}
