// Colour glyphs made of layers and gradients (COLR version 0 and 1). HarfBuzz walks the paint graph; this file is the canvas.
#+private
package gfx

import "base:runtime"
import "core:math"
import "core:slice"

@(private = "file")
Canvas :: struct {
	r:          ^Font_Rec,
	w, h:       int,
	m:          Affine, // font units, y up -> pixels
	transforms: [dynamic]Affine,
	clips:      [dynamic][]u8, // coverage; the last one includes those before it
	layers:     [dynamic][][4]f32, // premultiplied
}

@(private = "file") EXTEND_REPEAT :: 1
@(private = "file") EXTEND_REFLECT :: 2
@(private = "file") LAYER_LIMIT :: 32 // a broken font must not take all memory

@(private = "file")
funcs: ^hb_paint_funcs_t

@(private = "file")
Color_Line :: struct { offsets: []f32, colors: [][4]f32, extend: i32 }

@(private = "file")
color_of :: proc(color: u32, foreground: b32) -> [4]f32 { // premultiplied RGBA
	if foreground do return {0, 0, 0, f32(color & 0xFF) / 255} // the text colour is not known here
	a := f32(color & 0xFF) / 255
	return {f32(color >> 8 & 0xFF) / 255 * a, f32(color >> 16 & 0xFF) / 255 * a, f32(color >> 24) / 255 * a, a}
}

@(private = "file")
read_line :: proc(line: ^hb_color_line_t) -> (out: Color_Line) {
	total := line->get_stops(line.data, 0, nil, nil, line.get_stops_user)
	if total == 0 || total > 4096 do return
	stops := make([]hb_color_stop_t, total, context.temp_allocator)
	count := total
	line->get_stops(line.data, 0, &count, raw_data(stops), line.get_stops_user)
	stops = stops[:count]
	slice.stable_sort_by(stops, proc(a, b: hb_color_stop_t) -> bool {return a.offset < b.offset})
	out.offsets = make([]f32, len(stops), context.temp_allocator)
	out.colors = make([][4]f32, len(stops), context.temp_allocator)
	for s, i in stops do out.offsets[i], out.colors[i] = s.offset, color_of(s.color, s.is_foreground)
	out.extend = line->get_extend(line.data, line.get_extend_user)
	return
}

@(private = "file")
line_color :: proc(l: ^Color_Line, at: f32) -> [4]f32 {
	n := len(l.offsets)
	t := at
	first, last := l.offsets[0], l.offsets[n - 1]
	if length := last - first; length > 0 && l.extend != 0 {
		u := (t - first) / length
		if l.extend == EXTEND_REPEAT do u -= math.floor(u)
		if l.extend == EXTEND_REFLECT {
			u = abs(u - 2 * math.floor(u / 2))
			if u > 1 do u = 2 - u
		}
		t = first + u * length
	}
	if t <= first do return l.colors[0]
	for i in 1 ..< n do if t < l.offsets[i] {
		k := (t - l.offsets[i - 1]) / (l.offsets[i] - l.offsets[i - 1])
		return l.colors[i - 1] * (1 - k) + l.colors[i] * k
	}
	return l.colors[n - 1]
}

@(private = "file")
inverse :: proc(m: Affine) -> (out: Affine, ok: bool) {
	det := m[0] * m[3] - m[1] * m[2]
	if abs(det) < 1e-20 do return
	out = {m[3] / det, -m[1] / det, -m[2] / det, m[0] / det, 0, 0}
	out[4], out[5] = -(out[0] * m[4] + out[2] * m[5]), -(out[1] * m[4] + out[3] * m[5])
	return out, true
}

@(private = "file")
blend_pixel :: #force_inline proc(canvas: ^Canvas, index: int, color: [4]f32) {
	source := color
	if len(canvas.clips) > 0 do source *= f32(canvas.clips[len(canvas.clips) - 1][index]) / 255
	target := &canvas.layers[len(canvas.layers) - 1][index]
	target^ = source + target^ * (1 - source.a)
}

@(private = "file")
Gradient :: struct { line: Color_Line, data: [6]f32, at: proc(g: ^Gradient, p: Vec2) -> (t: f32, ok: bool) }

@(private = "file")
fill_gradient :: proc(canvas: ^Canvas, gradient: ^Gradient) {
	if len(gradient.line.offsets) == 0 do return
	back, ok := inverse(canvas.m)
	if !ok do return
	for y in 0 ..< canvas.h do for x in 0 ..< canvas.w {
		index := y * canvas.w + x
		if len(canvas.clips) > 0 && canvas.clips[len(canvas.clips) - 1][index] == 0 do continue
		if t, inside := gradient->at(affine_apply(back, {f32(x) + 0.5, f32(y) + 0.5})); inside do blend_pixel(canvas, index, line_color(&gradient.line, t))
	}
}

@(private = "file")
push_clip_points :: proc(canvas: ^Canvas, points: []Vec2, starts: []int) {
	mask := make([]u8, canvas.w * canvas.h, context.temp_allocator)
	if len(points) > 0 do path_mask(points, starts, false, {}, canvas.w, canvas.h, mask)
	if n := len(canvas.clips); n > 0 {
		for &v, i in mask do v = u8((u32(v) * u32(canvas.clips[n - 1][i]) + 127) / 255)
	}
	append(&canvas.clips, mask)
}

// FreeType outlines to line segments, through `m`.
@(private = "file")
flatten :: proc(outline: ^FT_Outline, m: Affine) -> (points: [dynamic]Vec2, starts: [dynamic]int) {
	points.allocator, starts.allocator = context.temp_allocator, context.temp_allocator
	STEPS :: 8
	first := 0
	for contour in outline.contours[:outline.n_contours] {
		end := int(contour) + 1
		n := end - first
		if n < 2 {
			first = end
			continue
		}
		raw, tags := outline.points[first:end], outline.tags[first:end]
		first = end
		append(&starts, len(points))
		at :: proc(raw: []FT_Vector, m: Affine, i: int) -> Vec2 {
			p := raw[i % len(raw)]
			return affine_apply(m, {f32(p.x), f32(p.y)})
		}
		is_on :: proc(tags: []u8, i: int) -> bool {return tags[i % len(tags)] & 1 != 0}
		is_cubic :: proc(tags: []u8, i: int) -> bool {return tags[i % len(tags)] & 3 == 2}
		begin := -1
		for i in 0 ..< n do if is_on(tags, i) {
			begin = i
			break
		}
		current: Vec2
		if begin >= 0 do current = at(raw, m, begin)
		else {
			// Only control points: start between the last and the first
			begin = n - 1
			current = (at(raw, m, n - 1) + at(raw, m, 0)) / 2
		}
		append(&points, current)
		for i := begin + 1; i <= begin + n; {
			if is_on(tags, i) {
				current = at(raw, m, i)
				append(&points, current)
				i += 1
			} else if is_cubic(tags, i) {
				a, b, to := at(raw, m, i), at(raw, m, i + 1), at(raw, m, i + 2)
				for s in 1 ..= STEPS {
					t := f32(s) / STEPS
					u := 1 - t
					append(&points, current * (u * u * u) + a * (3 * u * u * t) + b * (3 * u * t * t) + to * (t * t * t))
				}
				current = to
				i += 3
			} else {
				a := at(raw, m, i)
				to := at(raw, m, i + 1)
				if !is_on(tags, i + 1) do to = (a + to) / 2
				for s in 1 ..= STEPS {
					t := f32(s) / STEPS
					u := 1 - t
					append(&points, current * (u * u) + a * (2 * u * t) + to * (t * t))
				}
				current = to
				i += 2 if is_on(tags, i + 1) else 1
			}
		}
	}
	return
}

// ---- What HarfBuzz calls

@(private = "file")
push_transform :: proc "c" (_: rawptr, canvas: ^Canvas, xx, yx, xy, yy, dx, dy: f32, _: rawptr) {
	context = app.ctx
	append(&canvas.transforms, canvas.m)
	canvas.m = affine_mul(canvas.m, {xx, yx, xy, yy, dx, dy})
}
@(private = "file")
pop_transform :: proc "c" (_: rawptr, canvas: ^Canvas, _: rawptr) {
	context = app.ctx
	if len(canvas.transforms) > 0 do canvas.m = pop(&canvas.transforms)
}

@(private = "file")
push_clip_glyph :: proc "c" (_: rawptr, canvas: ^Canvas, glyph: u32, _: rawptr, _: rawptr) {
	context = app.ctx
	r := canvas.r
	PIXELS :: 256 // per em, only for precision
	outline := glyph_outline(r, glyph, PIXELS, FT_LOAD_NO_BITMAP | FT_LOAD_NO_HINTING)
	if outline == nil {
		push_clip_points(canvas, nil, nil)
		return
	}
	k := font_units(r) / (PIXELS * 64)
	points, starts := flatten(outline, affine_mul(canvas.m, {k, 0, 0, k, 0, 0}))
	push_clip_points(canvas, points[:], starts[:])
}
@(private = "file")
push_clip_rectangle :: proc "c" (_: rawptr, canvas: ^Canvas, x0, y0, x1, y1: f32, _: rawptr) {
	context = app.ctx
	points := [4]Vec2{affine_apply(canvas.m, {x0, y0}), affine_apply(canvas.m, {x1, y0}), affine_apply(canvas.m, {x1, y1}), affine_apply(canvas.m, {x0, y1})}
	starts := [1]int{0}
	push_clip_points(canvas, points[:], starts[:])
}
@(private = "file")
pop_clip :: proc "c" (_: rawptr, canvas: ^Canvas, _: rawptr) {
	context = app.ctx
	if len(canvas.clips) > 0 do pop(&canvas.clips)
}

@(private = "file")
paint_color :: proc "c" (_: rawptr, canvas: ^Canvas, foreground: b32, color: u32, _: rawptr) {
	context = app.ctx
	value := color_of(color, foreground)
	for i in 0 ..< canvas.w * canvas.h do blend_pixel(canvas, i, value)
}

@(private = "file")
paint_linear :: proc "c" (_: rawptr, canvas: ^Canvas, line: ^hb_color_line_t, x0, y0, x1, y1, x2, y2: f32, _: rawptr) {
	context = app.ctx
	g := Gradient{line = read_line(line)}
	// The third point turns the gradient: colours run at a right angle to the line from the first to it
	normal := Vec2{y2 - y0, x0 - x2}
	length := normal.x * normal.x + normal.y * normal.y
	if length == 0 do return
	along := normal * (((x1 - x0) * normal.x + (y1 - y0) * normal.y) / length)
	square := along.x * along.x + along.y * along.y
	if square == 0 do return
	g.data = {x0, y0, along.x / square, along.y / square, 0, 0}
	g.at = proc(g: ^Gradient, p: Vec2) -> (f32, bool) {return (p.x - g.data[0]) * g.data[2] + (p.y - g.data[1]) * g.data[3], true}
	fill_gradient(canvas, &g)
}

@(private = "file")
paint_radial :: proc "c" (_: rawptr, canvas: ^Canvas, line: ^hb_color_line_t, x0, y0, r0, x1, y1, r1: f32, _: rawptr) {
	context = app.ctx
	g := Gradient{line = read_line(line), data = {x0, y0, r0, x1 - x0, y1 - y0, r1 - r0}}
	// The largest t whose circle, with a radius of 0 or more, goes through the point
	g.at = proc(g: ^Gradient, p: Vec2) -> (f32, bool) {
		px, py, r0, dx, dy, dr := p.x - g.data[0], p.y - g.data[1], g.data[2], g.data[3], g.data[4], g.data[5]
		a := dx * dx + dy * dy - dr * dr
		b := px * dx + py * dy + r0 * dr
		c := px * px + py * py - r0 * r0
		if abs(a) < 1e-6 * max(dr * dr, 1) {
			if b == 0 do return 0, false
			t := c / (2 * b)
			return t, r0 + t * dr >= 0
		}
		d := b * b - a * c
		if d < 0 do return 0, false
		root := math.sqrt(d)
		t0, t1 := (b + root) / a, (b - root) / a
		if t0 < t1 do t0, t1 = t1, t0
		if r0 + t0 * dr >= 0 do return t0, true
		return t1, r0 + t1 * dr >= 0
	}
	fill_gradient(canvas, &g)
}

@(private = "file")
paint_sweep :: proc "c" (_: rawptr, canvas: ^Canvas, line: ^hb_color_line_t, x, y, start, end: f32, _: rawptr) {
	context = app.ctx
	if start == end do return
	g := Gradient{line = read_line(line), data = {x, y, start, end, 0, 0}}
	g.at = proc(g: ^Gradient, p: Vec2) -> (f32, bool) {
		angle := math.atan2(p.y - g.data[1], p.x - g.data[0])
		if angle < 0 do angle += 2 * math.PI
		return (angle - g.data[2]) / (g.data[3] - g.data[2]), true
	}
	fill_gradient(canvas, &g)
}

@(private = "file")
push_group :: proc "c" (_: rawptr, canvas: ^Canvas, _: rawptr) {
	context = app.ctx
	append(&canvas.layers, make([][4]f32, canvas.w * canvas.h, context.temp_allocator) if len(canvas.layers) < LAYER_LIMIT else canvas.layers[len(canvas.layers) - 1])
}
@(private = "file")
pop_group :: proc "c" (_: rawptr, canvas: ^Canvas, mode: i32, _: rawptr) {
	context = app.ctx
	if len(canvas.layers) < 2 do return
	source := pop(&canvas.layers)
	target := canvas.layers[len(canvas.layers) - 1]
	if raw_data(source) == raw_data(target) do return // beyond the limit
	for &d, i in target do d = composite(source[i], d, mode)
}

// hb_paint_composite_mode_t on premultiplied colours.
@(private = "file")
composite :: proc(s, d: [4]f32, mode: i32) -> [4]f32 {
	switch mode {
	case 0: return {}
	case 1: return s
	case 2: return d
	case 4: return d + s * (1 - d.a)
	case 5: return s * d.a
	case 6: return d * s.a
	case 7: return s * (1 - d.a)
	case 8: return d * (1 - s.a)
	case 9: return s * d.a + d * (1 - s.a)
	case 10: return d * s.a + s * (1 - d.a)
	case 11: return s * (1 - d.a) + d * (1 - s.a)
	case 12:
		sum := s + d
		return {min(sum.r, 1), min(sum.g, 1), min(sum.b, 1), min(sum.a, 1)}
	case 13 ..= 23:
		if s.a <= 0 do return d
		if d.a <= 0 do return s
		out: [4]f32
		for i in 0 ..< 3 do out[i] = s[i] * (1 - d.a) + d[i] * (1 - s.a) + s.a * d.a * blend_channel(s[i] / s.a, d[i] / d.a, mode)
		out.a = s.a + d.a * (1 - s.a)
		return out
	}
	return s + d * (1 - s.a) // source over; also for the four HSL modes
}

@(private = "file")
blend_channel :: proc(s, d: f32, mode: i32) -> f32 {
	switch mode {
	case 13: return s + d - s * d
	case 14: return blend_channel(d, s, 19)
	case 15: return min(s, d)
	case 16: return max(s, d)
	case 17: return 0 if d <= 0 else 1 if s >= 1 else min(1, d / (1 - s))
	case 18: return 1 if d >= 1 else 0 if s <= 0 else 1 - min(1, (1 - d) / s)
	case 19: return 2 * s * d if s <= 0.5 else 1 - 2 * (1 - s) * (1 - d)
	case 20:
		if s <= 0.5 do return d - (1 - 2 * s) * d * (1 - d)
		root := ((16 * d - 12) * d + 4) * d if d <= 0.25 else math.sqrt(d)
		return d + (2 * s - 1) * (root - d)
	case 21: return abs(s - d)
	case 22: return s + d - 2 * s * d
	case 23: return s * d
	}
	return s
}

// HarfBuzz units of one em.
@(private = "file")
font_units :: proc(r: ^Font_Rec) -> f32 { return f32(i32(r.size * 1024 + 0.5)) }

color_glyph_paint :: proc(r: ^Font_Rec, glyph: u32, pixels, subpixel: f32, scratch: ^[dynamic]u8) -> (out: Glyph_Bitmap, ok: bool) {
	if funcs == nil {
		funcs = hb_paint_funcs_create()
		hb_paint_funcs_set_push_transform_func(funcs, rawptr(push_transform), nil, nil)
		hb_paint_funcs_set_pop_transform_func(funcs, rawptr(pop_transform), nil, nil)
		hb_paint_funcs_set_push_clip_glyph_func(funcs, rawptr(push_clip_glyph), nil, nil)
		hb_paint_funcs_set_push_clip_rectangle_func(funcs, rawptr(push_clip_rectangle), nil, nil)
		hb_paint_funcs_set_pop_clip_func(funcs, rawptr(pop_clip), nil, nil)
		hb_paint_funcs_set_color_func(funcs, rawptr(paint_color), nil, nil)
		hb_paint_funcs_set_linear_gradient_func(funcs, rawptr(paint_linear), nil, nil)
		hb_paint_funcs_set_radial_gradient_func(funcs, rawptr(paint_radial), nil, nil)
		hb_paint_funcs_set_sweep_gradient_func(funcs, rawptr(paint_sweep), nil, nil)
		hb_paint_funcs_set_push_group_func(funcs, rawptr(push_group), nil, nil)
		hb_paint_funcs_set_pop_group_func(funcs, rawptr(pop_group), nil, nil)
	}
	extents: hb_glyph_extents_t
	if !hb_font_get_glyph_extents(r.hb, glyph, &extents) || extents.width <= 0 || extents.height >= 0 do return
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	k := pixels / font_units(r)
	out.stretch = 1
	for f32(max(extents.width, -extents.height)) * k > RASTER_MAX - 8 {
		k /= 2
		out.stretch *= 2
	}
	sub := subpixel if out.stretch == 1 else 0
	x0, y0 := int(math.floor(f32(extents.x_bearing) * k + sub)) - 1, int(math.floor(-f32(extents.y_bearing) * k)) - 1
	x1 := int(math.ceil(f32(extents.x_bearing + extents.width) * k + sub)) + 1
	y1 := int(math.ceil(-f32(extents.y_bearing + extents.height) * k)) + 1
	out.w, out.h, out.left, out.top, out.color = x1 - x0, y1 - y0, x0, y0, true

	canvas := Canvas{r = r, w = out.w, h = out.h, m = {k, 0, 0, -k, sub - f32(x0), -f32(y0)}}
	canvas.transforms.allocator, canvas.clips.allocator, canvas.layers.allocator = context.temp_allocator, context.temp_allocator, context.temp_allocator
	append(&canvas.layers, make([][4]f32, out.w * out.h, context.temp_allocator))
	hb_font_paint_glyph(r.hb, glyph, funcs, &canvas, 0, 0x000000FF)

	resize(scratch, out.w * out.h * 4)
	plain := true // a glyph without colours of its own takes the text colour
	for p, i in canvas.layers[0] {
		if p.r > 0.001 || p.g > 0.001 || p.b > 0.001 do plain = false
		for channel, at in ([4]int{2, 1, 0, 3}) do scratch[i * 4 + at] = u8(clamp(p[channel] * 255 + 0.5, 0, 255))
	}
	if plain do return {}, false
	out.pixels = scratch[:]
	return out, true
}
