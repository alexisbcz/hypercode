// Images: url() resources, gradients, backgrounds, masks, <img> and <canvas>.
package dom

import "core:encoding/base64"
import "core:math"
import "core:strings"
import "hc:base"
import "hc:gfx"

@(private)
Image_Resource :: struct {
	w, h:    f64, // natural size
	texture: gfx.Texture,
	svg:     ^Node, // detached tree
	ok:      bool,
	used:    u64, // frame of the last use
}

@(private)
Gradient_Texture :: struct { texture: gfx.Texture, kx, ky: int, used: u64, stale: bool }

// ---- loading ----

@(private)
load_url :: proc(d: ^Document, url: string, allocator := context.allocator) -> (bytes: []u8, ok: bool) {
	if strings.has_prefix(url, "data:") {
		comma := strings.index_byte(url, ',')
		if comma < 0 do return
		head, body := url[5:comma], url[comma + 1:]
		decoded := percent_decode(body, allocator)
		if !strings.has_suffix(head, ";base64") do return decoded, true
		out, err := base64.decode(string(decoded), allocator = allocator)
		return out, err == nil
	}
	if d.host.load_resource == nil do return
	return d.host.load_resource(d.host.data, url, allocator)
}

@(private = "file")
percent_decode :: proc(s: string, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, len(s), allocator)
	hex :: proc(c: u8) -> int {
		switch c {
		case '0' ..= '9': return int(c - '0')
		case 'a' ..= 'f': return int(c - 'a') + 10
		case 'A' ..= 'F': return int(c - 'A') + 10
		}
		return -1
	}
	i := 0
	for i < len(s) {
		if s[i] == '%' && i + 2 < len(s) && hex(s[i + 1]) >= 0 && hex(s[i + 2]) >= 0 {
			append(&out, u8(hex(s[i + 1]) << 4 | hex(s[i + 2])))
			i += 3
			continue
		}
		append(&out, s[i])
		i += 1
	}
	return out[:]
}

@(private = "file")
MAX_IMAGE_PIXELS :: 100_000_000

@(private = "file")
image_size_allowed :: proc(w, h: int) -> bool { return w > 0 && h > 0 && w <= 65_536 && h <= 65_536 && w * h <= MAX_IMAGE_PIXELS }

@(private)
image_get :: proc(d: ^Document, url: Atom) -> ^Image_Resource {
	if url == 0 do return nil
	if r, ok := d.images[url]; ok {
		r.used = d.frame
		return r
	}
	r := new(Image_Resource, d.allocator)
	r.used = d.frame
	d.images[url] = r
	bytes, loaded := load_url(d, atom_string(url), context.temp_allocator)
	if !loaded do return r
	if is_svg_text(bytes) {
		frag := parse_html(d, string(bytes))
		defer destroy(frag)
		for c := first_element(frag); c != nil; c = next_element(c) do if atom_string(c.tag) == "svg" {
			remove(c)
			r.svg = c
			r.w, r.h = svg_natural_size(c)
			r.ok = true
			break
		}
		return r
	}
	if d.host.texture_create == nil do return r
	// The picture may come from anywhere: these readers have a limit and always end, those of core:image do not
	pixels, w, h, decoded := base.png_decode(bytes, MAX_IMAGE_PIXELS, context.temp_allocator)
	if !decoded do pixels, w, h, decoded = gfx.jpeg_load(bytes, image_size_allowed, context.temp_allocator)
	if !decoded do return r
	r.texture = d.host.texture_create(d.host.data, w, h, pixels)
	r.w, r.h = f64(w), f64(h)
	r.ok = r.texture != 0
	return r
}


@(private = "file")
is_svg_text :: proc(b: []u8) -> bool {
	head := string(b[:min(len(b), 512)])
	return strings.contains(head, "<svg")
}

@(private)
image_free :: proc(d: ^Document, r: ^Image_Resource) {
	if r.texture != 0 && d.host.texture_destroy != nil do d.host.texture_destroy(d.host.data, r.texture)
	if r.svg != nil do destroy(r.svg)
	free(r, d.allocator)
}

@(private)
gradient_texture_free :: proc(d: ^Document, g: ^Gradient_Texture) {
	if g.texture != 0 && d.host.texture_destroy != nil do d.host.texture_destroy(d.host.data, g.texture)
	free(g, d.allocator)
}

// Drops generated gradient tiles that were not painted for a while. Chunks repaint when their tile is gone, because a tile
// is only dropped together with everything recorded: see below.
@(private)
images_trim :: proc(d: ^Document) {
	stale := false
	for _, g in d.gradients do if g.stale do stale = true
	if len(d.gradients) < 256 && !stale do return
	for _, g in d.gradients do gradient_texture_free(d, g)
	clear(&d.gradients)
	forget_chunks(d.root)
	mark_paint(d.root)
}

@(private = "file")
forget_chunks :: proc(n: ^Node) {
	n.flags -= {.Chunk_Valid}
	it := flat_iter(n)
	for c in flat_next(&it) do forget_chunks(c)
}

// ---- gradients ----

@(private = "file")
Resolved_Stop :: struct { t: f64, c: Color }
@(private = "file")
Gradient_Shape :: struct {
	stops:      []Resolved_Stop,
	kind:       Gradient_Kind,
	repeating:  bool,
	x0, y0, dx, dy, length: f64, // linear: start, unit direction, length
	cx, cy, rx, ry, angle: f64,
}

@(private = "file")
gradient_shape :: proc(img: Image, w, h: f64) -> (g: Gradient_Shape) {
	g.kind, g.repeating = img.kind, img.repeating
	g.cx, g.cy = w / 2, h / 2
	basis := 1.0
	switch img.kind {
	case .Linear:
		if img.corner != {} {
			cx, cy := f64(img.corner[0]), f64(img.corner[1])
			if cx != 0 && cy != 0 do g.dx, g.dy = cx * h, cy * w
			else do g.dx, g.dy = cx, cy
			l := max(math.hypot(g.dx, g.dy), 1e-9)
			g.dx /= l
			g.dy /= l
		} else do g.dx, g.dy = math.sin(img.angle), -math.cos(img.angle)
		g.length = abs(w * g.dx) + abs(h * g.dy)
		g.x0, g.y0 = g.cx - g.dx * g.length / 2, g.cy - g.dy * g.length / 2
		basis = g.length
	case .Radial:
		g.rx, g.ry = w / math.SQRT_TWO, h / math.SQRT_TWO
		basis = g.rx
	case .Conic:
		g.angle = img.angle
		basis = 1
	}
	basis = max(basis, 1e-9)
	g.stops = make([]Resolved_Stop, len(img.stops), context.temp_allocator)
	last := math.NEG_INF_F64
	for s, i in img.stops {
		t := math.nan_f64()
		if s.pos.kind != .Auto do t = len_resolve(s.pos, basis) / basis
		else if i == 0 do t = 0
		else if i == len(img.stops) - 1 do t = 1
		if t < last do t = last
		if t == t do last = t
		g.stops[i] = {t, s.color}
	}
	// Stops without a position are spread evenly.
	for i := 1; i < len(g.stops); i += 1 do if g.stops[i].t != g.stops[i].t {
		j := i
		for g.stops[j].t != g.stops[j].t do j += 1
		a, b := g.stops[i - 1].t, g.stops[j].t
		for k in i ..< j do g.stops[k].t = a + (b - a) * f64(k - i + 1) / f64(j - i + 1)
	}
	return
}

@(private = "file")
gradient_sample :: proc(g: ^Gradient_Shape, x, y: f64) -> Color {
	if len(g.stops) == 0 do return {}
	t: f64
	switch g.kind {
	case .Linear: t = g.length > 0 ? ((x - g.x0) * g.dx + (y - g.y0) * g.dy) / g.length : 0
	case .Radial: t = math.hypot((x - g.cx) / max(g.rx, 1e-9), (y - g.cy) / max(g.ry, 1e-9))
	case .Conic:
		a := (math.atan2(x - g.cx, -(y - g.cy)) - g.angle) / math.TAU
		t = a - math.floor(a)
	}
	first, last := g.stops[0], g.stops[len(g.stops) - 1]
	if g.repeating && last.t > first.t {
		span := last.t - first.t
		t = first.t + (t - first.t) - math.floor((t - first.t) / span) * span
	}
	if t <= first.t do return first.c
	if t >= last.t do return last.c
	for i in 1 ..< len(g.stops) do if t < g.stops[i].t {
		a, b := g.stops[i - 1], g.stops[i]
		k := f32((t - a.t) / max(b.t - a.t, 1e-12))
		alpha := a.c.a + (b.c.a - a.c.a) * k
		if alpha <= 0 do return {}
		mix :: proc(p, q, pa, qa, k, alpha: f32) -> f32 {return (p * pa * (1 - k) + q * qa * k) / alpha}
		return {mix(a.c.r, b.c.r, a.c.a, b.c.a, k, alpha), mix(a.c.g, b.c.g, a.c.a, b.c.a, k, alpha), mix(a.c.b, b.c.b, a.c.a, b.c.a, k, alpha), alpha}
	}
	return last.c
}

@(private)
gradient_at :: proc(img: Image, w, h, x, y: f64) -> Color {
	g := gradient_shape(img, w, h)
	return gradient_sample(&g, x, y)
}

@(private = "file")
gradient_tile :: proc(d: ^Document, img: Image, w, h: f64, pack_x, pack_y: bool) -> ^Gradient_Texture {
	if d.host.texture_create == nil do return nil
	key := hash_mix(u64(uintptr(raw_data(img.stops))), transmute(u64)img.angle)
	key = hash_mix(key, u64(img.kind) | u64(img.repeating) << 4 | u64(u8(img.corner[0])) << 8 | u64(u8(img.corner[1])) << 16 | u64(pack_x) << 24 | u64(pack_y) << 25 | u64(len(img.stops)) << 32)
	key = hash_mix(hash_mix(key, transmute(u64)w), transmute(u64)h)
	if g, ok := d.gradients[key]; ok && !g.stale {
		g.used = d.frame
		return g
	}
	pw, ph := clamp(int(math.ceil(w * d.scale - 0.01)), 1, 1024), clamp(int(math.ceil(h * d.scale - 0.01)), 1, 1024)
	kx, ky := pack_x ? max(1, 256 / pw) : 1, pack_y ? max(1, 256 / ph) : 1
	tw, th := pw * kx, ph * ky
	pixels := make([]u8, tw * th * 4, context.temp_allocator)
	shape := gradient_shape(img, w, h)
	for y in 0 ..< ph {
		for x in 0 ..< pw {
			// 2x2 samples soften the hard edges of stripes.
			sum: Color
			for s in ([4][2]f64{{0.25, 0.25}, {0.75, 0.25}, {0.25, 0.75}, {0.75, 0.75}}) {
				c := gradient_sample(&shape, (f64(x) + s[0]) * w / f64(pw), (f64(y) + s[1]) * h / f64(ph))
				sum += {c.r * c.a, c.g * c.a, c.b * c.a, c.a} * 0.25
			}
			o := (y * tw + x) * 4
			if sum.a > 0 {
				for k in 0 ..< 3 do pixels[o + k] = u8(clamp(sum[k] / sum.a * 255 + 0.5, 0, 255))
				pixels[o + 3] = u8(clamp(sum.a * 255 + 0.5, 0, 255))
			}
		}
		row := pixels[y * tw * 4:]
		for k in 1 ..< kx do copy(row[k * pw * 4:(k + 1) * pw * 4], row[:pw * 4])
	}
	for k in 1 ..< ky do copy(pixels[k * ph * tw * 4:(k + 1) * ph * tw * 4], pixels[:ph * tw * 4])
	g := d.gradients[key]
	if g == nil {
		g = new(Gradient_Texture, d.allocator)
		d.gradients[key] = g
	} else if g.texture != 0 do d.host.texture_destroy(d.host.data, g.texture)
	g^ = {d.host.texture_create(d.host.data, tw, th, pixels), kx, ky, d.frame, false}
	return g
}

// ---- background layers ----

@(private)
bg_tile_size :: proc(size: Bg_Size, w, h, iw, ih: f64) -> (tw, th: f64) {
	switch size.kind {
	case .Auto: return iw > 0 ? iw : w, ih > 0 ? ih : h
	case .Contain, .Cover:
		if iw <= 0 || ih <= 0 do return w, h
		k := size.kind == .Contain ? min(w / iw, h / ih) : max(w / iw, h / ih)
		return iw * k, ih * k
	case .Length:
		aw, ah := !len_definite(size.w), !len_definite(size.h)
		if !aw do tw = len_resolve(size.w, w)
		if !ah do th = len_resolve(size.h, h)
		if aw do tw = iw > 0 && ih > 0 ? (ah ? iw : th * iw / ih) : w
		if ah do th = iw > 0 && ih > 0 ? (aw ? ih : tw * ih / iw) : h
	}
	return
}

@(private)
bg_offset :: proc(pos: Length, area, tile: f64) -> f64 {return len_resolve(pos, area - tile)}

// One background or mask image. `origin` positions it, `area` is painted. With `mask` everything takes the color `tint`.
@(private)
paint_image_layer :: proc(p: ^Painter, n: ^Node, img: Image, origin, area: Box, radii: gfx.Corners, size: Bg_Size, pos: [2]Length, repeat: Bg_Repeat, tint: Color, mask: bool) {
	if area.w <= 0 || area.h <= 0 do return
	d := p.doc
	res: ^Image_Resource
	iw, ih: f64
	if img.url != 0 {
		res = image_get(d, img.url)
		if res == nil || !res.ok do return
		iw, ih = res.w, res.h
	}
	tw, th := bg_tile_size(size, origin.w, origin.h, iw, ih)
	if tw <= 0 || th <= 0 do return
	x0, y0 := origin.x + bg_offset(pos[0], origin.w, tw), origin.y + bg_offset(pos[1], origin.h, th)
	rx, ry := repeat == .Repeat || repeat == .Repeat_X, repeat == .Repeat || repeat == .Repeat_Y
	rect_of :: proc(b: Box) -> gfx.Rect {return {f32(b.x), f32(b.y), f32(b.w), f32(b.h)}}
	if res == nil {
		// Tiles as large as the box do not visibly repeat.
		covers_x := tw >= origin.w - 0.01 && abs(x0 - origin.x) < 0.01
		covers_y := th >= origin.h - 0.01 && abs(y0 - origin.y) < 0.01
		if (!rx || covers_x) && (!ry || covers_y) {
			rect := area
			if !rx || !covers_x do rect = box_intersect(rect, {x0, rect.y, tw, rect.h})
			if !ry || !covers_y do rect = box_intersect(rect, {rect.x, y0, rect.w, th})
			if rect.w <= 0 || rect.h <= 0 do return
			flat := true
			for s in img.stops do if s.color != img.stops[0].color do flat = false
			if flat && len(img.stops) > 0 {
				append(p.out, gfx.Cmd_Rect{rect = rect_of(rect), radii = rect == area ? radii : {}, fill = img.stops[0].color})
				return
			}
			if img.kind == .Linear && !img.repeating {
				g := gradient_shape(img, tw, th)
				stops := paint_alloc(p, gfx.Gradient_Stop, len(g.stops))
				for s, i in g.stops do stops[i] = {f32(s.t), s.c}
				from := gfx.Vec2{f32(x0 + g.x0), f32(y0 + g.y0)}
				to := from + {f32(g.dx * g.length), f32(g.dy * g.length)}
				append(p.out, gfx.Cmd_Gradient{rect_of(rect), rect == area ? radii : {}, from, to, stops})
				return
			}
		}
	}
	clip := radii != {}
	if clip do append(p.out, gfx.Cmd_Push_Clip{rect_of(area), radii})
	defer if clip do append(p.out, gfx.Cmd_Pop_Clip{})
	texture: gfx.Texture
	bw, bh := tw, th
	if res == nil {
		g := gradient_tile(d, img, tw, th, rx, ry)
		if g == nil do return
		texture = g.texture
		bw, bh = tw * f64(g.kx), th * f64(g.ky)
	} else do texture = res.texture
	i0, i1, j0, j1 := 0, 0, 0, 0
	if rx {
		i0 = int(math.floor((area.x - x0) / bw))
		i1 = int(math.ceil((area.x + area.w - x0) / bw)) - 1
	}
	if ry {
		j0 = int(math.floor((area.y - y0) / bh))
		j1 = int(math.ceil((area.y + area.h - y0) / bh)) - 1
	}
	if (i1 - i0 + 1) * (j1 - j0 + 1) > 20000 do return
	svg_clip := res != nil && res.svg != nil && !clip
	if svg_clip do append(p.out, gfx.Cmd_Push_Clip{rect_of(area), {}})
	for j in j0 ..= j1 do for i in i0 ..= i1 {
		tile := Box{x0 + f64(i) * bw, y0 + f64(j) * bh, bw, bh}
		if res != nil && res.svg != nil {
			svg_paint(p, res.svg, tile, mask ? tint : n.style.color, mask)
			continue
		}
		part := box_intersect(tile, area)
		if part.w <= 0 || part.h <= 0 do continue
		uv := gfx.Rect{f32((part.x - tile.x) / bw), f32((part.y - tile.y) / bh), f32(part.w / bw), f32(part.h / bh)}
		append(p.out, gfx.Cmd_Image{rect = rect_of(part), uv = uv, texture = texture, tint = tint})
	}
	if svg_clip do append(p.out, gfx.Cmd_Pop_Clip{})
}

// background-color seen through mask-image: the usual way icons and squiggles are drawn.
@(private)
paint_mask :: proc(p: ^Painter, n: ^Node, s: ^Style, b, inner: Box) {
	img := s.mask_image[0]
	if img.url == 0 {
		stops := paint_alloc(p, Color_Stop, len(img.stops))
		for st, i in img.stops do stops[i] = {{s.bg_color.r, s.bg_color.g, s.bg_color.b, s.bg_color.a * st.color.a}, st.pos}
		img.stops = stops
	}
	paint_image_layer(p, n, img, b, b, {}, s.mask_size, s.mask_pos, s.mask_repeat, s.bg_color, true)
}

// ---- replaced elements ----

@(private)
image_source_changed :: proc(n: ^Node) {
	r := rare_get(n)
	r.image_url = atom(get_attribute(n, "src"))
	r.image = nil
	mark_layout_child(n)
	mark_paint(n)
}

@(private = "file")
size_attr :: proc(n: ^Node, name: string) -> f64 {
	v, ok := get_attribute(n, name)
	return ok ? css_parse_number(v) : 0
}

// Natural content size.
@(private)
replaced_size :: proc(n: ^Node) -> (w, h: f64) {
	switch atom_string(n.tag) {
	case "canvas":
		c := n.rare.canvas
		return f64(c.w), f64(c.h)
	case "svg": return svg_natural_size(n)
	case "img":
		w, h = size_attr(n, "width"), size_attr(n, "height")
		if n.rare == nil || n.rare.image_url == 0 do return
		if img := image_get(n.doc, n.rare.image_url); img != nil && img.ok {
			if w == 0 && h == 0 do return img.w, img.h
			if w == 0 do w = h * img.w / max(img.h, 1)
			if h == 0 do h = w * img.h / max(img.w, 1)
		}
		return
	case "input", "textarea": return control_natural_size(n)
	}
	return 0, 0
}

@(private)
replaced_ratio :: proc(n: ^Node) -> bool {
	switch atom_string(n.tag) {
	case "img", "canvas", "svg": return true
	}
	return false
}

// Content height for a content width; lays out the inside of text controls.
@(private)
layout_replaced :: proc(n: ^Node, cw, ch: f64) -> f64 {
	if n.rare != nil && n.rare.control != nil do return control_layout(n, cw, ch)
	if !is_nan(ch) do return ch
	w, h := replaced_size(n)
	if w <= 0 do return h
	return cw * h / w
}

@(private)
paint_replaced :: proc(p: ^Painter, n: ^Node, x, y: f64) {
	if n.style.visibility != .Visible do return
	b := Box{x + n.bord[3] + n.pad[3], y + n.bord[0] + n.pad[0], n.w - hpb(n), n.h - vpb(n)}
	switch atom_string(n.tag) {
	case "svg":
		overflow_hidden := clips(n.style)
		if overflow_hidden do append(p.out, gfx.Cmd_Push_Clip{{f32(b.x), f32(b.y), f32(b.w), f32(b.h)}, {}})
		svg_paint(p, n, b, n.style.color, false)
		if overflow_hidden do append(p.out, gfx.Cmd_Pop_Clip{})
	case "img":
		if n.rare == nil || n.rare.image_url == 0 do return
		img := image_get(p.doc, n.rare.image_url)
		if img == nil || !img.ok do return
		if img.svg != nil do svg_paint(p, img.svg, b, n.style.color, false)
		else do append(p.out, gfx.Cmd_Image{rect = {f32(b.x), f32(b.y), f32(b.w), f32(b.h)}, uv = {0, 0, 1, 1}, texture = img.texture, tint = {1, 1, 1, 1}, radii = corner_radii(n, true)})
	case "canvas": canvas_paint(p, n, b)
	case "input", "textarea": control_paint(p, n, x, y)
	}
}

// ---- canvas ----

// A canvas holds straight-alpha RGBA pixels, and optionally a painter that adds vector commands on top of them.
@(private)
Canvas :: struct {
	w, h:    int,
	pixels:  []u8,
	texture: gfx.Texture,
	tw, th:  int,
	dirty:   [4]int, // x0 y0 x1 y1
	data:    rawptr,
	paint:   proc(data: rawptr, c: ^Canvas_Context),
}

// Passed to a canvas painter. Coordinates of the helpers are CSS pixels relative to the content box.
Canvas_Context :: struct {
	el:     ^Element,
	width, height: f64,
	x, y:   f32, // where the content box is in command space: add it to coordinates of raw commands
	out:    ^[dynamic]gfx.Command,
	painter: ^Painter,
}

@(private)
canvas_attach :: proc(n: ^Node) {
	c := new(Canvas, n.doc.allocator)
	c.w, c.h = 300, 150
	rare_get(n).canvas = c
}

@(private)
canvas_free :: proc(n: ^Node) {
	c := n.rare.canvas
	d := n.doc
	if c.texture != 0 && d.host.texture_destroy != nil do d.host.texture_destroy(d.host.data, c.texture)
	delete(c.pixels, d.allocator)
	free(c, d.allocator)
	n.rare.canvas = nil
}

@(private)
canvas_size_changed :: proc(n: ^Node) {
	w, h := int(size_attr(n, "width")), int(size_attr(n, "height"))
	if !has_attribute(n, "width") do w = 300
	if !has_attribute(n, "height") do h = 150
	canvas_set_size(n, w, h)
}

// canvas.width / canvas.height: device pixels of the backing store. Clears it.
canvas_set_size :: proc(el: ^Element, w, h: int) {
	c := el.rare.canvas
	if c.w == w && c.h == h && c.pixels == nil do return
	c.w, c.h = max(w, 0), max(h, 0)
	delete(c.pixels, el.doc.allocator)
	c.pixels = nil
	c.dirty = {} // of the other size; the texture may still have this one
	mark_layout_child(el)
	canvas_commit(el)
}
canvas_size :: proc(el: ^Element) -> (w, h: int) {return el.rare.canvas.w, el.rare.canvas.h}

// The RGBA bytes, row by row. Call canvas_commit after writing. Borrowed until the size changes.
canvas_pixels :: proc(el: ^Element) -> []u8 {
	c := el.rare.canvas
	if c.pixels == nil && c.w > 0 && c.h > 0 do c.pixels = make([]u8, c.w * c.h * 4, el.doc.allocator)
	return c.pixels
}

// Shows changed pixels; an empty rectangle means everything.
canvas_commit :: proc(el: ^Element, x := 0, y := 0, w := 0, h := 0) {
	c := el.rare.canvas
	r := w <= 0 || h <= 0 ? [4]int{0, 0, c.w, c.h} : [4]int{max(x, 0), max(y, 0), min(x + w, c.w), min(y + h, c.h)}
	if c.dirty[2] <= c.dirty[0] do c.dirty = r
	else do c.dirty = {min(c.dirty[0], r[0]), min(c.dirty[1], r[1]), max(c.dirty[2], r[2]), max(c.dirty[3], r[3])}
	mark_paint(el)
}

// Paints with commands instead of pixels; called whenever the canvas is repainted. Use canvas_commit to ask for that.
canvas_set_painter :: proc(el: ^Element, data: rawptr, paint: proc(data: rawptr, c: ^Canvas_Context)) {
	c := el.rare.canvas
	c.data, c.paint = data, paint
	mark_paint(el)
}

// ctx.fillRect with source-over blending; clearRect is a transparent color with `replace`.
canvas_fill_rect :: proc(el: ^Element, x, y, w, h: int, color: Color, replace := false) {
	c := el.rare.canvas
	px_ := canvas_pixels(el)
	x0, y0, x1, y1 := max(x, 0), max(y, 0), min(x + w, c.w), min(y + h, c.h)
	if x0 >= x1 || y0 >= y1 do return
	for yy in y0 ..< y1 do for xx in x0 ..< x1 {
		o := (yy * c.w + xx) * 4
		if replace || color.a >= 1 {
			for k in 0 ..< 4 do px_[o + k] = u8(clamp(color[k] * 255 + 0.5, 0, 255))
			continue
		}
		da := f32(px_[o + 3]) / 255
		a := color.a + da * (1 - color.a)
		if a <= 0 do continue
		for k in 0 ..< 3 {
			v := (color[k] * color.a + f32(px_[o + k]) / 255 * da * (1 - color.a)) / a
			px_[o + k] = u8(clamp(v * 255 + 0.5, 0, 255))
		}
		px_[o + 3] = u8(clamp(a * 255 + 0.5, 0, 255))
	}
	canvas_commit(el, x0, y0, x1 - x0, y1 - y0)
}
canvas_clear_rect :: proc(el: ^Element, x, y, w, h: int) {canvas_fill_rect(el, x, y, w, h, {}, true)}

// ctx.putImageData: copies a w x h block of RGBA.
canvas_put_image :: proc(el: ^Element, rgba: []u8, w, h, x, y: int) {
	c := el.rare.canvas
	dst := canvas_pixels(el)
	x0, x1 := max(x, 0), min(x + w, c.w)
	if x0 >= x1 do return
	for row in 0 ..< h {
		yy := y + row
		if yy < 0 || yy >= c.h do continue
		copy(dst[(yy * c.w + x0) * 4:(yy * c.w + x1) * 4], rgba[(row * w + x0 - x) * 4:])
	}
	canvas_commit(el, x, y, w, h)
}

@(private)
canvas_paint :: proc(p: ^Painter, n: ^Node, b: Box) {
	c := n.rare.canvas
	d := p.doc
	if c.pixels != nil && d.host.texture_create != nil {
		if c.texture == 0 || c.tw != c.w || c.th != c.h {
			if c.texture != 0 do d.host.texture_destroy(d.host.data, c.texture)
			c.texture = d.host.texture_create(d.host.data, c.w, c.h, c.pixels)
			c.tw, c.th = c.w, c.h
		} else if c.dirty[2] > c.dirty[0] && c.dirty[3] > c.dirty[1] {
			// Rows are uploaded without gaps, so a partial rectangle is copied together first.
			w, h := c.dirty[2] - c.dirty[0], c.dirty[3] - c.dirty[1]
			rows := make([]u8, w * h * 4, context.temp_allocator)
			for y in 0 ..< h do copy(rows[y * w * 4:(y + 1) * w * 4], c.pixels[((c.dirty[1] + y) * c.w + c.dirty[0]) * 4:])
			d.host.texture_update(d.host.data, c.texture, c.dirty[0], c.dirty[1], w, h, rows)
		}
		c.dirty = {}
		append(p.out, gfx.Cmd_Image{rect = {f32(b.x), f32(b.y), f32(b.w), f32(b.h)}, uv = {0, 0, 1, 1}, texture = c.texture, tint = {1, 1, 1, 1}, radii = corner_radii(n, true)})
	}
	if c.paint != nil {
		ctx := Canvas_Context{n, b.w, b.h, f32(b.x), f32(b.y), p.out, p}
		append(p.out, gfx.Cmd_Push_Clip{{f32(b.x), f32(b.y), f32(b.w), f32(b.h)}, {}})
		c.paint(c.data, &ctx)
		append(p.out, gfx.Cmd_Pop_Clip{})
	}
}

// ---- helpers for canvas painters ----

ctx_fill_rect :: proc(c: ^Canvas_Context, x, y, w, h: f64, color: Color, radius := 0.0) {
	r := f32(radius)
	append(c.out, gfx.Cmd_Rect{rect = {c.x + f32(x), c.y + f32(y), f32(w), f32(h)}, radii = {r, r, r, r}, fill = color})
}
ctx_line :: proc(c: ^Canvas_Context, x0, y0, x1, y1, width: f64, color: Color, style := gfx.Line_Style.Solid) {
	append(c.out, gfx.Cmd_Line{{c.x + f32(x0), c.y + f32(y0)}, {c.x + f32(x1), c.y + f32(y1)}, f32(width), color, style})
}
ctx_fill_path :: proc(c: ^Canvas_Context, points: [][2]f64, color: Color) {
	pts := paint_alloc(c.painter, gfx.Vec2, len(points))
	for q, i in points do pts[i] = {c.x + f32(q[0]), c.y + f32(q[1])}
	append(c.out, gfx.Cmd_Path{points = pts, color = color})
}
ctx_gradient :: proc(c: ^Canvas_Context, x, y, w, h: f64, from, to: [2]f64, stops: []gfx.Gradient_Stop) {
	s := paint_alloc(c.painter, gfx.Gradient_Stop, len(stops))
	copy(s, stops)
	append(c.out, gfx.Cmd_Gradient{{c.x + f32(x), c.y + f32(y), f32(w), f32(h)}, {}, {c.x + f32(from[0]), c.y + f32(from[1])}, {c.x + f32(to[0]), c.y + f32(to[1])}, s})
}
// Text in the font of the canvas element; (x, y) is the start of the baseline.
ctx_fill_text :: proc(c: ^Canvas_Context, text: string16, x, y: f64, color: Color) {
	d := c.el.doc
	sh := shape_text(d, c.el.style, base.text_units(text))
	defer shaped_release(d, sh)
	glyphs := paint_alloc(c.painter, gfx.Glyph, len(sh.run.glyphs))
	copy(glyphs, sh.run.glyphs)
	append(c.out, gfx.Cmd_Glyphs{{c.x + f32(x), c.y + f32(y)}, glyphs, color})
}
