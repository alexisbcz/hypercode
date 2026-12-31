// Ported from pierre/packages/words/{src/math.wat,html/dom.ts} (Apache-2.0): shows a formula that package `words` laid out.
package base_ui

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import "hc:dom"
import "hc:gfx"
import "hc:words"

// Room around the formula, in thousandths of an em: glyphs can reach out of their box, and a canvas clips.
@(private = "file")
PAD :: 250

@(private = "file", rodata)
MATH_FAMILIES := [?]string{"STIX Two Math", "Cambria Math", "Latin Modern Math", "serif"}
@(private = "file", rodata)
MONO_FAMILIES := [?]string{"monospace"}

@(private = "file")
Run :: struct {
	run:   gfx.Glyph_Run,
	x, y:  f32,
	color: int, // index in colors
}

@(private = "file")
Shape :: struct {
	points:   []gfx.Vec2,
	contours: []int, // the start of each contour
	stroke:   f32, // 0: filled
	color:    int,
}

@(private = "file")
Bar :: struct {
	rect:  gfx.Rect,
	color: int,
}

// A canvas with a formula. The canvas belongs to its parent; destroy both together.
@(private)
Math_Canvas :: struct {
	canvas:                ^dom.Element,
	width, height, depth:  i32, // thousandths of an em
	ops:                   []words.Math_Op, // owned, with their texts
	points:                []words.Math_Point,
	open:                  bool,
	// Made for one font size:
	em:                    f32,
	runs:                  [dynamic]Run,
	shapes:                [dynamic]Shape,
	bars:                  [dynamic]Bar,
	colors:                [dynamic]Maybe(dom.Color), // nil: the text color
}

// Lays out `tex` and appends its canvas to `parent`. nil when the formula is too complex: show the source then. `open` says that
// the formula may still grow, so unknown commands are gray instead of red.
@(private)
math_canvas_create :: proc(state: ^words.Math_State, parent: ^dom.Element, tex: string, display, open: bool) -> ^Math_Canvas {
	drawing, ok := words.math_layout(state, tex, display)
	if !ok do return nil
	context.allocator = ui_heap()
	m := w_new(Math_Canvas)
	m.width, m.height, m.depth, m.open = drawing.width, drawing.height, drawing.depth, open
	m.ops = make([]words.Math_Op, len(drawing.ops))
	for op, i in drawing.ops {
		m.ops[i] = op
		m.ops[i].text = strings.clone(op.text)
	}
	m.points = make([]words.Math_Point, len(drawing.points))
	copy(m.points, drawing.points)
	m.canvas = dom.create_element(parent.doc, "canvas")
	dom.set_attribute(m.canvas, "aria-hidden", "true")
	em :: proc(v: i32) -> string {return fmt.tprintf("%.3fem", f64(v) / 1000)}
	dom.style_set(m.canvas, .Width, em(m.width + 2 * PAD))
	dom.style_set(m.canvas, .Height, em(m.height + m.depth + 2 * PAD))
	dom.style_set(m.canvas, .Margin, fmt.tprintf("%.3fem", -f64(PAD) / 1000))
	if !display do dom.style_set(m.canvas, .Vertical_Align, em(-m.depth))
	dom.canvas_set_painter(m.canvas, m, paint)
	dom.append_child(parent, m.canvas)
	return m
}

// Call it before the canvas is destroyed.
@(private)
math_canvas_destroy :: proc(m: ^Math_Canvas) {
	context.allocator = ui_heap()
	if m.canvas != nil do dom.canvas_set_painter(m.canvas, nil, nil)
	forget_font(m)
	delete(m.runs)
	delete(m.shapes)
	delete(m.bars)
	delete(m.colors)
	for op in m.ops do delete(op.text)
	delete(m.ops)
	delete(m.points)
	free(m)
}

@(private = "file")
forget_font :: proc(m: ^Math_Canvas) {
	for &r in m.runs do gfx.run_destroy(&r.run, ui_heap())
	for s in m.shapes {
		delete(s.points, ui_heap())
		delete(s.contours, ui_heap())
	}
	clear(&m.runs)
	clear(&m.shapes)
	clear(&m.bars)
	clear(&m.colors)
}

@(private = "file")
build :: proc(m: ^Math_Canvas, style: ^dom.Style) {
	context.allocator = ui_heap()
	forget_font(m)
	m.runs.allocator, m.shapes.allocator, m.bars.allocator, m.colors.allocator = ui_heap(), ui_heap(), ui_heap(), ui_heap()
	m.em = style.font_size
	append(&m.colors, nil)
	stack := make([dynamic]int, context.temp_allocator)
	append(&stack, 0)
	k := m.em / 1000
	for op in m.ops {
		color := stack[len(stack) - 1]
		x, y := f32(op.x) * k, f32(op.y) * k
		size := m.em * f32(op.scale) / 1000
		switch op.kind {
		case .Glyph:
			b := strings.builder_make(context.temp_allocator)
			strings.write_rune(&b, rune(op.cp))
			if op.negated do strings.write_rune(&b, '\u0338')
			put_text(m, strings.to_string(b), x, y, size, 400, op.styles - {.Bold}, color)
		case .Text:
			put_styled_text(m, op, x, y, size, color)
		case .Rect:
			append(&m.bars, Bar{{x, y, f32(op.w) * k, f32(op.h) * k}, color})
		case .Path:
			append(&m.shapes, flatten(m, op, k, color))
		case .Color_Begin:
			c, ok := dom.color_parse(op.text if op.text != "" else "#888" if m.open else "#c00")
			append(&m.colors, Maybe(dom.Color)(c) if ok else nil)
			append(&stack, len(m.colors) - 1)
		case .Color_End:
			if len(stack) > 1 do pop(&stack)
		}
	}
}

@(private = "file")
put_text :: proc(m: ^Math_Canvas, text: string, x, y, size: f32, weight: int, styles: words.Math_Text_Styles, color: int) -> f32 {
	if text == "" do return 0
	h := &m.canvas.doc.host
	font := h.font_get(h.data, gfx.Font_Desc {
		families = MONO_FAMILIES[:] if .Mono in styles else MATH_FAMILIES[:],
		size = size,
		weight = weight,
		style = .Italic if .Italic in styles else .Normal,
	})
	run := h.shape(h.data, font, w_utf16(text), ui_heap())
	append(&m.runs, Run{run, x, y, color})
	return run.width
}

// Bold letters print as math bold ones; other characters in bold take a bold weight, one run at a time. Monospace keeps the bold
// and italic of its font.
@(private = "file")
put_styled_text :: proc(m: ^Math_Canvas, op: words.Math_Op, start_x, y, size: f32, color: int) {
	if .Bold not_in op.styles || .Mono in op.styles {
		put_text(m, op.text, start_x, y, size, 700 if .Bold in op.styles else 400, op.styles, color)
		return
	}
	x := start_x
	b := strings.builder_make(context.temp_allocator)
	bold := false
	for r in op.text {
		shown := rune(words.math_text_cp(u32(r), op.styles))
		if r != ' ' && bold != (shown == r) {
			x += put_text(m, strings.to_string(b), x, y, size, 700 if bold else 400, {}, color)
			strings.builder_reset(&b)
			bold = !bold
		}
		strings.write_rune(&b, shown if utf8.valid_rune(shown) else r)
	}
	put_text(m, strings.to_string(b), x, y, size, 700 if bold else 400, {}, color)
}

@(private = "file")
flatten :: proc(m: ^Math_Canvas, op: words.Math_Op, k: f32, color: int) -> Shape {
	points := make([dynamic]gfx.Vec2, ui_heap())
	starts := make([dynamic]int, ui_heap())
	at, first: gfx.Vec2
	controls: [2]gfx.Vec2
	pending, have := 0, 0 // the points that the open curve still needs, and has
	place :: proc(op: words.Math_Op, p: words.Math_Point, k: f32) -> gfx.Vec2 {
		return {f32(op.mirror_x - p.x if op.mirror else p.x) * k, f32(p.y) * k}
	}
	for p in m.points[op.first:][:op.count] {
		q := place(op, p, k)
		switch p.command {
		case 'M':
			append(&starts, len(points))
			append(&points, q)
			at, first = q, q
		case 'L':
			append(&points, q)
			at = q
		case 'H':
			at.x = q.x
			append(&points, at)
		case 'V':
			at.y = q.y
			append(&points, at)
		case 'C', 'Q':
			controls[0] = q
			pending, have = 2 if p.command == 'C' else 1, 1
		case ' ':
			if pending == 0 do continue
			if pending > 1 {
				controls[have] = q
				have += 1
				pending -= 1
				continue
			}
			STEPS :: 12
			for i in 1 ..= STEPS {
				t := f32(i) / STEPS
				u := 1 - t
				v: gfx.Vec2
				if have == 2 do v = u * u * u * at + 3 * u * u * t * controls[0] + 3 * u * t * t * controls[1] + t * t * t * q
				else do v = u * u * at + 2 * u * t * controls[0] + t * t * q
				append(&points, v)
			}
			pending, have, at = 0, 0, q
		case 'Z':
			if at != first do append(&points, first)
			at = first
		}
	}
	shrink(&points)
	shrink(&starts)
	return {points[:], starts[:], f32(op.stroke) * k, color}
}

@(private = "file")
paint :: proc(data: rawptr, c: ^dom.Canvas_Context) {
	m := (^Math_Canvas)(data)
	style := c.el.style
	if m.em != style.font_size || len(m.colors) == 0 do build(m, style)
	k := m.em / 1000
	color_of :: proc(m: ^Math_Canvas, style: ^dom.Style, index: int) -> dom.Color {
		return m.colors[index].? or_else style.color
	}
	// The commands borrow the glyphs and points, and may be replayed in later frames: they stay as long as the canvas.
	append(c.out, gfx.Cmd_Push_Transform{{1, 0, 0, 1, c.x + PAD * k, c.y + (PAD + f32(m.height)) * k}})
	for b in m.bars do append(c.out, gfx.Cmd_Rect{rect = b.rect, fill = color_of(m, style, b.color)})
	for s in m.shapes {
		color := color_of(m, style, s.color)
		if s.stroke == 0 {
			append(c.out, gfx.Cmd_Path{points = s.points, contours = s.contours, color = color})
			continue
		}
		for start, i in s.contours {
			end := s.contours[i + 1] if i + 1 < len(s.contours) else len(s.points)
			for at in start + 1 ..< end {
				a, b := s.points[at - 1], s.points[at]
				append(c.out, gfx.Cmd_Line{from = a, to = b, width = s.stroke, color = color})
				// A round join
				r := s.stroke / 2
				if at + 1 < end do append(c.out, gfx.Cmd_Rect{rect = {b.x - r, b.y - r, s.stroke, s.stroke}, radii = {r, r, r, r}, fill = color})
			}
		}
	}
	for r in m.runs do append(c.out, gfx.Cmd_Glyphs{{r.x, r.y}, r.run.glyphs, color_of(m, style, r.color)})
	append(c.out, gfx.Cmd_Pop_Transform{})
}

// The shared parser state of the Markdown views. Main thread only.
@(private = "file")
shared: struct {
	ready: bool,
	c:     words.Context,
	html:  words.Editor_Html,
	math:  words.Math_State,
}

@(private = "file")
shared_ready :: proc() {
	if shared.ready do return
	shared.ready = true
	words.context_init(&shared.c, allocator = ui_heap())
	shared.html = words.editor_html_create(ui_heap())
	words.math_state_init(&shared.math, ui_heap())
}

@(private)
markdown_context :: proc() -> ^words.Context {
	shared_ready()
	return &shared.c
}
@(private)
markdown_html :: proc() -> ^words.Editor_Html {
	shared_ready()
	return &shared.html
}
@(private)
markdown_math_state :: proc() -> ^words.Math_State {
	shared_ready()
	return &shared.math
}

// Frees the parser state that all Markdown views share. They create it again on demand.
markdown_dispose_shared :: proc() {
	if !shared.ready do return
	words.context_destroy(&shared.c)
	words.editor_html_destroy(&shared.html, ui_heap())
	words.math_state_destroy(&shared.math)
	shared = {}
}
