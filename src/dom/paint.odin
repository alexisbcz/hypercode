// Painting: stacking contexts, cached command chunks, culling, boxes, text and scrollbars.
package dom

import "core:math"
import "core:slice"
import "hc:gfx"

// Memory that lives as long as a command list.
@(private)
Paint_Arena :: struct { owned: [dynamic]rawptr }

// Recorded commands of a subtree without positioned parts, in its own border-box coordinates.
@(private)
Chunk :: struct {
	commands: [dynamic]gfx.Command,
	arena:    Paint_Arena,
	marks:    u64, // version of the text marks it was painted with
}

@(private)
Layer_Entry :: struct { node: ^Node, z: i32, bars: bool }
// What a stacking context paints besides its flow content.
@(private)
Layers :: struct { list: [dynamic]Layer_Entry }

@(private)
Painter :: struct {
	doc:    ^Document,
	out:    ^[dynamic]gfx.Command,
	arena:  ^Paint_Arena,
	clip:   Box, // visible area in the current coordinates; huge while recording a chunk
	record: bool, // inside a chunk: no culling, no nested chunks
}

CHUNK_MAX_HEIGHT :: 640
@(private = "file")
EVERYWHERE :: Box{-1e9, -1e9, 2e9, 2e9}

@(private)
layers_free :: proc(n: ^Node) {
	if n.layers == nil do return
	delete(n.layers.list)
	free(n.layers, n.doc.allocator)
	n.layers = nil
}

@(private)
arena_reset :: proc(d: ^Document, a: ^Paint_Arena) {
	for p in a.owned do free(p, d.allocator)
	clear(&a.owned)
}

@(private)
paint_arena_free :: proc(d: ^Document) {
	arena_reset(d, &d.paint_arena)
	delete(d.paint_arena.owned)
}

@(private)
chunk_free :: proc(n: ^Node) {
	if n.chunk == nil do return
	arena_reset(n.doc, &n.chunk.arena)
	delete(n.chunk.arena.owned)
	delete(n.chunk.commands)
	free(n.chunk, n.doc.allocator)
	n.chunk = nil
}

// Slice that lives as long as the commands being recorded.
@(private)
paint_alloc :: proc(p: ^Painter, $T: typeid, count: int) -> []T {
	if count == 0 do return nil
	s := make([]T, count, p.doc.allocator)
	if p.arena.owned == nil do p.arena.owned.allocator = p.doc.allocator
	append(&p.arena.owned, raw_data(s))
	return s
}

// ---- invalidation ----

// The look of `n` changed, not its geometry.
@(private)
mark_paint :: proc(n: ^Node) {
	n.doc.paint_dirty = true
	for p := n; p != nil; p = flat_parent(p) do p.flags -= {.Chunk_Valid, .Bounds_Valid}
	request_frame(n.doc)
}

// The set or order of positioned boxes around `n` changed.
@(private)
mark_stacking :: proc(n: ^Node) {
	n.doc.paint_dirty = true
	for p := n; p != nil; p = flat_parent(p) do p.flags -= {.Layers_Valid, .Simple_Known, .Chunk_Valid, .Bounds_Valid}
	request_frame(n.doc)
}

@(private)
creates_context :: proc(s: ^Style) -> bool {
	return s.opacity < 1 || has_transform(s) || s.position == .Fixed || s.position == .Sticky || !s.z_auto && s.position != .Static || s.will_change ||
	       s.isolate || .Paint in s.contain || .Layout in s.contain || s.container_type != .Normal
}

@(private = "file")
is_layered :: proc(s: ^Style) -> bool {return s.position != .Static || creates_context(s)}

@(private = "file")
native_scroller :: proc(s: ^Style) -> bool {return s.overflow_x == .Auto || s.overflow_x == .Scroll || s.overflow_y == .Auto || s.overflow_y == .Scroll}

// No descendant needs a layer or scrolls by itself.
@(private = "file")
is_simple :: proc(n: ^Node) -> bool {
	if n.kind == .Text do return true
	if .Simple_Known in n.flags do return .Simple in n.flags
	ok := true
	it := flat_iter(n)
	for c in flat_next(&it) do if c.kind == .Element && c.style != nil && c.style.display != .None {
		if is_layered(c.style) || native_scroller(c.style) || !is_simple(c) {
			ok = false
			break
		}
	}
	n.flags += {.Simple_Known}
	if ok do n.flags += {.Simple}
	else do n.flags -= {.Simple}
	return ok
}

@(private)
layers_of :: proc(ctx: ^Node) -> []Layer_Entry {
	if ctx.layers == nil {
		ctx.layers = new(Layers, ctx.doc.allocator)
		ctx.layers.list.allocator = ctx.doc.allocator
	}
	if .Layers_Valid in ctx.flags do return ctx.layers.list[:]
	clear(&ctx.layers.list)
	walk :: proc(n: ^Node, out: ^[dynamic]Layer_Entry, inner: bool) {
		if is_simple(n) do return
		it := flat_iter(n)
		for c in flat_next(&it) {
			if c.kind != .Element || c.style == nil || c.style.display == .None do continue
			s := c.style
			context_ := creates_context(s)
			if is_layered(s) do append(out, Layer_Entry{node = c, z = s.position != .Static && !s.z_auto ? s.z_index : 0})
			if !context_ {
				walk(c, out, true)
				if native_scroller(s) do append(out, Layer_Entry{node = c, bars = true})
			}
		}
	}
	walk(ctx, &ctx.layers.list, false)
	slice.stable_sort_by(ctx.layers.list[:], proc(a, b: Layer_Entry) -> bool {return a.z < b.z})
	ctx.flags += {.Layers_Valid}
	return ctx.layers.list[:]
}

// ---- painted area ----

@(private = "file")
own_ink :: proc(n: ^Node) -> Box {
	s := n.style
	b := Box{0, 0, n.w, n.h}
	grow := 0.0
	if s.outline_style != .None && s.outline_width > 0 do grow = f64(s.outline_width + max(0, s.outline_offset))
	l, t, r, d := grow, grow, grow, grow
	for sh in s.shadows do if !sh.inset {
		e := f64(sh.blur * 1.5 + sh.spread)
		l, r = max(l, e - f64(sh.x)), max(r, e + f64(sh.x))
		t, d = max(t, e - f64(sh.y)), max(d, e + f64(sh.y))
	}
	return {-l, -t, b.w + l + r, b.h + t + d}
}

// Area painted by `n` and its flow content (without layered descendants), relative to its border box.
@(private)
ink_bounds :: proc(n: ^Node) -> Box {
	if .Bounds_Valid in n.flags do return n.bounds
	n.flags += {.Bounds_Valid}
	own := own_ink(n)
	content: Box
	first := true
	add :: proc(content: ^Box, first: ^bool, b: Box) {
		content^ = first^ ? b : box_union(content^, b)
		first^ = false
	}
	for r in n.segs {
		for l in r.lines do if l.h > 0 {
			m := f64(r.style == nil ? 16 : n.style.font_size) * 0.5 // overhanging glyphs
			add(&content, &first, {l.x - m, l.y - m, l.w + 2 * m, l.h + 2 * m})
		}
		for f in r.frags do if f.kind == .Atomic && !is_layered(f.node.style) {
			b := ink_bounds(f.node)
			add(&content, &first, {b.x + f.x, b.y + f.y, b.w, b.h})
		} else if f.kind == .Box do add(&content, &first, {f.x, f.y, f.w, f.h})
	}
	walk :: proc(n, owner: ^Node, content: ^Box, first: ^bool) {
		it := flat_iter(n)
		for c in flat_next(&it) {
			if c.kind != .Element || c.style == nil || c.style.display == .None do continue
			if c.style.display == .Contents {
				walk(c, owner, content, first)
				continue
			}
			if is_layered(c.style) || c.cb == nil || c.ifc != nil && c.ifc.owner == owner && c.style.float == .None || .Laid_Out not_in c.flags do continue
			b := ink_bounds(c)
			x, y := c.x, c.y
			if c.cb != owner {
				// table rows inside row groups
				if c.cb != owner.cb do continue
				x -= owner.x
				y -= owner.y
			}
			add(content, first, {b.x + x, b.y + y, b.w, b.h})
		}
	}
	if !is_replaced(n) do walk(n, n, &content, &first)
	if n.scroll_x != 0 || n.scroll_y != 0 {
		content.x -= n.scroll_x
		content.y -= n.scroll_y
	}
	if clips(n.style) do content = box_intersect(content, {n.bord[3], n.bord[0], n.w - n.bord[1] - n.bord[3], n.h - n.bord[0] - n.bord[2]})
	n.bounds = first ? own : box_union(own, content)
	return n.bounds
}

// ---- driver ----

@(private)
paint_document :: proc(d: ^Document) {
	d.repainted = d.paint_dirty || len(d.commands) == 0
	if !d.repainted do return
	d.paint_dirty = false
	arena_reset(d, &d.paint_arena)
	clear(&d.commands)
	p := Painter{doc = d, out = &d.commands, arena = &d.paint_arena, clip = {0, 0, d.width, d.height}}
	marks_update(d)
	root := d.root
	paint_layers_and_flow(&p, root, 0, 0)
	paint_drag_label(&p)
}

// Color behind everything: the background of <html> or <body>.
document_background :: proc(d: ^Document) -> gfx.Color {
	for n in ([]^Node{d.html, d.body}) do if n != nil && n.style != nil && n.style.bg_color.a > 0 do return n.style.bg_color
	return d.dark ? {0.12, 0.12, 0.12, 1} : {1, 1, 1, 1}
}

@(private = "file")
rect_of :: proc(b: Box) -> gfx.Rect {return {f32(b.x), f32(b.y), f32(b.w), f32(b.h)}}

// Runs `n`'s commands from its cache, recording them first when needed. (x, y) = position of the border box.
@(private = "file")
paint_chunk :: proc(p: ^Painter, n: ^Node, x, y: f64) {
	d := p.doc
	c := n.chunk
	if c == nil {
		c = new(Chunk, d.allocator)
		c.commands.allocator = d.allocator
		n.chunk = c
		n.flags -= {.Chunk_Valid}
	}
	if .Chunk_Valid not_in n.flags || c.marks != d.selection.marks_version && has_marks(d, n) {
		arena_reset(d, &c.arena)
		clear(&c.commands)
		c.marks = d.selection.marks_version
		q := Painter{doc = d, out = &c.commands, arena = &c.arena, clip = EVERYWHERE, record = true}
		paint_box(&q, n, 0, 0)
		paint_flow(&q, n, 0, 0)
		n.flags += {.Chunk_Valid}
	}
	if len(c.commands) == 0 do return
	if x == 0 && y == 0 {
		append(p.out, ..c.commands[:])
		return
	}
	append(p.out, gfx.Cmd_Push_Transform{{1, 0, 0, 1, f32(x), f32(y)}})
	append(p.out, ..c.commands[:])
	append(p.out, gfx.Cmd_Pop_Transform{})
}

// Paints an in-flow or layered box with everything that belongs to it, except layered descendants.
@(private = "file")
paint_node :: proc(p: ^Painter, n: ^Node, x, y: f64) {
	b := ink_bounds(n)
	b.x += x
	b.y += y
	if !p.record && !box_overlaps({b.x - 1, b.y - 1, b.w + 2, b.h + 2}, p.clip) do return
	if !p.record && b.h <= CHUNK_MAX_HEIGHT && is_simple(n) && !native_scroller(n.style) && !is_animated(n) {
		paint_chunk(p, n, x, y)
		return
	}
	paint_box(p, n, x, y)
	paint_flow(p, n, x, y)
}

@(private = "file")
is_animated :: proc(n: ^Node) -> bool {return n.rare != nil && (n.rare.canvas != nil || len(n.rare.animations) > 0)}

// Radii of the border box, or of the padding box (inner).
@(private)
corner_radii :: proc(n: ^Node, inner: bool) -> gfx.Corners {
	s := n.style
	r: gfx.Corners
	for i in 0 ..< 4 {
		if s.radius[i] == px(0) do continue
		v := len_resolve(s.radius[i], min(n.w, n.h))
		if inner {
			// corner i touches the sides i (top/right/bottom/left) and i - 1
			@(static, rodata) sides := [4][2]int{{0, 3}, {0, 1}, {2, 1}, {2, 3}}
			v = max(0, v - max(n.bord[sides[i][0]], n.bord[sides[i][1]]))
		}
		r[i] = f32(max(0, v))
	}
	return r
}

@(private = "file")
padding_box :: proc(n: ^Node, x, y: f64) -> Box {
	b := Box{x + n.bord[3], y + n.bord[0], n.w - n.bord[1] - n.bord[3], n.h - n.bord[0] - n.bord[2]}
	s := n.style
	// visible on one axis only happens with overflow: clip.
	if s.overflow_x == .Visible && .Paint not_in s.contain do b.x, b.w = -1e6, 2e6
	if s.overflow_y == .Visible && .Paint not_in s.contain do b.y, b.h = -1e6, 2e6
	return b
}

@(private = "file")
push_clip :: proc(p: ^Painter, n: ^Node, x, y: f64) -> (saved: Box, pushed: bool) {
	saved = p.clip
	b := padding_box(n, x, y)
	append(p.out, gfx.Cmd_Push_Clip{rect_of(b), corner_radii(n, true)})
	if !p.record do p.clip = box_intersect(p.clip, b)
	return saved, true
}

@(private = "file")
pop_clip :: proc(p: ^Painter, saved: Box) {
	append(p.out, gfx.Cmd_Pop_Clip{})
	p.clip = saved
}

// Whether everything in `n` already lies inside its padding box, so that clipping would change nothing.
@(private = "file")
clip_needed :: proc(n: ^Node) -> bool {
	if !clips(n.style) do return false
	if n.scroll_x != 0 || n.scroll_y != 0 do return true
	if corner_radii(n, true) != {} && (n.first != nil || len(n.segs) > 0) do return true
	e := content_extent(n)
	if e.x < n.bord[3] || e.y < n.bord[0] || e.x + e.w > n.w - n.bord[1] + 0.01 || e.y + e.h > n.h - n.bord[2] + 0.01 do return true
	return !is_simple(n)
}

// Flow content of `n` at (x, y): blocks, floats and inline runs in tree order.
@(private)
paint_flow :: proc(p: ^Painter, n: ^Node, x, y: f64) {
	if n.style.clip_all do return
	if is_replaced(n) {
		paint_replaced(p, n, x, y)
		return
	}
	saved: Box
	clipped := clip_needed(n)
	if clipped {
		saved, _ = push_clip(p, n, x, y)
		if p.clip.w <= 0 || p.clip.h <= 0 {
			pop_clip(p, saved)
			return
		}
	}
	cx, cy := x - n.scroll_x, y - n.scroll_y
	paint_children(p, n, n, cx, cy)
	for r in n.segs do paint_run(p, r, nil, cx, cy)
	if clipped do pop_clip(p, saved)
}

@(private = "file")
paint_children :: proc(p: ^Painter, n, owner: ^Node, cx, cy: f64) {
	it := flat_iter(n)
	for c in flat_next(&it) {
		if c.kind != .Element || c.style == nil do continue
		s := c.style
		if s.display == .None || is_layered(s) do continue
		if s.display == .Contents {
			paint_children(p, c, owner, cx, cy)
			continue
		}
		if .Laid_Out not_in c.flags || c.cb == nil do continue
		if c.ifc != nil && s.float == .None do continue // painted by its run
		x, y := cx + c.x, cy + c.y
		if c.cb != owner {
			if c.cb != owner.cb do continue
			x -= owner.x // rows of a row group are placed in the table
			y -= owner.y
		}
		paint_node(p, c, x, y)
	}
}

// Paints a stacking context or positioned box `n` at its position in the current coordinates.
@(private = "file")
paint_layer :: proc(p: ^Painter, n: ^Node, x, y: f64) {
	s := n.style
	if s.clip_all || .Laid_Out not_in n.flags do return
	if !creates_context(s) {
		if s.display == .Inline && !is_replaced(n) do paint_inline_layer(p, n, x, y)
		else do paint_node(p, n, x, y)
		return
	}
	if s.opacity <= 0 do return
	ox, oy := x, y
	saved := p.clip
	transformed := has_transform(s) && s.display != .Inline
	if transformed {
		m := transform_matrix(s, n.w, n.h)
		m = matrix_mul({1, 0, 0, 1, x, y}, m)
		// A pure translation needs no transform command and keeps text on the pixel grid.
		if m[0] == 1 && m[1] == 0 && m[2] == 0 && m[3] == 1 {
			ox, oy = m[4], m[5]
			transformed = false
		} else {
			inv, ok := matrix_invert(m)
			if !ok do return
			append(p.out, gfx.Cmd_Push_Transform{{f32(m[0]), f32(m[1]), f32(m[2]), f32(m[3]), f32(m[4]), f32(m[5])}})
			if !p.record do p.clip = matrix_box(inv, p.clip)
			ox, oy = 0, 0
		}
	}
	if s.opacity < 1 do append(p.out, gfx.Cmd_Push_Opacity{s.opacity})
	if s.display == .Inline && !is_replaced(n) do paint_inline_layer(p, n, ox, oy)
	else if is_simple(n) && !native_scroller(s) do paint_node(p, n, ox, oy)
	else do paint_layers_and_flow(p, n, ox, oy)
	if s.opacity < 1 do append(p.out, gfx.Cmd_Pop_Opacity{})
	if transformed do append(p.out, gfx.Cmd_Pop_Transform{})
	p.clip = saved
}

// Context content: own box, negative layers, flow, then the other layers.
@(private = "file")
paint_layers_and_flow :: proc(p: ^Painter, ctx: ^Node, x, y: f64) {
	list := layers_of(ctx)
	clip_cb: ^Node // containing block whose clips are currently pushed
	pushed := make([dynamic]Box, 0, 8, context.temp_allocator)
	cx, cy: f64
	if ctx.kind == .Element do paint_box(p, ctx, x, y)
	flow_done := false
	for e in list {
		if e.z >= 0 && !flow_done {
			for len(pushed) > 0 do pop_clip(p, pop(&pushed))
			clip_cb = nil
			flow_done = true
			paint_flow(p, ctx, x, y)
		}
		n := e.node
		if n.cb == nil || .Laid_Out not_in n.flags do continue
		if n.cb != clip_cb {
			for len(pushed) > 0 do pop_clip(p, pop(&pushed))
			clip_cb = n.cb
			cx, cy = enter_containing_block(p, ctx, n, x, y, &pushed)
		}
		if p.clip.w <= 0 || p.clip.h <= 0 do continue
		nx, ny := cx + n.x, cy + n.y
		if n.style.position == .Relative || n.style.position == .Sticky {
			dx, dy := flow_shift(n)
			nx += dx
			ny += dy
		}
		if n.ifc != nil do for q := flat_parent(n); q != nil && q != n.cb; q = flat_parent(q) do if q.style != nil && q.style.position == .Relative {
			dx, dy := flow_shift(q)
			nx += dx
			ny += dy
		}
		if e.bars do paint_scrollbars(p, n, nx, ny)
		else do paint_layer(p, n, nx, ny)
	}
	for len(pushed) > 0 do pop_clip(p, pop(&pushed))
	if !flow_done do paint_flow(p, ctx, x, y)
	if ctx.kind == .Element && native_scroller(ctx.style) do paint_scrollbars(p, ctx, x, y)
}

// Pushes the clips between `ctx` and the containing block of `n`; returns the origin that n.x and n.y are relative to.
@(private = "file")
enter_containing_block :: proc(p: ^Painter, ctx, n: ^Node, x, y: f64, pushed: ^[dynamic]Box) -> (cx, cy: f64) {
	chain := make([dynamic]^Node, 0, 8, context.temp_allocator)
	at := n.cb
	for at != nil && at != ctx {
		if is_flat_ancestor(at, ctx) do break
		append(&chain, at)
		at = at.cb
	}
	// Origin of the outermost box of the chain.
	cx, cy = x, y
	if at != ctx {
		// The containing block lies outside of the context (an abspos box escaping a non-positioned one).
		m, a := viewport_origin(ctx), at == nil ? [2]f64{} : viewport_origin(at)
		cx, cy = x + a.x - m.x, y + a.y - m.y
	}
	if at != nil {
		if at == ctx && clips(ctx.style) {
			saved, _ := push_clip(p, ctx, x, y)
			append(pushed, saved)
		}
		cx -= at.scroll_x
		cy -= at.scroll_y
	}
	#reverse for c in chain {
		cx += c.x
		cy += c.y
		if c.style.position == .Relative || c.style.position == .Sticky {
			dx, dy := flow_shift(c)
			cx += dx
			cy += dy
		}
		if c.kind == .Element && clips(c.style) {
			saved, _ := push_clip(p, c, cx, cy)
			append(pushed, saved)
		}
		cx -= c.scroll_x
		cy -= c.scroll_y
	}
	return
}

@(private = "file")
is_flat_ancestor :: proc(a, n: ^Node) -> bool {
	for p := flat_parent(n); p != nil; p = flat_parent(p) do if p == a do return true
	return false
}

@(private = "file")
viewport_origin :: proc(n: ^Node) -> (o: [2]f64) {
	for p := n; p != nil && p.kind != .Document; p = p.cb {
		x, y := box_pos(p)
		o += {x, y}
	}
	return
}

// ---- boxes ----

@(private = "file")
line_style :: proc(b: Border_Style) -> gfx.Line_Style {
	#partial switch b {
	case .Dashed: return .Dashed
	case .Dotted: return .Dotted
	case .Double: return .Double
	}
	return .Solid
}

// Shadows, background, borders and outline.
@(private)
paint_box :: proc(p: ^Painter, n: ^Node, x, y: f64) {
	s := n.style
	if s.visibility != .Visible || s.clip_all || n.kind != .Element do return
	paint_decorations(p, n, s, {x, y, n.w, n.h}, corner_radii(n, false), n.bord, n.pad)
}

@(private)
paint_decorations :: proc(p: ^Painter, n: ^Node, s: ^Style, b: Box, radii: gfx.Corners, bord, pad: [4]f64) {
	r := rect_of(b)
	#reverse for sh in s.shadows do if !sh.inset && sh.color.a > 0 {
		append(p.out, gfx.Cmd_Shadow{r, radii, {sh.x, sh.y}, sh.blur, sh.spread, sh.color, false})
	}
	inner := Box{b.x + bord[3], b.y + bord[0], b.w - bord[1] - bord[3], b.h - bord[0] - bord[2]}
	inner_radii := radii
	if bord != {} && radii != {} {
		m := [4]f64{max(bord[0], bord[3]), max(bord[0], bord[1]), max(bord[2], bord[1]), max(bord[2], bord[3])}
		for i in 0 ..< 4 do inner_radii[i] = max(0, radii[i] - f32(m[i]))
	}
	masked := len(s.mask_image) > 0
	if masked && s.bg_color.a > 0 {
		paint_mask(p, n, s, b, inner)
		return
	}
	has_border := false
	uniform := true
	style := Border_Style.None
	for i in 0 ..< 4 do if bord[i] > 0 {
		if s.border_color[i].a > 0 do has_border = true
		if style != .None && s.border_style[i] != style do uniform = false
		style = s.border_style[i]
	}
	fill := s.bg_clip == .Text ? gfx.Color{} : s.bg_color
	images := len(s.bg_image) > 0 && s.bg_clip != .Text
	split := fill.a > 0 && (s.bg_clip != .Border_Box && bord != {} || images)
	if split || fill.a > 0 && !has_border {
		area, rr := b, radii
		if s.bg_clip == .Padding_Box do area, rr = inner, inner_radii
		else if s.bg_clip == .Content_Box do area, rr = {inner.x + pad[3], inner.y + pad[0], inner.w - pad[1] - pad[3], inner.h - pad[0] - pad[2]}, {}
		append(p.out, gfx.Cmd_Rect{rect = rect_of(area), radii = rr, fill = fill})
		fill = {}
	}
	if images do #reverse for img in s.bg_image {
		origin := inner
		if s.bg_origin == .Border_Box do origin = b
		else if s.bg_origin == .Content_Box do origin = {inner.x + pad[3], inner.y + pad[0], inner.w - pad[1] - pad[3], inner.h - pad[0] - pad[2]}
		area, rr := b, radii
		if s.bg_clip == .Padding_Box do area, rr = inner, inner_radii
		else if s.bg_clip == .Content_Box do area, rr = origin, {}
		paint_image_layer(p, n, img, origin, area, rr, s.bg_size, s.bg_pos, s.bg_repeat, {1, 1, 1, 1}, false)
	}
	#reverse for sh in s.shadows do if sh.inset && sh.color.a > 0 {
		append(p.out, gfx.Cmd_Shadow{rect_of(inner), inner_radii, {sh.x, sh.y}, sh.blur, sh.spread, sh.color, true})
	}
	if has_border {
		c := gfx.Cmd_Rect{rect = r, radii = radii, fill = fill, border_style = line_style(style)}
		if uniform {
			for i in 0 ..< 4 do c.border_widths[i], c.border_colors[i] = f32(bord[i]), s.border_color[i]
			append(p.out, c)
		} else {
			// Each style on its own; the widths of the other sides stay empty.
			if fill.a > 0 do append(p.out, gfx.Cmd_Rect{rect = r, radii = radii, fill = fill})
			for i in 0 ..< 4 do if bord[i] > 0 {
				side := gfx.Cmd_Rect{rect = r, radii = radii, border_style = line_style(s.border_style[i])}
				side.border_widths[i], side.border_colors[i] = f32(bord[i]), s.border_color[i]
				append(p.out, side)
			}
		}
	}
	if s.outline_style != .None && s.outline_width > 0 && s.outline_color.a > 0 {
		o := f64(s.outline_width + s.outline_offset)
		if b.w + 2 * o > 0 && b.h + 2 * o > 0 {
			rr := radii
			for &v in rr do if v > 0 do v = max(0, v + f32(o))
			w := s.outline_width
			append(p.out, gfx.Cmd_Rect{
				rect = rect_of({b.x - o, b.y - o, b.w + 2 * o, b.h + 2 * o}), radii = rr, border_widths = {w, w, w, w},
				border_colors = {s.outline_color, s.outline_color, s.outline_color, s.outline_color}, border_style = line_style(s.outline_style),
			})
		}
	}
	if s.display == .List_Item && s.list_style != .None do paint_marker(p, n, s, b)
}

@(private = "file")
paint_marker :: proc(p: ^Painter, n: ^Node, s: ^Style, b: Box) {
	d := p.doc
	ms := pseudo_style(n, .Marker)
	color := ms != nil ? ms.color : s.color
	f := font_for(d, s)
	base := is_nan(n.base_first) ? f.ascent : n.base_first
	if s.list_style == .Decimal {
		index := 1
		if start, ok := get_attribute(n.parent, "start"); ok do index = int(css_parse_number(start))
		for q := previous_element(n); q != nil; q = previous_element(q) do if q.style != nil && q.style.display == .List_Item do index += 1
		buf := make([dynamic]u16, 0, 8, context.temp_allocator)
		digits: [20]u16
		k := len(digits)
		v := abs(index)
		for {
			k -= 1
			digits[k] = u16('0' + v % 10)
			v /= 10
			if v == 0 do break
		}
		if index < 0 do append(&buf, '-')
		append(&buf, ..digits[k:])
		append(&buf, '.', ' ')
		sh := shape_text(d, s, buf[:])
		defer shaped_release(d, sh)
		glyphs := paint_alloc(p, gfx.Glyph, len(sh.run.glyphs))
		copy(glyphs, sh.run.glyphs)
		append(p.out, gfx.Cmd_Glyphs{{f32(b.x - sh.width), f32(b.y + base)}, glyphs, color})
		return
	}
	size := math.round(f64(s.font_size) * 0.35)
	mx, my := b.x - size - f64(s.font_size) * 0.5, b.y + base - f.ex / 2 - size / 2
	c := gfx.Cmd_Rect{rect = {f32(mx), f32(my), f32(size), f32(size)}}
	if s.list_style != .Square do c.radii = {f32(size / 2), f32(size / 2), f32(size / 2), f32(size / 2)}
	if s.list_style == .Circle do c.border_widths, c.border_colors = {1, 1, 1, 1}, {color, color, color, color}
	else do c.fill = color
	append(p.out, c)
}

// ---- inline content ----

// Paints the fragments of a run. `only`: a layered inline element whose fragments are wanted; nil = everything unlayered.
@(private = "file")
paint_run :: proc(p: ^Painter, r: ^Inline, only: ^Node, x, y: f64) {
	stop := only == nil ? r.owner : only
	belongs :: proc(n, stop: ^Node) -> bool {
		q := n
		if q.kind == .Text do q = flat_parent(q)
		for ; q != nil && q != stop; q = flat_parent(q) do if q.style != nil && q.style.display != .Contents && is_layered(q.style) do return false
		return q != nil
	}
	check := !is_simple(r.owner) || only != nil
	for &l in r.lines {
		m := f64(r.owner.style.font_size)
		if !p.record && (y + l.y - m > p.clip.y + p.clip.h || y + l.y + l.h + m < p.clip.y) do continue
		for pass in 0 ..< 2 do for i in l.f0 ..< l.f1 {
			f := &r.frags[i]
			if f.hidden || (pass == 0) != (f.kind == .Box) do continue
			if check && !belongs(f.node, stop) do continue
			if !p.record && (x + f.x - m > p.clip.x + p.clip.w || x + f.x + f.w + m < p.clip.x) do continue
			switch f.kind {
			case .Box:
				s := f.node.style
				if s.visibility != .Visible do continue
				if s.bg_color.a == 0 && len(s.bg_image) == 0 && f.node.bord == {} && len(s.shadows) == 0 && (s.outline_style == .None || s.outline_width == 0) do continue
				bord, pad := f.node.bord, f.node.pad
				radii := corner_radii(f.node, false)
				if !f.first {
					bord[3], pad[3] = 0, 0
					radii[0], radii[3] = 0, 0
				}
				if !f.last {
					bord[1], pad[1] = 0, 0
					radii[1], radii[2] = 0, 0
				}
				paint_decorations(p, f.node, s, {x + f.x, y + f.y, f.w, f.h}, radii, bord, pad)
			case .Atomic:
				if !is_layered(f.node.style) do paint_node(p, f.node, x + f.x, y + f.y)
			case .Text: paint_text(p, r, f, x, y)
			}
		}
		if only == nil && !is_nan(l.ellipsis_x) && r.ellipsis != nil && r.owner.style.visibility == .Visible {
			append(p.out, gfx.Cmd_Glyphs{{f32(x + l.ellipsis_x), f32(y + l.base)}, r.ellipsis.run.glyphs, r.owner.style.color})
		}
	}
}

@(private = "file")
paint_inline_layer :: proc(p: ^Painter, n: ^Node, x, y: f64) {
	if n.ifc == nil do return
	paint_run(p, n.ifc, n, x - n.x, y - n.y)
}

@(private = "file")
paint_text :: proc(p: ^Painter, r: ^Inline, f: ^Frag, x, y: f64) {
	s := frag_style(f.node, r)
	if s.visibility != .Visible do return
	d := p.doc
	fx, base := x + f.x, y + f.base
	marks: []Text_Mark
	if len(d.selection.marks) > 0 do marks = d.selection.marks[f.node][:]
	it := &r.items[f.item]
	boxes := make([dynamic]Box, 0, 4, context.temp_allocator)
	for m in marks {
		if m.style == nil do continue
		if m.style.bg_color.a == 0 && m.style.deco.lines == {} && m.style.own_deco.lines == {} do continue
		clear(&boxes)
		mark_boxes(it, f, m, &boxes)
		for b in boxes {
			if m.style.bg_color.a > 0 do append(p.out, gfx.Cmd_Rect{rect = rect_of({x + b.x, y + b.y, b.w, b.h}), fill = m.style.bg_color})
			if m.style.own_deco.lines != {} do paint_deco(p, d, s, m.style.own_deco, x + b.x, base, b.w)
		}
	}
	if s.deco.lines != {} && f.w > 0 do paint_deco(p, d, s, s.deco, fx, base, f.w)
	if len(f.glyphs) == 0 do return
	origin := gfx.Vec2{f32(fx) - f.gx, f32(base)}
	host := flat_parent(f.node)
	if host != nil && host.style != nil && host.style.bg_clip == .Text && len(host.style.bg_image) > 0 && s.color.a < 1 {
		paint_gradient_text(p, r, f, host, origin, x, y)
		return
	}
	colored := false
	for m in marks do if m.style != nil && m.style.color != s.color && mark_overlaps(it, f, m) do colored = true
	if !colored {
		if s.color.a > 0 do append(p.out, gfx.Cmd_Glyphs{origin, f.glyphs, s.color})
		return
	}
	// Runs of glyphs with the same color.
	color_at :: proc(it: ^Inline_Item, marks: []Text_Mark, base: gfx.Color, unit: int) -> gfx.Color {
		c := base
		o := item_dom_offset(it, unit)
		for m in marks do if m.style != nil && o >= m.a && o < m.b && m.has_color do c = m.style.color
		return c
	}
	i := 0
	for i < len(f.glyphs) {
		c := color_at(it, marks, s.color, f.glyphs[i].cluster)
		j := i + 1
		for j < len(f.glyphs) && color_at(it, marks, s.color, f.glyphs[j].cluster) == c do j += 1
		if c.a > 0 do append(p.out, gfx.Cmd_Glyphs{origin, f.glyphs[i:j], c})
		i = j
	}
}

@(private = "file")
mark_overlaps :: proc(it: ^Inline_Item, f: ^Frag, m: Text_Mark) -> bool {
	return m.has_color && m.a < item_dom_offset(it, int(f.b)) && m.b > item_dom_offset(it, int(f.a))
}

@(private = "file")
mark_boxes :: proc(it: ^Inline_Item, f: ^Frag, m: Text_Mark, out: ^[dynamic]Box) {
	if it.kind != .Text {
		if it.kind == .Tab && m.a <= int(it.start) && m.b > int(it.start) do append(out, Box{f.x, f.y, f.w, f.h})
		return
	}
	a, b := item_unit(it, m.a), item_unit(it, m.b)
	if a < b do frag_ranges(f, a, b, out)
}

@(private = "file")
paint_deco :: proc(p: ^Painter, d: ^Document, s: ^Style, deco: Decoration, x, base, w: f64) {
	f := font_for(d, s)
	t := deco.thickness > 0 ? deco.thickness : max(1, f.m.underline_thickness)
	color := deco.color
	if deco.current && color == {} do color = s.color
	line :: proc(p: ^Painter, x, y, w: f64, t: f32, color: gfx.Color, style: gfx.Line_Style) {
		append(p.out, gfx.Cmd_Line{{f32(x), f32(y)}, {f32(x + w), f32(y)}, t, color, style})
	}
	if .Underline in deco.lines {
		off := max(f64(abs(f.m.underline_position)), 1) + f64(t) / 2
		if deco.style == .Wavy do off += f64(t)
		line(p, x, base + off, w, t, color, deco.style)
	}
	if .Line_Through in deco.lines do line(p, x, base - f.ex / 2, w, t, color, deco.style)
	if .Overline in deco.lines do line(p, x, base - f.ascent + f64(t) / 2, w, t, color, deco.style)
}

// background-clip: text with a gradient: every glyph takes the color behind its center.
@(private = "file")
paint_gradient_text :: proc(p: ^Painter, r: ^Inline, f: ^Frag, host: ^Node, origin: gfx.Vec2, x, y: f64) {
	hs := host.style
	img := hs.bg_image[0]
	if img.url != 0 do return
	area := Box{x + host.x, y + host.y, host.w, host.h}
	if host == r.owner do area = {x, y, host.w, host.h}
	tw, th := bg_tile_size(hs.bg_size, area.w, area.h, 0, 0)
	if tw <= 0 || th <= 0 do return
	ox := area.x + bg_offset(hs.bg_pos[0], area.w, tw)
	oy := area.y + bg_offset(hs.bg_pos[1], area.h, th)
	text := frag_style(f.node, r).color
	for g, i in f.glyphs {
		gx, gy := f64(origin.x + g.pos.x + g.advance / 2) - ox, f64(origin.y) - oy
		gx -= math.floor(gx / tw) * tw
		gy -= math.floor(gy / th) * th
		c := gradient_at(img, tw, th, gx, gy)
		// The text color is painted over the background.
		c = {c.r * (1 - text.a) + text.r * text.a, c.g * (1 - text.a) + text.g * text.a, c.b * (1 - text.a) + text.b * text.a, text.a + c.a * (1 - text.a)}
		append(p.out, gfx.Cmd_Glyphs{origin, f.glyphs[i:i + 1], c})
	}
}

// ---- scrollbars ----

Scrollbar_Part :: enum u8 { None, Track, Thumb }
@(private)
Scrollbar_State :: struct {
	hover, drag:       ^Node,
	vertical:          bool,
	grab:              f64, // pointer offset inside the thumb while dragging
	shown:             ^Node, // overlay bars are visible for a moment after scrolling
	shown_until:       f64,
}

@(private = "file")
OVERLAY_SIZE :: 11.0

@(private)
scrollbar_show :: proc(n: ^Node) {
	d := n.doc
	d.scrollbar.shown = n
	d.scrollbar.shown_until = now_ms(d) + 900
}

// Track and thumb of one scrollbar, relative to the border box; ok = false when there is none.
@(private)
scrollbar_boxes :: proc(n: ^Node, vertical: bool) -> (track, thumb: Box, ok: bool) {
	s := n.style
	o := vertical ? s.overflow_y : s.overflow_x
	if o != .Auto && o != .Scroll || s.scrollbar_width == .None do return
	custom := pseudo_style(n, .Scrollbar)
	if custom != nil && custom.display == .None do return
	mx, my := scroll_range(n)
	reserved := vertical ? n.bar_w : n.bar_h
	limit := vertical ? my : mx
	if limit <= 0.5 && reserved == 0 do return
	size := reserved > 0 ? reserved : s.scrollbar_width == .Thin ? 8 : OVERLAY_SIZE
	if custom != nil && reserved == 0 {
		l := vertical ? custom.width : custom.height
		if len_definite(l) && l.px <= 0 do return
	}
	inner := Box{n.bord[3], n.bord[0], n.w - n.bord[1] - n.bord[3], n.h - n.bord[0] - n.bord[2]}
	if vertical {
		track = {inner.x + inner.w - size, inner.y, size, inner.h - n.bar_h}
		total := track.h + my
		if limit > 0.5 {
			h := clamp(track.h * track.h / total, min(20, track.h), track.h)
			thumb = {track.x, track.y + (track.h - h) * n.scroll_y / my, size, h}
		}
	} else {
		track = {inner.x, inner.y + inner.h - size, inner.w - n.bar_w, size}
		total := track.w + mx
		if limit > 0.5 {
			w := clamp(track.w * track.w / total, min(20, track.w), track.w)
			thumb = {track.x + (track.w - w) * n.scroll_x / mx, track.y, w, size}
		}
	}
	return track, thumb, track.w > 0 && track.h > 0
}

@(private = "file")
paint_scrollbars :: proc(p: ^Painter, n: ^Node, x, y: f64) {
	d := p.doc
	if n.style.visibility != .Visible || !box_overlaps({x, y, n.w, n.h}, p.clip) do return
	custom := pseudo_style(n, .Scrollbar) != nil
	for vertical in ([2]bool{true, false}) {
		track, thumb, ok := scrollbar_boxes(n, vertical)
		if !ok do continue
		active := d.scrollbar.drag == n && d.scrollbar.vertical == vertical
		if custom {
			if ts := pseudo_style(n, .Scrollbar_Track); ts != nil do paint_decorations(p, n, ts, {x + track.x, y + track.y, track.w, track.h}, style_radii(ts), {}, {})
			if ts := pseudo_style(n, .Scrollbar_Thumb); ts != nil && thumb.w > 0 && thumb.h > 0 {
				bord: [4]f64
				for i in 0 ..< 4 do bord[i] = border_used(ts, i)
				paint_decorations(p, n, ts, {x + thumb.x, y + thumb.y, thumb.w, thumb.h}, style_radii(ts), bord, {})
			}
			continue
		}
		hovered := d.scrollbar.hover == n || active
		if !hovered && !(d.scrollbar.shown == n && now_ms(d) < d.scrollbar.shown_until) || thumb.w <= 0 || thumb.h <= 0 do continue
		sc := n.style.scrollbar_color
		if sc[1].kind == .Color && sc[1].color.a > 0 do append(p.out, gfx.Cmd_Rect{rect = rect_of({x + track.x, y + track.y, track.w, track.h}), fill = sc[1].color})
		color := sc[0].kind == .Color ? sc[0].color : scheme_is_dark(d, n.style) ? gfx.Color{1, 1, 1, active ? 0.5 : 0.35} : gfx.Color{0, 0, 0, active ? 0.55 : 0.4}
		t := thumb
		if vertical do t.x, t.w, t.y, t.h = t.x + 2, t.w - 4, t.y + 2, t.h - 4
		else do t.x, t.w, t.y, t.h = t.x + 2, t.w - 4, t.y + 2, t.h - 4
		r := f32(min(t.w, t.h) / 2)
		append(p.out, gfx.Cmd_Rect{rect = rect_of({x + t.x, y + t.y, t.w, t.h}), radii = {r, r, r, r}, fill = color})
	}
	if custom && n.bar_w > 0 && n.bar_h > 0 do if cs := pseudo_style(n, .Scrollbar_Corner); cs != nil && cs.bg_color.a > 0 {
		b := Box{x + n.w - n.bord[1] - n.bar_w, y + n.h - n.bord[2] - n.bar_h, n.bar_w, n.bar_h}
		append(p.out, gfx.Cmd_Rect{rect = rect_of(b), fill = cs.bg_color})
	}
}

@(private = "file")
style_radii :: proc(s: ^Style) -> (r: gfx.Corners) {
	for i in 0 ..< 4 do r[i] = f32(len_resolve(s.radius[i], 0))
	return
}
