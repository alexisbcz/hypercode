// Ported from vscode/src/vs/base/browser/ui/inputbox/{inputBox.ts,inputBox.css} and browser/history.ts (MIT)
package base_ui

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dom"

@(init, private = "file")
register_input_box_css :: proc "contextless" () {register_widget_css("inputbox", INPUT_BOX_CSS)}

// Strings are copied; `history` and the styles are borrowed.
Input_Options :: struct {
	placeholder:               string,
	show_placeholder_on_focus: bool,
	tooltip:                   Maybe(string), // default: the placeholder
	aria_label:                string,
	type:                      string, // of the input element, default "text"
	validation:                Input_Validator,
	flexible_height:           bool, // a text area that grows
	flexible_width:            bool, // no wrapping
	flexible_max_height:       Maybe(f64),
	actions:                   []^base.Action,
	action_view_item_provider: Action_View_Item_Provider,
	input_box_styles:          Input_Box_Styles,
	history:                   Maybe(base.History),
	hide_hover_on_value_change: bool,
	// For a history input box: whether the placeholder tells about the history.
	show_history_hint_data:    rawptr,
	show_history_hint:         proc(data: rawptr) -> bool,
}

// CSS values, "" = none. Borrowed: they must outlive the widget.
Input_Box_Styles :: struct {
	input_background:                    string,
	input_foreground:                    string,
	input_border:                        string,
	input_validation_info_border:        string,
	input_validation_info_background:    string,
	input_validation_info_foreground:    string,
	input_validation_warning_border:     string,
	input_validation_warning_background: string,
	input_validation_warning_foreground: string,
	input_validation_error_border:       string,
	input_validation_error_background:   string,
	input_validation_error_foreground:   string,
}

UNTHEMED_INPUT_BOX_STYLES :: Input_Box_Styles {
	input_background                    = "#3C3C3C",
	input_foreground                    = "#CCCCCC",
	input_validation_info_border        = "#55AAFF",
	input_validation_info_background    = "#063B49",
	input_validation_warning_border     = "#B89500",
	input_validation_warning_background = "#352A05",
	input_validation_error_border       = "#BE1100",
	input_validation_error_background   = "#5A1D1D",
}

// Returns nil for a valid value. The message may use temp memory.
Input_Validator :: struct {
	data:     rawptr,
	validate: proc(data: rawptr, value: string) -> Maybe(Input_Message),
}

Input_Message :: struct {
	content:        string,
	format_content: bool, // the content is formatted text, see render_formatted_text
	type:           Input_Message_Type,
}

Input_Message_Type :: enum u8 {
	None, // looks like Error, but is announced as information
	Info,
	Warning,
	Error,
}

// UTF-16 offsets in the value
Input_Range :: struct {
	start, end: int,
}

@(private)
Input_Box_State :: enum u8 {
	Idle,
	Open,
	Closed,
}

Input_Box :: struct {
	using widget:            Widget,
	context_view_provider:   Maybe(Context_View_Provider),
	element:                 ^dom.Element, // retained
	input:                   ^dom.Element, // <input> or <textarea>
	mirror:                  ^dom.Element, // measures a text area; else nil
	action_bar:              ^Action_Bar,
	options:                 Input_Options,
	message:                 Maybe(Input_Message), // owned
	message_element:         ^dom.Element, // on the screen
	placeholder:             string, // owned
	tooltip:                 string, // owned
	aria_label:              string, // owned
	state:                   Input_Box_State,
	cached_height:           Maybe(f64),
	cached_content_height:   Maybe(f64),
	max_height:              f64,
	scrollable_element:      ^Scrollable_Element,
	hover:                   base.Disposable,
	message_resize_observer: ^dom.Resize_Observer,
	mirror_timer:            base.Timer,
	on_did_change:           base.Emitter(string),
	on_did_height_change:    base.Emitter(f64),
	// Virtual, for a history input box
	on_focus:                proc(b: ^Input_Box),
	on_blur:                 proc(b: ^Input_Box),
	on_emptied:              proc(b: ^Input_Box), // the value became empty or not empty; optional
	set_placeholder:         proc(b: ^Input_Box, placeholder: string),
}

// Free with input_box_destroy. Without a context view provider, validation messages only color the border.
input_box_create :: proc(container: ^dom.Element, context_view_provider: Maybe(Context_View_Provider), options: Input_Options) -> ^Input_Box {
	b := w_new(Input_Box)
	input_box_init(b, container, context_view_provider, options)
	return b
}

input_box_init :: proc(b: ^Input_Box, container: ^dom.Element, context_view_provider: Maybe(Context_View_Provider), options: Input_Options) {
	context.allocator = ui_heap()
	b.context_view_provider = context_view_provider
	b.options = options
	b.options.placeholder, b.options.aria_label, b.options.type, b.options.tooltip, b.options.actions = "", "", "", nil, nil
	b.placeholder = w_clone(options.placeholder)
	b.tooltip = w_clone(options.tooltip.? or_else options.placeholder)
	b.aria_label = w_clone(options.aria_label)
	b.max_height = math.INF_F64
	if b.on_focus == nil do b.on_focus = input_box_on_focus
	if b.on_blur == nil do b.on_blur = input_box_on_blur
	if b.set_placeholder == nil do b.set_placeholder = input_box_set_placeholder_base

	b.element = dom.node_retain(append_emmet(container, ".monaco-inputbox.idle"))
	wrapper := append_emmet(b.element, ".ibwrapper")
	b.input = append_emmet(
		wrapper,
		"textarea.input.empty" if options.flexible_height else "input.input.empty",
		{"autocorrect", "off"},
		{"autocapitalize", "off"},
		{"spellcheck", "false"},
	)
	widget_onfocus(b, b.input, b, proc(data: rawptr, _: ^dom.Event) {dom.add_class((^Input_Box)(data).element, "synthetic-focus")})
	widget_onblur(b, b.input, b, proc(data: rawptr, _: ^dom.Event) {dom.remove_class((^Input_Box)(data).element, "synthetic-focus")})

	if options.flexible_height {
		b.max_height = options.flexible_max_height.? or_else math.INF_F64
		b.mirror = append_emmet(wrapper, "div.mirror")
		dom.set_text_utf8(b.mirror, "\u00a0")
		b.scrollable_element = scrollable_element_create(b.element, {vertical = .Auto})
		if options.flexible_width {
			dom.set_attribute(b.input, "wrap", "off")
			dom.style_set(b.input, .White_Space, "pre")
			dom.style_set(b.mirror, .White_Space, "pre")
			dom.style_set(b.mirror, .Overflow_Wrap, "normal")
		}
		dom.append_child(container, scrollable_element_get_dom_node(b.scrollable_element))

		// From the scrollable element to the text area, and back
		base.subscribe(&b.scrollable_element.on_scroll, b, proc(data: rawptr, e: base.Scroll_Event) {
			dom.set_scroll_top((^Input_Box)(data).input, e.scroll_top)
		})
		widget_register(b, dom.add_listener(container.doc.root, .Selection_Change, b, proc(data: rawptr, _: ^dom.Event) {
			self := (^Input_Box)(data)
			if input_box_has_focus(self) do update_scroll_dimensions(self)
		}))
		dom.add_listener(b.input, .Scroll, b, proc(data: rawptr, _: ^dom.Event) {update_scroll_dimensions((^Input_Box)(data))})
		base.subscribe(&b.on_did_height_change, b, proc(data: rawptr, _: f64) {update_scroll_dimensions((^Input_Box)(data))})
	} else {
		dom.set_attribute(b.input, "type", options.type if options.type != "" else "text")
		dom.set_attribute(b.input, "wrap", "off")
	}

	if b.aria_label != "" do dom.set_attribute(b.input, "aria-label", b.aria_label)
	if b.placeholder != "" && !options.show_placeholder_on_focus do dom.set_attribute(b.input, "placeholder", b.placeholder)
	if b.tooltip != "" do setup_hover(b)

	widget_oninput(b, b.input, b, proc(data: rawptr, _: ^dom.Event) {on_value_change((^Input_Box)(data))})
	widget_onblur(b, b.input, b, proc(data: rawptr, _: ^dom.Event) {
		self := (^Input_Box)(data)
		self->on_blur()
	})
	widget_onfocus(b, b.input, b, proc(data: rawptr, _: ^dom.Event) {
		self := (^Input_Box)(data)
		self->on_focus()
	})

	b.mirror_timer = base.set_timeout(0, b, proc(data: rawptr) {
		self := (^Input_Box)(data)
		self.mirror_timer = 0
		update_mirror(self)
	})
	if options.actions != nil do input_box_set_actions(b, options.actions)
	apply_styles(b)
}

input_box_destroy :: proc(b: ^Input_Box) {
	input_box_deinit(b)
	w_free_later(b)
}

input_box_deinit :: proc(b: ^Input_Box) {
	hide_message_view(b)
	forget_message(b)
	base.clear_timeout(b.mirror_timer)
	b.mirror_timer = 0
	base.dispose(&b.hover)
	if b.action_bar != nil do action_bar_destroy(b.action_bar)
	b.action_bar = nil
	widget_destroy(b)
	if b.scrollable_element != nil do scrollable_element_destroy(b.scrollable_element)
	b.scrollable_element = nil
	base.emitter_destroy(&b.on_did_change)
	base.emitter_destroy(&b.on_did_height_change)
	w_delete(b.placeholder)
	w_delete(b.tooltip)
	w_delete(b.aria_label)
	b.placeholder, b.tooltip, b.aria_label = "", "", ""
	ui_release_node(&b.element)
}

// The actions are borrowed; nil removes them.
input_box_set_actions :: proc(b: ^Input_Box, actions: []^base.Action, action_view_item_provider := Action_View_Item_Provider{}) {
	if b.action_bar != nil do action_bar_clear(b.action_bar)
	else if actions != nil {
		provider := action_view_item_provider if action_view_item_provider.create != nil else b.options.action_view_item_provider
		b.action_bar = action_bar_create(b.element, {action_view_item_provider = provider})
	}
	if actions != nil do action_bar_push(b.action_bar, actions, {icon = true, label = false})
}

input_box_actions_width :: proc(b: ^Input_Box) -> f64 {
	return dom.offset_width(action_bar_get_container(b.action_bar)) if b.action_bar != nil else 0
}

// The base methods, for overrides
input_box_on_blur :: proc(b: ^Input_Box) {
	hide_message_view(b)
	if b.options.show_placeholder_on_focus do dom.set_attribute(b.input, "placeholder", "")
}

input_box_on_focus :: proc(b: ^Input_Box) {
	show_message_view(b)
	if b.options.show_placeholder_on_focus do dom.set_attribute(b.input, "placeholder", b.placeholder)
}

input_box_set_placeholder_base :: proc(b: ^Input_Box, placeholder: string) {
	w_assign(&b.placeholder, placeholder)
	dom.set_attribute(b.input, "placeholder", placeholder)
}

input_box_set_placeholder :: proc(b: ^Input_Box, placeholder: string) {b->set_placeholder(placeholder)}

input_box_set_tooltip :: proc(b: ^Input_Box, tooltip: string) {
	w_assign(&b.tooltip, tooltip)
	setup_hover(b)
}

@(private = "file")
setup_hover :: proc(b: ^Input_Box) {
	service := get_base_layer_hover_delegate()
	if b.hover.dispose != nil || service.setup_delayed_hover_at_mouse == nil do return
	b.hover = service.setup_delayed_hover_at_mouse(service.data, b.input, {data = b, create = proc(data: rawptr) -> Hover_Options {
			return {content = (^Input_Box)(data).tooltip, appearance = {compact = true}}
		}}, {})
}

input_box_set_aria_label :: proc(b: ^Input_Box, label: string) {
	w_assign(&b.aria_label, label)
	w_attr(b.input, "aria-label", label)
}

input_box_get_aria_label :: proc(b: ^Input_Box) -> string {return b.aria_label}
input_box_mirror_element :: proc(b: ^Input_Box) -> ^dom.Element {return b.mirror}
input_box_input_element :: proc(b: ^Input_Box) -> ^dom.Element {return b.input}

// In temp memory
input_box_value :: proc(b: ^Input_Box) -> string {return w_utf8(dom.control_value(b.input))}
input_box_value_utf16 :: proc(b: ^Input_Box) -> string16 {return dom.control_value(b.input)}

input_box_set_value :: proc(b: ^Input_Box, value: string) {
	if input_box_value(b) == value do return
	dom.control_set_value(b.input, w_utf16(value))
	on_value_change(b)
}

input_box_step :: proc(b: ^Input_Box) -> string {return dom.get_attribute(b.input, "step")}
input_box_set_step :: proc(b: ^Input_Box, step: string) {w_attr(b.input, "step", step)}

input_box_height :: proc(b: ^Input_Box) -> f64 {
	return b.cached_height.? or_else get_total_height(b.element)
}

input_box_focus :: proc(b: ^Input_Box) {dom.focus(b.input)}
input_box_blur :: proc(b: ^Input_Box) {dom.blur(b.input)}
input_box_has_focus :: proc(b: ^Input_Box) -> bool {return is_active_element(b.input)}

// Selects the range and takes the focus; without a range, selects all.
input_box_select :: proc(b: ^Input_Box, range: Maybe(Input_Range) = nil) {
	if r, ok := range.?; ok {
		dom.control_select(b.input, r.start, r.end)
		input_box_focus(b)
	} else do dom.control_select_all(b.input)
}

input_box_is_selection_at_end :: proc(b: ^Input_Box) -> bool {
	start, end, _ := dom.control_selection(b.input)
	return start == end && end == len(base.text_units(dom.control_value(b.input)))
}

input_box_get_selection :: proc(b: ^Input_Box) -> Input_Range {
	start, end, _ := dom.control_selection(b.input)
	return {start, end}
}

input_box_enable :: proc(b: ^Input_Box) {dom.remove_attribute(b.input, "disabled")}
input_box_disable :: proc(b: ^Input_Box) {
	input_box_blur(b)
	dom.set_attribute(b.input, "disabled", "")
	hide_message_view(b)
}
input_box_set_enabled :: proc(b: ^Input_Box, enabled: bool) {
	if enabled do input_box_enable(b)
	else do input_box_disable(b)
}

input_box_width :: proc(b: ^Input_Box) -> f64 {return get_total_width(b.input)}

input_box_set_width :: proc(b: ^Input_Box, width: f64) {
	padding := 0.0
	if b.options.flexible_height && b.options.flexible_width && b.mirror != nil {
		// A text area that scrolls sideways
		inline :: proc(el: ^dom.Element, prop: dom.Prop) -> f64 {
			value, _ := strconv.parse_f64(strings.trim_suffix(dom.style_get(el, prop), "px"))
			return value
		}
		padding = inline(b.mirror, .Padding_Left) + inline(b.mirror, .Padding_Right)
	}
	dom.style_set_px(b.input, .Width, width - padding)
	if b.mirror != nil do dom.style_set_px(b.mirror, .Width, width)
}

// Keeps the text away from buttons at the right.
input_box_set_padding_right :: proc(b: ^Input_Box, padding_right: f64) {
	dom.style_set(b.input, .Width, fmt.tprintf("calc(100%% - %vpx)", padding_right))
	if b.mirror != nil do dom.style_set_px(b.mirror, .Padding_Right, padding_right)
}

@(private = "file")
update_scroll_dimensions :: proc(b: ^Input_Box) {
	content, has_content := b.cached_content_height.?
	height, has_height := b.cached_height.?
	if !has_content || !has_height || b.scrollable_element == nil do return
	top := dom.scroll_top(b.input)
	scrollable_element_set_scroll_dimensions(b.scrollable_element, {scroll_height = content, height = height})
	scrollable_element_set_scroll_position(b.scrollable_element, {scroll_top = top})
}

// ---- validation ----

@(private = "file")
forget_message :: proc(b: ^Input_Box) {
	if m, ok := b.message.?; ok do w_delete(m.content)
	b.message = nil
}

// Shows the message while the box has the focus, or at once with `force`.
input_box_show_message :: proc(b: ^Input_Box, message: Input_Message, force := false) {
	if old, ok := b.message.?; ok && b.state == .Open && old == message do return // already showing
	content := w_clone(message.content)
	forget_message(b)
	m := message
	m.content = content
	b.message = m
	dom.remove_class(b.element, "idle", "info", "warning", "error")
	dom.add_class(b.element, class_for_type(m.type))
	set_border(b, input_box_styles_for_type(b, m.type).border)
	if m.content != "" && (input_box_has_focus(b) || force) do show_message_view(b)
}

input_box_hide_message :: proc(b: ^Input_Box) {
	forget_message(b)
	dom.remove_class(b.element, "info", "warning", "error")
	dom.add_class(b.element, "idle")
	hide_message_view(b)
	apply_styles(b)
}

// False without a validator, as upstream.
input_box_is_input_valid :: proc(b: ^Input_Box) -> bool {
	v := b.options.validation
	return v.validate != nil && v.validate(v.data, input_box_value(b)) == nil
}

// Returns the kind of the message that shows now.
input_box_validate :: proc(b: ^Input_Box) -> (type: Input_Message_Type, invalid: bool) {
	v := b.options.validation
	if v.validate == nil do return
	if message, ok := v.validate(v.data, input_box_value(b)).?; ok {
		dom.set_attribute(b.input, "aria-invalid", "true")
		input_box_show_message(b, message)
		return message.type, true
	}
	if dom.has_attribute(b.input, "aria-invalid") {
		dom.remove_attribute(b.input, "aria-invalid")
		input_box_hide_message(b)
	}
	return
}

Input_Message_Styles :: struct {
	border, background, foreground: string,
}

input_box_styles_for_type :: proc(b: ^Input_Box, type: Input_Message_Type) -> Input_Message_Styles {
	s := &b.options.input_box_styles
	#partial switch type {
	case .Info: return {s.input_validation_info_border, s.input_validation_info_background, s.input_validation_info_foreground}
	case .Warning: return {s.input_validation_warning_border, s.input_validation_warning_background, s.input_validation_warning_foreground}
	}
	return {s.input_validation_error_border, s.input_validation_error_background, s.input_validation_error_foreground}
}

@(private = "file")
class_for_type :: proc(type: Input_Message_Type) -> string {
	#partial switch type {
	case .Info: return "info"
	case .Warning: return "warning"
	}
	return "error"
}

@(private = "file")
layout_message_element :: proc(data: rawptr) {
	b := (^Input_Box)(data)
	if b.message_element != nil do dom.style_set_px(b.message_element, .Width, get_total_width(b.element))
}

@(private = "file")
show_message_view :: proc(b: ^Input_Box) {
	provider, has_provider := b.context_view_provider.?
	message, has_message := b.message.?
	if !has_provider || !has_message do return

	provider.show_context_view(provider.data, {
		data = b,
		get_anchor = proc(data: rawptr) -> View_Anchor {return (^Input_Box)(data).element},
		anchor_alignment = .Right,
		render = proc(data: rawptr, container: ^dom.Element, _: Context_View_Render_Context) -> base.Disposable {
			self := (^Input_Box)(data)
			m, ok := self.message.?
			if !ok do return {}
			div := append_emmet(container, ".monaco-inputbox-container")
			self.message_element = div
			layout_message_element(self)
			span := append_emmet(div, "span.monaco-inputbox-message")
			if m.format_content do render_formatted_text(span.doc, m.content, {}, span)
			else do render_text(span.doc, m.content, span)
			dom.add_class(span, class_for_type(m.type))
			styles := input_box_styles_for_type(self, m.type)
			w_style(span, .Background_Color, styles.background)
			w_style(span, .Color, styles.foreground)
			w_style(span, .Border, fmt.tprintf("1px solid %s", styles.border) if styles.border != "" else "")
			return {}
		},
		on_hide = proc(data: rawptr, _: rawptr) {
			self := (^Input_Box)(data)
			self.message_element = nil
			self.state = .Closed
			stop_observing(self)
		},
		layout = layout_message_element,
	}, nil)

	// Keeps the message as wide as the box, and next to it, when the view around the box is resized.
	stop_observing(b)
	b.message_resize_observer = dom.resize_observer_create(b.element.doc, b, proc(data: rawptr, _: []dom.Resize_Entry) {
		self := (^Input_Box)(data)
		// Not for a hidden or detached box: the message would move to the corner.
		if dom.is_connected(self.element) && get_total_width(self.element) > 0 do layout_message(self)
	})
	dom.resize_observe(b.message_resize_observer, b.element)

	kind := "Info"
	#partial switch message.type {
	case .Error: kind = "Error"
	case .Warning: kind = "Warning"
	}
	aria_alert(fmt.tprintf("%s: %s", kind, message.content))
	b.state = .Open
}

@(private = "file")
stop_observing :: proc(b: ^Input_Box) {
	if b.message_resize_observer != nil do dom.resize_observer_destroy(b.message_resize_observer)
	b.message_resize_observer = nil
}

@(private = "file")
hide_message_view :: proc(b: ^Input_Box) {
	provider, ok := b.context_view_provider.?
	if !ok do return
	if b.state == .Open do provider.hide_context_view(provider.data)
	stop_observing(b)
	b.state = .Idle
}

@(private = "file")
layout_message :: proc(b: ^Input_Box) {
	if provider, ok := b.context_view_provider.?; ok && b.state == .Open do provider.layout(provider.data)
}

// ---- content ----

@(private = "file")
on_value_change :: proc(b: ^Input_Box) {
	value := input_box_value(b)
	base.fire(&b.on_did_change, value)
	if b.element == nil do return // a listener destroyed the box
	input_box_validate(b)
	update_mirror(b)
	empty := input_box_value(b) == ""
	if dom.has_class(b.input, "empty") != empty {
		dom.toggle_class(b.input, "empty", empty)
		if b.on_emptied != nil do b->on_emptied()
	}
	layout_message(b)
	if b.options.hide_hover_on_value_change {
		if service := get_base_layer_hover_delegate(); service.hide_hover != nil do service.hide_hover(service.data, false)
	}
}

@(private = "file")
update_mirror :: proc(b: ^Input_Box) {
	if b.mirror == nil do return
	value := input_box_value(b)
	// An empty last line needs a character to count.
	if strings.has_suffix(value, "\n") do value = strings.concatenate({value, " "}, context.temp_allocator)
	measured, _ := strings.remove_all(value, "\f", context.temp_allocator) // a form feed messes up sizing
	dom.set_text_utf8(b.mirror, measured if measured != "" else "\u00a0")
	input_box_layout(b)
}

@(private = "file")
set_border :: proc(b: ^Input_Box, color: string) {
	// There is always a border, even without a color.
	dom.style_set(b.element, .Border, fmt.tprintf("1px solid %s", color if color != "" else "transparent"))
}

@(private = "file")
apply_styles :: proc(b: ^Input_Box) {
	s := &b.options.input_box_styles
	w_style(b.element, .Background_Color, s.input_background)
	w_style(b.element, .Color, s.input_foreground)
	dom.style_set(b.input, .Background_Color, "inherit")
	w_style(b.input, .Color, s.input_foreground)
	set_border(b, s.input_border)
}

input_box_layout :: proc(b: ^Input_Box) {
	if b.mirror != nil {
		previous := b.cached_content_height
		height := get_total_height(b.mirror)
		b.cached_content_height = height
		if previous != b.cached_content_height {
			b.cached_height = min(height, b.max_height)
			dom.style_set_px(b.input, .Height, min(height, b.max_height))
			base.fire(&b.on_did_height_change, height)
		}
	}
	layout_message(b)
}

input_box_insert_at_cursor :: proc(b: ^Input_Box, text: string) {
	start, end, _ := dom.control_selection(b.input)
	units := base.text_units(dom.control_value(b.input))
	insert := base.text_units(w_utf16(text))
	joined := make([dynamic]u16, 0, len(units) + len(insert), context.temp_allocator)
	append(&joined, ..units[:start])
	append(&joined, ..insert)
	append(&joined, ..units[end:])
	input_box_set_value(b, w_utf8(string16(joined[:])))
	dom.control_select(b.input, start + len(insert), start + len(insert))
	input_box_layout(b)
}

// #region History

// IHistoryNavigationWidget: something with a history that commands go through.
History_Navigation_Widget :: struct {
	data:                rawptr,
	element:             ^dom.Element,
	show_previous_value: proc(data: rawptr),
	show_next_value:     proc(data: rawptr),
	on_did_focus:        ^base.Emitter(struct{}),
	on_did_blur:         ^base.Emitter(struct{}),
}

History_Input_Box :: struct {
	using input_box: Input_Box, // first field
	history:         base.History_Navigator,
	on_did_focus:    base.Emitter(struct{}),
	on_did_blur:     base.Emitter(struct{}),
}

@(private = "file")
HINT_NO_PARENS :: " or \u21C5 for history"
@(private = "file")
HINT_IN_PARENS :: " (\u21C5 for history)"

// Free with history_input_box_destroy.
history_input_box_create :: proc(container: ^dom.Element, context_view_provider: Maybe(Context_View_Provider), options: Input_Options) -> ^History_Input_Box {
	b := w_new(History_Input_Box)
	b.on_focus = proc(b: ^Input_Box) {
		self := (^History_Input_Box)(b)
		input_box_on_focus(self)
		base.fire(&self.on_did_focus, struct{}{})
		if self.element != nil do add_history_hint(self)
	}
	b.on_blur = proc(b: ^Input_Box) {
		self := (^History_Input_Box)(b)
		input_box_on_blur(self)
		base.fire(&self.on_did_blur, struct{}{})
		if self.element != nil do remove_history_hint(self)
	}
	b.on_emptied = proc(b: ^Input_Box) {add_history_hint((^History_Input_Box)(b))}
	b.set_placeholder = proc(b: ^Input_Box, placeholder: string) {
		text := strings.clone(placeholder, context.temp_allocator)
		input_box_set_placeholder_base(b, text)
		input_box_set_tooltip(b, text)
	}
	input_box_init(b, container, context_view_provider, options)
	base.history_navigator_init(&b.history, options.history, 100)
	return b
}

history_input_box_destroy :: proc(b: ^History_Input_Box) {
	input_box_deinit(b)
	base.history_navigator_destroy(&b.history)
	base.emitter_destroy(&b.on_did_focus)
	base.emitter_destroy(&b.on_did_blur)
	w_free_later(b)
}

history_input_box_navigation_widget :: proc(b: ^History_Input_Box) -> History_Navigation_Widget {
	return {
		data = b,
		element = b.element,
		show_previous_value = proc(data: rawptr) {history_input_box_show_previous_value((^History_Input_Box)(data))},
		show_next_value = proc(data: rawptr) {history_input_box_show_next_value((^History_Input_Box)(data))},
		on_did_focus = &b.on_did_focus,
		on_did_blur = &b.on_did_blur,
	}
}

@(private = "file")
add_history_hint :: proc(b: ^History_Input_Box) {
	o := &b.options
	if o.show_history_hint == nil || !o.show_history_hint(o.show_history_hint_data) do return
	if strings.has_suffix(b.placeholder, HINT_NO_PARENS) || strings.has_suffix(b.placeholder, HINT_IN_PARENS) do return
	if len(history_input_box_get_history(b)) == 0 do return
	hint := HINT_NO_PARENS if strings.has_suffix(b.placeholder, ")") else HINT_IN_PARENS
	text := strings.concatenate({b.placeholder, hint}, context.temp_allocator)
	if o.show_placeholder_on_focus && !input_box_has_focus(b) do w_assign(&b.placeholder, text)
	else do input_box_set_placeholder(b, text)
}

@(private = "file")
remove_history_hint :: proc(b: ^History_Input_Box) {
	for hint in ([?]string{HINT_IN_PARENS, HINT_NO_PARENS}) {
		if !strings.has_suffix(b.placeholder, hint) do continue
		text := strings.clone(strings.trim_suffix(b.placeholder, hint), context.temp_allocator)
		if b.options.show_placeholder_on_focus do w_assign(&b.placeholder, text)
		else do input_box_set_placeholder(b, text)
		return
	}
}

history_input_box_add_to_history :: proc(b: ^History_Input_Box, always := false) {
	value := input_box_value(b)
	if value == "" do return
	if !always {
		current, _ := base.history_navigator_current(&b.history)
		if current == "" {
			current, _ = base.history_navigator_last(&b.history)
			current = strings.clone(current, context.temp_allocator)
			base.history_navigator_next(&b.history)
		}
		if value == current do return
	}
	base.history_navigator_add(&b.history, value)
}

history_input_box_prepend_history :: proc(b: ^History_Input_Box, restored: []string) {
	old := history_input_box_get_history(b)
	kept := make([]string, len(old), context.temp_allocator)
	for s, i in old do kept[i] = strings.clone(s, context.temp_allocator)
	history_input_box_clear_history(b)
	for s in restored do base.history_navigator_add(&b.history, s)
	for s in kept do base.history_navigator_add(&b.history, s)
}

// Borrowed until the history changes
history_input_box_get_history :: proc(b: ^History_Input_Box) -> []string {return base.history_navigator_get_history(&b.history)}
history_input_box_is_at_first_in_history :: proc(b: ^History_Input_Box) -> bool {return base.history_navigator_is_first(&b.history)}
history_input_box_is_at_last_in_history :: proc(b: ^History_Input_Box) -> bool {return base.history_navigator_is_last(&b.history)}
history_input_box_is_nowhere_in_history :: proc(b: ^History_Input_Box) -> bool {return base.history_navigator_is_nowhere(&b.history)}
history_input_box_clear_history :: proc(b: ^History_Input_Box) {base.history_navigator_clear(&b.history)}

history_input_box_show_next_value :: proc(b: ^History_Input_Box) {
	value := input_box_value(b)
	if !base.history_navigator_has(&b.history, value) do history_input_box_add_to_history(b)
	next, _ := base.history_navigator_next(&b.history)
	if next != "" && next == value do next, _ = base.history_navigator_next(&b.history)
	next = strings.clone(next, context.temp_allocator)
	input_box_set_value(b, next)
	aria_status(next if next != "" else "Cleared Input")
}

history_input_box_show_previous_value :: proc(b: ^History_Input_Box) {
	previous_or_first :: proc(b: ^History_Input_Box) -> string {
		if s, _ := base.history_navigator_previous(&b.history); s != "" do return s
		s, _ := base.history_navigator_first(&b.history)
		return s
	}
	value := input_box_value(b)
	if !base.history_navigator_has(&b.history, value) do history_input_box_add_to_history(b)
	previous := previous_or_first(b)
	if previous != "" && previous == value do previous = previous_or_first(b)
	if previous == "" do return
	previous = strings.clone(previous, context.temp_allocator)
	input_box_set_value(b, previous)
	aria_status(previous)
}

// #endregion

INPUT_BOX_CSS :: `
.monaco-inputbox {
	position: relative;
	display: block;
	padding: 0;
	box-sizing:	border-box;
	border-radius: 4px;

	font-size: inherit;
}

.monaco-inputbox > .ibwrapper > .input,
.monaco-inputbox > .ibwrapper > .mirror {
	padding: 4px 6px;
}

.monaco-inputbox > .ibwrapper {
	position: relative;
	width: 100%;
}

.monaco-inputbox > .ibwrapper > .input {
	display: inline-block;
	box-sizing:	border-box;
	width: 100%;
	height: 100%;
	line-height: inherit;
	border: none;
	font-family: inherit;
	font-size: inherit;
	resize: none;
	color: inherit;
}

.monaco-inputbox > .ibwrapper > input {
	text-overflow: ellipsis;
}

.monaco-inputbox > .ibwrapper > textarea.input {
	display: block;
	scrollbar-width: none;
	outline: none;
}

.monaco-inputbox > .ibwrapper > textarea.input::-webkit-scrollbar {
	display: none;
}

.monaco-inputbox > .ibwrapper > textarea.input.empty {
	white-space: nowrap;
}

.monaco-inputbox > .ibwrapper > .mirror {
	position: absolute;
	display: inline-block;
	width: 100%;
	top: 0;
	left: 0;
	box-sizing: border-box;
	white-space: pre-wrap;
	visibility: hidden;
	word-wrap: break-word;
}

.monaco-inputbox-container {
	text-align: right;
}

.monaco-inputbox-container .monaco-inputbox-message {
	display: inline-block;
	overflow: hidden;
	text-align: left;
	width: 100%;
	box-sizing:	border-box;
	padding: 0.4em;
	font-size: 12px;
	line-height: 17px;
	margin-top: -1px;
	word-wrap: break-word;
}

.monaco-inputbox .monaco-action-bar {
	position: absolute;
	right: 2px;
	top: 4px;
}

.monaco-inputbox .monaco-action-bar .action-item {
	margin-left: 2px;
}

.monaco-inputbox .monaco-action-bar .action-item .codicon {
	background-repeat: no-repeat;
	width: 16px;
	height: 16px;
	color: var(--vscode-icon-foreground);
}
`
