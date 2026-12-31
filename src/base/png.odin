// PNG into straight RGBA with 8 bits a channel: all colour types, 1 to 16 bits, interlaced or not. Checksums are not looked at; gamma and
// colour profiles neither.
package base

// The size in the header. False for other files.
png_size :: proc(data: []u8) -> (w, h: int, ok: bool) {
	if len(data) < 33 || string(data[:8]) != "\x89PNG\r\n\x1a\n" || string(data[12:16]) != "IHDR" do return
	w, h = png_u32(data, 16), png_u32(data, 20)
	return w, h, w > 0 && h > 0
}

@(private = "file")
png_u32 :: proc(b: []u8, at: int) -> int { return int(b[at]) << 24 | int(b[at + 1]) << 16 | int(b[at + 2]) << 8 | int(b[at + 3]) }

// Nothing much larger than the picture is allocated; a picture with more than `max_pixels` is refused.
png_decode :: proc(data: []u8, max_pixels: int, allocator := context.allocator) -> (pixels: []u8, w, h: int, ok: bool) {
	context.allocator = allocator
	has_size: bool
	w, h, has_size = png_size(data)
	if !has_size || w > max_pixels || h > max_pixels || w * h > max_pixels do return
	depth, kind, interlaced := int(data[24]), data[25], data[28] == 1
	channels: int
	switch kind {
	case 0, 3: channels = 1
	case 2: channels = 3
	case 4: channels = 2
	case 6: channels = 4
	case: return
	}
	switch depth {
	case 8:
	case 16: if kind == 3 do return
	case 1, 2, 4: if channels != 1 || kind == 4 do return
	case: return
	}

	palette, transparency: []u8
	packed := make([dynamic]u8, 0, len(data))
	defer delete(packed)
	for at := 8; at + 12 <= len(data); {
		size := png_u32(data, at)
		if size > len(data) - at - 12 do size = len(data) - at - 12 // breaks off
		body := data[at + 8:][:size]
		name := string(data[at + 4:][:4])
		switch name {
		case "PLTE": palette = body
		case "tRNS": transparency = body
		case "IDAT": append(&packed, ..body)
		}
		if name == "IEND" do break
		at += 12 + size
	}
	if len(packed) < 6 || kind == 3 && len(palette) < 3 do return

	Pass :: struct {x, y, step_x, step_y: int}
	passes := [7]Pass{{0, 0, 8, 8}, {4, 0, 8, 8}, {0, 4, 4, 8}, {2, 0, 4, 4}, {0, 2, 2, 4}, {1, 0, 2, 2}, {0, 1, 1, 2}}
	count := 7
	if !interlaced do passes[0], count = {0, 0, 1, 1}, 1
	bits := channels * depth
	total := 0
	for p in passes[:count] {
		columns, rows := (w - p.x + p.step_x - 1) / p.step_x, (h - p.y + p.step_y - 1) / p.step_y
		if columns > 0 && rows > 0 do total += rows * (1 + (columns * bits + 7) / 8)
	}
	raw, raw_err := make([]u8, total)
	if raw_err != nil do return
	defer delete(raw)
	if filled, _ := inflate(packed[2:], raw); filled != total do return
	out, out_err := make([]u8, w * h * 4)
	if out_err != nil do return

	value :: proc(row: []u8, i, depth: int) -> int { // as it is stored
		switch depth {
		case 8: return int(row[i])
		case 16: return int(row[2 * i]) << 8 | int(row[2 * i + 1])
		}
		shift := uint(8 - depth - i * depth % 8)
		return int(row[i * depth / 8] >> shift) & (1 << uint(depth) - 1)
	}
	full := 1 << uint(depth) - 1
	key := [3]int{-1, -1, -1}
	if kind == 0 && len(transparency) >= 2 do key[0] = int(transparency[0]) << 8 | int(transparency[1])
	if kind == 2 && len(transparency) >= 6 do for &k, i in key do k = int(transparency[2 * i]) << 8 | int(transparency[2 * i + 1])

	at, back := 0, max(bits / 8, 1)
	for p in passes[:count] {
		columns, rows := (w - p.x + p.step_x - 1) / p.step_x, (h - p.y + p.step_y - 1) / p.step_y
		if columns <= 0 || rows <= 0 do continue
		stride := (columns * bits + 7) / 8
		above: []u8
		for r in 0 ..< rows {
			filter, row := raw[at], raw[at + 1:][:stride]
			at += 1 + stride
			for &b, i in row {
				left := int(row[i - back]) if i >= back else 0
				up := int(above[i]) if above != nil else 0
				switch filter {
				case 1: b += u8(left)
				case 2: b += u8(up)
				case 3: b += u8((left + up) / 2)
				case 4:
					corner := int(above[i - back]) if above != nil && i >= back else 0
					guess := left + up - corner
					a, b2, c := abs(guess - left), abs(guess - up), abs(guess - corner)
					b += u8(left if a <= b2 && a <= c else up if b2 <= c else corner)
				}
			}
			above = row
			for column in 0 ..< columns {
				to := out[((p.y + r * p.step_y) * w + p.x + column * p.step_x) * 4:][:4]
				i := column * channels
				if kind == 3 {
					index := value(row, i, depth)
					if 3 * index + 3 <= len(palette) do copy(to, palette[3 * index:][:3])
					to[3] = transparency[index] if index < len(transparency) else 255
					continue
				}
				a := value(row, i, depth)
				if channels >= 3 {
					g, b := value(row, i + 1, depth), value(row, i + 2, depth)
					to[0], to[1], to[2] = u8(a * 255 / full), u8(g * 255 / full), u8(b * 255 / full)
					to[3] = 0 if key == {a, g, b} else 255
				} else {
					to[0] = u8(a * 255 / full)
					to[1], to[2] = to[0], to[0]
					to[3] = 0 if key[0] == a else 255
				}
				if channels == 2 || channels == 4 do to[3] = u8(value(row, i + channels - 1, depth) * 255 / full)
			}
		}
	}
	return out, w, h, true
}
