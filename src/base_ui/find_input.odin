// Ported from vscode/src/vs/base/browser/ui/findinput/{findInput.ts,findInput.css} (MIT)
package base_ui

import "hc:base"
import "hc:dom"

@(init, private = "file")
register_find_input_css :: proc "contextless" () {register_widget_css("findinput", FIND_INPUT_CSS)}

// Strings are copied; `history` and the styles are borrowed.
Find_Input_Options :: struct {
	placeholder:                string,
	validation:                 Input_Validator,
	label:                      string, // for screen readers, default "input"
	flexible_height:            bool,
	flexible_width:             bool,
	flexible_max_height:        Maybe(f64),
	show_common_find_toggles:   bool, // case, whole words, regular expression
	append_case_sensitive_label: string, // such as " (⌥⌘C)"
	append_whole_words_label:   string,
	append_regex_label:         string,
	additional_toggles:         []^Toggle, // the find input takes them over
	actions:                    []^base.Action,
	action_view_item_provider:  Action_View_Item_Provider,
	show_history_hint_data:     rawptr,
	show_history_hint:          proc(data: rawptr) -> bool,
	toggle_styles:              Toggle_Styles,
	input_box_styles:           Input_Box_Styles,
	history:                    Maybe(base.History),
	hover_lifecycle_options:    Maybe(Hover_Lifecycle_Options), // default: group "find-input"
	hide_hover_on_value_change: bool,
}

Find_Input_Event :: struct {
	from_composition_end: bool,
}

Find_Input_Layout_Style :: struct {
	collapsed_find_widget, narrow_find_widget, reduced_find_widget: bool,
}

Find_Input :: struct {
	using widget:                  Widget,
	dom_node:                      ^dom.Element, // retained
	controls:                      ^dom.Element,
	input_box:                     ^History_Input_Box, // input_box.on_did_change tells about every change of the value
	regex:                         ^Toggle, // nil without the common toggles, as the next two
	whole_words:                   ^Toggle,
	case_sensitive:                ^Toggle,
	additional_toggles:            [dynamic]^Toggle, // owned
	fix_focus_on_option_click:     bool,
	ime_session_in_progress:       bool,
	last_highlight_find_options:   int,
	on_did_option_change:          base.Emitter(bool), // true = with the keyboard
	on_key_down:                   base.Emitter(^Standard_Keyboard_Event),
	on_mouse_down:                 base.Emitter(^Standard_Mouse_Event),
	on_input:                      base.Emitter(Find_Input_Event),
	on_key_up:                     base.Emitter(^Standard_Keyboard_Event),
	on_case_sensitive_key_down:    base.Emitter(^Standard_Keyboard_Event),
	on_regex_key_down:             base.Emitter(^Standard_Keyboard_Event),
}

// Free with find_input_destroy. Without a parent, append dom_node yourself.
find_input_create :: proc(doc: ^dom.Document, parent: ^dom.Element, context_view_provider: Maybe(Context_View_Provider), options: Find_Input_Options) -> ^Find_Input {
	context.allocator = ui_heap()
	f := w_new(Find_Input)
	f.fix_focus_on_option_click = true
	f.additional_toggles.allocator = ui_heap()
	f.dom_node = dom.node_retain(emmet(doc, "div.monaco-findInput"))
	f.input_box = history_input_box_create(f.dom_node, context_view_provider, {
		placeholder = options.placeholder,
		aria_label = options.label if options.label != "" else "input",
		validation = options.validation,
		show_history_hint_data = options.show_history_hint_data,
		show_history_hint = options.show_history_hint,
		flexible_height = options.flexible_height,
		flexible_width = options.flexible_width,
		flexible_max_height = options.flexible_max_height,
		input_box_styles = options.input_box_styles,
		history = options.history,
		actions = options.actions,
		action_view_item_provider = options.action_view_item_provider,
		hide_hover_on_value_change = options.hide_hover_on_value_change,
	})

	f.controls = emmet(doc, "div.controls")
	if options.show_common_find_toggles {
		o := Find_Input_Toggle_Options {
			styles                  = options.toggle_styles,
			hover_lifecycle_options = options.hover_lifecycle_options.? or_else {group_id = "find-input"},
		}
		o.append_title = options.append_regex_label
		f.regex = regex_toggle_create(doc, o)
		o.append_title = options.append_whole_words_label
		f.whole_words = whole_words_toggle_create(doc, o)
		o.append_title = options.append_case_sensitive_label
		f.case_sensitive = case_sensitive_toggle_create(doc, o)

		for toggle in ([?]^Toggle{f.case_sensitive, f.whole_words, f.regex}) {
			base.subscribe(&toggle.on_change, f, proc(data: rawptr, via_keyboard: bool) {
				self := (^Find_Input)(data)
				on_option_change(self, via_keyboard)
				if self.dom_node != nil do find_input_validate(self)
			})
			dom.append_child(f.controls, toggle.dom_node)
		}
		base.subscribe(&f.regex.on_key_down, f, proc(data: rawptr, e: ^Standard_Keyboard_Event) {
			base.fire(&(^Find_Input)(data).on_regex_key_down, e)
		})
		base.subscribe(&f.case_sensitive.on_key_down, f, proc(data: rawptr, e: ^Standard_Keyboard_Event) {
			base.fire(&(^Find_Input)(data).on_case_sensitive_key_down, e)
		})
		widget_onkeydown(f, f.dom_node, f, proc(data: rawptr, e: ^Standard_Keyboard_Event) {
			navigate_toggles(e, (^Find_Input)(data).dom_node, data, proc(data: rawptr) -> []^dom.Element {
				return find_input_get_toggle_dom_nodes((^Find_Input)(data))
			}, proc(data: rawptr) {find_input_focus((^Find_Input)(data))})
		})
	} else do dom.style_set(f.controls, .Display, "none")

	find_input_set_additional_toggles(f, options.additional_toggles)
	dom.append_child(f.dom_node, f.controls)
	if parent != nil do dom.append_child(parent, f.dom_node)

	input := f.input_box.input
	widget_register(f, dom.add_listener(input, .Composition_Start, f, proc(data: rawptr, _: ^dom.Event) {
		(^Find_Input)(data).ime_session_in_progress = true
	}))
	widget_register(f, dom.add_listener(input, .Composition_End, f, proc(data: rawptr, _: ^dom.Event) {
		self := (^Find_Input)(data)
		self.ime_session_in_progress = false
		base.fire(&self.on_input, Find_Input_Event{from_composition_end = true})
	}))
	widget_onkeydown(f, input, f, proc(data: rawptr, e: ^Standard_Keyboard_Event) {base.fire(&(^Find_Input)(data).on_key_down, e)})
	widget_onkeyup(f, input, f, proc(data: rawptr, e: ^Standard_Keyboard_Event) {base.fire(&(^Find_Input)(data).on_key_up, e)})
	widget_oninput(f, input, f, proc(data: rawptr, _: ^dom.Event) {base.fire(&(^Find_Input)(data).on_input, Find_Input_Event{})})
	widget_onmousedown(f, input, f, proc(data: rawptr, e: ^Standard_Mouse_Event) {base.fire(&(^Find_Input)(data).on_mouse_down, e)})
	return f
}

find_input_destroy :: proc(f: ^Find_Input) {
	widget_destroy(f)
	clear_additional_toggles(f)
	delete(f.additional_toggles)
	for toggle in ([?]^Toggle{f.case_sensitive, f.whole_words, f.regex}) do if toggle != nil do toggle_destroy(toggle)
	history_input_box_destroy(f.input_box)
	base.emitter_destroy(&f.on_did_option_change)
	base.emitter_destroy(&f.on_key_down)
	base.emitter_destroy(&f.on_mouse_down)
	base.emitter_destroy(&f.on_input)
	base.emitter_destroy(&f.on_key_up)
	base.emitter_destroy(&f.on_case_sensitive_key_down)
	base.emitter_destroy(&f.on_regex_key_down)
	ui_release_node(&f.dom_node)
	w_free_later(f)
}

@(private = "file")
on_option_change :: proc(f: ^Find_Input, via_keyboard: bool) {
	base.fire(&f.on_did_option_change, via_keyboard)
	if f.dom_node != nil && !via_keyboard && f.fix_focus_on_option_click do find_input_focus(f)
}

find_input_is_ime_session_in_progress :: proc(f: ^Find_Input) -> bool {return f.ime_session_in_progress}

find_input_layout :: proc(f: ^Find_Input, style: Find_Input_Layout_Style) {
	input_box_layout(f.input_box)
	update_input_box_padding(f, style.collapsed_find_widget)
}

find_input_enable :: proc(f: ^Find_Input) {find_input_set_enabled(f, true)}
find_input_disable :: proc(f: ^Find_Input) {find_input_set_enabled(f, false)}

find_input_set_enabled :: proc(f: ^Find_Input, enabled: bool) {
	dom.toggle_class(f.dom_node, "disabled", !enabled)
	input_box_set_enabled(f.input_box, enabled)
	set_enabled :: proc(t: ^Toggle, enabled: bool) {
		if t == nil do return
		if enabled do toggle_enable(t)
		else do toggle_disable(t)
	}
	set_enabled(f.regex, enabled)
	set_enabled(f.whole_words, enabled)
	set_enabled(f.case_sensitive, enabled)
	for t in f.additional_toggles do set_enabled(t, enabled)
}

find_input_set_focus_input_on_option_click :: proc(f: ^Find_Input, value: bool) {f.fix_focus_on_option_click = value}

@(private = "file")
clear_additional_toggles :: proc(f: ^Find_Input) {
	for t in f.additional_toggles {
		dom.remove(t.dom_node)
		toggle_destroy(t)
	}
	clear(&f.additional_toggles)
}

// Takes over the toggles and destroys the previous ones.
find_input_set_additional_toggles :: proc(f: ^Find_Input, toggles: []^Toggle) {
	clear_additional_toggles(f)
	for t in toggles {
		dom.append_child(f.controls, t.dom_node)
		base.subscribe(&t.on_change, f, proc(data: rawptr, via_keyboard: bool) {on_option_change((^Find_Input)(data), via_keyboard)})
		append(&f.additional_toggles, t)
	}
	if len(toggles) > 0 do dom.style_remove(f.controls, .Display)
	update_input_box_padding(f)
}

// In visual order, in temp memory
find_input_get_toggle_dom_nodes :: proc(f: ^Find_Input) -> []^dom.Element {
	nodes := make([dynamic]^dom.Element, context.temp_allocator)
	for t in ([?]^Toggle{f.case_sensitive, f.whole_words, f.regex}) do if t != nil do append(&nodes, t.dom_node)
	for t in f.additional_toggles do append(&nodes, t.dom_node)
	return nodes[:]
}

// See input_box_set_actions
find_input_set_actions :: proc(f: ^Find_Input, actions: []^base.Action, action_view_item_provider := Action_View_Item_Provider{}) {
	input_box_set_actions(f.input_box, actions, action_view_item_provider)
	update_input_box_padding(f)
}

@(private = "file")
update_input_box_padding :: proc(f: ^Find_Input, controls_hidden := false) {
	width := 0.0
	if !controls_hidden {
		for t in ([?]^Toggle{f.case_sensitive, f.whole_words, f.regex}) do if t != nil do width += toggle_width(t)
		for t in f.additional_toggles do width += toggle_width(t)
	}
	input_box_set_padding_right(f.input_box, width + input_box_actions_width(f.input_box))
}

find_input_clear :: proc(f: ^Find_Input) {
	find_input_clear_message(f)
	find_input_set_value(f, "")
	find_input_focus(f)
}

// In temp memory
find_input_get_value :: proc(f: ^Find_Input) -> string {return input_box_value(f.input_box)}
find_input_set_value :: proc(f: ^Find_Input, value: string) {input_box_set_value(f.input_box, value)}
find_input_on_search_submit :: proc(f: ^Find_Input) {history_input_box_add_to_history(f.input_box)}
find_input_select :: proc(f: ^Find_Input) {input_box_select(f.input_box)}
find_input_focus :: proc(f: ^Find_Input) {input_box_focus(f.input_box)}

find_input_get_case_sensitive :: proc(f: ^Find_Input) -> bool {return f.case_sensitive != nil && f.case_sensitive.checked}
find_input_set_case_sensitive :: proc(f: ^Find_Input, value: bool) {
	if f.case_sensitive != nil do toggle_set_checked(f.case_sensitive, value)
}
find_input_get_whole_words :: proc(f: ^Find_Input) -> bool {return f.whole_words != nil && f.whole_words.checked}
find_input_set_whole_words :: proc(f: ^Find_Input, value: bool) {
	if f.whole_words != nil do toggle_set_checked(f.whole_words, value)
}
find_input_get_regex :: proc(f: ^Find_Input) -> bool {return f.regex != nil && f.regex.checked}
find_input_set_regex :: proc(f: ^Find_Input, value: bool) {
	if f.regex == nil do return
	toggle_set_checked(f.regex, value)
	find_input_validate(f)
}

find_input_focus_on_case_sensitive :: proc(f: ^Find_Input) {
	if f.case_sensitive != nil do toggle_focus(f.case_sensitive)
}
find_input_focus_on_regex :: proc(f: ^Find_Input) {
	if f.regex != nil do toggle_focus(f.regex)
}

// Flashes the toggles.
find_input_highlight_find_options :: proc(f: ^Find_Input) {find_highlight(f.dom_node, &f.last_highlight_find_options)}

@(private)
find_highlight :: proc(node: ^dom.Element, last: ^int) {
	CLASSES := [2]string{"highlight-0", "highlight-1"} // two equal animations: the change of class starts it again
	dom.remove_class(node, CLASSES[last^])
	last^ = 1 - last^
	dom.add_class(node, CLASSES[last^])
}

find_input_validate :: proc(f: ^Find_Input) {input_box_validate(f.input_box)}
find_input_show_message :: proc(f: ^Find_Input, message: Input_Message) {input_box_show_message(f.input_box, message)}
find_input_clear_message :: proc(f: ^Find_Input) {input_box_hide_message(f.input_box)}

FIND_INPUT_CSS :: `
.monaco-findInput {
	position: relative;
}

.monaco-findInput .monaco-inputbox {
	font-size: 13px;
	width: 100%;
}

.monaco-findInput > .controls {
	position: absolute;
	top: 3px;
	right: 2px;
}

.vs .monaco-findInput.disabled {
	background-color: #E1E1E1;
}

.vs-dark .monaco-findInput.disabled {
	background-color: #333;
}

.monaco-findInput.highlight-0 .controls,
.hc-light .monaco-findInput.highlight-0 .controls {
	animation: monaco-findInput-highlight-0 100ms linear 0s;
}

.monaco-findInput.highlight-1 .controls,
.hc-light .monaco-findInput.highlight-1 .controls {
	animation: monaco-findInput-highlight-1 100ms linear 0s;
}

.hc-black .monaco-findInput.highlight-0 .controls,
.vs-dark  .monaco-findInput.highlight-0 .controls {
	animation: monaco-findInput-highlight-dark-0 100ms linear 0s;
}

.hc-black .monaco-findInput.highlight-1 .controls,
.vs-dark  .monaco-findInput.highlight-1 .controls {
	animation: monaco-findInput-highlight-dark-1 100ms linear 0s;
}

@keyframes monaco-findInput-highlight-0 {
	0% { background: rgba(253, 255, 0, 0.8); }
	100% { background: transparent; }
}
@keyframes monaco-findInput-highlight-1 {
	0% { background: rgba(253, 255, 0, 0.8); }

	99% { background: transparent; }
}

@keyframes monaco-findInput-highlight-dark-0 {
	0% { background: rgba(255, 255, 255, 0.44); }
	100% { background: transparent; }
}
@keyframes monaco-findInput-highlight-dark-1 {
	0% { background: rgba(255, 255, 255, 0.44); }

	99% { background: transparent; }
}
`
