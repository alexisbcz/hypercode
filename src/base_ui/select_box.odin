// Ported from vscode/src/vs/base/browser/ui/selectBox/{selectBox.ts,selectBox.css} (MIT)
package base_ui

import "hc:base"
import "hc:dom"

@(init, private = "file")
register_select_box_css :: proc "contextless" () {register_widget_css("select-box", SELECT_BOX_CSS)}

Select_Box_Options :: struct {
	use_custom_drawn:              bool, // macOS shows a native menu without it
	native_activation:             bool, // upstream: leaves touches to the browser; no meaning here
	aria_label, aria_description:  string,
	min_bottom_margin:             Maybe(f64), // 32
	// The preferred position of the custom drop-down. It flips when space is limited. Native menus ignore it.
	anchor_position:               base.Anchor_Position,
	max_visible_options:           Maybe(int), // of the custom drop-down, before it scrolls
	options_as_children:           bool, // the drop-down goes into the container of the box
	context_view_layer:            int, // context views with higher layers are above
	hide_disabled_options:         bool, // in the custom drop-down
	show_option_description_hovers: bool, // descriptions in hovers on the right instead of the details pane
	hide_selected_option_hover:    bool, // for callers that provide their own hover
}

Select_Option_Item :: struct {
	text:                                string,
	detail, decorator_right:             string,
	description:                         string,
	description_is_markdown:             bool,
	description_markdown_action_handler: Markdown_Action_Handler,
	is_disabled, is_separator:           bool,
}

SEPARATOR_SELECT_OPTION :: Select_Option_Item {
	text         = "\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500",
	is_disabled  = true,
	is_separator = true,
}

// CSS values, "" = none. Borrowed: they must outlive the widget.
Select_Box_Styles :: struct {
	using list:                List_Styles,
	select_background:         string,
	select_list_background:    string,
	select_foreground:         string,
	decorator_right_foreground: string,
	select_border:             string,
	select_list_border:        string,
	focus_border:              string,
}

UNTHEMED_SELECT_BOX_STYLES :: Select_Box_Styles {
	list              = UNTHEMED_LIST_STYLES,
	select_background = "#3C3C3C",
	select_foreground = "#F0F0F0",
	select_border     = "#3C3C3C",
}

Select_Data :: struct {
	selected: string, // the text of the option, borrowed
	index:    int,
}

// A box with a native menu or a drawn drop-down.
Select_Box :: struct {
	on_did_select: base.Emitter(Select_Data),
	native:        ^Select_Box_Native, // one of both
	custom:        ^Select_Box_List,
}

// Copies the options. Free with select_box_destroy.
select_box_create :: proc(
	doc: ^dom.Document,
	options: []Select_Option_Item,
	selected: int,
	context_view_provider: Context_View_Provider,
	styles: Select_Box_Styles,
	select_box_options := Select_Box_Options{},
) -> ^Select_Box {
	b := w_new(Select_Box)
	if base.IS_MACINTOSH && !select_box_options.use_custom_drawn {
		b.native = select_box_native_create(doc, options, selected, styles, select_box_options)
		base.subscribe(&b.native.on_did_select, b, proc(data: rawptr, e: Select_Data) {base.fire(&(^Select_Box)(data).on_did_select, e)})
	} else {
		b.custom = select_box_list_create(doc, options, selected, context_view_provider, styles, select_box_options)
		base.subscribe(&b.custom.on_did_select, b, proc(data: rawptr, e: Select_Data) {base.fire(&(^Select_Box)(data).on_did_select, e)})
	}
	return b
}

select_box_destroy :: proc(b: ^Select_Box) {
	if b.native != nil do select_box_native_destroy(b.native)
	if b.custom != nil do select_box_list_destroy(b.custom)
	b.native, b.custom = nil, nil
	base.emitter_destroy(&b.on_did_select)
	w_free_later(b)
}

select_box_on_did_select :: proc(b: ^Select_Box, data: rawptr, call: proc(data: rawptr, e: Select_Data)) -> base.Disposable {
	return base.subscribe(&b.on_did_select, data, call)
}

select_box_get_dom_node :: proc(b: ^Select_Box) -> ^dom.Element {
	return b.native.control.element if b.native != nil else b.custom.control.element
}

select_box_set_options :: proc(b: ^Select_Box, options: []Select_Option_Item, selected: Maybe(int) = nil) {
	if b.native != nil do select_box_native_set_options(b.native, options, selected)
	else do select_box_list_set_options(b.custom, options, selected)
}

select_box_select :: proc(b: ^Select_Box, index: int) {
	if b.native != nil do select_box_native_select(b.native, index)
	else do select_box_list_select(b.custom, index)
}

select_box_set_aria_label :: proc(b: ^Select_Box, label: string) {
	if b.native != nil {
		dom.set_attribute(b.native.control.element, "aria-label", label)
		return
	}
	w_assign(&b.custom.aria_label, label)
	dom.set_attribute(b.custom.control.element, "aria-label", label)
}

select_box_focus :: proc(b: ^Select_Box) {
	el := select_box_get_dom_node(b)
	w_set_tab_index(el, 0)
	dom.focus(el)
}

select_box_blur :: proc(b: ^Select_Box) {
	el := select_box_get_dom_node(b)
	w_set_tab_index(el, -1)
	dom.blur(el)
}

select_box_set_focusable :: proc(b: ^Select_Box, focusable: bool) {
	w_set_tab_index(select_box_get_dom_node(b), 0 if focusable else -1)
}

select_box_set_enabled :: proc(b: ^Select_Box, enabled: bool) {
	w_bool_attr(select_box_get_dom_node(b), "disabled", !enabled)
}

select_box_render :: proc(b: ^Select_Box, container: ^dom.Element) {
	if b.native != nil do select_box_native_render(b.native, container)
	else do select_box_list_render(b.custom, container)
}

// #region The closed box, shared by both. `dom` draws <select> as a plain box, so the text and the arrow are ours.

@(private)
Select_Control :: struct {
	element: ^dom.Element, // retained
	label:   ^dom.Element,
	options: []Select_Option_Item, // owned with their strings
	hover:   Managed_Hover,
	no_hover: bool,
	hover_text: string, // owned
}

@(private)
select_control_init :: proc(c: ^Select_Control, doc: ^dom.Document, options: Select_Box_Options) {
	c.element = dom.node_retain(emmet(doc, "select.monaco-select-box", {"role", "combobox"}, {"aria-haspopup", "listbox"}, {"tabindex", "0"}))
	c.label = append_emmet(c.element, "span.monaco-select-box-label")
	append_emmet(c.element, "span.monaco-select-box-arrow.codicon.codicon-chevron-down", {"aria-hidden", "true"})
	if options.aria_label != "" do dom.set_attribute(c.element, "aria-label", options.aria_label)
	if options.aria_description != "" do dom.set_attribute(c.element, "aria-description", options.aria_description)
	c.no_hover = options.hide_selected_option_hover
}

@(private)
select_control_destroy :: proc(c: ^Select_Control) {
	managed_hover_dispose(&c.hover)
	select_options_destroy(c.options)
	c.options = nil
	w_delete(c.hover_text)
	c.hover_text = ""
	ui_release_node(&c.element)
}

@(private)
select_control_show :: proc(c: ^Select_Control, index: int) {
	text := c.options[index].text if index >= 0 && index < len(c.options) else ""
	dom.set_text_utf8(c.label, text)
	dom.set_attribute(c.element, "aria-valuetext", text)
}

@(private)
select_control_set_title :: proc(c: ^Select_Control, title: string) {
	if c.no_hover do return
	w_assign(&c.hover_text, title)
	if c.hover.data == nil {
		if title != "" do c.hover = w_setup_managed_hover(get_default_hover_delegate(.Mouse), c.element, c.hover_text)
	} else do managed_hover_update(c.hover, c.hover_text)
}

@(private)
select_control_style :: proc(c: ^Select_Control, styles: ^Select_Box_Styles) {
	w_style(c.element, .Background_Color, styles.select_background)
	w_style(c.element, .Color, styles.select_foreground)
	w_style(c.element, .Border_Color, styles.select_border)
}

@(private)
select_control_is_disabled :: proc(c: ^Select_Control) -> bool {return dom.has_attribute(c.element, "disabled")}

@(private)
select_options_clone :: proc(options: []Select_Option_Item) -> []Select_Option_Item {
	out := make([]Select_Option_Item, len(options), ui_heap())
	for o, i in options {
		out[i] = o
		out[i].text = w_clone(o.text)
		out[i].detail = w_clone(o.detail)
		out[i].decorator_right = w_clone(o.decorator_right)
		out[i].description = w_clone(o.description)
	}
	return out
}

@(private)
select_options_destroy :: proc(options: []Select_Option_Item) {
	for o in options {
		w_delete(o.text)
		w_delete(o.detail)
		w_delete(o.decorator_right)
		w_delete(o.description)
	}
	delete(options, ui_heap())
}

@(private)
select_options_equal :: proc(a, b: []Select_Option_Item) -> bool {
	if len(a) != len(b) do return false
	for x, i in a do if x != b[i] do return false
	return true
}

// #endregion

SELECT_BOX_CSS :: `
.monaco-select-box {
	width: 100%;
	cursor: pointer;
	border-radius: var(--vscode-cornerRadius-small);
}

.monaco-select-box-dropdown-container {
	font-size: 13px;
	font-weight: normal;
	text-transform: none;
}


.monaco-action-bar .action-item.select-container {
	cursor: default;
}

.monaco-action-bar .action-item .monaco-select-box {
	cursor: pointer;
	min-width: 100px;
	min-height: 18px;
	padding: 2px 23px 2px 8px;
}

.mac .monaco-action-bar .action-item .monaco-select-box {
	font-size: 11px;
	border-radius: var(--vscode-cornerRadius-small);
	min-height: 24px;
}

/* Not upstream: what the browser draws for <select> */
.monaco-select-box {
	display: inline-flex;
	align-items: center;
	box-sizing: border-box;
	position: relative;
	border: 1px solid transparent;
	padding: 1px 20px 1px 4px;
	user-select: none;
	white-space: nowrap;
}

.monaco-select-box > .monaco-select-box-label {
	flex: 1 1 auto;
	min-width: 0;
	min-height: 1lh;
	overflow: hidden;
	text-overflow: ellipsis;
}

.monaco-select-box > .monaco-select-box-arrow {
	position: absolute;
	right: 4px;
	top: 0;
	bottom: 0;
	display: flex;
	align-items: center;
	font-size: 12px;
	pointer-events: none;
}

.monaco-select-box[disabled] {
	opacity: 0.6;
	cursor: default;
}
`
