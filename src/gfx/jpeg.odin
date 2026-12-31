// JPEG with 8 bits: baseline and progressive, grey, colour and CMYK, turned as the camera held it (Exif). core:image has no progressive files
// and ends the program on some damaged ones. A file that breaks off gives the part that is there.
package gfx

@(private = "file")
Component :: struct {
	id, h, v, quant: int,
	dc, ac:          int, // tables of the scan
	pred:            i32,
	columns, rows:   int, // blocks with content
	stride, height:  int, // blocks with those that fill the last MCUs
	coefficients:    []i16,
	samples:         []u8, // stride * 8 a row
}

@(private = "file")
Huffman :: struct {
	ok:      bool,
	counts:  [17]int,
	symbols: [256]u8,
	fast:    [512]u16, // length << 8 | symbol of the codes up to 9 bits; 0 = longer
}

@(private = "file")
Jpeg :: struct {
	b:            []u8,
	at:           int,
	w, h:         int,
	progressive:  bool,
	h_max, v_max: int,
	components:   [4]Component,
	count:        int,
	quant:        [4][64]i32,
	huffman:      [2][4]Huffman, // DC, AC
	restart:      int,
	adobe:        int, // the colour transform, -1 = no marker
	orientation:  int,
	// Bits of the scan
	bits:         u32,
	bit_count:    uint,
	missing:      int, // bytes asked for after the end
	eob_run:      int,
	ss, se:       int,
	ah, al:       uint,
}

@(private = "file", rodata)
ZIGZAG := [64]u8{
	0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
	35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
}

@(private = "file")
u16_at :: proc(b: []u8, at: int) -> int { return int(b[at]) << 8 | int(b[at + 1]) }

// `allowed` judges the size before anything of it is allocated.
jpeg_load :: proc(b: []u8, allowed: proc(w, h: int) -> bool, allocator := context.allocator) -> (pixels: []u8, w, h: int, ok: bool) {
	if len(b) < 4 || b[0] != 0xFF || b[1] != 0xD8 do return
	context.allocator = allocator
	j := new(Jpeg)
	defer free(j)
	defer for c in j.components {
		delete(c.coefficients)
		delete(c.samples)
	}
	j.b, j.at, j.adobe = b, 2, -1
	scans := 0
	loop: for j.at + 4 <= len(b) {
		if b[j.at] != 0xFF {
			j.at += 1
			continue
		}
		kind := b[j.at + 1]
		if kind == 0xFF || kind == 0 || kind >= 0xD0 && kind <= 0xD8 || kind == 0x01 {
			j.at += 1 if kind == 0xFF else 2
			continue
		}
		if kind == 0xD9 do break
		size := u16_at(b, j.at + 2)
		if size < 2 || j.at + 2 + size > len(b) do break
		part := b[j.at + 4:j.at + 2 + size]
		j.at += 2 + size
		switch kind {
		case 0xC0, 0xC1, 0xC2: frame_read(j, part, kind == 0xC2, allowed) or_return
		case 0xC3, 0xC5 ..= 0xC7, 0xC9 ..= 0xCB, 0xCD ..= 0xCF: return // lossless, hierarchical, arithmetic
		case 0xC4: huffman_read(j, part) or_return
		case 0xDB: quant_read(j, part) or_return
		case 0xDD: if len(part) >= 2 do j.restart = u16_at(part, 0)
		case 0xE1: orientation_read(j, part)
		case 0xEE: if len(part) >= 12 && string(part[:5]) == "Adobe" do j.adobe = int(part[11])
		case 0xDA:
			if j.count == 0 do return
			if !scan_read(j, part) do break loop
			scans += 1
			if scans == 200 do break loop
		}
	}
	if scans == 0 do return
	return finish(j)
}

@(private = "file")
frame_read :: proc(j: ^Jpeg, p: []u8, progressive: bool, allowed: proc(w, h: int) -> bool) -> bool {
	if j.count != 0 || len(p) < 6 || p[0] != 8 do return false
	j.progressive, j.h, j.w = progressive, u16_at(p, 1), u16_at(p, 3)
	count := int(p[5])
	if !allowed(j.w, j.h) || (count != 1 && count != 3 && count != 4) || len(p) < 6 + 3 * count do return false
	for &c, i in j.components[:count] {
		q := p[6 + 3 * i:]
		c.id, c.h, c.v, c.quant = int(q[0]), int(q[1] >> 4), int(q[1] & 15), int(q[2])
		if c.h < 1 || c.h > 4 || c.v < 1 || c.v > 4 || c.quant > 3 do return false
		if count == 1 do c.h, c.v = 1, 1
		j.h_max, j.v_max = max(j.h_max, c.h), max(j.v_max, c.v)
	}
	mcus_x, mcus_y := div_up(j.w, 8 * j.h_max), div_up(j.h, 8 * j.v_max)
	for &c in j.components[:count] {
		c.columns, c.rows = div_up(div_up(j.w * c.h, j.h_max), 8), div_up(div_up(j.h * c.v, j.v_max), 8)
		c.stride, c.height = mcus_x * c.h, mcus_y * c.v
		coefficients, err := make([]i16, c.stride * c.height * 64)
		if err != nil do return false
		c.coefficients = coefficients
	}
	j.count = count
	return true
}

@(private = "file")
div_up :: proc(a, b: int) -> int { return (a + b - 1) / b }

@(private = "file")
quant_read :: proc(j: ^Jpeg, p: []u8) -> bool {
	at := 0
	for at < len(p) {
		wide, id := p[at] >> 4 != 0, int(p[at] & 15)
		at += 1
		if id > 3 || at + (128 if wide else 64) > len(p) do return false
		for z in ZIGZAG {
			j.quant[id][z] = i32(u16_at(p, at)) if wide else i32(p[at])
			at += 2 if wide else 1
		}
	}
	return true
}

@(private = "file")
huffman_read :: proc(j: ^Jpeg, p: []u8) -> bool {
	at := 0
	for at + 17 <= len(p) {
		class, id := int(p[at] >> 4), int(p[at] & 15)
		if class > 1 || id > 3 do return false
		t := &j.huffman[class][id]
		t^ = {}
		total, code := 0, 0
		for length in 1 ..= 16 {
			t.counts[length] = int(p[at + length])
			total += t.counts[length]
			code = code << 1 + t.counts[length]
			if code > 1 << uint(length) do return false
		}
		at += 17
		if total > 256 || at + total > len(p) do return false
		copy(t.symbols[:], p[at:][:total])
		at += total
		code = 0
		k := 0
		for length in uint(1) ..= 9 {
			for _ in 0 ..< t.counts[length] {
				first := code << (9 - length)
				for i in first ..< first + 1 << (9 - length) do t.fast[i] = u16(length) << 8 | u16(t.symbols[k])
				code += 1
				k += 1
			}
			code <<= 1
		}
		t.ok = true
	}
	return true
}

@(private = "file")
orientation_read :: proc(j: ^Jpeg, p: []u8) {
	if len(p) < 14 || string(p[:6]) != "Exif\x00\x00" do return
	t := p[6:]
	little := t[0] == 'I'
	value :: proc(t: []u8, at, count: int, little: bool) -> (v: int) {
		if at < 0 || at + count > len(t) do return 0
		for i in 0 ..< count do v = v << 8 | int(t[at + (count - 1 - i if little else i)])
		return
	}
	start := value(t, 4, 4, little)
	for i in 0 ..< value(t, start, 2, little) {
		entry := start + 2 + 12 * i
		if entry + 12 > len(t) do return
		if value(t, entry, 2, little) == 0x0112 do j.orientation = value(t, entry + 8, 2, little)
	}
}

// ---- Bits

@(private = "file")
fill :: proc(j: ^Jpeg) {
	for j.bit_count <= 24 {
		value: u32
		if j.at < len(j.b) && (j.b[j.at] != 0xFF || j.at + 1 < len(j.b) && j.b[j.at + 1] == 0) {
			value = u32(j.b[j.at])
			j.at += 2 if value == 0xFF else 1
		} else {
			j.missing += 1 // a marker or the end: zeros
		}
		j.bits |= value << (24 - j.bit_count)
		j.bit_count += 8
	}
}

@(private = "file")
take :: proc(j: ^Jpeg, count: uint) -> i32 {
	if count == 0 do return 0
	if j.bit_count < count do fill(j)
	v := j.bits >> (32 - count)
	j.bits <<= count
	j.bit_count -= count
	return i32(v)
}

// A number of `count` bits with its sign.
@(private = "file")
take_signed :: proc(j: ^Jpeg, count: uint) -> i32 {
	if count == 0 do return 0
	v := take(j, count)
	return v if v >= 1 << (count - 1) else v - (1 << count) + 1
}

@(private = "file")
symbol :: proc(j: ^Jpeg, t: ^Huffman) -> int {
	if j.bit_count < 16 do fill(j)
	if f := t.fast[j.bits >> 23]; f != 0 {
		length := uint(f >> 8)
		j.bits <<= length
		j.bit_count -= length
		return int(f & 0xFF)
	}
	code, first, index := 0, 0, 0
	for length in 1 ..= 16 {
		code |= int(take(j, 1))
		n := t.counts[length]
		if code - first < n do return int(t.symbols[index + code - first])
		index += n
		first = (first + n) << 1
		code <<= 1
	}
	return 0
}

// ---- Scans

// False when nothing can follow: a wrong header or the end of the file.
@(private = "file")
scan_read :: proc(j: ^Jpeg, p: []u8) -> bool {
	if len(p) < 1 do return false
	count := int(p[0])
	if count < 1 || count > j.count || len(p) < 4 + 2 * count do return false
	chosen: [4]^Component
	for i in 0 ..< count {
		id, tables := int(p[1 + 2 * i]), p[2 + 2 * i]
		for &c in j.components[:j.count] do if c.id == id do chosen[i] = &c
		c := chosen[i]
		if c == nil do return false
		for other in chosen[:i] do if other == c do return false
		c.dc, c.ac = int(tables >> 4), int(tables & 15)
		if c.dc > 3 || c.ac > 3 do return false
	}
	q := p[1 + 2 * count:]
	j.ss, j.se, j.ah, j.al = int(q[0]), int(q[1]), uint(q[2] >> 4), uint(q[2] & 15)
	if !j.progressive do j.ss, j.se, j.ah, j.al = 0, 63, 0, 0
	if j.ss > j.se || j.se > 63 || j.al > 13 || j.ss == 0 && j.progressive && j.se != 0 || j.ss > 0 && count > 1 do return false
	for c in chosen[:count] {
		if j.ss == 0 && j.ah == 0 && !j.huffman[0][c.dc].ok do return false
		if j.se > 0 && !j.huffman[1][c.ac].ok do return false
	}

	reset :: proc(j: ^Jpeg) {
		j.bits, j.bit_count, j.missing, j.eob_run = 0, 0, 0, 0
		for &c in j.components do c.pred = 0
	}
	reset(j)
	single := chosen[0]
	units_x, units_y := div_up(j.w, 8 * j.h_max), div_up(j.h, 8 * j.v_max)
	if count == 1 do units_x, units_y = single.columns, single.rows
	total := units_x * units_y
	for unit in 0 ..< total {
		if j.restart > 0 && unit > 0 && unit % j.restart == 0 {
			// On to the next marker
			for j.at + 1 < len(j.b) && !(j.b[j.at] == 0xFF && j.b[j.at + 1] != 0 && j.b[j.at + 1] != 0xFF) do j.at += 1
			if j.at + 1 >= len(j.b) || j.b[j.at + 1] < 0xD0 || j.b[j.at + 1] > 0xD7 do return true // the scan is short
			j.at += 2
			reset(j)
		}
		x, y := unit % units_x, unit / units_x
		if count == 1 {
			block_read(j, single, x, y)
		} else {
			for c in chosen[:count] do for v in 0 ..< c.v do for h in 0 ..< c.h do block_read(j, c, x * c.h + h, y * c.v + v)
		}
		if j.missing > 8 && j.eob_run == 0 do return j.at < len(j.b)
	}
	return true
}

@(private = "file")
block_read :: proc(j: ^Jpeg, c: ^Component, x, y: int) {
	block := c.coefficients[(y * c.stride + x) * 64:][:64]
	if j.ss == 0 {
		if j.ah > 0 {
			if take(j, 1) == 1 do block[0] |= i16(1) << j.al
		} else {
			c.pred += take_signed(j, uint(symbol(j, &j.huffman[0][c.dc])) & 15)
			block[0] = i16(c.pred << j.al)
		}
		if j.se == 0 do return
	}
	table := &j.huffman[1][c.ac]
	k := max(j.ss, 1)
	if j.ah == 0 {
		if j.eob_run > 0 {
			j.eob_run -= 1
			return
		}
		for k <= j.se {
			s := symbol(j, table)
			run, size := s >> 4, uint(s & 15)
			if size == 0 {
				if run == 15 {
					k += 16
					continue
				}
				if j.progressive do j.eob_run = 1 << uint(run) - 1 + int(take(j, uint(run)))
				return
			}
			k += run
			if k > j.se do return
			block[ZIGZAG[k]] = i16(take_signed(j, size) << j.al)
			k += 1
		}
		return
	}

	// One more bit for the values that are there, and new ones between them
	bit := i16(1) << j.al
	refine :: proc(j: ^Jpeg, value: ^i16, bit: i16) {
		if take(j, 1) == 1 && value^ & bit == 0 do value^ += bit if value^ > 0 else -bit
	}
	if j.eob_run == 0 {
		outer: for k <= j.se {
			s := symbol(j, table)
			run, size := s >> 4, s & 15
			value: i16
			if size != 0 {
				value = bit if take(j, 1) == 1 else -bit
			} else if run < 15 {
				j.eob_run = 1 << uint(run) + int(take(j, uint(run)))
				break outer
			}
			for k <= j.se {
				at := &block[ZIGZAG[k]]
				k += 1
				if at^ != 0 {
					refine(j, at, bit)
				} else {
					if run == 0 {
						at^ = value
						break
					}
					run -= 1
				}
			}
		}
	}
	if j.eob_run > 0 {
		for ; k <= j.se; k += 1 do if at := &block[ZIGZAG[k]]; at^ != 0 do refine(j, at, bit)
		j.eob_run -= 1
	}
}

// ---- Pixels

// The integer transform of the reference decoder (jidctint), in 13 bits.
@(private = "file")
transform :: proc(block: []i16, quant: ^[64]i32, out: []u8, stride: int) {
	pass :: proc(s: [8]i32) -> (even: [4]i32, odd: [4]i32) {
		z := (s[2] + s[6]) * 4433
		t2, t3 := z - s[6] * 15137, z + s[2] * 6270
		t0, t1 := (s[0] + s[4]) << 13, (s[0] - s[4]) << 13
		even = {t0 + t3, t1 + t2, t1 - t2, t0 - t3}
		a, b, c, d := s[7], s[5], s[3], s[1]
		z1, z2, z3, z4 := (a + d) * -7373, (b + c) * -20995, (a + c) * -16069, (b + d) * -3196
		z5 := (a + c + b + d) * 9633
		z3 += z5
		z4 += z5
		odd = {d * 12299 + z1 + z4, c * 25172 + z2 + z3, b * 16819 + z2 + z4, a * 2446 + z1 + z3}
		return
	}
	work: [64]i32
	for x in 0 ..< 8 {
		s: [8]i32
		for y in 0 ..< 8 do s[y] = i32(block[y * 8 + x]) * quant[y * 8 + x]
		even, odd := pass(s)
		for i in 0 ..< 4 do work[i * 8 + x], work[(7 - i) * 8 + x] = (even[i] + odd[i] + 1 << 10) >> 11, (even[i] - odd[i] + 1 << 10) >> 11
	}
	for y in 0 ..< 8 {
		s: [8]i32
		copy(s[:], work[y * 8:][:8])
		even, odd := pass(s)
		row := out[y * stride:][:8]
		for i in 0 ..< 4 {
			row[i] = u8(clamp((even[i] + odd[i] + 1 << 17) >> 18 + 128, 0, 255))
			row[7 - i] = u8(clamp((even[i] - odd[i] + 1 << 17) >> 18 + 128, 0, 255))
		}
	}
}

// The row `y` of the picture in one component, stretched between its samples.
@(private = "file")
row_read :: proc(j: ^Jpeg, c: ^Component, y: int, out: []u8) {
	stride := c.stride * 8
	if c.h == j.h_max && c.v == j.v_max {
		copy(out, c.samples[y * stride:][:j.w])
		return
	}
	sample_position :: proc(at, part, whole, size: int) -> (first, second, weight: int) {
		p := max(((2 * at + 1) * part * 128) / whole - 128, 0) // in 1/256
		first, weight = min(p >> 8, size - 1), p & 255
		return first, min(first + 1, size - 1), weight
	}
	width, height := div_up(j.w * c.h, j.h_max), div_up(j.h * c.v, j.v_max)
	y0, y1, wy := sample_position(y, c.v, j.v_max, height)
	above, below := c.samples[y0 * stride:][:stride], c.samples[y1 * stride:][:stride]
	for &o, x in out[:j.w] {
		x0, x1, wx := sample_position(x, c.h, j.h_max, width)
		a := int(above[x0]) * (256 - wx) + int(above[x1]) * wx
		b := int(below[x0]) * (256 - wx) + int(below[x1]) * wx
		o = u8((a * (256 - wy) + b * wy + 1 << 15) >> 16)
	}
}

@(private = "file")
finish :: proc(j: ^Jpeg) -> (pixels: []u8, w, h: int, ok: bool) {
	for &c in j.components[:j.count] {
		samples, err := make([]u8, c.stride * c.height * 64)
		if err != nil do return
		c.samples = samples
		for y in 0 ..< c.height do for x in 0 ..< c.stride {
			transform(c.coefficients[(y * c.stride + x) * 64:][:64], &j.quant[c.quant], samples[y * 8 * c.stride * 8 + x * 8:], c.stride * 8)
		}
		delete(c.coefficients)
		c.coefficients = nil
	}
	turned := j.orientation >= 5 && j.orientation <= 8
	w, h = (j.h if turned else j.w), (j.w if turned else j.h)
	out, err := make([]u8, j.w * j.h * 4)
	if err != nil do return
	rows, rows_err := make([]u8, j.w * 4)
	if rows_err != nil {
		delete(out)
		return
	}
	defer delete(rows)

	c := &j.components
	ycc := j.count == 3 && j.adobe != 0 && !(j.adobe < 0 && c[0].id == 'R' && c[1].id == 'G' && c[2].id == 'B') || j.count == 4 && j.adobe == 2
	for y in 0 ..< j.h {
		for i in 0 ..< j.count do row_read(j, &c[i], y, rows[i * j.w:][:j.w])
		for x in 0 ..< j.w {
			p: [4]i32
			for i in 0 ..< j.count do p[i] = i32(rows[i * j.w + x])
			if ycc {
				l, cb, cr := p[0] << 16 + 1 << 15, p[1] - 128, p[2] - 128
				p[0] = clamp((l + 91881 * cr) >> 16, 0, 255)
				p[1] = clamp((l - 22554 * cb - 46802 * cr) >> 16, 0, 255)
				p[2] = clamp((l + 116130 * cb) >> 16, 0, 255)
				if j.count == 4 do for i in 0 ..< 3 do p[i] = 255 - p[i]
			}
			if j.count == 1 do p[1], p[2] = p[0], p[0]
			if j.count == 4 {
				// Adobe stores the inks inverted
				if j.adobe < 0 do for &ink in p do ink = 255 - ink
				for i in 0 ..< 3 do p[i] = p[i] * p[3] / 255
			}
			tx, ty := x, y
			switch j.orientation {
			case 2: tx = j.w - 1 - x
			case 3: tx, ty = j.w - 1 - x, j.h - 1 - y
			case 4: ty = j.h - 1 - y
			case 5: tx, ty = y, x
			case 6: tx, ty = j.h - 1 - y, x
			case 7: tx, ty = j.h - 1 - y, j.w - 1 - x
			case 8: tx, ty = y, j.w - 1 - x
			}
			to := out[(ty * w + tx) * 4:][:4]
			to[0], to[1], to[2], to[3] = u8(p[0]), u8(p[1]), u8(p[2]), 255
		}
	}
	return out, w, h, true
}
