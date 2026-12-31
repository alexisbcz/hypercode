// Ported from vscode/src/vs/editor/browser/viewParts/minimap/minimapCharRendererFactory.ts (MIT)
package editor_browser

import "base:runtime"
import "core:math"
import "core:strings"

@(private = "file")
last_created: Minimap_Char_Renderer
@(private = "file")
last_font_family: string

// The character renderer for a scale. The last one is kept, so switching between editors costs nothing. Main thread only;
// borrowed until the next call with other arguments.
@(private)
minimap_char_renderer_factory_create :: proc(scale: int, font_family: string) -> ^Minimap_Char_Renderer {
	if last_created.scale == scale && last_font_family == font_family do return &last_created
	heap := runtime.heap_allocator()
	minimap_char_renderer_destroy(&last_created, heap)
	delete(last_font_family, heap)
	last_font_family = strings.clone(font_family, heap)
	switch scale {
	case 1: minimap_char_renderer_init(&last_created, PREBAKED_MINIMAP_1[:], scale, heap)
	case 2: minimap_char_renderer_init(&last_created, PREBAKED_MINIMAP_2[:], scale, heap)
	case:
		// One coverage byte per pixel, all characters side by side.
		sample := make([]u8, MINIMAP_CHAR_COUNT * MINIMAP_SAMPLED_CHAR_WIDTH * MINIMAP_SAMPLED_CHAR_HEIGHT, context.temp_allocator)
		minimap_os_sample_font(font_family, sample)
		minimap_char_renderer_init(&last_created, downsample(sample, scale), scale, heap)
	}
	return &last_created
}

@(private = "file")
downsample_char :: proc(source: []u8, source_offset: int, dest: []f64, scale: int) -> (brightest: f64) {
	width := MINIMAP_BASE_CHAR_WIDTH * scale
	height := MINIMAP_BASE_CHAR_HEIGHT * scale
	target := 0
	// This is essentially an ad-hoc rescaling algorithm. Standard approaches like bicubic interpolation are awesome for scaling
	// between image sizes, but don't work so well when scaling to very small pixel values: we end up with blurry, indistinct forms.
	//
	// The approach taken here is mapping each source pixel to the target pixels, taking the weighted values for all pixels in
	// each, and averaging them out. Finally we apply an intensity boost in `downsample`, since at the smallest pixel sizes
	// there's more black space, which causes characters to be much less distinct.
	for y in 0 ..< height {
		// 1. For this destination pixel, get the source pixels from (x1, y1) to the next pixel (x2, y2)
		source_y1 := f64(y) / f64(height) * MINIMAP_SAMPLED_CHAR_HEIGHT
		source_y2 := f64(y + 1) / f64(height) * MINIMAP_SAMPLED_CHAR_HEIGHT
		for x in 0 ..< width {
			source_x1 := f64(x) / f64(width) * MINIMAP_SAMPLED_CHAR_WIDTH
			source_x2 := f64(x + 1) / f64(width) * MINIMAP_SAMPLED_CHAR_WIDTH
			// 2. Sample all of them, summing them up and weighting them. Similar to bilinear interpolation.
			value, samples: f64
			for sy := source_y1; sy < source_y2; sy += 1 {
				row := source_offset + int(math.floor(sy)) * MINIMAP_CHAR_COUNT * MINIMAP_SAMPLED_CHAR_WIDTH
				y_balance := 1 - (sy - math.floor(sy))
				for sx := source_x1; sx < source_x2; sx += 1 {
					x_balance := 1 - (sx - math.floor(sx))
					weight := x_balance * y_balance
					samples += weight
					value += f64(source[row + int(math.floor(sx))]) * weight
				}
			}
			final := value / samples
			brightest = max(brightest, final)
			dest[target] = math.floor(final)
			target += 1
		}
	}
	return
}

@(private = "file")
downsample :: proc(data: []u8, scale: int) -> []u8 {
	pixels_per_character := MINIMAP_BASE_CHAR_HEIGHT * scale * MINIMAP_BASE_CHAR_WIDTH * scale
	values := make([]f64, pixels_per_character * MINIMAP_CHAR_COUNT, context.temp_allocator)
	brightest: f64
	for i in 0 ..< MINIMAP_CHAR_COUNT {
		brightest = max(brightest, downsample_char(data, i * MINIMAP_SAMPLED_CHAR_WIDTH, values[i * pixels_per_character:], scale))
	}
	adjust := 255 / brightest if brightest > 0 else 1
	result := make([]u8, len(values), context.temp_allocator)
	for v, i in values do result[i] = u8(clamp(math.round(v * adjust), 0, 255))
	return result
}
