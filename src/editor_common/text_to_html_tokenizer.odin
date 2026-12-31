// Ported from vscode/src/vs/editor/common/languages/textToHtmlTokenizer.ts (MIT)
//
// tokenizeToString, which gives spans with CSS classes, is replaced by highlights.highlight_html.
package editor_common

import "core:fmt"
import "core:strings"

import "hc:base"

// The part [start_offset, end_offset) of a line as HTML with inline styles, UTF-16 offsets. `color_map`: CSS colors by Color_Id.
// `use_nbsp`: every second space in a row is a non-breaking one. The result is owned by the caller.
tokenize_line_to_html :: proc(
	text: string16,
	tokens: View_Line_Tokens,
	color_map: []string,
	start_offset, end_offset, tab_size: int,
	use_nbsp: bool,
	line_tag := "div",
	allocator := context.allocator,
) -> string {
	chars := transmute([]u16)text
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, "<%s>", line_tag)
	part := make([dynamic]u16, context.temp_allocator)
	char_index, width := 0, 0
	prev_is_space := true

	add_text :: proc(part: ^[dynamic]u16, s: string) {for c in transmute([]u8)s do append(part, u16(c))}
	add_space :: proc(part: ^[dynamic]u16, use_nbsp: bool, prev_is_space: ^bool) {
		if use_nbsp && prev_is_space^ {
			add_text(part, "&#160;")
			prev_is_space^ = false
		} else {
			append(part, ' ')
			prev_is_space^ = true
		}
	}

	for token_index in 0 ..< view_line_tokens_get_count(tokens) {
		token_end_index := view_line_tokens_get_end_offset(tokens, token_index)
		clear(&part)
		for ; char_index < token_end_index && char_index < end_offset && char_index < len(chars); char_index += 1 {
			c := chars[char_index]
			if c == '\t' {
				count := tab_size - width % tab_size
				width += count
				if char_index >= start_offset do for _ in 0 ..< count do add_space(&part, use_nbsp, &prev_is_space)
				continue
			}
			width += 2 if base.is_full_width_character(int(c)) else 1
			if char_index < start_offset do continue
			if c == ' ' {
				add_space(&part, use_nbsp, &prev_is_space)
				continue
			}
			prev_is_space = false
			switch c {
			case '<': add_text(&part, "&lt;")
			case '>': add_text(&part, "&gt;")
			case '&': add_text(&part, "&amp;")
			case 0: add_text(&part, "&#00;")
			case 0xFEFF, 0x2028, 0x2029, 0x85: append(&part, 0xFFFD) // BOM and unusual line ends
			case '\r': add_text(&part, "&#8203;") // zero width space, because carriage return would introduce a line break
			case: append(&part, c)
			}
		}
		if token_end_index <= start_offset do continue
		strings.write_string(&sb, `<span style="`)
		write_inline_style(&sb, view_line_tokens_get_presentation(tokens, token_index), color_map)
		strings.write_string(&sb, `">`)
		base.text_append_utf16_to_utf8(&sb.buf, string16(part[:]))
		strings.write_string(&sb, "</span>")
		if token_end_index > end_offset || char_index >= end_offset || start_offset >= end_offset do break
	}
	fmt.sbprintf(&sb, "</%s>", line_tag)
	return strings.to_string(sb)
}

// `TokenMetadata.getInlineStyleFromMetadata`
@(private = "file")
write_inline_style :: proc(sb: ^strings.Builder, p: Token_Presentation, color_map: []string) {
	if int(p.foreground) < len(color_map) do fmt.sbprintf(sb, "color: %s;", color_map[p.foreground])
	if p.italic do strings.write_string(sb, "font-style: italic;")
	if p.bold do strings.write_string(sb, "font-weight: bold;")
	if p.underline || p.strikethrough {
		strings.write_string(sb, "text-decoration:")
		if p.underline do strings.write_string(sb, " underline")
		if p.strikethrough do strings.write_string(sb, " line-through")
		strings.write_byte(sb, ';')
	}
}
