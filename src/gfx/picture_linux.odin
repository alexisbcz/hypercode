// Reads pictures into straight RGBA: BMP, TGA, QOI and Netpbm with core:image, the others with our own code.
// Any thread. The files come from anywhere, so their size is read and limited before anything is decoded.
package gfx

import "base:runtime"
import "core:bytes"
import "core:image"
import "core:image/bmp"
import "core:image/netpbm"
import "core:image/qoi"
import "core:image/tga"
import "core:slice"
import "hc:base"

@(private = "file") MAX_SIDE :: 65_536
@(private = "file") MAX_PIXELS :: 100_000_000

@(private = "file")
size_allowed :: proc(w, h: int) -> bool { return w > 0 && h > 0 && w <= MAX_SIDE && h <= MAX_SIDE && w * h <= MAX_PIXELS }

@(private = "file")
be :: proc(b: []u8, at, count: int) -> (v: int) {
	for i in 0 ..< count do v = v << 8 | int(b[at + i])
	return
}
@(private = "file")
le :: proc(b: []u8, at, count: int) -> (v: int) {
	for i in 0 ..< count do v |= int(b[at + i]) << uint(8 * i)
	return
}
@(private = "file")
starts :: proc(b: []u8, magic: string) -> bool { return len(b) >= len(magic) && string(b[:len(magic)]) == magic }

// The first picture of an animation, the largest of an icon file. `pixels` has w * h * 4 bytes.
picture_load :: proc(data: []u8, allocator := context.allocator) -> (pixels: []u8, w, h: int, ok: bool) {
	context.allocator = allocator
	b := data
	switch {
	case starts(b, "\x89PNG\r\n\x1a\n"):
		if width, height, has_size := base.png_size(b); !has_size || !size_allowed(width, height) do return
		return base.png_decode(b, MAX_PIXELS)
	case starts(b, "\xff\xd8"):
		return jpeg_load(b, size_allowed)
	case starts(b, "BM"):
		if len(b) < 26 || !size_allowed(int(i32(le(b, 18, 4))), abs(int(i32(le(b, 22, 4))))) do return
		img, err := bmp.load_from_bytes(b, {.alpha_add_if_missing})
		return converted(img, err == nil)
	case starts(b, "GIF8"):
		return gif_load(b)
	case starts(b, "\x00\x00\x01\x00"), starts(b, "\x00\x00\x02\x00"):
		return ico_load(b)
	case starts(b, "icns"):
		best: []u8
		for at := 8; at + 8 <= len(b); {
			size := be(b, at + 4, 4)
			if size < 8 || at + size > len(b) do break
			part := b[at + 8:at + size]
			if starts(part, "\x89PNG") && len(part) >= 24 && (best == nil || be(part, 16, 4) > be(best, 16, 4)) do best = part
			at += size
		}
		if best != nil do return picture_load(best)
	case starts(b, "qoif"):
		if len(b) < 14 || !size_allowed(be(b, 4, 4), be(b, 8, 4)) do return
		img, err := qoi.load_from_bytes(b, {.alpha_add_if_missing})
		return converted(img, err == nil)
	case len(b) > 2 && b[0] == 'P' && b[1] >= '1' && b[1] <= '7':
		if len(b) > MAX_PIXELS do return
		img, err := netpbm.load_from_bytes(b)
		return converted(img, err == nil)
	case len(b) >= 18 && b[1] <= 1 && (b[2] == 2 || b[2] == 3 || b[2] == 10 || b[2] == 11 || b[2] == 1 || b[2] == 9):
		if !size_allowed(le(b, 12, 2), le(b, 14, 2)) do return
		img, err := tga.load_from_bytes(b, {.alpha_add_if_missing})
		return converted(img, err == nil)
	}
	return
}

// Takes over the picture.
@(private = "file")
converted :: proc(img: ^image.Image, loaded: bool) -> (pixels: []u8, w, h: int, ok: bool) {
	if img == nil do return
	defer image.destroy(img)
	w, h = img.width, img.height
	channels, wide := img.channels, img.depth == 16
	source := bytes.buffer_to_bytes(&img.pixels)
	step := channels * (2 if wide else 1)
	if !loaded || !size_allowed(w, h) || channels < 1 || channels > 4 || (img.depth != 8 && !wide) || len(source) < w * h * step do return
	err: runtime.Allocator_Error
	pixels, err = make([]u8, w * h * 4)
	if err != nil do return
	for i in 0 ..< w * h {
		from, to := source[i * step:][:step], pixels[i * 4:][:4]
		value :: proc(from: []u8, channel: int, wide: bool) -> u8 { return u8((^u16)(&from[channel * 2])^ >> 8) if wide else from[channel] }
		if channels >= 3 do for c in 0 ..< 3 do to[c] = value(from, c, wide)
		else do to[0], to[1], to[2] = value(from, 0, wide), value(from, 0, wide), value(from, 0, wide)
		to[3] = value(from, channels - 1, wide) if channels == 2 || channels == 4 else 255
	}
	return pixels, w, h, true
}

// ---- GIF

@(private = "file")
gif_load :: proc(b: []u8) -> (pixels: []u8, w, h: int, ok: bool) {
	if len(b) < 13 do return
	at := 13
	global: []u8
	if b[10] & 0x80 != 0 {
		size := 3 << uint(b[10] & 7 + 1)
		if at + size > len(b) do return
		global = b[at:][:size]
		at += size
	}
	transparent := -1
	for at < len(b) {
		switch b[at] {
		case 0x21: // extension
			if at + 8 <= len(b) && b[at + 1] == 0xF9 && b[at + 3] & 1 != 0 do transparent = int(b[at + 6])
			at += 2
			for at < len(b) && b[at] != 0 do at += 1 + int(b[at])
			at += 1
		case 0x2C:
			if at + 10 > len(b) do return
			w, h = le(b, 6, 2), le(b, 8, 2)
			x, y, fw, fh := le(b, at + 1, 2), le(b, at + 3, 2), le(b, at + 5, 2), le(b, at + 7, 2)
			flags := b[at + 9]
			at += 10
			palette := global
			if flags & 0x80 != 0 {
				size := 3 << uint(flags & 7 + 1)
				if at + size > len(b) do return
				palette = b[at:][:size]
				at += size
			}
			if !size_allowed(w, h) || !size_allowed(fw, fh) || at >= len(b) do return
			indices := gif_unpack(b[at:], fw * fh)
			if indices == nil do return
			defer delete(indices)
			err: runtime.Allocator_Error
			pixels, err = make([]u8, w * h * 4)
			if err != nil do return
			row := 0
			STARTS, STEPS := [4]int{0, 4, 2, 1}, [4]int{8, 8, 4, 2}
			pass := 0
			for line in 0 ..< fh {
				target := line
				if flags & 0x40 != 0 { // interlaced
					for row >= fh && pass < 3 {
						pass += 1
						row = STARTS[pass]
					}
					target = row
					row += STEPS[pass]
				}
				if y + target >= h do continue
				for column in 0 ..< min(fw, w - x) {
					index := int(indices[line * fw + column])
					if index == transparent || index * 3 + 3 > len(palette) do continue
					p := pixels[((y + target) * w + x + column) * 4:][:4]
					copy(p, palette[index * 3:][:3])
					p[3] = 255
				}
			}
			return pixels, w, h, true
		case: return
		}
	}
	return
}

// The LZW data of one frame; what is missing at the end stays 0.
@(private = "file")
gif_unpack :: proc(b: []u8, count: int) -> []u8 {
	smallest := uint(b[0])
	if smallest < 1 || smallest > 8 do return nil
	out, err := make([]u8, count)
	if err != nil do return nil
	prefix: [4096]u16
	suffix, stack: [4096]u8
	clear_code := 1 << smallest
	for i in 0 ..< clear_code do suffix[i] = u8(i)
	width, next, previous := smallest + 1, clear_code + 2, -1
	first: u8
	bits, held: uint
	n, at := 0, 1
	for at < len(b) && b[at] != 0 && n < count {
		block := b[at + 1:min(at + 1 + int(b[at]), len(b))]
		at += 1 + int(b[at])
		for value in block {
			held |= uint(value) << bits
			bits += 8
			for bits >= width {
				code := int(held & (1 << width - 1))
				held >>= width
				bits -= width
				if code == clear_code {
					width, next, previous = smallest + 1, clear_code + 2, -1
					continue
				}
				if code == clear_code + 1 || code > next || (previous < 0 && code >= clear_code) do return out
				depth, c := 0, code
				if code == next { // the string that this very code makes
					stack[0] = first
					depth, c = 1, previous
				}
				for c >= clear_code && depth < len(stack) - 1 {
					stack[depth] = suffix[c]
					depth += 1
					c = int(prefix[c])
				}
				first = suffix[c]
				stack[depth] = first
				if previous >= 0 && next < 4096 {
					prefix[next], suffix[next] = u16(previous), first
					next += 1
					if next == 1 << width && width < 12 do width += 1
				}
				previous = code
				for i := depth; i >= 0 && n < count; i -= 1 {
					out[n] = stack[i]
					n += 1
				}
				if n >= count do return out
			}
		}
	}
	return out
}

// ---- ICO and CUR

@(private = "file")
ico_load :: proc(b: []u8) -> (pixels: []u8, w, h: int, ok: bool) {
	if len(b) < 6 do return
	best: []u8
	best_score := 0
	for i in 0 ..< le(b, 4, 2) {
		entry := 6 + i * 16
		if entry + 16 > len(b) do break
		size, offset := le(b, entry + 8, 4), le(b, entry + 12, 4)
		if offset + size > len(b) || size < 40 do continue
		side := int(b[entry]) if b[entry] != 0 else 256
		if score := side * 64 + le(b, entry + 6, 2); score > best_score do best, best_score = b[offset:][:size], score
	}
	if best == nil do return
	if starts(best, "\x89PNG") do return picture_load(best)

	// A bitmap without file header, of twice the height: the colours, then one bit per pixel for what is transparent
	header, depth := le(best, 0, 4), le(best, 14, 2)
	w, h = le(best, 4, 4), le(best, 8, 4) / 2
	if header < 40 || header > len(best) || w > 1024 || h > 1024 || !size_allowed(w, h) || le(best, 16, 4) != 0 do return
	switch depth {
	case 1, 4, 8, 24, 32:
	case: return
	}
	colors := le(best, 32, 4)
	if depth <= 8 && (colors == 0 || colors > 1 << uint(depth)) do colors = 1 << uint(depth)
	if depth > 8 do colors = 0
	stride, mask_stride := (w * depth + 31) / 32 * 4, (w + 31) / 32 * 4
	palette := header
	data := palette + colors * 4
	mask := data + stride * h
	if mask > len(best) do return
	pixels = make([]u8, w * h * 4)
	any_alpha := false
	for y in 0 ..< h {
		row := best[data + (h - 1 - y) * stride:]
		for x in 0 ..< w {
			p := pixels[(y * w + x) * 4:][:4]
			p[3] = 255
			if depth >= 24 {
				from := row[x * depth / 8:]
				p[0], p[1], p[2] = from[2], from[1], from[0]
				if depth == 32 {
					p[3] = from[3]
					any_alpha |= from[3] != 0
				}
			} else {
				index := int(row[x * depth / 8] >> uint(8 - depth - x * depth % 8)) & (1 << uint(depth) - 1)
				if index < colors do p[0], p[1], p[2] = best[palette + index * 4 + 2], best[palette + index * 4 + 1], best[palette + index * 4]
			}
		}
	}
	if !any_alpha do for y in 0 ..< h do for x in 0 ..< w {
		at := mask + (h - 1 - y) * mask_stride + x / 8
		pixels[(y * w + x) * 4 + 3] = 0 if at < len(best) && best[at] >> uint(7 - x % 8) & 1 != 0 else 255
	}
	return pixels, w, h, true
}

// ---- Size and output

// A copy that is at most `limit` pixels wide and high; every pixel is the average of the ones it covers.
picture_shrink :: proc(pixels: []u8, w, h, limit: int, allocator := context.allocator) -> (out: []u8, nw, nh: int, ok: bool) {
	longest := max(w, h)
	if longest <= limit || limit <= 0 do return slice.clone(pixels, allocator), w, h, true
	nw, nh = max(w * limit / longest, 1), max(h * limit / longest, 1)
	err: runtime.Allocator_Error
	out, err = make([]u8, nw * nh * 4, allocator)
	if err != nil do return
	for y in 0 ..< nh {
		y0, y1 := y * h / nh, max((y + 1) * h / nh, y * h / nh + 1)
		for x in 0 ..< nw {
			x0, x1 := x * w / nw, max((x + 1) * w / nw, x * w / nw + 1)
			sum: [4]u64
			for sy in y0 ..< y1 do for sx in x0 ..< x1 {
				p := pixels[(sy * w + sx) * 4:][:4]
				a := u64(p[3])
				sum += {u64(p[0]) * a, u64(p[1]) * a, u64(p[2]) * a, a}
			}
			if sum[3] == 0 do continue
			to := out[(y * nw + x) * 4:][:4]
			for c in 0 ..< 3 do to[c] = u8((sum[c] + sum[3] / 2) / sum[3])
			to[3] = u8(sum[3] / u64((y1 - y0) * (x1 - x0)))
		}
	}
	return out, nw, nh, true
}
