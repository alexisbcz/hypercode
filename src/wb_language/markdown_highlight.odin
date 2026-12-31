// Colors for the code blocks of Markdown: hovers, suggestions, dialogs and the Markdown preview share one highlighter.
package wb_language

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import ec "hc:editor_common"
import "hc:highlights"
import "hc:theming"
import wb "hc:workbench"
import "hc:words"

@(private = "file")
MAX_CODE :: 200_000 // longer blocks stay plain: they are colored on the main thread

@(private = "file")
highlighter: ^highlights.Highlighter // of the main thread, created by the first block

@(private)
register_markdown_highlight :: proc() {
	wb.register_disposable({dispose = proc(_: rawptr, _: u64) {
		if highlighter != nil do highlights.highlighter_destroy(highlighter)
		highlighter = nil
	}})
	wb.register_feature({id = "language.markdownHighlight", phase = .Starting, create = proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
		if w.ui.markdown == nil do return nil
		w.ui.markdown.highlight_data = w
		w.ui.markdown.highlight = markdown_highlight
		return nil
	}})
}

// For base_ui.Markdown_View_Options; `data` is the ^wb.Workbench.
@(private)
markdown_highlight :: proc(data: rawptr, block: base_ui.Markdown_Code_Block, allocator := context.temp_allocator) -> []base_ui.Markdown_Code_Token {
	w := cast(^wb.Workbench)data
	name := words.code_block_language_id(block.language)
	theme := wb.application_theme()
	if name == "" || theme == nil || len(block.text) > MAX_CODE do return nil
	language, ok := language_of(w, strings.to_lower(name, context.temp_allocator))
	if !ok do return nil
	if highlighter == nil do highlighter = highlights.highlighter_create(heap())

	lines := highlights.highlight(highlighter, language, block.text, context.temp_allocator)
	out := make([dynamic]base_ui.Markdown_Code_Token, 0, len(lines.runs), allocator)
	styles: [highlights.Token_Type]string // made once per type and call
	rest := block.text
	at, number := 0, 0
	for number < len(lines.lines) {
		end := strings.index_byte(rest, '\n')
		line := rest[:end] if end >= 0 else rest
		if number >= block.first_line {
			from, column := 0, 0 // the bytes and the UTF-16 units before the run
			for run in highlights.line_tokens_get(lines, number) {
				to := from
				for to < len(line) && column < int(run.end) {
					first := line[to]
					size := 1 if first < 0x80 else 2 if first < 0xE0 else 3 if first < 0xF0 else 4
					to = min(to + size, len(line))
					column += 2 if size == 4 else 1
				}
				if to > from && run.type != .None {
					if styles[run.type] == "" do styles[run.type] = style_of(theme, run.type, allocator)
					if styles[run.type] != NO_STYLE do append(&out, base_ui.Markdown_Code_Token{start = at + from, end = at + to, style = styles[run.type]})
				}
				from = to
			}
		}
		if end < 0 do break
		rest = rest[end + 1:]
		at += end + 1
		number += 1
	}
	return out[:]
}

@(private = "file")
language_of :: proc(w: ^wb.Workbench, name: string) -> (highlights.Language_Id, bool) {
	languages := w.editor_services.languages
	if id, ok := ec.language_service_get_highlights_language(languages, name); ok do return id, true
	if id, ok := highlights.language_by_name(name); ok do return id, true
	// ```ts, ```sh: an extension
	uri := base.uri_file(strings.concatenate({"/a.", name}, context.temp_allocator), context.temp_allocator)
	return ec.language_service_get_highlights_language(languages, ec.language_service_guess_language_id_by_filepath_or_first_line(languages, uri))
}

@(private = "file")
NO_STYLE :: ";"

@(private = "file")
style_of :: proc(theme: ^theming.Theme, type: highlights.Token_Type, allocator := context.allocator) -> string {
	style := theme.token_styles[int(type)]
	b := strings.builder_make(allocator)
	if style.has_color do fmt.sbprintf(&b, "color:%s;", theming.format_hex(style.color, context.temp_allocator))
	if style.weight != 0 do fmt.sbprintf(&b, "font-weight:%d;", style.weight)
	if .Italic in style.font_style do strings.write_string(&b, "font-style:italic;")
	if .Underline in style.font_style do strings.write_string(&b, "text-decoration:underline;")
	else if .Strikethrough in style.font_style do strings.write_string(&b, "text-decoration:line-through;")
	return strings.to_string(b) if strings.builder_len(b) > 0 else NO_STYLE
}
