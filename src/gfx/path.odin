// Filled paths: scanline coverage masks with nonzero and even-odd rules. Self-intersections are handled exactly by the rule.
#+private
package gfx

import "core:math"
import "core:slice"

@(private = "file")
SUBLINES :: 16

@(private = "file")
Edge :: struct { x, y0, y1, slope: f32, winding: i32 } // x at y0, y0 < y1

@(private = "file")
Crossing :: struct { x: f32, winding: i32 }

// api.odin leaves the meaning of Cmd_Path.contours open, so all three usual encodings are accepted. They cannot be confused:
// start offsets begin with 0, point counts add up to the number of points, end offsets finish with it.
// Returns the start offset of every contour.
path_contour_starts :: proc(contours: []int, count: int, allocator := context.temp_allocator) -> []int {
	if len(contours) == 0 {
		one := make([]int, 1, allocator)
		return one
	}
	starts := make([]int, len(contours), allocator)
	if contours[0] == 0 {
		copy(starts, contours)
	} else if math.sum(contours) == count {
		at := 0
		for n, i in contours {
			starts[i] = at
			at += n
		}
	} else {
		for end, i in contours[:len(contours) - 1] do starts[i + 1] = end
	}
	for &s in starts do s = clamp(s, 0, count)
	return starts
}

// Writes 8-bit coverage of the w * h pixels whose top-left corner is `origin`.
path_mask :: proc(points: []Vec2, starts: []int, even_odd: bool, origin: Vec2, w, h: int, out: []u8) {
	edges := make([dynamic]Edge, 0, len(points), context.temp_allocator)
	for start, c in starts {
		end := starts[c + 1] if c + 1 < len(starts) else len(points)
		if end - start < 2 do continue
		for i in start ..< end {
			a := points[i] - origin
			b := points[i + 1 if i + 1 < end else start] - origin
			if a.y == b.y do continue
			winding: i32 = 1
			if a.y > b.y {
				a, b = b, a
				winding = -1
			}
			if b.y <= 0 || a.y >= f32(h) do continue
			append(&edges, Edge{a.x, a.y, b.y, (b.x - a.x) / (b.y - a.y), winding})
		}
	}
	slice.sort_by(edges[:], proc(a, b: Edge) -> bool {return a.y0 < b.y0})

	partial := make([]f32, w + 1, context.temp_allocator)
	delta := make([]f32, w + 2, context.temp_allocator)
	active := make([dynamic]Edge, context.temp_allocator)
	crossings := make([dynamic]Crossing, context.temp_allocator)
	next := 0
	width := f32(w)
	for row in 0 ..< h {
		slice.zero(partial)
		slice.zero(delta)
		any_span := false
		for sub in 0 ..< SUBLINES {
			y := f32(row) + (f32(sub) + 0.5) / SUBLINES
			for next < len(edges) && edges[next].y0 <= y {
				append(&active, edges[next])
				next += 1
			}
			clear(&crossings)
			for i := 0; i < len(active); {
				e := active[i]
				if e.y1 <= y {
					unordered_remove(&active, i)
					continue
				}
				append(&crossings, Crossing{e.x + (y - e.y0) * e.slope, e.winding})
				i += 1
			}
			// Nearly sorted and short: insertion sort.
			for i in 1 ..< len(crossings) {
				for j := i; j > 0 && crossings[j].x < crossings[j - 1].x; j -= 1 {
					crossings[j], crossings[j - 1] = crossings[j - 1], crossings[j]
				}
			}
			winding: i32
			for i in 0 ..< len(crossings) - 1 {
				winding += crossings[i].winding
				inside := winding & 1 != 0 if even_odd else winding != 0
				if !inside do continue
				x0 := clamp(crossings[i].x, 0, width)
				x1 := clamp(crossings[i + 1].x, 0, width)
				if x1 <= x0 do continue
				any_span = true
				i0, i1 := int(x0), int(x1)
				if i0 == i1 {
					partial[i0] += x1 - x0
				} else {
					partial[i0] += f32(i0 + 1) - x0
					partial[i1] += x1 - f32(i1)
					delta[i0 + 1] += 1
					delta[i1] -= 1
				}
			}
		}
		line := out[row * w:][:w]
		if !any_span {
			slice.zero(line)
			continue
		}
		run: f32
		for &pixel, x in line {
			run += delta[x]
			pixel = u8(clamp((run + partial[x]) * (255.0 / SUBLINES) + 0.5, 0, 255))
		}
	}
}
