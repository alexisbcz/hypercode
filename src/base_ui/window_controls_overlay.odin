// Ported from vscode/src/vs/base/browser/ui/contextview/windowControlsOverlay.ts (MIT)
package base_ui

import "core:math"
import "hc:base"
import "hc:dom"

// The part of the title bar that is free of native window controls, in client coordinates.
Window_Controls_Overlay_Titlebar_Rect :: struct {
	x, y, width, height: f64,
}

@(private = "file")
Overlay_Entry :: struct {
	doc:  ^dom.Document,
	rect: Window_Controls_Overlay_Titlebar_Rect,
}

@(private = "file")
overlays: [dynamic]Overlay_Entry

// The host reports the free title bar area here when the content extends below the title bar (nil: normal title bar).
// Replaces navigator.windowControlsOverlay. Call it with nil before the document is destroyed.
set_visible_wco_titlebar_area_rect :: proc(doc: ^dom.Document, rect: Maybe(Window_Controls_Overlay_Titlebar_Rect)) {
	index := -1
	for entry, i in overlays do if entry.doc == doc do index = i
	value, visible := rect.?
	switch {
	case visible && index >= 0:
		overlays[index].rect = value
	case visible:
		if overlays.allocator.procedure == nil do overlays.allocator = ui_heap()
		append(&overlays, Overlay_Entry{doc, value})
	case index >= 0:
		ordered_remove(&overlays, index)
	}
}

get_visible_wco_titlebar_area_rect :: proc(doc: ^dom.Document) -> Maybe(Window_Controls_Overlay_Titlebar_Rect) {
	for entry in overlays do if entry.doc == doc do return entry.rect
	return nil
}

Window_Controls_Overlay_Position :: struct {
	top, left: f64,
}

// Moves a view so that it does not cover the native window controls, which occupy the parts of the title bar band to
// the left and right of `titlebar_area_rect`. `top` and `left` of the viewport are the coordinates of the client origin
// in the coordinate space of `position`. Returns whether the position was changed.
avoid_window_controls_overlay :: proc(
	titlebar_area_rect: Maybe(Window_Controls_Overlay_Titlebar_Rect),
	viewport: base.Layout_Rect,
	view: base.Layout_Size,
	position: Window_Controls_Overlay_Position,
) -> (result: Window_Controls_Overlay_Position, changed: bool) {
	Strip :: struct {
		left_side:  bool,
		start, end: f64,
	}
	overlaps :: proc(start, end, other_start, other_end: f64) -> bool {return start < other_end && other_start < end}

	area, visible := titlebar_area_rect.?
	if !visible do return position, false

	values := [?]f64 {
		area.x, area.y, area.width, area.height,
		viewport.top, viewport.left, viewport.width, viewport.height,
		view.width, view.height,
		position.top, position.left,
	}
	for value in values do if math.is_nan(value) || math.is_inf(value) do return position, false
	if area.height <= 0 do return position, false

	band_height := min(area.height, viewport.height)
	if band_height <= 0 do return position, false

	area_start := min(max(area.x, 0), viewport.width)
	area_end := min(max(area.x + area.width, area_start), viewport.width)
	all_strips := [2]Strip {
		{true, viewport.left, viewport.left + area_start},
		{false, viewport.left + area_end, viewport.left + viewport.width},
	}

	band_top := viewport.top
	band_bottom := viewport.top + band_height

	overlapping_count := 0
	overlapping: Strip
	for strip in all_strips {
		if strip.end - strip.start <= 0 do continue
		if overlaps(position.top, position.top + view.height, band_top, band_bottom) &&
		   overlaps(position.left, position.left + view.width, strip.start, strip.end) {
			if overlapping_count == 0 do overlapping = strip
			overlapping_count += 1
		}
	}
	if overlapping_count == 0 do return position, false

	// 1. Push the view below the title bar band if it fits in the viewport
	if band_bottom + view.height <= viewport.top + viewport.height do return {band_bottom, position.left}, true

	// 2. Shift the view horizontally inwards, clear of the strip it covers
	if overlapping_count == 1 {
		left := overlapping.end if overlapping.left_side else overlapping.start - view.width
		fits := left >= viewport.left && left + view.width <= viewport.left + viewport.width
		for strip in all_strips {
			if strip.end - strip.start <= 0 do continue
			if overlaps(position.top, position.top + view.height, band_top, band_bottom) && overlaps(left, left + view.width, strip.start, strip.end) {
				fits = false
			}
		}
		if fits do return {position.top, left}, true
	}

	// 3. Move the view as far down as the viewport allows. A view too tall to clear the band still covers the controls,
	// but is not clipped.
	return {max(viewport.top, viewport.top + viewport.height - view.height), position.left}, true
}
