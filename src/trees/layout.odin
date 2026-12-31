// Ported from pierrecomputer/pierre/packages/trees/src/model/layout.ts (Apache-2.0)
// Which rows are visible, hidden below the sticky folders, and rendered. Pure arithmetic on row counts.
package trees

import "core:math"

Layout_Metrics :: struct {
	item_height:     f64,
	overscan:        int,
	scroll_top:      f64,
	viewport_height: f64,
	sticky_height:   f64, // of the sticky rows at this scroll position, see get_sticky_height
	total_row_count: int,
}

// Empty when end < start.
Layout_Range :: struct {
	start_index, end_index: int,
}

EMPTY_LAYOUT_RANGE :: Layout_Range{-1, -1}

Sticky_Row :: struct {
	row: Visible_Row,
	top: f64, // from the top of the viewport; less than its slot while the next folder pushes it out
}

Layout_Snapshot :: struct {
	occlusion: struct {
		first_occluded_index, last_occluded_index, occluded_count: int, // rows behind the sticky rows; -1 = none
	},
	physical:  struct {
		item_height, max_scroll_top: f64,
		overscan:                    int,
		scroll_top, total_height:    f64,
		total_row_count:             int,
		viewport_height:             f64,
	},
	projected: struct {
		content_height, pane_height, pane_top: f64,
	},
	sticky_height: f64,
	visible:       Layout_Range,
	window:        struct {
		using range:        Layout_Range,
		height, offset_top: f64,
	},
}

@(private = "file")
is_empty_range :: proc(range: Layout_Range) -> bool {return range.start_index < 0 || range.end_index < range.start_index}

@(private = "file")
create_range :: proc(start, end: int) -> Layout_Range {
	return EMPTY_LAYOUT_RANGE if start < 0 || end < start else {start, end}
}

// The first row whose box intersects the offset; `count` when it lies below all rows.
@(private = "file")
first_intersecting_index :: proc(offset: f64, count: int, item_height: f64) -> int {
	if count <= 0 do return -1
	if offset <= 0 do return 0
	if offset >= f64(count) * item_height do return count
	return int(math.floor(offset / item_height))
}

// The last row whose box intersects the half-open interval that ends at `bottom`.
@(private = "file")
last_intersecting_index :: proc(bottom: f64, count: int, item_height: f64) -> int {
	if count <= 0 || bottom <= 0 do return -1
	if bottom >= f64(count) * item_height do return count - 1
	return int(math.ceil(bottom / item_height)) - 1
}

// Position of a sticky row. The first row outside of the folder's subtree pushes it up until it has left the overlay.
get_sticky_row_top :: proc(slot_depth, subtree_end_index, total_row_count: int, scroll_top, item_height: f64) -> f64 {
	top := f64(slot_depth) * item_height
	boundary := subtree_end_index + 1
	if boundary >= total_row_count do return top
	return min(top, f64(boundary) * item_height - scroll_top - item_height)
}

get_sticky_height :: proc(rows: []Sticky_Row, item_height: f64) -> (height: f64) {
	for entry in rows do height = max(height, entry.top + item_height)
	return
}

compute_layout :: proc(m: Layout_Metrics) -> (s: Layout_Snapshot) {
	count := m.total_row_count
	total_height := f64(count) * m.item_height
	viewport_height := max(0, m.viewport_height)
	overscan := max(0, m.overscan)
	max_scroll_top := max(0, total_height - viewport_height)
	scroll_top := clamp(m.scroll_top, 0, max_scroll_top)
	pane_top := min(total_height, scroll_top + m.sticky_height)
	pane_height := max(0, viewport_height - m.sticky_height)

	first_physical := first_intersecting_index(scroll_top, count, m.item_height)
	first_projected := first_intersecting_index(pane_top, count, m.item_height)

	s.occlusion = {-1, -1, 0}
	if m.sticky_height > 0 && first_physical >= 0 && first_physical < count {
		last := min(count - 1, first_projected - 1)
		s.occlusion = {first_physical, last, max(0, last - first_physical + 1)}
	}

	s.visible = EMPTY_LAYOUT_RANGE
	if pane_height > 0 && first_projected < count {
		s.visible = create_range(first_projected, last_intersecting_index(pane_top + pane_height, count, m.item_height))
	}

	// Overscan above the viewport must not bring back rows that are fully hidden behind the sticky overlay.
	s.window.range = EMPTY_LAYOUT_RANGE
	if !is_empty_range(s.visible) {
		s.window.range = create_range(
			max(s.occlusion.last_occluded_index + 1, s.visible.start_index - overscan),
			min(count - 1, s.visible.end_index + overscan),
		)
	}
	if !is_empty_range(s.window.range) {
		s.window.height = f64(s.window.end_index - s.window.start_index + 1) * m.item_height
		s.window.offset_top = f64(s.window.start_index) * m.item_height
	}

	s.physical = {m.item_height, max_scroll_top, overscan, scroll_top, total_height, count, viewport_height}
	s.projected = {max(0, total_height - pane_top), pane_height, pane_top}
	s.sticky_height = m.sticky_height
	return
}
