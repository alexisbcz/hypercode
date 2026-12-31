// Ported from xterm.js/addons/addon-webgl/src/{GlyphRenderer,RectangleRenderer,CellColorResolver,TextureAtlas}.ts (MIT)
// Turns the cells of a row into drawing commands. A row is built once and drawn until its content changes, also while it scrolls.
// Commands are in points from the top-left corner of the row; every edge lies on a device pixel.
package terminal_ui

import "base:runtime"
import "core:hash"
import "core:math"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "hc:gfx"
import "hc:terminal"

@(private)
Row_Drawing :: struct {
	background: []gfx.Command,
	text:       []gfx.Command,
	blinking:   []gfx.Command, // text that blinks; not drawn half of the time
	glyphs:     []gfx.Glyph,   // what the commands point into
	points:     []gfx.Vec2,
	contours:   []int,
	selection:  Maybe([2]int),
}

// How cells are coloured beyond their own colours.
@(private)
Row_Style :: struct {
	background:           gfx.Color, // of the terminal
	selection:            gfx.Color,
	selection_foreground: Maybe(gfx.Color),
	minimum_contrast:     f32,
}

@(private)
row_drawing_destroy :: proc(d: ^Row_Drawing, allocator: runtime.Allocator) {
	delete(d.background, allocator)
	delete(d.text, allocator)
	delete(d.blinking, allocator)
	delete(d.glyphs, allocator)
	delete(d.points, allocator)
	delete(d.contours, allocator)
	d^ = {}
}

// Identifies what a row looks like. `y` matters only where a pattern has to go on from the row above.
@(private)
row_hash :: proc(f: ^Fonts, row: ^terminal.Frame_Row, style: ^Row_Style) -> u64 {
	h := u64(0xcbf29ce484222325)
	number :: proc(h, v: u64) -> u64 {return (h ~ v) * 0x100000001b3 ~ (h >> 29)}
	if f.cell.y % 2 == 1 do h = number(h, u64(row.y & 1))
	h = hash.fnv64a(mem.ptr_to_bytes(&style.background), h)
	if selection, ok := row.selection.?; ok {
		h = number(h, u64(selection[0]) << 32 | u64(selection[1]))
		h = hash.fnv64a(mem.ptr_to_bytes(&style.selection), h)
		h = hash.fnv64a(mem.ptr_to_bytes(&style.minimum_contrast), h)
		if foreground, fixed := style.selection_foreground.?; fixed do h = hash.fnv64a(mem.ptr_to_bytes(&foreground), h)
	}
	for &cell in row.cells {
		flags := u64(cell.width) | u64(cell.underline) << 4
		for flag, i in ([?]bool{cell.has_bg, cell.bold, cell.italic, cell.blink, cell.invisible, cell.strikethrough, cell.overline, cell.has_link}) do if flag do flags |= 1 << uint(i + 8)
		rgb :: proc(c: terminal.Rgb) -> u64 {return u64(c.r) << 16 | u64(c.g) << 8 | u64(c.b)}
		h = number(h, flags | rgb(cell.fg) << 24)
		h = number(h, rgb(cell.bg) | rgb(cell.underline_color) << 24)
		if len(cell.text) == 1 do h = number(h, u64(cell.text[0]))
		else do h = hash.fnv64a(transmute([]u8)cell.text, number(h, u64(len(cell.text)) << 8))
	}
	return h
}

@(private)
row_build :: proc(f: ^Fonts, row: ^terminal.Frame_Row, style: ^Row_Style, allocator: runtime.Allocator) -> (d: Row_Drawing) {
	b := Row_Builder{f = f, style = style, allocator = allocator}
	b.glyphs.allocator, b.points.allocator, b.contours.allocator = context.temp_allocator, context.temp_allocator, context.temp_allocator
	for &list in b.lists do list.allocator = context.temp_allocator
	d.selection = row.selection

	cells := row.cells
	// Neighbours with the same background share a rectangle.
	for x := 0; x < len(cells); {
		start := x
		cell := &cells[x]
		x += 1
		for x < len(cells) && cells[x].has_bg == cell.has_bg && cells[x].bg == cell.bg do x += 1
		if cell.has_bg do rect(&b, .Background, start * f.cell.x, 0, (x - start) * f.cell.x, f.cell.y, terminal.to_gfx_color(cell.bg))
	}

	for x := 0; x < len(cells); x += 1 {
		cell := &cells[x]
		if cell.width == 0 do continue
		if cell.invisible do continue
		fg := cell_foreground(&b, cell)
		layer := Layer.Blinking if cell.blink else .Text
		underlines(&b, layer, x, cell, fg)
		if len(cell.text) == 0 || cell.text == " " {
			lines_over_text(&b, layer, x, cell, fg)
			continue
		}
		code, is_single := only_rune(cell.text)
		if is_single && !f.options.no_custom_glyphs && is_custom_glyph(code) {
			custom_glyph(&b, layer, code, x, row.y, cell, fg)
		} else if f.options.ligatures {
			// Ligatures form between neighbours in the same face, whatever their colours.
			end := x + 1
			for end < len(cells) && joins(cell, &cells[end], f) do end += 1
			if end - x > 1 {
				ligature_run(&b, cells, x, end)
				for i in x ..< end do if cells[i].width > 0 {
					other_layer := Layer.Blinking if cells[i].blink else .Text
					color := cell_foreground(&b, &cells[i])
					if i > x do underlines(&b, other_layer, i, &cells[i], color)
					lines_over_text(&b, other_layer, i, &cells[i], color)
				}
				x = end - 1
				continue
			}
			text_cell(&b, layer, x, cell, code if is_single else 0, fg)
		} else {
			text_cell(&b, layer, x, cell, code if is_single else 0, fg)
		}
		lines_over_text(&b, layer, x, cell, fg)
	}

	d.glyphs = clone(b.glyphs[:], allocator)
	d.points = clone(b.points[:], allocator)
	d.contours = clone(b.contours[:], allocator)
	d.background = finish(&b, .Background, &d)
	d.text = finish(&b, .Text, &d)
	d.blinking = finish(&b, .Blinking, &d)
	return
}

// Draws the content of one cell in one colour: the character under a block cursor, or a symbol in place of the cursor.
@(private)
cell_build :: proc(f: ^Fonts, cell: ^terminal.Frame_Cell, x, y: int, allocator: runtime.Allocator) -> Row_Drawing {
	cells := make([]terminal.Frame_Cell, x + 1, context.temp_allocator)
	cells[x] = cell^
	cells[x].blink = false
	row := terminal.Frame_Row{y = y, cells = cells}
	style := Row_Style{minimum_contrast = 1}
	return row_build(f, &row, &style, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Layer :: enum u8 {
	Background,
	Text,
	Blinking,
}

@(private = "file")
Pending :: struct {
	command:               gfx.Command,
	start, count:          int, // glyphs or points
	contours, contour_count: int,
}

@(private = "file")
Row_Builder :: struct {
	f:         ^Fonts,
	style:     ^Row_Style,
	allocator: runtime.Allocator,
	lists:     [Layer][dynamic]Pending,
	glyphs:    [dynamic]gfx.Glyph,
	points:    [dynamic]gfx.Vec2,
	contours:  [dynamic]int,
	last_fg, last_bg, last_result: terminal.Rgb, // of the contrast against the selection
	has_last:  bool,
}

@(private = "file")
clone :: proc(items: []$T, allocator: runtime.Allocator) -> []T {
	if len(items) == 0 do return nil
	out := make([]T, len(items), allocator)
	copy(out, items)
	return out
}

// The arrays that commands point into have their final place now.
@(private = "file")
finish :: proc(b: ^Row_Builder, layer: Layer, d: ^Row_Drawing) -> []gfx.Command {
	list := b.lists[layer][:]
	if len(list) == 0 do return nil
	out := make([]gfx.Command, len(list), b.allocator)
	for p, i in list {
		out[i] = p.command
		#partial switch &c in out[i] {
		case gfx.Cmd_Glyphs:
			c.glyphs = d.glyphs[p.start:][:p.count]
		case gfx.Cmd_Path:
			c.points = d.points[p.start:][:p.count]
			c.contours = d.contours[p.contours:][:p.contour_count]
		}
	}
	return out
}

@(private = "file")
points_of :: proc(b: ^Row_Builder, pixels: f32) -> f32 {return pixels / b.f.scale}

// In device pixels. Goes on from the last rectangle when that is possible.
@(private = "file")
rect :: proc(b: ^Row_Builder, layer: Layer, x, y, w, h: int, color: gfx.Color, round := false) {
	r := gfx.Rect{points_of(b, f32(x)), points_of(b, f32(y)), points_of(b, f32(w)), points_of(b, f32(h))}
	list := &b.lists[layer]
	if len(list) > 0 && !round {
		if last, ok := &list[len(list) - 1].command.(gfx.Cmd_Rect); ok && last.fill == color && last.radii == {} && last.rect.y == r.y && last.rect.h == r.h && abs(last.rect.x + last.rect.w - r.x) < 0.001 {
			last.rect.w = r.x + r.w - last.rect.x
			return
		}
	}
	radius := r.w / 2 if round else 0
	append(list, Pending{command = gfx.Cmd_Rect{rect = r, radii = {radius, radius, radius, radius}, fill = color}})
}

@(private = "file")
cell_foreground :: proc(b: ^Row_Builder, cell: ^terminal.Frame_Cell) -> gfx.Color {
	if !cell.selected do return terminal.to_gfx_color(cell.fg)
	if fg, ok := b.style.selection_foreground.?; ok do return fg
	if b.style.minimum_contrast <= 1 do return terminal.to_gfx_color(cell.fg)
	if code, ok := only_rune(cell.text); ok && is_custom_glyph(code) do return terminal.to_gfx_color(cell.fg)
	// Text has to stay readable on the selection too.
	bg := to_rgb(blend(terminal.to_gfx_color(cell.bg) if cell.has_bg else b.style.background, b.style.selection))
	if !b.has_last || b.last_fg != cell.fg || b.last_bg != bg {
		b.has_last, b.last_fg, b.last_bg = true, cell.fg, bg
		b.last_result = terminal.ensure_contrast(bg, cell.fg, b.style.minimum_contrast)
	}
	return terminal.to_gfx_color(b.last_result)
}

@(private = "file")
face_of :: proc(cell: ^terminal.Frame_Cell) -> Font_Face {
	return Font_Face((1 if cell.bold else 0) | (2 if cell.italic else 0))
}

@(private = "file")
add_glyph :: proc(b: ^Row_Builder, layer: Layer, glyph: gfx.Glyph, x: f32, color: gfx.Color) {
	list := &b.lists[layer]
	g := glyph
	g.pos.x += x
	if len(list) > 0 {
		last := &list[len(list) - 1]
		if c, ok := last.command.(gfx.Cmd_Glyphs); ok && c.color == color && last.start + last.count == len(b.glyphs) {
			append(&b.glyphs, g)
			last.count += 1
			return
		}
	}
	append(&b.glyphs, g)
	append(list, Pending{command = gfx.Cmd_Glyphs{origin = {0, points_of(b, f32(b.f.baseline))}, color = color}, start = len(b.glyphs) - 1, count = 1})
}

@(private = "file")
text_cell :: proc(b: ^Row_Builder, layer: Layer, column: int, cell: ^terminal.Frame_Cell, code: rune, color: gfx.Color) {
	shaped := fonts_shape(b.f, face_of(cell), cell.text)
	x := points_of(b, f32(column * b.f.cell.x + b.f.character_offset.x))
	cell_width := points_of(b, f32(b.f.cell.x))
	if b.f.options.rescale_overlapping_glyphs && cell.width == 1 && code > 0xff && shaped.width * b.f.scale > math.ceil(f32(b.f.cell.x) * 1.5) && may_rescale(code) {
		factor := cell_width / shaped.width
		append(&b.lists[layer], Pending{command = gfx.Cmd_Push_Transform{{factor, 0, 0, 1, x, 0}}})
		for g in shaped.glyphs do add_glyph(b, layer, g, 0, color)
		append(&b.lists[layer], Pending{command = gfx.Cmd_Pop_Transform{}})
		return
	}
	for g in shaped.glyphs do add_glyph(b, layer, g, x, color)
}

// Emoji and icons of patched fonts are meant to overlap.
@(private = "file")
may_rescale :: proc(code: rune) -> bool {
	switch code {
	case 0x1f300 ..= 0x1f5ff, 0x1f600 ..= 0x1f64f, 0x1f680 ..= 0x1f6ff, 0x1f900 ..= 0x1f9ff, 0x2600 ..= 0x26ff, 0x2700 ..= 0x27bf, 0xfe00 ..= 0xfe0f, 0x1f1e6 ..= 0x1f1ff: return false
	case 0xe000 ..= 0xf8ff, 0xf0000 ..= 0x10fffd: return false
	}
	return true
}

@(private = "file")
joins :: proc(first, b: ^terminal.Frame_Cell, f: ^Fonts) -> bool {
	if b.width == 0 do return true
	if b.text == "" || b.text == " " || b.invisible || b.bold != first.bold || b.italic != first.italic do return false
	if code, ok := only_rune(b.text); ok && !f.options.no_custom_glyphs && is_custom_glyph(code) do return false
	return true
}

@(private = "file")
ligature_run :: proc(b: ^Row_Builder, cells: []terminal.Frame_Cell, start, end: int) {
	text := strings.builder_make(context.temp_allocator)
	column_of := make([dynamic]int, context.temp_allocator) // by UTF-16 offset
	for x in start ..< end do for r in cells[x].text {
		strings.write_rune(&text, r)
		append(&column_of, x)
		if utf8.rune_size(r) == 4 do append(&column_of, x)
	}
	shaped := fonts_shape(b.f, face_of(&cells[start]), strings.to_string(text))
	// Every cluster moves from its natural place to its cell.
	pen, cluster_start: f32
	cluster := -1
	for g in shaped.glyphs {
		if g.cluster != cluster do cluster, cluster_start = g.cluster, pen
		pen += g.advance
		if g.cluster < 0 || g.cluster >= len(column_of) do continue
		x := column_of[g.cluster]
		if cells[x].invisible do continue
		layer := Layer.Blinking if cells[x].blink else .Text
		add_glyph(b, layer, g, points_of(b, f32(x * b.f.cell.x + b.f.character_offset.x)) - cluster_start, cell_foreground(b, &cells[x]))
	}
}

@(private = "file")
custom_glyph :: proc(b: ^Row_Builder, layer: Layer, code: rune, column, row: int, cell: ^terminal.Frame_Cell, color: gfx.Color) {
	width := max(1, int(cell.width))
	shape := fonts_custom_shape(b.f, code, width)
	left := column * b.f.cell.x
	for r in shape.rects do rect(b, layer, left + int(r.x), int(r.y), int(r.w), int(r.h), color)
	for r in shape.dots do rect(b, layer, left + int(r.x), int(r.y), int(r.w), int(r.h), color, true)
	for pattern in shape.patterns {
		area := gfx.Rect{points_of(b, f32(left)), 0, points_of(b, f32(width * b.f.cell.x)), points_of(b, f32(b.f.cell.y))}
		texture := fonts_pattern_texture(b.f, pattern, width, column, row)
		append(&b.lists[layer], Pending{command = gfx.Cmd_Image{rect = area, uv = {0, 0, 1, 1}, texture = texture, tint = color}})
	}
	for polygon in shape.polygons {
		start, contours := len(b.points), len(b.contours)
		for p in polygon.points do append(&b.points, gfx.Vec2{points_of(b, f32(left) + p.x), points_of(b, p.y)})
		append(&b.contours, ..polygon.contours)
		fill := color
		if polygon.background do fill = terminal.to_gfx_color(cell.bg) if cell.has_bg else b.style.background
		append(&b.lists[layer], Pending{gfx.Cmd_Path{color = fill}, start, len(polygon.points), contours, len(polygon.contours)})
	}
}

@(private = "file")
horizontal_line :: proc(b: ^Row_Builder, layer: Layer, x, top, width, thickness: int, color: gfx.Color, style: gfx.Line_Style) {
	// Lines of neighbours join, so that dashes and waves do not start again in each cell.
	from := gfx.Vec2{points_of(b, f32(x)), points_of(b, f32(top) + f32(thickness) / 2)}
	to := gfx.Vec2{points_of(b, f32(x + width)), from.y}
	stroke := points_of(b, f32(b.f.line_width))
	list := &b.lists[layer]
	#reverse for &p in list {
		last, ok := &p.command.(gfx.Cmd_Line)
		if !ok do continue
		if last.color == color && last.style == style && last.width == stroke && last.from.y == from.y && abs(last.to.x - from.x) < 0.001 {
			last.to.x = to.x
			return
		}
		break
	}
	append(list, Pending{command = gfx.Cmd_Line{from, to, stroke, color, style}})
}

@(private = "file")
underlines :: proc(b: ^Row_Builder, layer: Layer, column: int, cell: ^terminal.Frame_Cell, fg: gfx.Color) {
	style := gfx.Line_Style.Solid
	tall := false
	color := terminal.to_gfx_color(cell.underline_color)
	switch cell.underline {
	case .None:
		if !cell.has_link do return
		style, color = .Dashed, fg // links of programs are always marked
	case .Single:
	case .Double: style, tall = .Double, true
	case .Curly:  style, tall = .Wavy, true
	case .Dotted: style = .Dotted
	case .Dashed: style = .Dashed
	}
	f := b.f
	if cell.underline_color == cell.fg do color = fg
	thickness := f.line_width * (3 if tall else 1)
	top := min(f.baseline + f.line_width, f.cell.y - thickness)
	horizontal_line(b, layer, column * f.cell.x, max(top, 0), max(1, int(cell.width)) * f.cell.x, thickness, color, style)
}

@(private = "file")
lines_over_text :: proc(b: ^Row_Builder, layer: Layer, column: int, cell: ^terminal.Frame_Cell, fg: gfx.Color) {
	f := b.f
	width := max(1, int(cell.width)) * f.cell.x
	if cell.overline do rect(b, layer, column * f.cell.x, 0, width, f.line_width, fg)
	if cell.strikethrough {
		top := f.character_offset.y + (f.character.y - f.line_width) / 2
		rect(b, layer, column * f.cell.x, top, width, f.line_width, fg)
	}
}
