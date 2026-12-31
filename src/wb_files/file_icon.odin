// Written for Hypercode; the icons are those of package `icons`, chosen like in the tabs of the editors.
// The icon of a file in an element of 16 pixels: a drawing of ours on a canvas, or the one of an installed icon theme.
package wb_files

import "hc:base"
import "hc:dom"
import ec "hc:editor_common"
import "hc:gfx"
import "hc:icons"
import wb "hc:workbench"

@(private = "file")
SIZE :: 16

// Keep it at the same address as long as the elements exist.
@(private)
File_Icon :: struct {
	canvas: ^dom.Element,
	themed: ^dom.Element,
	icon:   ^icons.File_Icon,
}

@(private)
file_icon_init :: proc(v: ^File_Icon, parent: ^dom.Element) {
	v.canvas = wb.sh_append(parent, "file-icon", "canvas")
	dom.set_attribute(v.canvas, "aria-hidden", "true")
	dom.canvas_set_painter(v.canvas, v, paint)
	v.themed = wb.sh_append(parent, "file-icon", "span")
	dom.set_attribute(v.themed, "aria-hidden", "true")
}

@(private)
file_icon_set :: proc(v: ^File_Icon, w: ^wb.Workbench, uri: base.Uri) {
	info := wb.application_icon_theme()
	wb.sh_show(v.canvas, info.built_in)
	wb.sh_show(v.themed, !info.built_in && info.has_file_icons)
	if !info.built_in {
		themed_icon_show(v.themed, w, uri, .File, false)
		return
	}
	icon := ec.get_file_icon(w.editor_services.models, w.editor_services.languages, uri)
	if icon == v.icon do return
	v.icon = icon
	dom.canvas_commit(v.canvas)
}

// Fills an empty element once; nothing needs to stay.
@(private)
file_icon_draw :: proc(parent: ^dom.Element, w: ^wb.Workbench, uri: base.Uri) {
	info := wb.application_icon_theme()
	if !info.built_in && !info.has_file_icons do return
	el := wb.sh_append(parent, "file-icon", "canvas" if info.built_in else "span")
	dom.set_attribute(el, "aria-hidden", "true")
	dom.style_set(el, .Width, "16px")
	dom.style_set(el, .Height, "16px")
	dom.style_set(el, .Flex_Shrink, "0")
	if info.built_in do dom.canvas_set_painter(el, ec.get_file_icon(w.editor_services.models, w.editor_services.languages, uri), paint_icon)
	else do themed_icon_show(el, w, uri, .File, false)
}

// The icon of the installed theme, or nothing.
@(private)
themed_icon_show :: proc(el: ^dom.Element, w: ^wb.Workbench, uri: base.Uri, kind: wb.File_Icon_Kind, expanded: bool) {
	language := ec.detect_language_id(w.editor_services.models, w.editor_services.languages, uri) if kind == .File else ""
	icon, ok := wb.application_file_icon(uri.path, kind, expanded, language)
	if ok do wb.themed_icon_apply(el, icon)
	else do wb.themed_icon_apply(el, nil)
}

@(private = "file")
shapes: map[^icons.Icon]^icons.Icon_Shape // as many as there are icons

@(private = "file")
paint :: proc(data: rawptr, c: ^dom.Canvas_Context) {paint_icon((^File_Icon)(data).icon, c)}

@(private = "file")
paint_icon :: proc(data: rawptr, c: ^dom.Canvas_Context) {
	icon := (^icons.File_Icon)(data)
	style := c.el.style
	if icon == nil || style == nil do return
	drawing := icons.icon_get(icon.icon)
	if drawing == nil do return
	if shapes.allocator.procedure == nil do shapes.allocator = heap()
	shape, known := shapes[drawing]
	if !known {
		shape = new(icons.Icon_Shape, heap())
		shape^ = icons.icon_flatten(drawing, SIZE, allocator = heap())
		shapes[drawing] = shape
	}
	dark := style.scheme_dark && (!style.scheme_light || c.el.doc.dark)
	append(c.out, gfx.Cmd_Push_Transform{{1, 0, 0, 1, c.x, c.y}})
	for path in shape.paths {
		append(c.out, gfx.Cmd_Path{points = path.points, contours = path.contours, color = gfx.Color(icons.file_icon_path_color(icon, path, dark)), even_odd = path.even_odd})
	}
	append(c.out, gfx.Cmd_Pop_Transform{})
}
