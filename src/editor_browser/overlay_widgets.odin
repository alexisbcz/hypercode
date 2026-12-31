// Ported from vscode/src/vs/editor/browser/viewParts/overlayWidgets/overlayWidgets.ts (MIT)
package editor_browser

import "core:slice"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

@(private = "file")
CSS :: `
.monaco-editor .overlayWidgets {
	position: absolute;
	top: 0;
	left:0;
}
`

@(private = "file")
Widget_Data :: struct {
	widget:     ^Overlay_Widget,
	id:         string, // borrowed from the widget
	dom_node:   ^dom.Element, // belongs to the widget
	preference: Overlay_Widget_Placement,
	stack:      Maybe(int),
}

// Renders the overlay widgets: floating widgets positioned in the editor's viewport, such as the find widget. The view owns it: end
// it with view_part_destroy.
View_Overlay_Widgets :: struct {
	using part:                           View_Part,
	view_dom_node:                        ^dom.Element,
	dom_node:                             ^dom.Element,
	overflowing_overlay_widgets_dom_node: ^dom.Element,
	widgets:                              [dynamic]Widget_Data, // in the order in which they were added
	view_dom_node_rect:                   ui.Dom_Node_Page_Position,
	vertical_scrollbar_width:             f64,
	minimap_width:                        f64,
	horizontal_scrollbar_height:          f64,
	editor_height:                        f64,
	editor_width:                         f64,
}

view_overlay_widgets_create :: proc(ctx: ^ec.View_Context, view_dom_node: ^dom.Element) -> ^View_Overlay_Widgets {
	v := new(View_Overlay_Widgets)
	view_part_init(&v.part, v, ctx)
	v.view_dom_node = view_dom_node
	v.widgets.allocator = context.allocator
	read_layout(v)

	v.dom_node = dom.create_element(view_dom_node.doc, "div")
	part_fingerprints_write(v.dom_node, .Overlay_Widgets)
	dom.set_class_name(v.dom_node, "overlayWidgets")
	v.overflowing_overlay_widgets_dom_node = dom.create_element(view_dom_node.doc, "div")
	part_fingerprints_write(v.overflowing_overlay_widgets_dom_node, .Overflowing_Overlay_Widgets)
	dom.set_class_name(v.overflowing_overlay_widgets_dom_node, "overflowingOverlayWidgets")

	v.on_configuration_changed = proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
		read_layout(cast(^View_Overlay_Widgets)data)
		return true
	}
	v.prepare_render = proc(data: rawptr, ctx: ^Rendering_Context) {
		v := cast(^View_Overlay_Widgets)data
		v.view_dom_node_rect = ui.get_dom_node_page_position(v.view_dom_node)
	}
	v.render = render
	v.destroy = proc(data: rawptr) {
		v := cast(^View_Overlay_Widgets)data
		// Widgets outlive the view.
		for w in v.widgets {
			if w.dom_node.parent == v.dom_node || w.dom_node.parent == v.overflowing_overlay_widgets_dom_node do dom.remove(w.dom_node)
		}
		delete(v.widgets)
		dom.destroy(v.dom_node)
		dom.destroy(v.overflowing_overlay_widgets_dom_node)
		free(v)
	}
	return v
}

view_overlay_widgets_get_dom_node :: proc(v: ^View_Overlay_Widgets) -> ^dom.Element {return v.dom_node}

@(private = "file")
read_layout :: proc(v: ^View_Overlay_Widgets) {
	layout := &v.ctx.configuration.options.layout_info
	v.vertical_scrollbar_width = f64(layout.vertical_scrollbar_width)
	v.minimap_width = f64(layout.minimap.minimap_width)
	v.horizontal_scrollbar_height = f64(layout.horizontal_scrollbar_height)
	v.editor_height = f64(layout.height)
	v.editor_width = f64(layout.width)
}

@(private = "file")
widget_can_overflow :: proc(v: ^View_Overlay_Widgets, widget: ^Overlay_Widget) -> bool {
	return widget.allow_editor_overflow && v.ctx.configuration.options.allow_overflow
}

@(private = "file")
find :: proc(v: ^View_Overlay_Widgets, id: string) -> int {
	for w, i in v.widgets do if w.id == id do return i
	return -1
}

// The widget, its id and its node must stay alive until it is removed.
view_overlay_widgets_add_widget :: proc(v: ^View_Overlay_Widgets, widget: ^Overlay_Widget) {
	node := widget.get_dom_node(widget.data)
	data := Widget_Data{widget = widget, id = widget.get_id(widget.data), dom_node = node}
	if i := find(v, data.id); i >= 0 do v.widgets[i] = data
	else do append(&v.widgets, data)

	// This is sync because a widget wants to be in the dom
	dom.style_set(node, .Position, "absolute")
	dom.set_attribute(node, "widgetId", data.id)
	dom.append_child(v.overflowing_overlay_widgets_dom_node if widget_can_overflow(v, widget) else v.dom_node, node)

	ec.view_event_handler_set_should_render(&v.handler)
	update_max_min_width(v)
}

// Returns true if something changed.
view_overlay_widgets_set_widget_position :: proc(v: ^View_Overlay_Widgets, widget: ^Overlay_Widget, position: Maybe(Overlay_Widget_Position)) -> bool {
	i := find(v, widget.get_id(widget.data))
	if i < 0 do return false
	data := &v.widgets[i]
	p := position.? or_else {}
	if data.preference == p.preference && data.stack == p.stack_ordinal {
		update_max_min_width(v)
		return false
	}
	if p.preference == nil && data.preference != nil do dom.style_remove(data.dom_node, .Top)
	data.preference, data.stack = p.preference, p.stack_ordinal
	ec.view_event_handler_set_should_render(&v.handler)
	update_max_min_width(v)
	return true
}

// Detaches the node of the widget.
view_overlay_widgets_remove_widget :: proc(v: ^View_Overlay_Widgets, widget: ^Overlay_Widget) {
	i := find(v, widget.get_id(widget.data))
	if i < 0 do return
	node := v.widgets[i].dom_node
	ordered_remove(&v.widgets, i)
	if node.parent != nil do dom.remove(node)
	ec.view_event_handler_set_should_render(&v.handler)
	update_max_min_width(v)
}

@(private = "file")
update_max_min_width :: proc(v: ^View_Overlay_Widgets) {
	result := 0.0
	for w in v.widgets do if w.widget.get_min_content_width_in_px != nil {
		result = max(result, w.widget.get_min_content_width_in_px(w.widget.data))
	}
	ec.view_layout_set_overlay_widgets_min_width(v.ctx.view_layout, result)
}

@(private = "file")
render_widget :: proc(v: ^View_Overlay_Widgets, w: Widget_Data, stack_coordinates: ^[Overlay_Widget_Position_Preference]f64) {
	node := w.dom_node
	stack, is_stacked := w.stack.?
	_ = stack
	switch p in w.preference {
	case nil: // placed by its owner, for example by a view zone
	case Overlay_Widget_Position_Preference:
		switch p {
		case .Top_Right_Corner, .Bottom_Right_Corner:
			if is_stacked {
				dom.style_set_px(node, .Top, stack_coordinates[p])
				stack_coordinates[p] += dom.client_width(node)
			} else {
				top := 0.0
				if p == .Bottom_Right_Corner do top = v.editor_height - dom.client_height(node) - 2 * v.horizontal_scrollbar_height
				dom.style_set_px(node, .Top, top)
				dom.style_set_px(node, .Right, 2 * v.vertical_scrollbar_width + v.minimap_width)
			}
		case .Top_Center:
			dom.style_set(node, .Right, "50%")
			if is_stacked {
				dom.style_set_px(node, .Top, stack_coordinates[p])
				stack_coordinates[p] += dom.client_height(node)
			} else {
				dom.style_set_px(node, .Top, 0)
			}
		}
	case Overlay_Widget_Position_Coordinates:
		if v.ctx.configuration.options.fixed_overflow_widgets && widget_can_overflow(v, w.widget) {
			// top, left are computed relative to the editor and we need them relative to the window
			dom.style_set_px(node, .Top, p.top + v.view_dom_node_rect.top)
			dom.style_set_px(node, .Left, p.left + v.view_dom_node_rect.left)
			dom.style_set(node, .Position, "fixed")
		} else {
			dom.style_set_px(node, .Top, p.top)
			dom.style_set_px(node, .Left, p.left)
			dom.style_set(node, .Position, "absolute")
		}
	}
}

@(private = "file")
render :: proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
	v := cast(^View_Overlay_Widgets)data
	dom.style_set_px(v.dom_node, .Width, v.editor_width)
	sorted := slice.clone(v.widgets[:], context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: Widget_Data) -> bool {return (a.stack.? or_else 0) < (b.stack.? or_else 0)})
	stack_coordinates: [Overlay_Widget_Position_Preference]f64
	for w in sorted do render_widget(v, w, &stack_coordinates)
}

@(init, private = "file")
register :: proc "contextless" () {ui.register_widget_css("editor-overlay-widgets", CSS)}
