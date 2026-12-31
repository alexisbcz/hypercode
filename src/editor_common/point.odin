// Ported from vscode/src/vs/editor/common/core/2d/point.ts (MIT)
package editor_common

Point :: struct {
	x, y: f64,
}

point_add :: proc(a, b: Point) -> Point {return {a.x + b.x, a.y + b.y}}

point_subtract :: proc(a, b: Point) -> Point {return {a.x - b.x, a.y - b.y}}

point_delta_x :: proc(p: Point, delta: f64) -> Point {return {p.x + delta, p.y}}

point_delta_y :: proc(p: Point, delta: f64) -> Point {return {p.x, p.y + delta}}

point_scale :: proc(p: Point, factor: f64) -> Point {return {p.x * factor, p.y * factor}}

point_is_zero :: proc(p: Point) -> bool {return p.x == 0 && p.y == 0}

// Moves both components towards zero by `threshold`.
point_with_threshold :: proc(p: Point, threshold: f64) -> Point {
	component :: proc(v, threshold: f64) -> f64 {
		if v > threshold do return v - threshold
		if v < -threshold do return v + threshold
		return 0
	}
	return {component(p.x, threshold), component(p.y, threshold)}
}
