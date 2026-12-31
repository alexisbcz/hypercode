// Ported from vscode/src/vs/editor/browser/viewParts/minimap/minimap.ts (MIT)
//
// The characters go into a pixel canvas: only the rows that change are drawn and uploaded. Selections, decorations and section headers
// are a second canvas of vector commands on top of it.
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode/utf16"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

// The orthogonal distance to the slider at which dragging "resets". This implements "snapping"
@(private = "file")
POINTER_DRAG_RESET_DISTANCE :: 140
@(private = "file")
GUTTER_DECORATION_WIDTH :: 2
@(private = "file")
GUTTER_WIDTH :: ec.MINIMAP_GUTTER_WIDTH

@(private = "file")
Minimap_Line :: struct {
	dy: int, // the row of the canvas where the line starts; -1 = not drawn
}

// What dragging the slider started with.
@(private = "file")
Slider_Drag :: struct {
	initial_pos_x, initial_pos_y: f64,
	// In `fit`/`fill` mode several editor positions share one slider position (inside a view zone, or near the end with a tall view
	// zone), so put the editor back instead of mapping the slider back
	initial_editor_scroll_top:    f64,
	initial_slider_state:         Minimap_Layout,
}

// `Minimap` and `InnerMinimap`: a zoomed out view of the file beside the editor scrollbar. End it with view_part_destroy.
Minimap :: struct {
	using part:                     View_Part,
	tokens_color_tracker:           ^ec.Minimap_Tokens_Color_Tracker, // shared
	selections:                     [dynamic]ec.Range,
	options:                        Minimap_Options,
	is_sampling:                    bool,
	sampling:                       Minimap_Sampling_State, // while `is_sampling`
	should_check_sampling:          bool,
	section_header_cache:           base.Lru_Cache(string, string16), // owns both

	dom_node:                       ^dom.Element,
	shadow:                         ^dom.Element,
	canvas:                         ^dom.Element,
	decorations_canvas:             ^dom.Element,
	decorations_frame:              Canvas_Frame,
	slider:                         ^dom.Element,
	slider_horizontal:              ^dom.Element,

	selection_color:                Maybe(base.Color),
	render_decorations:             bool,
	is_mouse_over_minimap:          bool,
	hide_delayed_scheduler:         base.Run_Once_Scheduler,
	hide_slider_after_scroll:       base.Run_Once_Scheduler,
	slider_pointer_move_monitor:    ui.Global_Pointer_Move_Monitor,
	slider_drag:                    Slider_Drag,

	// Two images that take turns, so that the lines that stay can be copied from the last one
	buffers:                        [2]Minimap_Image, // empty until needed
	last_used_buffer:               int,
	// `RenderData`: what the canvas shows
	has_last_render_data:           bool,
	rendered_layout:                Minimap_Layout,
	rendered_lines:                 Rendered_Lines_Collection(Minimap_Line),
	allocator:                      runtime.Allocator,
}

minimap_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^Minimap {
	m := new(Minimap)
	view_part_init(&m.part, m, ctx)
	m.allocator = context.allocator
	m.selections.allocator = context.allocator
	m.tokens_color_tracker = ec.minimap_tokens_color_tracker_get()
	m.options = minimap_options_create(ctx, m.tokens_color_tracker)
	m.sampling, _, m.is_sampling = minimap_sampling_state_compute(&m.options, ec.view_model_get_line_count(ctx.view_model), nil)
	base.lru_cache_init(&m.section_header_cache, 10, 1.5)
	m.section_header_cache.data = m
	m.section_header_cache.on_drop = proc(data: rawptr, key: string, value: string16) {
		m := cast(^Minimap)data
		delete(key, m.allocator)
		delete(value, m.allocator)
	}
	invalidate :: proc(line: ^Minimap_Line) {line.dy = -1}
	rendered_lines_collection_init(&m.rendered_lines, Line_Operations(Minimap_Line) {
		create_line        = proc(_: rawptr) -> Minimap_Line {return {-1}},
		on_content_changed = invalidate,
		on_tokens_changed  = invalidate,
	})
	m.selection_color = ec.editor_theme_get_color(&ctx.theme, platform.MINIMAP_SELECTION)

	create_dom(m, vp_document(doc))
	set_event_handlers(m)
	m.prepare_render = proc(data: rawptr, _: ^Rendering_Context) {
		m := cast(^Minimap)data
		if m.should_check_sampling {
			m.should_check_sampling = false
			recreate_line_sampling(m)
		}
	}
	m.render = render
	m.destroy = proc(data: rawptr) {
		m := cast(^Minimap)data
		base.run_once_scheduler_destroy(&m.hide_delayed_scheduler)
		base.run_once_scheduler_destroy(&m.hide_slider_after_scroll)
		ui.global_pointer_move_monitor_destroy(&m.slider_pointer_move_monitor)
		vp_destroy_node(&m.dom_node)
		canvas_frame_destroy(&m.decorations_frame)
		rendered_lines_collection_destroy(&m.rendered_lines)
		minimap_sampling_state_destroy(&m.sampling)
		base.lru_cache_destroy(&m.section_header_cache)
		drop_buffers(m)
		delete(m.selections)
		free(m, m.allocator)
	}
	return m
}

minimap_get_dom_node :: proc(m: ^Minimap) -> ^dom.Element {return m.dom_node}

@(private = "file")
create_dom :: proc(m: ^Minimap, doc: ^dom.Document) {
	m.dom_node = vp_div(doc)
	part_fingerprints_write(m.dom_node, .Minimap)
	update_class_name(m)
	dom.style_set(m.dom_node, .Position, "absolute")
	vp_set_presentation(m.dom_node)

	m.shadow = vp_div(doc, "minimap-shadow-hidden")
	m.canvas = dom.create_element(doc, "canvas")
	dom.style_set(m.canvas, .Position, "absolute")
	dom.style_set_px(m.canvas, .Left, 0)

	m.decorations_canvas = dom.create_element(doc, "canvas")
	dom.style_set(m.decorations_canvas, .Position, "absolute")
	dom.set_class_name(m.decorations_canvas, "minimap-decorations-layer")
	dom.style_set_px(m.decorations_canvas, .Left, 0)
	dom.style_set(m.decorations_canvas, .Font_Weight, "500")
	dom.style_set(m.decorations_canvas, .Font_Family, ui.DEFAULT_FONT_FAMILY)
	canvas_frame_init(&m.decorations_frame, m.decorations_canvas)

	m.slider = vp_div(doc, "minimap-slider")
	dom.style_set(m.slider, .Position, "absolute")
	vp_set_layer_hinting(m.slider, true)
	dom.style_set(m.slider, .Contain, "strict")
	m.slider_horizontal = vp_div(doc, "minimap-slider-horizontal")
	dom.style_set(m.slider_horizontal, .Position, "absolute")
	dom.append_child(m.slider, m.slider_horizontal)
	dom.append_children(m.dom_node, m.shadow, m.canvas, m.decorations_canvas, m.slider)
	apply_layout(m)

	base.run_once_scheduler_init(&m.hide_delayed_scheduler, m, proc(data: rawptr) {
		m := cast(^Minimap)data
		if m.is_mouse_over_minimap do hide_soon(m)
		else do dom.toggle_class(m.dom_node, "active", false)
	}, 500)
	base.run_once_scheduler_init(&m.hide_slider_after_scroll, m, proc(data: rawptr) {
		dom.toggle_class((cast(^Minimap)data).dom_node, "slider-scrolling", false)
	}, 500)

	base.store_add(&m.store, dom.add_listener(m.dom_node, .Mouse_Over, m, proc(data: rawptr, _: ^dom.Event) {(cast(^Minimap)data).is_mouse_over_minimap = true}))
	base.store_add(&m.store, dom.add_listener(m.dom_node, .Mouse_Leave, m, proc(data: rawptr, _: ^dom.Event) {(cast(^Minimap)data).is_mouse_over_minimap = false}))
	base.store_add(&m.store, dom.add_listener(m.dom_node, .Pointer_Down, m, on_pointer_down))
	base.store_add(&m.store, dom.add_listener(m.slider, .Pointer_Down, m, proc(data: rawptr, e: ^dom.Event) {
		m := cast(^Minimap)data
		dom.prevent_default(e)
		dom.stop_propagation(e)
		if e.button == 0 && m.has_last_render_data do start_slider_dragging(m, e, e.client_y)
	}))
}

@(private = "file")
hide_soon :: proc(m: ^Minimap) {
	base.run_once_scheduler_cancel(&m.hide_delayed_scheduler)
	base.run_once_scheduler_schedule(&m.hide_delayed_scheduler)
}

@(private = "file")
update_class_name :: proc(m: ^Minimap) {
	autohide := ""
	switch m.options.autohide {
	case .None:
	case .Mouseover: autohide = " minimap-autohide-mouseover"
	case .Scroll: autohide = " minimap-autohide-scroll"
	}
	slider := " slider-always" if m.options.show_slider == .Always else " slider-mouseover"
	dom.set_class_name(m.dom_node, strings.concatenate({"minimap", slider, autohide}, context.temp_allocator))
}

@(private = "file")
apply_layout :: proc(m: ^Minimap) {
	o := &m.options
	dom.style_set_px(m.dom_node, .Left, o.minimap_left)
	dom.style_set_px(m.dom_node, .Width, o.minimap_width)
	dom.style_set_px(m.dom_node, .Height, o.minimap_height)
	// The minimap is drawn on top of the editor contents, and its canvas can be narrower than the minimap (at fractional pixel ratios)
	// and is styled slightly translucent. When the minimap background is opaque, paint it behind the canvas too, so the text and line
	// highlights underneath don't show through. A translucent `minimap.background` is a deliberate choice to see the code underneath,
	// so it is left as is.
	if b := o.background_color; b.a == 255 do dom.style_set(m.dom_node, .Background_Color, fmt.tprintf("rgb(%d, %d, %d)", b.r, b.g, b.b))
	else do dom.style_remove(m.dom_node, .Background_Color)
	dom.style_set_px(m.shadow, .Height, o.minimap_height)

	for canvas in ([2]^dom.Element{m.canvas, m.decorations_canvas}) {
		dom.style_set_px(canvas, .Width, o.canvas_outer_width)
		dom.style_set_px(canvas, .Height, o.canvas_outer_height)
	}
	dom.canvas_set_size(m.canvas, o.canvas_inner_width, o.canvas_inner_height)
	canvas_frame_set_size(&m.decorations_frame, o.canvas_inner_width, o.canvas_inner_height)
	m.render_decorations = true

	// Labels are measured and shaped at their size in CSS pixels; `text_scale` is what the canvas adds to that
	dom.style_set_px(m.decorations_canvas, .Font_Size, o.section_header_font_size / o.pixel_ratio)
	dom.style_set_px(m.decorations_canvas, .Letter_Spacing, o.section_header_letter_spacing / o.pixel_ratio)
	m.decorations_frame.text_scale = {1, 1}
	if o.canvas_inner_width > 0 && o.canvas_inner_height > 0 {
		m.decorations_frame.text_scale = {
			horizontal_scale(o) * o.canvas_outer_width / f64(o.canvas_inner_width) * o.pixel_ratio,
			o.canvas_outer_height / f64(o.canvas_inner_height) * o.pixel_ratio,
		}
	}
	dom.style_set_px(m.slider, .Width, o.minimap_width)
}

// With `minimap.size: fill` the canvas backing store can be wider than its CSS size, which would squeeze the text horizontally
@(private = "file")
horizontal_scale :: proc(o: ^Minimap_Options) -> f64 {
	outer := o.canvas_outer_width * o.pixel_ratio
	return max(1, f64(o.canvas_inner_width) / outer) if outer > 0 else 1
}

@(private = "file")
drop_buffers :: proc(m: ^Minimap) {
	for &b in m.buffers {
		delete(b.data, m.allocator)
		b = {}
	}
}

@(private = "file")
drop_last_render_data :: proc(m: ^Minimap) {
	m.has_last_render_data = false
	rendered_lines_collection_flush(&m.rendered_lines)
}

// ---- pointer

@(private = "file")
on_pointer_down :: proc(data: rawptr, e: ^dom.Event) {
	m := cast(^Minimap)data
	dom.prevent_default(e)
	if m.options.render_minimap == .None || !m.has_last_render_data || e.button != 0 do return
	if m.options.size != .Proportional {
		// pretend the click occurred in the center of the slider
		position := ui.get_dom_node_page_position(m.slider)
		start_slider_dragging(m, e, position.top + position.height / 2)
		return
	}
	offset_y := e.client_y - dom.get_bounding_client_rect(m.dom_node).y
	internal_offset_y := f64(m.options.canvas_inner_height) / m.options.canvas_outer_height * offset_y
	line_index := int(math.floor(internal_offset_y / f64(m.options.minimap_line_height)))
	line_number := line_index + m.rendered_layout.start_line_number - m.rendered_layout.top_padding_line_count
	reveal_line_number(m, clamp(line_number, 1, get_line_count(m)))
}

@(private = "file")
start_slider_dragging :: proc(m: ^Minimap, e: ^dom.Event, initial_pos_y: f64) {
	if e.target == nil || e.target.kind != .Element do return
	m.slider_drag = {
		initial_pos_x             = e.client_x,
		initial_pos_y             = initial_pos_y,
		initial_editor_scroll_top = ec.view_layout_get_current_scroll_top(m.ctx.view_layout),
		initial_slider_state      = m.rendered_layout,
	}
	dom.toggle_class(m.slider, "active", true)

	handle_pointer_move :: proc(m: ^Minimap, pos_y, pos_x: f64) {
		d := &m.slider_drag
		when base.IS_WINDOWS {
			position := ui.get_dom_node_page_position(m.dom_node)
			pointer_orthogonal_delta := min(abs(pos_x - d.initial_pos_x), abs(pos_x - position.left), abs(pos_x - position.left - position.width))
			if pointer_orthogonal_delta > POINTER_DRAG_RESET_DISTANCE {
				// The pointer has wondered away from the scrollbar => reset dragging
				set_editor_scroll_top(m, d.initial_editor_scroll_top)
				return
			}
		}
		if delta := pos_y - d.initial_pos_y; delta == 0 do set_editor_scroll_top(m, d.initial_editor_scroll_top)
		else do set_scroll_top(m, minimap_layout_get_desired_scroll_top_from_delta(&d.initial_slider_state, delta))
	}
	if e.client_y != initial_pos_y do handle_pointer_move(m, e.client_y, e.client_x)
	ui.global_pointer_move_monitor_start_monitoring(&m.slider_pointer_move_monitor, e.target, e.buttons, m, proc(data: rawptr, e: ^dom.Event) {
		handle_pointer_move(cast(^Minimap)data, e.client_y, e.client_x)
	}, proc(data: rawptr, _: ^dom.Event) {
		dom.toggle_class((cast(^Minimap)data).slider, "active", false)
	})
}

// ---- view events

@(private = "file")
on_options_maybe_changed :: proc(m: ^Minimap) -> bool {
	options := minimap_options_create(m.ctx, m.tokens_color_tracker)
	if m.options == options do return false
	m.options = options
	recreate_line_sampling(m)
	drop_last_render_data(m)
	drop_buffers(m)
	apply_layout(m)
	update_class_name(m)
	return true
}

@(private = "file")
rows_changed :: proc(m: ^Minimap, from_line_number, count: int) -> bool {
	return m.has_last_render_data && rendered_lines_collection_on_lines_changed(&m.rendered_lines, from_line_number, count)
}

@(private = "file")
rows_deleted :: proc(m: ^Minimap, from_line_number, to_line_number: int) {
	if m.has_last_render_data do rendered_lines_collection_on_lines_deleted(&m.rendered_lines, from_line_number, to_line_number)
}

@(private = "file")
rows_inserted :: proc(m: ^Minimap, from_line_number, to_line_number: int) {
	if m.has_last_render_data do rendered_lines_collection_on_lines_inserted(&m.rendered_lines, from_line_number, to_line_number)
}

@(private = "file")
set_event_handlers :: proc(m: ^Minimap) {
	m.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		return on_options_maybe_changed(cast(^Minimap)data)
	}
	m.on_cursor_state_changed = proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
		m := cast(^Minimap)data
		clear(&m.selections)
		for s in e.selections do append(&m.selections, s.range)
		m.render_decorations = true
		return true
	}
	m.on_decorations_changed = proc(data: rawptr, e: ec.View_Decorations_Changed_Event) -> bool {
		if !e.affects_minimap do return false
		(cast(^Minimap)data).render_decorations = true
		return true
	}
	m.on_flushed = proc(data: rawptr, _: ec.View_Flushed_Event) -> bool {
		m := cast(^Minimap)data
		if m.is_sampling do m.should_check_sampling = true
		drop_last_render_data(m)
		return true
	}
	m.on_lines_changed = proc(data: rawptr, e: ec.View_Lines_Changed_Event) -> bool {
		m := cast(^Minimap)data
		if !m.is_sampling do return rows_changed(m, e.from_line_number, e.count)
		start, end, ok := minimap_sampling_state_model_line_range_to_minimap_line_range(&m.sampling, e.from_line_number, e.from_line_number + e.count - 1)
		return ok && rows_changed(m, start, end - start + 1)
	}
	m.on_lines_deleted = proc(data: rawptr, e: ec.View_Lines_Deleted_Event) -> bool {
		m := cast(^Minimap)data
		if m.is_sampling {
			start, end := minimap_sampling_state_on_lines_deleted(&m.sampling, e)
			if start <= end do rows_changed(m, start + 1, end - start + 1)
			m.should_check_sampling = true
		} else {
			rows_deleted(m, e.from_line_number, e.to_line_number)
		}
		return true
	}
	m.on_lines_inserted = proc(data: rawptr, e: ec.View_Lines_Inserted_Event) -> bool {
		m := cast(^Minimap)data
		if m.is_sampling {
			minimap_sampling_state_on_lines_inserted(&m.sampling, e)
			m.should_check_sampling = true
		} else {
			rows_inserted(m, e.from_line_number, e.to_line_number)
		}
		return true
	}
	m.on_scroll_changed = proc(data: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {
		m := cast(^Minimap)data
		if m.options.autohide == .Scroll && (e.scroll_top_changed || e.scroll_height_changed) {
			dom.toggle_class(m.dom_node, "active", true)
			hide_soon(m)
		}
		if m.options.show_slider == .Mouseover && e.scroll_top_changed {
			dom.toggle_class(m.dom_node, "slider-scrolling", true)
			base.run_once_scheduler_schedule(&m.hide_slider_after_scroll)
		}
		m.render_decorations = true
		return true
	}
	m.on_theme_changed = proc(data: rawptr, _: ec.View_Theme_Changed_Event) -> bool {
		m := cast(^Minimap)data
		m.selection_color = ec.editor_theme_get_color(&m.ctx.theme, platform.MINIMAP_SELECTION)
		m.render_decorations = true
		on_options_maybe_changed(m)
		return true
	}
	m.on_tokens_changed = proc(data: rawptr, e: ec.View_Tokens_Changed_Event) -> bool {
		m := cast(^Minimap)data
		if !m.has_last_render_data do return false
		if !m.is_sampling do return rendered_lines_collection_on_tokens_changed(&m.rendered_lines, e.ranges)
		ranges := make([dynamic]ec.Line_Number_Range, 0, len(e.ranges), context.temp_allocator)
		for r in e.ranges {
			start, end, ok := minimap_sampling_state_model_line_range_to_minimap_line_range(&m.sampling, r.from_line_number, r.to_line_number)
			if ok do append(&ranges, ec.Line_Number_Range{start, end})
		}
		return len(ranges) > 0 && rendered_lines_collection_on_tokens_changed(&m.rendered_lines, ranges[:])
	}
	m.on_tokens_colors_changed = proc(data: rawptr, _: ec.View_Tokens_Colors_Changed_Event) -> bool {
		m := cast(^Minimap)data
		on_options_maybe_changed(m)
		drop_last_render_data(m)
		drop_buffers(m)
		return true
	}
	m.on_zones_changed = proc(data: rawptr, _: ec.View_Zones_Changed_Event) -> bool {
		drop_last_render_data(cast(^Minimap)data)
		return true
	}
}

// ---- the model of the minimap: the view model, or the sampled lines of it

@(private = "file")
recreate_line_sampling :: proc(m: ^Minimap) {
	was_sampling := m.is_sampling
	state, events, ok := minimap_sampling_state_compute(&m.options, ec.view_model_get_line_count(m.ctx.view_model), &m.sampling if was_sampling else nil)
	minimap_sampling_state_destroy(&m.sampling)
	m.sampling, m.is_sampling = state, ok
	if !was_sampling || !ok do return
	for e in events {
		switch e.kind {
		case .Deleted: rows_deleted(m, e.from_line_number, e.to_line_number)
		case .Inserted: rows_inserted(m, e.from_line_number, e.to_line_number)
		case .Flush: drop_last_render_data(m)
		}
	}
}

@(private = "file")
get_line_count :: proc(m: ^Minimap) -> int {
	return len(m.sampling.minimap_lines) if m.is_sampling else ec.view_model_get_line_count(m.ctx.view_model)
}

@(private = "file")
view_line :: proc(m: ^Minimap, line_number: int) -> int {
	return m.sampling.minimap_lines[line_number - 1] if m.is_sampling else line_number
}

@(private = "file")
get_minimap_lines_rendering_data :: proc(m: ^Minimap, start_line_number, end_line_number: int, needed: []bool) -> []Maybe(ec.View_Line_Data) {
	if !m.is_sampling {
		return ec.view_model_get_minimap_lines_rendering_data(m.ctx.view_model, start_line_number, end_line_number, needed, context.temp_allocator).data
	}
	result := make([]Maybe(ec.View_Line_Data), len(needed), context.temp_allocator)
	for &line, i in result do if needed[i] {
		line = ec.view_model_get_view_line_data(m.ctx.view_model, view_line(m, start_line_number + i), context.temp_allocator)
	}
	return result
}

// Sorted, in the temporary allocator.
@(private = "file")
get_selections :: proc(m: ^Minimap) -> []ec.Range {
	result := slice.clone(m.selections[:], context.temp_allocator)
	if m.is_sampling do for &r in result {
		r.start_line_number, r.end_line_number = minimap_sampling_state_decoration_line_range_to_minimap_line_range(&m.sampling, r.start_line_number, r.end_line_number)
	}
	slice.stable_sort_by(result, proc(a, b: ec.Range) -> bool {return ec.range_compare_ranges_using_starts(a, b) < 0})
	return result
}

// Those with minimap options on the given minimap lines, with ranges of minimap lines, in the temporary allocator.
@(private = "file")
get_minimap_decorations_in_viewport :: proc(m: ^Minimap, start_line_number, end_line_number: int, section_headers: bool) -> []ec.View_Model_Decoration {
	vm := m.ctx.view_model
	view_end := view_line(m, end_line_number)
	visible_range := ec.range_create(view_line(m, start_line_number), 1, view_end, ec.view_model_get_line_max_column(vm, view_end))
	result := make([dynamic]ec.View_Model_Decoration, context.temp_allocator)
	for d in ec.view_model_get_minimap_decorations_in_range(vm, visible_range, context.temp_allocator) {
		if d.options.minimap == nil || (d.options.minimap.section_header_style != nil) != section_headers do continue
		decoration := d
		if m.is_sampling {
			decoration.range = ec.range_create(
				minimap_sampling_state_model_line_to_minimap_line(&m.sampling, d.range.start_line_number),
				d.range.start_column,
				minimap_sampling_state_model_line_to_minimap_line(&m.sampling, d.range.end_line_number),
				d.range.end_column,
			)
		}
		append(&result, decoration)
	}
	return result[:]
}

@(private = "file")
reveal_line_number :: proc(m: ^Minimap, line_number: int) {
	line := view_line(m, line_number)
	ec.view_model_reveal_range(m.ctx.view_model, "mouse", false, ec.range_create(line, 1, line, 1), .Center, .Smooth)
}

// In `fit`/`fill` mode, `scroll_top` is measured without view zones.
@(private = "file")
set_scroll_top :: proc(m: ^Minimap, scroll_top: f64) {
	top := scroll_top
	if m.options.minimap_height_is_editor_height {
		layout := m.ctx.view_layout
		top = minimap_layout_get_scroll_top_from_zone_free_scroll_top(
			layout,
			ec.view_model_get_line_count(m.ctx.view_model),
			m.options.line_height,
			f64(m.options.padding_top),
			f64(ec.view_layout_get_current_viewport(layout).height),
			scroll_top,
			ec.view_layout_get_scroll_height(layout),
		)
	}
	set_editor_scroll_top(m, top)
}

@(private = "file")
set_editor_scroll_top :: proc(m: ^Minimap, scroll_top: f64) {
	ec.view_layout_set_scroll_position(m.ctx.view_layout, {scroll_top = scroll_top}, .Immediate)
}

// ---- rendering

@(private = "file")
render :: proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
	m := cast(^Minimap)data
	o := &m.options
	if o.render_minimap == .None {
		dom.set_class_name(m.shadow, "minimap-shadow-hidden")
		dom.style_set_px(m.slider_horizontal, .Width, 0)
		dom.style_set_px(m.slider_horizontal, .Height, 0)
		return
	}
	at_the_right := ctx.scroll_left + ctx.viewport_width >= ctx.scroll_width
	dom.set_class_name(m.shadow, "minimap-shadow-hidden" if at_the_right else "minimap-shadow-visible")

	real_line_count := ec.view_model_get_line_count(m.ctx.view_model)
	c := Minimap_Rendering_Context {
		viewport_contains_whitespace_gaps = len(ctx.viewport_data.whitespace_viewport_data) > 0,
		scroll_width                      = ctx.scroll_width,
		scroll_height                     = ctx.scroll_height,
		viewport_start_line_number        = ctx.visible_range.start_line_number,
		viewport_end_line_number          = ctx.visible_range.end_line_number,
		scroll_top                        = ctx.scroll_top,
		scroll_left                       = ctx.scroll_left,
		viewport_width                    = ctx.viewport_width,
		viewport_height                   = ctx.viewport_height,
	}
	if o.minimap_height_is_editor_height {
		c.scroll_top, c.scroll_height = minimap_layout_get_zone_free_scroll_position(
			m.ctx.view_layout,
			real_line_count,
			o.line_height,
			f64(o.padding_top),
			c.viewport_start_line_number,
			c.viewport_height,
			ctx.scroll_top,
			ctx.scroll_height,
		)
	}
	if m.is_sampling {
		c.viewport_start_line_number = minimap_sampling_state_model_line_to_minimap_line(&m.sampling, c.viewport_start_line_number)
		c.viewport_end_line_number = minimap_sampling_state_model_line_to_minimap_line(&m.sampling, c.viewport_end_line_number)
	}
	c.viewport_start_line_number_vertical_offset = rendering_context_get_vertical_offset_for_line_number(ctx, c.viewport_start_line_number)
	c.viewport_start_line_number_line_height = rendering_context_get_line_height_for_line_number(ctx, c.viewport_start_line_number)

	layout := minimap_layout_create(o, c, get_line_count(m), real_line_count, &m.rendered_layout if m.has_last_render_data else nil)
	dom.style_set(m.slider, .Display, "block" if layout.slider_needed else "none")
	dom.style_set_px(m.slider, .Top, layout.slider_top)
	dom.style_set_px(m.slider, .Height, layout.slider_height)
	dom.style_set_px(m.slider_horizontal, .Left, 0)
	dom.style_set_px(m.slider_horizontal, .Width, o.minimap_width)
	dom.style_set_px(m.slider_horizontal, .Top, 0)
	dom.style_set_px(m.slider_horizontal, .Height, layout.slider_height)

	render_all_decorations(m, &layout)
	render_lines(m, &layout)
}

// What the highlights of a frame share.
@(private = "file")
Highlights :: struct {
	m:           ^Minimap,
	frame:       ^Canvas_Frame,
	layout:      ^Minimap_Layout,
	tab_size:    int,
	highlighted: []bool, // the lines that have a line highlight, from `layout.start_line_number`
	offsets:     [][]int, // where the characters of a line start; read once per line
}

@(private = "file")
render_all_decorations :: proc(m: ^Minimap, layout: ^Minimap_Layout) {
	if !m.render_decorations do return
	m.render_decorations = false
	if m.options.canvas_inner_width <= 0 || m.options.canvas_inner_height <= 0 do return
	frame := &m.decorations_frame
	canvas_frame_begin(frame)
	defer canvas_frame_end(frame)
	line_count := layout.end_line_number - layout.start_line_number + 1
	if line_count <= 0 do return

	selections := get_selections(m)
	decorations := get_minimap_decorations_in_viewport(m, layout.start_line_number, layout.end_line_number, false)
	slice.stable_sort_by(decorations, proc(a, b: ec.View_Model_Decoration) -> bool {return a.options.z_index < b.options.z_index})

	// We first need to render line highlights and then render decorations on top of those.
	// But we need to pick a single color for each line, and use that as a line highlight.
	// This needs to be the color of the decoration with the highest z-index, but priority
	// is given to the selection.
	h := Highlights {
		m           = m,
		frame       = frame,
		layout      = layout,
		tab_size    = ec.text_model_get_options(m.ctx.view_model.model).tab_size,
		highlighted = make([]bool, line_count, context.temp_allocator),
		offsets     = make([][]int, line_count, context.temp_allocator),
	}
	selection_color, has_selection_color := m.selection_color.?
	if has_selection_color && base.color_is_transparent(selection_color) do has_selection_color = false
	if has_selection_color do render_selection_line_highlights(&h, selections, vp_color(base.color_transparent(selection_color, 0.5)))
	render_decorations_line_highlights(&h, decorations)
	if has_selection_color do for selection in selections {
		start, end := minimap_layout_intersect_with_viewport(layout, selection) or_continue
		for line in start ..= end do render_decoration_on_line(&h, selection, vp_color(selection_color), line)
	}
	render_decorations_highlights(&h, decorations)
	render_section_headers(m, layout)
}

@(private = "file")
render_selection_line_highlights :: proc(h: ^Highlights, selections: []ec.Range, color: dom.Color) {
	width := f64(h.m.options.canvas_inner_width)
	line_height := h.m.options.minimap_line_height
	y1, y2 := 0, 0
	for selection in selections {
		start, end := minimap_layout_intersect_with_viewport(h.layout, selection) or_continue
		for line in start ..= end do h.highlighted[line - h.layout.start_line_number] = true
		yy1 := minimap_layout_get_y_for_line_number(h.layout, start, line_height)
		yy2 := minimap_layout_get_y_for_line_number(h.layout, end, line_height)
		if y2 >= yy1 {
			// merge into previous
			y2 = yy2
		} else {
			// flush
			canvas_frame_rect(h.frame, GUTTER_WIDTH, f64(y1), width, f64(y2 - y1), color)
			y1, y2 = yy1, yy2
		}
	}
	canvas_frame_rect(h.frame, GUTTER_WIDTH, f64(y1), width, f64(y2 - y1), color)
}

// The colour of a decoration, unless it is invisible.
@(private = "file")
decoration_color :: proc(m: ^Minimap, d: ec.View_Model_Decoration) -> (color: base.Color, ok: bool) {
	color = ec.model_decoration_minimap_options_get_color(d.options.minimap, m.ctx.theme.value).? or_return
	return color, !base.color_is_transparent(color)
}

@(private = "file")
render_decorations_line_highlights :: proc(h: ^Highlights, decorations: []ec.View_Model_Decoration) {
	line_height := h.m.options.minimap_line_height
	// Loop backwards to hit first decorations with higher z-index
	#reverse for d in decorations {
		if d.options.minimap.position != .Inline do continue
		start, end := minimap_layout_intersect_with_viewport(h.layout, d.range) or_continue
		color := decoration_color(h.m, d) or_continue
		highlight := vp_color(base.color_transparent(color, 0.5))
		for line in start ..= end {
			done := &h.highlighted[line - h.layout.start_line_number]
			if done^ do continue
			done^ = true
			y := minimap_layout_get_y_for_line_number(h.layout, line, line_height)
			canvas_frame_rect(h.frame, GUTTER_WIDTH, f64(y), f64(h.m.options.canvas_inner_width), f64(line_height), highlight)
		}
	}
}

@(private = "file")
render_decorations_highlights :: proc(h: ^Highlights, decorations: []ec.View_Model_Decoration) {
	line_height := h.m.options.minimap_line_height
	// Loop forwards to hit first decorations with lower z-index
	for d in decorations {
		start, end := minimap_layout_intersect_with_viewport(h.layout, d.range) or_continue
		color := decoration_color(h.m, d) or_continue
		for line in start ..= end {
			switch d.options.minimap.position {
			case .Inline: render_decoration_on_line(h, d.range, vp_color(color), line)
			case .Gutter:
				y := minimap_layout_get_y_for_line_number(h.layout, line, line_height)
				canvas_frame_rect(h.frame, 2, f64(y), GUTTER_DECORATION_WIDTH, f64(line_height), vp_color(color))
			}
		}
	}
}

@(private = "file")
render_decoration_on_line :: proc(h: ^Highlights, range: ec.Range, color: dom.Color, line_number: int) {
	height := h.m.options.minimap_line_height
	y := minimap_layout_get_y_for_line_number(h.layout, line_number, height)
	// Skip rendering the line if it's vertically outside our viewport
	if y + height < 0 || y > h.m.options.canvas_inner_height do return
	start_column := range.start_column if range.start_line_number == line_number else 1
	end_column := range.end_column
	if range.end_line_number != line_number do end_column = ec.view_model_get_line_max_column(h.m.ctx.view_model, view_line(h.m, line_number))
	x1 := get_x_offset_for_position(h, line_number, start_column)
	x2 := get_x_offset_for_position(h, line_number, end_column)
	canvas_frame_rect(h.frame, f64(x1), f64(y), f64(x2 - x1), f64(height), color)
}

@(private = "file")
get_x_offset_for_position :: proc(h: ^Highlights, line_number, column: int) -> int {
	if column == 1 do return GUTTER_WIDTH
	canvas_width := h.m.options.canvas_inner_width
	char_width := h.m.options.minimap_char_width
	// there is no need to look at actual characters, as this column is certainly after the minimap width
	if (column - 1) * char_width >= canvas_width do return canvas_width

	offsets := &h.offsets[line_number - h.layout.start_line_number]
	if offsets^ == nil {
		content := base.text_units(ec.view_model_get_line_content(h.m.ctx.view_model, view_line(h.m, line_number)))
		list := make([dynamic]int, 0, min(len(content), canvas_width / char_width) + 2, context.temp_allocator)
		x := GUTTER_WIDTH
		append(&list, x)
		for code in content {
			x += h.tab_size * char_width if code == '\t' else 2 * char_width if base.is_full_width_character(int(code)) else char_width
			append(&list, min(x, canvas_width))
			if x >= canvas_width do break // no need to keep on going, as we've hit the canvas width
		}
		offsets^ = list[:]
	}
	return offsets[column - 1] if column - 1 < len(offsets) else canvas_width // goes over the canvas width
}

@(private = "file")
render_section_headers :: proc(m: ^Minimap, layout: ^Minimap_Layout) {
	o := &m.options
	font_size := o.section_header_font_size
	first := max(1, int(math.floor(f64(layout.start_line_number) - font_size / f64(o.minimap_line_height))))
	decorations := get_minimap_decorations_in_viewport(m, first, layout.end_line_number, true)
	if len(decorations) == 0 do return
	slice.stable_sort_by(decorations, proc(a, b: ec.View_Model_Decoration) -> bool {return a.range.start_line_number < b.range.start_line_number})

	background_fill_height := font_size * 1.5
	scale := horizontal_scale(o)
	width := f64(o.canvas_inner_width)
	background_fill := dom.Color{f32(o.background_color.r) / 255, f32(o.background_color.g) / 255, f32(o.background_color.b) / 255, 0.7}
	c := o.section_header_font_color
	foreground_fill := dom.Color{f32(c.r) / 255, f32(c.g) / 255, f32(c.b) / 255, 1}
	separator := foreground_fill
	separator.a = 0.4 // the width of the line, in pixels

	// Headers on nearby lines (e.g. nested regions) would get labels drawn on top of each other.
	// Stack such labels below one another instead, so that every header stays readable.
	next_label_y := math.inf_f64(-1)
	for d in decorations {
		text := get_section_header_text(m, d.options.minimap.section_header_text)
		y := f64(minimap_layout_get_y_for_line_number(layout, d.range.start_line_number, o.minimap_line_height))
		if len(text) > 0 {
			y = max(y, next_label_y)
			next_label_y = y + background_fill_height
			canvas_frame_rect(&m.decorations_frame, 0, y, width, background_fill_height, background_fill)
			canvas_frame_text(&m.decorations_frame, GUTTER_WIDTH * scale, y + font_size, text, foreground_fill)
		}
		if d.options.minimap.section_header_style == .Underlined do canvas_frame_rect(&m.decorations_frame, 0, y + 2, width, 1, separator)
	}
}

// Borrowed from the cache until it is asked for another text.
@(private = "file")
get_section_header_text :: proc(m: ^Minimap, header_text: string) -> string16 {
	if header_text == "" do return ""
	if cached, ok := base.lru_cache_get(&m.section_header_cache, header_text); ok do return cached
	label_area_width := f64(m.options.canvas_inner_width) / horizontal_scale(&m.options)
	text := make([]u16, len(header_text), context.temp_allocator)
	text = text[:utf16.encode_string(text, header_text)]
	fitted := fit_section_header(m.decorations_canvas, (label_area_width - GUTTER_WIDTH) / m.options.pixel_ratio, text, m.allocator)
	base.lru_cache_set(&m.section_header_cache, strings.clone(header_text, m.allocator), fitted)
	return fitted
}

// `\s`
@(private = "file")
is_js_whitespace :: proc(u: u16) -> bool {
	switch u {
	case 0x09 ..= 0x0D, 0x20, 0xA0, 0x1680, 0x2000 ..= 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: return true
	}
	return false
}

// Shortens the text in the middle if it is wider than `max_width` CSS pixels.
@(private = "file")
fit_section_header :: proc(target: ^dom.Element, max_width: f64, text: []u16, allocator: runtime.Allocator) -> string16 {
	ELLIPSIS :: 0x2026
	ellipsis := [1]u16{ELLIPSIS}
	width := dom.measure_text(target, string16(text))
	ellipsis_width := dom.measure_text(target, string16(ellipsis[:]))
	if width <= max_width || width <= ellipsis_width do return string16(slice.clone(text, allocator))

	average_char_width := width / f64(len(text))
	max_char_count := int(math.floor((max_width - ellipsis_width) / average_char_width)) - 1
	// Find a halfway point that isn't after whitespace
	half_char_count := int(math.ceil(f64(max_char_count) / 2))
	for half_char_count > 0 && is_js_whitespace(text[half_char_count - 1]) do half_char_count -= 1
	// Split with ellipsis
	head := text[:clamp(half_char_count, 0, len(text))]
	tail := text[clamp(len(text) - (max_char_count - half_char_count), 0, len(text)):]
	return string16(slice.concatenate([][]u16{head, ellipsis[:], tail}, allocator))
}

// ---- lines

// The next image, filled with the background colour; false for an empty canvas.
@(private = "file")
get_buffer :: proc(m: ^Minimap) -> (target: Minimap_Image, ok: bool) {
	w, h := m.options.canvas_inner_width, m.options.canvas_inner_height
	if w <= 0 || h <= 0 do return
	if m.buffers[0].data == nil do for &b in m.buffers do b = {make([]u8, w * h * 4, m.allocator), w, h}
	// rotate buffers
	m.last_used_buffer = 1 - m.last_used_buffer
	target = m.buffers[m.last_used_buffer]
	b := m.options.background_color
	slice.fill(slice.reinterpret([][4]u8, target.data), [4]u8{b.r, b.g, b.b, b.a})
	return target, true
}

@(private = "file")
render_lines :: proc(m: ^Minimap, layout: ^Minimap_Layout) {
	o := &m.options
	start_line_number, end_line_number := layout.start_line_number, layout.end_line_number

	// Check if nothing changed w.r.t. lines from last frame
	if m.has_last_render_data && m.rendered_layout.start_line_number == start_line_number && m.rendered_layout.end_line_number == end_line_number {
		all_valid := true
		for line in m.rendered_lines.lines do if line.dy == -1 {
			all_valid = false
			break
		}
		if all_valid {
			m.rendered_layout = layout^
			return
		}
	}

	// Oh well!! We need to repaint some lines...
	last_buffer := m.buffers[m.last_used_buffer]
	target, ok := get_buffer(m)
	if !ok {
		// 0 width or 0 height canvas, nothing to do
		drop_last_render_data(m)
		return
	}

	// Render untouched lines by using last rendered data.
	line_count := max(0, end_line_number - start_line_number + 1)
	needed := make([]bool, line_count, context.temp_allocator)
	dirty_y1, dirty_y2 := 0, target.height
	if m.has_last_render_data do dirty_y1, dirty_y2 = render_untouched_lines(m, target, last_buffer, layout, needed)
	else do slice.fill(needed, true)

	// Fetch rendering info from view model for rest of lines that need rendering.
	line_info := get_minimap_lines_rendering_data(m, start_line_number, end_line_number, needed) if line_count > 0 else nil
	base_char_height := MINIMAP_BASE_CHAR_HEIGHT if o.render_minimap == .Text else MINIMAP_BASE_CHAR_HEIGHT + 1
	render_line_height := base_char_height * o.font_scale
	blend :: proc(over, under, alpha: u8) -> f64 {return vp_round((f64(over) - f64(under)) * f64(alpha) / 255 + f64(under))}
	b, d := o.background_color, o.default_background_color
	p := Line_Painter {
		m                  = m,
		target             = target,
		background         = ec.rgba8_create(blend(b.r, d.r, b.a), blend(b.g, d.g, b.a), blend(b.b, d.b, b.a), 255),
		use_lighter_font   = ec.minimap_tokens_color_tracker_background_is_light(m.tokens_color_tracker),
		renderer           = minimap_char_renderer_factory_create(o.font_scale, m.ctx.configuration.options.font_info.font_family),
		inner_line_padding = max(0, (o.minimap_line_height - render_line_height) / 2),
		tab_size           = ec.text_model_get_options(m.ctx.view_model.model).tab_size,
	}

	// Render the rest of lines
	rendered := make([]Minimap_Line, line_count, context.temp_allocator)
	dy := layout.top_padding_line_count * o.minimap_line_height
	for &line, i in rendered {
		if needed[i] {
			if data, has_data := line_info[i].?; has_data do render_line(&p, dy, data)
		}
		line.dy = dy
		dy += o.minimap_line_height
	}

	// Finally, paint to the canvas
	if dirty_y2 > dirty_y1 {
		stride := target.width * 4
		dom.canvas_put_image(m.canvas, target.data[dirty_y1 * stride:dirty_y2 * stride], target.width, dirty_y2 - dirty_y1, 0, dirty_y1)
	}

	// Save rendered data for reuse on next frame if possible
	m.has_last_render_data = true
	m.rendered_layout = layout^
	rendered_lines_collection_set(&m.rendered_lines, start_line_number, rendered)
}

// Copies the lines that did not change from the last image, tells which other lines are `needed` and returns the rows that differ from
// the last image.
@(private = "file")
render_untouched_lines :: proc(m: ^Minimap, target, last: Minimap_Image, layout: ^Minimap_Layout, needed: []bool) -> (dirty_y1, dirty_y2: int) {
	line_height := m.options.minimap_line_height
	stride := target.width * 4
	last_lines := m.rendered_lines.lines[:]
	Copy :: struct {
		source, dest, height: int,
	}
	copies := make([dynamic]Copy, context.temp_allocator)
	dy := layout.top_padding_line_count * line_height
	for &n, i in needed {
		last_index := layout.start_line_number + i - m.rendered_lines.rend_line_number_start
		source := last_lines[last_index].dy if last_index >= 0 && last_index < len(last_lines) else -1
		n = source == -1
		if !n {
			previous := &copies[len(copies) - 1] if len(copies) > 0 else nil
			// contiguous zone => extend copy request
			if previous != nil && previous.source + previous.height == source && previous.dest + previous.height == dy do previous.height += line_height
			else do append(&copies, Copy{source, dy, line_height})
		}
		dy += line_height
	}

	dirty_y2 = target.height
	for c in copies {
		height := min(c.height, target.height - max(c.source, c.dest)) // the last line may not fit
		if height <= 0 do continue
		copy(target.data[c.dest * stride:(c.dest + height) * stride], last.data[c.source * stride:])
		if c.source != c.dest do continue
		if c.dest == 0 do dirty_y1 = height
		// Below the last line both images are empty, if the last one ended there as well
		last_end := (m.rendered_layout.top_padding_line_count + m.rendered_layout.end_line_number - m.rendered_layout.start_line_number + 1) * line_height
		if c.dest + c.height == dy && last_end <= dy do dirty_y2 = c.dest
	}
	return
}

@(private = "file")
Line_Painter :: struct {
	m:                  ^Minimap,
	target:             Minimap_Image,
	background:         ec.RGBA8,
	use_lighter_font:   bool,
	renderer:           ^Minimap_Char_Renderer,
	inner_line_padding: int,
	tab_size:           int,
}

@(private = "file")
render_line :: proc(p: ^Line_Painter, dy: int, line_data: ec.View_Line_Data) {
	o := &p.m.options
	content := base.text_units(line_data.content)
	char_width := o.minimap_char_width
	max_dx := p.target.width - char_width
	force_1px_height := o.minimap_line_height == 1
	y := dy + p.inner_line_padding
	dx := GUTTER_WIDTH
	char_index, tabs_char_delta := 0, 0

	for token_index in 0 ..< ec.view_line_tokens_get_count(line_data.tokens) {
		token_end_index := min(ec.view_line_tokens_get_end_offset(line_data.tokens, token_index), len(content))
		color := ec.minimap_tokens_color_tracker_get_color(p.m.tokens_color_tracker, ec.view_line_tokens_get_foreground(line_data.tokens, token_index))
		for ; char_index < token_end_index; char_index += 1 {
			if dx > max_dx do return // hit edge of minimap
			code := content[char_index]
			switch code {
			case '\t':
				insert_spaces_count := p.tab_size - (char_index + tabs_char_delta) % p.tab_size
				tabs_char_delta += insert_spaces_count - 1
				// No need to render anything since tab is invisible
				dx += insert_spaces_count * char_width
			case ' ':
				// No need to render anything since space is invisible
				dx += char_width
			case:
				// Render twice for a full width character
				for _ in 0 ..< (2 if base.is_full_width_character(int(code)) else 1) {
					if o.render_minimap == .Blocks {
						minimap_char_renderer_block_render_char(p.renderer, p.target, dx, y, color, o.foreground_alpha, p.background, o.background_color.a, force_1px_height)
					} else {
						minimap_char_renderer_render_char(
							p.renderer,
							p.target,
							dx,
							y,
							int(code),
							color,
							o.foreground_alpha,
							p.background,
							o.background_color.a,
							o.font_scale,
							p.use_lighter_font,
							force_1px_height,
						)
					}
					dx += char_width
					if dx > max_dx do return // hit edge of minimap
				}
			}
		}
	}
}
