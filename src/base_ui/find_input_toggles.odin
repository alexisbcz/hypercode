// Ported from vscode/src/vs/base/browser/ui/findinput/findInputToggles.ts (MIT)
package base_ui

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"

Find_Input_Toggle_Options :: struct {
	using styles:            Toggle_Styles,
	append_title:            string,
	is_checked:              bool,
	hover_lifecycle_options: Hover_Lifecycle_Options,
}

// Left and Right move between the toggles of a find input, Escape goes back to the text.
// The toggles are asked for only when one of these keys is pressed; the slice may use temp memory.
navigate_toggles :: proc(
	event: ^Standard_Keyboard_Event,
	dom_node: ^dom.Element,
	data: rawptr,
	get_toggle_dom_nodes: proc(data: rawptr) -> []^dom.Element,
	focus_input: proc(data: rawptr),
) {
	left, right, escape := w_key(event, .Left_Arrow), w_key(event, .Right_Arrow), w_key(event, .Escape)
	if !left && !right && !escape do return
	nodes := get_toggle_dom_nodes(data)
	index, found := slice.linear_search(nodes, dom.active_element(dom_node.doc))
	if !found do return
	switch {
	case escape:
		dom.blur(nodes[index])
		focus_input(data)
	case right: dom.focus(nodes[(index + 1) % len(nodes)])
	case left: dom.focus(nodes[(index - 1 + len(nodes)) % len(nodes)])
	}
	if event.browser_event != nil do event_helper_stop(event.browser_event, true)
}

@(private)
find_toggle_create :: proc(doc: ^dom.Document, icon: base.Theme_Icon, title: string, opts: Find_Input_Toggle_Options) -> ^Toggle {
	return toggle_create(doc, {
		styles = opts.styles,
		icon = icon,
		title = strings.concatenate({title, opts.append_title}, context.temp_allocator),
		is_checked = opts.is_checked,
		hover_lifecycle_options = opts.hover_lifecycle_options,
	})
}

// Free these with toggle_destroy.
case_sensitive_toggle_create :: proc(doc: ^dom.Document, opts: Find_Input_Toggle_Options) -> ^Toggle {
	return find_toggle_create(doc, base.CODICON_CASE_SENSITIVE, "Match Case", opts)
}

whole_words_toggle_create :: proc(doc: ^dom.Document, opts: Find_Input_Toggle_Options) -> ^Toggle {
	return find_toggle_create(doc, base.CODICON_WHOLE_WORD, "Match Whole Word", opts)
}

regex_toggle_create :: proc(doc: ^dom.Document, opts: Find_Input_Toggle_Options) -> ^Toggle {
	return find_toggle_create(doc, base.CODICON_REGEX, "Use Regular Expression", opts)
}
