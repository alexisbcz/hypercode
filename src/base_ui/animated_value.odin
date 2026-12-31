// Ported from vscode/src/vs/base/browser/animatedValue.ts (MIT)
// Without the observable wrappers: read the value in a frame callback until animated_value_is_finished.
package base_ui

import "core:math"

Interpolation_Function :: proc(passed_time, start, length, total_duration: f64) -> f64

// A plain value. Times are milliseconds of date_now().
Animated_Value :: struct {
	start_value, end_value: f64,
	duration_ms:            f64,
	start_time_ms:          f64,
	interpolation:          Interpolation_Function,
	looping:                bool, // LoopingAnimatedValue
}

animated_value_const :: proc(value: f64) -> Animated_Value {
	return {value, value, 0, date_now(), ease_out_expo, false}
}
animated_value_start_now :: proc(start_value, end_value, duration_ms: f64, interpolation: Interpolation_Function = ease_out_expo) -> Animated_Value {
	return {start_value, end_value, 0 if start_value == end_value else duration_ms, date_now(), interpolation, false}
}
looping_animated_value_start_now :: proc(start_value, end_value, duration_ms: f64, interpolation: Interpolation_Function) -> Animated_Value {
	return {start_value, end_value, duration_ms, date_now(), interpolation, true}
}

// `now_ms` nil: now.
animated_value_is_finished :: proc(v: Animated_Value, now_ms: Maybe(f64) = nil) -> bool {
	return !v.looping && (now_ms.? or_else date_now()) >= v.start_time_ms + v.duration_ms
}
animated_value_get_value :: proc(v: Animated_Value, now_ms: Maybe(f64) = nil) -> f64 {
	passed := (now_ms.? or_else date_now()) - v.start_time_ms
	if v.looping do passed = math.mod(passed, v.duration_ms)
	else if passed >= v.duration_ms do return v.end_value
	return v.interpolation(passed, v.start_value, v.end_value - v.start_value, v.duration_ms)
}

ease_out_expo :: proc(passed_time, start, length, total_duration: f64) -> f64 {
	if passed_time == total_duration do return start + length
	return length * (-math.pow(2, -10 * passed_time / total_duration) + 1) + start
}
ease_out_cubic :: proc(passed_time, start, length, total_duration: f64) -> f64 {
	t := passed_time / total_duration - 1
	return length * (t * t * t + 1) + start
}
ease_linear :: proc(passed_time, start, length, total_duration: f64) -> f64 {
	return length * passed_time / total_duration + start
}
