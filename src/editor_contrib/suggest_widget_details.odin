// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggestWidgetDetails.ts (MIT)
//
// The pane next to the list: detail and documentation of the focused suggestion. Documentation is untrusted: render_markdown runs
// command links only when the Markdown says that it is trusted.
package editor_contrib

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private)
suggest_has_documentation :: proc(documentation: ec.Documentation) -> bool {
	switch d in documentation {
	case string: return d != ""
	case base.Markdown_String: return true
	}
	return false
}

// Whether the label is only a text, without the details that a provider may add to it.
@(private)
suggest_is_string_label :: proc(label: ec.Completion_Item_Label) -> bool {return len(label.detail) == 0 && len(label.description) == 0}

can_expand_completion_item :: proc(item: ^Suggest_Item) -> bool {
	if item == nil do return false
	if suggest_has_documentation(item.completion.documentation) do return true
	if item.completion.detail == "" do return false
	return !suggest_is_string_label(item.completion.label) || item.completion.detail != base.utf16_to_string(item.completion.label.label, context.temp_allocator)
}

Suggest_Details_Layout_Info :: struct {
	line_height:        f64,
	border_width:       f64,
	border_height:      f64,
	vertical_padding:   f64,
	horizontal_padding: f64,
}

Suggest_Details_Widget :: struct {
	editor:                 ^eb.Code_Editor,
	dom_node:               ^dom.Element, // retained
	body:                   ^dom.Element,
	scrollbar:              ^ui.Dom_Scrollable_Element,
	header, close:          ^dom.Element,
	type:                   ^dom.Element,
	docs:                   ^dom.Element,
	rendered:               ^pui.Rendered_Markdown, // nil without Markdown
	size:                   ui.Dimension,
	configuration_listener: base.Disposable,
	on_did_close:           base.Emitter(struct{}),
	on_did_change_contents: base.Emitter(struct{}),
}

suggest_details_widget_create :: proc(editor: ^eb.Code_Editor) -> ^Suggest_Details_Widget {
	d := new(Suggest_Details_Widget, heap())
	d.editor = editor
	d.size = {330, 0}
	doc := editor.dom_element.doc
	d.dom_node = dom.node_retain(ui.emmet(doc, ".suggest-details.no-docs"))

	d.body = ui.emmet(doc, ".body")
	d.scrollbar = ui.dom_scrollable_element_create(d.body, {always_consume_mouse_wheel = true})
	dom.append_child(d.dom_node, ui.scrollable_element_get_dom_node(d.scrollbar))

	d.header = ui.append_emmet(d.body, ".header")
	d.close = ui.append_emmet(d.header, "span.codicon.codicon-close", {"title", "Close"}, {"aria-label", "Close"}, {"role", "button"}, {"tabindex", "-1"})
	d.type = ui.append_emmet(d.header, "p.type")
	d.docs = ui.append_emmet(d.body, "p.docs")

	dom.add_listener(d.close, .Mouse_Down, d, proc(_: rawptr, e: ^dom.Event) {
		dom.prevent_default(e)
		dom.stop_propagation(e)
	})
	dom.add_listener(d.close, .Click, d, proc(data: rawptr, e: ^dom.Event) {
		dom.prevent_default(e)
		dom.stop_propagation(e)
		base.fire(&(cast(^Suggest_Details_Widget)data).on_did_close, struct{}{})
	})

	configure_font(d)
	d.configuration_listener = base.subscribe(&editor.on_did_change_configuration, d, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Font_Info] do configure_font(cast(^Suggest_Details_Widget)data)
	})
	return d
}

suggest_details_widget_destroy :: proc(d: ^Suggest_Details_Widget) {
	base.dispose(&d.configuration_listener)
	release_rendered(d)
	ui.scrollable_element_destroy(d.scrollbar)
	if d.dom_node.parent != nil do dom.remove(d.dom_node)
	dom.node_release(d.dom_node)
	base.emitter_destroy(&d.on_did_close)
	base.emitter_destroy(&d.on_did_change_contents)
	free(d, heap())
}

@(private = "file")
release_rendered :: proc(d: ^Suggest_Details_Widget) {
	rendered := d.rendered
	d.rendered = nil
	if rendered != nil do pui.rendered_markdown_destroy(rendered)
}

@(private = "file")
configure_font :: proc(d: ^Suggest_Details_Widget) {
	options := eb.code_editor_get_options(d.editor)
	font_info := &options.font_info
	font_size := f64(options.suggest_font_size) if options.suggest_font_size != 0 else font_info.font_size
	line_height := f64(options.suggest_line_height) if options.suggest_line_height != 0 else f64(font_info.line_height)

	dom.style_set_px(d.dom_node, .Font_Size, font_size)
	dom.style_set_number(d.dom_node, .Line_Height, line_height / font_size)
	dom.style_set(d.dom_node, .Font_Weight, font_info.font_weight)
	dom.style_set(d.dom_node, .Font_Feature_Settings, font_info.font_feature_settings)
	dom.style_set(d.type, .Font_Family, ec.bare_font_info_get_massaged_font_family(&font_info.bare, context.temp_allocator))
	dom.style_set_px(d.close, .Height, line_height)
	dom.style_set_px(d.close, .Width, line_height)
}

suggest_details_widget_get_layout_info :: proc(d: ^Suggest_Details_Widget) -> Suggest_Details_Layout_Info {
	options := eb.code_editor_get_options(d.editor)
	line_height := f64(options.suggest_line_height) if options.suggest_line_height != 0 else f64(options.font_info.line_height)
	border_width: f64 = 2 if platform.is_high_contrast(platform.theme_service_get_color_theme(d.editor.services.theme).type) else 1
	return {line_height = line_height, border_width = border_width, border_height = border_width * 2, vertical_padding = 22, horizontal_padding = 14}
}

suggest_details_widget_render_loading :: proc(d: ^Suggest_Details_Widget) {
	release_rendered(d)
	dom.set_text(d.type, "Loading...")
	dom.set_text(d.docs, "")
	dom.remove_class(d.dom_node, "no-docs")
	dom.remove_class(d.dom_node, "no-type")
	suggest_details_widget_layout(d, d.size.width, suggest_details_widget_get_layout_info(d).line_height * 2)
	base.fire(&d.on_did_change_contents, struct{}{})
}

// The parts of the ranking, for people who write providers.
@(private = "file")
explain :: proc(item: ^Suggest_Item) -> (detail: string, documentation: base.Markdown_String) {
	temp := context.temp_allocator
	utf8 :: proc(s: string16) -> string {return base.utf16_to_string(s, context.temp_allocator)}
	b := strings.builder_make(temp)
	fmt.sbprintf(&b, "score: %d\n", item.score.score)
	fmt.sbprintf(&b, "prefix: %s\n", utf8(item.word) if len(item.word) > 0 else "(no prefix)")
	if len(item.completion.filter_text) > 0 do fmt.sbprintf(&b, "word: %s (filterText)\n", utf8(item.completion.filter_text))
	else do fmt.sbprintf(&b, "word: %s\n", utf8(item.text_label))
	fmt.sbprintf(&b, "distance: %v (localityBonus-setting)\n", item.distance)
	if len(item.completion.sort_text) > 0 do fmt.sbprintf(&b, "index: %d, based on sortText: \"%s\"\n", item.idx, utf8(item.completion.sort_text))
	else do fmt.sbprintf(&b, "index: %d, based on label\n", item.idx)
	fmt.sbprintf(&b, "commit_chars: %s\n", utf8(base.text_join(item.completion.commit_characters, "", temp)))
	documentation.allocator = temp
	base.markdown_string_append_codeblock(&documentation, "empty", strings.to_string(b))
	return fmt.tprintf("Provider: %s", item.provider.debug_display_name), documentation
}

suggest_details_widget_render_item :: proc(d: ^Suggest_Details_Widget, item: ^Suggest_Item, explain_mode: bool) {
	release_rendered(d)
	if item == nil || !explain_mode && !can_expand_completion_item(item) {
		suggest_details_widget_clear_contents(d)
		return
	}

	detail, documentation := item.completion.detail, item.completion.documentation
	if explain_mode {
		markdown: base.Markdown_String
		detail, markdown = explain(item)
		documentation = markdown
	}

	dom.remove_class(d.dom_node, "no-docs")
	dom.remove_class(d.dom_node, "no-type")

	// --- details
	if detail != "" {
		capped := base.string_to_utf16(detail, context.temp_allocator)
		if len(capped) > 100000 do capped = base.text_concat_utf16(context.temp_allocator, capped[:100000], "…")
		dom.set_text(d.type, capped)
		dom.set_attribute(d.type, "title", base.utf16_to_string(capped, context.temp_allocator))
		ui.dom_show(d.type)
		has_indented_lines := false
		for i in 1 ..< len(capped) do if capped[i - 1] == '\n' && base.text_is_white_space(u32(capped[i])) do has_indented_lines = true
		dom.toggle_class(d.type, "auto-wrap", !has_indented_lines)
	} else {
		dom.clear_children(d.type)
		dom.set_attribute(d.type, "title", "")
		ui.dom_hide(d.type)
		dom.add_class(d.dom_node, "no-type")
	}

	// --- documentation
	dom.clear_children(d.docs)
	switch value in documentation {
	case string:
		dom.remove_class(d.docs, "markdown-docs")
		dom.set_text_utf8(d.docs, value)
	case base.Markdown_String:
		dom.add_class(d.docs, "markdown-docs")
		d.rendered = pui.render_markdown(d.editor.services, d.dom_node.doc, value, suggest_markdown_options(d.editor))
		dom.append_child(d.docs, d.rendered.view.element)
	}

	dom.toggle_class(d.dom_node, "detail-and-doc", detail != "" && suggest_has_documentation(documentation))
	dom.style_set(d.dom_node, .User_Select, "text")
	dom.set_attribute(d.dom_node, "tabindex", "-1")

	dom.set_scroll_top(d.body, 0)
	suggest_details_widget_layout(d, d.size.width, dom.client_height(d.type) + dom.client_height(d.docs))
	base.fire(&d.on_did_change_contents, struct{}{})
}

suggest_details_widget_clear_contents :: proc(d: ^Suggest_Details_Widget) {
	release_rendered(d)
	dom.add_class(d.dom_node, "no-docs")
	dom.set_text(d.type, "")
	dom.set_text(d.docs, "")
}

suggest_details_widget_is_empty :: proc(d: ^Suggest_Details_Widget) -> bool {return dom.has_class(d.dom_node, "no-docs")}

suggest_details_widget_layout :: proc(d: ^Suggest_Details_Widget, width, height: f64) {
	if new_size := (ui.Dimension{width, height}); new_size != d.size {
		d.size = new_size
		ui.dom_size(d.dom_node, width, height)
	}
	ui.dom_scrollable_element_scan_dom_node(d.scrollbar)
}

suggest_details_widget_scroll_down :: proc(d: ^Suggest_Details_Widget, much: f64 = 8) {dom.set_scroll_top(d.body, dom.scroll_top(d.body) + much)}
suggest_details_widget_scroll_up :: proc(d: ^Suggest_Details_Widget, much: f64 = 8) {dom.set_scroll_top(d.body, dom.scroll_top(d.body) - much)}
suggest_details_widget_scroll_top :: proc(d: ^Suggest_Details_Widget) {dom.set_scroll_top(d.body, 0)}
suggest_details_widget_scroll_bottom :: proc(d: ^Suggest_Details_Widget) {dom.set_scroll_top(d.body, dom.scroll_height(d.body))}
suggest_details_widget_page_down :: proc(d: ^Suggest_Details_Widget) {suggest_details_widget_scroll_down(d, 80)}
suggest_details_widget_page_up :: proc(d: ^Suggest_Details_Widget) {suggest_details_widget_scroll_up(d, 80)}
suggest_details_widget_focus :: proc(d: ^Suggest_Details_Widget) {dom.focus(d.dom_node)}

// ---------------------------------------------------------------------------------------------------------------------
// Placing the pane next to the list

Suggest_Details_Overlay :: struct {
	widget:              ^Suggest_Details_Widget, // borrowed
	editor:              ^eb.Code_Editor,
	overlay:             eb.Overlay_Widget,
	resizable:           ^ui.Resizable_Element,
	disposables:         base.Disposable_Store,
	added:               bool,
	anchor_box:          Maybe(dom.Box),
	prefer_align_at_top: bool,
	user_size:           Maybe(ui.Dimension),
	top_left:            Maybe(eb.Overlay_Widget_Position_Coordinates),

	// while resizing
	is_resizing:         bool,
	top_left_now:        eb.Overlay_Widget_Position_Coordinates,
	size_now:            ui.Dimension,
	delta_top:           f64,
	delta_left:          f64,
}

suggest_details_overlay_create :: proc(widget: ^Suggest_Details_Widget, editor: ^eb.Code_Editor) -> ^Suggest_Details_Overlay {
	o := new(Suggest_Details_Overlay, heap())
	o.widget, o.editor = widget, editor
	o.prefer_align_at_top = true
	o.disposables.items.allocator = heap()
	o.resizable = ui.resizable_element_create(editor.dom_element.doc)
	dom.add_class(o.resizable.dom_node, "suggest-details-container")
	dom.append_child(o.resizable.dom_node, widget.dom_node)
	ui.resizable_element_enable_sashes(o.resizable, false, true, true, false)

	o.overlay = {
		data = o,
		allow_editor_overflow = true,
		get_id = proc(_: rawptr) -> string {return "suggest.details"},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (cast(^Suggest_Details_Overlay)data).resizable.dom_node},
		get_position = proc(data: rawptr) -> Maybe(eb.Overlay_Widget_Position) {
			top_left, ok := (cast(^Suggest_Details_Overlay)data).top_left.?
			if !ok do return nil
			return eb.Overlay_Widget_Position{preference = top_left}
		},
	}

	base.store_add(&o.disposables, base.subscribe(&o.resizable.on_did_will_resize, o, proc(data: rawptr, _: struct{}) {
		o := cast(^Suggest_Details_Overlay)data
		o.top_left_now, o.is_resizing = o.top_left.?
		o.size_now = o.resizable.size
	}))
	base.store_add(&o.disposables, base.subscribe(&o.resizable.on_did_resize, o, proc(data: rawptr, e: ui.Resize_Event) {
		o := cast(^Suggest_Details_Overlay)data
		if o.is_resizing {
			suggest_details_widget_layout(o.widget, e.dimension.width, e.dimension.height)
			if e.west do o.delta_left = o.size_now.width - e.dimension.width
			if e.north do o.delta_top = o.size_now.height - e.dimension.height
			if e.west || e.north do apply_top_left(o, {top = o.top_left_now.top + o.delta_top, left = o.top_left_now.left + o.delta_left})
		}
		if e.done {
			o.is_resizing = false
			o.delta_top, o.delta_left = 0, 0
			o.user_size = e.dimension
		}
	}))
	base.store_add(&o.disposables, base.subscribe(&widget.on_did_change_contents, o, proc(data: rawptr, _: struct{}) {
		o := cast(^Suggest_Details_Overlay)data
		if box, ok := o.anchor_box.?; ok do place_at_anchor(o, box, o.user_size.? or_else o.widget.size, o.prefer_align_at_top)
	}))
	return o
}

// Before the details widget.
suggest_details_overlay_destroy :: proc(o: ^Suggest_Details_Overlay) {
	base.store_destroy(&o.disposables)
	suggest_details_overlay_hide(o)
	dom.remove(o.widget.dom_node)
	ui.resizable_element_destroy(o.resizable)
	free(o, heap())
}

suggest_details_overlay_show :: proc(o: ^Suggest_Details_Overlay) {
	if o.added do return
	eb.code_editor_add_overlay_widget(o.editor, &o.overlay)
	o.added = true
}

suggest_details_overlay_hide :: proc(o: ^Suggest_Details_Overlay, session_ended := false) {
	ui.resizable_element_clear_sash_hover_state(o.resizable)
	if o.added {
		eb.code_editor_remove_overlay_widget(o.editor, &o.overlay)
		o.added = false
		o.anchor_box = nil
		o.top_left = nil
	}
	if session_ended {
		o.user_size = nil
		suggest_details_widget_clear_contents(o.widget)
	}
}

suggest_details_overlay_place_at_anchor :: proc(o: ^Suggest_Details_Overlay, anchor: ^dom.Element, prefer_align_at_top: bool) {
	box := dom.get_bounding_client_rect(anchor)
	o.anchor_box = box
	o.prefer_align_at_top = prefer_align_at_top
	place_at_anchor(o, box, o.user_size.? or_else o.widget.size, prefer_align_at_top)
}

@(private = "file")
place_at_anchor :: proc(o: ^Suggest_Details_Overlay, anchor: dom.Box, size: ui.Dimension, prefer_align_at_top: bool) {
	Side :: enum {
		East,
		West,
		South,
		North,
	}
	Placement :: struct {
		side:                      Side,
		top, left, fit:            f64,
		max_size_top:              ui.Dimension,
		max_size_bottom, min_size: ui.Dimension,
	}
	body := ui.get_client_area(o.resizable.dom_node.doc.body)
	info := suggest_details_widget_get_layout_info(o.widget)
	default_min := ui.Dimension{220, 2 * info.line_height}

	placements: [3]Placement
	{
		width := body.width - (anchor.x + anchor.w + info.border_width + info.horizontal_padding)
		placements[0] = {
			side            = .East,
			top             = anchor.y,
			left            = -info.border_width + anchor.x + anchor.w,
			fit             = width - size.width,
			max_size_top    = {width, body.height - anchor.y - info.border_height - info.vertical_padding},
			max_size_bottom = {width, anchor.y + anchor.h - info.border_height - info.vertical_padding},
			min_size        = {min(width, default_min.width), default_min.height},
		}
	}
	{
		width := anchor.x - info.border_width - info.horizontal_padding
		placements[1] = {
			side            = .West,
			top             = anchor.y,
			left            = max(info.horizontal_padding, anchor.x - size.width - info.border_width),
			fit             = width - size.width,
			max_size_top    = {width, body.height - anchor.y - info.border_height - info.vertical_padding},
			max_size_bottom = {width, anchor.y + anchor.h - info.border_height - info.vertical_padding},
			min_size        = {min(width, default_min.width), default_min.height},
		}
	}
	// when the suggest widget is rendering above the cursor (not prefer_align_at_top), prefer NORTH over SOUTH
	if prefer_align_at_top {
		max_size := ui.Dimension{anchor.w - info.border_height, body.height - anchor.y - anchor.h - info.vertical_padding}
		placements[2] = {
			side            = .South,
			top             = -info.border_width + anchor.y + anchor.h,
			left            = anchor.x,
			fit             = max_size.height - size.height,
			max_size_top    = max_size,
			max_size_bottom = max_size,
			min_size        = {max_size.width, default_min.height},
		}
	} else {
		max_size := ui.Dimension{anchor.w - info.border_height, anchor.y - info.vertical_padding}
		placements[2] = {
			side            = .North,
			top             = max(info.vertical_padding, anchor.y - size.height),
			left            = anchor.x,
			fit             = max_size.height - size.height,
			max_size_top    = max_size,
			max_size_bottom = max_size,
			min_size        = {max_size.width, default_min.height},
		}
	}

	// take first placement that fits or the first with "least bad" fit
	placement := placements[0]
	found := false
	for p in placements do if p.fit >= 0 {
		placement = p
		found = true
		break
	}
	if !found do for p in placements[1:] do if p.fit > placement.fit do placement = p

	// top/bottom placement
	bottom := anchor.y + anchor.h - info.border_height
	height := min(size.height, max(placement.max_size_top.height, placement.max_size_bottom.height))
	align_at_top := height <= placement.max_size_top.height if prefer_align_at_top else height > placement.max_size_bottom.height
	max_size := placement.max_size_top if align_at_top else placement.max_size_bottom

	top, left := placement.top, placement.left
	if placement.side == .North {
		// For NORTH placement, position the details above the anchor
		top = anchor.y - height + info.border_width
	} else if !align_at_top && height > anchor.h {
		top = bottom - height
	}
	if node := eb.code_editor_get_dom_node(o.editor); node != nil {
		// get bounding rectangle of the suggest widget relative to the editor
		editor_box := dom.get_bounding_client_rect(node)
		top -= editor_box.y
		left -= editor_box.x
	}
	apply_top_left(o, {top = top, left = left})

	// For NORTH placement: enable north sash (resize upward from top), disable south (can't resize into the anchor). Also enable west sash
	// for horizontal resizing, consistent with SOUTH placement
	if placement.side == .North do ui.resizable_element_enable_sashes(o.resizable, true, false, false, true)
	else do ui.resizable_element_enable_sashes(o.resizable, !align_at_top, placement.side == .East, align_at_top, placement.side != .East)

	o.resizable.min_size = placement.min_size
	o.resizable.max_size = max_size
	ui.resizable_element_layout(o.resizable, height, min(max_size.width, size.width))
	suggest_details_widget_layout(o.widget, o.resizable.size.width, o.resizable.size.height)
}

@(private = "file")
apply_top_left :: proc(o: ^Suggest_Details_Overlay, top_left: eb.Overlay_Widget_Position_Coordinates) {
	o.top_left = top_left
	eb.code_editor_layout_overlay_widget(o.editor, &o.overlay)
}

// Remote images only from the origins that the settings allow. The options are for documents of this editor and borrow it.
@(private)
suggest_markdown_options :: proc(editor: ^eb.Code_Editor) -> (options: ui.Markdown_View_Options) {
	if eb.code_editor_get_options(editor).markdown_images.allow_all_origins do return
	options.config.remote_images = {data = editor, allowed = proc(data: rawptr, uri: base.Uri) -> bool {
		images := eb.code_editor_get_options(cast(^eb.Code_Editor)data).markdown_images
		// Keep the URL encoded: decoding it can change its authority (`%2F` becomes `/`) and thus its origin.
		return ec.is_markdown_image_allowed(images, base.uri_to_string(uri, allocator = context.temp_allocator))
	}}
	return
}
