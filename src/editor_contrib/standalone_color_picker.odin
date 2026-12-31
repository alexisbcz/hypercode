// Ported from vscode/src/vs/editor/contrib/colorPicker/browser/standaloneColorPicker/*.ts (MIT)
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

STANDALONE_COLOR_PICKER_CONTROLLER_ID :: "editor.contrib.standaloneColorPickerController"

Standalone_Color_Picker_Controller :: struct {
	editor:  ^eb.Code_Editor,
	widget:  ^Standalone_Color_Picker_Widget, // while it shows
	visible: platform.Context_Key,
	focused: platform.Context_Key,
}

// Reference counted: the search for colors holds it, too.
@(private = "file")
Standalone_Color_Picker_Widget :: struct {
	refs:                    int,
	is_hidden:               bool,
	owner:                   ^Standalone_Color_Picker_Controller, // valid until hidden
	services:                ^platform.Services,
	editor:                  ^eb.Code_Editor, // valid until hidden
	text_model:              ^ec.Text_Model,
	position:                ec.Position,
	node:                    ^dom.Element, // retained
	widget:                  eb.Content_Widget,
	added:                   bool,
	store:                   base.Disposable_Store,
	focus_tracker:           ui.Focus_Tracker,
	selections:              []ec.Range, // owned
	selection_set_in_editor: bool,

	// Computing
	default_info:            ec.Color_Information,
	found_in_editor:         bool,

	// Rendered; `model` is nil before
	picker_store:            base.Disposable_Store,
	hover:                   Base_Color, // the model is retained
	picker:                  ^Color_Picker_Widget,
	color:                   base.Color,
}

standalone_color_picker_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Standalone_Color_Picker_Controller {
	return cast(^Standalone_Color_Picker_Controller)eb.code_editor_get_contribution(editor, STANDALONE_COLOR_PICKER_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := p2_new(Standalone_Color_Picker_Controller)
	c.editor = editor
	c.visible = platform.raw_context_key_bind_to(ec.EDITOR_CONTEXT_STANDALONE_COLOR_PICKER_VISIBLE, editor.context_key_service)
	c.focused = platform.raw_context_key_bind_to(ec.EDITOR_CONTEXT_STANDALONE_COLOR_PICKER_FOCUSED, editor.context_key_service)
	return {data = c, dispose = proc(data: rawptr) {
		self := cast(^Standalone_Color_Picker_Controller)data
		if self.widget != nil do widget_dispose(self.widget)
		p2_free_later(self)
	}}
}

standalone_color_picker_controller_show_or_focus :: proc(c: ^Standalone_Color_Picker_Controller) {
	if eb.code_editor_get_model(c.editor) == nil do return
	if c.widget == nil do widget_create(c)
	else if !platform.context_key_get_bool(c.focused) do widget_focus(c.widget)
}

standalone_color_picker_controller_hide :: proc(c: ^Standalone_Color_Picker_Controller) {
	platform.context_key_set(c.focused, false)
	platform.context_key_set(c.visible, false)
	if c.widget != nil do widget_hide(c.widget)
	eb.code_editor_focus(c.editor)
}

standalone_color_picker_controller_insert_color :: proc(c: ^Standalone_Color_Picker_Controller) {
	if c.widget != nil do widget_update_editor(c.widget)
	standalone_color_picker_controller_hide(c)
}

// ---- widget ----

@(private = "file")
read_selections :: proc(w: ^Standalone_Color_Picker_Widget) {
	delete(w.selections, p2_heap())
	selections := eb.code_editor_get_selections(w.editor, context.temp_allocator)
	w.selections = make([]ec.Range, len(selections), p2_heap())
	for selection, i in selections do w.selections[i] = selection.range
}

@(private = "file")
widget_create :: proc(c: ^Standalone_Color_Picker_Controller) {
	w := p2_new(Standalone_Color_Picker_Widget)
	w.refs, w.owner, w.services, w.editor, w.text_model = 1, c, c.editor.services, c.editor, eb.code_editor_get_model(c.editor)
	c.widget = w
	platform.context_key_set(c.visible, true)
	w.position = p2_position(w.editor)
	read_selections(w)
	range: ec.Range
	if selection, ok := eb.code_editor_get_selection(w.editor).?; ok do range = selection.range

	w.node = dom.create_element(p2_doc(w.editor), "div")
	dom.node_retain(w.node)
	ui.focus_tracker_init(&w.focus_tracker, w.node)
	p2_listen(&w.store, &w.focus_tracker.on_did_blur, w, proc(data: rawptr, _: struct{}) {widget_hide(cast(^Standalone_Color_Picker_Widget)data)})
	p2_listen(&w.store, &w.focus_tracker.on_did_focus, w, proc(data: rawptr, _: struct{}) {widget_focus(cast(^Standalone_Color_Picker_Widget)data)})
	p2_listen(&w.store, &w.editor.on_did_change_cursor_position, w, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		self := cast(^Standalone_Color_Picker_Widget)data
		// Not when the widget itself changed the selection
		if !self.selection_set_in_editor {
			widget_hide(self)
			return
		}
		self.selection_set_in_editor = false
		read_selections(self)
	})
	p2_listen(&w.store, &w.editor.on_did_change_model, w, proc(data: rawptr, _: ec.Model_Changed_Event) {widget_hide(cast(^Standalone_Color_Picker_Widget)data)})
	p2_listen(&w.store, &w.editor.on_mouse_move, w, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		if e.target.element != nil && dom.has_class(e.target.element, "colorpicker-color-decoration") do widget_hide(cast(^Standalone_Color_Picker_Widget)data)
	})
	dom.style_set(w.node, .Z_Index, "50")
	w.widget = {
		data                  = w,
		allow_editor_overflow = true,
		get_id                = proc(_: rawptr) -> string {return "editor.contrib.standaloneColorPickerWidget"},
		get_dom_node          = proc(data: rawptr) -> ^dom.Element {return (^Standalone_Color_Picker_Widget)(data).node},
		get_position          = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			@(static, rodata) above_first := [2]eb.Content_Widget_Position_Preference{.Above, .Below}
			@(static, rodata) below_first := [2]eb.Content_Widget_Position_Preference{.Below, .Above}
			self := cast(^Standalone_Color_Picker_Widget)data
			return eb.Content_Widget_Position {
				position           = self.position,
				secondary_position = self.position,
				preference         = above_first[:] if eb.code_editor_get_options(self.editor).hover.above else below_first[:],
				position_affinity  = .None,
			}
		},
	}
	w.added = true
	eb.code_editor_add_content_widget(w.editor, &w.widget)
	start(w, range)
}

@(private = "file")
widget_release :: proc(w: ^Standalone_Color_Picker_Widget) {
	w.refs -= 1
	if w.refs > 0 do return
	color_picker_model_release(w.hover.model)
	delete(w.selections, p2_heap())
	p2_free_later(w)
}

@(private = "file")
widget_dispose :: proc(w: ^Standalone_Color_Picker_Widget) {
	if w.is_hidden do return
	w.is_hidden = true
	w.owner.widget = nil
	base.store_destroy(&w.store)
	base.store_destroy(&w.picker_store)
	ui.focus_tracker_destroy(&w.focus_tracker)
	if w.picker != nil do color_picker_widget_destroy(w.picker)
	w.picker = nil
	if w.added do eb.code_editor_remove_content_widget(w.editor, &w.widget)
	p2_release_node(&w.node)
	widget_release(w)
}

@(private = "file")
widget_hide :: proc(w: ^Standalone_Color_Picker_Widget) {
	if w.is_hidden do return
	c := w.owner
	widget_dispose(w)
	platform.context_key_set(c.visible, false)
	platform.context_key_set(c.focused, false)
	eb.code_editor_focus(c.editor)
}

@(private = "file")
widget_focus :: proc(w: ^Standalone_Color_Picker_Widget) {
	platform.context_key_set(w.owner.focused, true)
	dom.focus(w.node)
}

// The change may happen after the widget is hidden.
@(private = "file")
widget_update_editor :: proc(w: ^Standalone_Color_Picker_Widget) {
	if w.hover.model == nil do return
	update_color_presentations(w.editor, w.text_model, w.hover, w.color, w.hover.range, {apply = true, insertion_ranges = w.selections})
}

// Looks for a color of the document around the selection.
@(private = "file")
start :: proc(w: ^Standalone_Color_Picker_Widget, range: ec.Range) {
	if color_detector_get(w.editor) == nil do return
	w.default_info = {range, {0, 0, 0, 1}}
	w.refs += 1
	finding := get_colors(&p2_features(w.services).color_provider, w.text_model, nil)
	base.promise_then(finding, w, proc(data: rawptr, colors: []Color_Data, err: base.Error) {
		self := cast(^Standalone_Color_Picker_Widget)data
		if err != nil do base.on_unexpected_error(err)
		if err != nil || self.is_hidden {
			widget_release(self)
			return
		}
		color := Color_Data{self.default_info, &default_document_color_provider}
		for candidate in colors do if ec.range_contains_range(candidate.info.range, self.default_info.range) {
			color = candidate
			self.found_in_editor = true
		}
		create_color_hover(self.services, self.text_model, color, self, proc(data: rawptr, color: Maybe(Base_Color)) {
			widget := cast(^Standalone_Color_Picker_Widget)data
			if found, ok := color.?; ok {
				if widget.is_hidden do color_picker_model_release(found.model)
				else do render(widget, found)
			}
			widget_release(widget)
		})
	}, proc(data: rawptr) {widget_release(cast(^Standalone_Color_Picker_Widget)data)})
	base.promise_release(finding)
}

// Takes over the reference to the model.
@(private = "file")
render :: proc(w: ^Standalone_Color_Picker_Widget, hover: Base_Color) {
	PADDING :: 8
	CLOSE_BUTTON_WIDTH :: 22
	w.hover, w.color = hover, hover.model.color
	options := eb.code_editor_get_options(w.editor)
	layout := eb.code_editor_get_layout_info(w.editor)

	dom.add_class(w.node, "standalone-colorpicker-body")
	dom.style_set_px(w.node, .Max_Height, max(f64(layout.height) / 4, 250))
	dom.style_set_px(w.node, .Max_Width, max(f64(layout.width) * 0.66, 500))
	p2_set_tab_index(w.node, "0")
	w.picker = color_picker_widget_create(w.node, hover.model, options.pixel_ratio, w.services.theme, .Standalone)

	p2_listen(&w.picker_store, &hover.model.on_color_flushed, w, proc(data: rawptr, color: base.Color) {(^Standalone_Color_Picker_Widget)(data).color = color})
	p2_listen(&w.picker_store, &hover.model.on_did_change_color, w, proc(data: rawptr, color: base.Color) {
		self := cast(^Standalone_Color_Picker_Widget)data
		update_color_presentations(self.editor, self.text_model, self.hover, color, self.hover.range)
	})
	p2_listen(&w.picker_store, &w.editor.on_did_change_model_content, w, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {widget_hide(cast(^Standalone_Color_Picker_Widget)data)})
	update_color_presentations(w.editor, w.text_model, w.hover, w.color, hover.range)

	color_picker_widget_layout(w.picker)
	box_width := dom.client_width(w.picker.saturation_box.node)
	dom.style_set_px(w.picker.picked_color, .Width, box_width + PADDING)
	dom.style_set_px(w.picker.original_color, .Width, max(dom.client_width(w.picker.body) - box_width - CLOSE_BUTTON_WIDTH - PADDING, 0))
	p2_listen(&w.picker_store, &w.picker.on_insert, w, proc(data: rawptr, _: struct{}) {
		self := cast(^Standalone_Color_Picker_Widget)data
		widget_update_editor(self)
		widget_hide(self)
	})
	p2_listen(&w.picker_store, &w.picker.on_close, w, proc(data: rawptr, _: struct{}) {widget_hide(cast(^Standalone_Color_Picker_Widget)data)})

	// When found in the editor, highlight the color in the editor
	if w.found_in_editor {
		dom.set_text_utf8(w.picker.insert_button, "Replace")
		w.selection_set_in_editor = true
		eb.code_editor_set_selection(w.editor, hover.range)
		if w.is_hidden do return
	}
	eb.code_editor_layout_content_widget(w.editor, &w.widget)
}

// ---- actions ----

@(private)
register_standalone_color_picker :: proc() {
	eb.register_editor_contribution(STANDALONE_COLOR_PICKER_CONTROLLER_ID, create, .After_First_Render)
	eb.register_editor_action({
		id           = "editor.action.hideColorPicker",
		label        = "Hide the Color Picker",
		precondition = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_STANDALONE_COLOR_PICKER_VISIBLE),
		kb_opts      = {{primary = u32(base.Key_Code.Escape), weight = P2_WEIGHT}},
		metadata     = p2_metadata("Hide the standalone color picker."),
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := standalone_color_picker_controller_get(editor); c != nil do standalone_color_picker_controller_hide(c)
		return nil
	})
	eb.register_editor_action({
		id           = "editor.action.insertColorWithStandaloneColorPicker",
		label        = "Insert Color with Standalone Color Picker",
		precondition = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_STANDALONE_COLOR_PICKER_FOCUSED),
		kb_opts      = {{primary = u32(base.Key_Code.Enter), weight = P2_WEIGHT}},
		metadata     = p2_metadata("Insert hex/rgb/hsl colors with the focused standalone color picker."),
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := standalone_color_picker_controller_get(editor); c != nil do standalone_color_picker_controller_insert_color(c)
		return nil
	})
	_ = eb.register_editor_action2({
		id       = "editor.action.showOrFocusStandaloneColorPicker",
		title    = {value = "Show or Focus Standalone Color Picker", mnemonic_title = "&&Show or Focus Standalone Color Picker"},
		metadata = p2_metadata("Show or focus a standalone color picker which uses the default color provider. It displays hex/rgb/hsl colors."),
		f1       = true,
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: []any) -> ^base.Promise(base.Js_Value) {
		if c := standalone_color_picker_controller_get(editor); c != nil do standalone_color_picker_controller_show_or_focus(c)
		return nil
	})
}
