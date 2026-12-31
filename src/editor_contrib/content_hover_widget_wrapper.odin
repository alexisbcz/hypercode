// Ported from vscode/src/vs/editor/contrib/hover/browser/contentHoverWidgetWrapper.ts (MIT)
//
// Upstream reads the position of the hover from a field that nothing sets, so its code for "the mouse moves towards the hover" and for
// "wait for the complete result" never runs. Here the position is that of the visible hover, as the comments of that code describe it.
package editor_contrib

import "core:slice"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"

@(private)
Content_Hover_Widget_Wrapper :: struct {
	editor:              ^eb.Code_Editor,
	current_result:      ^Content_Hover_Result, // retained
	rendered:            ^Rendered_Content_Hover, // owned
	widget:              ^Content_Hover_Widget,
	participants:        [dynamic]^Editor_Hover_Participant,
	operation:           Hover_Operation(Content_Hover_Computer_Options),
	store:               base.Disposable_Store,
	on_contents_changed: base.Emitter(struct{}),
}

@(private)
content_hover_widget_wrapper_create :: proc(editor: ^eb.Code_Editor) -> ^Content_Hover_Widget_Wrapper {
	w := p2_new(Content_Hover_Widget_Wrapper)
	w.editor = editor
	w.participants.allocator = p2_heap()
	for create in get_hover_participants() do append(&w.participants, create(editor))
	slice.stable_sort_by(w.participants[:], proc(a, b: ^Editor_Hover_Participant) -> bool {return a.hover_ordinal < b.hover_ordinal})
	w.widget = content_hover_widget_create(editor, w, proc(data: rawptr) {
		for p in (^Content_Hover_Widget_Wrapper)(data).participants do if p.handle_resize != nil do p.handle_resize(p)
	}, proc(data: rawptr) {
		self := cast(^Content_Hover_Widget_Wrapper)data
		for p in self.participants do if p.handle_contents_changed != nil do p.handle_contents_changed(p)
		base.fire(&self.on_contents_changed, struct{}{})
	})

	w.operation = {
		editor = editor,
		data = w,
		compute_async = proc(data: rawptr, options: Content_Hover_Computer_Options, stream: ^Hover_Stream) {
			self := cast(^Content_Hover_Widget_Wrapper)data
			content_hover_compute_async(self.editor, self.participants[:], options, stream)
		},
		compute_sync = proc(data: rawptr, options: Content_Hover_Computer_Options, result: ^[dynamic]^Hover_Part) {
			self := cast(^Content_Hover_Widget_Wrapper)data
			content_hover_compute_sync(self.editor, self.participants[:], options, result)
		},
		on_result = on_operation_result,
	}
	hover_operation_init(&w.operation)

	node := content_hover_widget_get_dom_node(w.widget)
	base.store_add(&w.store, ui.add_standard_disposable_key_listener(node, .Key_Down, w, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		if ui.standard_keyboard_event_equals(e, u32(base.Key_Code.Escape)) do content_hover_widget_wrapper_hide(cast(^Content_Hover_Widget_Wrapper)data)
	}))
	p2_dom_listen(&w.store, node, .Mouse_Leave, w, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Content_Hover_Widget_Wrapper)data
		editor_node := eb.code_editor_get_dom_node(self.editor)
		if editor_node == nil || !is_mouse_position_within_element(editor_node, e.client_x, e.client_y) do content_hover_widget_wrapper_hide(self)
	})
	return w
}

@(private)
content_hover_widget_wrapper_destroy :: proc(w: ^Content_Hover_Widget_Wrapper) {
	base.store_destroy(&w.store)
	hover_operation_destroy(&w.operation)
	content_hover_widget_set_rendered_hover(w.widget, nil)
	rendered_content_hover_dispose(w.rendered)
	w.rendered = nil
	content_hover_result_release(w.current_result)
	w.current_result = nil
	content_hover_widget_destroy(w.widget)
	for p in w.participants do if p.dispose != nil do p.dispose(p)
	delete(w.participants)
	base.emitter_destroy(&w.on_contents_changed)
	p2_free_later(w)
}

@(private = "file")
is_shown :: proc(w: ^Content_Hover_Widget_Wrapper) -> bool {return w.widget.rendered_hover != nil && w.current_result != nil}

// ---- results ----

@(private = "file")
on_operation_result :: proc(data: rawptr, result: Hover_Result(Content_Hover_Computer_Options)) {
	w := cast(^Content_Hover_Widget_Wrapper)data
	parts := slice.clone_to_dynamic(result.value, context.temp_allocator)
	loading: ^Hover_Part
	if result.has_loading_message do for p in w.participants do if p.create_loading_message != nil {
		loading = p.create_loading_message(p, result.options.anchor)
		if loading == nil do continue
		append(&parts, loading)
		break
	}
	hover_result := content_hover_result_create(parts[:], result.is_complete, result.options)
	hover_part_release(loading)
	defer content_hover_result_release(hover_result)

	if !(is_shown(w) && w.current_result.is_complete) do set_current_result(w, hover_result)
	// A complete hover is visible: instead of rendering a new partial result, wait for the result to be complete
	if !hover_result.is_complete do return
	// The hover would now hide normally, so keep the previous messages
	if len(hover_result.hover_parts) == 0 && hover_result.options.insist_on_keeping_hover_visible do return
	set_current_result(w, hover_result)
}

// Borrows `result`; nil hides the hover.
@(private = "file")
set_current_result :: proc(w: ^Content_Hover_Widget_Wrapper, result: ^Content_Hover_Result) {
	if w.current_result == result do return
	next := result
	if next != nil && len(next.hover_parts) == 0 do next = nil
	previous := w.current_result
	w.current_result = content_hover_result_retain(next)
	if next != nil do show_hover(w, next)
	else do hide_hover(w)
	content_hover_result_release(previous)
}

@(private = "file")
show_hover :: proc(w: ^Content_Hover_Widget_Wrapper, result: ^Content_Hover_Result) {
	ctx := Editor_Hover_Context {
		data = w,
		on_contents_changed = proc(data: rawptr) {content_hover_widget_handle_contents_changed((^Content_Hover_Widget_Wrapper)(data).widget)},
		set_minimum_dimensions = proc(data: rawptr, dimensions: ui.Dimension) {
			content_hover_widget_set_minimum_dimensions((^Content_Hover_Widget_Wrapper)(data).widget, dimensions)
		},
		hide = proc(data: rawptr) {content_hover_widget_wrapper_hide(cast(^Content_Hover_Widget_Wrapper)data)},
		focus = proc(data: rawptr) {content_hover_widget_wrapper_focus(cast(^Content_Hover_Widget_Wrapper)data)},
	}
	rendered := rendered_content_hover_create(w.editor, result, w.participants[:], ctx)
	previous := w.rendered
	w.rendered = rendered
	if rendered_content_hover_has_children(rendered) {
		w.widget.rendered_hover = nil
		rendered_content_hover_dispose(previous)
		content_hover_widget_show(w.widget, rendered)
		return
	}
	// Nothing to see
	w.rendered = nil
	content_hover_widget_hide(w.widget)
	rendered_content_hover_dispose(previous)
	rendered_content_hover_dispose(rendered)
}

@(private = "file")
hide_hover :: proc(w: ^Content_Hover_Widget_Wrapper) {
	content_hover_widget_hide(w.widget)
	rendered := w.rendered
	w.rendered = nil
	rendered_content_hover_dispose(rendered)
	for p in w.participants do if p.handle_hide != nil do p.handle_hide(p)
}

// ---- starting ----

// True if the hover shows now or will show.
@(private = "file")
start_showing_or_update :: proc(w: ^Content_Hover_Widget_Wrapper, maybe_anchor: Maybe(Hover_Anchor), mode: Hover_Start_Mode, source: Hover_Start_Source, focus: bool, mouse_event: ^eb.Editor_Mouse_Event) -> bool {
	anchor, has_anchor := maybe_anchor.?
	if !is_shown(w) {
		if has_anchor do start_operation_if_necessary(w, anchor, mode, source, focus, false)
		return has_anchor
	}
	is_getting_closer := mouse_event != nil && content_hover_widget_is_mouse_getting_closer(w.widget, mouse_event.event.posx, mouse_event.event.posy)
	if eb.code_editor_get_options(w.editor).hover.sticky && is_getting_closer {
		// The mouse is getting closer to the hover, so it stays untouched. But an update at the new anchor starts, insisting on
		// keeping the hover visible.
		if has_anchor do start_operation_if_necessary(w, anchor, mode, source, focus, true)
		return true
	}
	if !has_anchor {
		set_current_result(w, nil)
		return false
	}
	last_anchor := w.current_result.options.anchor
	if hover_anchor_equals(last_anchor, anchor) do return true
	if !hover_anchor_can_adopt_visible_hover(anchor, last_anchor, w.widget.rendered_hover.show_at_position) {
		// The new anchor is not compatible with the previous one
		set_current_result(w, nil)
		start_operation_if_necessary(w, anchor, mode, source, focus, false)
		return true
	}
	// Not getting any closer to the hover: keep the results which also apply to the new anchor
	filtered := content_hover_result_filter(w.current_result, anchor)
	set_current_result(w, filtered)
	content_hover_result_release(filtered)
	start_operation_if_necessary(w, anchor, mode, source, focus, false)
	return true
}

@(private = "file")
start_operation_if_necessary :: proc(w: ^Content_Hover_Widget_Wrapper, anchor: Hover_Anchor, mode: Hover_Start_Mode, source: Hover_Start_Source, should_focus, insist: bool) {
	if options, ok := w.operation.options.?; ok && hover_anchor_equals(options.anchor, anchor) && options.source == source do return
	hover_operation_cancel(&w.operation)
	hover_operation_start(&w.operation, mode, Content_Hover_Computer_Options{should_focus, anchor, source, insist})
}

@(private)
content_hover_widget_wrapper_shows_or_will_show :: proc(w: ^Content_Hover_Widget_Wrapper, mouse_event: ^eb.Editor_Mouse_Event) -> bool {
	if w.widget.is_resizing do return true
	// On the menu of the code actions
	if target := mouse_event.event.target; target != nil && dom.closest(target, ".action-widget") != nil do return true

	best: Maybe(Hover_Anchor)
	consider :: proc(best: ^Maybe(Hover_Anchor), anchor: Hover_Anchor) {
		if current, ok := best.?; !ok || anchor.priority > current.priority do best^ = anchor
	}
	for p in w.participants do if p.suggest_hover_anchor != nil {
		if anchor, ok := p.suggest_hover_anchor(p, mouse_event).?; ok do consider(&best, anchor)
	}
	target := &mouse_event.target
	if range, ok := target.range.?; ok {
		anchor := Hover_Anchor{range = range, initial_mouse_pos_x = mouse_event.event.posx, initial_mouse_pos_y = mouse_event.event.posy}
		#partial switch target.type {
		case .Content_Text: consider(&best, anchor)
		case .Content_Empty:
			// Let the hover kick in even when the mouse is technically in the empty area after a line, given the distance is small
			detail, _ := target.detail.(eb.Mouse_Target_Content_Empty_Data)
			distance, has_distance := detail.horizontal_distance_to_text.?
			epsilon := f64(eb.code_editor_get_options(w.editor).font_info.typical_halfwidth_character_width) / 2
			if !detail.is_after_lines && has_distance && distance < epsilon do consider(&best, anchor)
		}
	}
	return start_showing_or_update(w, best, .Delayed, .Mouse, false, mouse_event)
}

@(private)
content_hover_widget_wrapper_start_showing_at_range :: proc(w: ^Content_Hover_Widget_Wrapper, range: ec.Range, mode: Hover_Start_Mode, source: Hover_Start_Source, focus: bool) {
	start_showing_or_update(w, Hover_Anchor{range = range}, mode, source, focus, nil)
}

@(private)
content_hover_widget_wrapper_hide :: proc(w: ^Content_Hover_Widget_Wrapper) {
	hover_operation_cancel(&w.operation)
	set_current_result(w, nil)
}

@(private)
content_hover_widget_wrapper_focus :: proc(w: ^Content_Hover_Widget_Wrapper) {
	if w.rendered != nil && len(w.rendered.rows) == 1 do rendered_content_hover_focus_part(w.rendered, 0)
	else do content_hover_widget_focus(w.widget)
}

@(private)
content_hover_widget_wrapper_contains_node :: proc(w: ^Content_Hover_Widget_Wrapper, node: ^dom.Node) -> bool {
	return node != nil && dom.contains(content_hover_widget_get_dom_node(w.widget), node)
}
