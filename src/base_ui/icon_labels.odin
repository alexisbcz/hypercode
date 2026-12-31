// Ported from vscode/src/vs/base/browser/ui/iconLabel/iconLabels.ts (MIT)
package base_ui

import "hc:base"
import "hc:dom"

// Appends the text of a label to `parent`, with its `$(icon)` parts as icons; `\$(icon)` stays text.
render_label_with_icons :: proc(parent: ^dom.Node, text: string16, icons_in_default_color := false) {
	// Matches `$(name)` or `$(name~modifier)` at `i`; returns the end, or -1.
	match :: proc(text: string16, i: int) -> int {
		if i + 1 >= len(text) || text[i] != '$' || text[i + 1] != '(' do return -1
		j := i + 2
		for ; j < len(text); j += 1 {
			switch text[j] {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-': continue
			}
			break
		}
		if j == i + 2 do return -1
		if j < len(text) && text[j] == '~' {
			modifier := j + 1
			for j = modifier; j < len(text); j += 1 {
				switch text[j] {
				case 'a' ..= 'z', 'A' ..= 'Z': continue
				}
				break
			}
			if j == modifier do return -1
		}
		return j + 1 if j < len(text) && text[j] == ')' else -1
	}

	start := 0
	for i := 0; i < len(text); {
		escaped := text[i] == '\\'
		open := i + 1 if escaped else i
		end := match(text, open)
		if end < 0 {
			i += 1
			continue
		}
		if start < i do dom.append_text(parent, text[start:i])
		if escaped {
			dom.append_text(parent, text[open:end])
		} else {
			id := base.utf16_to_string(text[open + 2:end - 1], context.temp_allocator)
			dom.append_child(parent, render_icon(parent.doc, {id = id}, icons_in_default_color))
		}
		start, i = end, end
	}
	if start < len(text) do dom.append_text(parent, text[start:])
}

// A <span> with the classes of the icon, not yet in the document.
render_icon :: proc(doc: ^dom.Document, icon: base.Theme_Icon, in_default_color := false) -> ^dom.Element {
	node := dom.create_element(doc, "span")
	dom.add_class(node, base.theme_icon_as_class_name(icon, context.temp_allocator))
	if in_default_color do dom.add_class(node, "codicon-colored")
	return node
}
