// Ported from vscode/src/vs/editor/browser/viewParts/editorScrollbar/editorScrollbar.ts (MIT)
package editor_browser

import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

// The editor scrollbar, built on the scrollable element, that sits beside the minimap. End it with view_part_destroy.
Editor_Scrollbar :: struct {
	using part:         View_Part,
	scrollbar:          ^ui.Scrollable_Element,
	scrollbar_dom_node: ^dom.Element,
	view_dom_node:      ^dom.Element,
}

// `lines_content` goes into the scrollbar's node; the caller takes it out before the scrollbar is destroyed.
editor_scrollbar_create :: proc(ctx: ^ec.View_Context, lines_content, view_dom_node, overflow_guard_dom_node: ^dom.Element) -> ^Editor_Scrollbar {
	s := new(Editor_Scrollbar)
	view_part_init(&s.part, s, ctx)
	s.view_dom_node = view_dom_node
	options := ctx.configuration.options
	o := options.scrollbar
	s.scrollbar = ui.smooth_scrollable_element_create(lines_content, {
		listen_on_dom_node             = view_dom_node,
		class_name                     = class_name(ctx),
		use_shadows                    = false,
		lazy_render                    = true,
		vertical                       = o.vertical,
		horizontal                     = o.horizontal,
		vertical_has_arrows            = o.vertical_has_arrows,
		horizontal_has_arrows          = o.horizontal_has_arrows,
		vertical_scrollbar_size        = f64(o.vertical_scrollbar_size),
		vertical_slider_size           = f64(o.vertical_slider_size),
		horizontal_scrollbar_size      = f64(o.horizontal_scrollbar_size),
		horizontal_slider_size         = f64(o.horizontal_slider_size),
		handle_mouse_wheel             = o.handle_mouse_wheel,
		always_consume_mouse_wheel     = o.always_consume_mouse_wheel,
		arrow_size                     = f64(o.arrow_size),
		mouse_wheel_scroll_sensitivity = options.mouse_wheel_scroll_sensitivity,
		fast_scroll_sensitivity        = options.fast_scroll_sensitivity,
		scroll_predominant_axis        = options.scroll_predominant_axis,
		scroll_by_page                 = o.scroll_by_page,
		inertial_scroll                = options.inertial_scroll,
	}, ec.view_layout_get_scrollable(ctx.view_layout))
	s.scrollbar_dom_node = ui.scrollable_element_get_dom_node(s.scrollbar)
	part_fingerprints_write(s.scrollbar_dom_node, .Scrollable_Element)
	dom.style_set(s.scrollbar_dom_node, .Position, "absolute")
	set_layout(s)

	// Something that focuses an element in a zone widget reveals that element, which unexpectedly scrolls one of these nodes.
	for n in ([?]^dom.Element{view_dom_node, lines_content, overflow_guard_dom_node, s.scrollbar_dom_node}) {
		base.store_add(&s.store, dom.add_listener(n, .Scroll, s, on_desperate_reveal))
	}

	s.on_configuration_changed = on_configuration_changed
	s.on_scroll_changed = proc(_: rawptr, _: ec.View_Scroll_Changed_Event) -> bool {return true}
	s.on_theme_changed = proc(data: rawptr, _: ec.View_Theme_Changed_Event) -> bool {
		s := cast(^Editor_Scrollbar)data
		ui.scrollable_element_update_class_name(s.scrollbar, class_name(s.ctx))
		return true
	}
	s.render = proc(data: rawptr, _: ^Restricted_Rendering_Context) {ui.scrollable_element_render_now((cast(^Editor_Scrollbar)data).scrollbar)}
	s.destroy = proc(data: rawptr) {
		s := cast(^Editor_Scrollbar)data
		ui.scrollable_element_destroy(s.scrollbar)
		free(s)
	}
	return s
}

@(private = "file")
class_name :: proc(ctx: ^ec.View_Context) -> string {
	return strings.concatenate({"editor-scrollable ", theme_type_class_name(ec.editor_theme_type(&ctx.theme))}, context.temp_allocator)
}

// Turns the scroll offset of the node into one of the editor.
@(private = "file")
on_desperate_reveal :: proc(data: rawptr, e: ^dom.Event) {
	s := cast(^Editor_Scrollbar)data
	n := e.current_target
	new_scroll_position: base.New_Scroll_Position
	if delta := dom.scroll_top(n); delta != 0 {
		new_scroll_position.scroll_top = ec.view_layout_get_current_scroll_top(s.ctx.view_layout) + delta
		dom.set_scroll_top(n, 0)
	}
	if n == s.view_dom_node {
		if delta := dom.scroll_left(n); delta != 0 {
			new_scroll_position.scroll_left = ec.view_layout_get_current_scroll_left(s.ctx.view_layout) + delta
			dom.set_scroll_left(n, 0)
		}
	}
	ec.view_layout_set_scroll_position(s.ctx.view_layout, new_scroll_position, .Immediate)
}

@(private = "file")
set_layout :: proc(s: ^Editor_Scrollbar) {
	options := s.ctx.configuration.options
	layout_info := &options.layout_info
	width := layout_info.content_width
	if options.minimap.side == .Right do width += layout_info.minimap.minimap_width
	dom.style_set_px(s.scrollbar_dom_node, .Left, f64(layout_info.content_left))
	dom.style_set_px(s.scrollbar_dom_node, .Width, f64(width))
	dom.style_set_px(s.scrollbar_dom_node, .Height, f64(layout_info.height))
}

editor_scrollbar_get_overview_ruler_layout_info :: proc(s: ^Editor_Scrollbar) -> ui.Overview_Ruler_Layout_Info {
	return ui.scrollable_element_get_overview_ruler_layout_info(s.scrollbar)
}

editor_scrollbar_get_dom_node :: proc(s: ^Editor_Scrollbar) -> ^dom.Element {return s.scrollbar_dom_node}

editor_scrollbar_delegate_vertical_scrollbar_pointer_down :: proc(s: ^Editor_Scrollbar, browser_event: ^dom.Event) {
	ui.scrollable_element_delegate_vertical_scrollbar_pointer_down(s.scrollbar, browser_event)
}

editor_scrollbar_delegate_scroll_from_mouse_wheel_event :: proc(s: ^Editor_Scrollbar, browser_event: ^ui.Standard_Wheel_Event) {
	ui.scrollable_element_delegate_scroll_from_mouse_wheel_event(s.scrollbar, browser_event.browser_event)
}

@(private = "file")
on_configuration_changed :: proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
	s := cast(^Editor_Scrollbar)data
	has_changed :: ec.view_configuration_changed_event_has_changed
	if has_changed(e, .Scrollbar) || has_changed(e, .Mouse_Wheel_Scroll_Sensitivity) || has_changed(e, .Fast_Scroll_Sensitivity) {
		options := s.ctx.configuration.options
		o := options.scrollbar
		ui.scrollable_element_update_options(s.scrollbar, {
			vertical                       = o.vertical,
			horizontal                     = o.horizontal,
			vertical_scrollbar_size        = f64(o.vertical_scrollbar_size),
			horizontal_scrollbar_size      = f64(o.horizontal_scrollbar_size),
			scroll_by_page                 = o.scroll_by_page,
			handle_mouse_wheel             = o.handle_mouse_wheel,
			mouse_wheel_scroll_sensitivity = options.mouse_wheel_scroll_sensitivity,
			fast_scroll_sensitivity        = options.fast_scroll_sensitivity,
			scroll_predominant_axis        = options.scroll_predominant_axis,
		})
	}
	if has_changed(e, .Layout_Info) do set_layout(s)
	return true
}
