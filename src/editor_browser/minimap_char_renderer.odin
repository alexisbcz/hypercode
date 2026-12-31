// Ported from vscode/src/vs/editor/browser/viewParts/minimap/minimapCharRenderer.ts (MIT)
package editor_browser

import ec "hc:editor_common"

// Straight-alpha RGBA pixels, row by row (`ImageData`).
@(private)
Minimap_Image :: struct {
	data:          []u8,
	width, height: int,
}

// Draws the characters of the minimap from coverage data: MINIMAP_CHAR_COUNT characters, `scale` pixels wide and 2 * scale tall.
@(private)
Minimap_Char_Renderer :: struct {
	normal: []u8, // owned
	light:  []u8, // owned; for light backgrounds
	scale:  int,
}

@(private)
minimap_char_renderer_init :: proc(r: ^Minimap_Char_Renderer, char_data: []u8, scale: int, allocator := context.allocator) {
	soften :: proc(input: []u8, ratio: f64, allocator := context.allocator) -> []u8 {
		out := make([]u8, len(input), allocator)
		for v, i in input do out[i] = u8(f64(v) * ratio)
		return out
	}
	r^ = {soften(char_data, 12.0 / 15, allocator), soften(char_data, 50.0 / 60, allocator), scale}
}

@(private)
minimap_char_renderer_destroy :: proc(r: ^Minimap_Char_Renderer, allocator := context.allocator) {
	delete(r.normal, allocator)
	delete(r.light, allocator)
	r^ = {}
}

// Like a write to a Uint8ClampedArray.
@(private = "file")
blend :: proc(background, foreground: u8, c: f32) -> u8 {
	return u8(clamp(f32(background) + (f32(foreground) - f32(background)) * c + 0.5, 0, 255))
}

// Requests outside the image draw nothing.
@(private)
minimap_char_renderer_render_char :: proc(
	r: ^Minimap_Char_Renderer,
	target: Minimap_Image,
	dx, dy: int,
	ch_code: int,
	color: [4]u8,
	foreground_alpha: u8,
	background: ec.RGBA8,
	background_alpha: u8,
	font_scale: int,
	use_lighter_font, force_1px_height: bool,
) {
	char_width := MINIMAP_BASE_CHAR_WIDTH * r.scale
	char_height := MINIMAP_BASE_CHAR_HEIGHT * r.scale
	render_height := 1 if force_1px_height else char_height
	if dx + char_width > target.width || dy + render_height > target.height do return

	char_data := r.light if use_lighter_font else r.normal
	source := minimap_get_char_index(ch_code, font_scale) * char_width * char_height
	alpha := max(foreground_alpha, background_alpha)
	k := f32(foreground_alpha) / (255 * 255)
	for y in 0 ..< render_height {
		row := target.data[((dy + y) * target.width + dx) * 4:]
		for x in 0 ..< char_width {
			c := f32(char_data[source]) * k
			source += 1
			row[x * 4 + 0] = blend(background.r, color.r, c)
			row[x * 4 + 1] = blend(background.g, color.g, c)
			row[x * 4 + 2] = blend(background.b, color.b, c)
			row[x * 4 + 3] = alpha
		}
	}
}

@(private)
minimap_char_renderer_block_render_char :: proc(
	r: ^Minimap_Char_Renderer,
	target: Minimap_Image,
	dx, dy: int,
	color: [4]u8,
	foreground_alpha: u8,
	background: ec.RGBA8,
	background_alpha: u8,
	force_1px_height: bool,
) {
	char_width := MINIMAP_BASE_CHAR_WIDTH * r.scale
	render_height := 1 if force_1px_height else MINIMAP_BASE_CHAR_HEIGHT * r.scale
	if dx + char_width > target.width || dy + render_height > target.height do return

	c := 0.5 * f32(foreground_alpha) / 255
	pixel := [4]u8 {
		blend(background.r, color.r, c),
		blend(background.g, color.g, c),
		blend(background.b, color.b, c),
		max(foreground_alpha, background_alpha),
	}
	for y in 0 ..< render_height {
		row := target.data[((dy + y) * target.width + dx) * 4:]
		for x in 0 ..< char_width {
			row[x * 4 + 0], row[x * 4 + 1], row[x * 4 + 2], row[x * 4 + 3] = pixel.r, pixel.g, pixel.b, pixel.a
		}
	}
}
