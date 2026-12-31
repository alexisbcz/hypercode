// Ported from vscode/src/vs/editor/browser/config/charWidthReader.ts (MIT)
package editor_browser

import "hc:base"
import "hc:dom"
import ec "hc:editor_common"

Char_Width_Request_Type :: enum u8 {
	Regular,
	Italic,
	Bold,
}

Char_Width_Request :: struct {
	chr:   string16,
	type:  Char_Width_Request_Type,
	width: f64, // the result
}

@(private = "file")
CHAR_REPEAT_COUNT :: 256

// Lays the texts out in a hidden element and writes their widths into the requests.
read_char_widths :: proc(doc: ^dom.Document, bare_font_info: ec.Bare_Font_Info, requests: []Char_Width_Request) {
	container := dom.create_element(doc, "div")
	dom.style_set(container, .Position, "absolute")
	dom.style_set(container, .Top, "-50000px")
	dom.style_set(container, .Width, "0")
	dom.style_set(container, .Overflow, "hidden")
	dom.style_set(container, .White_Space, "pre")

	parents: [Char_Width_Request_Type]^dom.Element
	for &parent, type in parents {
		parent = dom.create_element(doc, "div")
		apply_font_info(parent, bare_font_info)
		#partial switch type {
		case .Bold: dom.style_set(parent, .Font_Weight, "bold")
		case .Italic: dom.style_set(parent, .Font_Style, "italic")
		}
		dom.append_child(container, parent)
	}

	test_elements := make([]^dom.Element, len(requests), context.temp_allocator)
	for request, i in requests {
		// Measure each sample on its own line without wrapping, even at high editor zoom.
		test_element := dom.create_element(doc, "div")
		dom.style_set(test_element, .Width, "max-content")
		chr := request.chr == " " ? string16("\u00a0") : request.chr
		units := base.text_units(chr)
		repeated := make([]u16, len(units) * CHAR_REPEAT_COUNT, context.temp_allocator)
		for start := 0; start < len(repeated); start += len(units) do copy(repeated[start:], units)
		dom.set_text(test_element, string16(repeated))
		dom.append_child(parents[request.type], test_element)
		test_elements[i] = test_element
	}

	dom.append_child(doc.body, container)
	for &request, i in requests do request.width = dom.offset_width(test_elements[i]) / CHAR_REPEAT_COUNT
	dom.destroy(container)
}
