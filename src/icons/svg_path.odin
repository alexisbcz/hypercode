// Written for Hypercode: SVG path data to flattened contours. https://www.w3.org/TR/SVG2/paths.html
package icons

import "core:math"
import "core:strconv"

// Flattened outlines, the input of gfx.Cmd_Path. `contours` holds the index of each contour's first point, so it starts with 0.
// Contours are implicitly closed; the last point does not repeat the first one.
Outline :: struct {
	points:   [dynamic][2]f32,
	contours: [dynamic]int,
}

outline_init :: proc(o: ^Outline, allocator := context.allocator) {
	o.points = make([dynamic][2]f32, allocator)
	o.contours = make([dynamic]int, allocator)
}

outline_destroy :: proc(o: ^Outline) {
	delete(o.points)
	delete(o.contours)
	o^ = {}
}

// Receives path commands in absolute coordinates and appends points to `out`, as scale * point + offset. Curves deviate from
// their polylines by at most `tolerance`, in output units.
Path_Builder :: struct {
	out:            ^Outline,
	scale:          f32,
	offset:         [2]f32,
	tolerance:      f32,
	current, start: [2]f32, // path units
	open:           bool, // a contour has been started and not closed
	first:          int, // index of the open contour's first point
}

path_builder_create :: proc(out: ^Outline, scale: f32 = 1, offset := [2]f32{}, tolerance: f32 = 0.1) -> Path_Builder {
	return {out = out, scale = scale, offset = offset, tolerance = max(tolerance, 0.001)}
}

@(private = "file")
emit :: proc(b: ^Path_Builder, p: [2]f32) {
	point := p * b.scale + b.offset
	count := len(b.out.points)
	if b.open && count > b.first && b.out.points[count - 1] == point do return
	append(&b.out.points, point)
}

// Drawing after a closed contour starts a new one at the same point.
@(private = "file")
ensure_open :: proc(b: ^Path_Builder) {
	if b.open do return
	b.first = len(b.out.points)
	append(&b.out.contours, b.first)
	b.open = true
	b.start = b.current
	emit(b, b.current)
}

// Ends the current contour. Contours without an area are removed.
path_finish :: proc(b: ^Path_Builder) {
	if !b.open do return
	b.open = false
	points := &b.out.points
	if len(points) > b.first + 1 && points[len(points) - 1] == points[b.first] do pop(points)
	if len(points) - b.first < 3 {
		resize(points, b.first)
		pop(&b.out.contours)
	}
}

path_move_to :: proc(b: ^Path_Builder, p: [2]f32) {
	path_finish(b)
	b.current = p
	b.start = p
}

path_line_to :: proc(b: ^Path_Builder, p: [2]f32) {
	ensure_open(b)
	emit(b, p)
	b.current = p
}

path_close :: proc(b: ^Path_Builder) {
	path_finish(b)
	b.current = b.start
}

// Number of segments by Wang's formula; `deviation` is the largest second difference of the control points.
@(private = "file")
segment_count :: proc(b: ^Path_Builder, factor: f32, deviation: [2]f32) -> int {
	length := math.sqrt(deviation.x * deviation.x + deviation.y * deviation.y) * abs(b.scale)
	return clamp(int(math.ceil(math.sqrt(factor * length / b.tolerance))), 1, 256)
}

path_quad_to :: proc(b: ^Path_Builder, c, p: [2]f32) {
	ensure_open(b)
	from := b.current
	n := segment_count(b, 0.25, from - 2 * c + p)
	for i in 1 ..< n {
		t := f32(i) / f32(n)
		u := 1 - t
		emit(b, u * u * from + 2 * u * t * c + t * t * p)
	}
	emit(b, p)
	b.current = p
}

path_cubic_to :: proc(b: ^Path_Builder, c1, c2, p: [2]f32) {
	ensure_open(b)
	from := b.current
	d1, d2 := from - 2 * c1 + c2, c1 - 2 * c2 + p
	n := segment_count(b, 0.75, {max(abs(d1.x), abs(d2.x)), max(abs(d1.y), abs(d2.y))})
	for i in 1 ..< n {
		t := f32(i) / f32(n)
		u := 1 - t
		emit(b, u * u * u * from + 3 * u * u * t * c1 + 3 * u * t * t * c2 + t * t * t * p)
	}
	emit(b, p)
	b.current = p
}

// `rotation` is in degrees. SVG implementation notes, B.2.4 and B.2.5.
path_arc_to :: proc(b: ^Path_Builder, radii: [2]f32, rotation: f32, large_arc, sweep: bool, p: [2]f32) {
	from := b.current
	if from == p do return
	rx, ry := f64(abs(radii.x)), f64(abs(radii.y))
	if rx == 0 || ry == 0 {
		path_line_to(b, p)
		return
	}
	ensure_open(b)
	sin_phi, cos_phi := math.sincos(math.to_radians(f64(rotation)))
	hx, hy := f64(from.x - p.x) / 2, f64(from.y - p.y) / 2
	x1, y1 := cos_phi * hx + sin_phi * hy, cos_phi * hy - sin_phi * hx
	if lambda := x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry); lambda > 1 {
		rx *= math.sqrt(lambda)
		ry *= math.sqrt(lambda)
	}
	denominator := rx * rx * y1 * y1 + ry * ry * x1 * x1
	k := math.sqrt(max(0, rx * rx * ry * ry / denominator - 1))
	if large_arc == sweep do k = -k
	cx1, cy1 := k * rx * y1 / ry, -k * ry * x1 / rx
	cx := cos_phi * cx1 - sin_phi * cy1 + f64(from.x + p.x) / 2
	cy := sin_phi * cx1 + cos_phi * cy1 + f64(from.y + p.y) / 2
	start := math.atan2((y1 - cy1) / ry, (x1 - cx1) / rx)
	delta := math.atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx) - start
	if sweep && delta < 0 do delta += math.TAU
	if !sweep && delta > 0 do delta -= math.TAU

	// A chord over the angle a deviates from its circle by r * (1 - cos(a / 2)).
	radius := max(rx, ry) * f64(abs(b.scale))
	step := 2 * math.acos(clamp(1 - f64(b.tolerance) / max(radius, 1e-9), 0, 0.9999))
	n := clamp(int(math.ceil(abs(delta) / step)), 1, 256)
	for i in 1 ..< n {
		sin_t, cos_t := math.sincos(start + delta * f64(i) / f64(n))
		emit(b, {f32(cx + cos_phi * rx * cos_t - sin_phi * ry * sin_t), f32(cy + sin_phi * rx * cos_t + cos_phi * ry * sin_t)})
	}
	emit(b, p)
	b.current = p
}

// ---------------------------------------------------------------------------------------------------------------------
// Path data

@(private = "file")
Reader :: struct {
	text: string,
	pos:  int,
}

@(private = "file")
skip_separators :: proc(r: ^Reader) {
	for r.pos < len(r.text) do switch r.text[r.pos] {
	case ' ', '\t', '\r', '\n', '\f', ',': r.pos += 1
	case: return
	}
}

@(private = "file")
read_number :: proc(r: ^Reader) -> (value: f32, ok: bool) {
	skip_separators(r)
	s := r.text
	start := r.pos
	i := start
	digits :: proc(s: string, i: ^int) -> int {
		from := i^
		for i^ < len(s) && s[i^] >= '0' && s[i^] <= '9' do i^ += 1
		return i^ - from
	}
	if i < len(s) && (s[i] == '+' || s[i] == '-') do i += 1
	count := digits(s, &i)
	if i < len(s) && s[i] == '.' {
		i += 1
		count += digits(s, &i)
	}
	if count == 0 do return
	if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
		j := i + 1
		if j < len(s) && (s[j] == '+' || s[j] == '-') do j += 1
		if digits(s, &j) > 0 do i = j
	}
	number := strconv.parse_f64(s[start:i]) or_return
	r.pos = i
	return f32(number), true
}

@(private = "file")
read_point :: proc(r: ^Reader) -> (p: [2]f32, ok: bool) {
	p.x = read_number(r) or_return
	p.y = read_number(r) or_return
	return p, true
}

// Arc flags may be written without a separator: "a1 1 0 01.5.5".
@(private = "file")
read_flag :: proc(r: ^Reader) -> (value: bool, ok: bool) {
	skip_separators(r)
	if r.pos >= len(r.text) || r.text[r.pos] != '0' && r.text[r.pos] != '1' do return
	value = r.text[r.pos] == '1'
	r.pos += 1
	return value, true
}

// Appends the outline of the `d` attribute of an SVG path. On a syntax error, everything before it is kept, as browsers do, and
// the result is false.
svg_path_flatten :: proc(b: ^Path_Builder, d: string) -> bool {
	defer path_finish(b)
	r := Reader{text = d}
	command: u8
	last_kind: u8
	last_control: [2]f32
	for {
		skip_separators(&r)
		if r.pos >= len(d) do return true
		c := d[r.pos]
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' {
			if command == 0 && c != 'm' && c != 'M' do return false
			command = c
			r.pos += 1
		} else if command == 0 || command == 'z' || command == 'Z' {
			return false
		}
		kind := command & ~u8(0x20)
		origin := b.current if command & 0x20 != 0 else [2]f32{}
		control := b.current
		switch kind {
		case 'M':
			path_move_to(b, origin + (read_point(&r) or_return))
			command = command - 'M' + 'L' // further pairs are lines
		case 'L':
			path_line_to(b, origin + (read_point(&r) or_return))
		case 'H':
			x := read_number(&r) or_return
			path_line_to(b, {origin.x + x, b.current.y})
		case 'V':
			y := read_number(&r) or_return
			path_line_to(b, {b.current.x, origin.y + y})
		case 'C', 'S':
			c1 := 2 * b.current - last_control if last_kind == 'C' else b.current
			if kind == 'C' do c1 = origin + (read_point(&r) or_return)
			control = origin + (read_point(&r) or_return)
			path_cubic_to(b, c1, control, origin + (read_point(&r) or_return))
			kind = 'C'
		case 'Q', 'T':
			control = 2 * b.current - last_control if last_kind == 'Q' else b.current
			if kind == 'Q' do control = origin + (read_point(&r) or_return)
			path_quad_to(b, control, origin + (read_point(&r) or_return))
			kind = 'Q'
		case 'A':
			radii := read_point(&r) or_return
			rotation := read_number(&r) or_return
			large_arc := read_flag(&r) or_return
			sweep := read_flag(&r) or_return
			path_arc_to(b, radii, rotation, large_arc, sweep, origin + (read_point(&r) or_return))
		case 'Z':
			path_close(b)
		case:
			return false
		}
		last_kind = kind
		last_control = control
	}
}
