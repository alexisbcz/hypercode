// Ported from vscode/src/vs/base/common/scrollable.ts (MIT)
package base

import "core:math"
import "core:time"

Scrollbar_Visibility :: enum u8 {
	Auto    = 1,
	Hidden  = 2,
	Visible = 3,
}

Scroll_Event :: struct {
	in_smooth_scrolling:   bool,
	old_width:             f64,
	old_scroll_width:      f64,
	old_scroll_left:       f64,
	width:                 f64,
	scroll_width:          f64,
	scroll_left:           f64,
	old_height:            f64,
	old_scroll_height:     f64,
	old_scroll_top:        f64,
	height:                f64,
	scroll_height:         f64,
	scroll_top:            f64,
	width_changed:         bool,
	scroll_width_changed:  bool,
	scroll_left_changed:   bool,
	height_changed:        bool,
	scroll_height_changed: bool,
	scroll_top_changed:    bool,
}

Scroll_Dimensions :: struct {
	width, scroll_width, height, scroll_height: f64,
}

New_Scroll_Dimensions :: struct {
	width, scroll_width, height, scroll_height: Maybe(f64),
}

Scroll_Position :: struct {
	scroll_left, scroll_top: f64,
}

New_Scroll_Position :: struct {
	scroll_left, scroll_top: Maybe(f64),
}

Smooth_Scroll_Position :: struct {
	scroll_left, scroll_top, width, height: f64,
}

Scroll_State :: struct {
	force_integer_values:       bool,
	raw_scroll_left:            f64, // before validation
	raw_scroll_top:             f64, // before validation
	using dimensions:           Scroll_Dimensions,
	using position:             Scroll_Position,
}

scroll_state_create :: proc(force_integer_values: bool, width, scroll_width, scroll_left, height, scroll_height, scroll_top: f64) -> Scroll_State {
	v := [6]f64{width, scroll_width, scroll_left, height, scroll_height, scroll_top}
	if force_integer_values do for &x in v do x = math.trunc(x)
	s := Scroll_State {
		force_integer_values = force_integer_values,
		raw_scroll_left      = v[2],
		raw_scroll_top       = v[5],
	}
	s.width, s.scroll_width, s.scroll_left = validate_axis(v[0], v[1], v[2])
	s.height, s.scroll_height, s.scroll_top = validate_axis(v[3], v[4], v[5])
	return s
}

@(private = "file")
validate_axis :: proc(size, scroll_size, offset: f64) -> (f64, f64, f64) {
	view := max(size, 0)
	return view, scroll_size, max(min(offset, scroll_size - view), 0)
}

scroll_state_equals :: proc(a, b: Scroll_State) -> bool {
	return a.raw_scroll_left == b.raw_scroll_left && a.raw_scroll_top == b.raw_scroll_top && a.dimensions == b.dimensions && a.position == b.position
}

scroll_state_with_scroll_dimensions :: proc(s: Scroll_State, update: New_Scroll_Dimensions, use_raw_scroll_positions: bool) -> Scroll_State {
	return scroll_state_create(
		s.force_integer_values,
		update.width.? or_else s.width,
		update.scroll_width.? or_else s.scroll_width,
		s.raw_scroll_left if use_raw_scroll_positions else s.scroll_left,
		update.height.? or_else s.height,
		update.scroll_height.? or_else s.scroll_height,
		s.raw_scroll_top if use_raw_scroll_positions else s.scroll_top,
	)
}

scroll_state_with_scroll_position :: proc(s: Scroll_State, update: New_Scroll_Position) -> Scroll_State {
	return scroll_state_create(
		s.force_integer_values,
		s.width,
		s.scroll_width,
		update.scroll_left.? or_else s.raw_scroll_left,
		s.height,
		s.scroll_height,
		update.scroll_top.? or_else s.raw_scroll_top,
	)
}

scroll_state_create_scroll_event :: proc(s, previous: Scroll_State, in_smooth_scrolling: bool) -> Scroll_Event {
	return {
		in_smooth_scrolling = in_smooth_scrolling,
		old_width = previous.width,
		old_scroll_width = previous.scroll_width,
		old_scroll_left = previous.scroll_left,
		width = s.width,
		scroll_width = s.scroll_width,
		scroll_left = s.scroll_left,
		old_height = previous.height,
		old_scroll_height = previous.scroll_height,
		old_scroll_top = previous.scroll_top,
		height = s.height,
		scroll_height = s.scroll_height,
		scroll_top = s.scroll_top,
		width_changed = s.width != previous.width,
		scroll_width_changed = s.scroll_width != previous.scroll_width,
		scroll_left_changed = s.scroll_left != previous.scroll_left,
		height_changed = s.height != previous.height,
		scroll_height_changed = s.scroll_height != previous.scroll_height,
		scroll_top_changed = s.scroll_top != previous.scroll_top,
	}
}

@(private = "file")
smooth_position :: proc(s: Scroll_State) -> Smooth_Scroll_Position {
	return {s.scroll_left, s.scroll_top, s.width, s.height}
}

// ---------------------------------------------------------------------------------------------------------------------

Scrollable_Options :: struct {
	force_integer_values:             bool,
	smooth_scroll_duration:           f64, // milliseconds; 0 = no smooth scrolling
	data:                             rawptr,
	// Runs `callback` at the next frame, unless the result is disposed first.
	schedule_at_next_animation_frame: proc(data: rawptr, callback_data: rawptr, callback: proc(data: rawptr)) -> Disposable,
}

// Must not move after scrollable_init. Listeners must not destroy it.
Scrollable :: struct {
	options:          Scrollable_Options,
	state:            Scroll_State,
	smooth_scrolling: Maybe(Smooth_Scrolling_Operation),
	on_scroll:        Emitter(Scroll_Event),
}

scrollable_init :: proc(s: ^Scrollable, options: Scrollable_Options) {
	s^ = {options = options, state = {force_integer_values = options.force_integer_values}}
}

scrollable_destroy :: proc(s: ^Scrollable) {
	stop_smooth_scrolling(s)
	emitter_destroy(&s.on_scroll)
}

@(private = "file")
stop_smooth_scrolling :: proc(s: ^Scrollable) {
	if operation, ok := &s.smooth_scrolling.?; ok do dispose(&operation.animation_frame_disposable)
	s.smooth_scrolling = nil
}

scrollable_set_smooth_scroll_duration :: proc(s: ^Scrollable, duration: f64) {
	s.options.smooth_scroll_duration = duration
}

scrollable_validate_scroll_position :: proc(s: ^Scrollable, position: New_Scroll_Position) -> Scroll_Position {
	return scroll_state_with_scroll_position(s.state, position).position
}

scrollable_get_scroll_dimensions :: proc(s: ^Scrollable) -> Scroll_Dimensions {
	return s.state.dimensions
}

scrollable_set_scroll_dimensions :: proc(s: ^Scrollable, dimensions: New_Scroll_Dimensions, use_raw_scroll_positions: bool) {
	set_state(s, scroll_state_with_scroll_dimensions(s.state, dimensions, use_raw_scroll_positions), s.smooth_scrolling != nil)
	// Validate the target of a running animation.
	if operation, ok := &s.smooth_scrolling.?; ok do smooth_scrolling_operation_accept_scroll_dimensions(operation, s.state)
}

// Where the running animation ends, or the current position.
scrollable_get_future_scroll_position :: proc(s: ^Scrollable) -> Scroll_Position {
	if operation, ok := s.smooth_scrolling.?; ok do return {operation.to.scroll_left, operation.to.scroll_top}
	return s.state.position
}

// Might be an intermediate position of a running animation.
scrollable_get_current_scroll_position :: proc(s: ^Scrollable) -> Scroll_Position {
	return s.state.position
}

scrollable_set_scroll_position_now :: proc(s: ^Scrollable, update: New_Scroll_Position) {
	new_state := scroll_state_with_scroll_position(s.state, update)
	stop_smooth_scrolling(s)
	set_state(s, new_state, false)
}

scrollable_set_scroll_position_smooth :: proc(s: ^Scrollable, update: New_Scroll_Position, reuse_animation := false) {
	if s.options.smooth_scroll_duration == 0 {
		scrollable_set_scroll_position_now(s, update)
		return
	}
	if operation, ok := s.smooth_scrolling.?; ok {
		// Combine the pending target with the incoming one.
		combined := New_Scroll_Position {
			scroll_left = update.scroll_left.? or_else operation.to.scroll_left,
			scroll_top  = update.scroll_top.? or_else operation.to.scroll_top,
		}
		target := scroll_state_with_scroll_position(s.state, combined)
		if operation.to.scroll_left == target.scroll_left && operation.to.scroll_top == target.scroll_top do return // same place
		stop_smooth_scrolling(s)
		if reuse_animation {
			s.smooth_scrolling = smooth_scrolling_operation_create(operation.from, smooth_position(target), operation.start_time, operation.duration)
		} else {
			s.smooth_scrolling = smooth_scrolling_operation_start(smooth_position(s.state), smooth_position(target), s.options.smooth_scroll_duration)
		}
	} else {
		target := scroll_state_with_scroll_position(s.state, update)
		s.smooth_scrolling = smooth_scrolling_operation_start(smooth_position(s.state), smooth_position(target), s.options.smooth_scroll_duration)
	}
	schedule_frame(s)
}

scrollable_has_pending_scroll_animation :: proc(s: ^Scrollable) -> bool {
	return s.smooth_scrolling != nil
}

@(private = "file")
schedule_frame :: proc(s: ^Scrollable) {
	frame := s.options.schedule_at_next_animation_frame(s.options.data, s, proc(data: rawptr) {
		self := cast(^Scrollable)data
		operation, ok := &self.smooth_scrolling.?
		if !ok do return
		operation.animation_frame_disposable = {}
		perform_smooth_scrolling(self)
	})
	(&s.smooth_scrolling.?).animation_frame_disposable = frame
}

@(private = "file")
perform_smooth_scrolling :: proc(s: ^Scrollable) {
	operation, ok := &s.smooth_scrolling.?
	if !ok do return
	update := smooth_scrolling_operation_tick(operation)
	set_state(s, scroll_state_with_scroll_position(s.state, {update.scroll_left, update.scroll_top}), true)
	if s.smooth_scrolling == nil do return // a scroll listener stopped it
	if update.is_done {
		stop_smooth_scrolling(s)
		return
	}
	schedule_frame(s)
}

@(private = "file")
set_state :: proc(s: ^Scrollable, new_state: Scroll_State, in_smooth_scrolling: bool) {
	old_state := s.state
	if scroll_state_equals(old_state, new_state) do return
	s.state = new_state
	fire(&s.on_scroll, scroll_state_create_scroll_event(new_state, old_state, in_smooth_scrolling))
}

// ---------------------------------------------------------------------------------------------------------------------

Smooth_Scrolling_Update :: struct {
	scroll_left, scroll_top: f64,
	is_done:                 bool,
}

// Eases from `from` to `to`; a long way jumps from stop1 to stop2 in between.
@(private = "file")
Animation :: struct {
	from, stop1, stop2, to: f64,
	is_composed:            bool,
}

Smooth_Scrolling_Operation :: struct {
	from, to:                   Smooth_Scroll_Position,
	duration:                   f64, // milliseconds
	start_time:                 time.Tick,
	animation_frame_disposable: Disposable,
	left, top:                  Animation,
}

smooth_scrolling_operation_create :: proc(from, to: Smooth_Scroll_Position, start_time: time.Tick, duration: f64) -> Smooth_Scrolling_Operation {
	o := Smooth_Scrolling_Operation{from = from, to = to, start_time = start_time, duration = duration}
	init_animations(&o)
	return o
}

// Pretends that the animation already runs for 10ms, to respond faster.
smooth_scrolling_operation_start :: proc(from, to: Smooth_Scroll_Position, duration: f64) -> Smooth_Scrolling_Operation {
	return smooth_scrolling_operation_create(from, to, time.tick_add(time.tick_now(), -10 * time.Millisecond), duration + 10)
}

smooth_scrolling_operation_accept_scroll_dimensions :: proc(o: ^Smooth_Scrolling_Operation, state: Scroll_State) {
	o.to = smooth_position(scroll_state_with_scroll_position(state, {o.to.scroll_left, o.to.scroll_top}))
	init_animations(o)
}

smooth_scrolling_operation_tick :: proc(o: ^Smooth_Scrolling_Operation) -> Smooth_Scrolling_Update {
	completion := time.duration_milliseconds(time.tick_since(o.start_time)) / o.duration
	if completion < 1 do return {animate(o.left, completion), animate(o.top, completion), false}
	return {o.to.scroll_left, o.to.scroll_top, true}
}

@(private = "file")
init_animations :: proc(o: ^Smooth_Scrolling_Operation) {
	o.left = init_animation(o.from.scroll_left, o.to.scroll_left, o.to.width)
	o.top = init_animation(o.from.scroll_top, o.to.scroll_top, o.to.height)
}

@(private = "file")
init_animation :: proc(from, to, viewport_size: f64) -> Animation {
	if abs(from - to) <= 2.5 * viewport_size do return {from = from, to = to}
	step := 0.75 * viewport_size if from < to else -0.75 * viewport_size
	return {from = from, stop1 = from + step, stop2 = to - step, to = to, is_composed = true}
}

@(private = "file")
animate :: proc(a: Animation, completion: f64) -> f64 {
	CUT :: 0.33
	if !a.is_composed do return ease_out_cubic(a.from, a.to, completion)
	if completion < CUT do return ease_out_cubic(a.from, a.stop1, completion / CUT)
	return ease_out_cubic(a.stop2, a.to, (completion - CUT) / (1 - CUT))
}

@(private = "file")
ease_out_cubic :: proc(from, to, completion: f64) -> f64 {
	rest := 1 - completion
	return from + (to - from) * (1 - rest * rest * rest)
}
