// Ported from pierrecomputer/pierre/packages/trees/src/components/Icon.tsx (Apache-2.0)
// The element of an icon. Upstream references a symbol of a sprite sheet; here a canvas fills the outlines of package `icons` in
// the current text color. The outlines are flattened once per icon and size.
package trees

import "base:runtime"
import "core:unicode/utf16"
import "hc:dom"
import "hc:gfx"
import "hc:icons"

@(private = "file")
Shape_Key :: struct {
	icon: ^icons.Icon,
	size: f32,
}

// Never freed: a few hundred small shapes.
@(private = "file")
shapes: map[Shape_Key]^icons.Icon_Shape

@(private = "file")
shape_get :: proc(icon: ^icons.Icon, size: f32) -> ^icons.Icon_Shape {
	key := Shape_Key{icon, size}
	if shape, ok := shapes[key]; ok do return shape
	heap := runtime.heap_allocator()
	if shapes.allocator.procedure == nil do shapes.allocator = heap
	shape := new(icons.Icon_Shape, heap)
	shape^ = icons.icon_flatten(icon, size, allocator = heap)
	shapes[key] = shape
	return shape
}

// Its address must not change while the element exists.
@(private)
Icon_View :: struct {
	canvas:  ^dom.Element, // for shapes, or nil
	glyph:   ^dom.Element, // for Codicons, or nil
	current: Resolved_Icon, // `color` is not kept
	color:   bool, // an inline color is set
}

// Shows an icon as a child of `parent`, before `ref`. The elements stay for the next icon.
@(private)
icon_view_update :: proc(v: ^Icon_View, parent: ^dom.Element, icon: Resolved_Icon, ref: ^dom.Node = nil) {
	wants_glyph := icon.drawing == .Codicon
	if wants_glyph && v.glyph == nil {
		v.glyph = dom.create_element(parent.doc, "span")
		dom.set_attribute(v.glyph, "aria-hidden", "true")
		dom.set_attribute(v.glyph, "data-icon-codicon", "")
		dom.insert_before(parent, v.glyph, ref)
	}
	if !wants_glyph && v.canvas == nil {
		v.canvas = dom.create_element(parent.doc, "canvas")
		dom.set_attribute(v.canvas, "aria-hidden", "true")
		dom.canvas_set_painter(v.canvas, v, paint_icon)
		dom.insert_before(parent, v.canvas, ref)
	}
	if v.canvas != nil do dom.toggle_attribute(v.canvas, "hidden", icon.drawing == .None || wants_glyph)
	if v.glyph != nil do dom.toggle_attribute(v.glyph, "hidden", !wants_glyph)
	previous := v.current
	v.current = icon
	v.current.color = ""
	if icon.drawing == .None do return

	el := v.glyph if wants_glyph else v.canvas
	set_or_remove_attribute(el, "data-icon-name", ICON_SLOT_NAME[icon.slot])
	dom.style_set_px(el, .Width, icon.width)
	dom.style_set_px(el, .Height, icon.height)
	if wants_glyph {
		dom.style_set_px(el, .Font_Size, icon.height)
		units: [2]u16
		dom.set_text(el, string16(units[:utf16.encode(units[:], {icon.codicon})]))
	} else if v.current != previous {
		dom.canvas_commit(el)
	}
	if icon.color != "" do dom.style_set(el, .Color, icon.color)
	else if v.color do dom.style_remove(el, .Color)
	v.color = icon.color != ""
}

@(private)
set_or_remove_attribute :: proc(el: ^dom.Element, name, value: string) {
	if value == "" do dom.remove_attribute(el, name)
	else do dom.set_attribute(el, name, value)
}

@(private = "file")
paint_icon :: proc(data: rawptr, c: ^dom.Canvas_Context) {
	v := cast(^Icon_View)data
	icon := &v.current
	style := c.el.style
	if style == nil do return
	#partial switch icon.drawing {
	case .Dot:
		size := min(c.width, c.height)
		dom.ctx_fill_rect(c, (c.width - size) / 2, (c.height - size) / 2, size, size, style.color, size / 2)
	case .Shape:
		// Fits the view box into the element, centered, like the SVG default.
		aspect := f64(icon.icon.width) / f64(icon.icon.height)
		height := min(c.height, c.width / aspect)
		if height <= 0 do return
		x, y := c.x + f32((c.width - height * aspect) / 2), c.y + f32((c.height - height) / 2)
		shape := shape_get(icon.icon, f32(height))
		dark := style.scheme_dark && (!style.scheme_light || c.el.doc.dark)
		// The commands refer to the cached outlines, which stay in place.
		append(c.out, gfx.Cmd_Push_Transform{{1, 0, 0, 1, x, y}})
		for path in shape.paths {
			color := style.color
			color.a *= path.opacity
			if icon.file_icon != nil {
				if icon.colored do color = gfx.Color(icons.file_icon_path_color(icon.file_icon, path, dark))
				else do color.a *= icon.file_icon.opacity
			}
			append(c.out, gfx.Cmd_Path{points = path.points, contours = path.contours, color = color, even_odd = path.even_odd})
		}
		append(c.out, gfx.Cmd_Pop_Transform{})
	}
}
