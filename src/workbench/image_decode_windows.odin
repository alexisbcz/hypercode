// Decodes pictures with the Windows Imaging Component: PNG, JPEG, GIF, BMP, TIFF, ICO, ICNS; WebP, HEIC and AVIF where Windows has the codec.
// Runs on a worker thread.
package workbench

import "base:runtime"
import "hc:gfx"

@(private)
Decoded_Image :: struct {
	pixels:                       []u8, // straight RGBA, owned by the allocator; at most `limit` pixels wide or high
	width, height:                int,
	natural_width, natural_height: f64,
}

@(private)
image_decode :: proc(bytes: []u8, limit: int, allocator: runtime.Allocator) -> (out: Decoded_Image, ok: bool) {
	p := gfx.picture_decode(bytes, limit, largest = true, allocator = allocator) or_return
	return {p.pixels, p.width, p.height, f64(p.natural_width), f64(p.natural_height)}, true
}
