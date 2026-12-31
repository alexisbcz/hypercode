// Ported from vscode/src/vs/base/browser/ui/radio/radio.ts (MIT)
package base_ui

import "core:fmt"
import "hc:base"
import "hc:dom"

@(init, private = "file")
register_radio_css :: proc "contextless" () {register_widget_css("radio", RADIO_CSS)}

// For themes that style the radio through CSS variables. "" = none.
Radio_Styles :: struct {
	active_foreground:         string,
	active_background:         string,
	active_border:             string,
	inactive_foreground:       string,
	inactive_background:       string,
	inactive_hover_background: string,
	inactive_border:           string,
}

Radio_Option_Item :: struct {
	text:       string,
	tooltip:    Maybe(string),
	aria_label: Maybe(string), // the accessible name, default: tooltip or text. Set it when `text` is only an icon.
	is_active:  bool,
	disabled:   bool,
	starts_row: bool, // starts a new row of a segmented radio, for items that don't fit beside the ones before them
}

Arrow_Key_Behavior :: enum u8 {
	Select, // arrow keys move focus and select, as in the ARIA radio group pattern
	// Arrow keys only move focus; Enter or Space selects. Use it when selecting has a side effect the user should be able to
	// travel past.
	Focus,
}

Radio_Options :: struct {
	items:              []Radio_Option_Item, // copied
	active_icon:        Maybe(base.Theme_Icon), // upstream declares this option but does not use it either
	hover_delegate:     ^Hover_Delegate, // default: an instant one
	aria_label:         string,
	// Extra classes of the root, for example "segmented" for rounded-rectangle segments. Add "multi-line" to a segmented radio's
	// root for options with an icon and a short description, shown as a filled track with a raised selection.
	class_name:         string,
	allow_no_selection: bool, // leaves every item unchecked when none is marked active, without removing the group from the tab order
	arrow_key_behavior: Arrow_Key_Behavior,
}

@(private = "file")
Radio_Button :: struct {
	radio:     ^Radio,
	index:     int,
	item:      Radio_Option_Item, // owned strings
	button:    ^Button,
	row_break: ^dom.Element,
}

@(private = "file")
Bounds :: struct {
	left, top, width, height: f64,
}

Radio :: struct {
	on_did_select:              base.Emitter(int),
	on_did_activate:            base.Emitter(int), // on click, Enter, or Space, even when the item is already selected
	dom_node:                   ^dom.Element, // retained; append it to a container
	hover_delegate:             ^Hover_Delegate,
	owns_hover_delegate:        bool,
	arrow_key_behavior:         Arrow_Key_Behavior,
	allow_no_selection:         bool,
	buttons:                    [dynamic]^Radio_Button,
	active_item:                int, // -1 = none
	selection_indicator:        ^dom.Element, // of a segmented radio
	resize_observer:            ^dom.Resize_Observer,
	selection_indicator_bounds: Maybe(Bounds),
	settle_waiters:             [dynamic]^base.Promise(struct{}),
	label_generation:           u64,
}

// Free with radio_destroy.
radio_create :: proc(doc: ^dom.Document, options: Radio_Options) -> ^Radio {
	context.allocator = ui_heap()
	r := w_new(Radio)
	r.buttons = make([dynamic]^Radio_Button)
	r.settle_waiters = make([dynamic]^base.Promise(struct{}))
	r.hover_delegate = options.hover_delegate
	if r.hover_delegate == nil {
		r.hover_delegate = create_instant_hover_delegate()
		r.owns_hover_delegate = true
	}
	r.arrow_key_behavior = options.arrow_key_behavior
	r.allow_no_selection = options.allow_no_selection

	r.dom_node = dom.node_retain(emmet(doc, ".monaco-custom-radio"))
	if options.class_name != "" do dom.add_class(r.dom_node, options.class_name)
	dom.set_attribute(r.dom_node, "role", "radiogroup")
	if options.aria_label != "" do dom.set_attribute(r.dom_node, "aria-label", options.aria_label)

	if dom.has_class(r.dom_node, "segmented") {
		r.selection_indicator = append_emmet(r.dom_node, ".monaco-radio-selection", {"aria-hidden", "true"})
		r.resize_observer = dom.resize_observer_create(doc, r, proc(data: rawptr, _: []dom.Resize_Entry) {layout_selection_indicator((^Radio)(data), false)})
		dom.resize_observe(r.resize_observer, r.dom_node)
		on_transition :: proc(data: rawptr, _: ^dom.Event) {settle_check((^Radio)(data))}
		dom.add_listener(r.selection_indicator, .Transition_End, r, on_transition)
		dom.add_listener(r.selection_indicator, .Transition_Cancel, r, on_transition)
	}
	radio_set_items(r, options.items)
	return r
}

radio_destroy :: proc(r: ^Radio) {
	context.allocator = ui_heap()
	clear_buttons(r)
	delete(r.buttons)
	r.buttons = nil
	if r.resize_observer != nil do dom.resize_observer_destroy(r.resize_observer)
	r.resize_observer = nil
	if r.selection_indicator != nil do for animation in dom.get_animations(r.selection_indicator) do dom.animation_cancel(animation)
	r.selection_indicator = nil
	settle_check(r)
	delete(r.settle_waiters)
	r.settle_waiters = nil
	base.emitter_destroy(&r.on_did_select)
	base.emitter_destroy(&r.on_did_activate)
	if r.owns_hover_delegate do scoped_hover_delegate_destroy(r.hover_delegate)
	r.hover_delegate = nil
	ui_release_node(&r.dom_node)
	w_free_later(r)
}

@(private = "file")
clear_buttons :: proc(r: ^Radio) {
	buttons := r.buttons
	r.buttons = make([dynamic]^Radio_Button, ui_heap())
	for b in buttons {
		if r.resize_observer != nil do dom.resize_unobserve(r.resize_observer, b.button.element)
		button_destroy(b.button)
		if b.row_break != nil do ui_release_node(&b.row_break)
		w_delete(b.item.text)
		if s, ok := b.item.tooltip.?; ok do w_delete(s)
		if s, ok := b.item.aria_label.?; ok do w_delete(s)
		w_free_later(b)
	}
	delete(buttons)
}

// The option buttons in item order, for callers that need to measure or decorate them.
radio_option_elements :: proc(r: ^Radio, allocator := context.allocator) -> []^dom.Element {
	out := make([]^dom.Element, len(r.buttons), allocator)
	for b, i in r.buttons do out[i] = b.button.element
	return out
}

@(private = "file")
Label_Override :: struct {
	radio:      ^Radio,
	button:     ^Radio_Button,
	generation: u64,
}

// Shows `text` on an option until the result is disposed, which puts the item's own label back. Dispose it before the radio is
// destroyed or not at all.
radio_override_option_label :: proc(r: ^Radio, index: int, text: string) -> base.Disposable {
	if index < 0 || index >= len(r.buttons) do return {}
	set_button_label(r, r.buttons[index].button, text)
	o := w_new(Label_Override)
	o^ = {r, r.buttons[index], r.label_generation}
	return base.to_disposable(o, proc(data: rawptr) {
		self := (^Label_Override)(data)
		if self.radio.label_generation == self.generation do set_button_label(self.radio, self.button.button, self.button.item.text)
		free(self, ui_heap())
	})
}

radio_set_items :: proc(r: ^Radio, items: []Radio_Option_Item) {
	context.allocator = ui_heap()
	clear_buttons(r)
	r.label_generation += 1
	r.selection_indicator_bounds = nil
	dom.remove_class(r.dom_node, "selection-indicator-ready animate-selection")
	r.active_item = -1 if r.allow_no_selection || len(items) == 0 else 0
	for item, i in items do if item.is_active {
		r.active_item = i
		break
	}
	segmented := dom.has_class(r.dom_node, "segmented")
	multi_row := false
	for item, i in items do multi_row ||= segmented && i > 0 && item.starts_row
	dom.toggle_class(r.dom_node, "multi-row", multi_row)

	for item, i in items {
		b := w_new(Radio_Button)
		b.radio, b.index, b.item = r, i, item
		b.item.text = w_clone(item.text)
		if s, ok := item.tooltip.?; ok do b.item.tooltip = w_clone(s)
		if s, ok := item.aria_label.?; ok do b.item.aria_label = w_clone(s)
		if segmented && i > 0 && item.starts_row {
			b.row_break = dom.node_retain(append_emmet(r.dom_node, ".monaco-radio-row-break", {"aria-hidden", "true"}))
		}
		b.button = button_create(r.dom_node, {
			hover_delegate = r.hover_delegate,
			title = b.item.tooltip,
			aria_label = b.item.aria_label,
			support_icons = true,
		})
		el := b.button.element
		dom.set_attribute(el, "role", "radio")
		button_set_enabled(b.button, !item.disabled)
		base.subscribe(&b.button.on_did_click, b, proc(data: rawptr, _: ^dom.Event) {
			self := (^Radio_Button)(data)
			radio, index := self.radio, self.index
			select_item(radio, index)
			base.fire(&radio.on_did_activate, index)
		})
		dom.add_listener(el, .Key_Down, b, proc(data: rawptr, e: ^dom.Event) {
			self := (^Radio_Button)(data)
			event := standard_keyboard_event(e)
			delta := 0
			if w_key(&event, .Right_Arrow) || w_key(&event, .Down_Arrow) do delta = 1
			else if w_key(&event, .Left_Arrow) || w_key(&event, .Up_Arrow) do delta = -1
			else do return
			event_helper_stop(e, true)
			navigate(self.radio, self.index, delta)
		})
		if r.resize_observer != nil do dom.resize_observe(r.resize_observer, el)
		append(&r.buttons, b)
	}
	update_buttons(r, false)
}

radio_set_active_item :: proc(r: ^Radio, index: int) {
	assert(index >= 0 && index < len(r.buttons), "invalid index")
	if r.selection_indicator_bounds == nil do layout_selection_indicator(r, false)
	changed := r.active_item != index
	r.active_item = index
	update_buttons(r, changed)
}

// Settles after the selection motion, including a newer selection that interrupts it, and when the radio is destroyed. The
// caller releases the promise.
radio_when_selection_animation_settles :: proc(r: ^Radio) -> ^base.Promise(struct{}) {
	context.allocator = ui_heap()
	if r.selection_indicator == nil do return base.promise_resolved(struct{}{})
	p := base.promise_create(struct{})
	append(&r.settle_waiters, base.promise_retain(p))
	settle_check(r)
	return p
}

@(private = "file")
settle_check :: proc(r: ^Radio) {
	if r.selection_indicator != nil {
		for animation in dom.get_animations(r.selection_indicator) do if dom.animation_is_running(animation) do return
	}
	waiters := r.settle_waiters
	r.settle_waiters = make([dynamic]^base.Promise(struct{}), ui_heap())
	for p in waiters {
		base.promise_resolve(p, struct{}{})
		base.promise_release(p)
	}
	delete(waiters)
}

radio_set_enabled :: proc(r: ^Radio, enabled: bool) {
	for b in r.buttons do button_set_enabled(b.button, enabled)
	update_buttons(r, false)
}

// Moves focus to the active item, for callers that rebuild the row after a selection.
radio_focus_active_item :: proc(r: ^Radio) {
	index := r.active_item
	if index < 0 do for b, i in r.buttons do if button_is_enabled(b.button) {
		index = i
		break
	}
	if index >= 0 do radio_focus_item(r, index)
}

// Moves focus to an item without selecting it.
radio_focus_item :: proc(r: ^Radio, index: int) {
	assert(index >= 0 && index < len(r.buttons), "invalid index")
	for b, i in r.buttons do w_set_tab_index(b.button.element, 0 if i == index else -1)
	button_focus(r.buttons[index].button)
}

@(private = "file")
select_item :: proc(r: ^Radio, index: int) {
	if index >= len(r.buttons) || r.active_item == index do return
	radio_set_active_item(r, index)
	base.fire(&r.on_did_select, index)
}

// Moves to the next enabled item in `delta` direction, wrapping around the ends.
@(private = "file")
navigate :: proc(r: ^Radio, from, delta: int) {
	count := len(r.buttons)
	for offset in 1 ..= count {
		index := (((from + delta * offset) % count) + count) % count
		if r.buttons[index].item.disabled do continue
		if r.arrow_key_behavior == .Select do select_item(r, index)
		if index < len(r.buttons) do radio_focus_item(r, index)
		return
	}
}

@(private = "file")
set_button_label :: proc(r: ^Radio, button: ^Button, text: string) {
	button_set_label(button, text)
	if !dom.has_class(r.dom_node, "segmented") do return
	for element := dom.first_element(button.element); element != nil; element = dom.next_element(element) {
		if !dom.has_class(element, "codicon") do dom.set_attribute(element, "data-label", w_utf8(dom.text_content(element, context.temp_allocator)))
	}
}

@(private = "file")
update_buttons :: proc(r: ^Radio, animate: bool) {
	tab_stop := r.active_item
	if tab_stop < 0 do for b, i in r.buttons do if !b.item.disabled {
		tab_stop = i
		break
	}
	for b, i in r.buttons {
		el := b.button.element
		is_active := i == r.active_item
		dom.toggle_class(el, "active", is_active)
		dom.toggle_class(el, "previous-active", r.active_item >= 0 && i == r.active_item + 1)
		dom.set_attribute(el, "aria-checked", "true" if is_active else "false")
		w_set_tab_index(el, 0 if i == tab_stop else -1)
		set_button_label(r, b.button, b.item.text)
	}
	layout_selection_indicator(r, animate)
}

@(private = "file")
layout_selection_indicator :: proc(r: ^Radio, animate: bool) {
	indicator := r.selection_indicator
	if indicator == nil || r.active_item < 0 || r.active_item >= len(r.buttons) do return
	button := r.buttons[r.active_item].button.element
	bounds := Bounds{dom.offset_left(button), dom.offset_top(button), dom.offset_width(button), dom.offset_height(button)}
	if bounds.width == 0 || bounds.height == 0 do return
	previous, has_previous := r.selection_indicator_bounds.?
	if has_previous && previous == bounds do return
	// Sliding diagonally between rows reads poorly, so a move to another row jumps.
	dom.toggle_class(r.dom_node, "animate-selection", animate && has_previous && previous.top == bounds.top)
	dom.add_class(r.dom_node, "selection-indicator-ready")
	dom.style_set_px(indicator, .Width, bounds.width)
	dom.style_set_px(indicator, .Height, bounds.height)
	// The `translate` property, unlike a `transform`, is applied outside `scale`, so the press feedback shrinks the indicator in
	// place.
	dom.style_set(indicator, .Translate, fmt.tprintf("%vpx %vpx", bounds.left, bounds.top))
	r.selection_indicator_bounds = bounds
}

RADIO_CSS :: `
.monaco-custom-radio {
	display: flex;
}

.monaco-custom-radio > .monaco-button {
	border-radius: 0;
	font-size: 0.9em;
	line-height: 1em;
	padding-left: 0.5em;
	padding-right: 0.5em;
}

.monaco-custom-radio > .monaco-button:first-child {
	border-top-left-radius: 3px;
	border-bottom-left-radius: 3px;
}

.monaco-custom-radio > .monaco-button:last-child {
	border-top-right-radius: 3px;
	border-bottom-right-radius: 3px;
}

.monaco-custom-radio:not(.segmented) > .monaco-button:not(.active):not(:last-child) {
	border-right: none;
}

.monaco-custom-radio:not(.segmented) > .monaco-button.previous-active {
	border-left: none;
}

.monaco-custom-radio > .monaco-button {
	color: var(--vscode-radio-inactiveForeground);
	background-color: var(--vscode-radio-inactiveBackground);
	border-color: var(--vscode-radio-inactiveBorder, transparent);
}

.monaco-custom-radio > .monaco-button.active:hover,
.monaco-custom-radio > .monaco-button.active {
	color: var(--vscode-radio-activeForeground);
	background-color: var(--vscode-radio-activeBackground);
	border-color: var(--vscode-radio-activeBorder, transparent);
}

.hc-black .monaco-custom-radio:not(.segmented) > .monaco-button.active,
.hc-light .monaco-custom-radio:not(.segmented) > .monaco-button.active {
	border-color: var(--vscode-radio-activeBorder, transparent);
}

.hc-black .monaco-custom-radio:not(.segmented) > .monaco-button:not(.active),
.hc-light .monaco-custom-radio:not(.segmented) > .monaco-button:not(.active) {
	border-color: var(--vscode-radio-inactiveBorder, transparent);
}

.hc-black .monaco-custom-radio:not(.segmented) > .monaco-button:not(.active):hover,
.hc-light .monaco-custom-radio:not(.segmented) > .monaco-button:not(.active):hover {
	outline: 1px dashed var(--vscode-toolbar-hoverOutline);
	outline-offset: -1px
}

.monaco-custom-radio > .monaco-button:hover:not(.active) {
	background-color: var(--vscode-radio-inactiveHoverBackground);
}

.monaco-custom-radio.segmented {
	position: relative;
	align-items: center;
	gap: var(--vscode-spacing-size20);
	padding: var(--vscode-spacing-size20);
	border: var(--vscode-strokeThickness) solid var(--vscode-contrastBorder, var(--vscode-radio-inactiveBorder, transparent));
	border-radius: var(--vscode-cornerRadius-medium);
	background: transparent;
}

.monaco-custom-radio.segmented > .monaco-button {
	position: relative;
	z-index: 1;
	flex: 1 1 0;
	justify-content: center;
	height: var(--vscode-spacing-size240);
	padding: var(--vscode-spacing-sizeNone) var(--vscode-spacing-size60);
	border: var(--vscode-strokeThickness) solid transparent;
	border-radius: var(--vscode-cornerRadius-small);
	color: var(--vscode-foreground);
	background: transparent;
	font-size: var(--vscode-fontSize-label2);
	font-weight: var(--vscode-fontWeight-regular);
	white-space: nowrap;
}

.monaco-custom-radio.segmented > .monaco-button > [data-label] {
	display: inline-grid;
	justify-items: center;
}

.monaco-custom-radio.segmented > .monaco-button > [data-label]::after {
	content: attr(data-label);
	height: 0;
	font-weight: var(--vscode-fontWeight-semiBold);
	visibility: hidden;
	pointer-events: none;
}

.monaco-custom-radio.segmented > .monaco-button:hover:not(.active) {
	color: var(--vscode-foreground);
	background: var(--vscode-toolbar-hoverBackground);
}

.monaco-custom-radio.segmented > .monaco-button.active,
.monaco-custom-radio.segmented > .monaco-button.active:hover,
.monaco-custom-radio.segmented > .monaco-radio-selection {
	color: var(--vscode-foreground);
	background: color-mix(in srgb, var(--vscode-foreground) 10%, transparent);
	border-color: var(--vscode-contrastActiveBorder, transparent);
	box-shadow: none;
	font-weight: var(--vscode-fontWeight-semiBold);
}

.monaco-custom-radio.segmented > .monaco-radio-selection {
	display: none;
	position: absolute;
	top: 0;
	left: 0;
	box-sizing: border-box;
	border: var(--vscode-strokeThickness) solid var(--vscode-contrastActiveBorder, transparent);
	border-radius: var(--vscode-cornerRadius-small);
	pointer-events: none;
	transition: none;
}

.monaco-custom-radio.segmented.selection-indicator-ready > .monaco-radio-selection {
	display: block;
}

.monaco-custom-radio.segmented.selection-indicator-ready > .monaco-button.active,
.monaco-custom-radio.segmented.selection-indicator-ready > .monaco-button.active:hover {
	background: transparent;
	border-color: transparent;
	box-shadow: none;
}

@media (prefers-reduced-motion: no-preference) {
	.monaco-custom-radio.segmented > .monaco-radio-selection {
		transition: scale 100ms ease-out;
	}

	.monaco-custom-radio.segmented.animate-selection > .monaco-radio-selection {
		transition: translate 160ms cubic-bezier(0.2, 0.8, 0.2, 1), width 160ms cubic-bezier(0.2, 0.8, 0.2, 1), scale 100ms ease-out;
	}

	.monaco-custom-radio.segmented:active > .monaco-radio-selection {
		scale: 0.96;
	}
}

.monaco-reduce-motion .monaco-custom-radio.segmented > .monaco-radio-selection {
	transition: none;
	scale: 1;
}

.monaco-custom-radio.segmented.multi-row {
	flex-wrap: wrap;
	row-gap: 0;
}

.monaco-custom-radio.segmented > .monaco-radio-row-break {
	flex-basis: 100%;
	height: var(--vscode-spacing-size20);
}

.monaco-custom-radio.segmented > .monaco-button:focus-visible {
	outline: var(--vscode-strokeThickness) solid var(--vscode-focusBorder);
	outline-offset: calc(-1 * var(--vscode-strokeThickness));
}

.monaco-custom-radio.segmented > .monaco-button:focus:not(:focus-visible) {
	outline: none;
}

.monaco-custom-radio.segmented.multi-line {
	align-items: stretch;
	border-color: var(--vscode-contrastBorder, transparent);
	background: color-mix(in srgb, var(--vscode-foreground) 6%, transparent);
}

.monaco-custom-radio.segmented.multi-line > .monaco-button {
	flex-wrap: wrap;
	align-items: center;
	align-content: flex-start;
	justify-content: flex-start;
	gap: var(--vscode-spacing-size20) var(--vscode-spacing-size60);
	min-width: 0;
	height: auto;
	padding: var(--vscode-spacing-size60) var(--vscode-spacing-size100);
	font-size: var(--vscode-fontSize-body1);
	line-height: 18px;
	text-align: start;
	white-space: normal;
}

.monaco-custom-radio.segmented.multi-line > .monaco-button > [data-label] {
	justify-items: start;
}

.monaco-custom-radio.segmented.multi-line > .monaco-button > .codicon {
	margin: 0;
}

.monaco-custom-radio.segmented.multi-line > .monaco-button + .monaco-button::before {
	content: '';
	position: absolute;
	top: var(--vscode-spacing-size80);
	bottom: var(--vscode-spacing-size80);
	left: calc(-1 * (var(--vscode-strokeThickness) + (var(--vscode-spacing-size20) + var(--vscode-strokeThickness)) / 2));
	width: var(--vscode-strokeThickness);
	background: var(--vscode-contrastBorder, color-mix(in srgb, var(--vscode-foreground) 15%, transparent));
	pointer-events: none;
}

.monaco-custom-radio.segmented.multi-line > .monaco-button.active::before,
.monaco-custom-radio.segmented.multi-line > .monaco-button.active + .monaco-button::before,
.monaco-custom-radio.segmented.multi-line > .monaco-button:hover::before,
.monaco-custom-radio.segmented.multi-line > .monaco-button:hover + .monaco-button::before {
	visibility: hidden;
}

.monaco-custom-radio.segmented.multi-line > .monaco-radio-selection,
.monaco-custom-radio.segmented.multi-line:not(.selection-indicator-ready) > .monaco-button.active,
.monaco-custom-radio.segmented.multi-line:not(.selection-indicator-ready) > .monaco-button.active:hover {
	background: var(--vscode-editor-background);
	border-color: var(--vscode-contrastActiveBorder, color-mix(in srgb, var(--vscode-foreground) 30%, transparent));
}

.monaco-custom-radio.segmented.multi-line > .monaco-button:focus-visible {
	z-index: 2;
	outline: var(--vscode-strokeThickness) solid var(--vscode-focusBorder);
}

.monaco-custom-radio.segmented.multi-line > .monaco-button:focus {
	outline-offset: var(--vscode-strokeThickness) !important;
}
`
