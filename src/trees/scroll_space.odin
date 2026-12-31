// Ported from pierrecomputer/pierre/packages/trees/src/render/scrollSpace.ts, scrollTarget.ts and focusHelpers.ts (Apache-2.0)
// Scroll positions. Layout loses precision far from the origin, so the scrolled element stays below a maximum height and its
// pixels are translated to the possibly much taller list of rows.
package trees

import "core:math"
import "hc:dom"

@(private)
MAX_SPACER_HEIGHT :: 8_000_000.0
@(private = "file")
EDGE :: 64_000.0

@(private)
Scroll_Space :: struct {
	element:     ^dom.Element,
	active:      bool, // the rows are taller than MAX_SPACER_HEIGHT
	native_max:  f64,
	logical_max: f64,
	last_top:    f64,
	origin:      f64, // logical minus native position
}

// Both ends are kept pixel for pixel. In between, a jump of the scrollbar covers the same fraction of both ranges.
@(private = "file")
translate :: proc(top, from, to: f64) -> f64 {
	if top <= EDGE do return top
	if top >= from - EDGE do return to - (from - top)
	return EDGE + (top - EDGE) * (to - 2 * EDGE) / (from - 2 * EDGE)
}

@(private)
scroll_space_top :: proc(s: ^Scroll_Space) -> f64 {
	return dom.scroll_top(s.element) + (s.origin if s.active else 0)
}

// The origin takes up what the element's scroll position cannot represent, so a row can be reached exactly.
@(private)
scroll_space_set_top :: proc(s: ^Scroll_Space, position: f64) {
	if !s.active {
		dom.set_scroll_top(s.element, position)
		return
	}
	top := clamp(position, 0, s.logical_max)
	dom.set_scroll_top(s.element, translate(top, s.logical_max, s.native_max))
	s.last_top = dom.scroll_top(s.element)
	s.origin = top - s.last_top
}

// Wheel deltas keep their speed. The position is centered again occasionally: after long scrolling, and when additions change the
// scale of the scrollbar. Call it after the height of the scrolled content has been set.
@(private)
scroll_space_sync :: proc(s: ^Scroll_Space, height, viewport: f64) {
	if height <= MAX_SPACER_HEIGHT {
		if s.active {
			top := scroll_space_top(s)
			s.active = false
			s.origin = 0
			dom.set_scroll_top(s.element, min(top, max(0, height - viewport)))
		}
		return
	}
	native_max := MAX_SPACER_HEIGHT - viewport
	logical_max := height - viewport
	native_top := clamp(dom.scroll_top(s.element), 0, native_max)
	if !s.active {
		s.active = true
		s.last_top = native_top
		s.origin = 0
	}
	delta := native_top - s.last_top
	jump := math.abs(delta) > max(4096, viewport * 4)
	moved_to_edge := native_top != s.last_top && (native_top == 0 || native_top == native_max)
	s.native_max = native_max
	s.logical_max = logical_max
	s.last_top = native_top
	if jump || moved_to_edge {
		mapped := translate(native_top, native_max, logical_max) - native_top
		// Local movement can leave the thumb ahead of or behind the scaled position. Returning to that scale must never
		// reverse the direction of a scroll.
		previous := clamp(s.origin, 0, logical_max - native_max)
		s.origin = max(mapped, previous) if delta > 0 else min(mapped, previous)
		return
	}
	top := native_top + s.origin
	drift := math.abs(translate(top, logical_max, native_max) - native_top)
	near_edge := native_top < EDGE / 2 || native_top > native_max - EDGE / 2
	if top > logical_max || s.origin > logical_max - native_max || drift > EDGE / 2 || near_edge && drift > 1 {
		scroll_space_set_top(s, top)
	}
}

// Scroll targets -------------------------------------------------------------------------------------------------------

@(private)
Scroll_Target :: struct {
	index:           int, // of the row
	item_height:     f64,
	viewport_height: f64,
	total_height:    f64,
	top_inset:       f64, // covered by sticky rows
}

// The smallest movement that shows the whole row. moved = false when it is visible.
@(private)
get_scroll_top_into_view :: proc(t: Scroll_Target, current: f64) -> (top: f64, moved: bool) {
	if t.index < 0 do return current, false
	inset := max(0, t.top_inset)
	item_top := f64(t.index) * t.item_height
	next := current
	if item_top < current + inset do next = max(0, item_top - inset)
	else if item_top + t.item_height > current + t.viewport_height do next = item_top + t.item_height - t.viewport_height
	return next, next != current
}

// Top and Center align the row in the part of the viewport below the sticky rows.
@(private)
get_scroll_top_for_offset :: proc(t: Scroll_Target, current: f64, offset: Scroll_Offset) -> (top: f64, moved: bool) {
	if offset == .Nearest do return get_scroll_top_into_view(t, current)
	if t.index < 0 do return current, false
	inset := max(0, t.top_inset)
	target := inset
	if offset == .Center do target += max(0, (max(0, t.viewport_height - inset) - t.item_height) / 2)
	next := clamp(f64(t.index) * t.item_height - target, 0, max(0, t.total_height - t.viewport_height))
	return next, next != current
}

// Puts the row at a distance from the top of the viewport, unless it is visible below that already.
@(private)
get_scroll_top_for_viewport_offset :: proc(t: Scroll_Target, current, viewport_offset: f64) -> (top: f64, moved: bool) {
	if t.index < 0 do return current, false
	offset := max(0, viewport_offset)
	item_top := f64(t.index) * t.item_height
	if item_top >= current + offset && item_top + t.item_height <= current + t.viewport_height do return current, false
	next := clamp(item_top - offset, 0, max(0, t.total_height - t.viewport_height))
	return next, next != current
}
