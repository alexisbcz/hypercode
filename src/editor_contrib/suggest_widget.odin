// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggestWidget.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strconv"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

EDITOR_SUGGEST_WIDGET_BACKGROUND :: "editorSuggestWidget.background"
EDITOR_SUGGEST_WIDGET_BORDER :: "editorSuggestWidget.border"
EDITOR_SUGGEST_WIDGET_FOREGROUND :: "editorSuggestWidget.foreground"
EDITOR_SUGGEST_WIDGET_SELECTED_FOREGROUND :: "editorSuggestWidget.selectedForeground"
EDITOR_SUGGEST_WIDGET_SELECTED_ICON_FOREGROUND :: "editorSuggestWidget.selectedIconForeground"
EDITOR_SUGGEST_WIDGET_SELECTED_BACKGROUND :: "editorSuggestWidget.selectedBackground"
EDITOR_SUGGEST_WIDGET_FOCUS_OUTLINE :: "editorSuggestWidget.focusOutline"
EDITOR_SUGGEST_WIDGET_HIGHLIGHT_FOREGROUND :: "editorSuggestWidget.highlightForeground"
EDITOR_SUGGEST_WIDGET_FOCUS_HIGHLIGHT_FOREGROUND :: "editorSuggestWidget.focusHighlightForeground"
EDITOR_SUGGEST_WIDGET_STATUS_FOREGROUND :: "editorSuggestWidgetStatus.foreground"

// Called by register_suggest.
@(private)
suggest_widget_register_colors :: proc() {
	color := platform.register_color
	Defaults :: platform.Color_Defaults
	color(EDITOR_SUGGEST_WIDGET_BACKGROUND, platform.EDITOR_WIDGET_BACKGROUND, "Background color of the suggest widget.")
	color(EDITOR_SUGGEST_WIDGET_BORDER, platform.EDITOR_WIDGET_BORDER, "Border color of the suggest widget.")
	color(EDITOR_SUGGEST_WIDGET_FOREGROUND, platform.EDITOR_FOREGROUND, "Foreground color of the suggest widget.")
	color(EDITOR_SUGGEST_WIDGET_SELECTED_FOREGROUND, Defaults{
		.Dark = platform.QUICK_INPUT_LIST_FOCUS_FOREGROUND, .Light = platform.QUICK_INPUT_LIST_FOCUS_FOREGROUND,
		.High_Contrast_Dark = EDITOR_SUGGEST_WIDGET_BACKGROUND, .High_Contrast_Light = EDITOR_SUGGEST_WIDGET_BACKGROUND,
	}, "Foreground color of the selected entry in the suggest widget.")
	color(EDITOR_SUGGEST_WIDGET_SELECTED_ICON_FOREGROUND, Defaults{
		.Dark = platform.QUICK_INPUT_LIST_FOCUS_ICON_FOREGROUND, .Light = platform.QUICK_INPUT_LIST_FOCUS_ICON_FOREGROUND,
		.High_Contrast_Dark = EDITOR_SUGGEST_WIDGET_BACKGROUND, .High_Contrast_Light = EDITOR_SUGGEST_WIDGET_BACKGROUND,
	}, "Icon foreground color of the selected entry in the suggest widget.")
	color(EDITOR_SUGGEST_WIDGET_SELECTED_BACKGROUND, Defaults{
		.Dark = platform.QUICK_INPUT_LIST_FOCUS_BACKGROUND, .Light = platform.QUICK_INPUT_LIST_FOCUS_BACKGROUND,
		.High_Contrast_Dark = EDITOR_SUGGEST_WIDGET_FOREGROUND, .High_Contrast_Light = EDITOR_SUGGEST_WIDGET_FOREGROUND,
	}, "Background color of the selected entry in the suggest widget.")
	color(EDITOR_SUGGEST_WIDGET_FOCUS_OUTLINE, platform.ACTIVE_CONTRAST_BORDER, "Outline color of the focused (keyboard-navigated) entry in the suggest widget.")
	color(EDITOR_SUGGEST_WIDGET_HIGHLIGHT_FOREGROUND, platform.LIST_HIGHLIGHT_FOREGROUND, "Color of the match highlights in the suggest widget.")
	// The focused row inherits its background from Quick Input unless the theme overrides it, so match highlights must follow the same source.
	focus_highlight := platform.color_value_if_defined_then_else(
		EDITOR_SUGGEST_WIDGET_SELECTED_BACKGROUND, platform.LIST_FOCUS_HIGHLIGHT_FOREGROUND, platform.QUICK_INPUT_LIST_FOCUS_HIGHLIGHT_FOREGROUND,
	)
	color(EDITOR_SUGGEST_WIDGET_FOCUS_HIGHLIGHT_FOREGROUND, Defaults{
		.Dark = focus_highlight, .Light = focus_highlight,
		.High_Contrast_Dark = EDITOR_SUGGEST_WIDGET_SELECTED_FOREGROUND, .High_Contrast_Light = EDITOR_SUGGEST_WIDGET_SELECTED_FOREGROUND,
	}, "Color of the match highlights in the suggest widget when an item is focused.")
	color(EDITOR_SUGGEST_WIDGET_STATUS_FOREGROUND, platform.color_value_transparent(EDITOR_SUGGEST_WIDGET_FOREGROUND, .5), "Foreground color of the suggest widget status.")
}

// Borrowed; see suggest_item_retain and completion_model_retain.
Selected_Suggestion :: struct {
	item:  ^Suggest_Item,
	index: int,
	model: ^Completion_Model,
}

@(private = "file")
State :: enum u8 {
	Hidden,
	Loading,
	Empty,
	Open,
	Frozen,
	Details,
}

@(private = "file")
Resize_State :: struct {
	persisted_size: Maybe(ui.Dimension),
	current_size:   ui.Dimension,
	persist_height: bool,
	persist_width:  bool,
}

@(private = "file")
Capped_Height :: struct {
	wanted, capped: f64,
}

// Resolves the focused suggestion.
@(private = "file")
Details_Request :: struct {
	widget:  ^Suggest_Widget,
	item:    ^Suggest_Item, // retained
	index:   int,
	token:   ^base.Cancellation_Token_Source,
	promise: ^base.Promise(struct{}),
	waiting: base.Disposable,
	loading: base.Timer,
}

Suggest_Widget_Layout_Info :: struct {
	item_height:                      f64,
	status_bar_height:                f64,
	border_width:                     f64,
	border_height:                    f64,
	typical_halfwidth_character_width: f64,
	vertical_padding:                 f64,
	horizontal_padding:               f64,
	default_size:                     ui.Dimension,
}

Suggest_Widget :: struct {
	editor:                 ^eb.Code_Editor,
	storage:                ^platform.Storage_Service,
	storage_key:            string, // of the size; owned

	state:                  State,
	is_auto:                bool,
	loading_timeout:        base.Timer,
	pending_layout:         base.Disposable,
	pending_show_details:   base.Disposable,
	show_details_loading:   bool, // for pending_show_details
	show_details_focused:   bool,
	details_request:        ^Details_Request,
	focused_item:           ^Suggest_Item, // retained
	ignore_focus_events:    bool,
	completion_model:       ^Completion_Model, // retained
	list_model:             ^Completion_Model, // retained; has the items of the list
	capped_height:          Maybe(Capped_Height),
	is_force_rendering_above: bool,
	explain_mode:           bool,
	fit_content_width:      Maybe(f64), // of completion_model
	resize_state:           Maybe(Resize_State),

	element:                ^ui.Resizable_Element,
	message_element:        ^dom.Element,
	list_element:           ^dom.Element,
	renderer:               ^Suggest_Item_Renderer,
	list:                   ^ui.List,
	status:                 ^Suggest_Widget_Status,
	details_widget:         ^Suggest_Details_Widget,
	details:                ^Suggest_Details_Overlay,
	details_focus_tracker:  ui.Focus_Tracker,

	// SuggestContentWidget
	content_widget:         eb.Content_Widget,
	content_position:       Maybe(ec.Position),
	content_preference:     [1]eb.Content_Widget_Position_Preference,
	has_content_preference: bool,
	preference_locked:      bool,
	content_added:          bool,
	content_hidden:         bool,

	ctx_visible:            platform.Context_Key,
	ctx_details_visible:    platform.Context_Key,
	ctx_multiple:           platform.Context_Key,
	ctx_has_focused:        platform.Context_Key,
	ctx_details_focused:    platform.Context_Key,

	show_timeout:           base.Timeout_Timer,
	disposables:            base.Disposable_Store,

	on_did_select:          base.Pauseable_Emitter(Selected_Suggestion),
	on_did_focus:           base.Pauseable_Emitter(Selected_Suggestion),
	on_did_hide:            base.Emitter(struct{}),
	on_did_show:            base.Emitter(struct{}),
	on_details_key_down:    base.Emitter(^ui.Standard_Keyboard_Event),
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// ---------------------------------------------------------------------------------------------------------------------
// The size that the user gave the widget

@(private = "file")
restore_size :: proc(w: ^Suggest_Widget) -> Maybe(ui.Dimension) {
	value := platform.storage_service_get_object(w.storage, w.storage_key, .Profile, heap())
	defer base.js_value_destroy(value, heap())
	object, is_object := value.(^base.Js_Object)
	if !is_object do return nil
	width, has_width := base.js_object_get(object, "width").(f64)
	height, has_height := base.js_object_get(object, "height").(f64)
	if !has_width || !has_height do return nil
	return ui.Dimension{width, height}
}

@(private = "file")
store_size :: proc(w: ^Suggest_Widget, size: ui.Dimension) {
	object := base.js_object_create(context.temp_allocator)
	base.js_object_set(object, "width", size.width)
	base.js_object_set(object, "height", size.height)
	platform.storage_service_store(w.storage, w.storage_key, object, .Profile, .Machine)
}

suggest_widget_reset_persisted_size :: proc(w: ^Suggest_Widget) {
	platform.storage_service_remove(w.storage, w.storage_key, .Profile)
}

// ---------------------------------------------------------------------------------------------------------------------

suggest_widget_create :: proc(editor: ^eb.Code_Editor) -> ^Suggest_Widget {
	w := new(Suggest_Widget, heap())
	w.editor = editor
	w.storage = editor.services.storage
	w.storage_key = fmt.aprintf(
		"suggestWidget.size/%s/%v",
		eb.code_editor_get_editor_type(editor),
		eb.embedded_code_editor_get_parent_editor(editor) != nil,
		allocator = heap(),
	)
	w.disposables.items.allocator = heap()
	w.on_did_select.event_queue.allocator = heap()
	w.on_did_focus.event_queue.allocator = heap()
	add :: proc(w: ^Suggest_Widget, d: base.Disposable) {base.store_add(&w.disposables, d)}

	w.element = ui.resizable_element_create(editor.dom_element.doc)
	node := w.element.dom_node
	dom.add_class(node, "editor-widget")
	dom.add_class(node, "suggest-widget")

	w.content_widget = {
		data = w,
		allow_editor_overflow = true,
		get_id = proc(_: rawptr) -> string {return "editor.widget.suggestWidget"},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (cast(^Suggest_Widget)data).element.dom_node},
		get_position = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			w := cast(^Suggest_Widget)data
			if w.content_hidden || w.content_position == nil || !w.has_content_preference do return nil
			return eb.Content_Widget_Position{position = w.content_position, preference = w.content_preference[:]}
		},
		before_render = proc(data: rawptr) -> Maybe(ec.Dimension) {
			w := cast(^Suggest_Widget)data
			info := suggest_widget_get_layout_info(w)
			return ec.Dimension{
				width  = w.element.size.width + 2 * info.border_width + info.horizontal_padding,
				height = w.element.size.height + 2 * info.border_width,
			}
		},
		after_render = after_render,
	}

	add(w, base.subscribe(&w.element.on_did_will_resize, w, proc(data: rawptr, _: struct{}) {
		w := cast(^Suggest_Widget)data
		w.preference_locked = true
		w.resize_state = Resize_State{persisted_size = restore_size(w), current_size = w.element.size}
	}))
	add(w, base.subscribe(&w.element.on_did_resize, w, on_did_resize))

	w.message_element = ui.append_emmet(node, ".message")
	w.list_element = ui.append_emmet(node, ".tree")

	w.details_widget = suggest_details_widget_create(editor)
	add(w, base.subscribe(&w.details_widget.on_did_close, w, proc(data: rawptr, _: struct{}) {
		suggest_widget_toggle_details(cast(^Suggest_Widget)data)
	}))
	w.details = suggest_details_overlay_create(w.details_widget, editor)

	w.renderer = suggest_item_renderer_create(editor)
	add(w, base.subscribe(&w.renderer.on_did_toggle_details, w, proc(data: rawptr, _: struct{}) {
		suggest_widget_toggle_details(cast(^Suggest_Widget)data)
	}))

	options := ui.List_Options{
		multiple_selection_support = false,
		accessibility_provider = ui.List_Accessibility_Provider{
			view = {data = w, get_role = proc(_: rawptr, _: rawptr) -> string {return "listitem" if ODIN_OS == .Windows else "option"}},
			get_widget_aria_label = proc(_: rawptr) -> ui.List_Aria_Label {return "Suggest"},
			get_widget_role = proc(_: rawptr) -> string {return "listbox"},
			get_aria_label = get_aria_label,
		},
	}
	options.always_consume_mouse_wheel = true
	options.use_shadows = false
	options.mouse_support = false
	w.list = ui.list_create("SuggestWidget", w.list_element, {
		data = w,
		get_height = proc(data: rawptr, _: rawptr) -> f64 {return suggest_widget_get_layout_info(cast(^Suggest_Widget)data).item_height},
		get_template_id = proc(_: rawptr, _: rawptr) -> string {return "suggestion"},
	}, {suggest_item_renderer_list_renderer(w.renderer)}, options)
	styles := pui.DEFAULT_LIST_STYLES
	styles.list_inactive_focus_background = "var(--vscode-editorSuggestWidget-selectedBackground)"
	styles.list_inactive_focus_outline = "var(--vscode-editorSuggestWidget-focusOutline)"
	ui.list_style(w.list, styles)

	w.status = suggest_widget_status_create(node, SUGGEST_WIDGET_STATUSBAR_MENU, editor.services, editor.context_key_service)
	apply_option_classes(w)

	add(w, base.subscribe(&w.list.view.on_mouse_down, w, proc(data: rawptr, e: ui.List_Mouse_Event) {
		if e.element == nil || e.index < 0 do return
		// prevent stealing browser focus from the editor
		dom.prevent_default(e.browser_event)
		dom.stop_propagation(e.browser_event)
		select(cast(^Suggest_Widget)data, cast(^Suggest_Item)e.element, e.index)
	}))
	add(w, base.subscribe(&w.list.on_did_change_selection, w, proc(data: rawptr, e: ui.List_Event) {
		if len(e.elements) > 0 do select(cast(^Suggest_Widget)data, cast(^Suggest_Item)e.elements[0], e.indexes[0])
	}))
	add(w, base.subscribe(&w.list.on_did_change_focus, w, on_list_focus))
	add(w, base.subscribe(&editor.on_did_change_cursor_selection, w, proc(data: rawptr, _: ec.Cursor_Selection_Changed_Event) {
		w := cast(^Suggest_Widget)data
		if w.state != .Hidden do layout_content(w)
	}))
	add(w, base.subscribe(&editor.on_did_change_configuration, w, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		w := cast(^Suggest_Widget)data
		if e.values[.Suggest] do apply_option_classes(w)
		if w.completion_model != nil && (e.values[.Font_Info] || e.values[.Suggest_Font_Size] || e.values[.Suggest_Line_Height]) do show_items(w)
	}))

	keys := editor.context_key_service
	w.ctx_visible = platform.raw_context_key_bind_to(platform.suggest_widget_visible, keys)
	w.ctx_details_visible = platform.raw_context_key_bind_to(SUGGEST_DETAILS_VISIBLE, keys)
	w.ctx_multiple = platform.raw_context_key_bind_to(SUGGEST_MULTIPLE_SUGGESTIONS, keys)
	w.ctx_has_focused = platform.raw_context_key_bind_to(SUGGEST_HAS_FOCUSED_SUGGESTION, keys)
	w.ctx_details_focused = platform.raw_context_key_bind_to(SUGGEST_DETAILS_FOCUSED, keys)

	ui.focus_tracker_init(&w.details_focus_tracker, w.details_widget.dom_node)
	add(w, base.subscribe(&w.details_focus_tracker.on_did_focus, w, proc(data: rawptr, _: struct{}) {
		platform.context_key_set((cast(^Suggest_Widget)data).ctx_details_focused, true)
	}))
	add(w, base.subscribe(&w.details_focus_tracker.on_did_blur, w, proc(data: rawptr, _: struct{}) {
		platform.context_key_set((cast(^Suggest_Widget)data).ctx_details_focused, false)
	}))
	add(w, ui.add_standard_disposable_key_listener(w.details_widget.dom_node, .Key_Down, w, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		base.fire(&(cast(^Suggest_Widget)data).on_details_key_down, e)
	}))

	add(w, base.subscribe(&editor.on_mouse_down, w, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		w := cast(^Suggest_Widget)data
		if e.target.element == nil do return
		// Clicking inside details
		if dom.contains(w.details_widget.dom_node, e.target.element) do dom.focus(w.details_widget.dom_node)
		// Clicking outside details and inside suggest
		else if dom.contains(w.element.dom_node, e.target.element) do eb.code_editor_focus(w.editor)
	}))
	return w
}

suggest_widget_destroy :: proc(w: ^Suggest_Widget) {
	cancel_details_request(w)
	base.clear_timeout(w.loading_timeout)
	base.dispose(&w.pending_layout)
	base.dispose(&w.pending_show_details)
	base.timeout_timer_destroy(&w.show_timeout)
	base.store_destroy(&w.disposables)
	ui.focus_tracker_destroy(&w.details_focus_tracker)
	suggest_details_overlay_destroy(w.details)
	suggest_details_widget_destroy(w.details_widget)
	ui.list_destroy(w.list)
	suggest_item_renderer_destroy(w.renderer)
	suggest_widget_status_destroy(w.status)
	if w.content_added do eb.code_editor_remove_content_widget(w.editor, &w.content_widget)
	ui.resizable_element_destroy(w.element)
	base.pauseable_emitter_destroy(&w.on_did_select)
	base.pauseable_emitter_destroy(&w.on_did_focus)
	base.emitter_destroy(&w.on_did_hide)
	base.emitter_destroy(&w.on_did_show)
	base.emitter_destroy(&w.on_details_key_down)
	set_focused_item(w, nil)
	set_completion_model(w, nil)
	completion_model_release(w.list_model)
	delete(w.storage_key, heap())
	free(w, heap())
}

@(private = "file")
apply_option_classes :: proc(w: ^Suggest_Widget) {
	options := &eb.code_editor_get_options(w.editor).suggest
	dom.toggle_class(w.element.dom_node, "with-status-bar", options.show_status_bar)
	dom.toggle_class(w.element.dom_node, "no-icons", !options.show_icons)
	dom.toggle_class(w.element.dom_node, "fit-width-to-details", options.fit_width_to_details)
}

@(private = "file")
get_aria_label :: proc(data: rawptr, element: rawptr) -> ui.List_Aria_Label {
	w, item := cast(^Suggest_Widget)data, cast(^Suggest_Item)element
	utf8 :: proc(s: string16) -> string {return base.utf16_to_string(s, context.temp_allocator)}
	label := utf8(item.text_label)
	kind := ec.completion_item_kind_to_label(item.completion.kind)
	detail, description := utf8(item.completion.label.detail), utf8(item.completion.label.description)
	switch {
	case detail != "" && description != "": label = fmt.tprintf("%s %s, %s, %s", label, detail, description, kind)
	case detail != "": label = fmt.tprintf("%s %s, %s", label, detail, kind)
	case description != "": label = fmt.tprintf("%s, %s, %s", label, description, kind)
	case: label = fmt.tprintf("%s, %s", label, kind)
	}
	if !item.is_resolved || !is_details_visible(w) do return label

	docs := ""
	switch d in item.completion.documentation {
	case string: docs = d
	case base.Markdown_String: docs = d.value
	}
	return fmt.tprintf("%s, docs: %s%s", label, item.completion.detail, docs)
}

// ---------------------------------------------------------------------------------------------------------------------
// Models and items

@(private = "file")
set_completion_model :: proc(w: ^Suggest_Widget, model: ^Completion_Model) {
	if w.completion_model == model do return
	old := w.completion_model
	w.completion_model = completion_model_retain(model)
	w.fit_content_width = nil
	completion_model_release(old)
}

@(private = "file")
set_focused_item :: proc(w: ^Suggest_Widget, item: ^Suggest_Item) {
	old := w.focused_item
	w.focused_item = item
	if item != nil do suggest_item_retain(item)
	if old != nil do suggest_item_release(old)
}

// Fills the list from the completion model, or empties it without one.
@(private = "file")
show_items :: proc(w: ^Suggest_Widget) {
	model := completion_model_retain(w.completion_model)
	elements: []rawptr
	if model != nil {
		items := completion_model_items(model)
		elements = make([]rawptr, len(items), context.temp_allocator)
		for item, i in items do elements[i] = item
	}
	// the events of the change can still show the old items
	old := w.list_model
	w.list_model = model
	ui.list_splice(w.list, 0, ui.list_length(w.list), elements)
	completion_model_release(old)
}

@(private = "file")
focused_element :: proc(w: ^Suggest_Widget) -> ^Suggest_Item {
	elements := ui.list_get_focused_elements(w.list)
	return cast(^Suggest_Item)elements[0] if len(elements) > 0 else nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Events of the list

@(private = "file")
select :: proc(w: ^Suggest_Widget, item: ^Suggest_Item, index: int) {
	model := completion_model_retain(w.completion_model)
	if model == nil do return
	defer completion_model_release(model)
	base.pauseable_emitter_fire(&w.on_did_select, Selected_Suggestion{item, index, model})
	eb.code_editor_focus(w.editor)
}

@(private = "file")
free_details_request :: proc(r: ^Details_Request) {
	base.dispose(&r.waiting)
	base.clear_timeout(r.loading)
	base.cancellation_token_source_destroy(r.token)
	base.promise_release(r.promise)
	suggest_item_release(r.item)
	free(r, heap())
}

@(private = "file")
cancel_details_request :: proc(w: ^Suggest_Widget) {
	r := w.details_request
	if r == nil do return
	w.details_request = nil
	base.dispose(&r.waiting)
	base.cancellation_token_source_cancel(r.token)
	free_details_request(r)
}

@(private = "file")
on_list_focus :: proc(data: rawptr, e: ui.List_Event) {
	w := cast(^Suggest_Widget)data
	if w.ignore_focus_events do return

	// This can happen when focus is in the details-panel and when arrow keys are pressed to select next/prev items
	if w.state == .Details do set_state(w, .Open)

	if len(e.elements) == 0 {
		cancel_details_request(w)
		set_focused_item(w, nil)
		eb.code_editor_set_aria_options(w.editor, {})
		platform.context_key_set(w.ctx_has_focused, false)
		return
	}
	if w.completion_model == nil do return

	platform.context_key_set(w.ctx_has_focused, true)
	item, index := cast(^Suggest_Item)e.elements[0], e.indexes[0]
	model := completion_model_retain(w.completion_model)
	defer completion_model_release(model)

	if item != w.focused_item {
		cancel_details_request(w)
		set_focused_item(w, item)
		ui.list_reveal(w.list, index)

		r := new(Details_Request, heap())
		r.widget, r.item, r.index = w, suggest_item_retain(item), index
		r.token = base.cancellation_token_source_create()
		r.loading = base.set_timeout(250, r, proc(data: rawptr) {
			r := cast(^Details_Request)data
			r.loading = 0
			if is_details_visible(r.widget) do show_details(r.widget, true, false)
		})
		r.promise = suggest_item_resolve(item, base.cancellation_token_source_token(r.token))
		w.details_request = r
		r.waiting = base.promise_then(r.promise, r, on_resolved)
	}

	// emit an event
	base.pauseable_emitter_fire(&w.on_did_focus, Selected_Suggestion{item, index, model})
}

@(private = "file")
on_resolved :: proc(data: rawptr, _: struct{}, err: base.Error) {
	r := cast(^Details_Request)data
	w, item, index := r.widget, r.item, r.index
	r.waiting = {}
	if w.details_request == r do w.details_request = nil
	defer free_details_request(r)
	base.clear_timeout(r.loading)
	r.loading = 0
	if err != nil {
		base.on_unexpected_error(err)
		return
	}
	if index >= ui.list_length(w.list) || rawptr(item) != ui.list_element(w.list, index) do return

	// item can have extra information, so re-render
	w.ignore_focus_events = true
	ui.list_splice(w.list, index, 1, {item})
	ui.list_set_focus(w.list, {index})
	w.ignore_focus_events = false

	if is_details_visible(w) do show_details(w, false, false)
	else do dom.remove_class(w.element.dom_node, "docs-side")

	eb.code_editor_set_aria_options(w.editor, {active_descendant = ui.list_get_element_id(w.list, index)})
}

// ---------------------------------------------------------------------------------------------------------------------
// States

@(private = "file")
set_state :: proc(w: ^Suggest_Widget, state: State) {
	if w.state == state do return
	w.state = state

	node := w.element.dom_node
	dom.toggle_class(node, "frozen", state == .Frozen)
	dom.remove_class(node, "message")

	show_message :: proc(w: ^Suggest_Widget, message: string) {
		dom.add_class(w.element.dom_node, "message")
		dom.set_text_utf8(w.message_element, message)
		ui.dom_hide(w.list_element, w.status.element)
		ui.dom_show(w.message_element)
		suggest_details_overlay_hide(w.details)
		show(w)
		set_focused_item(w, nil)
		ui.aria_status(message)
	}

	switch state {
	case .Hidden:
		ui.dom_hide(w.message_element, w.list_element, w.status.element)
		suggest_details_overlay_hide(w.details, true)
		suggest_widget_status_hide(w.status)
		if !w.content_hidden {
			w.content_hidden = true
			layout_content(w)
		}
		platform.context_key_reset(w.ctx_visible)
		platform.context_key_reset(w.ctx_multiple)
		platform.context_key_reset(w.ctx_has_focused)
		base.timeout_timer_cancel(&w.show_timeout)
		dom.remove_class(node, "visible")
		model := w.list_model
		w.list_model = nil
		ui.list_splice(w.list, 0, ui.list_length(w.list))
		completion_model_release(model)
		set_focused_item(w, nil)
		w.capped_height = nil
		w.explain_mode = false
	case .Loading:
		show_message(w, "Loading...")
	case .Empty:
		show_message(w, "No suggestions.")
	case .Open, .Frozen:
		ui.dom_hide(w.message_element)
		ui.dom_show(w.list_element, w.status.element)
		show(w)
	case .Details:
		ui.dom_hide(w.message_element)
		ui.dom_show(w.list_element, w.status.element)
		suggest_details_overlay_show(w.details)
		show(w)
		suggest_details_widget_focus(w.details_widget)
	}
}

@(private = "file")
show :: proc(w: ^Suggest_Widget) {
	suggest_widget_status_show(w.status)
	w.content_hidden = false
	if !w.content_added {
		w.content_added = true
		eb.code_editor_add_content_widget(w.editor, &w.content_widget)
	}
	layout(w, restore_size(w))
	platform.context_key_set(w.ctx_visible, true)

	base.timeout_timer_cancel_and_set(&w.show_timeout, w, proc(data: rawptr) {
		w := cast(^Suggest_Widget)data
		dom.add_class(w.element.dom_node, "visible")
		base.fire(&w.on_did_show, struct{}{})
	}, 100)
}

@(private = "file")
cancel_loading :: proc(w: ^Suggest_Widget) {
	base.clear_timeout(w.loading_timeout)
	w.loading_timeout = 0
}

suggest_widget_show_triggered :: proc(w: ^Suggest_Widget, auto: bool, delay: f64) {
	if w.state != .Hidden do return
	w.content_position = eb.code_editor_get_position(w.editor)
	w.is_auto = auto
	if auto do return
	cancel_loading(w)
	w.loading_timeout = base.set_timeout(delay, w, proc(data: rawptr) {
		w := cast(^Suggest_Widget)data
		w.loading_timeout = 0
		set_state(w, .Loading)
	})
}

suggest_widget_show_suggestions :: proc(w: ^Suggest_Widget, completion_model: ^Completion_Model, selection_index: int, is_frozen, is_auto, no_focus: bool) {
	w.content_position = eb.code_editor_get_position(w.editor)
	cancel_loading(w)
	cancel_details_request(w)
	set_completion_model(w, completion_model)

	if is_frozen && w.state != .Empty && w.state != .Hidden {
		set_state(w, .Frozen)
		return
	}

	visible_count := len(completion_model_items(completion_model))
	platform.context_key_set(w.ctx_multiple, visible_count > 1)

	if visible_count == 0 {
		set_state(w, .Hidden if is_auto else .Empty)
		set_completion_model(w, nil)
		return
	}

	set_focused_item(w, nil)

	// calling list_splice triggers focus event which this widget forwards. That can lead to suggestions being cancelled and the widget being
	// cleared (and hidden). All this happens before revealing and focusing is done which means revealing and focusing will fail when they
	// get run.
	base.pauseable_emitter_pause(&w.on_did_focus)
	base.pauseable_emitter_pause(&w.on_did_select)
	show_items(w)
	set_state(w, .Frozen if is_frozen else .Open)
	ui.list_reveal(w.list, selection_index, 0, 0 if selection_index == 0 else suggest_widget_get_layout_info(w).item_height * 0.33)
	if no_focus do ui.list_set_focus(w.list, {})
	else do ui.list_set_focus(w.list, {selection_index})
	base.pauseable_emitter_resume(&w.on_did_focus)
	base.pauseable_emitter_resume(&w.on_did_select)

	base.dispose(&w.pending_layout)
	w.pending_layout = ui.run_at_this_or_schedule_at_next_animation_frame(w.element.dom_node.doc, w, proc(data: rawptr) {
		w := cast(^Suggest_Widget)data
		w.pending_layout = {}
		layout(w, w.element.size)
		// Reset focus border
		dom.remove_class(w.details_widget.dom_node, "focused")
	})
}

suggest_widget_hide :: proc(w: ^Suggest_Widget) {
	base.dispose(&w.pending_layout)
	base.dispose(&w.pending_show_details)
	cancel_loading(w)

	set_state(w, .Hidden)
	base.fire(&w.on_did_hide, struct{}{})
	ui.resizable_element_clear_sash_hover_state(w.element)

	// ensure that a reasonable widget height is persisted so that accidential "resize-to-single-items" cases aren't happening
	min_persisted_height := math.ceil(suggest_widget_get_layout_info(w).item_height * 4.3)
	if dim, ok := restore_size(w).?; ok && dim.height < min_persisted_height do store_size(w, {dim.width, min_persisted_height})
}

suggest_widget_is_frozen :: proc(w: ^Suggest_Widget) -> bool {return w.state == .Frozen}

// ---------------------------------------------------------------------------------------------------------------------
// Selecting

suggest_widget_focus_selected :: proc(w: ^Suggest_Widget) {
	if ui.list_length(w.list) > 0 do ui.list_set_focus(w.list, {0})
}

suggest_widget_select_next_page :: proc(w: ^Suggest_Widget) -> bool {
	#partial switch w.state {
	case .Hidden: return false
	case .Details: suggest_details_widget_page_down(w.details_widget)
	case .Loading: return !w.is_auto
	case: ui.list_focus_next_page(w.list)
	}
	return true
}

suggest_widget_select_next :: proc(w: ^Suggest_Widget) -> bool {
	#partial switch w.state {
	case .Hidden: return false
	case .Loading: return !w.is_auto
	case: ui.list_focus_next(w.list, 1, true)
	}
	return true
}

suggest_widget_select_last :: proc(w: ^Suggest_Widget) -> bool {
	#partial switch w.state {
	case .Hidden: return false
	case .Details: suggest_details_widget_scroll_bottom(w.details_widget)
	case .Loading: return !w.is_auto
	case: ui.list_focus_last(w.list)
	}
	return true
}

suggest_widget_select_previous_page :: proc(w: ^Suggest_Widget) -> bool {
	#partial switch w.state {
	case .Hidden: return false
	case .Details: suggest_details_widget_page_up(w.details_widget)
	case .Loading: return !w.is_auto
	case: ui.list_focus_previous_page(w.list)
	}
	return true
}

suggest_widget_select_previous :: proc(w: ^Suggest_Widget) -> bool {
	#partial switch w.state {
	case .Hidden:
	case .Loading: return !w.is_auto
	case: ui.list_focus_previous(w.list, 1, true)
	}
	return false
}

suggest_widget_select_first :: proc(w: ^Suggest_Widget) -> bool {
	#partial switch w.state {
	case .Hidden: return false
	case .Details: suggest_details_widget_scroll_top(w.details_widget)
	case .Loading: return !w.is_auto
	case: ui.list_focus_first(w.list)
	}
	return true
}

suggest_widget_get_focused_item :: proc(w: ^Suggest_Widget) -> (selected: Selected_Suggestion, ok: bool) {
	if w.state == .Hidden || w.state == .Empty || w.state == .Loading || w.completion_model == nil do return
	focus := ui.list_get_focus(w.list)
	if len(focus) == 0 do return
	return {item = focused_element(w), index = focus[0], model = w.completion_model}, true
}

// ---------------------------------------------------------------------------------------------------------------------
// Details

@(private = "file")
is_details_visible :: proc(w: ^Suggest_Widget) -> bool {return platform.storage_service_get_boolean(w.storage, "expandSuggestionDocs", .Profile, false)}

@(private = "file")
set_details_visible :: proc(w: ^Suggest_Widget, value: bool) {platform.storage_service_store(w.storage, "expandSuggestionDocs", value, .Profile, .User)}

suggest_widget_toggle_details_focus :: proc(w: ^Suggest_Widget) {
	#partial switch w.state {
	case .Details:
		// Should return the focus to the list item.
		if focus := ui.list_get_focus(w.list); len(focus) > 0 do ui.list_set_focus(w.list, {focus[0]})
		set_state(w, .Open)
	case .Open:
		set_state(w, .Details)
		if !is_details_visible(w) do suggest_widget_toggle_details(w, true)
		else do suggest_details_widget_focus(w.details_widget)
	}
}

suggest_widget_toggle_details :: proc(w: ^Suggest_Widget, focused := false) {
	if is_details_visible(w) {
		// hide details widget
		base.dispose(&w.pending_show_details)
		platform.context_key_set(w.ctx_details_visible, false)
		set_details_visible(w, false)
		suggest_details_overlay_hide(w.details)
		dom.remove_class(w.element.dom_node, "shows-details")
	} else if (can_expand_completion_item(focused_element(w)) || w.explain_mode) && (w.state == .Open || w.state == .Details || w.state == .Frozen) {
		// show details widget (iff possible)
		platform.context_key_set(w.ctx_details_visible, true)
		set_details_visible(w, true)
		show_details(w, false, focused)
	}
}

@(private = "file")
show_details :: proc(w: ^Suggest_Widget, loading, focused: bool) {
	base.dispose(&w.pending_show_details)
	w.show_details_loading, w.show_details_focused = loading, focused
	w.pending_show_details = ui.run_at_this_or_schedule_at_next_animation_frame(w.element.dom_node.doc, w, proc(data: rawptr) {
		w := cast(^Suggest_Widget)data
		w.pending_show_details = {}
		suggest_details_overlay_show(w.details)
		did_focus_details := false
		if w.show_details_loading do suggest_details_widget_render_loading(w.details_widget)
		else do suggest_details_widget_render_item(w.details_widget, focused_element(w), w.explain_mode)
		if !suggest_details_widget_is_empty(w.details_widget) {
			position_details(w)
			dom.add_class(w.element.dom_node, "shows-details")
			if w.show_details_focused {
				suggest_details_widget_focus(w.details_widget)
				did_focus_details = true
			}
		} else {
			suggest_details_overlay_hide(w.details)
		}
		if !did_focus_details do eb.code_editor_focus(w.editor)
	})
}

suggest_widget_toggle_explain_mode :: proc(w: ^Suggest_Widget) {
	if focused_element(w) == nil do return
	w.explain_mode = !w.explain_mode
	if !is_details_visible(w) do suggest_widget_toggle_details(w)
	else do show_details(w, false, false)
}

@(private = "file")
position_details :: proc(w: ^Suggest_Widget) {
	if !is_details_visible(w) do return
	has_position := !w.content_hidden && w.content_position != nil && w.has_content_preference
	suggest_details_overlay_place_at_anchor(w.details, w.element.dom_node, has_position && w.content_preference[0] == .Below)
}

// ---------------------------------------------------------------------------------------------------------------------
// Layout

@(private = "file")
layout_content :: proc(w: ^Suggest_Widget) {
	if w.content_added do eb.code_editor_layout_content_widget(w.editor, &w.content_widget)
}

@(private = "file")
set_preference :: proc(w: ^Suggest_Widget, preference: eb.Content_Widget_Position_Preference) {
	if w.preference_locked do return
	w.content_preference[0] = preference
	w.has_content_preference = true
}

@(private = "file")
after_render :: proc(data: rawptr, position: Maybe(eb.Content_Widget_Position_Preference), _: Maybe(eb.Content_Widget_Rendered_Coordinate)) {
	w := cast(^Suggest_Widget)data
	if position == nil {
		if is_details_visible(w) do suggest_details_overlay_hide(w.details)
		return
	}
	// no special positioning when widget isn't showing list
	if w.state == .Empty || w.state == .Loading do return
	if is_details_visible(w) && !suggest_details_widget_is_empty(w.details_widget) do suggest_details_overlay_show(w.details)
	position_details(w)
}

@(private = "file")
on_did_resize :: proc(data: rawptr, e: ui.Resize_Event) {
	w := cast(^Suggest_Widget)data
	resize(w, e.dimension.width, e.dimension.height)

	state, has_state := &w.resize_state.?
	if has_state {
		state.persist_height |= e.north || e.south
		state.persist_width |= e.east || e.west
	}
	if !e.done do return

	if has_state {
		// only store width or height value that have changed and also only store changes that are above a certain threshold
		info := suggest_widget_get_layout_info(w)
		threshold := math.floor(info.item_height / 2 + 0.5)
		size := w.element.size
		stored := state.persisted_size.? or_else info.default_size
		if !state.persist_height || abs(state.current_size.height - size.height) <= threshold do size.height = stored.height
		if !state.persist_width || abs(state.current_size.width - size.width) <= threshold do size.width = stored.width
		store_size(w, size)
	}

	// reset working state
	w.preference_locked = false
	w.resize_state = nil
}

@(private = "file")
layout :: proc(w: ^Suggest_Widget, wanted: Maybe(ui.Dimension)) {
	editor_node := eb.code_editor_get_dom_node(w.editor)
	position, has_model := eb.code_editor_get_position(w.editor).?
	if !has_model || editor_node == nil do return

	body := ui.get_client_area(w.element.dom_node.doc.body)
	info := suggest_widget_get_layout_info(w)
	size := wanted.? or_else info.default_size
	height, width := size.height, size.width

	// status bar
	dom.style_set_px(w.status.element, .Height, info.item_height)

	if w.state == .Empty || w.state == .Loading {
		// showing a message only
		height = info.item_height + info.border_height
		width = info.default_size.width / 2
		ui.resizable_element_enable_sashes(w.element, false, false, false, false)
		w.element.min_size = {width, height}
		w.element.max_size = {width, height}
		set_preference(w, .Below)
	} else {
		// showing items

		// width math
		max_width := body.width - info.border_height - 2 * info.horizontal_padding
		width = min(width, max_width)
		preferred_width := width
		if w.completion_model != nil do preferred_width = f64(completion_model_label_length(w.completion_model)) * info.typical_halfwidth_character_width

		if eb.code_editor_get_options(w.editor).suggest.fit_width_to_details && w.completion_model != nil && restore_size(w) == nil {
			// Grow to fit the inline detail text, capped at the editor widget's width. Respects a user-dragged size.
			fit_width := min(max_width, f64(eb.code_editor_get_layout_info(w.editor).width), measure_content_width(w, info))
			width = max(width, fit_width)
			preferred_width = max(preferred_width, fit_width)
		}

		// height math
		full_height := info.status_bar_height + ui.list_content_height(w.list) + info.border_height
		min_height := info.item_height + info.status_bar_height
		editor_box := ui.get_dom_node_page_position(editor_node)
		cursor_box := eb.code_editor_get_scrolled_visible_position(w.editor, position).? or_else eb.Scrolled_Visible_Position{}
		cursor_bottom := editor_box.top + cursor_box.top + cursor_box.height
		max_height_below := min(body.height - cursor_bottom - info.vertical_padding, full_height)
		available_space_above := editor_box.top + cursor_box.top - info.vertical_padding
		max_height_above := min(available_space_above, full_height)
		max_height := min(max(max_height_above, max_height_below) + info.border_height, full_height)

		// Restore the old (wanted) height when the current height is capped to fit
		capped, was_capped := w.capped_height.?
		if was_capped && height == capped.capped do height = capped.wanted

		height = min(max(height, min_height), max_height)

		FORCE_RENDERING_ABOVE_REQUIRED_SPACE :: 150
		if height > max_height_below && max_height_above > max_height_below || w.is_force_rendering_above && available_space_above > FORCE_RENDERING_ABOVE_REQUIRED_SPACE {
			set_preference(w, .Above)
			ui.resizable_element_enable_sashes(w.element, true, true, false, false)
			max_height = max_height_above
		} else {
			set_preference(w, .Below)
			ui.resizable_element_enable_sashes(w.element, false, true, true, false)
			max_height = max_height_below
		}
		w.element.preferred_size = ui.Dimension{preferred_width, info.default_size.height}
		w.element.max_size = {max_width, max_height}
		w.element.min_size = {220, min_height}

		// Know when the height was capped to fit and remember the wanted height for later. This is required when going left to widen
		// suggestions.
		if height == full_height do w.capped_height = Capped_Height{wanted = capped.wanted if was_capped else size.height, capped = height}
		else do w.capped_height = nil
	}
	resize(w, width, height)
}

@(private = "file")
resize :: proc(w: ^Suggest_Widget, wanted_width, wanted_height: f64) {
	width := min(w.element.max_size.width, wanted_width)
	height := min(w.element.max_size.height, wanted_height)
	status_bar_height := suggest_widget_get_layout_info(w).status_bar_height
	ui.list_layout(w.list, height - status_bar_height, width)
	dom.style_set_px(w.list_element, .Height, height - status_bar_height)
	ui.resizable_element_layout(w.element, height, width)
	layout_content(w)
	position_details(w)
}

// The width needed to show the widest item's label together with its inline detail text (signature + description), plus the surrounding
// chrome (icon, inter-column gap, read-more affordance, padding and scrollbar). Cached per completion model.
@(private = "file")
measure_content_width :: proc(w: ^Suggest_Widget, info: Suggest_Widget_Layout_Info) -> f64 {
	if width, ok := w.fit_content_width.?; ok do return width
	temp := context.temp_allocator
	options := eb.code_editor_get_options(w.editor)
	font_info := &options.font_info
	font_size := f64(options.suggest_font_size) if options.suggest_font_size != 0 else font_info.font_size
	family := ec.bare_font_info_get_massaged_font_family(&font_info.bare, temp)
	weight := 400
	if font_info.font_weight == "bold" do weight = 700
	else if number, ok := strconv.parse_int(font_info.font_weight); ok do weight = number

	max_text_width: f64
	for item in completion_model_items(w.completion_model) {
		completion := &item.completion
		text: string16
		if suggest_is_string_label(completion.label) do text = base.text_concat_utf16(temp, item.text_label, base.string_to_utf16(completion.detail, temp))
		else do text = base.text_concat_utf16(temp, item.text_label, completion.label.detail, completion.label.description)
		max_text_width = max(max_text_width, dom.measure_text_font(w.element.dom_node.doc, family, font_size, weight, "", 0, text))
	}

	// Chrome around the text: icon, read-more affordance, inter-column gap, horizontal padding and scrollbar.
	width := max_text_width + 2 * info.item_height + 2 * info.horizontal_padding + 20
	w.fit_content_width = width
	return width
}

suggest_widget_get_layout_info :: proc(w: ^Suggest_Widget) -> Suggest_Widget_Layout_Info {
	options := eb.code_editor_get_options(w.editor)
	line_height := f64(options.suggest_line_height) if options.suggest_line_height != 0 else f64(options.font_info.line_height)
	item_height := clamp(line_height, 8, 1000)
	status_bar_height := 0 if !options.suggest.show_status_bar || w.state == .Empty || w.state == .Loading else item_height
	border_width := suggest_details_widget_get_layout_info(w.details_widget).border_width
	return {
		item_height                       = item_height,
		status_bar_height                 = status_bar_height,
		border_width                      = border_width,
		border_height                     = 2 * border_width,
		typical_halfwidth_character_width = options.font_info.typical_halfwidth_character_width,
		vertical_padding                  = 22,
		horizontal_padding                = 14,
		default_size                      = {430, status_bar_height + 12 * item_height},
	}
}

suggest_widget_force_rendering_above :: proc(w: ^Suggest_Widget) {
	if w.is_force_rendering_above do return
	w.is_force_rendering_above = true
	layout(w, restore_size(w))
}

suggest_widget_stop_force_rendering_above :: proc(w: ^Suggest_Widget) {w.is_force_rendering_above = false}
