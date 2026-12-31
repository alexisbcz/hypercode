// Ported from vscode/src/vs/base/common/numbers.ts (MIT)
// Upstream's `clamp` is Odin's builtin `clamp`.
package base

// The zero value is ready to use.
Moving_Average :: struct {
	n:     int, // number of updates
	value: f64,
}

moving_average_update :: proc(a: ^Moving_Average, value: f64) -> f64 {
	a.n += 1
	a.value += (value - a.value) / f64(a.n)
	return a.value
}

Sliding_Window_Average :: struct {
	n:      int,
	value:  f64,
	values: []f64, // owned
	index:  int,
	sum:    f64,
}

// Free with sliding_window_average_destroy.
sliding_window_average_init :: proc(a: ^Sliding_Window_Average, size: int, allocator := context.allocator) {
	a^ = {values = make([]f64, size, allocator)}
}

sliding_window_average_destroy :: proc(a: ^Sliding_Window_Average, allocator := context.allocator) {
	delete(a.values, allocator)
	a^ = {}
}

sliding_window_average_update :: proc(a: ^Sliding_Window_Average, value: f64) -> f64 {
	old_value := a.values[a.index]
	a.values[a.index] = value
	a.index = (a.index + 1) % len(a.values)
	a.sum -= old_value
	a.sum += value
	if a.n < len(a.values) do a.n += 1
	a.value = a.sum / f64(a.n)
	return a.value
}

// Returns whether the point is within the triangle formed by the points a, b and c.
is_point_within_triangle :: proc(x, y, ax, ay, bx, by, cx, cy: f64) -> bool {
	v0x, v0y := cx - ax, cy - ay
	v1x, v1y := bx - ax, by - ay
	v2x, v2y := x - ax, y - ay

	dot00 := v0x * v0x + v0y * v0y
	dot01 := v0x * v1x + v0y * v1y
	dot02 := v0x * v2x + v0y * v2y
	dot11 := v1x * v1x + v1y * v1y
	dot12 := v1x * v2x + v1y * v2y

	inv_denom := 1 / (dot00 * dot11 - dot01 * dot01)
	u := (dot11 * dot02 - dot01 * dot12) * inv_denom
	v := (dot00 * dot12 - dot01 * dot02) * inv_denom
	return u >= 0 && v >= 0 && u + v < 1
}
