// Ported from vscode/src/vs/base/browser/formattedTextRenderer.ts (MIT)
package base_ui

import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dom"

// Called with the number of the clicked `[[action]]` in the text, from 0. The links end with `store`.
Content_Action_Handler :: struct {
	data:     rawptr,
	callback: proc(data: rawptr, index: int, event: ^dom.Event),
	store:    ^base.Disposable_Store,
}

Formatted_Text_Render_Options :: struct {
	action_handler:       Maybe(Content_Action_Handler),
	render_code_segments: bool,
}

// Fills `target`, or a new <div> that belongs to the caller.
render_text :: proc(doc: ^dom.Document, text: string, target: ^dom.Element = nil) -> ^dom.Element {
	element := target if target != nil else dom.create_element(doc, "div")
	dom.set_text_utf8(element, text)
	return element
}

// `**bold**`, `__italics__`, `[[action]]`, with code segments also double backticks; a backslash escapes a tag character.
render_formatted_text :: proc(doc: ^dom.Document, formatted_text: string, options := Formatted_Text_Render_Options{}, target: ^dom.Element = nil) -> ^dom.Element {
	element := target if target != nil else dom.create_element(doc, "div")
	dom.clear_children(element)

	Level :: struct {
		type: Format_Type,
		node: ^dom.Element, // nil: the content does not show
	}
	stack := make([dynamic]Level, context.temp_allocator)
	append(&stack, Level{.Root, element})
	text := strings.builder_make(context.temp_allocator)
	flush :: proc(text: ^strings.Builder, node: ^dom.Element) {
		if node != nil do w_append_text(node, strings.to_string(text^))
		strings.builder_reset(text)
	}
	code := options.render_code_segments
	action_index := 0

	for i := 0; i < len(formatted_text); {
		next := formatted_text[i]
		i += 1
		peek := formatted_text[i] if i < len(formatted_text) else 0
		escaped := next == '\\' && format_tag_type(peek, code) != .Invalid
		if escaped {
			next = peek
			i += 1
		}
		type := format_tag_type(next, code)
		current := stack[len(stack) - 1]
		if !escaped && type != .Invalid && next == peek {
			i += 1
			flush(&text, current.node)
			if current.type == type || current.type == .Action && type == .Action_Close {
				pop(&stack)
				continue
			}
			node: ^dom.Element
			#partial switch type {
			case .Bold: node = dom.create_element(doc, "b")
			case .Italics: node = dom.create_element(doc, "i")
			case .Code: node = dom.create_element(doc, "code")
			case .Action:
				if handler, ok := options.action_handler.?; ok && current.node != nil do node = action_link(doc, handler, action_index)
				action_index += 1
			}
			if node != nil {
				if current.node != nil do dom.append_child(current.node, node)
				else {
					dom.destroy(node)
					node = nil
				}
			}
			append(&stack, Level{type, node})
		} else if next == '\n' {
			flush(&text, current.node)
			if current.node != nil do dom.append_child(current.node, dom.create_element(doc, "br"))
		} else do strings.write_byte(&text, next)
	}
	flush(&text, stack[len(stack) - 1].node)
	return element
}

@(private = "file")
action_link :: proc(doc: ^dom.Document, handler: Content_Action_Handler, index: int) -> ^dom.Element {
	link := dom.create_element(doc, "a")
	buffer: [20]u8
	dom.set_attribute(link, "data-action", strconv.write_int(buffer[:], i64(index), 10))
	// The handler is copied for the link and freed with the store.
	copied := w_new(Content_Action_Handler)
	copied^ = handler
	listener := dom.add_listener(link, .Click, copied, proc(data: rawptr, e: ^dom.Event) {
		self := (^Content_Action_Handler)(data)
		number, _ := strconv.parse_int(dom.get_attribute(e.current_target, "data-action"), 10)
		self.callback(self.data, number, e)
	})
	base.store_add(handler.store, listener)
	base.store_add(handler.store, base.to_disposable(copied, proc(data: rawptr) {w_free_later(data)}))
	return link
}

@(private = "file")
Format_Type :: enum u8 {
	Invalid,
	Root,
	Bold,
	Italics,
	Action,
	Action_Close,
	Code,
}

@(private = "file")
format_tag_type :: proc(char: u8, support_code_segments: bool) -> Format_Type {
	switch char {
	case '*': return .Bold
	case '_': return .Italics
	case '[': return .Action
	case ']': return .Action_Close
	case '`': return .Code if support_code_segments else .Invalid
	}
	return .Invalid
}
