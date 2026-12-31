// Ported from vscode/src/vs/base/browser/ui/button/button.ts (MIT)
package base_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"

@(init, private = "file")
register_button_css :: proc "contextless" () {register_widget_css("button", BUTTON_CSS)}

// CSS values; "" = none.
Button_Styles :: struct {
	button_background:                 string,
	button_hover_background:           string,
	button_foreground:                 string,
	button_separator:                  string,
	button_secondary_background:       string,
	button_secondary_hover_background: string,
	button_secondary_foreground:       string,
	button_secondary_border:           string,
	button_border:                     string,
}

UNTHEMED_BUTTON_STYLES :: Button_Styles {
	button_background       = "#0E639C",
	button_hover_background = "#006BB3",
	button_separator        = "#ffffff",
	button_foreground       = "#ffffff",
}

Button_Options :: struct {
	using styles:        Button_Styles,
	title:               Maybe(string),
	title_from_label:    bool, // `title: true`
	aria_label:          Maybe(string), // default: `title`
	support_icons:       bool,
	support_short_label: bool,
	secondary:           bool,
	small:               bool,
	hover_delegate:      ^Hover_Delegate,
	disabled:            bool,
}

// Button, and ButtonWithIcon when made with button_with_icon_create.
Button :: struct {
	options:             Button_Options, // title and aria_label are owned
	element:             ^dom.Element, // retained
	label:               Label_Text, // read only, owned
	label_element:       ^dom.Element, // with short labels, or the Markdown label of a button with an icon
	label_short_element: ^dom.Element,
	icon_element:        ^dom.Element, // of a button with an icon
	hover:               Managed_Hover,
	hover_style_applied: bool,
	on_did_click:        base.Emitter(^dom.Event), // the click or key event
	on_did_escape:       base.Emitter(^dom.Event),
	focus_tracker:       Focus_Tracker,
}

// Free with button_destroy.
button_create :: proc(container: ^dom.Element, options: Button_Options) -> ^Button {
	context.allocator = ui_heap()
	b := w_new(Button)
	b.label = w_clone("")
	b.options = options
	if title, ok := options.title.?; ok do b.options.title = w_clone(title)
	if label, ok := options.aria_label.?; ok do b.options.aria_label = w_clone(label)

	el := dom.create_element(container.doc, "a")
	b.element = dom.node_retain(el)
	dom.add_class(el, "monaco-button")
	w_set_tab_index(el, 0)
	dom.set_attribute(el, "role", "button")
	dom.toggle_class(el, "secondary", options.secondary)
	dom.toggle_class(el, "small", options.small)
	button_update_styles(b, false)

	if options.support_short_label {
		b.label_short_element = append_emmet(el, "div.monaco-button-label-short")
		b.label_element = append_emmet(el, "div.monaco-button-label")
		dom.add_class(el, "monaco-text-button-with-short-label")
	}
	if title, ok := options.title.?; ok do button_set_title(b, title)
	if label, ok := options.aria_label.?; ok do dom.set_attribute(el, "aria-label", label)
	dom.append_child(container, el)
	button_set_enabled(b, !options.disabled)

	gesture_add_target(el)
	on_click :: proc(data: rawptr, e: ^dom.Event) {
		self := (^Button)(data)
		if !button_is_enabled(self) {
			event_helper_stop(e)
			return
		}
		base.fire(&self.on_did_click, e)
	}
	dom.add_listener(el, .Click, b, on_click)
	dom.add_custom_listener(el, GESTURE_TAP, b, on_click)
	dom.add_listener(el, .Key_Down, b, proc(data: rawptr, e: ^dom.Event) {
		self := (^Button)(data)
		event := standard_keyboard_event(e)
		if button_is_enabled(self) && (w_key(&event, .Enter) || w_key(&event, .Space)) {
			base.fire(&self.on_did_click, e)
		} else if w_key(&event, .Escape) {
			base.fire(&self.on_did_escape, e)
			if self.element != nil do dom.blur(self.element)
		} else do return
		event_helper_stop(e, true)
	})
	dom.add_listener(el, .Mouse_Over, b, proc(data: rawptr, _: ^dom.Event) {
		self := (^Button)(data)
		if button_is_enabled(self) do button_update_styles(self, true)
	})
	dom.add_listener(el, .Mouse_Out, b, proc(data: rawptr, _: ^dom.Event) {
		button_update_styles((^Button)(data), false) // restore standard styles
	})

	// Also set hover background when button is focused for feedback
	focus_tracker_init(&b.focus_tracker, el)
	base.subscribe(&b.focus_tracker.on_did_focus, b, proc(data: rawptr, _: struct{}) {
		self := (^Button)(data)
		if button_is_enabled(self) do button_update_styles(self, true)
	})
	base.subscribe(&b.focus_tracker.on_did_blur, b, proc(data: rawptr, _: struct{}) {
		self := (^Button)(data)
		if button_is_enabled(self) do button_update_styles(self, false)
	})
	return b
}

// A button with an icon to the left and a label to the right, with proper separation and wrapping of a Markdown label.
// Short labels are not supported. Free with button_destroy.
button_with_icon_create :: proc(container: ^dom.Element, options: Button_Options) -> ^Button {
	assert(!options.support_short_label, "a button with an icon does not support short labels")
	b := button_create(container, options)
	dom.add_class(b.element, "monaco-icon-button")
	b.icon_element = append_emmet(b.element, "div")
	b.label_element = append_emmet(b.element, "div.monaco-button-mdlabel")
	return b
}

button_destroy :: proc(b: ^Button) {
	focus_tracker_destroy(&b.focus_tracker)
	managed_hover_dispose(&b.hover)
	base.emitter_destroy(&b.on_did_click)
	base.emitter_destroy(&b.on_did_escape)
	ui_release_node(&b.element)
	w_label_destroy(&b.label)
	if title, ok := b.options.title.?; ok do w_delete(title)
	if label, ok := b.options.aria_label.?; ok do w_delete(label)
	b.options.title, b.options.aria_label = nil, nil
	w_free_later(b)
}

@(private = "file")
button_update_styles :: proc(b: ^Button, hover: bool) {
	if b.element == nil do return
	o := &b.options
	background, foreground, border: string
	if o.secondary {
		background = o.button_secondary_hover_background if hover else o.button_secondary_background
		foreground, border = o.button_secondary_foreground, o.button_secondary_border
	} else {
		background = o.button_hover_background if hover else o.button_background
		foreground, border = o.button_foreground, o.button_border
	}
	w_style(b.element, .Background_Color, background)
	w_style(b.element, .Color, foreground)
	w_style(b.element, .Border, fmt.tprintf("1px solid %s", border) if border != "" else "")
	b.hover_style_applied = hover
}

button_set_label :: proc(b: ^Button, value: Label_Text) {
	if w_label_equal(b.label, value) do return
	dom.add_class(b.element, "monaco-text-button")
	target := b.label_element if b.label_element != nil else b.element

	switch v in value {
	case base.Markdown_String:
		dom.clear_children(target)
		render_inline_markdown(target, v)
	case string:
		if b.options.support_icons {
			dom.clear_children(target)
			w_append_label_with_icons(target, v, true)
		} else do dom.set_text_utf8(target, v)
	case:
		dom.clear_children(target)
	}

	title := ""
	if t, ok := b.options.title.?; ok do title = t
	else if b.options.title_from_label do title = label_plaintext(value)
	button_set_title(b, title)
	apply_aria_label(b)

	next := w_label_clone(value)
	w_label_destroy(&b.label)
	b.label = next
}

button_set_label_short :: proc(b: ^Button, value: string) {
	if b.label_short_element == nil do return
	if b.options.support_icons {
		dom.clear_children(b.label_short_element)
		w_append_label_with_icons(b.label_short_element, value, true)
	} else do dom.set_text_utf8(b.label_short_element, value)
}

@(private = "file")
apply_aria_label :: proc(b: ^Button) {
	if label, ok := b.options.aria_label.?; ok do dom.set_attribute(b.element, "aria-label", label)
	else if title, has_title := b.options.title.?; has_title do dom.set_attribute(b.element, "aria-label", title)
}

button_set_icon :: proc(b: ^Button, icon: base.Theme_Icon) {
	apply_aria_label(b)
	class := base.theme_icon_as_class_name(icon, context.temp_allocator)
	if b.icon_element != nil {
		dom.set_attribute(b.icon_element, "class", class)
		return
	}
	old := make([dynamic]string, context.temp_allocator)
	for a in dom.class_list(b.element) {
		name := dom.atom_string(a)
		if strings.has_prefix(name, "codicon-") do append(&old, name)
	}
	for name in old do dom.remove_class(b.element, name)
	dom.add_class(b.element, class)
}

button_set_enabled :: proc(b: ^Button, value: bool) {
	dom.toggle_class(b.element, "disabled", !value)
	dom.set_attribute(b.element, "aria-disabled", "false" if value else "true")
	if value do w_set_tab_index(b.element, 0)
	// Disabled buttons never show hover feedback, and the blur handler only resets it while enabled, so clear any hover style
	// applied before disabling.
	else if b.hover_style_applied do button_update_styles(b, false)
}

button_is_enabled :: proc(b: ^Button) -> bool {return b.element != nil && !dom.has_class(b.element, "disabled")}

button_set_secondary :: proc(b: ^Button, value: bool) {
	dom.toggle_class(b.element, "secondary", value)
	b.options.secondary = value
	button_update_styles(b, false)
}

button_set_checked :: proc(b: ^Button, value: bool) {
	dom.toggle_class(b.element, "checked", value)
	dom.set_attribute(b.element, "aria-pressed", "true" if value else "false")
}

button_is_checked :: proc(b: ^Button) -> bool {return dom.has_class(b.element, "checked")}

button_set_title :: proc(b: ^Button, title: string) {
	if b.hover.update != nil {
		managed_hover_update(b.hover, title)
	} else if title != "" {
		delegate := b.options.hover_delegate
		if delegate == nil do delegate = get_default_hover_delegate(.Element)
		b.hover = w_setup_managed_hover(delegate, b.element, title)
	}
}

button_set_aria_label :: proc(b: ^Button, label: string) {dom.set_attribute(b.element, "aria-label", label)}
button_focus :: proc(b: ^Button) {dom.focus(b.element)}
button_has_focus :: proc(b: ^Button) -> bool {return is_active_element(b.element)}

// ---------------------------------------------------------------------------------------------------------------------

Button_With_Dropdown_Options :: struct {
	using button:                   Button_Options,
	context_menu_provider:          Context_Menu_Provider,
	actions:                        Actions_Or_Provider, // borrowed
	action_runner:                  ^base.Action_Runner,
	no_primary_action_in_dropdown:  bool, // `addPrimaryActionToDropdown: false`
	dropdown_layer:                 Maybe(int), // dropdown menus with higher layers are rendered higher in z-index order
}

Button_With_Dropdown :: struct {
	primary_button:      ^Button,
	dropdown_button:     ^Button,
	action:              ^base.Action, // the primary button in the menu
	separator_container: ^dom.Element,
	separator:           ^dom.Element,
	element:             ^dom.Element, // retained
	on_did_click:        base.Emitter(^dom.Event), // nil when chosen in the menu
	hover_delegate:      ^Hover_Delegate, // owned; nil when given
	options:             Button_With_Dropdown_Options,
	sessions:            Menu_Sessions,
}

// Free with button_with_dropdown_destroy.
button_with_dropdown_create :: proc(container: ^dom.Element, options: Button_With_Dropdown_Options) -> ^Button_With_Dropdown {
	context.allocator = ui_heap()
	b := w_new(Button_With_Dropdown)
	b.element = dom.node_retain(append_emmet(container, "div.monaco-button-dropdown"))
	o := options
	if o.hover_delegate == nil {
		b.hover_delegate = create_instant_hover_delegate()
		o.hover_delegate = b.hover_delegate
	}
	b.options = o
	b.options.title, b.options.aria_label = nil, nil // borrowed strings that only the buttons need

	b.primary_button = button_create(b.element, o.button)
	base.subscribe(&b.primary_button.on_did_click, b, proc(data: rawptr, e: ^dom.Event) {
		base.fire(&(^Button_With_Dropdown)(data).on_did_click, e)
	})
	b.action = base.to_action({
		id = "primaryAction",
		data = b,
		callback = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			if data != nil do base.fire(&(^Button_With_Dropdown)(data).on_did_click, nil)
			return nil
		},
	})

	b.separator_container = append_emmet(b.element, "div.monaco-button-dropdown-separator")
	b.separator = append_emmet(b.separator_container, "div")
	if border := o.button_secondary_border if o.secondary else o.button_border; border != "" {
		line := fmt.tprintf("1px solid %s", border)
		dom.style_set_property(b.separator_container, "border-top", line)
		dom.style_set_property(b.separator_container, "border-bottom", line)
	}
	w_style(b.separator_container, .Background_Color, o.button_secondary_background if o.secondary else o.button_background)
	w_style(b.separator, .Background_Color, o.button_separator)

	second := o.button
	second.title = "More Actions..."
	second.support_icons = true
	b.dropdown_button = button_create(b.element, second)
	dom.set_attribute(b.dropdown_button.element, "aria-haspopup", "true")
	dom.set_attribute(b.dropdown_button.element, "aria-expanded", "false")
	dom.add_class(b.dropdown_button.element, "monaco-dropdown-button")
	button_set_icon(b.dropdown_button, base.CODICON_DROP_DOWN_BUTTON)
	base.subscribe(&b.dropdown_button.on_did_click, b, proc(data: rawptr, _: ^dom.Event) {show_button_dropdown((^Button_With_Dropdown)(data))})
	return b
}

@(private = "file")
show_button_dropdown :: proc(b: ^Button_With_Dropdown) {
	if b.options.context_menu_provider.show_context_menu == nil do return
	primary: []^base.Action
	if !b.options.no_primary_action_in_dropdown do primary = {b.action}
	actions := resolve_actions(b.options.actions)
	if len(primary) + len(actions) == 0 do return // context menu services do not show an empty menu
	dom.set_attribute(b.dropdown_button.element, "aria-expanded", "true")
	p := b.options.context_menu_provider
	p.show_context_menu(p.data, {
		data = menu_session_begin(&b.sessions, b, primary, actions),
		get_anchor = proc(data: rawptr) -> Context_Menu_Anchor {
			self := (^Button_With_Dropdown)((^Menu_Session)(data).owner)
			if self == nil do return nil
			return self.dropdown_button.element
		},
		get_actions = proc(data: rawptr) -> []^base.Action {return (^Menu_Session)(data).actions},
		action_runner = b.options.action_runner,
		on_hide = proc(data: rawptr, _: bool) {
			s := (^Menu_Session)(data)
			if self := (^Button_With_Dropdown)(s.owner); self != nil && self.sessions.first == s {
				dom.set_attribute(self.dropdown_button.element, "aria-expanded", "false")
			}
			menu_session_end(s)
		},
		layer = b.options.dropdown_layer,
	})
}

button_with_dropdown_destroy :: proc(b: ^Button_With_Dropdown) {
	b.action.data = nil
	menu_sessions_orphan(&b.sessions, b.action)
	b.action = nil
	button_destroy(b.primary_button)
	button_destroy(b.dropdown_button)
	base.emitter_destroy(&b.on_did_click)
	scoped_hover_delegate_destroy(b.hover_delegate)
	ui_release_node(&b.element)
	w_free_later(b)
}

button_with_dropdown_set_label :: proc(b: ^Button_With_Dropdown, value: string) {
	button_set_label(b.primary_button, value)
	base.action_set_label(b.action, value)
}

button_with_dropdown_set_enabled :: proc(b: ^Button_With_Dropdown, enabled: bool) {
	button_set_enabled(b.primary_button, enabled)
	button_set_enabled(b.dropdown_button, enabled)
	dom.toggle_class(b.element, "disabled", !enabled)
}

button_with_dropdown_has_focus :: proc(b: ^Button_With_Dropdown) -> bool {
	return button_has_focus(b.primary_button) || button_has_focus(b.dropdown_button)
}

// ---------------------------------------------------------------------------------------------------------------------

// A button and a description below it. `button.element` is the focusable part.
Button_With_Description :: struct {
	button:              ^Button,
	element:             ^dom.Element, // the wrapper; retained
	description_element: ^dom.Element,
}

// Free with button_with_description_destroy. Unlike upstream, that removes the wrapper as well.
button_with_description_create :: proc(container: ^dom.Element, options: Button_Options) -> ^Button_With_Description {
	b := w_new(Button_With_Description)
	b.element = dom.node_retain(append_emmet(container, "div.monaco-description-button"))
	b.button = button_create(b.element, options)
	b.description_element = append_emmet(b.element, "div.monaco-button-description")
	return b
}

button_with_description_destroy :: proc(b: ^Button_With_Description) {
	button_destroy(b.button)
	ui_release_node(&b.element)
	w_free_later(b)
}

button_with_description_set_description :: proc(b: ^Button_With_Description, value: string) {
	if b.button.options.support_icons {
		dom.clear_children(b.description_element)
		w_append_label_with_icons(b.description_element, value)
	} else do dom.set_text_utf8(b.description_element, value)
}

// ---------------------------------------------------------------------------------------------------------------------

// IButton: one of the buttons, for code that does not care which.
Any_Button :: union {
	^Button,
	^Button_With_Dropdown,
	^Button_With_Description,
}

// The part that is a plain button. Use it for the icon, title, aria label, checked state and focus.
any_button_primary :: proc(button: Any_Button) -> ^Button {
	switch b in button {
	case ^Button: return b
	case ^Button_With_Dropdown: return b.primary_button
	case ^Button_With_Description: return b.button
	}
	return nil
}

any_button_element :: proc(button: Any_Button) -> ^dom.Element {
	switch b in button {
	case ^Button: return b.element
	case ^Button_With_Dropdown: return b.element
	case ^Button_With_Description: return b.element
	}
	return nil
}

any_button_on_did_click :: proc(button: Any_Button) -> ^base.Emitter(^dom.Event) {
	if b, ok := button.(^Button_With_Dropdown); ok do return &b.on_did_click
	return &any_button_primary(button).on_did_click
}

any_button_set_label :: proc(button: Any_Button, value: string) {
	if b, ok := button.(^Button_With_Dropdown); ok do button_with_dropdown_set_label(b, value)
	else do button_set_label(any_button_primary(button), value)
}

any_button_set_enabled :: proc(button: Any_Button, enabled: bool) {
	if b, ok := button.(^Button_With_Dropdown); ok do button_with_dropdown_set_enabled(b, enabled)
	else do button_set_enabled(any_button_primary(button), enabled)
}

any_button_has_focus :: proc(button: Any_Button) -> bool {
	if b, ok := button.(^Button_With_Dropdown); ok do return button_with_dropdown_has_focus(b)
	return button_has_focus(any_button_primary(button))
}

any_button_focus :: proc(button: Any_Button) {button_focus(any_button_primary(button))}

any_button_destroy :: proc(button: Any_Button) {
	switch b in button {
	case ^Button: button_destroy(b)
	case ^Button_With_Dropdown: button_with_dropdown_destroy(b)
	case ^Button_With_Description: button_with_description_destroy(b)
	}
}

Button_Bar_Alignment :: enum u8 {
	Horizontal,
	Vertical,
}

// Buttons with arrow key navigation. It owns them.
Button_Bar :: struct {
	container: ^dom.Element,
	alignment: Button_Bar_Alignment,
	buttons:   [dynamic]Any_Button,
}

// Free with button_bar_destroy.
button_bar_create :: proc(container: ^dom.Element, alignment := Button_Bar_Alignment.Horizontal) -> ^Button_Bar {
	b := w_new(Button_Bar)
	b^ = {container = container, alignment = alignment, buttons = make([dynamic]Any_Button, ui_heap())}
	return b
}

button_bar_destroy :: proc(b: ^Button_Bar) {
	button_bar_clear(b)
	delete(b.buttons)
	b.buttons = nil
	w_free_later(b)
}

button_bar_clear :: proc(b: ^Button_Bar) {
	for button in b.buttons do any_button_destroy(button)
	clear(&b.buttons)
}

button_bar_add_button :: proc(b: ^Button_Bar, options: Button_Options) -> ^Button {
	button := button_create(b.container, options)
	push_button(b, button)
	return button
}

button_bar_add_button_with_description :: proc(b: ^Button_Bar, options: Button_Options) -> ^Button_With_Description {
	button := button_with_description_create(b.container, options)
	push_button(b, button)
	return button
}

button_bar_add_button_with_dropdown :: proc(b: ^Button_Bar, options: Button_With_Dropdown_Options) -> ^Button_With_Dropdown {
	button := button_with_dropdown_create(b.container, options)
	push_button(b, button)
	return button
}

@(private = "file")
push_button :: proc(b: ^Button_Bar, button: Any_Button) {
	append(&b.buttons, button)
	dom.add_listener(any_button_element(button), .Key_Down, b, proc(data: rawptr, e: ^dom.Event) {
		self := (^Button_Bar)(data)
		event := standard_keyboard_event(e)
		vertical := self.alignment == .Vertical
		index := -1
		for other, i in self.buttons do if any_button_element(other) == e.current_target do index = i
		if index < 0 do return
		n := len(self.buttons)
		if w_key(&event, .Up_Arrow if vertical else .Left_Arrow) do index = (index + n - 1) % n
		else if w_key(&event, .Down_Arrow if vertical else .Right_Arrow) do index = (index + 1) % n
		else do return
		any_button_focus(self.buttons[index])
		event_helper_stop(e, true)
	})
}

BUTTON_CSS :: `
.monaco-text-button {
	box-sizing: border-box;
	display: flex;
	width: 100%;
	padding: 4px 8px;
	border-radius: 4px;
	text-align: center;
	cursor: pointer;
	justify-content: center;
	align-items: center;
	border: 1px solid var(--vscode-button-border, transparent);
	line-height: 16px;
	font-size: 12px;
	overflow-wrap: normal;
}

.monaco-text-button.secondary {
	border-color: var(--vscode-button-secondaryBorder, var(--vscode-button-border, transparent));
}

.monaco-text-button.small {
	line-height: 14px;
	font-size: 11px;
	padding: 3px 6px;
}

.monaco-text-button:focus {
	outline-offset: 2px !important;
}

.monaco-text-button:hover {
	text-decoration: none !important;
}

.monaco-button.disabled:focus,
.monaco-button.disabled {
	opacity: 0.4 !important;
	cursor: default;
}

.monaco-text-button .codicon {
	margin: 0 0.2em;
	color: inherit !important;
}

.monaco-text-button.monaco-text-button-with-short-label {
	flex-direction: row;
	flex-wrap: wrap;
	padding: 0 4px;
	overflow: hidden;
	height: 28px;
}

.monaco-text-button.monaco-text-button-with-short-label > .monaco-button-label {
	flex-basis: 100%;
}

.monaco-text-button.monaco-text-button-with-short-label > .monaco-button-label-short {
	flex-grow: 1;
	width: 0;
	overflow: hidden;
}

.monaco-text-button.monaco-text-button-with-short-label > .monaco-button-label,
.monaco-text-button.monaco-text-button-with-short-label > .monaco-button-label-short {
	display: flex;
	justify-content: center;
	align-items: center;
	font-weight: normal;
	font-style: inherit;
	line-height: 18px;
	padding: 4px 0;
}

.monaco-button-dropdown {
	display: flex;
	cursor: pointer;
}

.monaco-button-dropdown.disabled {
	cursor: default;
}

.monaco-button-dropdown > .monaco-button:focus {
	outline-offset: -1px !important;
}

.monaco-button-dropdown.disabled > .monaco-button.disabled,
.monaco-button-dropdown.disabled > .monaco-button.disabled:focus,
.monaco-button-dropdown.disabled > .monaco-button-dropdown-separator {
	opacity: 0.4 !important;
}

.monaco-button-dropdown > .monaco-button.monaco-text-button {
	border-right-width: 0 !important;
}

.monaco-button-dropdown .monaco-button-dropdown-separator {
	padding: 4px 0;
	cursor: default;
}

.monaco-button-dropdown .monaco-button-dropdown-separator > div {
	height: 100%;
	width: 1px;
}

.monaco-button-dropdown > .monaco-button.monaco-dropdown-button {
	border: 1px solid var(--vscode-button-border, transparent);
	border-left-width: 0 !important;
	border-radius: 0 4px 4px 0;
	padding: 0 4px;
	display: flex;
	align-items: center;
}

.monaco-button-dropdown > .monaco-button.monaco-dropdown-button.secondary {
	border-color: var(--vscode-button-secondaryBorder, var(--vscode-button-border, transparent));
}

.monaco-button-dropdown > .monaco-button.monaco-text-button {
	border-radius: 4px 0 0 4px;
}

.monaco-description-button {
	display: flex;
	flex-direction: column;
	align-items: center;
	margin: 4px 5px;
}

.monaco-description-button .monaco-button-description {
	font-style: italic;
	font-size: 11px;
	padding: 4px 20px;
}

.monaco-description-button .monaco-button-label,
.monaco-description-button .monaco-button-description {
	display: flex;
	justify-content: center;
	align-items: center;
}

.monaco-description-button .monaco-button-label > .codicon,
.monaco-description-button .monaco-button-description > .codicon {
	margin: 0 0.2em;
	color: inherit !important;
}

.monaco-button.default-colors,
.monaco-button-dropdown.default-colors > .monaco-button{
	color: var(--vscode-button-foreground);
	background-color: var(--vscode-button-background);
}

.monaco-button.default-colors:hover,
.monaco-button-dropdown.default-colors > .monaco-button:hover {
	background-color: var(--vscode-button-hoverBackground);
}

.monaco-button.default-colors.secondary,
.monaco-button-dropdown.default-colors > .monaco-button.secondary {
	color: var(--vscode-button-secondaryForeground);
	background-color: var(--vscode-button-secondaryBackground);
}

.monaco-button.default-colors.secondary:hover,
.monaco-button-dropdown.default-colors > .monaco-button.secondary:hover {
	background-color: var(--vscode-button-secondaryHoverBackground);
}

.monaco-button-dropdown.default-colors .monaco-button-dropdown-separator {
	background-color: var(--vscode-button-background);
	border-top: 1px solid var(--vscode-button-border);
	border-bottom: 1px solid var(--vscode-button-border);
}

.monaco-button-dropdown.default-colors .monaco-button.secondary + .monaco-button-dropdown-separator {
	background-color: var(--vscode-button-secondaryBackground);
	border-top-color: var(--vscode-button-secondaryBorder, var(--vscode-button-border));
	border-bottom-color: var(--vscode-button-secondaryBorder, var(--vscode-button-border));
}

.monaco-button-dropdown.default-colors .monaco-button-dropdown-separator > div {
	background-color: var(--vscode-button-separator);
}
`
