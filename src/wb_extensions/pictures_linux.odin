// Makes a small PNG of any picture that gfx.picture_load can read. For worker threads.
package wb_extensions

import "base:runtime"
import "core:hash"
import "hc:gfx"

// The first picture of the file, at most `size` pixels wide and high.
@(private)
picture_convert :: proc(bytes: []u8, size: int, allocator: runtime.Allocator) -> (png: []u8, ok: bool) {
	pixels, w, h := gfx.picture_load(bytes, allocator) or_return
	defer delete(pixels, allocator)
	small, nw, nh := gfx.picture_shrink(pixels, w, h, size, allocator) or_return
	defer delete(small, allocator)
	return png_of(small, nw, nh, allocator), true
}

// Not compressed: the pictures are small, and the result only goes to a cache.
@(private = "file")
png_of :: proc(pixels: []u8, w, h: int, allocator: runtime.Allocator) -> []u8 {
	be :: proc(out: ^[dynamic]u8, v: u32) { append(out, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)) }
	chunk :: proc(out: ^[dynamic]u8, kind: string, data: []u8) {
		be(out, u32(len(data)))
		start := len(out)
		append(out, kind)
		append(out, ..data)
		be(out, hash.crc32(out[start:]))
	}
	raw := make([dynamic]u8, 0, (w * 4 + 1) * h, allocator)
	defer delete(raw)
	for y in 0 ..< h {
		append(&raw, 0) // no filter
		append(&raw, ..pixels[y * w * 4:][:w * 4])
	}
	BLOCK :: 65535
	packed := make([dynamic]u8, 0, len(raw) + len(raw) / BLOCK * 5 + 16, allocator)
	defer delete(packed)
	append(&packed, 0x78, 0x01)
	for at := 0; at < len(raw); at += BLOCK {
		n := min(len(raw) - at, BLOCK)
		append(&packed, 1 if at + n == len(raw) else 0, u8(n), u8(n >> 8), ~u8(n), ~u8(n >> 8))
		append(&packed, ..raw[at:][:n])
	}
	be(&packed, hash.adler32(raw[:]))

	out := make([dynamic]u8, 0, len(packed) + 64, allocator)
	append(&out, "\x89PNG\r\n\x1a\n")
	head := make([dynamic]u8, 0, 13, allocator)
	defer delete(head)
	be(&head, u32(w))
	be(&head, u32(h))
	append(&head, 8, 6, 0, 0, 0)
	chunk(&out, "IHDR", head[:])
	chunk(&out, "IDAT", packed[:])
	chunk(&out, "IEND", nil)
	return out[:]
}
