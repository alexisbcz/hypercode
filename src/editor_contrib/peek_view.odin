// Ported from vscode/src/vs/editor/contrib/peekView/browser/{peekView.ts,media/peekViewWidget.css} (MIT)
//
// A zone widget with a title bar. Subclassing works like for Zone_Widget: embed `using peek: Peek_View_Widget` as the first field,
// set `peek_methods` (fill_body is required) and, for what belongs to the zone, `methods` after peek_view_widget_init. End it with
// zone_widget_dispose; a `methods.dispose` of yours must call peek_view_widget_dispose_base.
package editor_contrib

import "core:math"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

@(private = "file")
PEEK_VIEW_CSS :: `
.monaco-editor .peekview-widget {
	box-shadow: var(--vscode-shadow-lg);
}

.monaco-editor .peekview-widget .head {
	box-sizing: border-box;
	display: flex;
	justify-content: space-between;
	flex-wrap: nowrap;
}

.monaco-editor .peekview-widget .head .peekview-title {
	display: flex;
	align-items: baseline;
	font-size: 13px;
	margin-left: 20px;
	min-width: 0;
	text-overflow: ellipsis;
	overflow: hidden;
}

.monaco-editor .peekview-widget .head .peekview-title.clickable {
	cursor: pointer;
}

.monaco-editor .peekview-widget .head .peekview-title .dirname:not(:empty) {
	font-size: 0.9em;
	margin-left: 0.5em;
}

.monaco-editor .peekview-widget .head .peekview-title .meta {
	white-space: nowrap;
	overflow: hidden;
	text-overflow: ellipsis;
}

.monaco-editor .peekview-widget .head .peekview-title .dirname {
	overflow: hidden;
	text-overflow: ellipsis;
	white-space: nowrap;
}

.monaco-editor .peekview-widget .head .peekview-title .filename {
	overflow: hidden;
	text-overflow: ellipsis;
	white-space: nowrap;
}

.monaco-editor .peekview-widget .head .peekview-title .meta:not(:empty)::before {
	content: '-';
	padding: 0 0.3em;
}

.monaco-editor .peekview-widget .head .peekview-actions {
	flex: 1;
	text-align: right;
	padding-right: 2px;
}

.monaco-editor .peekview-widget .head .peekview-actions > .monaco-action-bar {
	display: inline-block;
}

.monaco-editor .peekview-widget .head .peekview-actions > .monaco-action-bar,
.monaco-editor .peekview-widget .head .peekview-actions > .monaco-action-bar > .actions-container {
	height: 100%;
}

.monaco-editor .peekview-widget > .body {
	border-top: 1px solid;
	position: relative;
}

.monaco-editor .peekview-widget .head .peekview-title .codicon {
	margin-right: 4px;
	align-self: center;
}

.monaco-editor .peekview-widget .monaco-list .monaco-list-row.focused .codicon {
	color: inherit !important;
}
`

@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("peekViewWidget", PEEK_VIEW_CSS)}

// ---------------------------------------------------------------------------------------------------------------------
// The service: one peek view for each editor

@(private = "file")
Exclusive_Widget :: struct {
	editor:   ^eb.Code_Editor,
	widget:   ^Peek_View_Widget,
	listener: base.Disposable,
}

@(private = "file")
exclusive_widgets: map[^eb.Code_Editor]^Exclusive_Widget

// `IPeekViewService.addExclusiveWidget`: disposes the peek view that the editor showed before.
peek_view_service_add_exclusive_widget :: proc(editor: ^eb.Code_Editor, widget: ^Peek_View_Widget) {
	if exclusive_widgets.allocator.procedure == nil do exclusive_widgets.allocator = lf_heap()
	if existing, ok := exclusive_widgets[editor]; ok {
		delete_key(&exclusive_widgets, editor)
		base.dispose(&existing.listener)
		zone_widget_dispose(existing.widget)
		free(existing, lf_heap())
	}
	x := new(Exclusive_Widget, lf_heap())
	x.editor, x.widget = editor, widget
	x.listener = base.subscribe(&widget.on_did_close, x, proc(data: rawptr, _: ^Peek_View_Widget) {
		x := cast(^Exclusive_Widget)data
		if exclusive_widgets[x.editor] == x do delete_key(&exclusive_widgets, x.editor)
		base.dispose(&x.listener)
		free(x, lf_heap())
	})
	exclusive_widgets[editor] = x
}

@(private = "file")
opened_peek_widgets: map[^eb.Code_Editor]int

// `ObservableCodeEditor.openedPeekWidgets`
peek_view_opened_widget_count :: proc(editor: ^eb.Code_Editor) -> int {return opened_peek_widgets[editor]}

@(private = "file")
count_opened :: proc(editor: ^eb.Code_Editor, delta: int) {
	if opened_peek_widgets.allocator.procedure == nil do opened_peek_widgets.allocator = lf_heap()
	count := opened_peek_widgets[editor] + delta
	if count <= 0 do delete_key(&opened_peek_widgets, editor)
	else do opened_peek_widgets[editor] = count
}

// ---------------------------------------------------------------------------------------------------------------------
// Context

PEEK_CONTEXT_IN_PEEK_EDITOR := platform.Raw_Context_Key {
	key           = "inReferenceSearchEditor",
	default_value = true,
	description   = "Whether the current code editor is embedded inside peek",
}

peek_context_not_in_peek_editor :: proc() -> ^platform.Context_Key_Expression {
	return platform.raw_context_key_to_negated(PEEK_CONTEXT_IN_PEEK_EDITOR)
}

@(private = "file")
Peek_Context_Controller :: struct {
	editor: ^eb.Code_Editor,
	timer:  base.Timer,
}

@(private = "file")
peek_context_controller_create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Peek_Context_Controller, lf_heap())
	c.editor = editor
	// An embedded editor learns about its parent right after its creation, which creates this contribution
	c.timer = base.set_timeout(0, c, proc(data: rawptr) {
		c := cast(^Peek_Context_Controller)data
		c.timer = {}
		if eb.embedded_code_editor_get_parent_editor(c.editor) == nil do return
		platform.raw_context_key_bind_to(PEEK_CONTEXT_IN_PEEK_EDITOR, c.editor.context_key_service)
	})
	return {
		data = c,
		dispose = proc(data: rawptr) {
			base.clear_timeout((cast(^Peek_Context_Controller)data).timer)
			free(data, lf_heap())
		},
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// The widget

Peek_View_Styles :: struct {
	using zone_styles:       Zone_Widget_Styles,
	header_background_color: Zone_Widget_Color,
	primary_heading_color:   Zone_Widget_Color,
	secondary_heading_color: Zone_Widget_Color,
}

Peek_View_Options :: struct {
	using zone_options:      Zone_Widget_Options,
	header_background_color: Zone_Widget_Color, // default white
	primary_heading_color:   Zone_Widget_Color, // default #333333
	secondary_heading_color: Zone_Widget_Color, // default #6c6c6cb3
	support_on_title_click:  bool, // see Peek_View_Methods.on_title_click
}

// What subclasses override. nil: the behaviour of the base class.
Peek_View_Methods :: struct {
	fill_head:              proc(w: ^Peek_View_Widget, container: ^dom.Element), // default peek_view_widget_fill_head_base
	fill_title_icon:        proc(w: ^Peek_View_Widget, container: ^dom.Element),
	get_action_bar_options: proc(w: ^Peek_View_Widget) -> ui.Action_Bar_Options, // start from peek_view_widget_get_action_bar_options_base
	on_title_click:         proc(w: ^Peek_View_Widget, e: ^ui.Standard_Mouse_Event),
	fill_body:              proc(w: ^Peek_View_Widget, container: ^dom.Element), // required
	do_layout_head:         proc(w: ^Peek_View_Widget, height, width: f64),
	do_layout_body:         proc(w: ^Peek_View_Widget, height, width: f64), // calls peek_view_widget_do_layout_body_base
}

Peek_View_Widget :: struct {
	using zone:        Zone_Widget,
	peek_methods:      Peek_View_Methods,
	services:          ^platform.Services,
	peek_options:      Peek_View_Options, // zone_options is unused: see `options`
	on_did_close:      base.Emitter(^Peek_View_Widget), // the widget is disposed, but its memory is still valid during the event
	head_element:      ^dom.Element,
	title_element:     ^dom.Element,
	primary_heading:   ^dom.Element,
	secondary_heading: ^dom.Element,
	meta_heading:      ^dom.Element,
	action_bar:        ^ui.Action_Bar,
	body_element:      ^dom.Element,
	is_peek_disposed:  bool,
}

// `peek_methods` must be set already. Call zone_widget_create afterwards.
peek_view_widget_init :: proc(w: ^Peek_View_Widget, services: ^platform.Services, editor: ^eb.Code_Editor, options := Peek_View_Options{}) {
	w.services = services
	w.peek_options = options
	o := &w.peek_options
	if o.header_background_color == nil do o.header_background_color = base.COLOR_WHITE
	if o.primary_heading_color == nil do o.primary_heading_color = "#333333"
	if o.secondary_heading_color == nil do o.secondary_heading_color = "#6c6c6cb3"
	w.on_did_close = {}

	m := &w.methods
	if m.dispose == nil do m.dispose = peek_view_widget_dispose_base
	if m.fill_container == nil do m.fill_container = peek_view_widget_fill_container_base
	if m.apply_styles == nil do m.apply_styles = peek_view_widget_apply_styles_base
	if m.do_layout == nil do m.do_layout = peek_view_widget_do_layout_base
	zone_widget_init(w, editor, options.zone_options)
	count_opened(editor, 1)
}

peek_view_widget_dispose_base :: proc(zone: ^Zone_Widget) {
	w := cast(^Peek_View_Widget)zone
	if w.is_peek_disposed do return
	w.is_peek_disposed = true // prevent consumers who dispose on on_did_close from looping
	editor := w.editor
	zone_widget_dispose_base(w)
	w.head_element, w.title_element, w.primary_heading, w.secondary_heading, w.meta_heading, w.body_element = nil, nil, nil, nil, nil, nil
	w.action_bar = nil
	base.fire(&w.on_did_close, w)
	base.emitter_destroy(&w.on_did_close)
	count_opened(editor, -1)
}

peek_view_widget_style :: proc(w: ^Peek_View_Widget, styles: Peek_View_Styles) {
	o := &w.peek_options
	if styles.header_background_color != nil do o.header_background_color = styles.header_background_color
	if styles.primary_heading_color != nil do o.primary_heading_color = styles.primary_heading_color
	if styles.secondary_heading_color != nil do o.secondary_heading_color = styles.secondary_heading_color
	zone_widget_style(w, styles.zone_styles)
}

peek_view_widget_apply_styles_base :: proc(zone: ^Zone_Widget) {
	w := cast(^Peek_View_Widget)zone
	zone_widget_apply_styles_base(w)
	set :: proc(element: ^dom.Element, prop: dom.Prop, color: Zone_Widget_Color) {
		if css := zone_widget_color_css(color); element != nil && css != "" do dom.style_set(element, prop, css)
	}
	set(w.head_element, .Background_Color, w.peek_options.header_background_color)
	set(w.primary_heading, .Color, w.peek_options.primary_heading_color)
	set(w.secondary_heading, .Color, w.peek_options.secondary_heading_color)
	set(w.body_element, .Border_Top_Color, w.options.frame_color)
}

peek_view_widget_fill_container_base :: proc(zone: ^Zone_Widget, container: ^dom.Element) {
	w := cast(^Peek_View_Widget)zone
	zone_widget_set_css_class(w, "peekview-widget")
	w.head_element = dom.append_child(container, ui.emmet(container.doc, ".head"))
	w.body_element = dom.append_child(container, ui.emmet(container.doc, ".body"))
	if w.peek_methods.fill_head != nil do w.peek_methods.fill_head(w, w.head_element)
	else do peek_view_widget_fill_head_base(w, w.head_element)
	w.peek_methods.fill_body(w, w.body_element)
}

peek_view_widget_fill_head_base :: proc(w: ^Peek_View_Widget, container: ^dom.Element, no_close_action := false) {
	doc := container.doc
	w.title_element = dom.append_child(w.head_element, ui.emmet(doc, ".peekview-title"))
	if w.peek_options.support_on_title_click {
		dom.add_class(w.title_element, "clickable")
		base.store_add(&w.disposables, ui.add_standard_disposable_listener(w.title_element, .Click, w, proc(data: rawptr, e: ^ui.Standard_Mouse_Event) {
			w := cast(^Peek_View_Widget)data
			if w.peek_methods.on_title_click != nil do w.peek_methods.on_title_click(w, e)
		}))
	}
	if w.peek_methods.fill_title_icon != nil do w.peek_methods.fill_title_icon(w, w.title_element)
	w.primary_heading = dom.append_child(w.title_element, ui.emmet(doc, "span.filename"))
	w.secondary_heading = dom.append_child(w.title_element, ui.emmet(doc, "span.dirname"))
	w.meta_heading = dom.append_child(w.title_element, ui.emmet(doc, "span.meta"))

	actions_container := dom.append_child(w.head_element, ui.emmet(doc, ".peekview-actions"))
	options := w.peek_methods.get_action_bar_options(w) if w.peek_methods.get_action_bar_options != nil else peek_view_widget_get_action_bar_options_base(w)
	w.action_bar = ui.action_bar_create(actions_container, options)

	if !no_close_action {
		close := base.action_create("peekview.close", "Close", base.theme_icon_as_class_name(base.CODICON_CLOSE, context.temp_allocator), true, w,
			proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
				zone_widget_dispose(cast(^Peek_View_Widget)data)
				return nil
			})
		base.store_add(&w.disposables, base.to_disposable(close, proc(data: rawptr) {base.action_destroy(cast(^base.Action)data)}))
		ui.action_bar_push_one(w.action_bar, close, {label = false, icon = true})
	}
	base.store_add(&w.disposables, base.to_disposable(w.action_bar, proc(data: rawptr) {ui.action_bar_destroy(cast(^ui.Action_Bar)data)}))
}

peek_view_widget_get_action_bar_options_base :: proc(w: ^Peek_View_Widget) -> ui.Action_Bar_Options {
	return {
		orientation = .Horizontal,
		action_view_item_provider = {
			data = w,
			create = proc(data: rawptr, action: ^base.Action, options: ui.Action_View_Item_Options) -> ^ui.Base_Action_View_Item {
				w := cast(^Peek_View_Widget)data
				return pui.create_action_view_item(action, w.dom_node.doc, w.services, {
					draggable = options.draggable,
					keybinding = options.keybinding,
					hover_delegate = options.hover_delegate,
					keybinding_not_rendered_with_label = options.keybinding_not_rendered_with_label,
				})
			},
		},
	}
}

peek_view_widget_set_title :: proc(w: ^Peek_View_Widget, primary_heading: string, secondary_heading := "") {
	if w.primary_heading == nil || w.secondary_heading == nil do return
	dom.set_text_utf8(w.primary_heading, primary_heading)
	dom.set_attribute(w.primary_heading, "title", primary_heading)
	if secondary_heading != "" do dom.set_text_utf8(w.secondary_heading, secondary_heading)
	else do dom.clear_children(w.secondary_heading)
}

peek_view_widget_set_meta_title :: proc(w: ^Peek_View_Widget, value: string) {
	if w.meta_heading == nil do return
	if value != "" {
		dom.set_text_utf8(w.meta_heading, value)
		ui.dom_show(w.meta_heading)
	} else {
		ui.dom_hide(w.meta_heading)
	}
}

peek_view_widget_do_layout_base :: proc(zone: ^Zone_Widget, height, width: f64) {
	w := cast(^Peek_View_Widget)zone
	if !w.is_showing && height < 0 {
		// Looks like the view zone got folded away!
		zone_widget_dispose(w)
		return
	}
	head_height := math.ceil(eb.code_editor_get_options(w.editor).line_height * 1.2)
	body_height := math.floor(height - (head_height + 1 /* the border-top width */) + 0.5)

	if w.peek_methods.do_layout_head != nil do w.peek_methods.do_layout_head(w, head_height, width)
	else do peek_view_widget_do_layout_head_base(w, head_height, width)
	if w.peek_methods.do_layout_body != nil do w.peek_methods.do_layout_body(w, body_height, width)
	else do peek_view_widget_do_layout_body_base(w, body_height, width)
}

peek_view_widget_do_layout_head_base :: proc(w: ^Peek_View_Widget, height, width: f64) {
	if w.head_element == nil do return
	dom.style_set_px(w.head_element, .Height, height)
	dom.style_set_px(w.head_element, .Line_Height, height)
}

peek_view_widget_do_layout_body_base :: proc(w: ^Peek_View_Widget, height, width: f64) {
	if w.body_element != nil do dom.style_set_px(w.body_element, .Height, height)
}

// ---------------------------------------------------------------------------------------------------------------------
// Colors

PEEK_VIEW_TITLE_BACKGROUND :: "peekViewTitle.background"
PEEK_VIEW_TITLE_FOREGROUND :: "peekViewTitleLabel.foreground"
PEEK_VIEW_TITLE_INFO_FOREGROUND :: "peekViewTitleDescription.foreground"
PEEK_VIEW_BORDER :: "peekView.border"
PEEK_VIEW_RESULTS_BACKGROUND :: "peekViewResult.background"
PEEK_VIEW_RESULTS_MATCH_FOREGROUND :: "peekViewResult.lineForeground"
PEEK_VIEW_RESULTS_FILE_FOREGROUND :: "peekViewResult.fileForeground"
PEEK_VIEW_RESULTS_SELECTION_BACKGROUND :: "peekViewResult.selectionBackground"
PEEK_VIEW_RESULTS_SELECTION_FOREGROUND :: "peekViewResult.selectionForeground"
PEEK_VIEW_EDITOR_BACKGROUND :: "peekViewEditor.background"
PEEK_VIEW_EDITOR_GUTTER_BACKGROUND :: "peekViewEditorGutter.background"
PEEK_VIEW_EDITOR_STICKY_SCROLL_BACKGROUND :: "peekViewEditorStickyScroll.background"
PEEK_VIEW_EDITOR_STICKY_SCROLL_GUTTER_BACKGROUND :: "peekViewEditorStickyScrollGutter.background"
PEEK_VIEW_RESULTS_MATCH_HIGHLIGHT :: "peekViewResult.matchHighlightBackground"
PEEK_VIEW_EDITOR_MATCH_HIGHLIGHT :: "peekViewEditor.matchHighlightBackground"
PEEK_VIEW_EDITOR_MATCH_HIGHLIGHT_BORDER :: "peekViewEditor.matchHighlightBorder"

register_peek_view :: proc() {
	color :: proc(id: string, dark, light, hc_dark, hc_light: platform.Color_Value, description: string) {
		platform.register_color(id, platform.Color_Defaults{.Dark = dark, .Light = light, .High_Contrast_Dark = hc_dark, .High_Contrast_Light = hc_light}, description)
	}
	white, black := base.COLOR_WHITE, base.COLOR_BLACK
	foreground :: platform.EDITOR_FOREGROUND

	platform.register_raw_context_keys(&PEEK_CONTEXT_IN_PEEK_EDITOR)
	// eager because it needs to define a context key
	eb.register_editor_contribution("editor.contrib.referenceController", peek_context_controller_create, .Eager)

	color(PEEK_VIEW_TITLE_BACKGROUND, "#252526", "#F3F3F3", black, white, "Background color of the peek view title area.")
	color(PEEK_VIEW_TITLE_FOREGROUND, white, black, white, foreground, "Color of the peek view title.")
	color(PEEK_VIEW_TITLE_INFO_FOREGROUND, "#ccccccb3", "#616161", "#FFFFFF99", "#292929", "Color of the peek view title info.")
	color(PEEK_VIEW_BORDER, platform.EDITOR_INFO_FOREGROUND, platform.EDITOR_INFO_FOREGROUND, platform.CONTRAST_BORDER, platform.CONTRAST_BORDER, "Color of the peek view borders and arrow.")

	color(PEEK_VIEW_RESULTS_BACKGROUND, "#252526", "#F3F3F3", black, white, "Background color of the peek view result list.")
	color(PEEK_VIEW_RESULTS_MATCH_FOREGROUND, "#bbbbbb", "#646465", white, foreground, "Foreground color for line nodes in the peek view result list.")
	color(PEEK_VIEW_RESULTS_FILE_FOREGROUND, white, "#1E1E1E", white, foreground, "Foreground color for file nodes in the peek view result list.")
	color(PEEK_VIEW_RESULTS_SELECTION_BACKGROUND, "#3399ff33", "#3399ff33", nil, nil, "Background color of the selected entry in the peek view result list.")
	color(PEEK_VIEW_RESULTS_SELECTION_FOREGROUND, white, "#6C6C6C", white, foreground, "Foreground color of the selected entry in the peek view result list.")
	color(PEEK_VIEW_EDITOR_BACKGROUND, "#001F33", "#F2F8FC", black, white, "Background color of the peek view editor.")
	platform.register_color(PEEK_VIEW_EDITOR_GUTTER_BACKGROUND, PEEK_VIEW_EDITOR_BACKGROUND, "Background color of the gutter in the peek view editor.")
	platform.register_color(PEEK_VIEW_EDITOR_STICKY_SCROLL_BACKGROUND, PEEK_VIEW_EDITOR_BACKGROUND, "Background color of sticky scroll in the peek view editor.")
	platform.register_color(PEEK_VIEW_EDITOR_STICKY_SCROLL_GUTTER_BACKGROUND, PEEK_VIEW_EDITOR_BACKGROUND, "Background color of the gutter part of sticky scroll in the peek view editor.")

	color(PEEK_VIEW_RESULTS_MATCH_HIGHLIGHT, "#ea5c004d", "#ea5c004d", nil, nil, "Match highlight color in the peek view result list.")
	color(PEEK_VIEW_EDITOR_MATCH_HIGHLIGHT, "#ff8f0099", "#f5d802de", nil, nil, "Match highlight color in the peek view editor.")
	color(PEEK_VIEW_EDITOR_MATCH_HIGHLIGHT_BORDER, nil, nil, platform.ACTIVE_CONTRAST_BORDER, platform.ACTIVE_CONTRAST_BORDER, "Match highlight border in the peek view editor.")
}
