// Makes a small PNG of any picture that gfx.picture_decode can read. For worker threads.
package wb_extensions

import "base:runtime"
import "hc:gfx"

@(private = "file")
MAX_PIXELS :: 100_000_000

// The first picture of the file, at most `size` pixels wide and high.
@(private)
picture_convert :: proc(bytes: []u8, size: int, allocator: runtime.Allocator) -> (png: []u8, ok: bool) {
	p := gfx.picture_decode(bytes, size, largest = false, max_side = 65_536, max_pixels = MAX_PIXELS, allocator = allocator) or_return
	defer delete(p.pixels, allocator)
	return gfx.picture_encode_png(p.pixels, p.width, p.height, allocator)
}
