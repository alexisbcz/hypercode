// Ported from vscode/src/vs/base/browser/ui/findinput/replaceInput.ts (MIT); the styles are in find_input.odin
package base_ui

import "hc:base"
import "hc:dom"

// Strings are copied; `history` and the styles are borrowed.
Replace_Input_Options :: struct {
	placeholder:                string,
	validation:                 Input_Validator,
	label:                      string, // for screen readers, default "input"
	flexible_height:            bool,
	flexible_width:             bool,
	flexible_max_height:        Maybe(f64),
	hover_lifecycle_options:    Hover_Lifecycle_Options,
	append_preserve_case_label: string,
	history:                    Maybe(base.History),
	show_history_hint_data:     rawptr,
	show_history_hint:          proc(data: rawptr) -> bool,
	input_box_styles:           Input_Box_Styles,
	toggle_styles:              Toggle_Styles,
}

Replace_Input :: struct {
	using widget:                Widget,
	dom_node:                    ^dom.Element, // retained
	input_box:                   ^History_Input_Box,
	preserve_case:               ^Toggle,
	cached_options_width:        f64,
	fix_focus_on_option_click:   bool,
	last_highlight_find_options: int,
	on_did_option_change:        base.Emitter(bool), // true = with the keyboard
	on_key_down:                 base.Emitter(^Standard_Keyboard_Event),
	on_mouse_down:               base.Emitter(^Standard_Mouse_Event),
	on_input:                    base.Emitter(struct{}),
	on_key_up:                   base.Emitter(^Standard_Keyboard_Event),
	on_preserve_case_key_down:   base.Emitter(^Standard_Keyboard_Event),
}

// Free with replace_input_destroy. Without a parent, append dom_node yourself.
replace_input_create :: proc(
	doc: ^dom.Document,
	parent: ^dom.Element,
	context_view_provider: Maybe(Context_View_Provider),
	show_option_buttons: bool,
	options: Replace_Input_Options,
) -> ^Replace_Input {
	context.allocator = ui_heap()
	r := w_new(Replace_Input)
	r.fix_focus_on_option_click = true
	r.dom_node = dom.node_retain(emmet(doc, "div.monaco-findInput"))
	r.input_box = history_input_box_create(r.dom_node, context_view_provider, {
		aria_label = options.label if options.label != "" else "input",
		placeholder = options.placeholder,
		validation = options.validation,
		history = options.history,
		show_history_hint_data = options.show_history_hint_data,
		show_history_hint = options.show_history_hint,
		flexible_height = options.flexible_height,
		flexible_width = options.flexible_width,
		flexible_max_height = options.flexible_max_height,
		input_box_styles = options.input_box_styles,
	})

	r.preserve_case = find_toggle_create(doc, base.CODICON_PRESERVE_CASE, "Preserve Case", {
		styles = options.toggle_styles,
		append_title = options.append_preserve_case_label,
		hover_lifecycle_options = options.hover_lifecycle_options,
	})
	base.subscribe(&r.preserve_case.on_change, r, proc(data: rawptr, via_keyboard: bool) {
		self := (^Replace_Input)(data)
		base.fire(&self.on_did_option_change, via_keyboard)
		if self.dom_node == nil do return // a listener destroyed the widget
		if !via_keyboard && self.fix_focus_on_option_click do replace_input_focus(self)
		replace_input_validate(self)
	})
	base.subscribe(&r.preserve_case.on_key_down, r, proc(data: rawptr, e: ^Standard_Keyboard_Event) {
		base.fire(&(^Replace_Input)(data).on_preserve_case_key_down, e)
	})
	if show_option_buttons do r.cached_options_width = toggle_width(r.preserve_case)

	widget_onkeydown(r, r.dom_node, r, proc(data: rawptr, e: ^Standard_Keyboard_Event) {
		navigate_toggles(e, (^Replace_Input)(data).dom_node, data, proc(data: rawptr) -> []^dom.Element {
			nodes := make([]^dom.Element, 1, context.temp_allocator)
			nodes[0] = (^Replace_Input)(data).preserve_case.dom_node
			return nodes
		}, proc(data: rawptr) {replace_input_focus((^Replace_Input)(data))})
	})

	controls := append_emmet(r.dom_node, "div.controls")
	dom.style_set(controls, .Display, "block" if show_option_buttons else "none")
	dom.append_child(controls, r.preserve_case.dom_node)
	if parent != nil do dom.append_child(parent, r.dom_node)

	input := r.input_box.input
	widget_onkeydown(r, input, r, proc(data: rawptr, e: ^Standard_Keyboard_Event) {base.fire(&(^Replace_Input)(data).on_key_down, e)})
	widget_onkeyup(r, input, r, proc(data: rawptr, e: ^Standard_Keyboard_Event) {base.fire(&(^Replace_Input)(data).on_key_up, e)})
	widget_oninput(r, input, r, proc(data: rawptr, _: ^dom.Event) {base.fire(&(^Replace_Input)(data).on_input, struct{}{})})
	widget_onmousedown(r, input, r, proc(data: rawptr, e: ^Standard_Mouse_Event) {base.fire(&(^Replace_Input)(data).on_mouse_down, e)})
	return r
}

replace_input_destroy :: proc(r: ^Replace_Input) {
	widget_destroy(r)
	toggle_destroy(r.preserve_case)
	history_input_box_destroy(r.input_box)
	base.emitter_destroy(&r.on_did_option_change)
	base.emitter_destroy(&r.on_key_down)
	base.emitter_destroy(&r.on_mouse_down)
	base.emitter_destroy(&r.on_input)
	base.emitter_destroy(&r.on_key_up)
	base.emitter_destroy(&r.on_preserve_case_key_down)
	ui_release_node(&r.dom_node)
	w_free_later(r)
}

replace_input_enable :: proc(r: ^Replace_Input) {replace_input_set_enabled(r, true)}
replace_input_disable :: proc(r: ^Replace_Input) {replace_input_set_enabled(r, false)}

replace_input_set_enabled :: proc(r: ^Replace_Input, enabled: bool) {
	dom.toggle_class(r.dom_node, "disabled", !enabled)
	input_box_set_enabled(r.input_box, enabled)
	if enabled do toggle_enable(r.preserve_case)
	else do toggle_disable(r.preserve_case)
}

replace_input_set_focus_input_on_option_click :: proc(r: ^Replace_Input, value: bool) {r.fix_focus_on_option_click = value}

replace_input_clear :: proc(r: ^Replace_Input) {
	replace_input_clear_message(r)
	replace_input_set_value(r, "")
	replace_input_focus(r)
}

// In temp memory
replace_input_get_value :: proc(r: ^Replace_Input) -> string {return input_box_value(r.input_box)}
replace_input_set_value :: proc(r: ^Replace_Input, value: string) {input_box_set_value(r.input_box, value)}
replace_input_on_search_submit :: proc(r: ^Replace_Input) {history_input_box_add_to_history(r.input_box)}
replace_input_select :: proc(r: ^Replace_Input) {input_box_select(r.input_box)}
replace_input_focus :: proc(r: ^Replace_Input) {input_box_focus(r.input_box)}
replace_input_get_preserve_case :: proc(r: ^Replace_Input) -> bool {return r.preserve_case.checked}
replace_input_set_preserve_case :: proc(r: ^Replace_Input, value: bool) {toggle_set_checked(r.preserve_case, value)}
replace_input_focus_on_preserve :: proc(r: ^Replace_Input) {toggle_focus(r.preserve_case)}
replace_input_highlight_find_options :: proc(r: ^Replace_Input) {find_highlight(r.dom_node, &r.last_highlight_find_options)}
replace_input_validate :: proc(r: ^Replace_Input) {input_box_validate(r.input_box)}
replace_input_show_message :: proc(r: ^Replace_Input, message: Input_Message) {input_box_show_message(r.input_box, message)}
replace_input_clear_message :: proc(r: ^Replace_Input) {input_box_hide_message(r.input_box)}

replace_input_set_width :: proc(r: ^Replace_Input, width: f64) {
	input_box_set_padding_right(r.input_box, r.cached_options_width)
	dom.style_set_px(r.dom_node, .Width, width)
}
