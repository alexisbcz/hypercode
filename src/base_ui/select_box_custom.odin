// Ported from vscode/src/vs/base/browser/ui/selectBox/{selectBoxCustom.ts,selectBoxCustom.css} (MIT)
package base_ui

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "hc:base"
import "hc:dom"

@(init, private = "file")
register_select_box_custom_css :: proc "contextless" () {register_widget_css("select-box-custom", SELECT_BOX_CUSTOM_CSS)}

@(private = "file")
SELECT_OPTION_ENTRY_TEMPLATE_ID :: "selectOption.entry.template"
@(private = "file")
SELECT_OPTION_HEIGHT :: 22
@(private = "file")
DEFAULT_DROPDOWN_MINIMUM_BOTTOM_MARGIN :: 32
@(private = "file")
DEFAULT_DROPDOWN_MINIMUM_TOP_MARGIN :: 2
@(private = "file")
DEFAULT_MINIMUM_VISIBLE_OPTIONS :: 3

@(private = "file")
Row :: struct {
	root, text, detail, decorator_right: ^dom.Element,
	option:                              ^Select_Option_Item,
}

Select_Box_List :: struct {
	control:                       Select_Control,
	on_did_select:                 base.Emitter(Select_Data),
	options:                       Select_Box_Options, // the strings are not kept here
	aria_label:                    string, // owned
	min_bottom_margin:             f64,
	styles:                        Select_Box_Styles,
	is_visible:                    bool,
	is_shown:                      bool, // the context view shows our drop-down
	destroyed:                     bool,
	container:                     ^dom.Element, // borrowed
	selected:                      int,
	current_selection:             int,
	context_view_provider:         Context_View_Provider,
	drop_down_container:           ^dom.Element, // retained
	drop_down_list_container:      ^dom.Element, // retained
	details_pane:                  ^dom.Element, // retained
	width_control:                 ^dom.Element,
	sheet:                         ^dom.Sheet,
	list:                          ^List,
	rows:                          [dynamic]^Row,
	list_option_indexes:           [dynamic]int,
	drop_down_position:            base.Anchor_Position,
	has_details:                   bool,
	skip_layout:                   bool,
	cached_max_details_height:     Maybe(f64),
	description_markdown:          ^Markdown_View,
	description_hover:             Maybe(Shown_Hover),
	page_timer:                    base.Timer,
}

// ---- list delegate and renderer ----

@(private = "file")
render_template :: proc(data: rawptr, container: ^dom.Element) -> rawptr {
	b := (^Select_Box_List)(data)
	r := w_new(Row)
	r.root = container
	r.text = append_emmet(container, ".option-text")
	r.detail = append_emmet(container, ".option-detail")
	r.decorator_right = append_emmet(container, ".option-decorator-right")
	append(&b.rows, r)
	return r
}

@(private = "file")
render_element :: proc(_: rawptr, element: rawptr, _: int, template: rawptr, _: List_Element_Render_Details) {
	r, option := (^Row)(template), (^Select_Option_Item)(element)
	r.option = option
	dom.set_text_utf8(r.text, option.text)
	dom.set_text_utf8(r.detail, option.detail)
	dom.set_text_utf8(r.decorator_right, option.decorator_right)
	// A pseudo-disabled option; a separator shows a border instead of its text.
	dom.toggle_class(r.root, "option-disabled", option.is_disabled || option.is_separator)
	dom.toggle_class(r.root, "option-separator", option.is_separator)
}

@(private = "file")
dispose_template :: proc(data: rawptr, template: rawptr) {
	b := (^Select_Box_List)(data)
	for r, i in b.rows do if rawptr(r) == template {
		unordered_remove(&b.rows, i)
		break
	}
	free(template, ui_heap())
}

@(private = "file")
option_aria_label :: proc(_: rawptr, element: rawptr) -> List_Aria_Label {
	option := (^Select_Option_Item)(element)
	if option.is_separator do return "separator"
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, option.text)
	for part in ([?]string{option.detail, option.decorator_right, option.description}) do if part != "" {
		strings.write_string(&b, ". ")
		strings.write_string(&b, part)
	}
	return strings.to_string(b)
}

// ---- creation ----

select_box_list_create :: proc(
	doc: ^dom.Document,
	options: []Select_Option_Item,
	selected: int,
	context_view_provider: Context_View_Provider,
	styles: Select_Box_Styles,
	select_box_options := Select_Box_Options{},
) -> ^Select_Box_List {
	context.allocator = ui_heap()
	b := w_new(Select_Box_List)
	b.styles = styles
	b.options = select_box_options
	b.options.aria_label, b.options.aria_description = "", ""
	b.aria_label = w_clone(select_box_options.aria_label)
	b.min_bottom_margin = max(select_box_options.min_bottom_margin.? or_else DEFAULT_DROPDOWN_MINIMUM_BOTTOM_MARGIN, 0)
	b.rows.allocator, b.list_option_indexes.allocator = ui_heap(), ui_heap()
	select_control_init(&b.control, doc, select_box_options)
	register_listeners(b)

	// The drop-down, which the context view shows
	b.context_view_provider = context_view_provider
	b.drop_down_container = dom.node_retain(emmet(doc, ".monaco-select-box-dropdown-container"))
	b.details_pane = dom.node_retain(append_emmet(b.drop_down_container, ".select-box-details-pane"))
	outer := append_emmet(b.drop_down_container, ".select-box-dropdown-container-width-control")
	b.width_control = append_emmet(append_emmet(outer, ".width-control-div"), "span.option-text-width-control")
	b.drop_down_position = .Below
	// Prevent dragging of the drop-down
	dom.set_attribute(b.drop_down_container, "draggable", "true")
	dom.add_listener(b.drop_down_container, .Drag_Start, b, proc(data: rawptr, e: ^dom.Event) {event_helper_stop(e, true)})

	b.selected = selected
	select_box_list_set_options(b, options, selected)
	b.sheet = create_style_sheet(b.drop_down_container, style_sheet(&b.styles))
	return b
}

select_box_list_destroy :: proc(b: ^Select_Box_List) {
	hide_drop_down(b, false)
	b.destroyed = true
	base.clear_timeout(b.page_timer)
	clear_description_hover(b)
	if b.description_markdown != nil do markdown_view_destroy(b.description_markdown)
	b.description_markdown = nil
	if b.list != nil do list_destroy(b.list)
	b.list = nil
	delete(b.rows)
	delete(b.list_option_indexes)
	destroy_style_sheet(b.sheet)
	if b.drop_down_list_container != nil do ui_release_node(&b.drop_down_list_container)
	ui_release_node(&b.details_pane)
	ui_release_node(&b.drop_down_container)
	w_delete(b.aria_label)
	select_control_destroy(&b.control)
	base.emitter_destroy(&b.on_did_select)
	w_free_later(b)
}

@(private = "file")
register_listeners :: proc(b: ^Select_Box_List) {
	el := b.control.element
	// Both keyboard and mouse are ours, to handle disabled options.
	dom.add_listener(el, .Click, b, proc(data: rawptr, e: ^dom.Event) {
		self := (^Select_Box_List)(data)
		event_helper_stop(e)
		if self.is_visible do cancel_drop_down(self, true)
		else do show_drop_down(self)
	})
	dom.add_listener(el, .Mouse_Down, b, proc(data: rawptr, e: ^dom.Event) {event_helper_stop(e)})
	dom.add_listener(el, .Key_Down, b, proc(data: rawptr, e: ^dom.Event) {
		event := standard_keyboard_event(e)
		show := event.key_code == .Space || event.key_code == .Enter
		if event.key_code == .Down_Arrow || event.key_code == .Up_Arrow do show = base.IS_MACINTOSH || event.alt_key
		if show {
			show_drop_down((^Select_Box_List)(data))
			event_helper_stop(e, true)
		}
	})
}

select_box_list_set_options :: proc(b: ^Select_Box_List, options: []Select_Option_Item, selected: Maybe(int) = nil) {
	if !select_options_equal(b.control.options, options) {
		old := b.control.options
		b.control.options = select_options_clone(options)
		b.has_details = false
		b.cached_max_details_height = nil
		for o in options do if o.description != "" && !b.options.show_option_description_hovers do b.has_details = true
		// The list must not keep pointers to the old options.
		for r in b.rows do r.option = nil
		if b.list != nil do set_options_list(b)
		select_options_destroy(old)
		select_control_show(&b.control, b.selected)
	}
	if index, ok := selected.?; ok {
		select_box_list_select(b, index)
		// This is not necessarily the end of a choice of the user.
		b.current_selection = b.selected
	}
}

// Mirrors the options in the drop-down.
@(private = "file")
set_options_list :: proc(b: ^Select_Box_List) {
	clear(&b.list_option_indexes)
	elements := make([dynamic]rawptr, context.temp_allocator)
	for &o, i in b.control.options do if !b.options.hide_disabled_options || !o.is_disabled {
		append(&b.list_option_indexes, i)
		append(&elements, &o)
	}
	list_splice(b.list, 0, list_length(b.list), elements[:])
}

@(private = "file")
list_index_of_option :: proc(b: ^Select_Box_List, option_index: int) -> int {
	for at, i in b.list_option_indexes do if at == option_index do return i
	return -1
}

@(private = "file")
option_index_of :: proc(b: ^Select_Box_List, list_index: int) -> int {
	return b.list_option_indexes[list_index] if list_index >= 0 && list_index < len(b.list_option_indexes) else -1
}

@(private = "file")
option_at :: proc(b: ^Select_Box_List, index: int) -> ^Select_Option_Item {
	return &b.control.options[index] if index >= 0 && index < len(b.control.options) else nil
}

@(private = "file")
focus_option :: proc(b: ^Select_Box_List, option_index: int) {
	index := list_index_of_option(b, option_index)
	if index < 0 do return
	list_reveal(b.list, index)
	list_set_focus(b.list, {index})
}

@(private = "file")
update_title :: proc(b: ^Select_Box_List) {
	if o := option_at(b, b.selected); o != nil && o.text != "" do select_control_set_title(&b.control, o.text)
}

select_box_list_select :: proc(b: ^Select_Box_List, index: int) {
	count := len(b.control.options)
	if index >= 0 && count > 0 do b.selected = min(index, count - 1) // the end of the list can make the client out of sync
	else if b.selected < 0 || count == 0 do b.selected = 0
	select_control_show(&b.control, b.selected)
	update_title(b)
}

select_box_list_render :: proc(b: ^Select_Box_List, container: ^dom.Element) {
	b.container = container
	dom.add_class(container, "select-container")
	dom.append_child(container, b.control.element)
	select_control_style(&b.control, &b.styles)
}

@(private = "file")
style_sheet :: proc(s: ^Select_Box_Styles) -> string {
	b := strings.builder_make(context.temp_allocator)
	DROP_DOWN :: ".monaco-select-box-dropdown-container"
	ROW :: DROP_DOWN + " > .select-box-dropdown-list-container .monaco-list .monaco-list-row"
	rule :: proc(b: ^strings.Builder, selector, before: string, value: Maybe(string), after: string) {
		if v := value.? or_else ""; v != "" do fmt.sbprintf(b, "%s {{ %s%s%s }}\n", selector, before, v, after)
	}
	rule(&b, ROW + ".focused", "background-color: ", s.list_focus_background, " !important;")
	rule(&b, ROW + ".focused", "color: ", s.list_focus_foreground, " !important;")
	rule(&b, ROW + ":not(.focused) .option-decorator-right", "color: ", s.decorator_right_foreground, ";")
	border := s.select_list_border
	if s.select_background != "" && s.select_border != "" && s.select_border != s.select_background {
		border = s.select_border
		rule(&b, DROP_DOWN, "border: 1px solid ", border, "")
	}
	rule(&b, DROP_DOWN + " > .select-box-details-pane.border-top", "border-top: 1px solid ", border, "")
	rule(&b, DROP_DOWN + " > .select-box-details-pane.border-bottom", "border-bottom: 1px solid ", border, "")
	// Hover: not for disabled options
	HOVER :: ROW + ":not(.option-disabled):not(.focused):hover"
	rule(&b, HOVER, "color: ", s.list_hover_foreground, " !important;")
	rule(&b, HOVER, "background-color: ", s.list_hover_background, " !important;")
	// Match the outlines of the action widget
	rule(&b, ROW + ".focused", "outline: 1px solid ", s.list_focus_outline, " !important; outline-offset: -1px !important;")
	rule(&b, HOVER, "outline: 1px solid ", s.list_hover_outline, " !important; outline-offset: -1px !important;")
	// Clear the list styles of disabled options
	NONE :: "color: inherit !important; outline: none !important; background-color: "
	rule(&b, ROW + ".option-disabled.focused", NONE, "transparent", " !important;")
	rule(&b, ROW + ".option-disabled:hover", NONE, "transparent", " !important;")
	return strings.to_string(b)
}

// ---- the drop-down ----

@(private = "file")
context_view_delegate :: proc(b: ^Select_Box_List, render: proc(data: rawptr, container: ^dom.Element, ctx: Context_View_Render_Context) -> base.Disposable) -> Context_View_Delegate {
	return {
		data = b,
		get_anchor = proc(data: rawptr) -> View_Anchor {return (^Select_Box_List)(data).control.element},
		render = render,
		layout = proc(data: rawptr) {layout_drop_down((^Select_Box_List)(data))},
		on_hide = proc(data: rawptr, _: rawptr) {
			self := (^Select_Box_List)(data)
			self.is_shown = false
			if !self.destroyed do dom.remove_class(self.drop_down_container, "visible")
		},
		anchor_position = b.drop_down_position,
		layer = b.options.context_view_layer,
	}
}

@(private = "file")
show_drop_down :: proc(b: ^Select_Box_List) {
	if b.context_view_provider.show_context_view == nil || b.is_visible || select_control_is_disabled(&b.control) || len(b.control.options) == 0 do return
	p := b.context_view_provider
	create_list(b)
	set_options_list(b)
	b.current_selection = b.selected
	parent := b.container if b.options.options_as_children else nil

	// Shown twice: the first time only measures and picks the side.
	p.show_context_view(p.data, context_view_delegate(b, proc(data: rawptr, container: ^dom.Element, _: Context_View_Render_Context) -> base.Disposable {
		return render_drop_down((^Select_Box_List)(data), container, true)
	}), parent)
	b.is_shown = true
	b.is_visible = true
	hide_drop_down(b, false)

	b.is_shown = true
	p.show_context_view(p.data, context_view_delegate(b, proc(data: rawptr, container: ^dom.Element, _: Context_View_Render_Context) -> base.Disposable {
		return render_drop_down((^Select_Box_List)(data), container, false)
	}), parent)
	b.is_visible = true
	dom.set_attribute(b.control.element, "aria-expanded", "true")
	if focus := list_get_focus(b.list); len(focus) > 0 do show_option_description_hover(b, focus[0])
}

@(private = "file")
hide_drop_down :: proc(b: ^Select_Box_List, focus_select: bool) {
	if b.context_view_provider.hide_context_view == nil || !b.is_visible do return
	b.is_visible = false
	clear_description_hover(b)
	dom.set_attribute(b.control.element, "aria-expanded", "false")
	if focus_select do dom.focus(b.control.element)
	// Another view may have replaced ours by now.
	if b.is_shown do b.context_view_provider.hide_context_view(b.context_view_provider.data)
}

@(private = "file")
cancel_drop_down :: proc(b: ^Select_Box_List, focus_select: bool) {
	select_box_list_select(b, b.current_selection)
	hide_drop_down(b, focus_select)
}

@(private = "file")
render_drop_down :: proc(b: ^Select_Box_List, container: ^dom.Element, pre_layout_position: bool) -> base.Disposable {
	dom.append_child(container, b.drop_down_container)
	// The same font size as the box
	if size := dom.computed_value(b.control.element, "font-size"); size != "" do dom.style_set(b.drop_down_container, .Font_Size, size)
	// The pre-layout allows us to change the position.
	layout_drop_down(b, pre_layout_position)
	return base.to_disposable(b, proc(data: rawptr) {
		self := (^Select_Box_List)(data)
		if !self.destroyed && self.drop_down_container.parent != nil do dom.remove(self.drop_down_container)
	})
}

// The largest height of all descriptions
@(private = "file")
measure_max_details_height :: proc(b: ^Select_Box_List) -> f64 {
	height := 0.0
	for _, i in b.control.options {
		update_detail(b, i)
		height = max(height, dom.offset_height(b.details_pane))
	}
	return height
}

@(private = "file")
layout_drop_down :: proc(b: ^Select_Box_List, pre_layout_position := false) -> bool {
	// Avoid recursion from a layout inside of the focus event.
	if b.skip_layout || b.list == nil do return false
	// Our own overflow, size and side. The side must be set before the context view shows.
	el := b.control.element
	dom.add_class(b.drop_down_container, "visible") // to measure

	position := get_dom_node_page_position(el)
	window_height := el.doc.height
	max_below := window_height - position.top - position.height - b.min_bottom_margin
	max_above := position.top - DEFAULT_DROPDOWN_MINIMUM_TOP_MARGIN

	// As wide as the longest option, and at least as the box
	width := max(set_width_control(b), dom.offset_width(el))
	dom.style_set_px(b.drop_down_container, .Width, width)

	html := list_get_html_element(b.list)
	dom.style_remove(html, .Height)
	list_layout(b.list)
	limit := b.options.max_visible_options.? or_else max(int)
	list_height := min(list_content_height(b.list), f64(limit) * SELECT_OPTION_HEIGHT)

	if b.has_details && b.cached_max_details_height == nil do b.cached_max_details_height = measure_max_details_height(b)
	details_height := b.cached_max_details_height.? or_else 0 if b.has_details else 0
	required_height := list_height + details_height
	visible_below := int(math.floor((max_below - details_height) / SELECT_OPTION_HEIGHT))
	visible_above := int(math.floor((max_above - details_height) / SELECT_OPTION_HEIGHT))
	out_of_view := position.top + position.height > window_height - 22 || position.top < DEFAULT_DROPDOWN_MINIMUM_TOP_MARGIN

	if pre_layout_position {
		// Do not open without room for one option.
		if out_of_view || visible_below < 1 && visible_above < 1 do return false
		// The other side when the preferred one cannot show enough complete options
		prefer_above := b.options.anchor_position == .Above
		preferred := visible_above if prefer_above else visible_below
		other := visible_below if prefer_above else visible_above
		flip := preferred < DEFAULT_MINIMUM_VISIBLE_OPTIONS && other > preferred && min(list_length(b.list), limit) > preferred
		above := prefer_above != flip
		b.drop_down_position = .Above if above else .Below
		dom.remove(b.drop_down_list_container)
		dom.remove(b.details_pane)
		if above do dom.append_children(b.drop_down_container, b.details_pane, b.drop_down_list_container)
		else do dom.append_children(b.drop_down_container, b.drop_down_list_container, b.details_pane)
		dom.toggle_class(b.details_pane, "border-bottom", above)
		dom.toggle_class(b.details_pane, "border-top", !above)
		return true // show_drop_down does the full layout
	}

	below := b.drop_down_position == .Below
	if out_of_view || (visible_below if below else visible_above) < 1 {
		hide_drop_down(b, true)
		return false
	}
	if required_height > (max_below if below else max_above) do list_height = f64(visible_below if below else visible_above) * SELECT_OPTION_HEIGHT

	dom.style_set_px(html, .Height, list_height)
	list_layout(b.list, list_height)
	list_dom_focus(b.list)

	if list_length(b.list) > 0 {
		index := list_index_of_option(b, b.selected)
		if index < 0 {
			index = 0
			select_box_list_select(b, option_index_of(b, 0))
		}
		list_reveal(b.list, index)
		list_set_focus(b.list, {index})
	}

	if b.has_details {
		// The container takes the size of the list and the details.
		dom.style_remove(b.drop_down_container, .Height)
		update_detail(b, b.selected)
	} else {
		dom.style_set_px(b.drop_down_container, .Height, list_height)
		dom.style_set(b.details_pane, .Display, "none")
	}
	dom.style_set_px(b.drop_down_container, .Width, width)
	dom.set_attribute(b.drop_down_list_container, "tabindex", "0")
	return true
}

@(private = "file")
set_width_control :: proc(b: ^Select_Box_List) -> f64 {
	longest: ^Select_Option_Item
	longest_length := -1
	for &o in b.control.options {
		length := base.utf16_length(o.text) + base.utf16_length(o.detail) + base.utf16_length(o.decorator_right)
		if length > longest_length do longest, longest_length = &o, length
	}
	if longest == nil do return 0
	text := longest.text
	if longest.decorator_right != "" do text = strings.concatenate({text, longest.decorator_right, " "}, context.temp_allocator)
	dom.set_text_utf8(b.width_control, text)
	return get_total_width(b.width_control)
}

@(private = "file")
create_list :: proc(b: ^Select_Box_List) {
	if b.list != nil do return
	b.drop_down_list_container = dom.node_retain(append_emmet(b.drop_down_container, ".select-box-dropdown-list-container"))
	delegate := List_Virtual_Delegate {
		data = b,
		get_height = proc(_: rawptr, _: rawptr) -> f64 {return SELECT_OPTION_HEIGHT},
		get_template_id = proc(_: rawptr, _: rawptr) -> string {return SELECT_OPTION_ENTRY_TEMPLATE_ID},
	}
	renderer := List_Renderer {
		data = b,
		template_id = SELECT_OPTION_ENTRY_TEMPLATE_ID,
		render_template = render_template,
		render_element = render_element,
		dispose_template = dispose_template,
	}
	accessibility := List_Accessibility_Provider {
		get_aria_label = option_aria_label,
		get_widget_aria_label = proc(_: rawptr) -> List_Aria_Label {return "Select Box"},
		get_widget_role = proc(_: rawptr) -> string {return "listbox"},
	}
	accessibility.get_role = proc(_: rawptr, _: rawptr) -> string {return "" if base.IS_MACINTOSH else "option"}
	options := List_Options {
		keyboard_support = false,
		accessibility_provider = accessibility,
	}
	options.use_shadows = false
	options.vertical_scroll_mode = .Visible
	options.mouse_support = false
	b.list = list_create("SelectBoxCustom", b.drop_down_list_container, delegate, {renderer}, options)
	if b.aria_label != "" do list_set_aria_label(b.list, b.aria_label)

	dom.add_listener(b.drop_down_list_container, .Key_Down, b, on_list_key_down)
	html := list_get_html_element(b.list)
	dom.add_listener(html, .Pointer_Up, b, proc(data: rawptr, e: ^dom.Event) {on_pointer_up((^Select_Box_List)(data), e)})
	base.subscribe(&b.list.view.on_mouse_over, b, proc(data: rawptr, e: List_Mouse_Event) {
		option := (^Select_Option_Item)(e.element)
		if e.index >= 0 && (option == nil || !option.is_disabled) do list_set_focus((^Select_Box_List)(data).list, {e.index})
	})
	base.subscribe(&b.list.on_did_change_focus, b, proc(data: rawptr, e: List_Event) {on_list_focus((^Select_Box_List)(data), e)})
	dom.add_listener(b.drop_down_container, .Focusout, b, proc(data: rawptr, e: ^dom.Event) {
		self := (^Select_Box_List)(data)
		if !self.is_visible || is_ancestor(e.related_target, self.drop_down_container) do return
		cancel_drop_down(self, false) // a passive exit: nothing changes
	})
	dom.set_attribute(html, "aria-label", b.aria_label)
	dom.set_attribute(html, "aria-expanded", "true")

	background := b.styles.select_list_background if b.styles.select_list_background != "" else b.styles.select_background
	w_style(b.drop_down_container, .Background_Color, background)
	w_style(b.drop_down_list_container, .Background_Color, background)
	w_style(b.details_pane, .Background_Color, background)
	list_style(b.list, b.styles.list)
}

// ---- list events ----

// Tells the listeners about a changed selection. `b` may be gone afterwards.
@(private = "file")
commit :: proc(b: ^Select_Box_List) {
	changed := b.selected != b.current_selection
	b.current_selection = b.selected
	option := option_at(b, b.selected)
	if changed && option != nil {
		update_title(b)
		data := Select_Data{strings.clone(option.text, context.temp_allocator), b.selected}
		base.fire(&b.on_did_select, data)
		if b.destroyed do return
	}
	hide_drop_down(b, true)
}

// A click takes the option and returns the focus to the box.
@(private = "file")
on_pointer_up :: proc(b: ^Select_Box_List, e: ^dom.Event) {
	if list_length(b.list) == 0 do return
	event_helper_stop(e)
	target := e.target
	if target == nil do return
	if target.kind != .Element do target = target.parent
	// On an option, not on the scrollbar
	if target == nil || dom.has_class(target, "slider") do return
	row := dom.closest(target, ".monaco-list-row")
	if row == nil do return
	at, ok := strconv.parse_int(dom.get_attribute(row, "data-index"), 10)
	index := option_index_of(b, at) if ok else -1
	if index < 0 || dom.has_class(row, "option-disabled") do return
	select_box_list_select(b, index)
	focus_option(b, b.selected)
	commit(b)
}

@(private = "file")
on_list_focus :: proc(b: ^Select_Box_List, e: List_Event) {
	// Not during the initial layout
	if !b.is_visible || len(e.indexes) == 0 do return
	if b.has_details do update_detail(b, option_index_of(b, e.indexes[0]))
	show_option_description_hover(b, e.indexes[0])
}

@(private = "file")
clear_description_hover :: proc(b: ^Select_Box_List) {
	if h, ok := b.description_hover.?; ok && h.dispose != nil do h.dispose(h.data)
	b.description_hover = nil
}

@(private = "file")
show_option_description_hover :: proc(b: ^Select_Box_List, list_index: int) {
	if !b.options.show_option_description_hovers do return
	clear_description_hover(b)
	option := option_at(b, option_index_of(b, list_index))
	if option == nil || option.description == "" do return
	service := get_base_layer_hover_delegate()
	if service.show_delayed_hover == nil do return
	for r in b.rows do if r.option == option {
		elements := make([]^dom.Element, 1, context.temp_allocator)
		elements[0] = r.root
		options := Hover_Options {
			content = option.description,
			target = {target_elements = elements},
		}
		options.position.hover_position = .Right
		b.description_hover = service.show_delayed_hover(service.data, options, "select-box-option-description")
		return
	}
}

@(private = "file")
update_detail :: proc(b: ^Select_Box_List, index: int) {
	if b.description_markdown != nil do markdown_view_destroy(b.description_markdown)
	b.description_markdown = nil
	dom.clear_children(b.details_pane)
	option := option_at(b, index)
	if option != nil && option.description != "" {
		if option.description_is_markdown {
			b.description_markdown = render_markdown(
				b.details_pane.doc,
				{value = option.description, support_theme_icons = true},
				{link_handler = option.description_markdown_action_handler, no_images = true, class_name = "select-box-description-markdown"},
			)
			dom.append_child(b.details_pane, b.description_markdown.element)
		} else do dom.set_text_utf8(b.details_pane, option.description)
		dom.style_set(b.details_pane, .Display, "block")
	} else do dom.style_set(b.details_pane, .Display, "none")

	// Avoid recursion
	b.skip_layout = true
	if b.context_view_provider.layout != nil do b.context_view_provider.layout(b.context_view_provider.data)
	b.skip_layout = false
}

// ---- keyboard ----

@(private = "file")
on_list_key_down :: proc(data: rawptr, e: ^dom.Event) {
	b := (^Select_Box_List)(data)
	if list_length(b.list) == 0 do return
	event := standard_keyboard_event(e)
	count := len(b.control.options)
	#partial switch event.key_code {
	case .Enter, .Tab: // Tab behaves the same as Enter
		event_helper_stop(e)
		// Not a disabled option, for example a separator
		if option := option_at(b, b.selected); option != nil && option.is_disabled do hide_drop_down(b, true)
		else do commit(b)
	case .Escape:
		event_helper_stop(e)
		cancel_drop_down(b, true)
	case .Down_Arrow:
		if b.selected >= count - 1 do return
		event_helper_stop(e, true)
		// Skip disabled options
		next := b.selected + 1
		for next < count && b.control.options[next].is_disabled do next += 1
		if next < count do take(b, next)
	case .Up_Arrow:
		if b.selected <= 0 do return
		event_helper_stop(e, true)
		previous := b.selected - 1
		for previous >= 0 && b.control.options[previous].is_disabled do previous -= 1
		if previous >= 0 do take(b, previous)
	case .Page_Down:
		event_helper_stop(e)
		list_focus_next_page(b.list)
		base.clear_timeout(b.page_timer)
		b.page_timer = base.set_timeout(1, b, proc(data: rawptr) {page_settled((^Select_Box_List)(data), 1)})
	case .Page_Up:
		event_helper_stop(e)
		list_focus_previous_page(b.list)
		base.clear_timeout(b.page_timer)
		b.page_timer = base.set_timeout(1, b, proc(data: rawptr) {page_settled((^Select_Box_List)(data), -1)})
	case .Home:
		event_helper_stop(e)
		if count < 2 do return
		first := 0
		for first < count - 1 && b.control.options[first].is_disabled do first += 1
		if !b.control.options[first].is_disabled do take(b, first)
	case .End:
		event_helper_stop(e)
		if count < 2 do return
		last := count - 1
		for last > 0 && b.control.options[last].is_disabled do last -= 1
		if !b.control.options[last].is_disabled do take(b, last)
	case .Digit0 ..= .Key_Z, .Semicolon ..= .Numpad_Divide:
		on_character(b, e, event.key_code)
	}
}

// Moves the selection and the focus. The event fires when the drop-down closes.
@(private = "file")
take :: proc(b: ^Select_Box_List, index: int) {
	select_box_list_select(b, index)
	focus_option(b, b.selected)
}

// After a page: goes past disabled options in the direction of the key.
@(private = "file")
page_settled :: proc(b: ^Select_Box_List, direction: int) {
	b.page_timer = 0
	focus := list_get_focus(b.list)
	if len(focus) == 0 do return
	at := focus[0]
	for at + direction >= 0 && at + direction < list_length(b.list) {
		option := option_at(b, option_index_of(b, at))
		if option == nil || !option.is_disabled do break
		at += direction
	}
	index := option_index_of(b, at)
	if option := option_at(b, index); option == nil || option.is_disabled do return
	take(b, index)
}

// Goes to the next option that starts with the key, as a native box does.
@(private = "file")
on_character :: proc(b: ^Select_Box_List, e: ^dom.Event, key_code: base.Key_Code) {
	key := base.key_code_utils_to_string(key_code)
	count := len(b.control.options)
	for i in 0 ..< count - 1 {
		index := (i + b.selected + 1) % count
		option := &b.control.options[index]
		if option.is_disabled || option.text == "" do continue
		first, _ := utf8.decode_rune_in_string(option.text)
		wanted, size := utf8.decode_rune_in_string(key)
		if size == len(key) && unicode.to_upper(first) == wanted {
			take(b, index)
			event_helper_stop(e)
			break
		}
	}
}

SELECT_BOX_CUSTOM_CSS :: `
.monaco-select-box-dropdown-container {
	display: none;
	box-sizing: border-box;
	border-radius: var(--vscode-cornerRadius-large);
	box-shadow: var(--vscode-shadow-lg);
}

.monaco-select-box-dropdown-container > .select-box-details-pane > .select-box-description-markdown * {
	margin: 0;
}

.monaco-select-box-dropdown-container > .select-box-details-pane > .select-box-description-markdown a:focus {
	outline: 1px solid -webkit-focus-ring-color;
	outline-offset: -1px;
}

.monaco-select-box-dropdown-container > .select-box-details-pane > .select-box-description-markdown code {
	line-height: 15px; 
	font-family: var(--monaco-monospace-font);
}

.monaco-select-box-dropdown-container.visible {
	display: flex;
	flex-direction: column;
	text-align: left;
	width: 1px;
	overflow: hidden;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container {
	flex: 0 0 auto;
	align-self: flex-start;
	width: 100%;
	overflow: hidden;
	box-sizing: border-box;
}

.monaco-select-box-dropdown-container > .select-box-details-pane {
	padding: 5px 6px;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list:focus::before {
	outline: 0 !important;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list .monaco-list-row {
	cursor: pointer;
	padding-left: 2px;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list .monaco-list-row > .option-text {
	text-overflow: ellipsis;
	overflow: hidden;
	padding-left: 6px;
	white-space: nowrap;
	float: left;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list .monaco-list-row > .option-detail {
	text-overflow: ellipsis;
	overflow: hidden;
	padding-left: 6px;
	white-space: nowrap;
	float: left;
	opacity: 0.7;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list .monaco-list-row > .option-decorator-right {
	text-overflow: ellipsis;
	overflow: hidden;
	padding-right: 10px;
	white-space: nowrap;
	float: right;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list .monaco-list-row.option-separator {
	cursor: default;
	border-radius: 0;
	padding: 0;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list .monaco-list-row.option-separator > .option-text {
	visibility: hidden;
	width: 0;
	float: none;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list .monaco-list-row.option-separator > .option-detail {
	display: none;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list .monaco-list-row.option-separator > .option-decorator-right {
	color: var(--vscode-descriptionForeground);
	font-size: 12px;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list .monaco-list-row.option-separator::after {
	content: '';
	position: absolute;
	left: 0;
	right: 0;
	top: 50%;
	height: 1px;
	background-color: var(--vscode-menu-separatorBackground);
}

.monaco-select-box-dropdown-container > .select-box-dropdown-list-container .monaco-list .monaco-list-row > .visually-hidden {
	position: absolute;
	left: -10000px;
	top: auto;
	width: 1px;
	height: 1px;
	overflow: hidden;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-container-width-control {
	flex: 1 1 auto;
	align-self: flex-start;
	opacity: 0;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-container-width-control > .width-control-div {
	overflow: hidden;
	max-height: 0px;
}

.monaco-select-box-dropdown-container > .select-box-dropdown-container-width-control > .width-control-div > .option-text-width-control {
	padding-left: 8px;
	padding-right: 8px;
	white-space: nowrap;
}
`
