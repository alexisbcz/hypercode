// What a canvas shows, as a list of rectangles and labels that is painted with vector commands. It takes the place of upstream's
// `RecordedFrame` and `RowSignatures` (viewParts/minimap/minimapDirtyRows.ts) and of the 2D contexts of the overview rulers: a frame
// that equals the previous one is not painted again.
package editor_browser

import "hc:base"
import "hc:dom"
import "hc:gfx"

@(private)
Canvas_Frame_Item :: struct {
	x, y, w, h: f64, // canvas pixels; (x, y) is the start of the baseline of a label
	color:      dom.Color,
	text:       string16, // of a label, owned; "" for a rectangle
}

// Must stay at its address while the canvas lives.
@(private)
Canvas_Frame :: struct {
	canvas:        ^dom.Element, // borrowed
	width, height: int, // in canvas pixels
	text_scale:    [2]f64, // of labels; their font is that of the canvas element
	items:         [dynamic]Canvas_Frame_Item,
	previous:      [dynamic]Canvas_Frame_Item,
}

@(private)
canvas_frame_init :: proc(f: ^Canvas_Frame, canvas: ^dom.Element) {
	f^ = {canvas = canvas, text_scale = {1, 1}}
	f.items.allocator = context.allocator
	f.previous.allocator = context.allocator
	dom.canvas_set_painter(canvas, f, paint)
}

// Call it before or after the canvas is destroyed.
@(private)
canvas_frame_destroy :: proc(f: ^Canvas_Frame) {
	clear_items(&f.items)
	clear_items(&f.previous)
	delete(f.items)
	delete(f.previous)
	f^ = {}
}

// The size of the backing store. A new size empties the canvas.
@(private)
canvas_frame_set_size :: proc(f: ^Canvas_Frame, width, height: int) {
	if f.width == width && f.height == height do return
	f.width, f.height = width, height
	clear_items(&f.items)
	dom.canvas_set_painter(f.canvas, f, paint)
}

@(private = "file")
clear_items :: proc(items: ^[dynamic]Canvas_Frame_Item) {
	for item in items do delete(item.text, items.allocator)
	clear(items)
}

@(private)
canvas_frame_begin :: proc(f: ^Canvas_Frame) {
	f.items, f.previous = f.previous, f.items
	clear_items(&f.items)
}

@(private)
canvas_frame_rect :: proc(f: ^Canvas_Frame, x, y, w, h: f64, color: dom.Color) {
	if w > 0 && h > 0 && color.a > 0 do append(&f.items, Canvas_Frame_Item{x, y, w, h, color, ""})
}

@(private)
canvas_frame_text :: proc(f: ^Canvas_Frame, x, y: f64, text: string16, color: dom.Color) {
	if len(text) == 0 do return
	units := make([]u16, len(text), f.items.allocator)
	copy(units, base.text_units(text))
	append(&f.items, Canvas_Frame_Item{x, y, 0, 0, color, string16(units)})
}

// Paints the canvas again if the frame differs from the previous one.
@(private)
canvas_frame_end :: proc(f: ^Canvas_Frame) {
	if len(f.items) == len(f.previous) {
		same := true
		for item, i in f.items do if item != f.previous[i] {
			same = false
			break
		}
		if same do return
	}
	dom.canvas_set_painter(f.canvas, f, paint)
}

@(private = "file")
paint :: proc(data: rawptr, c: ^dom.Canvas_Context) {
	f := cast(^Canvas_Frame)data
	if f.width <= 0 || f.height <= 0 do return
	sx, sy := c.width / f64(f.width), c.height / f64(f.height)
	for item in f.items {
		if len(item.text) == 0 {
			dom.ctx_fill_rect(c, item.x * sx, item.y * sy, item.w * sx, item.h * sy, item.color)
			continue
		}
		x, y := item.x * sx, item.y * sy
		if abs(f.text_scale.x - 1) < 0.001 && abs(f.text_scale.y - 1) < 0.001 {
			dom.ctx_fill_text(c, item.text, x, y, item.color)
			continue
		}
		// Scale around the start of the baseline
		tx, ty := c.x + f32(x), c.y + f32(y)
		a, d := f32(f.text_scale.x), f32(f.text_scale.y)
		append(c.out, gfx.Cmd_Push_Transform{{a, 0, 0, d, tx - a * tx, ty - d * ty}})
		dom.ctx_fill_text(c, item.text, x, y, item.color)
		append(c.out, gfx.Cmd_Pop_Transform{})
	}
}
