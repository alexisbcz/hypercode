// Ported from pierre/packages/diffs/src/components/FileStream.ts (Apache-2.0)
// A file that is shown while its text arrives. The host pushes chunks; the rows for them appear in the next frame.
//
// Lines are highlighted when they are complete. The last, unfinished line is plain text until then.
package diffs

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "hc:base"
import "hc:dom"
import "hc:highlights"

File_Stream_Options :: struct {
	using code:          Base_Code_Options,
	lang:                Supported_Languages, // "" is plain text
	starting_line_index: Maybe(int), // the number of the first line, 1

	data:                rawptr,
	on_pre_render:       proc(data: rawptr, stream: ^File_Stream),
	on_post_render:      proc(data: rawptr, stream: ^File_Stream),
	on_stream_start:     proc(data: rawptr),
	on_stream_write:     proc(data: rawptr, chunk: string),
	on_stream_close:     proc(data: rawptr),
	on_stream_abort:     proc(data: rawptr, reason: string),
}

@(private = "file")
Complete_Line :: struct {
	text: []u16, // owned, without its LF
	runs: []highlights.Token_Run, // owned
	last: bool, // the end of the text: no LF follows
}

File_Stream :: struct {
	using shell:    Component_Shell,
	options:        File_Stream_Options, // read-only
	parent:         ^dom.Element, // retained until the container is in it
	tokenizer:      ^highlights.Stream_Tokenizer, // nil while nothing is streamed
	utf8_tail:      [dynamic]u8, // a character that was cut by the end of a chunk
	tail:           [dynamic]u16, // the unfinished line
	tail_dirty:     bool,
	queued:         [dynamic]Complete_Line, // not rendered yet
	open_rows:      [dynamic]^dom.Element, // of the unfinished line: a lone CR in it starts another row
	line_number:    int, // of the next row
	row_count:      int,
	gutter_element: ^dom.Element,
	content:        ^dom.Element,
	prepared:       bool, // the elements are ready for the current stream
	closed:         bool, // the text is complete
}

// Destroy it with file_stream_destroy. Strings in `options` are borrowed as long as the stream.
file_stream_create :: proc(doc: ^dom.Document, options: File_Stream_Options) -> ^File_Stream {
	heap := runtime.heap_allocator()
	s := new(File_Stream, heap)
	s.options = options
	shell_init(&s.shell, doc, .File, s, nil)
	s.utf8_tail.allocator, s.tail.allocator, s.queued.allocator, s.open_rows.allocator = heap, heap, heap, heap
	return s
}

file_stream_destroy :: proc(s: ^File_Stream) {
	if s == nil do return
	file_stream_clean_up(s)
	drop_text(s)
	if s.parent != nil do dom.node_release(s.parent)
	delete(s.utf8_tail)
	delete(s.tail)
	delete(s.queued)
	delete(s.open_rows)
	container := s.container != nil ? dom.node_retain(s.container) : nil
	shell_clean_up(&s.shell)
	shell_destroy(&s.shell)
	if container != nil {
		if container.parent != nil do dom.remove(container)
		dom.node_release(container)
	}
	free(s, runtime.heap_allocator())
}

// Stops the stream. What was rendered stays.
file_stream_clean_up :: proc(s: ^File_Stream) {
	dequeue_render(s, render_stream)
	cancel_theme_wait(s)
	highlights.stream_tokenizer_destroy(s.tokenizer)
	s.tokenizer = nil
}

// Starts a new text, in place of the one before. The container is appended to `parent` unless it already has one.
file_stream_setup :: proc(s: ^File_Stream, parent: ^dom.Element) {
	file_stream_clean_up(s)
	drop_text(s)
	retained := dom.node_retain(parent)
	if s.parent != nil do dom.node_release(s.parent)
	s.parent = retained
	s.prepared, s.closed = false, false
	s.tokenizer = highlights.stream_tokenizer_create(resolve_highlight_language(s.options.lang == "" ? "text" : s.options.lang), runtime.heap_allocator())
	if s.options.on_stream_start != nil do s.options.on_stream_start(s.options.data)
	queue_render(s.doc, s, render_stream)
}

// Adds text. A character may be split between two chunks.
file_stream_write :: proc(s: ^File_Stream, chunk: string) {
	if s.tokenizer == nil || s.closed do return
	append(&s.utf8_tail, chunk)
	complete := len(s.utf8_tail)
	for back in 1 ..= min(3, complete) {
		if !utf8.rune_start(s.utf8_tail[complete - back]) do continue
		if !utf8.full_rune(s.utf8_tail[complete - back:]) do complete -= back
		break
	}
	push_text(s, string(s.utf8_tail[:complete]))
	remove_range(&s.utf8_tail, 0, complete)
	queue_render(s.doc, s, render_stream)
	if s.options.on_stream_write != nil do s.options.on_stream_write(s.options.data, chunk)
}

// The text is complete.
file_stream_close :: proc(s: ^File_Stream) {
	if s.tokenizer == nil || s.closed do return
	if len(s.utf8_tail) > 0 do push_text(s, string(s.utf8_tail[:]))
	clear(&s.utf8_tail)
	heap := runtime.heap_allocator()
	tokens := highlights.stream_tokenizer_end(s.tokenizer, heap)
	take_lines(s, tokens, true)
	highlights.line_tokens_destroy(&tokens, heap)
	s.closed = true
	queue_render(s.doc, s, render_stream)
	if s.options.on_stream_close != nil do s.options.on_stream_close(s.options.data)
}

// Stops before the end. What arrived so far stays on screen.
file_stream_abort :: proc(s: ^File_Stream, reason := "") {
	if s.tokenizer == nil do return
	highlights.stream_tokenizer_destroy(s.tokenizer)
	s.tokenizer = nil
	if s.options.on_stream_abort != nil do s.options.on_stream_abort(s.options.data, reason)
}

file_stream_set_theme_type :: proc(s: ^File_Stream, theme_type: Theme_Types) {
	if s.options.theme_type == theme_type do return
	s.options.theme_type = theme_type
	shell_apply_cached_theme(&s.shell, theme_type, effective_theme(s.options.theme))
}

@(private = "file")
drop_text :: proc(s: ^File_Stream) {
	for line in s.queued do free_line(line)
	clear(&s.queued)
	clear(&s.tail)
	clear(&s.utf8_tail)
	s.tail_dirty = false
}

@(private = "file")
free_line :: proc(line: Complete_Line) {
	delete(line.text, runtime.heap_allocator())
	delete(line.runs, runtime.heap_allocator())
}

@(private = "file")
push_text :: proc(s: ^File_Stream, text: string) {
	if text == "" do return
	heap := runtime.heap_allocator()
	units := transmute([]u16)base.string_to_utf16(text, heap)
	defer delete(units, heap)
	append(&s.tail, ..units)
	s.tail_dirty = true
	tokens := highlights.stream_tokenizer_push(s.tokenizer, units, heap)
	take_lines(s, tokens, false)
	highlights.line_tokens_destroy(&tokens, heap)
}

// Moves the lines that got their tokens from the tail to the queue.
@(private = "file")
take_lines :: proc(s: ^File_Stream, tokens: highlights.Line_Tokens, all: bool) {
	heap := runtime.heap_allocator()
	start := 0
	for _, i in tokens.lines {
		end := start
		for end < len(s.tail) && s.tail[end] != '\n' do end += 1
		// The rest stays the tail, and only gets its colors.
		last := end == len(s.tail)
		if last && !all do break
		line := Complete_Line{make([]u16, end - start, heap), nil, last}
		copy(line.text, s.tail[start:end])
		limit := s.options.tokenize_max_line_length.? or_else DEFAULT_TOKENIZE_MAX_LINE_LENGTH
		if limit <= 0 || len(line.text) <= limit {
			runs := highlights.line_tokens_get(tokens, i)
			line.runs = make([]highlights.Token_Run, len(runs), heap)
			copy(line.runs, runs)
		}
		append(&s.queued, line)
		start = end + 1
		if last {
			start = end
			break
		}
	}
	remove_range(&s.tail, 0, start)
	s.tail_dirty = true
}

@(private = "file")
render_stream :: proc(data: rawptr, _: f64) {
	s := (^File_Stream)(data)
	o := &s.options
	if !s.prepared && !prepare_elements(s) do return
	if o.on_pre_render != nil do o.on_pre_render(o.data, s)
	for line in s.queued {
		write_line(s, line.text, line.runs, !line.last, line.last)
		if !line.last {
			clear(&s.open_rows)
			append_row(s)
		}
		free_line(line)
	}
	clear(&s.queued)
	if s.tail_dirty && len(s.tail) > 0 do write_line(s, s.tail[:], nil, false, s.closed)
	s.tail_dirty = false
	if s.row_count > 0 {
		span := strings.concatenate({"span ", int_text(s.row_count)}, context.temp_allocator)
		dom.style_set(s.gutter_element, .Grid_Row, span)
		dom.style_set(s.content, .Grid_Row, span)
	}
	if s.closed {
		highlights.stream_tokenizer_destroy(s.tokenizer)
		s.tokenizer = nil
	}
	if o.on_post_render != nil do o.on_post_render(o.data, s)
}

// Empties the view for a new stream. False while the theme loads; the render comes again then.
@(private = "file")
prepare_elements :: proc(s: ^File_Stream) -> bool {
	theme := effective_theme(s.options.theme)
	styles, base_type, loaded := get_theme_styles(theme)
	if !loaded {
		wait_for_theme(s, theme, proc(owner: rawptr) {
			stream := (^File_Stream)(owner)
			queue_render(stream.doc, stream, render_stream)
		})
		return false
	}
	placed := s.container != nil && s.container.parent != nil
	shell_set_container(&s.shell, nil, placed ? nil : s.parent, s.options.unsafe_css, nil, nil)
	shell_apply_theme(&s.shell, styles, s.options.theme_type, base_type, theme)
	pre := shell_get_or_create_pre(&s.shell)
	shell_apply_pre_properties(&s.shell, {type = .File, disable_background = true, disable_line_numbers = s.options.disable_line_numbers, overflow = s.options.overflow})
	shell_inject_unsafe_css(&s.shell, s.options.unsafe_css)
	dom.clear_children(pre)
	code := create_div(s.doc, "data-code")
	s.gutter_element, s.content = create_div(s.doc, "data-gutter"), create_div(s.doc, "data-content")
	dom.append_child(code, s.gutter_element)
	dom.append_child(code, s.content)
	dom.append_child(pre, code)
	clear(&s.open_rows)
	s.row_count = 0
	s.line_number = s.options.starting_line_index.? or_else 1
	s.prepared = true
	return true
}

@(private = "file")
append_row :: proc(s: ^File_Stream) {
	number, index := int_text(s.line_number), int_text(s.line_number - 1)
	gutter := create_div(s.doc, "data-column-number", number)
	dom.set_attribute(gutter, "data-line-type", "context")
	dom.set_attribute(gutter, "data-line-index", index)
	label := dom.create_element(s.doc, "span")
	dom.set_attribute(label, "data-line-number-content", "")
	dom.append_child(label, dom.create_text(s.doc, base.string_to_utf16(number, context.temp_allocator)))
	dom.append_child(gutter, label)
	line := create_div(s.doc, "data-line", number)
	dom.set_attribute(line, "data-line-type", "context")
	dom.set_attribute(line, "data-line-index", index)
	dom.append_child(line, dom.create_element(s.doc, "br"))
	dom.append_child(s.gutter_element, gutter)
	dom.append_child(s.content, line)
	append(&s.open_rows, line)
	s.line_number += 1
	s.row_count += 1
}

// Writes the unfinished line over what its rows had. A CR ends a row, except in a CRLF. One at the very end does so only when
// nothing can follow it (`final`).
@(private = "file")
write_line :: proc(s: ^File_Stream, text: []u16, runs: []highlights.Token_Run, ends_with_lf, final: bool) {
	start, row, run := 0, 0, 0
	if len(text) == 0 && !ends_with_lf do return
	for {
		end := start
		for end < len(text) && text[end] != '\r' do end += 1
		if row == len(s.open_rows) do append_row(s)
		write_row(s, s.open_rows[row], text, runs, &run, start, end)
		row += 1
		if end == len(text) do return
		start = end + 1
		if start == len(text) && !final do return
	}
}

@(private = "file")
write_row :: proc(s: ^File_Stream, el: ^dom.Element, text: []u16, runs: []highlights.Token_Run, run: ^int, start, end: int) {
	dom.clear_children(el)
	if start == end {
		dom.append_child(el, dom.create_element(s.doc, "br"))
		return
	}
	for at := start; at < end; {
		for run^ < len(runs) && int(runs[run^].end) <= at do run^ += 1
		stop, type := end, highlights.Token_Type.None
		if run^ < len(runs) do stop, type = min(end, int(runs[run^].end)), runs[run^].type
		node := dom.create_text(s.doc, string16(text[at:stop]))
		if type != .None {
			span := dom.create_element(s.doc, "span")
			dom.set_attribute(span, "class", token_class_name(type))
			dom.append_child(span, node)
			node = span
		}
		dom.append_child(el, node)
		at = stop
	}
}
