// Draws docs/images/banner.png: the icon of Hypercode as a solid thing in space, in dithered pixels. Our own drawing.
//
// Run: odin run scripts/gen/banner -out:build/banner -- build/banner.ppm
//      magick build/banner.ppm -filter point -resize 400% docs/images/banner.png
package banner

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"

W :: 800
H :: 210

V3 :: [3]f32
Color :: [3]u8

SKY := [?]Color{{4, 58, 196}, {8, 74, 220}, {18, 94, 238}, {32, 116, 250}, {50, 142, 255}, {92, 172, 255}} // the blue of the icon
NAVY := [?]Color{{5, 16, 42}, {7, 27, 72}, {12, 62, 164}, {48, 126, 250}} // the small window
POST := [?]Color{{14, 48, 120}, {52, 104, 196}, {132, 176, 240}, {204, 224, 253}, {234, 243, 255}, {252, 253, 255}}
BAR := POST
WHITE :: Color{250, 251, 255}
MINT :: Color{86, 226, 196}
SKY_BLUE :: Color{196, 224, 255}
PINK :: Color{255, 122, 178}
AMBER :: Color{255, 196, 107}
INK :: Color{5, 16, 42}

pixels: [W * H]Color
solid: [W * H]bool // covered by the icon

BAYER := [8][8]f32 {
	{0, 32, 8, 40, 2, 34, 10, 42}, {48, 16, 56, 24, 50, 18, 58, 26}, {12, 44, 4, 36, 14, 46, 6, 38}, {60, 28, 52, 20, 62, 30, 54, 22},
	{3, 35, 11, 43, 1, 33, 9, 41}, {51, 19, 59, 27, 49, 17, 57, 25}, {15, 47, 7, 39, 13, 45, 5, 37}, {63, 31, 55, 23, 61, 29, 53, 21},
}

put :: proc(x, y: int, c: Color) {
	if x >= 0 && x < W && y >= 0 && y < H do pixels[y * W + x] = c
}

fill :: proc(x, y, w, h: int, c: Color) {
	for j in y ..< y + h do for i in x ..< x + w do put(i, j, c)
}

dither :: proc(ramp: []Color, value: f32, x, y: int) -> Color {
	level := clamp(value, 0, 1) * f32(len(ramp) - 1)
	base := int(level)
	if level - f32(base) > (BAYER[y & 7][x & 7] + 0.5) / 64 do base += 1
	return ramp[min(base, len(ramp) - 1)]
}

sky :: proc() {
	for y in 0 ..< H do for x in 0 ..< W {
		fx, fy := f32(x), f32(y)
		// Two curtains of light, brighter towards the icon
		wave := 24 * math.sin(fx / 61) + 13 * math.sin(fx / 23 + 1.3) + 7 * math.sin(fx / 11)
		low := math.smoothstep(f32(92), 250, fy + wave * 0.8)
		high := 1 - math.smoothstep(f32(-10), 88, fy - wave * 0.6)
		dx, dy := (fx - 628) / 250, (fy - 105) / 150
		glow := math.exp(-(dx * dx + dy * dy) * 1.6)
		put(x, y, dither(SKY[:], 0.10 + 0.50 * low + 0.16 * high + 0.42 * glow, x, y))
	}
}

sparkle :: proc(x, y, size: int, c: Color) {
	put(x, y, c)
	for i in 1 ..= size {
		put(x + i, y, c); put(x - i, y, c); put(x, y + i, c); put(x, y - i, c)
	}
	if size > 3 do for s in ([4][2]int{{1, 1}, {-1, 1}, {1, -1}, {-1, -1}}) do put(x + s.x, y + s.y, c)
}

// The H of the icon, see assets/app/icon_render.py
rounded_box :: proc(p, center, half: V3, r: f32) -> f32 {
	q := linalg.abs(p - center) - half + r
	return linalg.length(linalg.max(q, V3{})) + min(max(q.x, max(q.y, q.z)), 0) - r
}

distance :: proc(p: V3) -> (d: f32, bar: bool) {
	posts := min(rounded_box(p, {-160, 0, 0}, {80, 225, 73}, 16), rounded_box(p, {160, 0, 0}, {80, 225, 73}, 16))
	middle := rounded_box(p, {0, 0, 0}, {90, 58, 52}, 12)
	return min(posts, middle), middle < posts
}

depth :: proc(p: V3) -> f32 {
	d, _ := distance(p)
	return d
}

turn :: proc(p: V3) -> V3 {
	yaw, pitch, roll: f32 = -0.47, -0.37, 0 // as in the icon
	q := p
	q.xy = {q.x * math.cos(roll) + q.y * math.sin(roll), -q.x * math.sin(roll) + q.y * math.cos(roll)}
	q.yz = {q.y * math.cos(pitch) - q.z * math.sin(pitch), q.y * math.sin(pitch) + q.z * math.cos(pitch)}
	q.xz = {q.x * math.cos(yaw) + q.z * math.sin(yaw), -q.x * math.sin(yaw) + q.z * math.cos(yaw)}
	return q
}

icon :: proc(cx, cy, scale: f32) {
	light := linalg.normalize(V3{0.25, 0.80, 0.75})
	view := turn({0, 0, 1})
	for y in 0 ..< H do for x in 0 ..< W {
		screen := V3{(f32(x) + 0.5 - cx) / scale, -(f32(y) + 0.5 - cy) / scale, 0}
		if abs(screen.x) > 330 || abs(screen.y) > 330 do continue
		position := turn(screen + {0, 0, 600})
		direction := -view
		travelled: f32
		for _ in 0 ..< 90 {
			p := position + direction * travelled
			d, bar := distance(p)
			if d < 0.4 {
				e: f32 = 0.5
				n := linalg.normalize(V3 {
					depth(p + {e, 0, 0}) - depth(p - {e, 0, 0}),
					depth(p + {0, e, 0}) - depth(p - {0, e, 0}),
					depth(p + {0, 0, e}) - depth(p - {0, 0, e}),
				})
				l := turn(light)
				diffuse := max(linalg.dot(n, l), 0)
				rim := math.pow(1 - max(linalg.dot(n, view), 0), 3)
				shine := math.pow(max(linalg.dot(n, linalg.normalize(l + view)), 0), 40)
				shadow: f32 = 1
				for t: f32 = 12; t < 420; t += 9 {
					near := depth(p + l * t)
					if near < 0.5 { shadow = 0.35; break }
				}
				put(x, y, dither(bar ? BAR[:] : POST[:], 0.16 + 0.86 * diffuse * shadow + 0.22 * rim + 0.5 * shine * shadow, x, y))
				solid[y * W + x] = true
				break
			}
			travelled += d
			if travelled > 1300 do break
		}
	}
}

// An ellipse around the icon; the far half goes behind it
orbit :: proc(cx, cy, a, b, tilt: f32, c: Color, nodes: []f32) {
	at :: proc(cx, cy, a, b, tilt, t: f32) -> (int, int) {
		x, y := a * math.cos(t), b * math.sin(t)
		return int(math.round(cx + x * math.cos(tilt) - y * math.sin(tilt))), int(math.round(cy + x * math.sin(tilt) + y * math.cos(tilt)))
	}
	for i in 0 ..< 6000 {
		t := f32(i) / 6000 * math.TAU
		x, y := at(cx, cy, a, b, tilt, t)
		if x < 0 || x >= W || y < 0 || y >= H || (math.sin(t) < 0 && solid[y * W + x]) do continue
		put(x, y, c)
	}
	for t in nodes {
		x, y := at(cx, cy, a, b, tilt, t)
		fill(x - 1, y - 2, 3, 5, WHITE)
		fill(x - 2, y - 1, 5, 3, WHITE)
	}
}

// A small editor window with code in it
window :: proc(x, y: int) {
	w, h :: 112, 76
	fill(x + 3, y + 3, w, h, INK)
	fill(x + 1, y, w - 2, h, SKY_BLUE); fill(x, y + 1, w, h - 2, SKY_BLUE)
	fill(x + 2, y + 2, w - 4, h - 4, INK)
	fill(x + 2, y + 2, w - 4, 9, NAVY[2])
	for c, i in ([3]Color{PINK, AMBER, MINT}) do fill(x + 6 + i * 6, y + 5, 3, 3, c)
	fill(x + 2, y + 11, 22, h - 13, NAVY[1])
	for i in 0 ..< 6 do fill(x + 6 + (i % 3 == 0 ? 0 : 3), y + 16 + i * 8, i % 2 == 0 ? 11 : 8, 2, i == 2 ? WHITE : NAVY[3])
	Run :: struct { line, from, length: int, color: Color }
	runs := [?]Run {
		{0, 0, 14, SKY_BLUE}, {0, 17, 6, WHITE}, {0, 26, 16, PINK}, {0, 45, 4, WHITE},
		{1, 6, 12, PINK}, {1, 21, 18, WHITE}, {1, 42, 9, AMBER},
		{2, 12, 20, SKY_BLUE}, {2, 35, 24, MINT},
		{3, 12, 9, WHITE}, {3, 24, 6, AMBER},
		{4, 6, 5, WHITE},
		{5, 6, 15, PINK}, {5, 24, 12, WHITE},
		{6, 0, 4, WHITE},
	}
	for r in runs do fill(x + 31 + r.from, y + 16 + r.line * 8, r.length, 2, r.color)
	fill(x + 31 + 32, y + 16 + 3 * 8 - 2, 2, 6, MINT) // the cursor
}

Glyph :: [9]string
glyph :: proc(r: rune) -> Glyph {
	switch r {
	case 'H': return {"#...#", "#...#", "#...#", "#####", "#...#", "#...#", "#...#", "", ""}
	case 'O': return {".###.", "#...#", "#...#", "#...#", "#...#", "#...#", ".###.", "", ""}
	case 'a': return {"", "", ".###.", "....#", ".####", "#...#", ".####", "", ""}
	case 'c': return {"", "", ".###.", "#...#", "#....", "#...#", ".###.", "", ""}
	case 'd': return {"....#", "....#", ".####", "#...#", "#...#", "#...#", ".####", "", ""}
	case 'e': return {"", "", ".###.", "#...#", "#####", "#....", ".####", "", ""}
	case 'i': return {"..#..", "", ".##..", "..#..", "..#..", "..#..", ".###.", "", ""}
	case 'n': return {"", "", "####.", "#...#", "#...#", "#...#", "#...#", "", ""}
	case 'o': return {"", "", ".###.", "#...#", "#...#", "#...#", ".###.", "", ""}
	case 'p': return {"", "", "####.", "#...#", "#...#", "#...#", "####.", "#....", "#...."}
	case 'r': return {"", "", "#.##.", "##..#", "#....", "#....", "#....", "", ""}
	case 't': return {".#...", ".#...", "####.", ".#...", ".#...", ".#..#", "..##.", "", ""}
	case 'v': return {"", "", "#...#", "#...#", "#...#", ".#.#.", "..#..", "", ""}
	case 'w': return {"", "", "#...#", "#...#", "#.#.#", "#.#.#", ".#.#.", "", ""}
	case 'y': return {"", "", "#...#", "#...#", "#...#", "#...#", ".####", "....#", ".###."}
	case ':': return {"", "", "..#..", "", "", "..#..", "", "", ""}
	case '{': return {"..##.", ".#...", ".#...", "##...", ".#...", ".#...", "..##.", "", ""}
	case '}': return {".##..", "...#.", "...#.", "...##", "...#.", "...#.", ".##..", "", ""}
	case '-': return {"", "", "", "#####", "", "", "", "", ""}
	case '>': return {"", "#....", ".##..", "...##", ".##..", "#....", "", "", ""}
	case ',': return {"", "", "", "", "", ".##..", ".##..", ".#...", ""}
	}
	return {}
}

write :: proc(text: string, x, y, cell, gap: int, c: Color) {
	at := x
	for r in text {
		rows := glyph(r)
		for row, j in rows do for mark, i in row do if mark == '#' {
			fill(at + i * cell, y + j * cell, cell - gap, cell - gap, c)
		}
		at += 6 * cell
	}
}

main :: proc() {
	if len(os.args) != 2 { fmt.eprintln("usage: banner <out.ppm>"); os.exit(2) }
	sky()
	stars := [?][3]int {
		{44, 38, 5}, {318, 34, 4}, {452, 62, 6}, {436, 172, 3}, {246, 186, 4}, {520, 24, 3}, {780, 24, 3}, {756, 176, 4}, {150, 22, 2}, {92, 180, 2},
		{384, 150, 1}, {210, 48, 1}, {486, 130, 1}, {20, 120, 1}, {350, 194, 1}, {694, 12, 1}, {786, 118, 1}, {408, 26, 1}, {118, 58, 0}, {270, 20, 0},
		{496, 190, 0}, {60, 200, 0}, {180, 200, 0}, {560, 14, 0}, {782, 82, 0}, {470, 96, 0}, {14, 70, 0}, {300, 168, 0},
	}
	for s in stars do sparkle(s.x, s.y, s.z, s.z > 2 ? WHITE : SKY_BLUE)
	icon(640, 101, 0.315)
	orbit(640, 105, 158, 40, -0.30, SKY_BLUE, {0.55, 3.5, 5.6})
	window(494, 116)
	write(":", 716, 136, 4, 0, MINT)
	write(":", 726, 136, 4, 0, MINT)
	write("{}", 524, 48, 3, 0, AMBER)
	write("->", 728, 14, 3, 0, PINK)
	write("Hypercode", 47, 69, 8, 1, NAVY[2])
	write("Hypercode", 44, 66, 8, 1, WHITE)
	write("native code editor, written in Odin", 45, 145, 2, 0, SKY_BLUE)

	header := fmt.tprintf("P6\n%d %d\n255\n", W, H)
	data := make([]u8, len(header) + size_of(pixels))
	copy(data, header)
	copy(data[len(header):], (cast([^]u8)&pixels)[:size_of(pixels)])
	if os.write_entire_file(os.args[1], data) != nil { fmt.eprintln("cannot write", os.args[1]); os.exit(1) }
}
