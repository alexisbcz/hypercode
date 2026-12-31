// Ported from vscode/src/vs/editor/browser/viewParts/viewLines/viewLines.ts (MIT)
//
// Dropped: the text renderer of the GPU editor and everything that measures through it.
package editor_browser

import "core:math"
import "core:slice"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

// `HorizontalRevealRequest`: scrolls horizontally once the lines are rendered.
@(private = "file")
Horizontal_Reveal_Request :: struct {
	minimal_reveal:   bool,
	min_line_number:  int,
	max_line_number:  int,
	is_range:         bool, // otherwise `selections`
	start_column:     int, // of the range, in line `min_line_number`
	end_column:       int,
	selections:       []ec.Selection, // owned
	start_scroll_top: f64,
	stop_scroll_top:  f64,
	scroll_type:      ec.Scroll_Type,
}

// Adds this amount of pixels to the right of lines (no-one wants to type near the edge of the viewport)
@(private = "file")
HORIZONTAL_EXTRA_PX :: 30

// Renders the actual content of a file.
View_Lines :: struct {
	using part:                              View_Part,
	lines_content:                           ^dom.Element, // borrowed
	visible_lines:                           Visible_Lines_Collection(^View_Line), // its dom_node is the node of the part

	// --- config
	line_height:                             f64,
	typical_halfwidth_character_width:       f64,
	is_viewport_wrapping:                    bool,
	reveal_horizontal_right_padding:         f64,
	cursor_surrounding_lines:                int,
	cursor_surrounding_lines_style:          ec.Cursor_Surrounding_Lines_Style,
	can_use_layer_hinting:                   bool,
	view_line_options:                       View_Line_Options, // the lines point to it

	// --- width
	max_line_width:                          f64,
	async_update_line_widths:                base.Run_Once_Scheduler,
	async_check_monospace_font_assumptions:  base.Run_Once_Scheduler,

	horizontal_reveal_request:               Maybe(Horizontal_Reveal_Request),
	last_rendered_visible_range:             ec.Range,

	// Sticky Scroll
	sticky_scroll_enabled:                   bool,
	max_number_sticky_lines:                 int,
}

view_lines_create :: proc(ctx: ^ec.View_Context, lines_content: ^dom.Element) -> ^View_Lines {
	tokens_css_ensure()
	v := new(View_Lines)
	view_part_init(&v.part, v, ctx)
	v.lines_content = lines_content
	read_config(v)
	view_line_options_assign(&v.view_line_options, view_line_options_create(ctx.configuration, ec.editor_theme_type(&ctx.theme)))

	visible_lines_collection_init(&v.visible_lines, ctx, lines_content.doc, view_line_operations(&v.view_line_options))
	node := v.visible_lines.dom_node
	part_fingerprints_write(node, .View_Lines)
	dom.set_class_name(node, "view-lines " + ui.MOUSE_CURSOR_TEXT_CSS_CLASS_NAME)
	apply_font_info(node, ctx.configuration.options.font_info)

	base.run_once_scheduler_init(&v.async_update_line_widths, v, proc(data: rawptr) {update_line_widths(cast(^View_Lines)data, false)}, 200)
	base.run_once_scheduler_init(&v.async_check_monospace_font_assumptions, v, proc(data: rawptr) {check_monospace_font_assumptions(cast(^View_Lines)data)}, 2000)
	v.last_rendered_visible_range = ec.range_create(1, 1, 1, 1)

	v.destroy = proc(data: rawptr) {
		self := cast(^View_Lines)data
		base.run_once_scheduler_destroy(&self.async_update_line_widths)
		base.run_once_scheduler_destroy(&self.async_check_monospace_font_assumptions)
		set_horizontal_reveal_request(self, nil)
		visible_lines_collection_destroy(&self.visible_lines)
		delete(self.view_line_options.font_ligatures)
		free(self)
	}
	v.on_configuration_changed = on_configuration_changed
	v.on_cursor_state_changed = proc(data: rawptr, _: ec.View_Cursor_State_Changed_Event) -> bool {
		r := false
		for line in rendered_lines(cast(^View_Lines)data) do if view_line_on_selection_changed(line) do r = true
		return r
	}
	v.on_decorations_changed = proc(data: rawptr, _: ec.View_Decorations_Changed_Event) -> bool {
		for line in rendered_lines(cast(^View_Lines)data) do line.is_maybe_invalid = true
		return true
	}
	v.on_flushed = proc(data: rawptr, e: ec.View_Flushed_Event) -> bool {
		self := cast(^View_Lines)data
		should_render := visible_lines_collection_on_flushed(&self.visible_lines, e)
		self.max_line_width = 0
		return should_render
	}
	v.on_lines_changed = proc(data: rawptr, e: ec.View_Lines_Changed_Event) -> bool {
		return visible_lines_collection_on_lines_changed(&(cast(^View_Lines)data).visible_lines, e)
	}
	v.on_lines_deleted = proc(data: rawptr, e: ec.View_Lines_Deleted_Event) -> bool {
		return visible_lines_collection_on_lines_deleted(&(cast(^View_Lines)data).visible_lines, e)
	}
	v.on_lines_inserted = proc(data: rawptr, e: ec.View_Lines_Inserted_Event) -> bool {
		return visible_lines_collection_on_lines_inserted(&(cast(^View_Lines)data).visible_lines, e)
	}
	v.on_reveal_range_request = on_reveal_range_request
	v.on_scroll_changed = on_scroll_changed
	v.on_tokens_changed = proc(data: rawptr, e: ec.View_Tokens_Changed_Event) -> bool {
		return visible_lines_collection_on_tokens_changed(&(cast(^View_Lines)data).visible_lines, e)
	}
	v.on_zones_changed = proc(data: rawptr, e: ec.View_Zones_Changed_Event) -> bool {
		self := cast(^View_Lines)data
		ec.view_layout_set_max_line_width(self.ctx.view_layout, self.max_line_width)
		return visible_lines_collection_on_zones_changed(&self.visible_lines, e)
	}
	v.on_theme_changed = proc(data: rawptr, _: ec.View_Theme_Changed_Event) -> bool {return on_options_maybe_changed(cast(^View_Lines)data)}
	return v
}

view_lines_get_dom_node :: proc(v: ^View_Lines) -> ^dom.Element {return v.visible_lines.dom_node}

@(private = "file")
rendered_lines :: proc(v: ^View_Lines) -> []^View_Line {return v.visible_lines.lines_collection.lines[:]}

// nil if the line is not rendered.
@(private = "file")
rendered_line :: proc(v: ^View_Lines, line_number: int) -> ^View_Line {
	start := visible_lines_collection_get_start_line_number(&v.visible_lines)
	if line_number < start || line_number > visible_lines_collection_get_end_line_number(&v.visible_lines) do return nil
	return visible_lines_collection_get_visible_line(&v.visible_lines, line_number)
}

@(private = "file")
read_config :: proc(v: ^View_Lines) {
	options := v.ctx.configuration.options
	v.line_height = f64(options.line_height)
	v.typical_halfwidth_character_width = options.font_info.typical_halfwidth_character_width
	v.is_viewport_wrapping = options.wrapping_info.is_viewport_wrapping
	v.reveal_horizontal_right_padding = f64(options.reveal_horizontal_right_padding)
	v.cursor_surrounding_lines = options.cursor_surrounding_lines
	v.cursor_surrounding_lines_style = options.cursor_surrounding_lines_style
	v.can_use_layer_hinting = !options.disable_layer_hinting
	v.sticky_scroll_enabled = options.sticky_scroll.enabled
	v.max_number_sticky_lines = options.sticky_scroll.max_line_count
}

@(private = "file")
set_horizontal_reveal_request :: proc(v: ^View_Lines, request: Maybe(Horizontal_Reveal_Request)) {
	if old, ok := v.horizontal_reveal_request.?; ok do delete(old.selections)
	v.horizontal_reveal_request = request
}

// ---- begin view event handlers

@(private = "file")
on_configuration_changed :: proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
	v := cast(^View_Lines)data
	visible_lines_collection_on_configuration_changed(&v.visible_lines, e)
	if ec.view_configuration_changed_event_has_changed(e, .Wrapping_Info) do v.max_line_width = 0
	read_config(v)
	apply_font_info(v.visible_lines.dom_node, v.ctx.configuration.options.font_info)
	on_options_maybe_changed(v)
	if ec.view_configuration_changed_event_has_changed(e, .Layout_Info) do v.max_line_width = 0
	return true
}

@(private = "file")
on_options_maybe_changed :: proc(v: ^View_Lines) -> bool {
	new_options := view_line_options_create(v.ctx.configuration, ec.editor_theme_type(&v.ctx.theme))
	if v.view_line_options == new_options do return false
	view_line_options_assign(&v.view_line_options, new_options)
	for line in rendered_lines(v) do line.is_maybe_invalid = true
	return true
}

@(private = "file")
on_reveal_range_request :: proc(data: rawptr, e: ec.View_Reveal_Range_Request_Event) -> bool {
	v := cast(^View_Lines)data
	layout := v.ctx.view_layout
	// Using the future viewport here in order to handle multiple
	// incoming reveal range requests that might all desire to be animated
	desired_scroll_top, ok := compute_scroll_top_to_reveal_range(
		v,
		ec.view_layout_get_future_viewport(layout),
		e.source,
		e.minimal_reveal,
		e.range,
		e.selections,
		e.vertical_type,
	)
	if !ok do return false // abort the reveal range request

	// validate the new desired scroll top
	validated := ec.view_layout_validate_scroll_position(layout, {scroll_top = desired_scroll_top})
	new_scroll_top := f64(validated.scroll_top)
	new_scroll_position := ec.New_Scroll_Position{scroll_top = new_scroll_top, scroll_left = f64(validated.scroll_left)}
	current_scroll_top := ec.view_layout_get_current_scroll_top(layout)

	if e.reveal_horizontal {
		request := Horizontal_Reveal_Request {
			minimal_reveal   = e.minimal_reveal,
			start_scroll_top = current_scroll_top,
			stop_scroll_top  = new_scroll_top,
			scroll_type      = e.scroll_type,
		}
		if range, has_range := e.range.?; has_range {
			if range.start_line_number != range.end_line_number {
				// Two or more lines? => scroll to base (That's how you see most of the two lines)
				new_scroll_position = {scroll_top = new_scroll_top, scroll_left = 0}
			} else {
				// We don't necessarily know the horizontal offset of this range since the line might not be in the view...
				request.is_range = true
				request.min_line_number, request.max_line_number = range.start_line_number, range.start_line_number
				request.start_column, request.end_column = range.start_column, range.end_column
				set_horizontal_reveal_request(v, request)
			}
		} else if len(e.selections) > 0 {
			request.min_line_number, request.max_line_number = line_span(e.selections)
			request.selections = slice.clone(e.selections)
			set_horizontal_reveal_request(v, request)
		}
	} else {
		set_horizontal_reveal_request(v, nil)
	}

	scroll_top_delta := abs(current_scroll_top - new_scroll_top)
	scroll_type := ec.Scroll_Type.Immediate if scroll_top_delta <= v.line_height else e.scroll_type
	ec.view_layout_set_scroll_position(layout, new_scroll_position, scroll_type)
	return true
}

@(private = "file")
line_span :: proc(selections: []ec.Selection) -> (min_line_number, max_line_number: int) {
	min_line_number, max_line_number = selections[0].start_line_number, selections[0].end_line_number
	for s in selections[1:] {
		min_line_number = min(min_line_number, s.start_line_number)
		max_line_number = max(max_line_number, s.end_line_number)
	}
	return
}

@(private = "file")
on_scroll_changed :: proc(data: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {
	v := cast(^View_Lines)data
	if request, ok := v.horizontal_reveal_request.?; ok {
		if e.scroll_left_changed {
			// cancel any outstanding horizontal reveal request if someone else scrolls horizontally.
			set_horizontal_reveal_request(v, nil)
		} else if e.scroll_top_changed {
			lowest := min(request.start_scroll_top, request.stop_scroll_top)
			highest := max(request.start_scroll_top, request.stop_scroll_top)
			// cancel any outstanding horizontal reveal request if someone else scrolls vertically.
			if f64(e.scroll_top) < lowest || f64(e.scroll_top) > highest do set_horizontal_reveal_request(v, nil)
		}
	}
	dom.style_set_px(v.visible_lines.dom_node, .Width, f64(e.scroll_width))
	return visible_lines_collection_on_scroll_changed(&v.visible_lines, e) || e.scroll_top_changed || e.scroll_left_changed
}

// ---- end view event handlers

// ----------- HELPERS FOR OTHERS

// The view position of a place in a rendered span, nil if it is not in a line.
view_lines_get_position_from_dom_info :: proc(v: ^View_Lines, span_node: ^dom.Node, offset: int) -> Maybe(ec.Position) {
	view_line_dom_node := span_node
	for view_line_dom_node != nil && view_line_dom_node.kind == .Element && dom.class_name(view_line_dom_node) != VIEW_LINE_CLASS_NAME {
		view_line_dom_node = dom.parent_element(view_line_dom_node)
	}
	if view_line_dom_node == nil || view_line_dom_node.kind != .Element do return nil

	line: ^View_Line
	line_number := visible_lines_collection_get_start_line_number(&v.visible_lines)
	for l in rendered_lines(v) {
		if l.dom_node == view_line_dom_node {
			line = l
			break
		}
		line_number += 1
	}
	if line == nil do return nil // Couldn't find view line node
	view_model := v.ctx.view_model
	if line_number < 1 || line_number > ec.view_model_get_line_count(view_model) do return nil // line_number is outside range
	if ec.view_model_get_line_max_column(view_model, line_number) == 1 do return ec.Position{line_number, 1} // Line is empty

	column := view_line_get_column_of_node_offset(line, span_node, offset)
	return ec.Position{line_number, max(column, ec.view_model_get_line_min_column(view_model, line_number))}
}

// -1 if the line is not rendered.
view_lines_get_line_width :: proc(v: ^View_Lines, line_number: int) -> f64 {
	line := rendered_line(v, line_number)
	if line == nil do return -1
	c := dom_reading_context_create(v.visible_lines.dom_node)
	result := view_line_get_width(line, &c)
	update_line_widths_slow_if_dom_did_layout(v, &c)
	return result
}

view_lines_reset_line_width_caches :: proc(v: ^View_Lines) {
	for line in rendered_lines(v) do view_line_reset_cached_width(line)
}

// nil = nothing of the range is rendered.
view_lines_lines_visible_ranges_for_range :: proc(
	v: ^View_Lines,
	range: ec.Range,
	include_new_lines: bool,
	allocator := context.temp_allocator,
) -> []Line_Visible_Ranges {
	original_end_line_number := range.end_line_number
	visible, ok := ec.range_intersect_ranges(range, v.last_rendered_visible_range)
	if !ok do return nil

	view_model := v.ctx.view_model
	converter := view_model.coordinates_converter
	visible_ranges := make([dynamic]Line_Visible_Ranges, 0, 4, allocator)
	c := dom_reading_context_create(v.visible_lines.dom_node)

	next_line_model_line_number := 0
	if include_new_lines {
		next_line_model_line_number = converter.convert_view_position_to_model_position(converter.data, {visible.start_line_number, 1}).line_number
	}
	for line_number in visible.start_line_number ..= visible.end_line_number {
		line := rendered_line(v, line_number)
		if line == nil do continue

		start_column := visible.start_column if line_number == visible.start_line_number else 1
		continues_in_next_line := line_number != original_end_line_number
		end_column := ec.view_model_get_line_max_column(view_model, line_number) if continues_in_next_line else visible.end_column
		for_line := view_line_get_visible_ranges_for_range(line, line_number, start_column, end_column, &c) or_continue

		if include_new_lines && line_number < original_end_line_number {
			current_line_model_line_number := next_line_model_line_number
			next_line_model_line_number = converter.convert_view_position_to_model_position(converter.data, {line_number + 1, 1}).line_number
			if current_line_model_line_number != next_line_model_line_number {
				last := &for_line.ranges[len(for_line.ranges) - 1]
				last.width += v.typical_halfwidth_character_width
				if ec.view_model_get_text_direction(view_model, current_line_model_line_number) == .RTL do last.left -= v.typical_halfwidth_character_width
			}
		}
		append(
			&visible_ranges,
			Line_Visible_Ranges{for_line.outside_rendered_line, line_number, horizontal_range_from(for_line.ranges, allocator), continues_in_next_line},
		)
	}
	update_line_widths_slow_if_dom_did_layout(v, &c)
	if len(visible_ranges) == 0 do return nil
	return visible_ranges[:]
}

@(private = "file")
visible_ranges_for_line_range :: proc(v: ^View_Lines, line_number, start_column, end_column: int) -> (result: Visible_Ranges, ok: bool) {
	line := rendered_line(v, line_number)
	if line == nil do return
	c := dom_reading_context_create(v.visible_lines.dom_node)
	result, ok = view_line_get_visible_ranges_for_range(line, line_number, start_column, end_column, &c)
	update_line_widths_slow_if_dom_did_layout(v, &c)
	return
}

view_lines_visible_range_for_position :: proc(v: ^View_Lines, position: ec.Position) -> Maybe(Horizontal_Position) {
	visible_ranges, ok := visible_ranges_for_line_range(v, position.line_number, position.column, position.column)
	if !ok do return nil
	return horizontal_position_create(visible_ranges.outside_rendered_line, visible_ranges.ranges[0].left)
}

// --- implementation

view_lines_update_line_widths :: proc(v: ^View_Lines) {update_line_widths(v, false)}

// Update the line widths using DOM layout information after someone else has caused a synchronous layout.
@(private = "file")
update_line_widths_slow_if_dom_did_layout :: proc(v: ^View_Lines, c: ^Dom_Reading_Context) {
	if !c.did_dom_layout do return // only proceed if we just did a layout
	if !base.run_once_scheduler_is_scheduled(&v.async_update_line_widths) do return // not scheduled => widths are up-to-date
	base.run_once_scheduler_cancel(&v.async_update_line_widths)
	update_line_widths(v, false)
}

// Updates the max line width. `fast`: only from lines whose width is fast to compute.
// Returns false if some lines need to be reevaluated (in a slow fashion).
@(private = "file")
update_line_widths :: proc(v: ^View_Lines, fast: bool) -> bool {
	local_max_line_width: f64 = 1
	all_widths_computed := true
	for line in rendered_lines(v) {
		if fast && !view_line_get_width_is_fast(line) {
			// Cannot compute width in a fast way for this line
			all_widths_computed = false
			continue
		}
		local_max_line_width = max(local_max_line_width, view_line_get_width(line, nil))
	}
	if all_widths_computed &&
	   visible_lines_collection_get_start_line_number(&v.visible_lines) == 1 &&
	   visible_lines_collection_get_end_line_number(&v.visible_lines) == ec.view_model_get_line_count(v.ctx.view_model) {
		// we know the max line width for all the lines
		v.max_line_width = 0
	}
	ensure_max_line_width(v, local_max_line_width)
	return all_widths_computed
}

@(private = "file")
check_monospace_font_assumptions :: proc(v: ^View_Lines) {
	// Problems with monospace assumptions are more apparent for longer lines,
	// as small rounding errors start to sum up, so we will select the longest
	// line for a closer inspection
	longest_line: ^View_Line
	longest_width: f64 = -1
	for line in rendered_lines(v) do if view_line_needs_monospace_font_check(line) {
		line_width := view_line_get_width(line, nil)
		if line_width > longest_width do longest_width, longest_line = line_width, line
	}
	if longest_line == nil do return
	if !view_line_monospace_assumptions_are_valid(longest_line) {
		for line in rendered_lines(v) do view_line_on_monospace_assumptions_invalidated(line)
	}
}

view_lines_render_text :: proc(v: ^View_Lines, viewport_data: ^ec.Viewport_Data) {
	layout := v.ctx.view_layout
	node := v.visible_lines.dom_node
	// (1) render lines - ensures lines are in the DOM
	visible_lines_collection_render_lines(&v.visible_lines, viewport_data)
	v.last_rendered_visible_range = viewport_data.visible_range
	dom.style_set_px(node, .Width, ec.view_layout_get_scroll_width(layout))
	dom.style_set_px(node, .Height, min(ec.view_layout_get_scroll_height(layout), 1000000))

	// (2) compute horizontal scroll position:
	//  - this must happen after the lines are in the DOM since it might need a line that rendered just now
	//  - it might change `scroll_width` and `scroll_left`
	if request, ok := v.horizontal_reveal_request.?; ok {
		// Check that we have the line that contains the horizontal range in the viewport
		if viewport_data.start_line_number <= request.min_line_number && request.max_line_number <= viewport_data.end_line_number {
			v.horizontal_reveal_request = nil // `request` owns its selections now
			ec.view_event_handler_on_did_render(&v.handler)

			// compute new scroll position
			if new_scroll_left, found := compute_scroll_left_to_reveal(v, request); found {
				if !v.is_viewport_wrapping && !new_scroll_left.has_rtl {
					// ensure `scroll_width` is large enough
					ensure_max_line_width(v, new_scroll_left.max_horizontal_offset)
				}
				ec.view_layout_set_scroll_position(layout, {scroll_left = new_scroll_left.scroll_left}, request.scroll_type)
			}
			delete(request.selections)
		}
	}

	// Update max line width (not so important, it is just so the horizontal scrollbar doesn't get too small)
	if !update_line_widths(v, true) {
		// Computing the width of some lines would be slow => delay it
		base.run_once_scheduler_schedule(&v.async_update_line_widths)
	} else {
		base.run_once_scheduler_cancel(&v.async_update_line_widths)
	}

	when base.IS_LINUX {
		if !base.run_once_scheduler_is_scheduled(&v.async_check_monospace_font_assumptions) {
			for line in rendered_lines(v) do if view_line_needs_monospace_font_check(line) {
				base.run_once_scheduler_schedule(&v.async_check_monospace_font_assumptions)
				break
			}
		}
	}

	// (3) handle scrolling
	vp_set_layer_hinting(v.lines_content, v.can_use_layer_hinting)
	dom.style_set(v.lines_content, .Contain, "strict")
	adjusted_scroll_top := ec.view_layout_get_current_scroll_top(layout) - viewport_data.big_numbers_delta
	dom.style_set_px(v.lines_content, .Top, -adjusted_scroll_top)
	dom.style_set_px(v.lines_content, .Left, -ec.view_layout_get_current_scroll_left(layout))
}

// --- width

@(private = "file")
ensure_max_line_width :: proc(v: ^View_Lines, line_width: f64) {
	width := math.ceil(line_width)
	if v.max_line_width < width {
		v.max_line_width = width
		ec.view_layout_set_max_line_width(v.ctx.view_layout, width)
	}
}

@(private = "file")
compute_scroll_top_to_reveal_range :: proc(
	v: ^View_Lines,
	viewport: ec.Viewport,
	source: string,
	minimal_reveal: bool,
	range: Maybe(ec.Range),
	selections: []ec.Selection,
	vertical_type: ec.Vertical_Reveal_Type,
) -> (new_scroll_top: f64, ok: bool) {
	viewport_start_y := viewport.top
	viewport_height := viewport.height
	viewport_end_y := viewport_start_y + viewport_height

	box_is_single_range: bool
	first_line, last_line: int
	if len(selections) > 0 {
		first_line, last_line = line_span(selections)
	} else if r, has_range := range.?; has_range {
		box_is_single_range = true
		first_line, last_line = r.start_line_number, r.end_line_number
	} else {
		return
	}
	box_start_y := ec.view_layout_get_vertical_offset_for_line_number(v.ctx.view_layout, first_line)
	box_end_y := ec.view_layout_get_vertical_offset_for_line_number(v.ctx.view_layout, last_line) + v.line_height

	should_ignore_scroll_off := (source == "mouse" || minimal_reveal) && v.cursor_surrounding_lines_style == .Default
	padding_top, padding_bottom: f64
	if !should_ignore_scroll_off {
		max_lines_in_viewport := viewport_height / v.line_height
		surrounding_lines := max(v.cursor_surrounding_lines, v.max_number_sticky_lines if v.sticky_scroll_enabled else 0)
		context_lines := min(max_lines_in_viewport / 2, f64(surrounding_lines))
		padding_top = context_lines * v.line_height
		padding_bottom = max(0, context_lines - 1) * v.line_height
	} else if !minimal_reveal {
		// Reveal one more line above (this case is hit when dragging)
		padding_top = v.line_height
	}
	if !minimal_reveal && (vertical_type == .Simple || vertical_type == .Bottom) {
		// Reveal one line more when the last line would be covered by the scrollbar - arrow down case or revealing a line explicitly at bottom
		padding_bottom += v.line_height
	}
	box_start_y -= padding_top
	box_end_y += padding_bottom
	box_is_in_viewport := viewport_start_y <= box_start_y && box_end_y <= viewport_end_y

	if box_end_y - box_start_y > viewport_height {
		// the box is larger than the viewport ... scroll to its top
		// do not reveal multiple cursors if there are more than fit the viewport
		if !box_is_single_range do return
		new_scroll_top = box_start_y
	} else if vertical_type == .Near_Top || vertical_type == .Near_Top_If_Outside_Viewport {
		if vertical_type == .Near_Top_If_Outside_Viewport && box_is_in_viewport {
			new_scroll_top = viewport_start_y // Box is already in the viewport... do nothing
		} else {
			// We want a gap that is 20% of the viewport, but with a minimum of 5 lines
			desired_gap_above := max(5 * v.line_height, viewport_height * 0.2)
			// Try to scroll just above the box with the desired gap
			// But ensure that the box is not pushed out of viewport
			new_scroll_top = max(box_end_y - viewport_height, box_start_y - desired_gap_above)
		}
	} else if vertical_type == .Center || vertical_type == .Center_If_Outside_Viewport {
		if vertical_type == .Center_If_Outside_Viewport && box_is_in_viewport {
			new_scroll_top = viewport_start_y // Box is already in the viewport... do nothing
		} else {
			// Box is outside the viewport... center it
			new_scroll_top = max(0, (box_start_y + box_end_y) / 2 - viewport_height / 2)
		}
	} else {
		new_scroll_top = compute_minimum_scrolling(viewport_start_y, viewport_end_y, box_start_y, box_end_y, vertical_type == .Top, vertical_type == .Bottom)
	}
	// upstream's marker to abort the reveal range request
	return new_scroll_top, new_scroll_top != -1
}

@(private = "file")
Scroll_Left_To_Reveal :: struct {
	scroll_left:           f64,
	max_horizontal_offset: f64,
	has_rtl:               bool,
}

@(private = "file")
compute_scroll_left_to_reveal :: proc(v: ^View_Lines, request: Horizontal_Reveal_Request) -> (result: Scroll_Left_To_Reveal, ok: bool) {
	viewport := ec.view_layout_get_current_viewport(v.ctx.view_layout)
	viewport_start_x := viewport.left
	viewport_end_x := viewport_start_x + viewport.width - f64(v.ctx.configuration.options.layout_info.vertical_scrollbar_width)
	box_start_x: f64 = base.MAX_SAFE_SMALL_INTEGER
	box_end_x: f64
	has_rtl := false

	add_range :: proc(v: ^View_Lines, line_number, start_column, end_column: int, box_start_x, box_end_x: ^f64, has_rtl: ^bool) -> bool {
		visible_ranges := visible_ranges_for_line_range(v, line_number, start_column, end_column) or_return
		for r in visible_ranges.ranges {
			box_start_x^ = min(box_start_x^, vp_round(r.left))
			box_end_x^ = max(box_end_x^, vp_round(r.left + r.width))
		}
		line := rendered_line(v, line_number)
		if line != nil && view_line_is_rendered_rtl(line) do has_rtl^ = true
		return true
	}

	if request.is_range {
		if !add_range(v, request.min_line_number, request.start_column, request.end_column, &box_start_x, &box_end_x, &has_rtl) do return
	} else {
		for s in request.selections {
			if s.start_line_number != s.end_line_number do return
			if !add_range(v, s.start_line_number, s.start_column, s.end_column, &box_start_x, &box_end_x, &has_rtl) do return
		}
	}

	if !request.minimal_reveal {
		box_start_x = max(0, box_start_x - HORIZONTAL_EXTRA_PX)
		box_end_x += v.reveal_horizontal_right_padding
	}
	if !request.is_range && box_end_x - box_start_x > viewport.width do return
	return {compute_minimum_scrolling(viewport_start_x, viewport_end_x, box_start_x, box_end_x), box_end_x, has_rtl}, true
}

@(private = "file")
compute_minimum_scrolling :: proc(viewport_start, viewport_end, box_start, box_end: f64, reveal_at_start := false, reveal_at_end := false) -> f64 {
	viewport_start, viewport_end, box_start, box_end := viewport_start, viewport_end, box_start, box_end
	viewport_start, viewport_end = math.trunc(viewport_start), math.trunc(viewport_end)
	box_start, box_end = math.trunc(box_start), math.trunc(box_end)
	viewport_length := viewport_end - viewport_start

	// The box would not fit in the viewport: reveal the beginning of the box
	if box_end - box_start >= viewport_length do return box_start
	if reveal_at_start do return box_start
	if reveal_at_end do return max(0, box_end - viewport_length)
	if box_start < viewport_start do return box_start // The box is above the viewport
	if box_end > viewport_end do return max(0, box_end - viewport_length) // The box is below the viewport
	return viewport_start
}
