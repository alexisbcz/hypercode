// Decodes pictures; see gfx.picture_load for the formats. Runs on a worker thread.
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
	pixels, w, h := gfx.picture_load(bytes, allocator) or_return
	out = {pixels, w, h, f64(w), f64(h)}
	if max(w, h) <= limit do return out, true
	defer delete(pixels, allocator)
	out.pixels, out.width, out.height = gfx.picture_shrink(pixels, w, h, limit, allocator) or_return
	return out, true
}
