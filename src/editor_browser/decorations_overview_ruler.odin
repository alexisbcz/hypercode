// Ported from vscode/src/vs/editor/browser/viewParts/overviewRuler/decorationsOverviewRuler.ts (MIT)
package editor_browser

import "core:math"
import "core:slice"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
Settings :: struct {
	line_height:            f64,
	pixel_ratio:            f64,
	overview_ruler_lanes:   int,
	render_border:          bool,
	border_color:           Maybe(base.Color),
	hide_cursor:            bool,
	cursor_color_single:    Maybe(base.Color),
	cursor_color_primary:   Maybe(base.Color),
	cursor_color_secondary: Maybe(base.Color),
	theme_type:             platform.Color_Scheme,
	background_color:       Maybe(base.Color),
	position:               ec.Overview_Ruler_Position,
	canvas_width:           int,
	canvas_height:          int,
	x, w:                   [8]int, // by the bits of Overview_Ruler_Lane
}

@(private = "file")
settings_create :: proc(ctx: ^ec.View_Context) -> Settings {
	options := ctx.configuration.options
	cursor_color :: proc(theme: ^ec.Editor_Theme, id: string) -> Maybe(base.Color) {
		color, ok := vp_theme_color(theme, id)
		if !ok do return nil
		return base.color_transparent(color, 0.7)
	}
	s := Settings {
		line_height            = options.line_height,
		pixel_ratio            = options.pixel_ratio,
		overview_ruler_lanes   = options.overview_ruler_lanes,
		render_border          = options.overview_ruler_border,
		border_color           = ec.editor_theme_get_color(&ctx.theme, ec.EDITOR_OVERVIEW_RULER_BORDER),
		hide_cursor            = options.hide_cursor_in_overview_ruler,
		cursor_color_single    = cursor_color(&ctx.theme, ec.EDITOR_CURSOR_FOREGROUND),
		cursor_color_primary   = cursor_color(&ctx.theme, ec.EDITOR_MULTI_CURSOR_PRIMARY_FOREGROUND),
		cursor_color_secondary = cursor_color(&ctx.theme, ec.EDITOR_MULTI_CURSOR_SECONDARY_FOREGROUND),
		theme_type             = ec.editor_theme_type(&ctx.theme),
		background_color       = ec.editor_theme_get_color(&ctx.theme, ec.EDITOR_OVERVIEW_RULER_BACKGROUND),
		position               = options.layout_info.overview_ruler,
	}
	if s.background_color == nil && options.minimap.enabled && options.minimap.side == .Right {
		s.background_color = ec.tokenization_registry_get_default_background(&ec.tokenization_registry)
	}
	if s.overview_ruler_lanes != 0 { // 0: the overview ruler is off
		s.canvas_width = int(f64(s.position.width) * s.pixel_ratio)
		s.canvas_height = int(f64(s.position.height) * s.pixel_ratio)
	}
	init_lanes(&s, 1)
	return s
}

@(private = "file")
init_lanes :: proc(s: ^Settings, canvas_left_offset: int) {
	remaining := s.canvas_width - canvas_left_offset
	left, center, right: int // widths
	switch {
	case s.overview_ruler_lanes >= 3:
		left = math.floor_div(remaining, 3)
		right = left
		center = remaining - left - right
	case s.overview_ruler_lanes == 2:
		// The center belongs to the left lane
		left = math.floor_div(remaining, 2)
		right = remaining - left
	case:
		for lanes in 1 ..< 8 do s.x[lanes], s.w[lanes] = canvas_left_offset, remaining
		return
	}
	for lanes in 1 ..< 8 {
		has_left, has_center, has_right := lanes & 1 != 0, lanes & 2 != 0, lanes & 4 != 0
		if s.overview_ruler_lanes == 2 && has_center do has_left = true
		start := 0 if has_left else left if has_center else left + center
		end := left + center + right if has_right else left + center if has_center else left
		s.x[lanes], s.w[lanes] = canvas_left_offset + start, end - start
	}
}

@(private = "file")
MIN_DECORATION_HEIGHT :: 6

@(private = "file")
Cursor :: struct {
	position: ec.Position,
	color:    Maybe(base.Color),
}

@(private = "file")
Should_Render_Value :: enum u8 {
	Not_Needed,
	Maybe,
	Needed,
}

// The ruler next to the editor scrollbar with the cursors and the decorations. End it with view_part_destroy.
Decorations_Overview_Ruler :: struct {
	using part:                View_Part,
	actual_should_render:      Should_Render_Value,
	dom_node:                  ^dom.Element,
	frame:                     Canvas_Frame,
	settings:                  Settings,
	cursor_positions:          [dynamic]Cursor,
	rendered_cursor_positions: [dynamic]Cursor,
	rendered_decorations:      []ec.Overview_Ruler_Decorations_Group, // owned
}

decorations_overview_ruler_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^Decorations_Overview_Ruler {
	r := new(Decorations_Overview_Ruler)
	view_part_init(&r.part, r, ctx)
	r.cursor_positions.allocator = context.allocator
	r.rendered_cursor_positions.allocator = context.allocator

	r.dom_node = dom.create_element(vp_document(doc), "canvas")
	dom.set_class_name(r.dom_node, "decorationsOverviewRuler")
	dom.style_set(r.dom_node, .Position, "absolute")
	vp_set_layer_hinting(r.dom_node, true)
	dom.style_set(r.dom_node, .Contain, "size")
	dom.set_attribute(r.dom_node, "aria-hidden", "true")
	canvas_frame_init(&r.frame, r.dom_node)

	r.settings = settings_create(ctx)
	apply_settings(r)
	base.store_add(&r.store, base.subscribe(&ec.tokenization_registry.on_did_change, r, proc(data: rawptr, e: ec.Tokenization_Support_Changed_Event) {
		r := cast(^Decorations_Overview_Ruler)data
		if e.changed_color_map && update_settings(r) do render(r)
	}))
	append(&r.cursor_positions, Cursor{{1, 1}, r.settings.cursor_color_single})

	r.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		r := cast(^Decorations_Overview_Ruler)data
		return update_settings(r) && mark(r, .Needed)
	}
	r.on_theme_changed = proc(data: rawptr, _: ec.View_Theme_Changed_Event) -> bool {
		r := cast(^Decorations_Overview_Ruler)data
		return update_settings(r) && mark(r, .Needed)
	}
	r.on_cursor_state_changed = proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
		r := cast(^Decorations_Overview_Ruler)data
		clear(&r.cursor_positions)
		for selection, i in e.selections {
			color := r.settings.cursor_color_single
			if len(e.selections) > 1 do color = r.settings.cursor_color_primary if i == 0 else r.settings.cursor_color_secondary
			append(&r.cursor_positions, Cursor{ec.selection_get_position(selection), color})
		}
		slice.stable_sort_by(r.cursor_positions[:], proc(a, b: Cursor) -> bool {return ec.position_compare(a.position, b.position) < 0})
		return mark(r, .Maybe)
	}
	r.on_decorations_changed = proc(data: rawptr, e: ec.View_Decorations_Changed_Event) -> bool {
		return e.affects_overview_ruler && mark(cast(^Decorations_Overview_Ruler)data, .Maybe)
	}
	r.on_flushed = proc(data: rawptr, _: ec.View_Flushed_Event) -> bool {return mark(cast(^Decorations_Overview_Ruler)data, .Needed)}
	r.on_scroll_changed = proc(data: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {
		return e.scroll_height_changed && mark(cast(^Decorations_Overview_Ruler)data, .Needed)
	}
	r.on_zones_changed = proc(data: rawptr, _: ec.View_Zones_Changed_Event) -> bool {return mark(cast(^Decorations_Overview_Ruler)data, .Needed)}

	r.render = proc(data: rawptr, _: ^Restricted_Rendering_Context) {
		r := cast(^Decorations_Overview_Ruler)data
		render(r)
		r.actual_should_render = .Not_Needed
	}
	r.destroy = proc(data: rawptr) {
		r := cast(^Decorations_Overview_Ruler)data
		vp_destroy_node(&r.dom_node)
		canvas_frame_destroy(&r.frame)
		ec.overview_ruler_decorations_groups_destroy(r.rendered_decorations)
		delete(r.cursor_positions)
		delete(r.rendered_cursor_positions)
		free(r)
	}
	return r
}

decorations_overview_ruler_get_dom_node :: proc(r: ^Decorations_Overview_Ruler) -> ^dom.Element {return r.dom_node}

@(private = "file")
mark :: proc(r: ^Decorations_Overview_Ruler, value: Should_Render_Value) -> bool {
	// A change that certainly shows is not taken back by one that may show
	r.actual_should_render = max(r.actual_should_render, value)
	return true
}

@(private = "file")
update_settings :: proc(r: ^Decorations_Overview_Ruler) -> bool {
	new_settings := settings_create(r.ctx)
	if r.settings == new_settings do return false
	r.settings = new_settings
	apply_settings(r)
	return true
}

@(private = "file")
apply_settings :: proc(r: ^Decorations_Overview_Ruler) {
	position := r.settings.position
	dom.style_set_px(r.dom_node, .Top, f64(position.top))
	dom.style_set_px(r.dom_node, .Right, f64(position.right))
	dom.style_set_px(r.dom_node, .Width, f64(position.width))
	dom.style_set_px(r.dom_node, .Height, f64(position.height))
	canvas_frame_set_size(&r.frame, r.settings.canvas_width, r.settings.canvas_height)
}

@(private = "file")
render :: proc(r: ^Decorations_Overview_Ruler) {
	s := &r.settings
	if s.overview_ruler_lanes == 0 {
		// overview ruler is off
		if color, ok := s.background_color.?; ok do dom.style_set(r.dom_node, .Background_Color, vp_color_css(color))
		else do dom.style_remove(r.dom_node, .Background_Color)
		dom.style_set(r.dom_node, .Display, "none")
		return
	}

	decorations := ec.view_model_get_all_overview_ruler_decorations(r.ctx.view_model, r.ctx.theme)
	slice.stable_sort_by(decorations, proc(a, b: ec.Overview_Ruler_Decorations_Group) -> bool {
		return ec.overview_ruler_decorations_group_compare_by_rendering_props(a, b) < 0
	})
	if r.actual_should_render == .Maybe {
		same := ec.overview_ruler_decorations_group_equals_arr(r.rendered_decorations, decorations) && len(r.rendered_cursor_positions) == len(r.cursor_positions)
		if same do for c, i in r.cursor_positions {
			old := r.rendered_cursor_positions[i]
			if old.position.line_number != c.position.line_number || old.color != c.color {
				same = false
				break
			}
		}
		if same {
			// both decorations and cursor positions are unchanged, nothing to do
			ec.overview_ruler_decorations_groups_destroy(decorations)
			return
		}
		r.actual_should_render = .Needed
	}
	ec.overview_ruler_decorations_groups_destroy(r.rendered_decorations)
	r.rendered_decorations = decorations
	clear(&r.rendered_cursor_positions)
	append(&r.rendered_cursor_positions, ..r.cursor_positions[:])

	dom.style_set(r.dom_node, .Display, "block")
	canvas_width, canvas_height := s.canvas_width, s.canvas_height
	layout := r.ctx.view_layout
	outer_height := ec.view_layout_get_scroll_height(layout)
	height_ratio := f64(canvas_height) / outer_height if outer_height > 0 else 0
	min_decoration_height := int(MIN_DECORATION_HEIGHT * s.pixel_ratio)
	half_min_decoration_height := min_decoration_height / 2

	canvas_frame_begin(&r.frame)
	defer canvas_frame_end(&r.frame)
	rect :: proc(f: ^Canvas_Frame, x, y, w, h: int, color: dom.Color) {canvas_frame_rect(f, f64(x), f64(y), f64(w), f64(h), color)}

	if color, ok := s.background_color.?; ok do rect(&r.frame, 0, 0, canvas_width, canvas_height, vp_color(color))

	for group in decorations {
		color, _ := dom.color_parse(group.color)
		prev_lane, prev_y1, prev_y2 := 0, 0, 0
		for i := 0; i + 2 < len(group.data); i += 3 {
			lane, start_line_number, end_line_number := group.data[i], group.data[i + 1], group.data[i + 2]
			y1 := int(ec.view_layout_get_vertical_offset_for_line_number(layout, start_line_number) * height_ratio)
			y2 := int((ec.view_layout_get_vertical_offset_for_line_number(layout, end_line_number) + s.line_height) * height_ratio)
			if y2 - y1 < min_decoration_height {
				y_center := (y1 + y2) / 2
				if y_center < half_min_decoration_height do y_center = half_min_decoration_height
				else if y_center + half_min_decoration_height > canvas_height do y_center = canvas_height - half_min_decoration_height
				y1 = y_center - half_min_decoration_height
				y2 = y_center + half_min_decoration_height
			}
			if y1 > prev_y2 + 1 || lane != prev_lane {
				// flush prev
				if i != 0 do rect(&r.frame, s.x[prev_lane], prev_y1, s.w[prev_lane], prev_y2 - prev_y1, color)
				prev_lane, prev_y1, prev_y2 = lane, y1, y2
			} else {
				// merge into prev
				prev_y2 = max(prev_y2, y2)
			}
		}
		rect(&r.frame, s.x[prev_lane], prev_y1, s.w[prev_lane], prev_y2 - prev_y1, color)
	}

	// Draw cursors
	if !s.hide_cursor {
		cursor_height := int(2 * s.pixel_ratio)
		half_cursor_height := cursor_height / 2
		cursor_x, cursor_w := s.x[int(ec.Overview_Ruler_Lane.Full)], s.w[int(ec.Overview_Ruler_Lane.Full)]
		prev_y1, prev_y2 := -100, -100
		prev_color: Maybe(base.Color)
		for cursor in r.cursor_positions {
			if cursor.color == nil do continue
			y_center := int(ec.view_layout_get_vertical_offset_for_line_number(layout, cursor.position.line_number) * height_ratio)
			if y_center < half_cursor_height do y_center = half_cursor_height
			else if y_center + half_cursor_height > canvas_height do y_center = canvas_height - half_cursor_height
			y1 := y_center - half_cursor_height
			y2 := y1 + cursor_height
			if y1 > prev_y2 + 1 || cursor.color != prev_color {
				// flush prev
				if color, ok := prev_color.?; ok do rect(&r.frame, cursor_x, prev_y1, cursor_w, prev_y2 - prev_y1, vp_color(color))
				prev_y1, prev_y2 = y1, y2
			} else {
				// merge into prev
				prev_y2 = max(prev_y2, y2)
			}
			prev_color = cursor.color
		}
		if color, ok := prev_color.?; ok do rect(&r.frame, cursor_x, prev_y1, cursor_w, prev_y2 - prev_y1, vp_color(color))
	}

	if border, ok := s.border_color.?; ok && s.render_border && s.overview_ruler_lanes > 0 {
		// Upstream strokes lines of width 1 along the edges of the canvas: half of each line is outside, so the pixels inside get
		// half of the colour
		color := vp_color(border)
		color.a *= 0.5
		rect(&r.frame, 0, 0, 1, canvas_height, color)
		rect(&r.frame, 1, 0, canvas_width - 1, 1, color)
	}
}
