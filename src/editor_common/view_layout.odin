// Ported from vscode/src/vs/editor/common/viewLayout/viewLayout.ts (MIT)
package editor_common

import "core:math"
import "hc:base"

@(private = "file")
SMOOTH_SCROLLING_TIME :: 125

Editor_Scroll_Dimensions :: struct {
	width:          f64,
	content_width:  f64,
	scroll_width:   f64,
	height:         f64,
	content_height: f64,
	scroll_height:  f64,
}

@(private = "file")
editor_scroll_dimensions :: proc(width, content_width, height, content_height: f64) -> Editor_Scroll_Dimensions {
	d := Editor_Scroll_Dimensions {
		width          = max(0, math.trunc(width)),
		content_width  = max(0, math.trunc(content_width)),
		height         = max(0, math.trunc(height)),
		content_height = max(0, math.trunc(content_height)),
	}
	d.scroll_width = max(d.width, d.content_width)
	d.scroll_height = max(d.height, d.content_height)
	return d
}

// Pixel positions and sizes are f64, but always hold integers.
//
// Scroll events: subscribe to `scrollable.on_scroll` (upstream's `onDidScroll`).
View_Layout :: struct {
	configuration:              ^Editor_Configuration, // borrowed
	lines_layout:               Lines_Layout,
	max_line_width:             f64,
	overlay_widgets_min_width:  f64,
	scrollable:                 base.Scrollable,
	dimensions:                 Editor_Scroll_Dimensions,
	on_did_content_size_change: base.Emitter(Content_Size_Changed_Event),
}

View_Layout_State :: struct {
	scroll_top:                    f64,
	scroll_top_without_view_zones: f64,
	scroll_left:                   f64,
}

// Destroy it with view_layout_destroy. `schedule_at_next_animation_frame` runs its callback at the next frame, unless the
// result is disposed first.
view_layout_create :: proc(
	configuration: ^Editor_Configuration,
	line_count: int,
	custom_line_height_data: []Custom_Line_Height_Data,
	schedule_data: rawptr,
	schedule_at_next_animation_frame: proc(data: rawptr, callback_data: rawptr, callback: proc(data: rawptr)) -> base.Disposable,
) -> ^View_Layout {
	l := new(View_Layout)
	l.configuration = configuration
	options := configuration.options
	lines_layout_init(
		&l.lines_layout,
		line_count,
		int(options.line_height),
		options.padding.top,
		options.padding.bottom,
		custom_line_height_data,
	)
	base.scrollable_init(
		&l.scrollable,
		{
			force_integer_values = true,
			data = schedule_data,
			schedule_at_next_animation_frame = schedule_at_next_animation_frame,
		},
	)
	configure_smooth_scroll_duration(l)
	set_scroll_dimensions(
		l,
		editor_scroll_dimensions(f64(options.layout_info.content_width), 0, f64(options.layout_info.height), 0),
	)
	update_height(l)
	return l
}

view_layout_destroy :: proc(l: ^View_Layout) {
	base.scrollable_destroy(&l.scrollable)
	base.emitter_destroy(&l.on_did_content_size_change)
	lines_layout_destroy(&l.lines_layout)
	free(l)
}

@(private = "file")
set_scroll_dimensions :: proc(l: ^View_Layout, dimensions: Editor_Scroll_Dimensions) {
	if l.dimensions == dimensions do return
	old := l.dimensions
	l.dimensions = dimensions
	base.scrollable_set_scroll_dimensions(
		&l.scrollable,
		{
			width = dimensions.width,
			scroll_width = dimensions.scroll_width,
			height = dimensions.height,
			scroll_height = dimensions.scroll_height,
		},
		true,
	)
	width_changed := old.content_width != dimensions.content_width
	height_changed := old.content_height != dimensions.content_height
	if width_changed || height_changed {
		base.fire(
			&l.on_did_content_size_change,
			Content_Size_Changed_Event {
				old_content_width = old.content_width,
				old_content_height = old.content_height,
				content_width = dimensions.content_width,
				content_height = dimensions.content_height,
				content_width_changed = width_changed,
				content_height_changed = height_changed,
			},
		)
	}
}

view_layout_get_scrollable :: proc(l: ^View_Layout) -> ^base.Scrollable {return &l.scrollable}

view_layout_on_height_maybe_changed :: proc(l: ^View_Layout) {update_height(l)}

@(private = "file")
configure_smooth_scroll_duration :: proc(l: ^View_Layout) {
	base.scrollable_set_smooth_scroll_duration(
		&l.scrollable,
		l.configuration.options.smooth_scrolling ? SMOOTH_SCROLLING_TIME : 0,
	)
}

// ---- begin view event handlers

view_layout_on_configuration_changed :: proc(l: ^View_Layout, e: ^Configuration_Changed_Event) {
	options := l.configuration.options
	if e.values[.Line_Height] do lines_layout_set_default_line_height(&l.lines_layout, int(options.line_height))
	if e.values[.Padding] do lines_layout_set_padding(&l.lines_layout, options.padding.top, options.padding.bottom)
	if e.values[.Layout_Info] {
		width := f64(options.layout_info.content_width)
		height := f64(options.layout_info.height)
		content_width := l.dimensions.content_width
		set_scroll_dimensions(
			l,
			editor_scroll_dimensions(width, content_width, height, compute_content_height(l, width, height, content_width)),
		)
	} else {
		update_height(l)
	}
	if e.values[.Smooth_Scrolling] do configure_smooth_scroll_duration(l)
}

view_layout_on_flushed :: proc(l: ^View_Layout, line_count: int, custom_line_height_data: []Custom_Line_Height_Data) {
	lines_layout_on_flushed(&l.lines_layout, line_count, custom_line_height_data)
}

view_layout_on_lines_deleted :: proc(l: ^View_Layout, from_line_number, to_line_number: int) {
	lines_layout_on_lines_deleted(&l.lines_layout, from_line_number, to_line_number)
}

view_layout_on_lines_inserted :: proc(l: ^View_Layout, from_line_number, to_line_number: int) {
	lines_layout_on_lines_inserted(&l.lines_layout, from_line_number, to_line_number)
}

// ---- end view event handlers

@(private = "file")
horizontal_scrollbar_height :: proc(l: ^View_Layout, width, scroll_width: f64) -> f64 {
	scrollbar := &l.configuration.options.scrollbar
	if scrollbar.horizontal == .Hidden || width >= scroll_width do return 0 // horizontal scrollbar not visible
	return f64(scrollbar.horizontal_scrollbar_size)
}

@(private = "file")
compute_content_height :: proc(l: ^View_Layout, width, height, content_width: f64) -> f64 {
	options := l.configuration.options
	result := f64(lines_layout_get_lines_total_height(&l.lines_layout))
	if options.scroll_beyond_last_line {
		result += max(0, height - f64(options.line_height) - f64(options.padding.bottom))
	} else if !options.scrollbar.ignore_horizontal_scrollbar_in_content_height {
		result += horizontal_scrollbar_height(l, width, content_width)
	}
	return result
}

@(private = "file")
update_height :: proc(l: ^View_Layout) {
	d := l.dimensions
	set_scroll_dimensions(
		l,
		editor_scroll_dimensions(d.width, d.content_width, d.height, compute_content_height(l, d.width, d.height, d.content_width)),
	)
}

// ---- Layouting logic

view_layout_get_current_viewport :: proc(l: ^View_Layout) -> Viewport {
	position := base.scrollable_get_current_scroll_position(&l.scrollable)
	return viewport_create(position.scroll_top, position.scroll_left, l.dimensions.width, l.dimensions.height)
}

view_layout_get_future_viewport :: proc(l: ^View_Layout) -> Viewport {
	position := base.scrollable_get_future_scroll_position(&l.scrollable)
	return viewport_create(position.scroll_top, position.scroll_left, l.dimensions.width, l.dimensions.height)
}

@(private = "file")
compute_content_width :: proc(l: ^View_Layout) -> f64 {
	options := l.configuration.options
	max_line_width := l.max_line_width
	character_width := options.font_info.typical_halfwidth_character_width
	vertical_scrollbar_width := f64(options.layout_info.vertical_scrollbar_width)
	if options.wrapping_info.is_viewport_wrapping {
		if max_line_width > f64(options.layout_info.content_width) + character_width {
			// This is a case where viewport wrapping is on, but the line extends above the viewport
			if options.minimap.enabled && options.minimap.side == .Right {
				// We need to accommodate the scrollbar width
				return max_line_width + vertical_scrollbar_width
			}
		}
		return max_line_width
	}
	extra_horizontal_space := f64(options.scroll_beyond_last_column) * character_width
	whitespace_min_width := f64(lines_layout_get_whitespace_min_width(&l.lines_layout))
	return max(
		max_line_width + extra_horizontal_space + vertical_scrollbar_width,
		whitespace_min_width,
		l.overlay_widgets_min_width,
	)
}

view_layout_set_max_line_width :: proc(l: ^View_Layout, max_line_width: f64) {
	l.max_line_width = max_line_width
	update_content_width(l)
}

view_layout_set_overlay_widgets_min_width :: proc(l: ^View_Layout, max_min_width: f64) {
	l.overlay_widgets_min_width = max_min_width
	update_content_width(l)
}

@(private = "file")
update_content_width :: proc(l: ^View_Layout) {
	d := l.dimensions
	set_scroll_dimensions(l, editor_scroll_dimensions(d.width, compute_content_width(l), d.height, d.content_height))
	// The height might depend on the fact that there is a horizontal scrollbar or not
	update_height(l)
}

// ---- view state

view_layout_save_state :: proc(l: ^View_Layout) -> View_Layout_State {
	position := base.scrollable_get_future_scroll_position(&l.scrollable)
	first_line_number := lines_layout_get_line_number_at_or_after_vertical_offset(&l.lines_layout, position.scroll_top)
	whitespace_above := lines_layout_get_whitespace_accumulated_height_before_line_number(&l.lines_layout, first_line_number)
	return {
		scroll_top = position.scroll_top,
		scroll_top_without_view_zones = position.scroll_top - f64(whitespace_above),
		scroll_left = position.scroll_left,
	}
}

// ----

// The accessor is only valid during the callback. Returns whether anything changed.
view_layout_change_whitespace :: proc(
	l: ^View_Layout,
	data: rawptr,
	callback: proc(data: rawptr, accessor: ^Whitespace_Change_Accessor),
) -> bool {
	had_a_change := lines_layout_change_whitespace(&l.lines_layout, data, callback)
	if had_a_change do update_height(l)
	return had_a_change
}

// The accessor is only valid during the callback. Returns whether anything changed.
view_layout_change_special_line_heights :: proc(
	l: ^View_Layout,
	data: rawptr,
	callback: proc(data: rawptr, accessor: ^Line_Height_Change_Accessor),
) -> bool {
	had_a_change := lines_layout_change_line_heights(&l.lines_layout, data, callback)
	if had_a_change do update_height(l)
	return had_a_change
}

view_layout_get_vertical_offset_for_line_number :: proc(l: ^View_Layout, line_number: int, include_view_zones := false) -> f64 {
	return f64(lines_layout_get_vertical_offset_for_line_number(&l.lines_layout, line_number, include_view_zones))
}

view_layout_get_vertical_offset_after_line_number :: proc(l: ^View_Layout, line_number: int, include_view_zones := false) -> f64 {
	return f64(lines_layout_get_vertical_offset_after_line_number(&l.lines_layout, line_number, include_view_zones))
}

view_layout_get_line_height_for_line_number :: proc(l: ^View_Layout, line_number: int) -> f64 {
	return f64(lines_layout_get_line_height_for_line_number(&l.lines_layout, line_number))
}

// The lines with a custom height, in order. Borrowed until the heights change; `lines_layout.line_heights_manager.version`
// tells whether they changed.
view_layout_get_custom_line_heights :: proc(l: ^View_Layout) -> []Custom_Line_Height {
	return lines_layout_get_custom_line_heights(&l.lines_layout)
}

view_layout_is_after_lines :: proc(l: ^View_Layout, vertical_offset: f64) -> bool {
	return lines_layout_is_after_lines(&l.lines_layout, vertical_offset)
}

view_layout_is_in_top_padding :: proc(l: ^View_Layout, vertical_offset: f64) -> bool {
	return lines_layout_is_in_top_padding(&l.lines_layout, vertical_offset)
}

view_layout_is_in_bottom_padding :: proc(l: ^View_Layout, vertical_offset: f64) -> bool {
	return lines_layout_is_in_bottom_padding(&l.lines_layout, vertical_offset)
}

view_layout_get_line_number_at_vertical_offset :: proc(l: ^View_Layout, vertical_offset: f64) -> int {
	return lines_layout_get_line_number_at_or_after_vertical_offset(&l.lines_layout, vertical_offset)
}

view_layout_get_whitespace_at_vertical_offset :: proc(l: ^View_Layout, vertical_offset: f64) -> (View_Whitespace_Viewport_Data, bool) {
	return lines_layout_get_whitespace_at_vertical_offset(&l.lines_layout, vertical_offset)
}

// `relative_vertical_offset` is allocated with `allocator`.
view_layout_get_lines_viewport_data :: proc(l: ^View_Layout, allocator := context.allocator) -> Partial_View_Lines_Viewport_Data {
	box := view_layout_get_current_viewport(l)
	return lines_layout_get_lines_viewport_data(&l.lines_layout, box.top, box.top + box.height, allocator)
}

// `relative_vertical_offset` is allocated with `allocator`.
view_layout_get_lines_viewport_data_at_scroll_top :: proc(
	l: ^View_Layout,
	scroll_top: f64,
	allocator := context.allocator,
) -> Partial_View_Lines_Viewport_Data {
	// do some minimal validations on scroll_top
	top := max(0, min(scroll_top, l.dimensions.scroll_height - l.dimensions.height))
	return lines_layout_get_lines_viewport_data(&l.lines_layout, top, top + l.dimensions.height, allocator)
}

view_layout_get_whitespace_viewport_data :: proc(l: ^View_Layout, allocator := context.allocator) -> []View_Whitespace_Viewport_Data {
	box := view_layout_get_current_viewport(l)
	return lines_layout_get_whitespace_viewport_data(&l.lines_layout, box.top, box.top + box.height, allocator)
}

view_layout_get_whitespaces :: proc(l: ^View_Layout, allocator := context.allocator) -> []Editor_Whitespace {
	return lines_layout_get_whitespaces(&l.lines_layout, allocator)
}

// ----

view_layout_get_content_width :: proc(l: ^View_Layout) -> f64 {return l.dimensions.content_width}
view_layout_get_scroll_width :: proc(l: ^View_Layout) -> f64 {return l.dimensions.scroll_width}
view_layout_get_content_height :: proc(l: ^View_Layout) -> f64 {return l.dimensions.content_height}
view_layout_get_scroll_height :: proc(l: ^View_Layout) -> f64 {return l.dimensions.scroll_height}

view_layout_get_current_scroll_left :: proc(l: ^View_Layout) -> f64 {
	return base.scrollable_get_current_scroll_position(&l.scrollable).scroll_left
}

view_layout_get_current_scroll_top :: proc(l: ^View_Layout) -> f64 {
	return base.scrollable_get_current_scroll_position(&l.scrollable).scroll_top
}

view_layout_validate_scroll_position :: proc(l: ^View_Layout, position: New_Scroll_Position) -> base.Scroll_Position {
	return base.scrollable_validate_scroll_position(&l.scrollable, position)
}

view_layout_set_scroll_position :: proc(l: ^View_Layout, position: New_Scroll_Position, type: Scroll_Type) {
	switch type {
	case .Immediate: base.scrollable_set_scroll_position_now(&l.scrollable, position)
	case .Smooth: base.scrollable_set_scroll_position_smooth(&l.scrollable, position)
	}
}

view_layout_has_pending_scroll_animation :: proc(l: ^View_Layout) -> bool {
	return base.scrollable_has_pending_scroll_animation(&l.scrollable)
}

view_layout_delta_scroll_now :: proc(l: ^View_Layout, delta_scroll_left, delta_scroll_top: f64) {
	position := base.scrollable_get_current_scroll_position(&l.scrollable)
	base.scrollable_set_scroll_position_now(
		&l.scrollable,
		{scroll_left = position.scroll_left + delta_scroll_left, scroll_top = position.scroll_top + delta_scroll_top},
	)
}
