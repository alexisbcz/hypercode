// Ported from vscode/src/vs/editor/browser/viewParts/glyphMargin/glyphMargin.ts (MIT)
package editor_browser

import "core:slice"
import "core:strings"
import "hc:dom"
import ec "hc:editor_common"

// A decoration that should be shown along the lines from `start_line_number` to `end_line_number`. The strings are borrowed.
@(private)
Decoration_To_Render :: struct {
	start_line_number, end_line_number: int,
	class_name:                         string,
	tooltip:                            string, // HTML-escaped; "" = none
	z_index:                            int,
}

// `DedupOverlay`: calls `add` for every class name of every visible line once. Reorders `decorations`; `outputs` must have been reset.
@(private)
dedup_overlay_render :: proc(
	visible_start_line_number, visible_end_line_number: int,
	decorations: []Decoration_To_Render,
	outputs: ^Line_Outputs,
	add: proc(data: rawptr, d: Decoration_To_Render, out: ^Overlay_Html),
	data: rawptr = nil,
) {
	// Sort decorations by class name, then by start line and then by end line
	slice.stable_sort_by(decorations, proc(a, b: Decoration_To_Render) -> bool {
		if a.class_name != b.class_name do return a.class_name < b.class_name
		if a.start_line_number != b.start_line_number do return a.start_line_number < b.start_line_number
		return a.end_line_number < b.end_line_number
	})
	prev_class_name := ""
	prev_end_line_index := 0
	for d in decorations {
		start_line_index := max(d.start_line_number, visible_start_line_number) - visible_start_line_number
		end_line_index := min(d.end_line_number, visible_end_line_number) - visible_start_line_number
		if prev_class_name == d.class_name {
			// Here we avoid rendering the same class name multiple times on the same line
			start_line_index = max(prev_end_line_index + 1, start_line_index)
			prev_end_line_index = max(prev_end_line_index, end_line_index)
		} else {
			prev_class_name = d.class_name
			prev_end_line_index = end_line_index
		}
		for i in start_line_index ..= prev_end_line_index do add(data, d, &outputs.lines[i])
	}
}

// `IWidgetData`
Glyph_Margin_Widget_Data :: struct {
	widget:      ^Glyph_Margin_Widget, // borrowed
	id:          string, // borrowed from the widget
	preference:  Glyph_Margin_Widget_Position,
	dom_node:    ^dom.Element, // belongs to the widget
	render_info: Maybe(Glyph_Margin_Render_Info), // where to show the widget; nil when it is not visible
}

Glyph_Margin_Render_Info :: struct {
	line_number: int,
	lane_index:  int,
}

@(private = "file")
Decoration_Based_Glyph :: struct {
	line_number:         int,
	lane_index:          int,
	combined_class_name: string, // owned
}

// Icons in the glyph margin, from decorations and widgets. End it with view_part_destroy.
Glyph_Margin_Widgets :: struct {
	using part:                         View_Part,
	dom_node:                           ^dom.Element,
	line_height:                        f64,
	glyph_margin:                       bool,
	glyph_margin_left:                  f64,
	glyph_margin_width:                 f64,
	glyph_margin_decoration_lane_count: int,
	managed_dom_nodes:                  [dynamic]^dom.Element, // owned
	decoration_glyphs_to_render:        [dynamic]Decoration_Based_Glyph,
	widgets:                            [dynamic]^Glyph_Margin_Widget_Data, // owned
}

glyph_margin_widgets_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^Glyph_Margin_Widgets {
	g := new(Glyph_Margin_Widgets)
	view_part_init(&g.part, g, ctx)
	g.managed_dom_nodes.allocator = context.allocator
	g.decoration_glyphs_to_render.allocator = context.allocator
	g.widgets.allocator = context.allocator
	g.dom_node = vp_div(vp_document(doc), "glyph-margin-widgets")
	dom.style_set(g.dom_node, .Position, "absolute")
	dom.style_set_px(g.dom_node, .Top, 0)
	read_options(g)

	vp_render_after_changes(&g.handler)
	g.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		read_options(cast(^Glyph_Margin_Widgets)data)
		return true
	}
	g.on_decorations_changed = vp_render_after_decorations_changed
	g.prepare_render = prepare_render
	g.render = render
	g.destroy = proc(data: rawptr) {
		g := cast(^Glyph_Margin_Widgets)data
		clear_decoration_glyphs(g)
		delete(g.decoration_glyphs_to_render)
		for n in g.managed_dom_nodes do dom.destroy(n)
		delete(g.managed_dom_nodes)
		// Widgets outlive the view, so detach their dom nodes
		vp_detach_children(g.dom_node)
		for w in g.widgets do free(w)
		delete(g.widgets)
		vp_destroy_node(&g.dom_node)
		free(g)
	}
	return g
}

@(private = "file")
read_options :: proc(g: ^Glyph_Margin_Widgets) {
	options := g.ctx.configuration.options
	g.line_height = options.line_height
	g.glyph_margin = options.glyph_margin
	g.glyph_margin_left = f64(options.layout_info.glyph_margin_left)
	g.glyph_margin_width = f64(options.layout_info.glyph_margin_width)
	g.glyph_margin_decoration_lane_count = options.layout_info.glyph_margin_decoration_lane_count
}

@(private = "file")
clear_decoration_glyphs :: proc(g: ^Glyph_Margin_Widgets) {
	for d in g.decoration_glyphs_to_render do delete(d.combined_class_name)
	clear(&g.decoration_glyphs_to_render)
}

// In the order they were added. Borrowed until a widget is added or removed.
glyph_margin_widgets_get_widgets :: proc(g: ^Glyph_Margin_Widgets) -> []^Glyph_Margin_Widget_Data {return g.widgets[:]}

@(private = "file")
find_widget :: proc(g: ^Glyph_Margin_Widgets, widget: ^Glyph_Margin_Widget) -> (int, bool) {
	id := widget.get_id(widget.data)
	for w, i in g.widgets do if w.id == id do return i, true
	return 0, false
}

// The widget and its node stay with the caller, who removes the widget before freeing them.
glyph_margin_widgets_add_widget :: proc(g: ^Glyph_Margin_Widgets, widget: ^Glyph_Margin_Widget) {
	data: ^Glyph_Margin_Widget_Data
	if i, ok := find_widget(g, widget); ok {
		data = g.widgets[i]
	} else {
		data = new(Glyph_Margin_Widget_Data)
		append(&g.widgets, data)
	}
	data^ = {
		widget     = widget,
		id         = widget.get_id(widget.data),
		preference = widget.get_position(widget.data),
		dom_node   = widget.get_dom_node(widget.data),
	}
	dom.style_set(data.dom_node, .Position, "absolute")
	dom.style_set(data.dom_node, .Display, "none")
	dom.set_attribute(data.dom_node, "widgetId", data.id)
	dom.append_child(g.dom_node, data.dom_node)
	ec.view_event_handler_set_should_render(&g.handler)
}

// False if nothing changed.
glyph_margin_widgets_set_widget_position :: proc(g: ^Glyph_Margin_Widgets, widget: ^Glyph_Margin_Widget, preference: Glyph_Margin_Widget_Position) -> bool {
	i, ok := find_widget(g, widget)
	if !ok || g.widgets[i].preference == preference do return false
	g.widgets[i].preference = preference
	ec.view_event_handler_set_should_render(&g.handler)
	return true
}

glyph_margin_widgets_remove_widget :: proc(g: ^Glyph_Margin_Widgets, widget: ^Glyph_Margin_Widget) {
	i, ok := find_widget(g, widget)
	if !ok do return
	data := g.widgets[i]
	ordered_remove(&g.widgets, i)
	dom.remove(data.dom_node)
	free(data)
	ec.view_event_handler_set_should_render(&g.handler)
}

// A request to render a decoration or a widget in the glyph margin at a certain location.
@(private = "file")
Glyph_Render_Request :: struct {
	line_number: int,
	lane_index:  int,
	z_index:     int,
	class_name:  string, // of a decoration
	widget:      ^Glyph_Margin_Widget_Data, // nil for a decoration
}

@(private = "file")
lane_index_at :: proc(g: ^Glyph_Margin_Widgets, view_line_number: int, lane: ec.Glyph_Margin_Lane) -> int {
	model_position := vp_convert_view_position_to_model_position(g.ctx, {view_line_number, 0})
	lanes, count := ec.glyph_margin_lanes_model_get_lanes_at_line(&g.ctx.view_model.glyph_lanes, model_position.line_number)
	for l, i in lanes[:count] do if l == lane do return i
	return -1
}

@(private = "file")
collect_sorted_glyph_render_requests :: proc(g: ^Glyph_Margin_Widgets, ctx: ^Rendering_Context) -> []Glyph_Render_Request {
	requests := make([dynamic]Glyph_Render_Request, context.temp_allocator)
	visible_start_line_number, visible_end_line_number := ctx.visible_range.start_line_number, ctx.visible_range.end_line_number

	for d in rendering_context_get_decorations_in_viewport(ctx) {
		if d.options.glyph_margin_class_name == "" do continue
		lane := ec.Glyph_Margin_Lane.Center
		if options, ok := d.options.glyph_margin.?; ok && options.position != {} do lane = options.position
		for line_number in max(d.range.start_line_number, visible_start_line_number) ..= min(d.range.end_line_number, visible_end_line_number) {
			append(&requests, Glyph_Render_Request{line_number, lane_index_at(g, line_number, lane), d.options.z_index, d.options.glyph_margin_class_name, nil})
		}
	}

	c := g.ctx.view_model.coordinates_converter
	for w in g.widgets {
		range := c.convert_model_range_to_view_range(c.data, w.preference.range)
		start, end := range.start_line_number, range.end_line_number
		// The widget is not in the viewport
		if start == 0 || end == 0 || end < visible_start_line_number || start > visible_end_line_number do continue
		// The widget is in the viewport, find a good line for it
		line_number := max(start, visible_start_line_number)
		append(&requests, Glyph_Render_Request{line_number, lane_index_at(g, line_number, w.preference.lane), w.preference.z_index, "", w})
	}

	// sort requests by line number ASC, lane ASC, z-index DESC, type DESC (widgets first), class name ASC
	// don't change this sort unless you understand `prepare_render` below.
	slice.stable_sort_by(requests[:], proc(a, b: Glyph_Render_Request) -> bool {
		if a.line_number != b.line_number do return a.line_number < b.line_number
		if a.lane_index != b.lane_index do return a.lane_index < b.lane_index
		if a.z_index != b.z_index do return a.z_index > b.z_index
		if (a.widget != nil) != (b.widget != nil) do return a.widget != nil
		return a.class_name < b.class_name
	})
	return requests[:]
}

// Stores render information in each widget's `render_info` and in `decoration_glyphs_to_render`.
@(private = "file")
prepare_render :: proc(data: rawptr, ctx: ^Rendering_Context) {
	g := cast(^Glyph_Margin_Widgets)data
	clear_decoration_glyphs(g)
	if !g.glyph_margin do return
	for w in g.widgets do w.render_info = nil

	requests := collect_sorted_glyph_render_requests(g, ctx)
	for len(requests) > 0 {
		// Requests are sorted by line number and lane, so we read all requests for this particular location
		winner := requests[0]
		count := 1
		for count < len(requests) && requests[count].line_number == winner.line_number && requests[count].lane_index == winner.lane_index do count += 1
		at_location := requests[:count]
		requests = requests[count:]

		if winner.widget != nil {
			// widgets cannot be combined
			winner.widget.render_info = Glyph_Margin_Render_Info{winner.line_number, winner.lane_index}
			continue
		}
		// Combine all decorations with the same z-index. They are sorted by class name, so duplicates are next to each other.
		class_names := make([dynamic]string, context.temp_allocator)
		for r in at_location {
			if r.z_index != winner.z_index || r.widget != nil do break
			if len(class_names) == 0 || slice.last(class_names[:]) != r.class_name do append(&class_names, r.class_name)
		}
		append(&g.decoration_glyphs_to_render, Decoration_Based_Glyph{winner.line_number, winner.lane_index, strings.join(class_names[:], " ")})
	}
}

@(private = "file")
render :: proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
	g := cast(^Glyph_Margin_Widgets)data
	if !g.glyph_margin {
		for w in g.widgets do dom.style_set(w.dom_node, .Display, "none")
		for n in g.managed_dom_nodes do dom.destroy(n)
		clear(&g.managed_dom_nodes)
		return
	}

	width := vp_round(g.glyph_margin_width / f64(g.glyph_margin_decoration_lane_count))
	top_of :: proc(ctx: ^Restricted_Rendering_Context, line_number: int) -> (top: f64, ok: bool) {
		index := line_number - ctx.viewport_data.start_line_number
		if index < 0 || index >= len(ctx.viewport_data.relative_vertical_offset) do return
		return ctx.viewport_data.relative_vertical_offset[index], true
	}

	// Render widgets
	for w in g.widgets {
		info, visible := w.render_info.?
		if !visible {
			dom.style_set(w.dom_node, .Display, "none")
			continue
		}
		dom.style_set(w.dom_node, .Display, "block")
		if top, ok := top_of(ctx, info.line_number); ok do dom.style_set_px(w.dom_node, .Top, top)
		dom.style_set_px(w.dom_node, .Left, g.glyph_margin_left + f64(info.lane_index) * g.line_height)
		dom.style_set_px(w.dom_node, .Width, width)
		dom.style_set_px(w.dom_node, .Height, g.line_height)
	}

	// Render decorations, reusing previous dom nodes as possible
	for d, i in g.decoration_glyphs_to_render {
		if i == len(g.managed_dom_nodes) {
			n := vp_div(g.dom_node.doc)
			append(&g.managed_dom_nodes, n)
			dom.append_child(g.dom_node, n)
		}
		n := g.managed_dom_nodes[i]
		dom.set_class_name(n, strings.concatenate({"cgmr codicon ", d.combined_class_name}, context.temp_allocator))
		dom.style_set(n, .Position, "absolute")
		if top, ok := top_of(ctx, d.line_number); ok do dom.style_set_px(n, .Top, top)
		dom.style_set_px(n, .Left, g.glyph_margin_left + f64(d.lane_index) * g.line_height)
		dom.style_set_px(n, .Width, width)
		dom.style_set_px(n, .Height, rendering_context_get_line_height_for_line_number(ctx, d.line_number))
	}

	// remove extra dom nodes
	for len(g.managed_dom_nodes) > len(g.decoration_glyphs_to_render) do dom.destroy(pop(&g.managed_dom_nodes))
}
