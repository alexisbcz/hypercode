// Ported from vscode/src/vs/editor/browser/viewParts/minimap/minimap.ts (MIT)
//
// The parts of the minimap without DOM: its options, where the slider is and which lines show (`MinimapLayout`), and which lines stand
// for all others when there are more lines than rows (`MinimapSamplingState`).
package editor_browser

import "core:math"
import ec "hc:editor_common"
import "hc:platform"

@(private)
Minimap_Options :: struct {
	render_minimap:                    ec.Render_Minimap,
	size:                              ec.Minimap_Size,
	minimap_height_is_editor_height:   bool,
	scroll_beyond_last_line:           bool,
	padding_top, padding_bottom:       int,
	show_slider:                       ec.Minimap_Show_Slider,
	autohide:                          ec.Minimap_Autohide,
	pixel_ratio:                       f64,
	typical_halfwidth_character_width: f64,
	line_height:                       f64,
	// the container (in CSS px)
	minimap_left, minimap_width:       f64,
	minimap_height:                    f64,
	// the canvas backing store (in device px)
	canvas_inner_width:                int,
	canvas_inner_height:               int,
	// the canvas (in CSS px)
	canvas_outer_width:                f64,
	canvas_outer_height:               f64,
	is_sampling:                       bool,
	editor_height:                     int,
	font_scale:                        int,
	minimap_line_height:               int, // in device px
	minimap_char_width:                int, // in device px
	section_header_font_size:          f64, // in device px
	section_header_letter_spacing:     f64, // in device px
	section_header_font_color:         ec.RGBA8,
	default_background_color:          ec.RGBA8,
	background_color:                  ec.RGBA8,
	foreground_alpha:                  u8,
}

@(private)
minimap_options_create :: proc(ctx: ^ec.View_Context, tracker: ^ec.Minimap_Tokens_Color_Tracker) -> Minimap_Options {
	to_rgba8 :: proc(theme: ^ec.Editor_Theme, id: platform.Color_Identifier, default: ec.RGBA8) -> ec.RGBA8 {
		c, ok := vp_theme_color(theme, id)
		if !ok do return default
		return ec.rgba8_create(f64(c.rgba.r), f64(c.rgba.g), f64(c.rgba.b), vp_round(255 * f64(c.rgba.a)))
	}
	options := ctx.configuration.options
	layout_info := &options.layout_info
	layout := layout_info.minimap
	minimap := &options.minimap
	default_background := transmute(ec.RGBA8)ec.minimap_tokens_color_tracker_get_color(tracker, .Default_Background)
	default_foreground := transmute(ec.RGBA8)ec.minimap_tokens_color_tracker_get_color(tracker, .Default_Foreground)
	return {
		render_minimap                    = layout.render_minimap,
		size                              = minimap.size,
		minimap_height_is_editor_height   = layout.minimap_height_is_editor_height,
		scroll_beyond_last_line           = options.scroll_beyond_last_line,
		padding_top                       = options.padding.top,
		padding_bottom                    = options.padding.bottom,
		show_slider                       = minimap.show_slider,
		autohide                          = minimap.autohide,
		pixel_ratio                       = options.pixel_ratio,
		typical_halfwidth_character_width = options.font_info.typical_halfwidth_character_width,
		line_height                       = options.line_height,
		minimap_left                      = f64(layout.minimap_left),
		minimap_width                     = f64(layout.minimap_width),
		minimap_height                    = f64(layout_info.height),
		canvas_inner_width                = layout.minimap_canvas_inner_width,
		canvas_inner_height               = layout.minimap_canvas_inner_height,
		canvas_outer_width                = layout.minimap_canvas_outer_width,
		canvas_outer_height               = layout.minimap_canvas_outer_height,
		is_sampling                       = layout.minimap_is_sampling,
		editor_height                     = layout_info.height,
		font_scale                        = layout.minimap_scale,
		minimap_line_height               = max(1, int(layout.minimap_line_height)),
		minimap_char_width                = MINIMAP_BASE_CHAR_WIDTH * layout.minimap_scale,
		section_header_font_size          = minimap.section_header_font_size * options.pixel_ratio,
		section_header_letter_spacing     = minimap.section_header_letter_spacing, // intentionally not multiplied by the pixel ratio
		section_header_font_color         = to_rgba8(&ctx.theme, platform.EDITOR_FOREGROUND, default_foreground),
		default_background_color          = default_background,
		background_color                  = to_rgba8(&ctx.theme, platform.MINIMAP_BACKGROUND, default_background),
		foreground_alpha                  = to_rgba8(&ctx.theme, platform.MINIMAP_FOREGROUND_OPACITY, {255, 255, 255, 255}).a,
	}
}

@(private)
Minimap_Layout :: struct {
	// The given editor scroll position, measured without view zones in `fit`/`fill` mode.
	scroll_top, scroll_height: f64,
	slider_needed:             bool,
	computed_slider_ratio:     f64,
	slider_top, slider_height: f64, // in CSS px
	top_padding_line_count:    int, // empty lines to reserve at the top of the minimap
	start_line_number:         int,
	end_line_number:           int,
}

// The scroll position at which the slider has moved by `delta`.
@(private)
minimap_layout_get_desired_scroll_top_from_delta :: proc(l: ^Minimap_Layout, delta: f64) -> f64 {
	if l.computed_slider_ratio == 0 do return l.scroll_top
	return vp_round(l.scroll_top + delta / l.computed_slider_ratio)
}

// The lines of `range` that show in the minimap; false if there are none.
@(private)
minimap_layout_intersect_with_viewport :: proc(l: ^Minimap_Layout, range: ec.Range) -> (start_line_number, end_line_number: int, ok: bool) {
	start_line_number = max(l.start_line_number, range.start_line_number)
	end_line_number = min(l.end_line_number, range.end_line_number)
	return start_line_number, end_line_number, start_line_number <= end_line_number
}

// The inner minimap y coordinate of a line.
@(private)
minimap_layout_get_y_for_line_number :: proc(l: ^Minimap_Layout, line_number, minimap_line_height: int) -> int {
	return (line_number - l.start_line_number + l.top_padding_line_count) * minimap_line_height
}

// In `fit`/`fill` mode the minimap draws every line at the default line height and leaves out view zones, so the slider has to follow a
// scroll position that is measured the same way. Without view zones and custom line heights, this is the identity.
//
//	editor                      | zone-free
//	top padding                 | unchanged
//	view zone above line k      | collapses to the top of line k
//	offset into line k, height h| (k - 1) * line_height + padding_top + offset * line_height / h
//	after the last line         | moves 1:1
@(private)
minimap_layout_get_zone_free_scroll_position :: proc(
	view_layout: ^ec.View_Layout,
	line_count: int,
	line_height, padding_top: f64,
	viewport_start_line_number: int,
	viewport_height, scroll_top, scroll_height: f64,
) -> (
	zone_free_scroll_top, zone_free_scroll_height: f64,
) {
	zone_free_lines_bottom := f64(line_count) * line_height + padding_top
	lines_bottom := ec.view_layout_get_vertical_offset_after_line_number(view_layout, line_count, true)
	zone_free_scroll_height = scroll_height - (lines_bottom - zone_free_lines_bottom)
	// Only the view zones or taller lines make the editor scroll, keep the slider following them
	if zone_free_scroll_height <= viewport_height do return scroll_top, scroll_height

	switch {
	case scroll_top < padding_top: zone_free_scroll_top = scroll_top
	case scroll_top >= lines_bottom: zone_free_scroll_top = zone_free_lines_bottom + (scroll_top - lines_bottom)
	case:
		line_top := ec.view_layout_get_vertical_offset_for_line_number(view_layout, viewport_start_line_number)
		height_at_top := ec.view_layout_get_line_height_for_line_number(view_layout, viewport_start_line_number)
		offset_into_line := min(max(scroll_top - line_top, 0), height_at_top) * line_height / height_at_top if height_at_top > 0 else 0
		zone_free_scroll_top = f64(viewport_start_line_number - 1) * line_height + padding_top + offset_into_line
	}
	return min(zone_free_scroll_top, zone_free_scroll_height - viewport_height), zone_free_scroll_height
}

// The inverse: the editor scroll top for a zone-free one.
@(private)
minimap_layout_get_scroll_top_from_zone_free_scroll_top :: proc(
	view_layout: ^ec.View_Layout,
	line_count: int,
	line_height, padding_top, viewport_height, zone_free_scroll_top, scroll_height: f64,
) -> f64 {
	zone_free_lines_bottom := f64(line_count) * line_height + padding_top
	lines_bottom := ec.view_layout_get_vertical_offset_after_line_number(view_layout, line_count, true)
	zone_free_scroll_height := scroll_height - (lines_bottom - zone_free_lines_bottom)
	if zone_free_scroll_height <= viewport_height do return zone_free_scroll_top
	max_scroll_top := max(0, scroll_height - viewport_height)
	if zone_free_scroll_top >= zone_free_scroll_height - viewport_height do return max_scroll_top
	if zone_free_scroll_top < padding_top do return max(0, zone_free_scroll_top)
	if zone_free_scroll_top >= zone_free_lines_bottom do return min(max_scroll_top, lines_bottom + (zone_free_scroll_top - zone_free_lines_bottom))

	line_number := clamp(int(math.floor((zone_free_scroll_top - padding_top) / line_height)) + 1, 1, line_count)
	offset_into_line := zone_free_scroll_top - (f64(line_number - 1) * line_height + padding_top)
	return min(
		max_scroll_top,
		ec.view_layout_get_vertical_offset_for_line_number(view_layout, line_number) +
		offset_into_line * ec.view_layout_get_line_height_for_line_number(view_layout, line_number) / line_height,
	)
}

// Line numbers are those of the minimap, which differ from view lines while sampling.
@(private)
Minimap_Rendering_Context :: struct {
	viewport_contains_whitespace_gaps:           bool,
	scroll_width, scroll_height:                 f64, // the height without view zones in `fit`/`fill` mode, like `scroll_top`
	viewport_start_line_number:                  int,
	viewport_end_line_number:                    int,
	viewport_start_line_number_vertical_offset:  f64,
	viewport_start_line_number_line_height:      f64,
	scroll_top, scroll_left:                     f64,
	viewport_width, viewport_height:             f64,
}

@(private)
minimap_layout_create :: proc(
	options: ^Minimap_Options,
	ctx: Minimap_Rendering_Context,
	line_count, real_line_count: int,
	previous_layout: ^Minimap_Layout, // may be nil
) -> Minimap_Layout {
	// Where the slider can not move there is nothing to divide by
	ratio :: proc(max_slider_top, scroll_range: f64) -> f64 {return max_slider_top / scroll_range if scroll_range > 0 else 0}

	pixel_ratio := options.pixel_ratio
	minimap_line_height := f64(options.minimap_line_height)
	minimap_lines_fitting := options.canvas_inner_height / options.minimap_line_height
	line_height := options.line_height
	padding_top, padding_bottom := f64(options.padding_top), f64(options.padding_bottom)
	scroll_range := ctx.scroll_height - ctx.viewport_height
	l := Minimap_Layout{scroll_top = ctx.scroll_top, scroll_height = ctx.scroll_height}
	extra_lines_at_the_top := int(math.floor(padding_top / line_height))

	if options.minimap_height_is_editor_height {
		logical_scroll_height := f64(real_line_count) * line_height + padding_top + padding_bottom
		if options.scroll_beyond_last_line do logical_scroll_height += max(0, ctx.viewport_height - line_height - padding_bottom)
		l.slider_height = max(1, math.floor(ctx.viewport_height * ctx.viewport_height / logical_scroll_height))
		max_minimap_slider_top := max(0, options.minimap_height - l.slider_height)
		// The slider can move from 0 to `max_minimap_slider_top` in the same way `scroll_top` can move from 0 to the end
		l.computed_slider_ratio = ratio(max_minimap_slider_top, scroll_range)
		l.slider_top = ctx.scroll_top * l.computed_slider_ratio
		l.slider_needed = max_minimap_slider_top > 0
		l.top_padding_line_count = extra_lines_at_the_top
		l.start_line_number = 1
		l.end_line_number = min(line_count, minimap_lines_fitting)
		return l
	}

	// The visible line count in a viewport can change due to a number of reasons:
	//  a) with the same viewport width, different scroll positions can result in partial lines being visible:
	//    e.g. for a line height of 20, and a viewport height of 600
	//          * scrollTop = 0  => visible lines are [1, 30]
	//          * scrollTop = 10 => visible lines are [1, 31] (with lines 1 and 31 partially visible)
	//          * scrollTop = 20 => visible lines are [2, 31]
	//  b) whitespace gaps might make their way in the viewport (which results in a decrease in the visible line count)
	//  c) we could be in the scroll beyond last line case (which also results in a decrease in the visible line count, down to possibly
	//     only one line being visible)

	// We must first establish a desirable slider height.
	expected_viewport_line_count := ctx.viewport_height / line_height
	if ctx.viewport_contains_whitespace_gaps && ctx.viewport_end_line_number != line_count {
		// case b) from above: there are whitespace gaps in the viewport.
		// In this case, the height of the slider directly reflects the visible line count.
		viewport_line_count := ctx.viewport_end_line_number - ctx.viewport_start_line_number + 1
		l.slider_height = math.floor(f64(viewport_line_count) * minimap_line_height / pixel_ratio)
	} else {
		// The slider has a stable height
		l.slider_height = math.floor(expected_viewport_line_count * minimap_line_height / pixel_ratio)
	}

	extra_lines_at_the_bottom := math.floor(padding_bottom / line_height)
	if options.scroll_beyond_last_line do extra_lines_at_the_bottom = max(extra_lines_at_the_bottom, expected_viewport_line_count - 1)

	lines := f64(extra_lines_at_the_top + line_count)
	max_minimap_slider_top: f64
	if extra_lines_at_the_bottom > 0 {
		// The minimap slider, when dragged all the way down, will contain the last line at its top
		max_minimap_slider_top = (lines + extra_lines_at_the_bottom - expected_viewport_line_count - 1) * minimap_line_height / pixel_ratio
	} else {
		// The minimap slider, when dragged all the way down, will contain the last line at its bottom
		max_minimap_slider_top = max(0, lines * minimap_line_height / pixel_ratio - l.slider_height)
	}
	max_minimap_slider_top = min(options.minimap_height - l.slider_height, max_minimap_slider_top)
	l.computed_slider_ratio = ratio(max_minimap_slider_top, scroll_range)
	l.slider_top = ctx.scroll_top * l.computed_slider_ratio

	if f64(minimap_lines_fitting) >= lines + extra_lines_at_the_bottom {
		// All lines fit in the minimap
		l.slider_needed = max_minimap_slider_top > 0
		l.top_padding_line_count = extra_lines_at_the_top
		l.start_line_number = 1
		l.end_line_number = line_count
		return l
	}

	considering_start_line_number: f64
	if ctx.viewport_start_line_number > 1 do considering_start_line_number = f64(ctx.viewport_start_line_number + extra_lines_at_the_top)
	else do considering_start_line_number = max(1, ctx.scroll_top / line_height)

	start_line_number := max(1, int(math.floor(considering_start_line_number - l.slider_top * pixel_ratio / minimap_line_height)))
	top_padding_line_count := 0
	if start_line_number < extra_lines_at_the_top {
		top_padding_line_count = extra_lines_at_the_top - start_line_number + 1
		start_line_number = 1
	} else {
		start_line_number = max(1, start_line_number - extra_lines_at_the_top)
	}

	// Avoid flickering caused by a partial viewport start line by being consistent w.r.t. the previous layout decision
	if previous_layout != nil && previous_layout.scroll_height == ctx.scroll_height {
		if previous_layout.scroll_top > ctx.scroll_top {
			// Scrolling up => never increase `start_line_number`
			start_line_number = min(start_line_number, previous_layout.start_line_number)
			top_padding_line_count = max(top_padding_line_count, previous_layout.top_padding_line_count)
		}
		if previous_layout.scroll_top < ctx.scroll_top {
			// Scrolling down => never decrease `start_line_number`
			start_line_number = max(start_line_number, previous_layout.start_line_number)
			top_padding_line_count = min(top_padding_line_count, previous_layout.top_padding_line_count)
		}
	}

	// When the viewport starts inside a view zone, the top padding or a taller line, the first visible line does not start at
	// `scroll_top`; clamp so the slider never moves backwards. A custom line height can round to 0px, and such a line has no partial
	// progress
	partial_line: f64
	if h := ctx.viewport_start_line_number_line_height; h > 0 {
		partial_line = min(max(0, ctx.scroll_top - ctx.viewport_start_line_number_vertical_offset), h) / h
	}
	slider_top_aligned: f64
	if ctx.scroll_top >= padding_top {
		slider_top_aligned =
			(f64(ctx.viewport_start_line_number - start_line_number + top_padding_line_count) + partial_line) * minimap_line_height / pixel_ratio
	} else {
		slider_top_aligned = (ctx.scroll_top / padding_top) * (f64(top_padding_line_count) + partial_line) * minimap_line_height / pixel_ratio
	}
	l.slider_needed = true
	l.slider_top = slider_top_aligned
	l.top_padding_line_count = top_padding_line_count
	l.start_line_number = start_line_number
	l.end_line_number = min(line_count, start_line_number - top_padding_line_count + minimap_lines_fitting - 1)
	return l
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
Minimap_Sampling_Event :: struct {
	kind:             enum u8 {Deleted, Inserted, Flush},
	index:            int, // `_oldIndex` or `_i`: to extend the event by the next line
	from_line_number: int,
	to_line_number:   int,
}

@(private)
Minimap_Sampling_State :: struct {
	sampling_ratio: f64,
	minimap_lines:  [dynamic]int, // a map of 0-based minimap line indexes to 1-based view line numbers
}

@(private)
minimap_sampling_state_destroy :: proc(s: ^Minimap_Sampling_State) {
	delete(s.minimap_lines)
	s^ = {}
}

// `ok` is false without sampling. The events, in the temporary allocator, tell how the rendered lines follow from `old`, which may be
// nil and stays with the caller.
@(private)
minimap_sampling_state_compute :: proc(
	options: ^Minimap_Options,
	view_line_count: int,
	old: ^Minimap_Sampling_State,
) -> (
	state: Minimap_Sampling_State,
	events: []Minimap_Sampling_Event,
	ok: bool,
) {
	if options.render_minimap == .None || !options.is_sampling do return

	// ratio is intentionally not part of the layout to avoid the layout changing all the time
	// so we need to recompute it again...
	contained := ec.editor_layout_info_computer_compute_contained_minimap_line_count(
		view_line_count,
		options.scroll_beyond_last_line,
		options.padding_top,
		options.padding_bottom,
		options.editor_height,
		int(options.line_height),
		options.pixel_ratio,
	)
	minimap_line_count := max(1, int(contained.minimap_line_count))
	ratio := f64(view_line_count) / f64(minimap_line_count)
	half_ratio := ratio / 2
	state.sampling_ratio = ratio
	state.minimap_lines = make([dynamic]int, minimap_line_count)
	ok = true
	result := state.minimap_lines[:]

	if old == nil || len(old.minimap_lines) == 0 {
		result[0] = 1
		if minimap_line_count > 1 {
			for &line, i in result[:minimap_line_count - 1] do line = max(1, int(vp_round(f64(i) * ratio + half_ratio)))
			result[minimap_line_count - 1] = view_line_count
		}
		return
	}

	old_lines := old.minimap_lines[:]
	old_index, old_delta_line_count := 0, 0
	min_view_line_number := 1

	MAX_EVENT_COUNT :: 10 // generate at most 10 events, if there are more than 10 changes, just flush all previous data
	list := make([dynamic]Minimap_Sampling_Event, 0, MAX_EVENT_COUNT, context.temp_allocator)
	add :: proc(list: ^[dynamic]Minimap_Sampling_Event, e: Minimap_Sampling_Event) {
		if len(list) > 0 {
			if last := &list[len(list) - 1]; last.kind == e.kind && last.index == e.index - 1 {
				// Upstream leaves the index of the event as it is, so an event covers at most two lines
				last.to_line_number += 1
				return
			}
		}
		append(list, e)
	}

	for i in 0 ..< minimap_line_count {
		from_view_line_number := max(min_view_line_number, int(vp_round(f64(i) * ratio)))
		to_view_line_number := max(from_view_line_number, int(vp_round(f64(i + 1) * ratio)))

		for old_index < len(old_lines) && old_lines[old_index] < from_view_line_number {
			if len(list) < MAX_EVENT_COUNT {
				old_minimap_line_number := old_index + 1 + old_delta_line_count
				add(&list, {.Deleted, old_index, old_minimap_line_number, old_minimap_line_number})
				old_delta_line_count -= 1
			}
			old_index += 1
		}

		selected_view_line_number: int
		if old_index < len(old_lines) && old_lines[old_index] <= to_view_line_number {
			// reuse the old sampled line
			selected_view_line_number = old_lines[old_index]
			old_index += 1
		} else {
			if i == 0 do selected_view_line_number = 1
			else if i + 1 == minimap_line_count do selected_view_line_number = view_line_count
			else do selected_view_line_number = int(vp_round(f64(i) * ratio + half_ratio))
			if len(list) < MAX_EVENT_COUNT {
				old_minimap_line_number := old_index + 1 + old_delta_line_count
				add(&list, {.Inserted, i, old_minimap_line_number, old_minimap_line_number})
				old_delta_line_count += 1
			}
		}
		result[i] = selected_view_line_number
		min_view_line_number = selected_view_line_number
	}

	if len(list) < MAX_EVENT_COUNT {
		for old_index < len(old_lines) {
			old_minimap_line_number := old_index + 1 + old_delta_line_count
			add(&list, {.Deleted, old_index, old_minimap_line_number, old_minimap_line_number})
			old_delta_line_count -= 1
			old_index += 1
		}
	} else {
		// too many events, just give up
		clear(&list)
		append(&list, Minimap_Sampling_Event{kind = .Flush})
	}
	events = list[:]
	return
}

@(private)
minimap_sampling_state_model_line_to_minimap_line :: proc(s: ^Minimap_Sampling_State, line_number: int) -> int {
	return min(len(s.minimap_lines), max(1, int(vp_round(f64(line_number) / s.sampling_ratio))))
}

// `ok` is false if the range contains no sampled line.
@(private)
minimap_sampling_state_model_line_range_to_minimap_line_range :: proc(
	s: ^Minimap_Sampling_State,
	from_line_number, to_line_number: int,
) -> (
	start, end: int,
	ok: bool,
) {
	from_line_index := minimap_sampling_state_model_line_to_minimap_line(s, from_line_number) - 1
	for from_line_index > 0 && s.minimap_lines[from_line_index - 1] >= from_line_number do from_line_index -= 1
	to_line_index := minimap_sampling_state_model_line_to_minimap_line(s, to_line_number) - 1
	for to_line_index + 1 < len(s.minimap_lines) && s.minimap_lines[to_line_index + 1] <= to_line_number do to_line_index += 1
	if from_line_index == to_line_index {
		sampled := s.minimap_lines[from_line_index]
		// This line is not part of the sampled lines ==> nothing to do
		if sampled < from_line_number || sampled > to_line_number do return
	}
	return from_line_index + 1, to_line_index + 1, true
}

// Always returns a range, even if it contains no sampled line.
@(private)
minimap_sampling_state_decoration_line_range_to_minimap_line_range :: proc(s: ^Minimap_Sampling_State, start_line_number, end_line_number: int) -> (start, end: int) {
	start = minimap_sampling_state_model_line_to_minimap_line(s, start_line_number)
	end = minimap_sampling_state_model_line_to_minimap_line(s, end_line_number)
	if start_line_number != end_line_number && start == end {
		if end == len(s.minimap_lines) {
			if start > 1 do start -= 1
		} else {
			end += 1
		}
	}
	return
}

// Returns the first and the last index that changed.
@(private)
minimap_sampling_state_on_lines_deleted :: proc(s: ^Minimap_Sampling_State, e: ec.View_Lines_Deleted_Event) -> (change_start_index, change_end_index: int) {
	// have the mapping be sticky
	deleted_line_count := e.to_line_number - e.from_line_number + 1
	change_start_index = len(s.minimap_lines)
	#reverse for &line, i in s.minimap_lines {
		if line < e.from_line_number do break
		if line <= e.to_line_number {
			// this line got deleted => move to previous available
			line = max(1, e.from_line_number - 1)
			change_start_index = min(change_start_index, i)
			change_end_index = max(change_end_index, i)
		} else {
			line -= deleted_line_count
		}
	}
	return
}

@(private)
minimap_sampling_state_on_lines_inserted :: proc(s: ^Minimap_Sampling_State, e: ec.View_Lines_Inserted_Event) {
	// have the mapping be sticky
	inserted_line_count := e.to_line_number - e.from_line_number + 1
	#reverse for &line in s.minimap_lines {
		if line < e.from_line_number do break
		line += inserted_line_count
	}
}
