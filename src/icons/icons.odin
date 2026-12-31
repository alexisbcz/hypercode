// Ported from pierre-icons/src and pierre-vscode-icons/scripts/build-icon-theme.mjs (Apache-2.0)
// The icons of the application: Pierre's stable set, its beta set and its file icons. Codicons are a font, see base.
//
// Names are those of the SVG files:
//   "IconCheck"                      stable set, 16 units high
//   "beta/IconCalendar/outline-16"   beta set: outline, fill or duo, drawn for 12, 16 or 24 points; see beta_icon_get
//   "file/lang-rust"                 file icons; see file_icon_for_path
// Shapes are embedded in a compact binary form (scripts/gen/icons_tables.py) and flattened on demand. icon_flatten returns
// what gfx.Cmd_Path needs; cache its result per icon and size.
package icons

import "base:runtime"
import "core:fmt"
import "core:slice"

Icon :: struct {
	name:          string,
	width, height: u8, // of the view box
	offset:        u32, // into the embedded shapes
}

// nil if there is no such icon.
icon_get :: proc(name: string) -> ^Icon {
	i, ok := slice.binary_search_by(ICONS[:], name, proc(icon: Icon, name: string) -> slice.Ordering {return slice.cmp(icon.name, name)})
	return &ICONS[i] if ok else nil
}

Beta_Style :: enum u8 {
	Outline,
	Fill,
	Duo,
}

// `name` is e.g. "IconCalendar", `size` 12, 16 or 24. nil if the set has no such drawing.
beta_icon_get :: proc(name: string, style := Beta_Style.Outline, size := 16) -> ^Icon {
	STYLES :: [Beta_Style]string{.Outline = "outline", .Fill = "fill", .Duo = "duo"}
	styles := STYLES
	buffer: [128]u8
	return icon_get(fmt.bprintf(buffer[:], "beta/%s/%s-%d", name, styles[style], size))
}

// Two-tone icons have separate layers that can be colored independently.
Icon_Layer :: enum u8 {
	Main,
	Foreground,
	Background,
}

// Opacity falls linearly from 1 at `from` to 0 at `to`.
Icon_Gradient :: struct {
	from, to: [2]f32,
}

Icon_Path :: struct {
	points:   [][2]f32,
	contours: []int, // index of each contour's first point, starts with 0
	even_odd: bool, // else nonzero winding
	opacity:  f32,
	layer:    Icon_Layer,
	gradient: Maybe(Icon_Gradient),
}

// Paths in painting order, all to be filled with the icon's color.
Icon_Shape :: struct {
	size:       [2]f32,
	paths:      []Icon_Path,
	all_points: [dynamic][2]f32, // the paths' slices point into these
	contours:   [dynamic]int,
}

@(private = "file")
FLAG_EVEN_ODD :: 1
@(private = "file")
FLAG_FOREGROUND :: 2
@(private = "file")
FLAG_BACKGROUND :: 4
@(private = "file")
FLAG_GRADIENT :: 8

@(private = "file")
read_i16 :: proc(at: ^int) -> f32 {
	value := i16(u16(BLOB[at^]) | u16(BLOB[at^ + 1]) << 8)
	at^ += 2
	return f32(value)
}

@(private = "file")
read_u16 :: proc(at: ^int) -> int {
	value := int(BLOB[at^]) | int(BLOB[at^ + 1]) << 8
	at^ += 2
	return value
}

@(private = "file")
read_point :: proc(at: ^int) -> [2]f32 {
	x := read_i16(at)
	return {x, read_i16(at)} / 1000
}

// The outlines of an icon that is `size` points high, with its top-left corner at `origin`; the width follows the view box.
// `tolerance` is the largest deviation of curves in points: use about 0.1 / backing scale. Free with icon_shape_destroy.
icon_flatten :: proc(icon: ^Icon, size: f32 = 16, origin := [2]f32{}, tolerance: f32 = 0.05, allocator := context.allocator) -> (shape: Icon_Shape) {
	scale := size / f32(icon.height)
	shape.size = {f32(icon.width) * scale, size}
	at := int(icon.offset)
	shape.paths = make([]Icon_Path, int(BLOB[at]), allocator)
	at += 1

	outline: Outline
	outline_init(&outline, allocator)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	Range :: struct {point, contour: int}
	ranges := make([]Range, len(shape.paths) + 1, context.temp_allocator)
	for &path, i in shape.paths {
		flags := BLOB[at]
		path.even_odd = flags & FLAG_EVEN_ODD != 0
		path.opacity = f32(BLOB[at + 1]) / 100
		if flags & FLAG_FOREGROUND != 0 do path.layer = .Foreground
		if flags & FLAG_BACKGROUND != 0 do path.layer = .Background
		at += 2
		length := read_u16(&at)
		if flags & FLAG_GRADIENT != 0 {
			from := read_point(&at)
			to := read_point(&at)
			path.gradient = Icon_Gradient{from * scale + origin, to * scale + origin}
		}
		b := path_builder_create(&outline, scale, origin, tolerance)
		for end := at + length; at < end; {
			command := BLOB[at]
			at += 1
			switch command {
			case 'M': path_move_to(&b, read_point(&at))
			case 'L': path_line_to(&b, read_point(&at))
			case 'H': path_line_to(&b, {read_i16(&at) / 1000, b.current.y})
			case 'V': path_line_to(&b, {b.current.x, read_i16(&at) / 1000})
			case 'Q':
				c := read_point(&at)
				path_quad_to(&b, c, read_point(&at))
			case 'C':
				c1 := read_point(&at)
				c2 := read_point(&at)
				path_cubic_to(&b, c1, c2, read_point(&at))
			case 'A':
				rx := f32(read_u16(&at)) / 500
				ry := f32(read_u16(&at)) / 500
				rotation := read_i16(&at) / 10
				arc := BLOB[at]
				at += 1
				path_arc_to(&b, {rx, ry}, rotation, arc & 1 != 0, arc & 2 != 0, read_point(&at))
			case 'Z': path_close(&b)
			case: panic("corrupt icon data")
			}
		}
		path_finish(&b)
		ranges[i + 1] = {len(outline.points), len(outline.contours)}
	}

	// The arrays no longer move: hand out slices, with contour starts relative to their path.
	for &path, i in shape.paths {
		from, to := ranges[i], ranges[i + 1]
		path.points = outline.points[from.point:to.point]
		path.contours = outline.contours[from.contour:to.contour]
		for &start in path.contours do start -= from.point
	}
	shape.all_points = outline.points
	shape.contours = outline.contours
	return
}

icon_shape_destroy :: proc(shape: ^Icon_Shape, allocator := context.allocator) {
	delete(shape.paths, allocator)
	delete(shape.all_points)
	delete(shape.contours)
	shape^ = {}
}
