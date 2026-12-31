// Ported from vscode/src/vs/base/browser/ui/toggle/toggle.ts (MIT)
package base_ui

import "core:fmt"
import "hc:base"
import "hc:dom"

@(init, private = "file")
register_toggle_css :: proc "contextless" () {register_widget_css("toggle", TOGGLE_CSS)}

// Colors are CSS values, usually constants like "var(--vscode-inputOption-activeBorder)". They are borrowed and must outlive
// the widget, as in all style structs of this package. "" = none.
Toggle_Styles :: struct {
	input_active_option_border:     string,
	input_active_option_foreground: string,
	input_active_option_background: string,
}

UNTHEMED_TOGGLE_STYLES :: Toggle_Styles{"#007ACC00", "#FFFFFF", "#0E639C50"}

Toggle_Options :: struct {
	using styles:            Toggle_Styles,
	action_class_name:       string,
	icon:                    Maybe(base.Theme_Icon),
	title:                   Hover_Content,
	is_checked:              bool,
	not_focusable:           bool,
	hover_lifecycle_options: Hover_Lifecycle_Options,
}

// A button that stays pressed.
Toggle :: struct {
	using widget:  Widget,
	styles:        Toggle_Styles,
	not_focusable: bool,
	title:         Hover_Content, // owned
	icon:          Maybe(base.Theme_Icon), // the id is borrowed
	checked:       bool, // read only, see toggle_set_checked
	dom_node:      ^dom.Element, // retained; append it to a container
	on_change:     base.Emitter(bool), // by the user; true = with the keyboard
	on_key_down:   base.Emitter(^Standard_Keyboard_Event),
}

// Free with toggle_destroy.
toggle_create :: proc(doc: ^dom.Document, opts: Toggle_Options) -> ^Toggle {
	context.allocator = ui_heap()
	t := w_new(Toggle)
	t.styles = opts.styles
	t.not_focusable = opts.not_focusable
	t.icon = opts.icon
	t.checked = opts.is_checked

	t.dom_node = dom.node_retain(emmet(doc, ".monaco-custom-toggle"))
	if icon, ok := t.icon.?; ok do dom.add_class(t.dom_node, base.theme_icon_as_class_name(icon, context.temp_allocator))
	if opts.action_class_name != "" do dom.add_class(t.dom_node, opts.action_class_name)
	if t.checked do dom.add_class(t.dom_node, "checked")

	if hover := get_base_layer_hover_delegate(); hover.setup_delayed_hover != nil {
		widget_register(t, hover.setup_delayed_hover(hover.data, t.dom_node, {
			data = t,
			create = proc(data: rawptr) -> Hover_Options {
				self := (^Toggle)(data)
				content := self.title
				if text, is_text := content.(string); is_text do content = base.strip_icons(text, context.temp_allocator)
				return {content = content, style = .Pointer}
			},
		}, opts.hover_lifecycle_options))
	}
	if !t.not_focusable do w_set_tab_index(t.dom_node, 0)
	dom.set_attribute(t.dom_node, "role", "checkbox")
	dom.set_attribute(t.dom_node, "aria-checked", "true" if t.checked else "false")

	toggle_set_title(t, opts.title)
	apply_toggle_styles(t)

	widget_onclick(t, t.dom_node, t, proc(data: rawptr, e: ^Standard_Mouse_Event) {
		self := (^Toggle)(data)
		if !toggle_is_enabled(self) do return
		event_helper_stop(e.browser_event, true)
		toggle_set_checked(self, !self.checked)
		base.fire(&self.on_change, false)
	})
	widget_register(t, gesture_ignore_target(t.dom_node))
	widget_onkeydown(t, t.dom_node, t, proc(data: rawptr, e: ^Standard_Keyboard_Event) {
		self := (^Toggle)(data)
		if !toggle_is_enabled(self) do return
		if e.key_code == .Space || e.key_code == .Enter {
			event_helper_stop(e.browser_event, true)
			toggle_set_checked(self, !self.checked)
			base.fire(&self.on_change, true)
			return
		}
		base.fire(&self.on_key_down, e)
	})
	return t
}

toggle_destroy :: proc(t: ^Toggle) {
	widget_destroy(t)
	base.emitter_destroy(&t.on_change)
	base.emitter_destroy(&t.on_key_down)
	w_content_destroy(&t.title)
	ui_release_node(&t.dom_node)
	w_free_later(t)
}

toggle_is_enabled :: proc(t: ^Toggle) -> bool {
	value, _ := dom.get_attribute(t.dom_node, "aria-disabled")
	return value != "true"
}

toggle_focus :: proc(t: ^Toggle) {dom.focus(t.dom_node)}

// Does not fire on_change.
toggle_set_checked :: proc(t: ^Toggle, checked: bool) {
	t.checked = checked
	dom.set_attribute(t.dom_node, "aria-checked", "true" if checked else "false")
	dom.toggle_class(t.dom_node, "checked", checked)
	apply_toggle_styles(t)
}

toggle_set_icon :: proc(t: ^Toggle, icon: Maybe(base.Theme_Icon)) {
	if old, ok := t.icon.?; ok do dom.remove_class(t.dom_node, base.theme_icon_as_class_name(old, context.temp_allocator))
	t.icon = icon
	if new_icon, ok := icon.?; ok do dom.add_class(t.dom_node, base.theme_icon_as_class_name(new_icon, context.temp_allocator))
}

toggle_width :: proc(t: ^Toggle) -> f64 {
	return 2 /*margin left*/ + 2 /*border*/ + 2 /*padding*/ + 16 /*icon width*/
}

@(private = "file")
apply_toggle_styles :: proc(t: ^Toggle) {
	if t.checked && t.styles.input_active_option_border != "" {
		dom.style_set_property(t.dom_node, "--monaco-custom-toggle-border-color", t.styles.input_active_option_border)
	} else {
		dom.style_remove_property(t.dom_node, "--monaco-custom-toggle-border-color")
	}
	foreground := t.styles.input_active_option_foreground if t.checked else ""
	dom.style_set(t.dom_node, .Color, foreground if foreground != "" else "inherit")
	w_style(t.dom_node, .Background_Color, t.styles.input_active_option_background if t.checked else "")
}

toggle_enable :: proc(t: ^Toggle) {
	dom.set_attribute(t.dom_node, "aria-disabled", "false")
	dom.remove_class(t.dom_node, "disabled")
	if !t.not_focusable do w_set_tab_index(t.dom_node, 0)
}

toggle_disable :: proc(t: ^Toggle) {
	dom.set_attribute(t.dom_node, "aria-disabled", "true")
	dom.add_class(t.dom_node, "disabled")
	if !t.not_focusable do w_set_tab_index(t.dom_node, -1)
}

toggle_set_title :: proc(t: ^Toggle, title: Hover_Content) {
	next := w_content_clone(title)
	w_content_destroy(&t.title)
	t.title = next
	label: string
	switch v in next {
	case string: label = v
	case base.Markdown_String: label = v.value
	case ^dom.Element: label = w_utf8(dom.text_content(v, context.temp_allocator))
	}
	dom.set_attribute(t.dom_node, "aria-label", base.get_codicon_aria_label(label, context.temp_allocator))
}

toggle_set_visible :: proc(t: ^Toggle, visible: bool) {w_style(t.dom_node, .Display, "" if visible else "none")}
toggle_is_visible :: proc(t: ^Toggle) -> bool {return dom.style_get(t.dom_node, .Display) != "none"}

// ---------------------------------------------------------------------------------------------------------------------

// Shows an action with a checked state as a toggle.
Toggle_Action_View_Item :: struct {
	using base_item: Base_Action_View_Item,
	toggle:          ^Toggle,
	keybinding:      string, // owned
}

// Free with item->destroy().
toggle_action_view_item_create :: proc(doc: ^dom.Document, ctx: rawptr, action: ^base.Action, options: Action_View_Item_Options) -> ^Toggle_Action_View_Item {
	context.allocator = ui_heap()
	item := w_new(Toggle_Action_View_Item)
	base_action_view_item_init(item, ctx, action, options)
	item.keybinding = w_clone(options.keybinding)
	item.options.keybinding = item.keybinding
	item.toggle = toggle_create(doc, {
		styles = options.toggle_styles.? or_else {},
		action_class_name = action.class,
		is_checked = action.checked.? or_else false,
		title = toggle_item_title(item),
		not_focusable = true,
	})
	base.store_add(&item.store, base.subscribe(&item.toggle.on_change, item, proc(data: rawptr, _: bool) {
		self := (^Toggle_Action_View_Item)(data)
		base.action_set_checked(self.action, self.toggle.checked)
	}))
	dom.add_listener(item.toggle.dom_node, .Dblclick, nil, proc(_: rawptr, e: ^dom.Event) {event_helper_stop(e, true)})

	item.class.render = proc(base_item: ^Base_Action_View_Item, container: ^dom.Element) {
		self := (^Toggle_Action_View_Item)(base_item)
		self.element = dom.node_retain(container)
		dom.append_child(container, self.toggle.dom_node)
		self->update_checked()
		self->update_enabled()
	}
	item.class.update_enabled = proc(base_item: ^Base_Action_View_Item) {
		self := (^Toggle_Action_View_Item)(base_item)
		enabled := self->is_enabled()
		if enabled do toggle_enable(self.toggle)
		else do toggle_disable(self.toggle)
		if self.element != nil do dom.toggle_class(self.element, "disabled", !enabled)
	}
	item.class.update_checked = proc(base_item: ^Base_Action_View_Item) {
		self := (^Toggle_Action_View_Item)(base_item)
		toggle_set_checked(self.toggle, self.action.checked.? or_else false)
	}
	item.class.update_label = proc(base_item: ^Base_Action_View_Item) {
		self := (^Toggle_Action_View_Item)(base_item)
		toggle_set_title(self.toggle, toggle_item_title(self))
	}
	item.class.focus = proc(base_item: ^Base_Action_View_Item, from_right: bool) {
		node := (^Toggle_Action_View_Item)(base_item).toggle.dom_node
		w_set_tab_index(node, 0)
		dom.focus(node)
	}
	item.class.blur = proc(base_item: ^Base_Action_View_Item) {
		node := (^Toggle_Action_View_Item)(base_item).toggle.dom_node
		w_set_tab_index(node, -1)
		dom.blur(node)
	}
	item.class.set_focusable = proc(base_item: ^Base_Action_View_Item, focusable: bool) {
		w_set_tab_index((^Toggle_Action_View_Item)(base_item).toggle.dom_node, 0 if focusable else -1)
	}
	item.class.destroy = proc(base_item: ^Base_Action_View_Item) {
		self := (^Toggle_Action_View_Item)(base_item)
		base_action_view_item_deinit(self)
		toggle_destroy(self.toggle)
		w_delete(self.keybinding)
		w_free_later(self)
	}
	return item
}

@(private = "file")
toggle_item_title :: proc(item: ^Toggle_Action_View_Item) -> string {
	if item.keybinding == "" do return item.action.label
	return fmt.tprintf("%s (%s)", item.action.label, item.keybinding)
}

// ---------------------------------------------------------------------------------------------------------------------

Checkbox_Styles :: struct {
	checkbox_background:          string,
	checkbox_border:              string,
	checkbox_foreground:          string,
	checkbox_disabled_background: string,
	checkbox_disabled_foreground: string,
	size:                         f64, // 0 = 18
	hover_lifecycle_options:      Hover_Lifecycle_Options,
}

CHECKBOX_CLASS_NAME :: "monaco-checkbox"

// The common part of Checkbox and Tri_State_Checkbox: a toggle drawn as a box.
Base_Checkbox :: struct {
	checkbox:    ^Toggle,
	dom_node:    ^dom.Element, // of the toggle
	styles:      Checkbox_Styles,
	on_change:   base.Emitter(bool), // by the user; true = with the keyboard
	update_icon: proc(c: ^Base_Checkbox),
	changed:     proc(c: ^Base_Checkbox), // takes over the state of the toggle; optional
}

@(private = "file")
base_checkbox_init :: proc(c: ^Base_Checkbox, doc: ^dom.Document, title: string, is_checked: bool, icon: Maybe(base.Theme_Icon), styles: Checkbox_Styles) {
	context.allocator = ui_heap()
	c.styles = styles
	c.checkbox = toggle_create(doc, {
		styles = UNTHEMED_TOGGLE_STYLES,
		title = title,
		is_checked = is_checked,
		icon = icon,
		action_class_name = CHECKBOX_CLASS_NAME,
		hover_lifecycle_options = styles.hover_lifecycle_options,
	})
	c.dom_node = c.checkbox.dom_node
	base.subscribe(&c.checkbox.on_change, c, proc(data: rawptr, keyboard: bool) {
		self := (^Base_Checkbox)(data)
		if self.changed != nil do self.changed(self)
		apply_checkbox_styles(self, base_checkbox_is_enabled(self))
		base.fire(&self.on_change, keyboard)
	})
	apply_checkbox_styles(c, base_checkbox_is_enabled(c))
}

@(private = "file")
base_checkbox_deinit :: proc(c: ^Base_Checkbox) {
	c.dom_node = nil
	toggle_destroy(c.checkbox)
	base.emitter_destroy(&c.on_change)
	w_free_later(c)
}

base_checkbox_is_enabled :: proc(c: ^Base_Checkbox) -> bool {return toggle_is_enabled(c.checkbox)}
base_checkbox_focus :: proc(c: ^Base_Checkbox) {dom.focus(c.dom_node)}
base_checkbox_has_focus :: proc(c: ^Base_Checkbox) -> bool {return dom.active_element(c.dom_node.doc) == c.dom_node}
base_checkbox_enable :: proc(c: ^Base_Checkbox) {
	toggle_enable(c.checkbox)
	apply_checkbox_styles(c, true)
}
base_checkbox_disable :: proc(c: ^Base_Checkbox) {
	toggle_disable(c.checkbox)
	apply_checkbox_styles(c, false)
}
base_checkbox_set_title :: proc(c: ^Base_Checkbox, title: string) {toggle_set_title(c.checkbox, title)}

@(private = "file")
apply_checkbox_styles :: proc(c: ^Base_Checkbox, enabled: bool) {
	c.update_icon(c)
	s := &c.styles
	w_style(c.dom_node, .Color, s.checkbox_foreground if enabled else s.checkbox_disabled_foreground)
	w_style(c.dom_node, .Background_Color, s.checkbox_background if enabled else s.checkbox_disabled_background)
	w_style(c.dom_node, .Border_Color, s.checkbox_border if enabled else s.checkbox_disabled_background)
	size := s.size if s.size != 0 else 18
	dom.style_set_px(c.dom_node, .Width, size)
	dom.style_set_px(c.dom_node, .Height, size)
	dom.style_set_px(c.dom_node, .Font_Size, size - 2)
}

// Use the base_checkbox_* procedures for the rest.
Checkbox :: struct {
	using base_checkbox: Base_Checkbox,
}

// Free with checkbox_destroy.
checkbox_create :: proc(doc: ^dom.Document, title: string, is_checked: bool, styles: Checkbox_Styles) -> ^Checkbox {
	c := w_new(Checkbox)
	c.update_icon = proc(c: ^Base_Checkbox) {
		if c.checkbox.checked do toggle_set_icon(c.checkbox, base.CODICON_CHECK)
		else do toggle_set_icon(c.checkbox, nil)
	}
	base_checkbox_init(c, doc, title, is_checked, base.CODICON_CHECK, styles)
	return c
}

checkbox_destroy :: proc(c: ^Checkbox) {base_checkbox_deinit(c)}
checkbox_is_checked :: proc(c: ^Checkbox) -> bool {return c.checkbox.checked}
checkbox_set_checked :: proc(c: ^Checkbox, checked: bool) {
	toggle_set_checked(c.checkbox, checked)
	apply_checkbox_styles(c, base_checkbox_is_enabled(c))
}

Tri_State :: enum u8 {
	Unchecked,
	Checked,
	Mixed,
}

Tri_State_Checkbox :: struct {
	using base_checkbox: Base_Checkbox,
	state:               Tri_State,
}

// Free with tri_state_checkbox_destroy.
tri_state_checkbox_create :: proc(doc: ^dom.Document, title: string, state: Tri_State, styles: Checkbox_Styles) -> ^Tri_State_Checkbox {
	c := w_new(Tri_State_Checkbox)
	c.state = state
	icon_of :: proc(s: Tri_State) -> Maybe(base.Theme_Icon) {
		switch s {
		case .Checked: return base.CODICON_CHECK
		case .Mixed: return base.CODICON_DASH
		case .Unchecked:
		}
		return nil
	}
	c.update_icon = proc(c: ^Base_Checkbox) {toggle_set_icon(c.checkbox, icon_of((^Tri_State_Checkbox)(c).state))}
	c.changed = proc(c: ^Base_Checkbox) {(^Tri_State_Checkbox)(c).state = .Checked if c.checkbox.checked else .Unchecked}
	base_checkbox_init(c, doc, title, state == .Checked, icon_of(state), styles)
	return c
}

tri_state_checkbox_destroy :: proc(c: ^Tri_State_Checkbox) {base_checkbox_deinit(c)}
tri_state_checkbox_set_checked :: proc(c: ^Tri_State_Checkbox, state: Tri_State) {
	if c.state == state do return
	c.state = state
	toggle_set_checked(c.checkbox, state == .Checked)
	apply_checkbox_styles(c, base_checkbox_is_enabled(c))
}

// ---------------------------------------------------------------------------------------------------------------------

// A checkbox in an action bar, with the label of the action behind it when options.label is true.
Checkbox_Action_View_Item :: struct {
	using base_item: Base_Action_View_Item,
	toggle:          ^Checkbox,
	css_class:       string, // owned
}

// Free with item->destroy().
checkbox_action_view_item_create :: proc(
	doc: ^dom.Document,
	ctx: rawptr,
	action: ^base.Action,
	options: Action_View_Item_Options,
	checkbox_styles: Checkbox_Styles,
) -> ^Checkbox_Action_View_Item {
	context.allocator = ui_heap()
	item := w_new(Checkbox_Action_View_Item)
	base_action_view_item_init(item, ctx, action, options)
	item.options.keybinding = "" // not used by this item
	item.toggle = checkbox_create(doc, action.label, action.checked.? or_else false, checkbox_styles)
	base.store_add(&item.store, base.subscribe(&item.toggle.on_change, item, proc(data: rawptr, _: bool) {
		checkbox_item_on_change((^Checkbox_Action_View_Item)(data))
	}))

	item.class.render = checkbox_item_render
	item.class.update_enabled = proc(base_item: ^Base_Action_View_Item) {
		self := (^Checkbox_Action_View_Item)(base_item)
		if self->is_enabled() do base_checkbox_enable(self.toggle)
		else do base_checkbox_disable(self.toggle)
		if self.element != nil do dom.toggle_class(self.element, "disabled", !self.action.enabled)
	}
	item.class.update_checked = proc(base_item: ^Base_Action_View_Item) {
		self := (^Checkbox_Action_View_Item)(base_item)
		checkbox_set_checked(self.toggle, self.action.checked.? or_else false)
	}
	item.class.update_class = proc(base_item: ^Base_Action_View_Item) {
		self := (^Checkbox_Action_View_Item)(base_item)
		if self.css_class != "" do dom.remove_class(self.toggle.dom_node, self.css_class)
		w_assign(&self.css_class, self->get_class())
		if self.css_class != "" do dom.add_class(self.toggle.dom_node, self.css_class)
	}
	item.class.focus = proc(base_item: ^Base_Action_View_Item, from_right: bool) {
		self := (^Checkbox_Action_View_Item)(base_item)
		w_set_tab_index(self.toggle.dom_node, 0)
		base_checkbox_focus(self.toggle)
	}
	item.class.blur = proc(base_item: ^Base_Action_View_Item) {
		node := (^Checkbox_Action_View_Item)(base_item).toggle.dom_node
		w_set_tab_index(node, -1)
		dom.blur(node)
	}
	item.class.set_focusable = proc(base_item: ^Base_Action_View_Item, focusable: bool) {
		w_set_tab_index((^Checkbox_Action_View_Item)(base_item).toggle.dom_node, 0 if focusable else -1)
	}
	item.class.destroy = proc(base_item: ^Base_Action_View_Item) {
		self := (^Checkbox_Action_View_Item)(base_item)
		base_action_view_item_deinit(self)
		checkbox_destroy(self.toggle)
		w_delete(self.css_class)
		w_free_later(self)
	}
	return item
}

@(private = "file")
checkbox_item_render :: proc(base_item: ^Base_Action_View_Item, container: ^dom.Element) {
	item := (^Checkbox_Action_View_Item)(base_item)
	item.element = dom.node_retain(container)
	dom.add_class(container, "checkbox-action-item")
	dom.append_child(container, item.toggle.dom_node)
	if (item.options.label.? or_else false) && item.action.label != "" {
		label := append_emmet(container, "span.checkbox-label")
		dom.set_text_utf8(label, item.action.label)
		// Focus the checkbox when the (non-focusable) label is clicked, mirroring native <label> behavior. This is done on
		// mousedown, with the default prevented, so focus does not first land on a focusable ancestor.
		base.store_add(&item.store, dom.add_listener(label, .Mouse_Down, item, proc(data: rawptr, e: ^dom.Event) {
			self := (^Checkbox_Action_View_Item)(data)
			dom.prevent_default(e)
			if self->is_enabled() do self->focus(false)
		}))
		base.store_add(&item.store, dom.add_listener(label, .Click, item, proc(data: rawptr, e: ^dom.Event) {
			self := (^Checkbox_Action_View_Item)(data)
			event_helper_stop(e, true)
			if self->is_enabled() {
				checkbox_set_checked(self.toggle, !checkbox_is_checked(self.toggle))
				checkbox_item_on_change(self)
			}
		}))
	}
	item->update_enabled()
	item->update_class()
	item->update_checked()
	item->update_tooltip()
}

@(private = "file")
checkbox_item_on_change :: proc(item: ^Checkbox_Action_View_Item) {
	base.action_set_checked(item.action, checkbox_is_checked(item.toggle))
	base.action_runner_run(base_action_view_item_get_action_runner(item), item.action, item.ctx)
}

@(private = "file")
Toggle_Provider :: struct {
	doc:    ^dom.Document,
	styles: Maybe(Toggle_Styles),
}

// Renders actions with a checked state as toggles and leaves the others to the default. Free the result with
// toggle_action_view_item_provider_destroy after the action bars that use it.
create_toggle_action_view_item_provider :: proc(doc: ^dom.Document, toggle_styles: Maybe(Toggle_Styles) = nil) -> Action_View_Item_Provider {
	p := w_new(Toggle_Provider)
	p^ = {doc, toggle_styles}
	return {p, proc(data: rawptr, action: ^base.Action, options: Action_View_Item_Options) -> ^Base_Action_View_Item {
		self := (^Toggle_Provider)(data)
		if action.checked == nil do return nil
		o := options
		o.toggle_styles = self.styles
		return toggle_action_view_item_create(self.doc, nil, action, o)
	}}
}

toggle_action_view_item_provider_destroy :: proc(p: Action_View_Item_Provider) {free(p.data, ui_heap())}

TOGGLE_CSS :: `
.monaco-custom-toggle {
	margin-left: 2px;
	float: left;
	cursor: pointer;
	overflow: hidden;
	width: 20px;
	height: 20px;
	border-radius: 3px;
	border: var(--vscode-strokeThickness, 1px) solid var(--monaco-custom-toggle-border-color, transparent);
	padding: 1px;
	box-sizing:	border-box;
	user-select: none;
}

.monaco-custom-toggle:hover {
	background-color: var(--vscode-inputOption-hoverBackground);
}

div.monaco-custom-toggle:not(.monaco-checkbox):focus {
	outline: none;
}

div.monaco-custom-toggle:not(.monaco-checkbox):focus-visible {
	outline: var(--vscode-strokeThickness, 1px) dashed var(--vscode-focusBorder);
	outline-offset: var(--vscode-strokeThickness, 1px);
}

.monaco-custom-toggle.disabled {
	opacity: 0.4;
	cursor: default;
	pointer-events: none;
}

.hc-black .monaco-custom-toggle:hover,
.hc-light .monaco-custom-toggle:hover {
	border: 1px dashed var(--vscode-focusBorder);
}

.hc-black .monaco-custom-toggle,
.hc-light .monaco-custom-toggle {
	background: none;
}

.hc-black .monaco-custom-toggle:hover,
.hc-light .monaco-custom-toggle:hover {
	background: none;
}

.monaco-custom-toggle.monaco-checkbox {
	height: 18px;
	width: 18px;
	border: 1px solid transparent;
	border-radius: 3px;
	margin-right: 9px;
	margin-left: 0px;
	padding: 0px;
	opacity: 1;
	background-size: 16px !important;
}

.monaco-action-bar .checkbox-action-item {
	display: flex;
	align-items: center;
	border-radius: 2px;
	padding-right: 2px;
}

.monaco-action-bar .checkbox-action-item:hover {
	background-color: var(--vscode-toolbar-hoverBackground);
}

.monaco-action-bar .checkbox-action-item > .monaco-custom-toggle.monaco-checkbox {
	margin-right: 4px;
}

.monaco-action-bar .checkbox-action-item > .checkbox-label {
	font-size: 12px;
}
`
