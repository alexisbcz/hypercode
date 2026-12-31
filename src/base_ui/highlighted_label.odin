// Ported from vscode/src/vs/base/browser/ui/highlightedlabel/highlightedLabel.ts (MIT)
package base_ui

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"

// A range to be highlighted, in UTF-16 units.
Highlight :: struct {
	start, end:    int,
	extra_classes: string, // separated by spaces
}

// A label with substring highlights, often originating from a filter function like the fuzzy matcher. On the heap.
Highlighted_Label :: struct {
	element:         ^dom.Element, // retained
	hover_delegate:  ^Hover_Delegate, // borrowed
	text:            [dynamic]u16,
	title:           string, // owned
	highlights:      [dynamic]Highlight, // extra_classes are owned
	supports_icons:  bool,
	did_ever_render: bool,
	hover:           Managed_Hover,
	has_hover:       bool,
}

// `hover_delegate` nil: the default one.
highlighted_label_create :: proc(container: ^dom.Element, hover_delegate: ^Hover_Delegate = nil) -> ^Highlighted_Label {
	l := new(Highlighted_Label, ui_heap())
	l.text.allocator, l.highlights.allocator = ui_heap(), ui_heap()
	l.hover_delegate = hover_delegate
	l.element = dom.node_retain(append_emmet(container, "span.monaco-highlighted-label"))
	return l
}

highlighted_label_destroy :: proc(l: ^Highlighted_Label) {
	managed_hover_dispose(&l.hover)
	clear_highlights(l)
	delete(l.highlights)
	delete(l.text)
	delete(l.title, ui_heap())
	ui_release_node(cast(^^dom.Node)&l.element)
	free(l, ui_heap())
}

@(private = "file")
clear_highlights :: proc(l: ^Highlighted_Label) {
	for h in l.highlights do delete(h.extra_classes, ui_heap())
	clear(&l.highlights)
}

// Everything is copied. Nothing happens, and nothing is allocated, when nothing changed.
highlighted_label_set :: proc(
	l: ^Highlighted_Label,
	text: string16,
	highlights: []Highlight = nil,
	title := "",
	escape_new_lines := false,
	support_icons := false,
) {
	new_text, new_highlights := text, highlights
	if escape_new_lines {
		new_highlights = slice.clone(highlights, context.temp_allocator)
		new_text = highlighted_label_escape_new_lines(text, new_highlights, context.temp_allocator)
	}
	if l.did_ever_render && string16(l.text[:]) == new_text && l.title == title && l.supports_icons == support_icons &&
	   slice.equal(l.highlights[:], new_highlights) {
		return
	}
	clear(&l.text)
	append(&l.text, ..base.text_units(new_text))
	if l.title != title {
		delete(l.title, ui_heap())
		l.title = strings.clone(title, ui_heap())
	}
	// `new_highlights` never points into l.highlights: callers cannot reach the copy's strings after this.
	clear_highlights(l)
	for h in new_highlights do append(&l.highlights, Highlight{h.start, h.end, strings.clone(h.extra_classes, ui_heap())})
	l.supports_icons = support_icons
	render(l)
}

@(private = "file")
render :: proc(l: ^Highlighted_Label) {
	put :: proc(l: ^Highlighted_Label, parent: ^dom.Node, text: string16) {
		if l.supports_icons do render_label_with_icons(parent, text, true)
		else do dom.append_text(parent, text)
	}
	text := string16(l.text[:])
	if len(l.highlights) == 0 && !l.supports_icons {
		dom.set_text(l.element, text)
	} else {
		dom.clear_children(l.element)
		pos := 0
		for h in l.highlights {
			if h.end == h.start do continue
			start, end := clamp(h.start, pos, len(text)), clamp(h.end, pos, len(text))
			if pos < start do put(l, l.element, text[pos:start])
			span := append_emmet(l.element, "span.highlight")
			put(l, span, text[start:end])
			if h.extra_classes != "" do dom.add_class(span, h.extra_classes)
			pos = max(start, end)
		}
		if pos < len(text) do put(l, l.element, text[pos:])
	}

	if !l.has_hover && l.title != "" {
		delegate := l.hover_delegate if l.hover_delegate != nil else get_default_hover_delegate(.Mouse)
		l.hover = w_setup_managed_hover(delegate, l.element, l.title)
		l.has_hover = true
	} else if l.has_hover {
		managed_hover_update(l.hover, l.title)
	}
	l.did_ever_render = true
}

// Replaces each line break by ⏎ and moves the highlights in place.
highlighted_label_escape_new_lines :: proc(text: string16, highlights: []Highlight, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, 0, len(text), allocator)
	for i := 0; i < len(text); i += 1 {
		if text[i] != '\r' && text[i] != '\n' {
			append(&out, text[i])
			continue
		}
		offset := len(out)
		if text[i] == '\r' && i + 1 < len(text) && text[i + 1] == '\n' {
			i += 1
			for &h in highlights {
				if h.end <= offset do continue
				if h.start >= offset do h.start -= 1
				h.end -= 1
			}
		}
		append(&out, 0x23CE)
	}
	return string16(out[:])
}
