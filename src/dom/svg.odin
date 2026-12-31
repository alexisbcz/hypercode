// Vector images: the static subset of SVG that icons use. Shapes are flattened to polygons once per size.
package dom

import "core:math"
import "core:slice"
import "core:strings"
import "hc:gfx"

@(private = "file")
Shape :: struct {
	node:     ^Node,
	uses:     []^Node, // <use> elements that brought it in, outermost first
	fill, stroke: gfx.Cmd_Path, // colors are set when painting
	width:    f64, // stroke width the outline was built with
}
@(private)
Svg_Cache :: struct {
	w, h:     f64,
	shapes:   [dynamic]Shape,
	owner:    ^Document,
}

@(private = "file")
cache_clear :: proc(c: ^Svg_Cache) {
	a := c.owner.allocator
	for s in c.shapes {
		delete(s.uses, a)
		delete(s.fill.points, a)
		delete(s.fill.contours, a)
		delete(s.stroke.points, a)
		delete(s.stroke.contours, a)
	}
	clear(&c.shapes)
}

@(private)
svg_free :: proc(c: ^Svg_Cache) {
	cache_clear(c)
	delete(c.shapes)
	free(c, c.owner.allocator)
}

// Something inside an SVG tree changed: forget its outlines.
@(private)
svg_changed :: proc(n: ^Node) {
	for p := n; p != nil; p = p.parent {
		if p.rare != nil && p.rare.svg != nil do p.rare.svg.w = -1
		if atom_string(p.tag) == "svg" && (p.parent == nil || .Svg not_in p.parent.flags) {
			mark_paint(p)
			break
		}
	}
}

@(private = "file")
attr :: proc(n: ^Node, name: string) -> string {return get_attribute(n, name)}

@(private = "file")
number_list :: proc(s: string, out: ^[dynamic]f64) {
	i := 0
	for {
		v, ok := next_number(s, &i)
		if !ok do return
		append(out, v)
	}
}

// Numbers of path data: "1-2.5.5e1" is 1, -2.5, 0.5e1.
@(private = "file")
next_number :: proc(s: string, i: ^int) -> (v: f64, ok: bool) {
	for i^ < len(s) && (s[i^] == ' ' || s[i^] == ',' || s[i^] == '\n' || s[i^] == '\t' || s[i^] == '\r') do i^ += 1
	a := i^
	j := a
	if j < len(s) && (s[j] == '+' || s[j] == '-') do j += 1
	digits, dot := 0, false
	for j < len(s) {
		if s[j] >= '0' && s[j] <= '9' do digits += 1
		else if s[j] == '.' && !dot do dot = true
		else do break
		j += 1
	}
	if digits == 0 do return
	if j < len(s) && (s[j] == 'e' || s[j] == 'E') {
		k := j + 1
		if k < len(s) && (s[k] == '+' || s[k] == '-') do k += 1
		if k < len(s) && s[k] >= '0' && s[k] <= '9' {
			for k < len(s) && s[k] >= '0' && s[k] <= '9' do k += 1
			j = k
		}
	}
	i^ = j
	return css_parse_number(s[a:j]), true
}

@(private = "file")
view_box :: proc(n: ^Node) -> (b: Box, ok: bool) {
	v := attr(n, "viewBox")
	if v == "" do return
	l := make([dynamic]f64, 0, 4, context.temp_allocator)
	number_list(v, &l)
	if len(l) < 4 || l[2] <= 0 || l[3] <= 0 do return
	return {l[0], l[1], l[2], l[3]}, true
}

@(private = "file")
length_attr :: proc(n: ^Node, name: string, basis, fallback: f64) -> f64 {
	v := attr(n, name)
	if v == "" do return fallback
	x := css_parse_number(v)
	return strings.has_suffix(v, "%") ? x / 100 * basis : x
}

@(private)
svg_natural_size :: proc(n: ^Node) -> (w, h: f64) {
	wa, ha := attr(n, "width"), attr(n, "height")
	fixed :: proc(s: string) -> bool {return s != "" && !strings.has_suffix(s, "%") && s != "auto"}
	if fixed(wa) do w = css_parse_number(wa) * (strings.has_suffix(wa, "em") ? 16 : 1)
	if fixed(ha) do h = css_parse_number(ha) * (strings.has_suffix(ha, "em") ? 16 : 1)
	b, ok := view_box(n)
	if ok {
		if w == 0 && h == 0 {
			// Only a ratio: like browsers, 300 wide unless CSS sizes it.
			return n.style != nil ? 300 : b.w, n.style != nil ? 300 * b.h / b.w : b.h
		}
		if w == 0 do w = h * b.w / b.h
		if h == 0 do h = w * b.h / b.w
		return
	}
	return w == 0 ? 300 : w, h == 0 ? 150 : h
}

// Matrix of the transform attribute.
@(private = "file")
parse_transform_attr :: proc(s: string) -> Matrix {
	m := IDENTITY
	rest := s
	for {
		open := strings.index_byte(rest, '(')
		if open < 0 do return m
		close := strings.index_byte(rest, ')')
		if close < open do return m
		name := strings.trim(rest[:open], " ,\n\t")
		v := make([dynamic]f64, 0, 6, context.temp_allocator)
		number_list(rest[open + 1:close], &v)
		rest = rest[close + 1:]
		get :: proc(v: []f64, i: int, d := 0.0) -> f64 {return i < len(v) ? v[i] : d}
		switch name {
		case "translate": m = matrix_mul(m, {1, 0, 0, 1, get(v[:], 0), get(v[:], 1)})
		case "scale": m = matrix_mul(m, {get(v[:], 0, 1), 0, 0, get(v[:], 1, get(v[:], 0, 1)), 0, 0})
		case "rotate":
			a := get(v[:], 0) * math.RAD_PER_DEG
			c, n := math.cos(a), math.sin(a)
			x, y := get(v[:], 1), get(v[:], 2)
			m = matrix_mul(m, {1, 0, 0, 1, x, y})
			m = matrix_mul(m, {c, n, -n, c, 0, 0})
			m = matrix_mul(m, {1, 0, 0, 1, -x, -y})
		case "skewX": m = matrix_mul(m, {1, 0, math.tan(get(v[:], 0) * math.RAD_PER_DEG), 1, 0, 0})
		case "skewY": m = matrix_mul(m, {1, math.tan(get(v[:], 0) * math.RAD_PER_DEG), 0, 1, 0, 0})
		case "matrix": if len(v) >= 6 do m = matrix_mul(m, {v[0], v[1], v[2], v[3], v[4], v[5]})
		}
	}
}

// ---- outlines ----

@(private = "file")
Contour :: struct { points: [dynamic][2]f64, closed: bool }
@(private = "file")
Outline :: struct {
	list:  [dynamic]Contour,
	m:     Matrix,
	x, y:  f64, // current point in user space
	sx, sy: f64, // start of the subpath
}

@(private = "file")
move_to :: proc(o: ^Outline, x, y: f64) {
	o.x, o.y, o.sx, o.sy = x, y, x, y
	c: Contour
	c.points.allocator = context.temp_allocator
	px_, py := matrix_apply(o.m, x, y)
	append(&c.points, [2]f64{px_, py})
	append(&o.list, c)
}
@(private = "file")
line_to :: proc(o: ^Outline, x, y: f64) {
	if len(o.list) == 0 || o.list[len(o.list) - 1].closed do move_to(o, o.x, o.y)
	c := &o.list[len(o.list) - 1]
	px_, py := matrix_apply(o.m, x, y)
	if last := c.points[len(c.points) - 1]; last != {px_, py} do append(&c.points, [2]f64{px_, py})
	o.x, o.y = x, y
}
@(private = "file")
close_path :: proc(o: ^Outline) {
	if len(o.list) == 0 do return
	o.list[len(o.list) - 1].closed = true
	o.x, o.y = o.sx, o.sy
}
@(private = "file")
cubic_to :: proc(o: ^Outline, x1, y1, x2, y2, x, y: f64) {
	x0, y0 := o.x, o.y
	// Segment count from the size of the second differences in output pixels.
	k := math.sqrt(abs(o.m[0] * o.m[3] - o.m[1] * o.m[2]))
	d := max(math.hypot(x0 - 2 * x1 + x2, y0 - 2 * y1 + y2), math.hypot(x1 - 2 * x2 + x, y1 - 2 * y2 + y)) * k
	n := clamp(int(math.ceil(math.sqrt(d * 6))), 1, 64)
	for i in 1 ..= n {
		t := f64(i) / f64(n)
		u := 1 - t
		a, b, c, e := u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t
		line_to(o, a * x0 + b * x1 + c * x2 + e * x, a * y0 + b * y1 + c * y2 + e * y)
	}
	o.x, o.y = x, y
}
@(private = "file")
arc_to :: proc(o: ^Outline, rx_, ry_, rotation: f64, large, sweep: bool, x, y: f64) {
	x0, y0 := o.x, o.y
	rx, ry := abs(rx_), abs(ry_)
	if rx == 0 || ry == 0 || x0 == x && y0 == y {
		line_to(o, x, y)
		return
	}
	phi := rotation * math.RAD_PER_DEG
	c, s := math.cos(phi), math.sin(phi)
	dx, dy := (x0 - x) / 2, (y0 - y) / 2
	x1, y1 := c * dx + s * dy, -s * dx + c * dy
	l := x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry)
	if l > 1 {
		rx *= math.sqrt(l)
		ry *= math.sqrt(l)
	}
	num := rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
	k := math.sqrt(max(0, num / (rx * rx * y1 * y1 + ry * ry * x1 * x1)))
	if large == sweep do k = -k
	cx1, cy1 := k * rx * y1 / ry, -k * ry * x1 / rx
	cx, cy := c * cx1 - s * cy1 + (x0 + x) / 2, s * cx1 + c * cy1 + (y0 + y) / 2
	a0 := math.atan2((y1 - cy1) / ry, (x1 - cx1) / rx)
	a1 := math.atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx)
	da := a1 - a0
	if sweep && da < 0 do da += math.TAU
	if !sweep && da > 0 do da -= math.TAU
	scale := math.sqrt(abs(o.m[0] * o.m[3] - o.m[1] * o.m[2]))
	n := clamp(int(math.ceil(abs(da) * math.sqrt(max(rx, ry) * scale + 1) * 1.6)), 2, 96)
	for i in 1 ..= n {
		a := a0 + da * f64(i) / f64(n)
		ex, ey := rx * math.cos(a), ry * math.sin(a)
		if i == n do line_to(o, x, y)
		else do line_to(o, cx + c * ex - s * ey, cy + s * ex + c * ey)
	}
}

@(private = "file")
path_data :: proc(o: ^Outline, d: string) {
	i := 0
	cmd: u8
	lx, ly: f64 // last control point
	prev: u8
	num :: proc(s: string, i: ^int, bad: ^bool) -> f64 {
		v, ok := next_number(s, i)
		if !ok do bad^ = true
		return v
	}
	flag :: proc(s: string, i: ^int, bad: ^bool) -> bool {
		for i^ < len(s) && (s[i^] == ' ' || s[i^] == ',' || s[i^] == '\n' || s[i^] == '\t') do i^ += 1
		if i^ >= len(s) || s[i^] != '0' && s[i^] != '1' {
			bad^ = true
			return false
		}
		i^ += 1
		return s[i^ - 1] == '1'
	}
	bad := false
	for !bad {
		for i < len(d) && (d[i] == ' ' || d[i] == ',' || d[i] == '\n' || d[i] == '\t' || d[i] == '\r') do i += 1
		if i >= len(d) do return
		c := d[i]
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' {
			cmd = c
			i += 1
		} else if cmd == 'm' do cmd = 'l'
		else if cmd == 'M' do cmd = 'L'
		else if cmd == 0 || cmd == 'z' || cmd == 'Z' do return
		rel := cmd >= 'a'
		bx, by := rel ? o.x : 0, rel ? o.y : 0
		up := cmd & ~u8(32)
		switch up {
		case 'M', 'L':
			x := bx + num(d, &i, &bad)
			y := by + num(d, &i, &bad)
			if bad do return
			if up == 'M' do move_to(o, x, y)
			else do line_to(o, x, y)
		case 'H':
			x := bx + num(d, &i, &bad)
			if !bad do line_to(o, x, o.y)
		case 'V':
			y := by + num(d, &i, &bad)
			if !bad do line_to(o, o.x, y)
		case 'C', 'S':
			x1, y1 := o.x, o.y
			if up == 'C' {
				x1 = bx + num(d, &i, &bad)
				y1 = by + num(d, &i, &bad)
			} else if prev == 'C' || prev == 'S' do x1, y1 = 2 * o.x - lx, 2 * o.y - ly
			x2 := bx + num(d, &i, &bad)
			y2 := by + num(d, &i, &bad)
			x := bx + num(d, &i, &bad)
			y := by + num(d, &i, &bad)
			if bad do return
			cubic_to(o, x1, y1, x2, y2, x, y)
			lx, ly = x2, y2
		case 'Q', 'T':
			x1, y1 := o.x, o.y
			if up == 'Q' {
				x1 = bx + num(d, &i, &bad)
				y1 = by + num(d, &i, &bad)
			} else if prev == 'Q' || prev == 'T' do x1, y1 = 2 * o.x - lx, 2 * o.y - ly
			x := bx + num(d, &i, &bad)
			y := by + num(d, &i, &bad)
			if bad do return
			x0, y0 := o.x, o.y
			cubic_to(o, x0 + (x1 - x0) * 2 / 3, y0 + (y1 - y0) * 2 / 3, x + (x1 - x) * 2 / 3, y + (y1 - y) * 2 / 3, x, y)
			lx, ly = x1, y1
		case 'A':
			rx := num(d, &i, &bad)
			ry := num(d, &i, &bad)
			rot := num(d, &i, &bad)
			large := flag(d, &i, &bad)
			sweep := flag(d, &i, &bad)
			x := bx + num(d, &i, &bad)
			y := by + num(d, &i, &bad)
			if bad do return
			arc_to(o, rx, ry, rot, large, sweep, x, y)
		case 'Z': close_path(o)
		case: return
		}
		prev = up
	}
}

@(private = "file")
shape_outline :: proc(o: ^Outline, n: ^Node, vw, vh: f64) -> bool {
	switch atom_string(n.tag) {
	case "path": path_data(o, attr(n, "d"))
	case "rect":
		x, y := length_attr(n, "x", vw, 0), length_attr(n, "y", vh, 0)
		w, h := length_attr(n, "width", vw, 0), length_attr(n, "height", vh, 0)
		if w <= 0 || h <= 0 do return false
		rx, ry := length_attr(n, "rx", vw, -1), length_attr(n, "ry", vh, -1)
		if rx < 0 do rx = max(ry, 0)
		if ry < 0 do ry = rx
		rx, ry = min(rx, w / 2), min(ry, h / 2)
		move_to(o, x + rx, y)
		line_to(o, x + w - rx, y)
		if rx > 0 do arc_to(o, rx, ry, 0, false, true, x + w, y + ry)
		line_to(o, x + w, y + h - ry)
		if rx > 0 do arc_to(o, rx, ry, 0, false, true, x + w - rx, y + h)
		line_to(o, x + rx, y + h)
		if rx > 0 do arc_to(o, rx, ry, 0, false, true, x, y + h - ry)
		line_to(o, x, y + ry)
		if rx > 0 do arc_to(o, rx, ry, 0, false, true, x + rx, y)
		close_path(o)
	case "circle", "ellipse":
		cx, cy := length_attr(n, "cx", vw, 0), length_attr(n, "cy", vh, 0)
		r := length_attr(n, "r", vw, 0)
		rx, ry := length_attr(n, "rx", vw, r), length_attr(n, "ry", vh, r)
		if rx <= 0 || ry <= 0 do return false
		move_to(o, cx + rx, cy)
		arc_to(o, rx, ry, 0, false, true, cx - rx, cy)
		arc_to(o, rx, ry, 0, false, true, cx + rx, cy)
		close_path(o)
	case "line":
		move_to(o, length_attr(n, "x1", vw, 0), length_attr(n, "y1", vh, 0))
		line_to(o, length_attr(n, "x2", vw, 0), length_attr(n, "y2", vh, 0))
	case "polyline", "polygon":
		v := make([dynamic]f64, 0, 16, context.temp_allocator)
		number_list(attr(n, "points"), &v)
		for i := 0; i + 1 < len(v); i += 2 {
			if i == 0 do move_to(o, v[0], v[1])
			else do line_to(o, v[i], v[i + 1])
		}
		if atom_string(n.tag) == "polygon" do close_path(o)
	case: return false
	}
	return true
}

@(private = "file")
Polygons :: struct { points: [dynamic]gfx.Vec2, starts: [dynamic]int }

// Adds a polygon with positive orientation, so that overlapping stroke pieces unite under the nonzero rule.
@(private = "file")
add_polygon :: proc(out: ^Polygons, pts: [][2]f64) {
	area := 0.0
	for p, i in pts {
		q := pts[(i + 1) % len(pts)]
		area += p[0] * q[1] - q[0] * p[1]
	}
	append(&out.starts, len(out.points))
	if area >= 0 do for p in pts do append(&out.points, gfx.Vec2{f32(p[0]), f32(p[1])})
	else do #reverse for p in pts do append(&out.points, gfx.Vec2{f32(p[0]), f32(p[1])})
}

@(private = "file")
stroke_outline :: proc(o: ^Outline, width: f64, cap, join: string, miter: f64, out: ^Polygons) {
	hw := width / 2
	disc :: proc(out: ^Polygons, c: [2]f64, r: f64) {
		n := clamp(int(math.ceil(math.sqrt(r) * 6)), 8, 48)
		pts := make([][2]f64, n, context.temp_allocator)
		for i in 0 ..< n {
			a := math.TAU * f64(i) / f64(n)
			pts[i] = {c[0] + r * math.cos(a), c[1] + r * math.sin(a)}
		}
		add_polygon(out, pts)
	}
	dir :: proc(a, b: [2]f64) -> [2]f64 {
		d := b - a
		l := math.hypot(d[0], d[1])
		return l > 0 ? d / l : {}
	}
	for c in o.list {
		p := c.points[:]
		if c.closed && len(p) > 1 && p[0] == p[len(p) - 1] do p = p[:len(p) - 1]
		n := len(p)
		if n == 1 {
			if cap == "round" do disc(out, p[0], hw)
			else if cap == "square" do add_polygon(out, {{p[0][0] - hw, p[0][1] - hw}, {p[0][0] + hw, p[0][1] - hw}, {p[0][0] + hw, p[0][1] + hw}, {p[0][0] - hw, p[0][1] + hw}})
			continue
		}
		segs := c.closed ? n : n - 1
		for i in 0 ..< segs {
			a, b := p[i], p[(i + 1) % n]
			d := dir(a, b)
			if !c.closed && cap == "square" {
				if i == 0 do a -= d * hw
				if i == segs - 1 do b += d * hw
			}
			q := [2]f64{-d[1], d[0]} * hw
			add_polygon(out, {a + q, b + q, b - q, a - q})
		}
		first, last := c.closed ? 0 : 1, c.closed ? n : n - 1
		for i in first ..< last {
			at := p[i]
			d0, d1 := dir(p[(i + n - 1) % n], at), dir(at, p[(i + 1) % n])
			cross := d0[0] * d1[1] - d0[1] * d1[0]
			dot := d0[0] * d1[0] + d0[1] * d1[1]
			if abs(cross) < 1e-6 && dot > 0 do continue
			if join == "round" || dot > 0.985 {
				// Flattened curves always get round joins; they are invisible there and never spike.
				if hw > 0.3 do disc(out, at, hw)
				continue
			}
			side := cross > 0 ? -1.0 : 1.0
			n0 := [2]f64{-d0[1], d0[0]} * hw * side
			n1 := [2]f64{-d1[1], d1[0]} * hw * side
			// 1 / sin(theta / 2) is the miter ratio.
			half := math.sqrt(max(0, (1 + dot) / 2))
			if join != "bevel" && half > 1e-3 && 1 / half <= miter {
				mid := n0 + n1
				l := math.hypot(mid[0], mid[1])
				if l > 0 {
					add_polygon(out, {at, at + n0, at + mid / l * hw / half, at + n1})
					continue
				}
			}
			add_polygon(out, {at, at + n0, at + n1})
		}
		if !c.closed && cap == "round" {
			disc(out, p[0], hw)
			disc(out, p[n - 1], hw)
		}
	}
}

// ---- attributes with inheritance ----

// Value of a presentation attribute: from the computed style when the element is rendered in place, else from the
// attributes and inline style of the element and its ancestors, ending at the <use> elements.
@(private = "file")
inherited_attr :: proc(sh: ^Shape, name: string, prop: Prop) -> string {
	look :: proc(n: ^Node, name: string, prop: Prop) -> string {
		for d in n.inline do if prop != .None && d.prop == prop do return css_tokens_to_string(d.tokens)
		return attr(n, name)
	}
	for n := sh.node; n != nil && n.kind == .Element; n = n.parent {
		if v := look(n, name, prop); v != "" && v != "inherit" do return v
		if atom_string(n.tag) == "symbol" do break
	}
	#reverse for u in sh.uses do for n := u; n != nil && (.Svg in n.flags); n = n.parent {
		if v := look(n, name, prop); v != "" && v != "inherit" do return v
	}
	return ""
}

@(private = "file")
styled :: proc(sh: ^Shape) -> bool {return len(sh.uses) == 0 && sh.node.style != nil && sh.node.style.id != 0}

@(private = "file")
shape_paint :: proc(sh: ^Shape, stroke: bool, current: Color) -> (c: Color, ok: bool) {
	opacity: f64 = 1
	if styled(sh) {
		s := sh.node.style
		sp := stroke ? s.stroke : s.fill
		opacity = f64(stroke ? s.stroke_opacity : s.fill_opacity)
		for n := sh.node; n != nil && (.Svg in n.flags) && atom_string(n.tag) != "svg"; n = n.parent do if n.style != nil do opacity *= f64(n.style.opacity)
		switch sp.kind {
		case .None: return
		case .Color: c = sp.color
		case .Current: c = s.color
		}
	} else {
		v := inherited_attr(sh, stroke ? "stroke" : "fill", stroke ? .Stroke : .Fill)
		if v == "" && len(sh.uses) > 0 {
			// The CSS properties of the outer <svg> reach the shapes through <use>.
			for n := sh.uses[0]; n != nil; n = n.parent do if n.style != nil {
				sp := stroke ? n.style.stroke : n.style.fill
				switch sp.kind {
				case .None: v = "none"
				case .Color: v = color_to_string(sp.color)
				case .Current: v = "currentColor"
				}
				break
			}
		}
		if v == "" do v = stroke ? "none" : "black"
		if v == "none" || v == "transparent" do return
		if strings.equal_fold(v, "currentColor") do c = current
		else if strings.has_prefix(v, "url(") {
			c, ok = gradient_color(sh.node, v)
			if !ok do return
		} else {
			c, ok = color_parse(v)
			if !ok do return {}, false
		}
		if a := inherited_attr(sh, stroke ? "stroke-opacity" : "fill-opacity", stroke ? .Stroke_Opacity : .Fill_Opacity); a != "" do opacity *= css_parse_number(a)
		for n := sh.node; n != nil && n.kind == .Element; n = n.parent do if a := attr(n, "opacity"); a != "" do opacity *= css_parse_number(a)
	}
	c.a *= f32(clamp(opacity, 0, 1))
	return c, c.a > 0
}

@(private = "file")
find_by_id :: proc(n: ^Node, url: string) -> ^Node {
	hash := strings.index_byte(url, '#')
	if hash < 0 do return nil
	id := strings.trim(url[hash + 1:], "\"') ")
	root := root_node(n)
	if e := get_element_by_id(root, id); e != nil do return e
	if n.doc.root != root do if e := get_element_by_id(n.doc.root, id); e != nil do return e
	return nil
}

// A gradient paint server is reduced to the average of its stops (docs/gaps/dom.md).
@(private = "file")
gradient_color :: proc(n: ^Node, url: string) -> (c: Color, ok: bool) {
	g := find_by_id(n, url)
	if g == nil do return
	count: f32
	for s := first_element(g); s != nil; s = next_element(s) do if atom_string(s.tag) == "stop" {
		v := attr(s, "stop-color")
		if v == "" do v = "black"
		k := color_parse(v) or_continue
		if a := attr(s, "stop-opacity"); a != "" do k.a *= f32(css_parse_number(a))
		c += k
		count += 1
	}
	if count == 0 do return
	return c / count, true
}

// ---- building ----

@(private = "file")
Builder :: struct { cache: ^Svg_Cache, vw, vh: f64, uses: [dynamic]^Node }

@(private = "file")
hidden_tag :: proc(tag: string) -> bool {
	switch tag {
	case "defs", "symbol", "clipPath", "mask", "title", "desc", "linearGradient", "radialGradient", "style", "metadata", "pattern", "marker", "filter": return true
	}
	return false
}

@(private = "file")
build :: proc(b: ^Builder, n: ^Node, m: Matrix) {
	for c := n.first; c != nil; c = c.next do if c.kind == .Element do build_one(b, c, m)
}

@(private = "file")
build_one :: proc(b: ^Builder, n: ^Node, outer: Matrix) {
	tag := atom_string(n.tag)
	if hidden_tag(tag) || attr(n, "display") == "none" || attr(n, "visibility") == "hidden" do return
	if len(b.uses) == 0 && n.style != nil && n.style.display == .None do return
	m := outer
	if t := attr(n, "transform"); t != "" do m = matrix_mul(m, parse_transform_attr(t))
	switch tag {
	case "g", "a", "switch": build(b, n, m)
	case "svg":
		x, y := length_attr(n, "x", b.vw, 0), length_attr(n, "y", b.vh, 0)
		w, h := length_attr(n, "width", b.vw, b.vw), length_attr(n, "height", b.vh, b.vh)
		build(b, n, matrix_mul(m, fit_matrix(n, {x, y, w, h})))
	case "use":
		if len(b.uses) > 8 do return
		href := attr(n, "href")
		if href == "" do href = attr(n, "xlink:href")
		target := find_by_id(n, href)
		if target == nil do return
		x, y := length_attr(n, "x", b.vw, 0), length_attr(n, "y", b.vh, 0)
		append(&b.uses, n)
		t := atom_string(target.tag)
		if t == "symbol" || t == "svg" {
			w, h := length_attr(n, "width", b.vw, b.vw), length_attr(n, "height", b.vh, b.vh)
			build(b, target, matrix_mul(m, fit_matrix(target, {x, y, w, h})))
		} else do build_one(b, target, matrix_mul(m, {1, 0, 0, 1, x, y}))
		pop(&b.uses)
	case:
		o := Outline{m = m}
		o.list.allocator = context.temp_allocator
		if !shape_outline(&o, n, b.vw, b.vh) || len(o.list) == 0 do return
		a := b.cache.owner.allocator
		sh := Shape{node = n, uses = slice.clone(b.uses[:], a)}
		points := make([dynamic]gfx.Vec2, 0, 64, a)
		starts := make([dynamic]int, 0, 4, a)
		for c in o.list do if len(c.points) > 2 {
			append(&starts, len(points))
			for q in c.points do append(&points, gfx.Vec2{f32(q[0]), f32(q[1])})
		}
		shrink(&points)
		shrink(&starts)
		sh.fill.points, sh.fill.contours = points[:], starts[:]
		sh.fill.even_odd = inherited_attr(&sh, "fill-rule", .Fill_Rule) == "evenodd" || styled(&sh) && bool(n.style.fill_even_odd)
		if _, has := shape_paint(&sh, true, {0, 0, 0, 1}); has {
			width := styled(&sh) ? f64(n.style.stroke_width) : 1
			if !styled(&sh) do if v := inherited_attr(&sh, "stroke-width", .Stroke_Width); v != "" do width = css_parse_number(v)
			sh.width = width
			scale := math.sqrt(abs(m[0] * m[3] - m[1] * m[2]))
			if attr(n, "vector-effect") == "non-scaling-stroke" do scale = 1
			poly: Polygons
			poly.points.allocator, poly.starts.allocator = a, a
			limit := inherited_attr(&sh, "stroke-miterlimit", .None)
			stroke_outline(&o, width * scale, inherited_attr(&sh, "stroke-linecap", .None), inherited_attr(&sh, "stroke-linejoin", .None), limit == "" ? 4 : css_parse_number(limit), &poly)
			shrink(&poly.points)
			shrink(&poly.starts)
			sh.stroke.points, sh.stroke.contours = poly.points[:], poly.starts[:]
		}
		append(&b.cache.shapes, sh)
	}
}

// viewBox to box, honoring preserveAspectRatio.
@(private = "file")
fit_matrix :: proc(n: ^Node, box: Box) -> Matrix {
	v, ok := view_box(n)
	if !ok do return {1, 0, 0, 1, box.x, box.y}
	sx, sy := box.w / v.w, box.h / v.h
	par := attr(n, "preserveAspectRatio")
	if strings.has_prefix(par, "none") do return {sx, 0, 0, sy, box.x - v.x * sx, box.y - v.y * sy}
	k := strings.has_suffix(par, "slice") ? max(sx, sy) : min(sx, sy)
	fx, fy := 0.5, 0.5
	if strings.contains(par, "xMin") do fx = 0
	else if strings.contains(par, "xMax") do fx = 1
	if strings.contains(par, "YMin") do fy = 0
	else if strings.contains(par, "YMax") do fy = 1
	return {k, 0, 0, k, box.x + (box.w - v.w * k) * fx - v.x * k, box.y + (box.h - v.h * k) * fy - v.y * k}
}

// Paints the image in `box`. With `mask` all shapes take `color`; otherwise it is only used for currentColor.
@(private)
svg_paint :: proc(p: ^Painter, n: ^Node, box: Box, color: Color, mask: bool) {
	if box.w <= 0 || box.h <= 0 do return
	r := rare_get(n)
	if r.svg == nil {
		r.svg = new(Svg_Cache, n.doc.allocator)
		r.svg.owner = n.doc
		r.svg.shapes.allocator = n.doc.allocator
		r.svg.w = -1
	}
	c := r.svg
	// CSS may switch strokes on or change their width without touching the tree.
	for &s in c.shapes do if styled(&s) && (f64(s.node.style.stroke_width) != s.width && len(s.stroke.points) > 0 || len(s.stroke.points) == 0 && s.node.style.stroke.kind != .None) {
		c.w = -1
		break
	}
	if c.w != box.w || c.h != box.h {
		cache_clear(c)
		c.w, c.h = box.w, box.h
		b := Builder{cache = c, vw = box.w, vh = box.h}
		b.uses.allocator = context.temp_allocator
		if v, ok := view_box(n); ok do b.vw, b.vh = v.w, v.h
		build(&b, n, fit_matrix(n, {0, 0, box.w, box.h}))
	}
	if len(c.shapes) == 0 do return
	append(p.out, gfx.Cmd_Push_Transform{{1, 0, 0, 1, f32(box.x), f32(box.y)}})
	for &s in c.shapes {
		if styled(&s) && s.node.style.visibility != .Visible do continue
		if len(s.fill.points) > 0 do if fc, ok := shape_paint(&s, false, color); ok {
			cmd := s.fill
			cmd.color = mask ? {color.r, color.g, color.b, color.a * fc.a} : fc
			append(p.out, cmd)
		}
		if len(s.stroke.points) > 0 do if sc, ok := shape_paint(&s, true, color); ok {
			cmd := s.stroke
			cmd.color = mask ? {color.r, color.g, color.b, color.a * sc.a} : sc
			append(p.out, cmd)
		}
	}
	append(p.out, gfx.Cmd_Pop_Transform{})
}
