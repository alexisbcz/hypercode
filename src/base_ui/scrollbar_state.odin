// Ported from vscode/src/vs/base/browser/ui/scrollbar/scrollbarState.ts (MIT)
package base_ui

import "core:math"

// The minimal size of the slider, such that it can still be clicked: it is artificially enlarged.
@(private = "file")
MINIMUM_SLIDER_SIZE :: 20

// For the vertical scrollbar "size" is the height along the content, for the horizontal one the width. A plain value.
Scrollbar_State :: struct {
	scrollbar_size:           f64, // across
	opposite_scrollbar_size:  f64, // of the other scrollbar
	arrow_size:               f64,
	visible_size:             f64, // of the viewport
	scroll_size:              f64,
	scroll_position:          f64,
	computed_available_size:  f64, // visible_size - opposite_scrollbar_size
	computed_is_needed:       bool,
	computed_slider_size:     f64,
	computed_slider_ratio:    f64,
	computed_slider_position: f64,
}

@(private = "file")
round :: proc(x: f64) -> f64 {return math.floor(x + 0.5)}

scrollbar_state_create :: proc(arrow_size, scrollbar_size, opposite_scrollbar_size, visible_size, scroll_size, scroll_position: f64) -> Scrollbar_State {
	s := Scrollbar_State {
		scrollbar_size          = round(scrollbar_size),
		opposite_scrollbar_size = round(opposite_scrollbar_size),
		arrow_size              = round(arrow_size),
		visible_size            = visible_size,
		scroll_size             = scroll_size,
		scroll_position         = scroll_position,
	}
	refresh_computed_values(&s)
	return s
}

@(private = "file")
update :: proc(s: ^Scrollbar_State, field: ^f64, value: f64) -> bool {
	v := round(value)
	if field^ == v do return false
	field^ = v
	refresh_computed_values(s)
	return true
}

// These return whether something changed.
scrollbar_state_set_visible_size :: proc(s: ^Scrollbar_State, visible_size: f64) -> bool {return update(s, &s.visible_size, visible_size)}
scrollbar_state_set_scroll_size :: proc(s: ^Scrollbar_State, scroll_size: f64) -> bool {return update(s, &s.scroll_size, scroll_size)}
scrollbar_state_set_scroll_position :: proc(s: ^Scrollbar_State, scroll_position: f64) -> bool {
	return update(s, &s.scroll_position, scroll_position)
}

scrollbar_state_set_scrollbar_size :: proc(s: ^Scrollbar_State, scrollbar_size: f64) {s.scrollbar_size = round(scrollbar_size)}
scrollbar_state_set_opposite_scrollbar_size :: proc(s: ^Scrollbar_State, size: f64) {s.opposite_scrollbar_size = round(size)}

@(private = "file")
refresh_computed_values :: proc(s: ^Scrollbar_State) {
	available := max(0, s.visible_size - s.opposite_scrollbar_size)
	representable := max(0, available - 2 * s.arrow_size)
	s.computed_available_size = round(available)
	s.computed_is_needed = s.scroll_size > 0 && s.scroll_size > s.visible_size
	if !s.computed_is_needed {
		s.computed_slider_size, s.computed_slider_ratio, s.computed_slider_position = round(representable), 0, 0
		return
	}
	s.computed_slider_size = round(max(MINIMUM_SLIDER_SIZE, math.floor(s.visible_size * representable / s.scroll_size)))
	// The slider can move from 0 to representable - slider_size like the scroll position from 0 to scroll_size - visible_size.
	s.computed_slider_ratio = (representable - s.computed_slider_size) / (s.scroll_size - s.visible_size)
	s.computed_slider_position = round(s.scroll_position * s.computed_slider_ratio)
}

@(private = "file")
position_of_slider :: proc(s: ^Scrollbar_State, slider_position: f64) -> f64 {
	position := round(slider_position / s.computed_slider_ratio)
	// No room for the slider to move: upstream gets NaN or infinity here, which the Scrollable turns into 0 or the end.
	return 0 if math.is_nan(position) else position
}

// The scroll position that centers the slider at `offset`, in the coordinates of the slider position.
scrollbar_state_get_desired_scroll_position_from_offset :: proc(s: ^Scrollbar_State, offset: f64) -> f64 {
	if !s.computed_is_needed do return 0
	return position_of_slider(s, offset - s.arrow_size - s.computed_slider_size / 2)
}

// One page before or after the current position, depending on the side of the slider where `offset` is.
scrollbar_state_get_desired_scroll_position_from_offset_paged :: proc(s: ^Scrollbar_State, offset: f64) -> f64 {
	if !s.computed_is_needed do return 0
	before := offset - s.arrow_size < s.computed_slider_position
	return s.scroll_position - s.visible_size if before else s.scroll_position + s.visible_size
}

// The scroll position that moves the slider by `delta`.
scrollbar_state_get_desired_scroll_position_from_delta :: proc(s: ^Scrollbar_State, delta: f64) -> f64 {
	if !s.computed_is_needed do return 0
	return position_of_slider(s, s.computed_slider_position + delta)
}
