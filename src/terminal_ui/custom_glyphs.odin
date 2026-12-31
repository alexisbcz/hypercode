// Ported from xterm.js/addons/addon-webgl/src/customGlyphs/CustomGlyphRasterizer.ts (MIT)
// Box drawing, blocks, braille, Powerline and related symbols as geometry, so that they fill their cell and join with their
// neighbours whatever the font does. Shapes are measured in device pixels from the top-left corner of the cell.
package terminal_ui

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strconv"
import "hc:gfx"

@(private)
Part_Kind :: enum u8 {
	Blocks,    // `path`: x, y, w, h in eighths of the cell, one digit each
	Pattern,   // 2 x 2 device pixels, repeated
	Path,
	Line_Path, // coordinates snap to device pixels
	Shape,     // like .Path; strokes scale with the font
	Negative,  // a hole in a full block
}

@(private)
Glyph_Part :: struct {
	kind:           Part_Kind,
	path:           string, // SVG path in units of the cell; "x" and "y" in a coordinate are the gap between double lines
	stroke:         u8,     // line width, 0 = filled
	pattern:        u8,     // bit y * 2 + x
	left_padding, right_padding: u8, // in half line widths
	fits_character: bool,   // scale to the character, not to the cell with its line height
	clip:           string,
}

@(private)
Custom_Glyph :: struct {
	code:         rune,
	first, count: u16, // in CUSTOM_GLYPH_PARTS
}

@(private)
Glyph_Polygon :: struct {
	points:     []gfx.Vec2,
	contours:   []int, // starts in `points`
	background: bool,  // drawn in the background colour
}

@(private)
Glyph_Pattern :: struct {
	bits: u8,
	clip: string, // borrowed from the table
}

// Drawn in this order: rects, patterns, polygons.
@(private)
Glyph_Shape :: struct {
	rects:    []gfx.Rect,
	dots:     []gfx.Rect, // round
	patterns: []Glyph_Pattern,
	polygons: []Glyph_Polygon,
}

@(private)
custom_glyph_find :: proc(r: rune) -> (glyph: Custom_Glyph, ok: bool) {
	if r < 0x2500 do return
	index, found := slice.binary_search_by(CUSTOM_GLYPHS[:], r, proc(g: Custom_Glyph, r: rune) -> slice.Ordering {
		return .Less if g.code < r else .Greater if g.code > r else .Equal
	})
	if !found do return
	return CUSTOM_GLYPHS[index], true
}

@(private)
is_braille :: proc(r: rune) -> bool {return r >= 0x2800 && r <= 0x28ff}

@(private)
is_custom_glyph :: proc(r: rune) -> bool {
	if is_braille(r) do return true
	_, ok := custom_glyph_find(r)
	return ok
}

// Builds the shape of a glyph for a cell of the given size. Everything is allocated with `allocator`, see shape_destroy.
@(private)
shape_create :: proc(r: rune, cell, character: [2]int, font_size, scale: f32, allocator := context.allocator) -> (shape: Glyph_Shape) {
	b := Shape_Builder{cell = {f32(cell.x), f32(cell.y)}, scale = scale, font_size = font_size}
	b.rects.allocator, b.dots.allocator, b.patterns.allocator, b.polygons.allocator = context.temp_allocator, context.temp_allocator, context.temp_allocator, context.temp_allocator
	b.allocator = allocator
	if is_braille(r) {
		braille(&b, u8(r - 0x2800))
	} else if glyph, ok := custom_glyph_find(r); ok {
		for &part in CUSTOM_GLYPH_PARTS[glyph.first:][:glyph.count] {
			b.area = {0, 0, b.cell.x, b.cell.y}
			if part.fits_character {
				size := gfx.Vec2{f32(character.x), f32(character.y)}
				b.area = {(b.cell.x - size.x) / 2, (b.cell.y - size.y) / 2, size.x, size.y}
			}
			add_part(&b, &part)
		}
	}
	shape.rects = slice.clone(b.rects[:], allocator)
	shape.dots = slice.clone(b.dots[:], allocator)
	shape.patterns = slice.clone(b.patterns[:], allocator)
	shape.polygons = slice.clone(b.polygons[:], allocator)
	return
}

@(private)
shape_destroy :: proc(shape: ^Glyph_Shape, allocator := context.allocator) {
	for p in shape.polygons {
		delete(p.points, allocator)
		delete(p.contours, allocator)
	}
	delete(shape.rects, allocator)
	delete(shape.dots, allocator)
	delete(shape.patterns, allocator)
	delete(shape.polygons, allocator)
	shape^ = {}
}

// Pixels of a pattern over a whole cell, white with coverage in alpha. `shift` keeps the pattern continuous across cells whose
// size is odd.
@(private)
pattern_pixels :: proc(pattern: Glyph_Pattern, width, height: int, shift: [2]int, allocator := context.allocator) -> []u8 {
	pixels := make([]u8, width * height * 4, allocator)
	corners := make([dynamic]gfx.Vec2, context.temp_allocator)
	cursor := Path_Cursor{text = pattern.clip}
	for op, args in next_operation(&cursor, 0, 0) do if op != 'Z' do append(&corners, gfx.Vec2{args[0], args[1]})
	for y in 0 ..< height do for x in 0 ..< width {
		if pattern.bits >> uint((y + shift.y) % 2 * 2 + (x + shift.x) % 2) & 1 == 0 do continue
		at := gfx.Vec2{(f32(x) + 0.5) / f32(width), (f32(y) + 0.5) / f32(height)}
		if len(corners) > 0 && !inside_polygon(corners[:], at) do continue
		pixel := pixels[(y * width + x) * 4:]
		pixel[0], pixel[1], pixel[2], pixel[3] = 255, 255, 255, 255
	}
	return pixels
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Shape_Builder :: struct {
	cell:      gfx.Vec2,
	area:      gfx.Rect, // that the unit square of the part maps to
	scale:     f32,
	font_size: f32,
	rects:     [dynamic]gfx.Rect,
	dots:      [dynamic]gfx.Rect,
	patterns:  [dynamic]Glyph_Pattern,
	polygons:  [dynamic]Glyph_Polygon,
	allocator: runtime.Allocator,
}

@(private = "file")
Contour :: struct {
	points: [dynamic]gfx.Vec2,
	closed: bool,
}

@(private = "file")
braille :: proc(b: ^Shape_Builder, bits: u8) {
	@(static, rodata) positions := [8][2]f32{{1, 0}, {1, 2}, {1, 4}, {5, 0}, {5, 2}, {5, 4}, {1, 6}, {5, 6}}
	eighth := gfx.Vec2{b.cell.x / 8, b.cell.y * 0.8 / 8}
	size := max(1, math.round(2 * min(eighth.x, eighth.y)))
	for p, i in positions do if bits >> uint(i) & 1 != 0 {
		center := gfx.Vec2{(p.x + 1) * eighth.x, b.cell.y * 0.1 + (p.y + 1) * eighth.y}
		append(&b.dots, gfx.Rect{math.round(center.x - size / 2), math.round(center.y - size / 2), size, size})
	}
}

@(private = "file")
add_part :: proc(b: ^Shape_Builder, part: ^Glyph_Part) {
	switch part.kind {
	case .Blocks:
		digit :: proc(c: u8) -> f32 {return f32(c - '0') / 8}
		for i := 0; i + 3 < len(part.path); i += 4 {
			p := part.path[i:]
			add_rect(b, {b.area.x + digit(p[0]) * b.area.w, b.area.y + digit(p[1]) * b.area.h, digit(p[2]) * b.area.w, digit(p[3]) * b.area.h})
		}
	case .Pattern:
		append(&b.patterns, Glyph_Pattern{part.pattern, part.clip})
	case .Negative:
		append(&b.rects, gfx.Rect{0, 0, b.cell.x, b.cell.y})
		contours := read_path(b, part, 0)
		if part.stroke > 0 do stroke(b, contours, b.scale, true, true)
		else do fill(b, contours, true)
	case .Path, .Line_Path, .Shape:
		width := f32(part.stroke) * b.scale
		if part.kind == .Shape do width = b.scale * b.font_size / 12
		if part.kind == .Line_Path do width = max(1, math.round(width))
		contours := read_path(b, part, width)
		if part.stroke > 0 do stroke(b, contours, width, false, false)
		else do fill(b, contours, false)
	}
}

@(private = "file")
Path_Cursor :: struct {
	text: string,
}

// The next operation with its arguments. In coordinates like ".5-x" the letters stand for the gaps.
@(private = "file")
next_operation :: proc(c: ^Path_Cursor, gap_x, gap_y: f32) -> (op: u8, args: [7]f32, ok: bool) {
	for len(c.text) > 0 && c.text[0] == ' ' do c.text = c.text[1:]
	if len(c.text) == 0 do return
	op = c.text[0]
	c.text = c.text[1:]
	for i := 0; len(c.text) > 0 && c.text[0] != ' '; {
		if c.text[0] == ',' {
			i += 1
			c.text = c.text[1:]
			continue
		}
		// Either a number, or a signed factor of a gap.
		sign := f32(1)
		at := 0
		if c.text[0] == '-' || c.text[0] == '+' {
			if c.text[0] == '-' do sign = -1
			at = 1
		}
		end := at
		for end < len(c.text) && (c.text[end] >= '0' && c.text[end] <= '9' || c.text[end] == '.') do end += 1
		value := f32(1)
		if end > at {
			parsed, _ := strconv.parse_f64(c.text[at:end])
			value = f32(parsed)
		}
		if end < len(c.text) && c.text[end] == 'x' {
			value *= gap_x
			end += 1
		} else if end < len(c.text) && c.text[end] == 'y' {
			value *= gap_y
			end += 1
		}
		if end == 0 do break
		if i < len(args) do args[i] += sign * value
		c.text = c.text[end:]
	}
	return op, args, true
}

// Reads and flattens a path. `line_width` is the width that snapped coordinates are made for.
@(private = "file")
read_path :: proc(b: ^Shape_Builder, part: ^Glyph_Part, line_width: f32) -> []Contour {
	contours := make([dynamic]Contour, context.temp_allocator)
	left, right: f32
	if part.kind == .Shape {
		left = f32(part.left_padding) * line_width / 2
		right = f32(part.right_padding) * line_width / 2
	}
	snap := part.kind == .Line_Path && part.stroke > 0
	// The middle of a line of even width lies between two pixels, else in the middle of one.
	half := f32(0.5) if int(line_width) % 2 == 1 else 0

	place :: proc(b: ^Shape_Builder, x, y, left, right, half: f32, snap: bool) -> gfx.Vec2 {
		p := gfx.Vec2{x * (b.area.w - left - right), y * b.area.h}
		if snap {
			// 0 and 1 are the edges of the cell, where the lines of the neighbour go on.
			if x != 0 && x != 1 do p.x = math.floor(p.x - half + 0.5) + half
			if y != 0 && y != 1 do p.y = math.floor(p.y - half + 0.5) + half
		}
		return {b.area.x + left + p.x, b.area.y + p.y}
	}

	at, control: gfx.Vec2
	last: u8
	cursor := Path_Cursor{text = part.path}
	gap := f32(0.15)
	for op, args in next_operation(&cursor, gap, gap / b.area.h * b.area.w) {
		points: [3]gfx.Vec2
		for i in 0 ..< 3 do points[i] = place(b, args[i * 2], args[i * 2 + 1], left, right, half, snap)
		if op == 'M' {
			append(&contours, Contour{points = make([dynamic]gfx.Vec2, context.temp_allocator)})
			append(&contours[len(contours) - 1].points, points[0])
			at, control, last = points[0], points[0], op
			continue
		}
		if len(contours) == 0 do continue
		c := &contours[len(contours) - 1]
		switch op {
		case 'Z':
			c.closed = true
			last = op
			continue
		case 'L':
			at, control = points[0], points[0]
			append(&c.points, at)
		case 'H':
			at.x = place(b, args[0], 0, left, right, half, snap).x
			control = at
			append(&c.points, at)
		case 'V':
			at.y = place(b, 0, args[0], left, right, half, snap).y
			control = at
			append(&c.points, at)
		case 'Q', 'T':
			end := points[1]
			if op == 'T' {
				end = points[0]
				control = 2 * at - control if last == 'Q' || last == 'T' else at
			} else {
				control = points[0]
			}
			steps := curve_steps(at, control, end)
			for i in 1 ..= steps {
				t := f32(i) / f32(steps)
				append(&c.points, (1 - t) * (1 - t) * at + 2 * (1 - t) * t * control + t * t * end)
			}
			at = end
		case 'C':
			steps := curve_steps(at, points[0], points[1], points[2])
			for i in 1 ..= steps {
				t := f32(i) / f32(steps)
				u := 1 - t
				append(&c.points, u * u * u * at + 3 * u * u * t * points[0] + 3 * u * t * t * points[1] + t * t * t * points[2])
			}
			at, control = points[2], points[1]
		case 'A':
			end := place(b, args[5], args[6], left, right, half, snap)
			arc(&c.points, at, {args[0] * b.area.w, args[1] * b.area.h}, args[2] * math.PI / 180, args[3] != 0, args[4] != 0, end)
			at, control = end, end
		}
		last = op
	}
	return contours[:]
}

@(private = "file")
curve_steps :: proc(points: ..gfx.Vec2) -> int {
	length: f32
	for i in 1 ..< len(points) do length += gfx_length(points[i] - points[i - 1])
	return clamp(int(math.sqrt(length) * 1.5), 2, 24)
}

@(private = "file")
gfx_length :: proc(v: gfx.Vec2) -> f32 {return math.sqrt(v.x * v.x + v.y * v.y)}

// SVG's arc from the current point to `end`, by the conversion from end points to a centre of the SVG specification.
@(private = "file")
arc :: proc(out: ^[dynamic]gfx.Vec2, start, radii: gfx.Vec2, phi: f32, large, sweep: bool, end: gfx.Vec2) {
	r := gfx.Vec2{abs(radii.x), abs(radii.y)}
	if r.x == 0 || r.y == 0 {
		append(out, end)
		return
	}
	sin, cos := math.sincos(phi)
	d := (start - end) / 2
	p := gfx.Vec2{cos * d.x + sin * d.y, -sin * d.x + cos * d.y}
	if lambda := p.x * p.x / (r.x * r.x) + p.y * p.y / (r.y * r.y); lambda > 1 do r *= math.sqrt(lambda)
	rx2, ry2 := r.x * r.x, r.y * r.y
	bottom := rx2 * p.y * p.y + ry2 * p.x * p.x
	k: f32
	if bottom > 0 do k = math.sqrt(max(0, (rx2 * ry2 - bottom) / bottom))
	if large == sweep do k = -k
	c := gfx.Vec2{k * r.x * p.y / r.y, -k * r.y * p.x / r.x}
	center := gfx.Vec2{cos * c.x - sin * c.y, sin * c.x + cos * c.y} + (start + end) / 2
	from := math.atan2((p.y - c.y) / r.y, (p.x - c.x) / r.x)
	turn := math.atan2((-p.y - c.y) / r.y, (-p.x - c.x) / r.x) - from
	if !sweep && turn > 0 do turn -= 2 * math.PI
	if sweep && turn < 0 do turn += 2 * math.PI
	steps := clamp(int(math.sqrt(max(r.x, r.y)) * abs(turn) * 1.5), 2, 32)
	for i in 1 ..< steps {
		s, co := math.sincos(from + turn * f32(i) / f32(steps))
		append(out, center + {cos * r.x * co - sin * r.y * s, sin * r.x * co + cos * r.y * s})
	}
	append(out, end)
}

// ---- Output

@(private = "file")
add_rect :: proc(b: ^Shape_Builder, r: gfx.Rect) {
	x0, y0 := clamp(math.round(r.x), 0, b.cell.x), clamp(math.round(r.y), 0, b.cell.y)
	x1, y1 := clamp(math.round(r.x + r.w), 0, b.cell.x), clamp(math.round(r.y + r.h), 0, b.cell.y)
	// Thin blocks stay visible in tiny cells.
	if x1 == x0 && r.w > 0 do x1 = min(x0 + 1, b.cell.x)
	if y1 == y0 && r.h > 0 do y1 = min(y0 + 1, b.cell.y)
	if x1 > x0 && y1 > y0 do append(&b.rects, gfx.Rect{x0, y0, x1 - x0, y1 - y0})
}

@(private = "file")
Polygon_Builder :: struct {
	points:   [dynamic]gfx.Vec2,
	contours: [dynamic]int,
}

// Adds a polygon, cut at the edges of the cell. With `oriented` all polygons wind the same way, so that overlaps add up.
@(private = "file")
add_polygon :: proc(b: ^Shape_Builder, out: ^Polygon_Builder, polygon: []gfx.Vec2, oriented: bool) {
	current := make([dynamic]gfx.Vec2, context.temp_allocator)
	append(&current, ..polygon)
	for side in 0 ..< 4 {
		next := make([dynamic]gfx.Vec2, context.temp_allocator)
		distance :: proc(p, cell: gfx.Vec2, side: int) -> f32 {
			switch side {
			case 0: return p.x
			case 1: return cell.x - p.x
			case 2: return p.y
			}
			return cell.y - p.y
		}
		for p, i in current {
			q := current[(i + 1) % len(current)]
			dp, dq := distance(p, b.cell, side), distance(q, b.cell, side)
			if dp >= 0 do append(&next, p)
			if (dp < 0) != (dq < 0) do append(&next, p + (q - p) * (dp / (dp - dq)))
		}
		current = next
	}
	if len(current) < 3 do return
	area: f32
	for p, i in current {
		q := current[(i + 1) % len(current)]
		area += p.x * q.y - q.x * p.y
	}
	if oriented && area < 0 do slice.reverse(current[:])
	append(&out.contours, len(out.points))
	append(&out.points, ..current[:])
}

@(private = "file")
finish_polygons :: proc(b: ^Shape_Builder, out: ^Polygon_Builder, background: bool) {
	if len(out.contours) == 0 do return
	append(&b.polygons, Glyph_Polygon{slice.clone(out.points[:], b.allocator), slice.clone(out.contours[:], b.allocator), background})
}

@(private = "file")
polygon_builder :: proc() -> Polygon_Builder {
	return {make([dynamic]gfx.Vec2, context.temp_allocator), make([dynamic]int, context.temp_allocator)}
}

@(private = "file")
fill :: proc(b: ^Shape_Builder, contours: []Contour, background: bool) {
	// Upright rectangles stay sharp as rectangles, unless one of them could be a hole.
	all_rects := !background
	orientation: f32
	for c in contours {
		p := c.points[:]
		if len(p) == 5 && p[4] == p[0] do p = p[:4]
		upright := len(p) == 4 && (p[0].x == p[1].x && p[1].y == p[2].y && p[2].x == p[3].x && p[3].y == p[0].y || p[0].y == p[1].y && p[1].x == p[2].x && p[2].y == p[3].y && p[3].x == p[0].x)
		if !upright {
			all_rects = false
			break
		}
		turn := math.sign((p[1].x - p[0].x) * (p[2].y - p[1].y) - (p[1].y - p[0].y) * (p[2].x - p[1].x))
		if orientation != 0 && turn != orientation do all_rects = false
		orientation = turn
	}
	if all_rects {
		for c in contours {
			low, high := c.points[0], c.points[0]
			for p in c.points do low, high = {min(low.x, p.x), min(low.y, p.y)}, {max(high.x, p.x), max(high.y, p.y)}
			add_rect(b, {low.x, low.y, high.x - low.x, high.y - low.y})
		}
		return
	}
	out := polygon_builder()
	for c in contours do add_polygon(b, &out, c.points[:], false)
	finish_polygons(b, &out, background)
}

// Lines with flat ends and pointed corners, as on a canvas.
@(private = "file")
stroke :: proc(b: ^Shape_Builder, contours: []Contour, width: f32, background, square_ends: bool) {
	out := polygon_builder()
	half := width / 2
	for c in contours {
		points := make([dynamic]gfx.Vec2, context.temp_allocator)
		for p in c.points do if len(points) == 0 || p != points[len(points) - 1] do append(&points, p)
		closed := c.closed
		if closed && len(points) > 1 && points[0] == points[len(points) - 1] do pop(&points)
		if len(points) < 2 do continue
		count := len(points) if closed else len(points) - 1

		upright := !background
		for i in 0 ..< count {
			d := points[(i + 1) % len(points)] - points[i]
			if d.x != 0 && d.y != 0 do upright = false
		}
		for i in 0 ..< count {
			p, q := points[i], points[(i + 1) % len(points)]
			d := q - p
			d /= gfx_length(d)
			has_previous, has_next := closed || i > 0, closed || i + 1 < count
			if upright {
				// Corners overlap, which covers their outer square.
				if has_previous do p -= d * half
				if has_next do q += d * half
				low, high := gfx.Vec2{min(p.x, q.x), min(p.y, q.y)}, gfx.Vec2{max(p.x, q.x), max(p.y, q.y)}
				if d.x == 0 do low.x, high.x = low.x - half, high.x + half
				else do low.y, high.y = low.y - half, high.y + half
				add_rect(b, {low.x, low.y, high.x - low.x, high.y - low.y})
				continue
			}
			if square_ends {
				if !has_previous do p -= d * half
				if !has_next do q += d * half
			}
			n := gfx.Vec2{-d.y, d.x} * half
			add_polygon(b, &out, {p + n, q + n, q - n, p - n}, true)
			if !has_next do continue
			// The corner at q
			next := points[(i + 2) % len(points)] - q
			next /= gfx_length(next)
			m := gfx.Vec2{-next.y, next.x} * half
			cross := d.x * next.y - d.y * next.x
			if abs(cross) < 1e-5 do continue
			if cross > 0 do n, m = -n, -m
			cos_half := math.sqrt(max(0, (1 + d.x * next.x + d.y * next.y) / 2))
			if cos_half > 0.1 { // the miter limit of a canvas is 10
				middle := n + m
				tip := q + middle / gfx_length(middle) * (half / cos_half)
				add_polygon(b, &out, {q, q + n, tip, q + m}, true)
			} else {
				add_polygon(b, &out, {q, q + n, q + m}, true)
			}
		}
	}
	finish_polygons(b, &out, background)
}

@(private = "file")
inside_polygon :: proc(polygon: []gfx.Vec2, p: gfx.Vec2) -> (inside: bool) {
	j := len(polygon) - 1
	for a, i in polygon {
		c := polygon[j]
		if (a.y > p.y) != (c.y > p.y) && p.x < (c.x - a.x) * (p.y - a.y) / (c.y - a.y) + a.x do inside = !inside
		j = i
	}
	return
}
