// Ported from vscode/src/vs/base/browser/ui/dialog/{dialog.ts,dialog.css} (MIT)
package base_ui

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "hc:base"
import "hc:dom"

@(init, private = "file")
register_dialog_css :: proc "contextless" () {register_widget_css("dialog", DIALOG_CSS)}

Dialog_Input_Type :: enum u8 {
	Text,
	Password,
}

Dialog_Input_Options :: struct {
	placeholder: string,
	type:        Dialog_Input_Type,
	value:       string,
}

Dialog_Contents_Alignment :: enum u8 {
	Horizontal, // icon and message side by side, the buttons in a row below
	Vertical, // everything stacks
}

Dialog_Type :: enum u8 {
	Default, // looks like Info
	None,
	Info,
	Error,
	Question,
	Warning,
	Pending,
}

Dialog_Button_Options :: struct {
	sublabel:     string,
	style_data:   rawptr,
	style_button: proc(data: rawptr, button: Any_Button),
}

// CSS values, "" = none
Dialog_Styles :: struct {
	dialog_foreground:       string,
	dialog_background:       string,
	dialog_shadow:           string,
	dialog_border:           string,
	error_icon_foreground:   string,
	warning_icon_foreground: string,
	info_icon_foreground:    string,
	text_link_foreground:    string,
}

// Borrowed until the dialog is destroyed. `data` goes to every callback of this struct.
Dialog_Options :: struct {
	data:                       rawptr,
	cancel_id:                  Maybe(int), // the button for Escape and the close button
	detail:                     string,
	detail_element:             ^dom.Element, // instead of `detail`; the dialog takes it over
	alignment:                  Dialog_Contents_Alignment,
	checkbox_label:             string,
	checkbox_checked:           bool,
	type:                       Dialog_Type,
	extra_classes:              []string,
	modal_block_extra_classes:  []string, // for the backdrop
	inputs:                     []Dialog_Input_Options,
	key_event_processor:        proc(data: rawptr, event: ^Standard_Keyboard_Event), // for keys the dialog does not use
	render_body:                proc(data: rawptr, container: ^dom.Element),
	render_footer:              proc(data: rawptr, container: ^dom.Element),
	icon:                       Maybe(base.Theme_Icon),
	render_icon:                proc(data: rawptr, container: ^dom.Element), // instead of `icon` and the icon of the type
	button_options:             []Dialog_Button_Options, // by index in the caller's buttons
	primary_button_dropdown:    Maybe(Button_With_Dropdown_Options),
	disable_close_action:       bool,
	disable_close_button:       bool,
	disable_default_action:     bool, // no "OK" when there are no buttons
	close_on_click_outside:     bool,
	is_external_focus_allowed:  proc(data: rawptr, related_target: ^dom.Element) -> bool, // for popups outside the dialog
	on_visibility_change:       proc(data: rawptr, doc: ^dom.Document, visible: bool),
	button_styles:              Button_Styles,
	checkbox_styles:            Checkbox_Styles,
	input_box_styles:           Input_Box_Styles,
	dialog_styles:              Dialog_Styles,
}

// `values` belongs to the promise.
Dialog_Result :: struct {
	button:           int, // index in the caller's buttons
	checkbox_checked: Maybe(bool),
	values:           []string, // of the inputs; nil when the dialog was closed
}

@(private)
Dialog_Button_Entry :: struct {
	dialog: ^Dialog,
	label:  string, // owned, without the mnemonic markers
	index:  int, // in the caller's buttons
	key:    string, // the lowercase access key, owned; "" on macOS
	offset: int, // of the access key in `label`, in bytes
	unique: bool, // the first button with this access key
}

@(private)
Dialog_Dropdown_Action :: struct {
	dialog:   ^Dialog,
	original: ^base.Action,
	position: int,
	action:   ^base.Action, // owned
	pending:  base.Disposable,
}

Dialog :: struct {
	using widget:           Widget,
	container:              ^dom.Element,
	options:                Dialog_Options,
	element:                ^dom.Element, // the dialog box
	shadow_element:         ^dom.Element,
	modal_element:          ^dom.Element, // retained
	buttons_container:      ^dom.Element,
	message_detail_element: ^dom.Element,
	message_container:      ^dom.Element,
	footer_container:       ^dom.Element, // or nil
	footer_action_to_focus: ^dom.Element,
	icon_element:           ^dom.Element,
	toolbar_container:      ^dom.Element,
	checkbox:               ^Checkbox, // or nil
	button_bar:             ^Button_Bar,
	action_bar:             ^Action_Bar,
	close_action:           ^base.Action,
	focus_to_return:        ^dom.Element, // retained
	inputs:                 [dynamic]^Input_Box,
	buttons:                [dynamic]string, // owned
	entries:                []Dialog_Button_Entry, // in visual order
	dropdown_actions:       []Dialog_Dropdown_Action,
	dropdown_list:          []^base.Action,
	promise:                ^base.Promise(Dialog_Result),
	saw_escape_key_down:    bool,
}

// Free with dialog_destroy. Hidden until dialog_show. The `container` is usually the window's root element.
dialog_create :: proc(container: ^dom.Element, message: string, buttons: []string, options: Dialog_Options) -> ^Dialog {
	context.allocator = ui_heap()
	d := w_new(Dialog)
	d.container = container
	d.options = options
	d.inputs.allocator = ui_heap()
	d.buttons.allocator = ui_heap()
	o := &d.options

	// Backdrop
	d.modal_element = dom.node_retain(append_emmet(container, ".monaco-dialog-modal-block.dimmed"))
	for class in o.modal_block_extra_classes do dom.add_class(d.modal_element, class)
	widget_register(d, dom.add_listener(d.modal_element, .Click, d, proc(data: rawptr, e: ^dom.Event) {
		self := (^Dialog)(data)
		if e.target == self.modal_element do dom.focus(self.element) // guide users back into the dialog
	}))

	// Box
	d.shadow_element = append_emmet(d.modal_element, ".dialog-shadow")
	d.element = append_emmet(d.shadow_element, ".monaco-dialog-box", {"role", "dialog"}, {"tabindex", "-1"})
	if o.alignment == .Vertical do dom.add_class(d.element, "align-vertical")
	for class in o.extra_classes do dom.add_class(d.element, class)
	dom_hide(d.element)

	// Footer
	if o.render_footer != nil {
		d.footer_container = append_emmet(d.element, ".dialog-footer-row")
		o.render_footer(o.data, append_emmet(d.footer_container, "#monaco-dialog-footer.dialog-footer"))
		for link in dom.query_all(d.footer_container, "a") {
			w_set_tab_index(link, 0)
			if d.footer_action_to_focus == nil do d.footer_action_to_focus = link
		}
	}

	// Buttons
	for label in buttons do append(&d.buttons, w_clone(label))
	if len(buttons) == 0 && !o.disable_default_action do append(&d.buttons, w_clone("OK"))
	d.buttons_container = append_emmet(append_emmet(d.element, ".dialog-buttons-row"), ".dialog-buttons")

	// Message
	message_row := append_emmet(d.element, ".dialog-message-row")
	icon_label := "Info"
	#partial switch o.type {
	case .Error: icon_label = "Error"
	case .Warning: icon_label = "Warning"
	case .Pending: icon_label = "In Progress"
	}
	d.icon_element = append_emmet(message_row, "#monaco-dialog-icon.dialog-icon", {"aria-label", icon_label})
	if o.render_icon != nil {
		dom.add_class(d.icon_element, "custom-icon")
		o.render_icon(o.data, d.icon_element)
	}
	d.message_container = append_emmet(message_row, ".dialog-message-container")

	has_detail := o.detail != "" || o.detail_element != nil
	if has_detail || o.render_body != nil {
		message_element := append_emmet(d.message_container, ".dialog-message")
		set_inner_text(append_emmet(message_element, "#monaco-dialog-message-text.dialog-message-text"), message)
	}
	d.message_detail_element = append_emmet(d.message_container, "#monaco-dialog-message-detail.dialog-message-detail")
	switch {
	case o.detail_element != nil: dom.append_child(d.message_detail_element, o.detail_element)
	case has_detail || o.render_body == nil: set_inner_text(d.message_detail_element, o.detail if o.detail != "" else message)
	case: dom.style_set(d.message_detail_element, .Display, "none")
	}
	if o.render_body != nil do o.render_body(o.data, append_emmet(d.message_container, "#monaco-dialog-message-body.dialog-message-body"))
	if o.render_body != nil || o.detail_element != nil {
		for link in dom.query_all(d.message_container, "a") do w_set_tab_index(link, 0)
	}

	// Inputs
	for input in o.inputs {
		box := input_box_create(append_emmet(d.message_container, ".dialog-message-input"), nil, {
			placeholder = input.placeholder,
			type = "password" if input.type == .Password else "text",
			input_box_styles = o.input_box_styles,
		})
		if input.value != "" do input_box_set_value(box, input.value)
		append(&d.inputs, box)
	}

	// Checkbox
	if o.checkbox_label != "" {
		row := append_emmet(d.message_container, ".dialog-checkbox-row")
		d.checkbox = checkbox_create(container.doc, o.checkbox_label, o.checkbox_checked, o.checkbox_styles)
		dom.append_child(row, d.checkbox.dom_node)
		label := append_emmet(row, ".dialog-checkbox-message")
		set_inner_text(label, o.checkbox_label)
		widget_register(d, dom.add_listener(label, .Click, d, proc(data: rawptr, _: ^dom.Event) {
			self := (^Dialog)(data)
			checkbox_set_checked(self.checkbox, !checkbox_is_checked(self.checkbox))
		}))
	}

	// Toolbar
	d.toolbar_container = append_emmet(append_emmet(d.element, ".dialog-toolbar-row"), ".dialog-toolbar")
	apply_styles(d)
	return d
}

// element.innerText = text: line breaks become <br>.
@(private = "file")
set_inner_text :: proc(el: ^dom.Element, text: string) {
	dom.clear_children(el)
	rest := text
	first := true
	for line in strings.split_lines_iterator(&rest) {
		if !first do dom.append_child(el, dom.create_element(el.doc, "br"))
		first = false
		w_append_text(el, line)
	}
}

dialog_update_message :: proc(d: ^Dialog, message: string) {set_inner_text(d.message_detail_element, message)}

@(private = "file")
settle :: proc(d: ^Dialog, button: int, with_values: bool) {
	if d.promise == nil || base.promise_is_settled(d.promise) do return
	result := Dialog_Result{button = button}
	if d.checkbox != nil do result.checkbox_checked = checkbox_is_checked(d.checkbox)
	if with_values && len(d.inputs) > 0 {
		result.values = make([]string, len(d.inputs), ui_heap())
		for input, i in d.inputs do result.values[i] = w_clone(input_box_value(input))
	}
	base.promise_resolve(d.promise, result)
}

@(private = "file")
close :: proc(d: ^Dialog) {settle(d, d.options.cancel_id.? or_else 0, false)}

@(private = "file")
on_button_click :: proc(d: ^Dialog, position: int) {settle(d, d.entries[position].index, true)}

// Shows the dialog and moves the focus into it. The promise belongs to the caller, who destroys the dialog when it resolves; destroying
// the dialog first counts as closing it. Show a dialog once.
dialog_show :: proc(d: ^Dialog) -> ^base.Promise(Dialog_Result) {
	context.allocator = ui_heap()
	if d.promise != nil do return base.promise_retain(d.promise)
	doc := d.container.doc
	o := &d.options
	if focused := dom.active_element(doc); focused != nil do d.focus_to_return = dom.node_retain(focused)
	d.promise = base.promise_create(Dialog_Result, proc(value: Dialog_Result) {
		for s in value.values do w_delete(s)
		delete(value.values, ui_heap())
	})

	dom.clear_children(d.buttons_container)
	d.button_bar = button_bar_create(d.buttons_container, .Vertical if o.alignment == .Vertical else .Horizontal)
	arrange_buttons(d)
	for &entry, position in d.entries do add_button(d, &entry, position)

	widget_register(d, dom.add_listener(doc.window, .Key_Down, d, on_key_down, {capture = true}))
	widget_register(d, dom.add_listener(doc.window, .Key_Up, d, on_key_up, {capture = true}))
	widget_register(d, dom.add_listener(doc.window, .Blur, d, proc(data: rawptr, _: ^dom.Event) {
		dom.remove_class((^Dialog)(data).element, "show-mnemonics")
	}))

	// On mouse down rather than click, so that selecting text does not close the dialog when the mouse is released outside
	if o.close_on_click_outside && !o.disable_close_action {
		widget_register(d, dom.add_listener(d.modal_element, .Mouse_Down, d, proc(data: rawptr, e: ^dom.Event) {
			self := (^Dialog)(data)
			if e.target != self.modal_element do return
			event_helper_stop(e, true)
			close(self)
		}))
	}

	// Keep the focus inside
	widget_register(d, dom.add_listener(d.element, .Focusout, d, proc(data: rawptr, e: ^dom.Event) {
		self := (^Dialog)(data)
		related := e.related_target
		if related == nil || is_ancestor(related, self.element) do return
		allowed := self.options.is_external_focus_allowed
		if allowed != nil && allowed(self.options.data, related) do return
		old := self.focus_to_return
		self.focus_to_return = dom.node_retain(related)
		if old != nil do dom.node_release(old)
		if e.target != nil {
			dom.focus(e.target)
			event_helper_stop(e, true)
		}
	}))

	// Icon
	if o.render_icon == nil {
		if icon, ok := o.icon.?; ok do dom.add_class(d.icon_element, base.theme_icon_as_class_name(icon, context.temp_allocator))
		else {
			#partial switch o.type {
			case .None: dom.add_class(d.icon_element, "no-codicon")
			case .Error: add_icon(d, base.CODICON_DIALOG_ERROR)
			case .Warning: add_icon(d, base.CODICON_DIALOG_WARNING)
			case .Pending:
				add_icon(d, base.CODICON_LOADING)
				dom.add_class(d.icon_element, "codicon-modifier-spin")
			case: add_icon(d, base.CODICON_DIALOG_INFO)
			}
		}
	}

	if !o.disable_close_action && !o.disable_close_button {
		class := base.theme_icon_as_class_name(base.CODICON_DIALOG_CLOSE, context.temp_allocator)
		d.close_action = base.action_create("dialog.close", "Close Dialog", class, true, d, proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			close((^Dialog)(data))
			return nil
		})
		d.action_bar = action_bar_create(d.toolbar_container, {})
		action_bar_push(d.action_bar, {d.close_action}, {icon = true, label = false})
	}

	apply_styles(d)
	dom.set_attribute(d.element, "aria-modal", "true")
	dom.set_attribute(d.element, "aria-labelledby", "monaco-dialog-icon monaco-dialog-message-text")
	dom.set_attribute(
		d.element,
		"aria-describedby",
		"monaco-dialog-icon monaco-dialog-message-text monaco-dialog-message-detail monaco-dialog-message-body monaco-dialog-footer",
	)
	dom_show(d.element)
	if o.on_visibility_change != nil do o.on_visibility_change(o.data, doc, true)

	// Focus the first input, or the primary button
	if len(d.inputs) > 0 {
		input_box_focus(d.inputs[0])
		input_box_select(d.inputs[0])
	} else {
		focused := false
		for entry, position in d.entries do if entry.index == 0 {
			any_button_focus(d.button_bar.buttons[position])
			focused = true
		}
		if !focused do dom.focus(d.footer_action_to_focus if d.footer_action_to_focus != nil else d.element)
	}
	return base.promise_retain(d.promise)
}

// Gives the focus back. Safe inside a callback of the dialog.
dialog_destroy :: proc(d: ^Dialog) {
	close(d)
	base.promise_release(d.promise)
	shown := d.promise != nil
	d.promise = nil
	widget_destroy(d)
	if d.action_bar != nil do action_bar_destroy(d.action_bar)
	if d.close_action != nil do w_destroy_action_later(d.close_action)
	if d.button_bar != nil do button_bar_destroy(d.button_bar)
	for &a in d.dropdown_actions {
		base.dispose(&a.pending)
		a.action.callback = nil // an open menu may still show it
		w_destroy_action_later(a.action)
		a.action = nil
	}
	w_free_later(raw_data(d.dropdown_actions)) // one of them may be running
	delete(d.dropdown_list, ui_heap())
	for input in d.inputs do input_box_destroy(input)
	delete(d.inputs)
	if d.checkbox != nil do checkbox_destroy(d.checkbox)
	if o := &d.options; shown && o.on_visibility_change != nil do o.on_visibility_change(o.data, d.container.doc, false)
	ui_release_node(&d.modal_element)
	for label in d.buttons do w_delete(label)
	delete(d.buttons)
	for e in d.entries {
		w_delete(e.label)
		w_delete(e.key)
	}
	w_free_later(raw_data(d.entries)) // a click handler may be running
	if d.focus_to_return != nil {
		if dom.is_connected(d.focus_to_return) do dom.focus(d.focus_to_return)
		dom.node_release(d.focus_to_return)
	}
	w_free_later(d)
}

@(private = "file")
add_icon :: proc(d: ^Dialog, icon: base.Theme_Icon) {
	dom.add_class(d.icon_element, base.theme_icon_as_class_name(icon, context.temp_allocator))
}

// ---- buttons ----

// Removes the `&&` markers from a label and finds its access key, either inline (`&&Yes`) or in parentheses, as in translated labels
// (`Label(&&Y)`).
@(private = "file")
parse_button_mnemonic :: proc(e: ^Dialog_Button_Entry, label: string) {
	plain :: proc(s: string) -> string {return base.mnemonic_button_label(s, context.temp_allocator).without_mnemonic}
	when !base.IS_MACINTOSH {
		for i in 0 ..< len(label) {
			parenthesized := strings.has_prefix(label[i:], "(&&")
			if !parenthesized && !strings.has_prefix(label[i:], "&&") do continue
			start := i + (3 if parenthesized else 2)
			char, size := utf8.decode_rune(label[start:])
			if size == 0 || char == '&' || strings.is_space(char) do continue
			end := start + size
			if parenthesized && !strings.has_prefix(label[end:], ")") do continue
			key := label[start:end]
			before := plain(label[:i])
			if parenthesized {
				e.label = strings.concatenate({before, "(", key, ")", plain(label[end + 1:])}, ui_heap())
				e.offset = len(before) + 1
			} else {
				e.label = strings.concatenate({before, key, plain(label[end:])}, ui_heap())
				e.offset = len(before)
			}
			e.key = strings.to_lower(key, ui_heap())
			return
		}
	}
	e.label = w_clone(plain(label))
}

// Wraps the access key in a `.mnemonic` span, which is underlined while Alt is held.
@(private = "file")
render_button_mnemonic :: proc(button: ^dom.Element, e: ^Dialog_Button_Entry) {
	for n := dom.next_node(button, button); n != nil; n = dom.next_node(n, button) {
		if n.kind != .Text || w_utf8(dom.text_content(n, context.temp_allocator)) != e.label do continue
		_, size := utf8.decode_rune(e.label[e.offset:])
		span := dom.create_element(button.doc, "span")
		w_append_text(span, e.label[:e.offset])
		w_append_text(append_emmet(span, "span.mnemonic"), e.label[e.offset:][:size])
		w_append_text(span, e.label[e.offset + size:])
		dom.insert_before(n.parent, span, n)
		dom.destroy(n)
		return
	}
}

// Fills d.entries: the cancel button goes last on Windows, and first on macOS and Linux, where the row is reversed.
@(private = "file")
arrange_buttons :: proc(d: ^Dialog) {
	n := len(d.buttons)
	order := make([dynamic]int, 0, n, context.temp_allocator)
	for i in 0 ..< n do append(&order, i)
	if n >= 2 && d.options.alignment != .Vertical {
		if cancel, ok := d.options.cancel_id.?; ok && cancel >= 0 && cancel < n - 1 {
			ordered_remove(&order, cancel)
			append(&order, cancel)
		}
		when ODIN_OS != .Windows do slice.reverse(order[:])
	}
	d.entries = make([]Dialog_Button_Entry, n, ui_heap())
	for index, position in order {
		e := &d.entries[position]
		e.dialog, e.index = d, index
		parse_button_mnemonic(e, d.buttons[index])
	}
	// The caller's first button wins when labels share a key.
	for &e in d.entries {
		e.unique = e.key != ""
		for other in d.entries do if other.key == e.key && other.index < e.index do e.unique = false
	}
}

@(private = "file")
add_button :: proc(d: ^Dialog, e: ^Dialog_Button_Entry, position: int) {
	o := &d.options
	primary := e.index == 0
	button_options: Dialog_Button_Options
	if e.index < len(o.button_options) do button_options = o.button_options[e.index]
	plain := Button_Options {
		styles    = o.button_styles,
		secondary = !primary,
	}

	button: Any_Button
	if dropdown, ok := o.primary_button_dropdown.?; ok && primary {
		actions := resolve_actions(dropdown.actions)
		d.dropdown_actions = make([]Dialog_Dropdown_Action, len(actions), ui_heap())
		d.dropdown_list = make([]^base.Action, len(actions), ui_heap())
		for a, i in actions {
			wrapper := &d.dropdown_actions[i]
			wrapper^ = {dialog = d, original = a, position = position}
			wrapper.action = base.to_action({
				id = a.id,
				label = a.label,
				tooltip = a.tooltip,
				enabled = a.enabled,
				checked = a.checked,
				class = a.class,
				data = wrapper,
				callback = run_dropdown_action,
			})
			if a.kind == .Separator do wrapper.action.kind = .Separator
			d.dropdown_list[i] = wrapper.action
		}
		dropdown.button.styles = o.button_styles
		dropdown.dropdown_layer = 2600 // above the dialog
		dropdown.actions = d.dropdown_list
		button = button_bar_add_button_with_dropdown(d.button_bar, dropdown)
	} else if button_options.sublabel != "" do button = button_bar_add_button_with_description(d.button_bar, plain)
	else do button = button_bar_add_button(d.button_bar, plain)

	if button_options.style_button != nil do button_options.style_button(button_options.style_data, button)
	any_button_set_label(button, e.label)
	if b, ok := button.(^Button_With_Description); ok do button_with_description_set_description(b, button_options.sublabel)
	if e.unique {
		element := any_button_primary(button).element
		render_button_mnemonic(element, e)
		dom.set_attribute(element, "aria-keyshortcuts", fmt.tprintf("Alt+%s", strings.to_upper(e.key, context.temp_allocator)))
	}
	base.subscribe(any_button_on_did_click(button), e, proc(data: rawptr, event: ^dom.Event) {
		entry := (^Dialog_Button_Entry)(data)
		if event != nil do event_helper_stop(event)
		settle(entry.dialog, entry.index, true)
	})
}

// Runs the caller's action, and then answers as if the primary button was clicked.
@(private = "file")
run_dropdown_action :: proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
	wrapper := (^Dialog_Dropdown_Action)(data)
	p := base.action_run(wrapper.original)
	if wrapper.action == nil do return p // the action destroyed the dialog
	base.dispose(&wrapper.pending)
	wrapper.pending = base.promise_then(p, wrapper, proc(data: rawptr, _: struct{}, err: base.Error) {
		self := (^Dialog_Dropdown_Action)(data)
		self.pending = {}
		if err == nil do on_button_click(self.dialog, self.position)
	})
	return p
}

// ---- keyboard ----

@(private = "file")
mnemonic_position :: proc(d: ^Dialog, key: string) -> (int, bool) {
	lower := strings.to_lower(key, context.temp_allocator)
	for e, i in d.entries do if e.unique && e.key == lower do return i, true
	return 0, false
}

@(private = "file")
is_external :: proc(d: ^Dialog, target: ^dom.Node) -> bool {
	allowed := d.options.is_external_focus_allowed
	return allowed != nil && target != nil && target.kind == .Element && allowed(d.options.data, target)
}

@(private = "file")
is_editable_target :: proc(target: ^dom.Node) -> bool {
	if target == nil || target.kind != .Element do return false
	if is_editable_element(target) do return true
	host := dom.closest(target, "[contenteditable]")
	return host != nil && dom.get_attribute(host, "contenteditable") != "false"
}

@(private = "file")
on_key_down :: proc(data: rawptr, e: ^dom.Event) {
	d := (^Dialog)(data)
	o := &d.options
	event := standard_keyboard_event(e)
	if w_key(&event, .Escape) do d.saw_escape_key_down = true
	if standard_keyboard_event_equals(&event, base.KEY_MOD_ALT) {
		dom.prevent_default(e)
		dom.add_class(d.element, "show-mnemonics")
	}

	// Alt and an access key, like native dialogs on Windows and Linux
	if event.alt_key && !event.ctrl_key && !event.shift_key && !event.meta_key {
		// The typed key first, then the key code, so that Latin access keys work on other layouts
		position, found := mnemonic_position(d, e.key)
		if !found do position, found = mnemonic_position(d, base.key_code_utils_to_string(event.key_code))
		if found {
			event_helper_stop(e, true)
			if button_is_enabled(any_button_primary(d.button_bar.buttons[position])) do on_button_click(d, position)
			return
		}
	}

	if w_key(&event, .Enter) {
		// Enter in an input accepts the dialog.
		for input in d.inputs do if input_box_has_focus(input) {
			event_helper_stop(e)
			button := 0
			for entry in d.entries do if entry.index != (o.cancel_id.? or_else -1) {
				button = entry.index
				break
			}
			settle(d, button, true)
			break
		}
		return
	}

	// Cmd+D chooses the "Don't Save" button.
	when base.IS_MACINTOSH {
		if w_key(&event, .Key_D, base.KEY_MOD_CTRL_CMD) {
			event_helper_stop(e)
			if len(d.entries) > 1 && (o.cancel_id.? or_else -1) != 1 do settle(d, 1, true)
			return
		}
	}
	if w_key(&event, .Space) do return

	tab, back_tab := w_key(&event, .Tab), w_key(&event, .Tab, base.KEY_MOD_SHIFT)
	right, left := w_key(&event, .Right_Arrow), w_key(&event, .Left_Arrow)
	if tab || back_tab || (right || left) && !is_editable_target(e.target) {
		if is_external(d, e.target) do return
		move_focus(d, tab || right)
		event_helper_stop(e, true)
	} else if o.key_event_processor != nil do o.key_event_processor(o.data, &event)
}

// Through everything that takes the focus, in visual order and around the ends.
@(private = "file")
move_focus :: proc(d: ^Dialog, forward: bool) {
	elements := make([dynamic]^dom.Element, context.temp_allocator)
	append(&elements, ..dom.query_all(d.message_container, "a"))
	for input in d.inputs do append(&elements, input.input)
	if d.checkbox != nil do append(&elements, d.checkbox.dom_node)
	for button in d.button_bar.buttons {
		append(&elements, any_button_primary(button).element)
		if b, ok := button.(^Button_With_Dropdown); ok do append(&elements, b.dropdown_button.element)
	}
	if d.footer_container != nil do append(&elements, ..dom.query_all(d.footer_container, "a"))
	n := len(elements)
	if n == 0 do return // the focus stays
	focused, found := slice.linear_search(elements[:], dom.active_element(d.element.doc))
	next: int
	switch {
	case forward: next = (focused + 1) % n if found else 0
	case: next = (focused - 1 + n) % n if found else n - 1
	}
	dom.focus(elements[next])
}

@(private = "file")
on_key_up :: proc(data: rawptr, e: ^dom.Event) {
	d := (^Dialog)(data)
	if is_external(d, e.target) do return // such as Space on a checkbox in a permitted popup
	event_helper_stop(e, true)
	event := standard_keyboard_event(e)
	if !e.alt_key do dom.remove_class(d.element, "show-mnemonics")
	if !d.options.disable_close_action && w_key(&event, .Escape) && d.saw_escape_key_down do close(d)
}

@(private = "file")
apply_styles :: proc(d: ^Dialog) {
	s := &d.options.dialog_styles
	w_style(d.shadow_element, .Box_Shadow, fmt.tprintf("0 0px 8px %s", s.dialog_shadow) if s.dialog_shadow != "" else "")
	w_style(d.element, .Color, s.dialog_foreground)
	w_style(d.element, .Background_Color, s.dialog_background)
	w_style(d.element, .Border, fmt.tprintf("1px solid %s", s.dialog_border) if s.dialog_border != "" else "")

	if s.text_link_foreground != "" {
		for root in ([?]^dom.Element{d.message_container, d.footer_container}) {
			if root == nil do continue
			for link in dom.query_all(root, "a") {
				if dom.has_class(link, "monaco-button") do continue
				dom.style_set(link, .Color, s.text_link_foreground)
				// Links must differ by more than their color (WCAG 1.4.1).
				dom.style_set_property(link, "text-decoration", "underline")
			}
		}
	}

	color := s.info_icon_foreground
	#partial switch d.options.type {
	case .None: color = ""
	case .Error: color = s.error_icon_foreground
	case .Warning: color = s.warning_icon_foreground
	}
	if color != "" do dom.style_set(d.icon_element, .Color, color)
}

DIALOG_CSS :: `
.monaco-dialog-modal-block {
	position: fixed;
	height: 100%;
	width: 100%;
	left: 0;
	top: 0;
	z-index: 2575;
	display: flex;
	justify-content: center;
	align-items: center;
}

.monaco-dialog-modal-block.dimmed {
	background: rgba(0, 0, 0, 0.5);
}

.monaco-dialog-box {
	display: flex;
	flex-direction: column-reverse;
	width: min-content;
	min-width: 480px;
	max-width: 90vw;
	max-height: 90vh;
	min-height: 75px;
	padding: 8px;
	transform: translate3d(0px, 0px, 0px);
	border-radius: var(--vscode-cornerRadius-xLarge);
	box-shadow: var(--vscode-shadow-xl);
}

.monaco-dialog-box.align-vertical {
	min-width: 350px;
}

.monaco-dialog-box .dialog-toolbar-row {
	height: 20px;
	padding-bottom: 4px;
}

.monaco-dialog-box .dialog-toolbar-row .actions-container {
	justify-content: flex-end;
}

.monaco-dialog-box .dialog-message-row,
.monaco-dialog-box .dialog-footer-row {
	display: flex;
	flex-grow: 1;
	align-items: center;
	padding: 0 8px 0 12px;
	min-height: 0;
	overflow: hidden;
}

.monaco-dialog-box.align-vertical .dialog-message-row {
	flex-direction: column;
}

.monaco-dialog-box.align-vertical .dialog-message-row .dialog-message-container {
	min-height: 0;
}

.monaco-dialog-box .dialog-message-row > .dialog-icon.codicon {
	flex: 0 0 24px;
	height: 24px;
	font-size: 24px;
}

.monaco-dialog-box.align-vertical .dialog-message-row > .dialog-icon.codicon {
	flex: 0 0 64px;
	height: 64px;
	font-size: 64px;
}

.monaco-dialog-box:not(.align-vertical) .dialog-message-row > .dialog-icon.codicon {
	align-self: baseline;
}

.monaco-dialog-box .dialog-message-row > .dialog-icon.custom-icon {
	display: flex;
	flex: 0 0 auto;
}

.monaco-dialog-box:not(.align-vertical) .dialog-message-row .dialog-message-container {
	align-self: stretch;
}

.monaco-dialog-box .dialog-message-row .dialog-message-container,
.monaco-dialog-box .dialog-footer-row {
	display: flex;
	flex-direction: column;
	overflow-y: auto;
	overflow-x: hidden;
	text-overflow: ellipsis;
	user-select: text;
	-webkit-user-select: text;
	word-wrap: break-word;
	white-space: normal;
}

.monaco-dialog-box .dialog-footer-row {
	margin-top: 20px;
}

.monaco-dialog-box:not(.align-vertical) .dialog-message-row .dialog-message-container,
.monaco-dialog-box:not(.align-vertical) .dialog-footer-row {
	padding-left: 12px;
}

.monaco-dialog-box.align-vertical .dialog-message-row .dialog-message-container,
.monaco-dialog-box.align-vertical .dialog-footer-row {
	align-items: center;
	text-align: center;
}

.monaco-dialog-box .dialog-message-row .dialog-message-container ul,
.monaco-dialog-box .dialog-footer-row ul {
	padding-inline-start: 20px;
}

.monaco-dialog-box .dialog-message-row .dialog-message-container .dialog-message {
	font-size: 14px;
	font-weight: 600;
	flex-grow: 1;
	white-space: normal;
	word-wrap: break-word;
	min-height: 22px;
	margin-bottom: 4px;
	display: flex;
	align-items: center;
}

.monaco-dialog-box .dialog-message-row .dialog-message-container .dialog-message-detail {
	line-height: 20px;
	flex: 1;
	white-space: pre-wrap;
}

.monaco-dialog-box .dialog-message-row .dialog-message-container .dialog-message a:focus,
.monaco-dialog-box .dialog-message-row .dialog-message-container .dialog-message-detail a:focus {
	outline-width: 1px;
	outline-style: solid;
}

.monaco-dialog-box .dialog-message-row .dialog-message-container .dialog-checkbox-row {
	padding: 15px 0px 0px;
	display: flex;
}

.monaco-dialog-box .dialog-message-row .dialog-message-container .dialog-checkbox-row .dialog-checkbox-message {
	cursor: pointer;
	user-select: none;
	-webkit-user-select: none;
	flex: 1;
}

.monaco-dialog-box .dialog-message-row .dialog-message-container .dialog-message-input {
	padding: 15px 0px 0px;
	display: flex;
}

.monaco-dialog-box .dialog-message-row .dialog-message-container .dialog-message-input .monaco-inputbox {
	flex: 1;
}

.monaco-dialog-box code {
	font-family: var(--monaco-monospace-font);
}

.monaco-dialog-box > .dialog-buttons-row {
	display: flex;
	align-items: center;
	padding-right: 1px;
	overflow: hidden;
	white-space: nowrap;
	padding: 20px 0px 0px;
}

.monaco-dialog-box > .dialog-buttons-row > .dialog-buttons {
	display: flex;
	width: 100%;
}

.monaco-dialog-box:not(.align-vertical) > .dialog-buttons-row > .dialog-buttons {
	overflow: hidden;
	justify-content: flex-end;
	margin-left: 67px;
}

.monaco-dialog-box.align-vertical > .dialog-buttons-row > .dialog-buttons {
	margin-left: 5px;
	margin-right: 5px;
	flex-direction: column;
}

.monaco-dialog-box > .dialog-buttons-row > .dialog-buttons > .monaco-button {
	overflow: hidden;
	text-overflow: ellipsis;
	margin: 4px;
	outline-offset: 1px !important;
}

.monaco-dialog-box.align-vertical > .dialog-buttons-row > .dialog-buttons > .monaco-button {
	margin: 4px 0;
}

.monaco-dialog-box:not(.align-vertical) > .dialog-buttons-row > .dialog-buttons > .monaco-button {
	width: fit-content;
}

.monaco-dialog-box:not(.align-vertical) > .dialog-buttons-row > .dialog-buttons > .monaco-button-dropdown {
	margin: 4px 5px;
}

.monaco-dialog-box.align-vertical > .dialog-buttons-row > .dialog-buttons > .monaco-button-dropdown {
	width: 100%;
}

.monaco-dialog-box.show-mnemonics > .dialog-buttons-row .mnemonic {
	text-decoration: underline;
}

.monaco-dialog-box > .dialog-buttons-row > .dialog-buttons > .monaco-button-dropdown:focus-within {
	outline-offset: 2px !important;
	outline-width: 1px;
	outline-style: solid;
	outline-color: var(--vscode-focusBorder);
	border-radius: 4px;
}

.monaco-dialog-box.align-vertical > .dialog-buttons-row > .dialog-buttons > .monaco-button-dropdown > .monaco-text-button {
	width: 100%;
}

.monaco-dialog-box > .dialog-buttons-row > .dialog-buttons > .monaco-button-dropdown > .monaco-dropdown-button {
	padding: 0 4px;
}

.monaco-dialog-modal-block .dialog-shadow {
	border-radius: var(--vscode-cornerRadius-xLarge);
}
`
