// Turns a command list into GPU data: one array of quads plus batches, side tables for transforms, clips and shape
// parameters, and offscreen layers for group opacity. Shared by every renderer backend.
//
// Everything that is not a rotated or skewed drawing is snapped to device pixels, like browsers do: rectangle edges,
// border widths, text baselines and axis-aligned lines. Glyphs keep a quarter-pixel horizontal position.
//
// Details that api.odin leaves open:
// - border_widths and border_colors are top, right, bottom, left.
// - Cmd_Image.uv is normalized (0..1); textures hold straight-alpha sRGB; tint multiplies color and alpha.
// - Cmd_Shadow follows CSS: sigma = blur / 2, an outer shadow is not drawn under its box, an inset one only inside it.
// - Cmd_Line: Double and Wavy take three times `width` in total, centered on the line.
// - Cmd_Path.contours: see path_contour_starts.
#+private
package gfx

import "core:math"
import "core:math/linalg"

Quad_Kind :: enum u32 { Solid, Box, Mask, Color, Shadow, Line, Image, Gradient }

// The layouts below are mirrored in shaders_darwin.odin.
Quad :: struct {
	rect, uv, color:    [4]f32,
	kind:               Quad_Kind,
	clip, xform, extra: u32, // extra: atlas page for Mask/Color, else index into Scene.extra
}
Gpu_Xform :: struct { m, t: [4]f32 }                    // a b c d | tx ty scale_x scale_y
Gpu_Clip :: struct { bounds: [4]f32, shape: [4]u32 }    // x0 y0 x1 y1 in device pixels | first rounded shape or 0
Gpu_Shape :: struct { inv, inv_t, rect, radii: [4]f32, next: [4]u32 } // inv_t: tx ty scale 0
#assert(size_of(Quad) == 64 && size_of(Gpu_Xform) == 32 && size_of(Gpu_Clip) == 32 && size_of(Gpu_Shape) == 80)

Affine :: [6]f32
Bounds :: [4]f32 // x0 y0 x1 y1
EMPTY_BOUNDS :: Bounds{max(f32), max(f32), min(f32), min(f32)}

// `texture` or `layer` (>= 0) is what Image quads in the batch sample.
Batch :: struct { first, count: int, texture: Texture, layer: int }
Layer :: struct {
	batches: [dynamic]Batch,
	content: Bounds,
	x, y, w, h: int, // device pixels, valid once the layer is closed
}

Opacity_State :: struct { layer, parent: int, alpha, group: f32, clip: u32 } // layer < 0: folded into alpha

Scene :: struct {
	quads:   [dynamic]Quad,
	xforms:  [dynamic]Gpu_Xform,
	clips:   [dynamic]Gpu_Clip,
	shapes:  [dynamic]Gpu_Shape,
	extra:   [dynamic][4]f32,
	layers:  [dynamic]Layer, // 0 is the window; reused between frames
	layer_count: int,
	order:   [dynamic]int,   // offscreen layers in the order they must be rendered

	xform_stack: [dynamic]struct { m: Affine, index: u32 },
	clip_stack:  [dynamic]u32,
	opacity_stack: [dynamic]Opacity_State,

	m:       Affine,
	xform:   u32,
	aligned: bool, // positive scale and translation only
	scale:   f32,  // sqrt |det m|: device pixels per local unit
	clip:    u32,
	alpha:   f32,
	layer:   int,
}

affine_mul :: proc(a, b: Affine) -> Affine { // applies b first
	return {
		a[0] * b[0] + a[2] * b[1], a[1] * b[0] + a[3] * b[1],
		a[0] * b[2] + a[2] * b[3], a[1] * b[2] + a[3] * b[3],
		a[0] * b[4] + a[2] * b[5] + a[4], a[1] * b[4] + a[3] * b[5] + a[5],
	}
}
affine_apply :: #force_inline proc(m: Affine, p: Vec2) -> Vec2 {
	return {m[0] * p.x + m[2] * p.y + m[4], m[1] * p.x + m[3] * p.y + m[5]}
}

@(private = "file")
round_px :: #force_inline proc(v: f32) -> f32 { return math.floor(v + 0.5) }

@(private = "file")
intersect :: proc(a, b: Bounds) -> Bounds {
	return {max(a[0], b[0]), max(a[1], b[1]), min(a[2], b[2]), min(a[3], b[3])}
}

@(private = "file")
device_bounds :: proc(s: ^Scene, r: Rect) -> Bounds {
	out := EMPTY_BOUNDS
	for corner in ([4]Vec2{{r.x, r.y}, {r.x + r.w, r.y}, {r.x, r.y + r.h}, {r.x + r.w, r.y + r.h}}) {
		p := affine_apply(s.m, corner)
		out = {min(out[0], p.x), min(out[1], p.y), max(out[2], p.x), max(out[3], p.y)}
	}
	return out
}

@(private = "file")
set_transform :: proc(s: ^Scene, m: Affine) {
	s.m = m
	s.aligned = m[1] == 0 && m[2] == 0 && m[0] > 0 && m[3] > 0
	sx, sy := math.sqrt(m[0] * m[0] + m[1] * m[1]), math.sqrt(m[2] * m[2] + m[3] * m[3])
	s.scale = math.sqrt(abs(m[0] * m[3] - m[1] * m[2]))
	s.xform = u32(len(s.xforms))
	append(&s.xforms, Gpu_Xform{{m[0], m[1], m[2], m[3]}, {m[4], m[5], sx, sy}})
}

@(private = "file")
snap_rect :: proc(s: ^Scene, r: Rect) -> Rect {
	if !s.aligned do return r
	x0, x1 := round_px(s.m[0] * r.x + s.m[4]), round_px(s.m[0] * (r.x + r.w) + s.m[4])
	y0, y1 := round_px(s.m[3] * r.y + s.m[5]), round_px(s.m[3] * (r.y + r.h) + s.m[5])
	if x1 <= x0 do x1 = x0 + 1 // hairlines never vanish
	if y1 <= y0 do y1 = y0 + 1
	return {(x0 - s.m[4]) / s.m[0], (y0 - s.m[5]) / s.m[3], (x1 - x0) / s.m[0], (y1 - y0) / s.m[3]}
}

// CSS: radii that do not fit are scaled down together.
@(private = "file")
fit_radii :: proc(radii: Corners, w, h: f32) -> [4]f32 {
	r := [4]f32{max(radii[0], 0), max(radii[1], 0), max(radii[2], 0), max(radii[3], 0)}
	if r == {} do return r
	f: f32 = 1
	if r[0] + r[1] > w do f = min(f, w / (r[0] + r[1]))
	if r[3] + r[2] > w do f = min(f, w / (r[3] + r[2]))
	if r[0] + r[3] > h do f = min(f, h / (r[0] + r[3]))
	if r[1] + r[2] > h do f = min(f, h / (r[1] + r[2]))
	return r * f
}

// Adds a quad covering `bounds` device pixels unless it is clipped away.
@(private = "file")
add_quad :: proc(s: ^Scene, quad: Quad, bounds: Bounds, texture: Texture = 0, source_layer := -1) {
	visible := intersect(bounds, s.clips[s.clip].bounds)
	if visible[0] >= visible[2] || visible[1] >= visible[3] do return
	l := &s.layers[s.layer]
	l.content = {min(l.content[0], visible[0]), min(l.content[1], visible[1]), max(l.content[2], visible[2]), max(l.content[3], visible[3])}
	q := quad
	q.clip = s.clip
	index := len(s.quads)
	append(&s.quads, q)
	samples := texture != 0 || source_layer >= 0
	if n := len(l.batches); n > 0 {
		b := &l.batches[n - 1]
		if b.first + b.count == index {
			bound := b.texture != 0 || b.layer >= 0
			if !samples || !bound || (b.texture == texture && b.layer == source_layer) {
				if samples do b.texture, b.layer = texture, source_layer
				b.count += 1
				return
			}
		}
	}
	append(&l.batches, Batch{index, 1, texture, source_layer})
}

@(private = "file")
grow :: proc(b: Bounds, by: f32) -> Bounds { return {b[0] - by, b[1] - by, b[2] + by, b[3] + by} }

@(private = "file")
hidden :: proc(s: ^Scene, r: Rect, margin: f32) -> bool {
	v := intersect(grow(device_bounds(s, r), margin), s.clips[s.clip].bounds)
	return v[0] >= v[2] || v[1] >= v[3]
}

@(private = "file")
with_alpha :: #force_inline proc(s: ^Scene, c: Color) -> [4]f32 { return {c.r, c.g, c.b, c.a * s.alpha} }

@(private = "file")
rect4 :: #force_inline proc(r: Rect) -> [4]f32 { return {r.x, r.y, r.w, r.h} }

@(private = "file")
emit_solid :: proc(s: ^Scene, r: Rect, color: [4]f32) {
	b := device_bounds(s, r)
	if s.aligned {
		add_quad(s, Quad{rect = {b[0], b[1], b[2] - b[0], b[3] - b[1]}, color = color, kind = .Solid}, b)
	} else {
		add_quad(s, Quad{rect = rect4(r), color = color, kind = .Solid, xform = s.xform}, grow(b, 1))
	}
}

@(private = "file")
emit_rect :: proc(s: ^Scene, c: Cmd_Rect) {
	if c.rect.w <= 0 || c.rect.h <= 0 do return
	bordered := false
	for w, i in c.border_widths do if w > 0 && c.border_colors[i].a > 0 do bordered = true
	if !bordered && c.fill.a <= 0 do return
	if hidden(s, c.rect, 2) do return
	r := snap_rect(s, c.rect)
	radii := fit_radii(c.radii, r.w, r.h)
	fill := with_alpha(s, c.fill)
	if !bordered && radii == {} {
		emit_solid(s, r, fill)
		return
	}
	widths: [4]f32
	if bordered {
		for w, i in c.border_widths {
			if w <= 0 do continue
			widths[i] = w
			if s.aligned { // CSS rounds border widths down to device pixels, but not to nothing
				axis := s.m[3] if i % 2 == 0 else s.m[0]
				widths[i] = max(1, math.floor(w * axis + 0.001)) / axis
			}
		}
	}
	extra := u32(len(s.extra))
	append(&s.extra, radii, widths)
	for color in c.border_colors do append(&s.extra, with_alpha(s, color))
	append(&s.extra, [4]f32{f32(c.border_style), 0, 0, 0})
	add_quad(s, Quad{rect = rect4(r), color = fill, kind = .Box, xform = s.xform, extra = extra}, grow(device_bounds(s, r), 1))
}

@(private = "file")
emit_shadow :: proc(s: ^Scene, c: Cmd_Shadow) {
	if c.color.a <= 0 || c.rect.w <= 0 || c.rect.h <= 0 do return
	box := snap_rect(s, c.rect)
	box_radii := fit_radii(c.radii, box.w, box.h)
	sigma := max(c.blur, 0) / 2
	spread := -c.spread if c.inset else c.spread
	shape := Rect{box.x + c.offset.x - spread, box.y + c.offset.y - spread, box.w + 2 * spread, box.h + 2 * spread}
	if shape.w <= 0 || shape.h <= 0 {
		if !c.inset do return
		// The hole closed: the whole box is in shadow.
		emit_rect(s, Cmd_Rect{rect = c.rect, radii = c.radii, fill = c.color})
		return
	}
	radii := box_radii
	for &r in radii do if r > 0 do r = max(r + spread, 0)
	radii = fit_radii(radii, shape.w, shape.h)
	area := box
	if !c.inset {
		reach := 3 * sigma
		area = {shape.x - reach, shape.y - reach, shape.w + 2 * reach, shape.h + 2 * reach}
	}
	if hidden(s, area, 1) do return
	extra := u32(len(s.extra))
	append(&s.extra, rect4(shape), radii, rect4(box), box_radii, [4]f32{sigma, 1 if c.inset else 0, 0, 0})
	add_quad(s, Quad{rect = rect4(area), color = with_alpha(s, c.color), kind = .Shadow, xform = s.xform, extra = extra}, grow(device_bounds(s, area), 1))
}

@(private = "file")
atlas_quad :: proc(e: Atlas_Entry) -> Quad {
	size: f32 = COLOR_PAGE_SIZE if e.color else MASK_PAGE_SIZE
	return Quad{
		uv = {f32(e.x) / size, f32(e.y) / size, f32(e.x + e.w) / size, f32(e.y + e.h) / size},
		kind = .Color if e.color else .Mask,
		extra = u32(e.page),
	}
}

@(private = "file")
emit_glyphs :: proc(s: ^Scene, c: Cmd_Glyphs) {
	if c.color.a <= 0 || len(c.glyphs) == 0 || s.scale <= 0 do return
	color := with_alpha(s, c.color)
	clip := s.clips[s.clip].bounds
	if clip[0] >= clip[2] || clip[1] >= clip[3] do return
	exact := s.aligned && s.m[0] == s.m[3]
	font: Font
	face: ^Raster_Face
	margin: f32
	for g in c.glyphs {
		if g.font == 0 do continue
		if g.font != font {
			font = g.font
			face = raster_face(font, s.scale)
			margin = font_em(font) * s.scale * 4 // generous: wide ligatures and tall marks
		}
		p := affine_apply(s.m, c.origin + g.pos)
		if p.x < clip[0] - margin || p.x > clip[2] + margin || p.y < clip[1] - margin || p.y > clip[3] + margin do continue
		if exact {
			quarter := math.floor(p.x * SUBPIXEL_STEPS + 0.5)
			pen_x := math.floor(quarter / SUBPIXEL_STEPS)
			e := glyph_entry(face, g.id, int(quarter - pen_x * SUBPIXEL_STEPS))
			if e.page < 0 do continue
			q := atlas_quad(e)
			x := pen_x + f32(e.left) * e.stretch
			y := round_px(p.y) + f32(e.top) * e.stretch
			q.rect = {x, y, f32(e.w) * e.stretch, f32(e.h) * e.stretch}
			q.color = color
			add_quad(s, q, {x, y, x + q.rect[2], y + q.rect[3]})
		} else {
			e := glyph_entry(face, g.id, 0)
			if e.page < 0 do continue
			q := atlas_quad(e)
			k := e.stretch / s.scale
			r := Rect{c.origin.x + g.pos.x + f32(e.left) * k, c.origin.y + g.pos.y + f32(e.top) * k, f32(e.w) * k, f32(e.h) * k}
			q.rect = rect4(r)
			q.color = color
			q.xform = s.xform
			add_quad(s, q, device_bounds(s, r))
		}
	}
}

@(private = "file")
emit_line :: proc(s: ^Scene, c: Cmd_Line) {
	if c.color.a <= 0 || c.width <= 0 || c.from == c.to do return
	from, to, width := c.from, c.to, c.width
	horizontal, vertical := from.y == to.y, from.x == to.x
	if s.aligned && (horizontal || vertical) {
		// Whole pixels across the line, so that hairlines stay crisp.
		across := 1 if horizontal else 0
		k := s.m[across * 3]
		t := s.m[4 + across]
		px := max(1, round_px(width * k))
		width = px / k
		center := (round_px(from[across] * k + t - px / 2) + px / 2 - t) / k
		from[across], to[across] = center, center
	}
	lo := Vec2{min(from.x, to.x), min(from.y, to.y)}
	size := Vec2{abs(to.x - from.x), abs(to.y - from.y)}
	color := with_alpha(s, c.color)
	if c.style == .Solid && horizontal {
		emit_solid(s, snap_rect(s, {lo.x, lo.y - width / 2, size.x, width}), color)
		return
	}
	if c.style == .Solid && vertical {
		emit_solid(s, snap_rect(s, {lo.x - width / 2, lo.y, width, size.y}), color)
		return
	}
	half := width / 2 * (3 if c.style == .Double || c.style == .Wavy else 1)
	area := Rect{lo.x - half, lo.y - half, size.x + 2 * half, size.y + 2 * half}
	if hidden(s, area, 2) do return
	extra := u32(len(s.extra))
	append(&s.extra, [4]f32{width, f32(c.style), half, linalg.length(to - from)})
	add_quad(s, Quad{rect = {from.x, from.y, to.x, to.y}, color = color, kind = .Line, xform = s.xform, extra = extra}, grow(device_bounds(s, area), 2))
}

@(private = "file")
emit_image :: proc(s: ^Scene, c: Cmd_Image) {
	if c.texture == 0 || c.tint.a <= 0 || c.rect.w <= 0 || c.rect.h <= 0 do return
	r := snap_rect(s, c.rect)
	b := device_bounds(s, r)
	if hidden(s, r, 1) do return
	extra := u32(len(s.extra))
	append(&s.extra, fit_radii(c.radii, r.w, r.h))
	add_quad(s, Quad{
		rect = rect4(r), uv = {c.uv.x, c.uv.y, c.uv.x + c.uv.w, c.uv.y + c.uv.h}, color = with_alpha(s, c.tint),
		kind = .Image, xform = s.xform, extra = extra,
	}, grow(b, 1), c.texture)
}

@(private = "file")
emit_gradient :: proc(s: ^Scene, c: Cmd_Gradient) {
	if len(c.stops) == 0 || c.rect.w <= 0 || c.rect.h <= 0 || s.alpha <= 0 do return
	if len(c.stops) == 1 || c.from == c.to {
		emit_rect(s, Cmd_Rect{rect = c.rect, radii = c.radii, fill = c.stops[len(c.stops) - 1].color})
		return
	}
	if hidden(s, c.rect, 2) do return
	r := snap_rect(s, c.rect)
	extra := u32(len(s.extra))
	append(&s.extra, fit_radii(c.radii, r.w, r.h), [4]f32{c.from.x, c.from.y, c.to.x, c.to.y}, [4]f32{f32(len(c.stops)), 0, 0, 0})
	last: f32 = min(f32)
	for stop in c.stops {
		last = max(last, stop.offset) // CSS: a stop never lies before its predecessor
		a := stop.color.a
		append(&s.extra, [4]f32{stop.color.r * a, stop.color.g * a, stop.color.b * a, a}, [4]f32{last, 0, 0, 0})
	}
	add_quad(s, Quad{rect = rect4(r), color = {1, 1, 1, s.alpha}, kind = .Gradient, xform = s.xform, extra = extra}, grow(device_bounds(s, r), 1))
}

@(private = "file")
emit_path :: proc(s: ^Scene, c: Cmd_Path) {
	if c.color.a <= 0 || len(c.points) < 3 do return
	b := EMPTY_BOUNDS
	points := make([]Vec2, len(c.points), context.temp_allocator)
	for p, i in c.points {
		q := affine_apply(s.m, p)
		points[i] = q
		b = {min(b[0], q.x), min(b[1], q.y), max(b[2], q.x), max(b[3], q.y)}
	}
	visible := intersect(b, s.clips[s.clip].bounds)
	if !(visible[0] < visible[2] && visible[1] < visible[3]) do return // also rejects NaN
	base := Vec2{math.floor(b[0]), math.floor(b[1])}
	// Sixteenths of a pixel: invisible, and equal paths at slightly different positions share a mask.
	for &p in points {
		p -= base
		p = {round_px(p.x * 16) / 16, round_px(p.y * 16) / 16}
	}
	w, h := int(math.ceil(b[2] - base.x)) + 1, int(math.ceil(b[3] - base.y)) + 1
	starts := path_contour_starts(c.contours, len(points))
	color := with_alpha(s, c.color)
	// Only tiles that can be seen are rasterized.
	tx0, tx1 := int(visible[0] - base.x) / PATH_TILE, int(visible[2] - base.x) / PATH_TILE
	ty0, ty1 := int(visible[1] - base.y) / PATH_TILE, int(visible[3] - base.y) / PATH_TILE
	for ty in ty0 ..= ty1 do for tx in tx0 ..= tx1 {
		x, y := tx * PATH_TILE, ty * PATH_TILE
		tw, th := min(PATH_TILE, w - x), min(PATH_TILE, h - y)
		if tw <= 0 || th <= 0 do continue
		q := atlas_quad(path_entry(points, starts, c.even_odd, {x, y}, tw, th))
		q.rect = {base.x + f32(x), base.y + f32(y), f32(tw), f32(th)}
		q.color = color
		add_quad(s, q, {q.rect[0], q.rect[1], q.rect[0] + q.rect[2], q.rect[1] + q.rect[3]})
	}
}

@(private = "file")
push_clip :: proc(s: ^Scene, c: Cmd_Push_Clip) {
	append(&s.clip_stack, s.clip)
	parent := s.clips[s.clip]
	r := c.rect
	r.w, r.h = max(r.w, 0), max(r.h, 0)
	if r.w > 0 && r.h > 0 do r = snap_rect(s, r)
	b := device_bounds(s, r)
	next := Gpu_Clip{intersect(parent.bounds, b), parent.shape}
	radii := fit_radii(c.radii, r.w, r.h)
	if (radii != {} || !s.aligned) && s.scale > 0 && r.w > 0 && r.h > 0 {
		if !s.aligned do next.bounds = intersect(parent.bounds, {math.floor(b[0]), math.floor(b[1]), math.ceil(b[2]), math.ceil(b[3])})
		det := s.m[0] * s.m[3] - s.m[1] * s.m[2]
		inv := [4]f32{s.m[3], -s.m[1], -s.m[2], s.m[0]} / det
		index := u32(len(s.shapes))
		append(&s.shapes, Gpu_Shape{
			inv = inv,
			inv_t = {-(inv[0] * s.m[4] + inv[2] * s.m[5]), -(inv[1] * s.m[4] + inv[3] * s.m[5]), s.scale, 0},
			rect = rect4(r), radii = radii, next = {parent.shape[0], 0, 0, 0},
		})
		next.shape[0] = index
	}
	s.clip = u32(len(s.clips))
	append(&s.clips, next)
}

// Index of the Cmd_Pop_Opacity that closes the group opened before `first`, and how many drawings the group holds.
@(private = "file")
scan_group :: proc(commands: []Command, first: int) -> (end, drawings: int) {
	depth := 0
	for command, i in commands[first:] {
		switch _ in command {
		case Cmd_Push_Opacity: depth += 1
		case Cmd_Pop_Opacity:
			if depth == 0 do return first + i, drawings
			depth -= 1
		case Cmd_Push_Clip, Cmd_Pop_Clip, Cmd_Push_Transform, Cmd_Pop_Transform:
		case Cmd_Rect, Cmd_Shadow, Cmd_Glyphs, Cmd_Line, Cmd_Image, Cmd_Path, Cmd_Gradient: drawings += 1
		}
	}
	return len(commands), drawings
}

@(private = "file")
layer_begin :: proc(s: ^Scene) -> int {
	if s.layer_count == len(s.layers) do append(&s.layers, Layer{})
	l := &s.layers[s.layer_count]
	clear(&l.batches)
	l.content = EMPTY_BOUNDS
	s.layer_count += 1
	return s.layer_count - 1
}

@(private = "file")
pop_opacity :: proc(s: ^Scene) {
	if len(s.opacity_stack) == 0 do return
	state := pop(&s.opacity_stack)
	s.alpha = state.alpha
	if state.layer < 0 do return
	s.layer = state.parent
	s.clip = state.clip
	l := &s.layers[state.layer]
	if len(l.batches) == 0 do return
	x0, y0 := math.floor(l.content[0]), math.floor(l.content[1])
	x1, y1 := math.ceil(l.content[2]), math.ceil(l.content[3])
	l.x, l.y, l.w, l.h = int(x0), int(y0), int(x1 - x0), int(y1 - y0)
	append(&s.order, state.layer)
	extra := u32(len(s.extra))
	append(&s.extra, [4]f32{})
	// The backend's texture may be larger than the layer, so uv counts pixels.
	add_quad(s, Quad{
		rect = {x0, y0, x1 - x0, y1 - y0}, uv = {0, 0, x1 - x0, y1 - y0}, color = {1, 1, 1, state.group * state.alpha},
		kind = .Image, extra = extra | LAYER_UV,
	}, {x0, y0, x1, y1}, 0, state.layer)
}
LAYER_UV :: 0x8000_0000 // flag in Quad.extra: uv counts pixels

scene_build :: proc(s: ^Scene, commands: []Command, scale: f32, width, height: int) {
	clear(&s.quads)
	clear(&s.xforms)
	clear(&s.clips)
	clear(&s.shapes)
	clear(&s.extra)
	clear(&s.order)
	clear(&s.xform_stack)
	clear(&s.clip_stack)
	clear(&s.opacity_stack)
	s.layer_count = 0
	s.layer = layer_begin(s)
	set_transform(s, {1, 0, 0, 1, 0, 0}) // index 0: device pixels
	append(&s.shapes, Gpu_Shape{})       // index 0: none
	append(&s.clips, Gpu_Clip{bounds = {0, 0, f32(width), f32(height)}})
	append(&s.extra, [4]f32{})
	s.clip = 0
	s.alpha = 1
	set_transform(s, {scale, 0, 0, scale, 0, 0})

	for i := 0; i < len(commands); i += 1 {
		switch c in commands[i] {
		case Cmd_Rect:     emit_rect(s, c)
		case Cmd_Shadow:   emit_shadow(s, c)
		case Cmd_Glyphs:   emit_glyphs(s, c)
		case Cmd_Line:     emit_line(s, c)
		case Cmd_Image:    emit_image(s, c)
		case Cmd_Path:     emit_path(s, c)
		case Cmd_Gradient: emit_gradient(s, c)
		case Cmd_Push_Clip: push_clip(s, c)
		case Cmd_Pop_Clip:
			if len(s.clip_stack) > 0 do s.clip = pop(&s.clip_stack)
		case Cmd_Push_Transform:
			append(&s.xform_stack, type_of(s.xform_stack[0]){s.m, s.xform})
			set_transform(s, affine_mul(s.m, c.m))
		case Cmd_Pop_Transform:
			if len(s.xform_stack) > 0 {
				state := pop(&s.xform_stack)
				xform := state.index
				set_transform(s, state.m)
				pop(&s.xforms)
				s.xform = xform
			}
		case Cmd_Push_Opacity:
			opacity := clamp(c.opacity, 0, 1)
			end, drawings := scan_group(commands, i + 1)
			if opacity == 0 || drawings == 0 {
				i = end
				continue
			}
			state := Opacity_State{layer = -1, parent = s.layer, alpha = s.alpha, group = opacity, clip = s.clip}
			if opacity == 1 || drawings == 1 {
				s.alpha *= opacity
			} else {
				state.layer = layer_begin(s)
				s.layer = state.layer
				s.alpha = 1
				// Rounded clips around the group are applied once, to the composited result.
				bounds := s.clips[s.clip].bounds
				s.clip = u32(len(s.clips))
				append(&s.clips, Gpu_Clip{bounds = bounds})
			}
			append(&s.opacity_stack, state)
		case Cmd_Pop_Opacity: pop_opacity(s)
		}
	}
	for len(s.opacity_stack) > 0 do pop_opacity(s) // unbalanced input still draws
}
