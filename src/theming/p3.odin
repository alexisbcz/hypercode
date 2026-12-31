// Ported from pierre/packages/theme/src/color/{srgb,p3}.ts (Apache-2.0)
// sRGB and Display P3 conversions. The "vibrant" themes are defined with them.
package theming

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

// #rgb or #rrggbb to channels in 0..1.
hex_to_rgb01 :: proc(hex: string) -> (r, g, b: f64) {
	digits := strings.trim_prefix(hex, "#")
	value, _ := strconv.parse_u64_of_base(digits, 16)
	if len(digits) == 3 do value = (value >> 8 & 15) * 0x110000 + (value >> 4 & 15) * 0x1100 + (value & 15) * 0x11
	return f64(value >> 16 & 255) / 255, f64(value >> 8 & 255) / 255, f64(value & 255) / 255
}

// Removes the sRGB gamma curve. Display P3 uses the same one.
srgb_to_linear :: proc(c: f64) -> f64 {
	return c / 12.92 if c <= 0.04045 else math.pow((c + 0.055) / 1.055, 2.4)
}

linear_to_srgb :: proc(c: f64) -> f64 {
	return c * 12.92 if c <= 0.0031308 else 1.055 * math.pow(c, 1 / 2.4) - 0.055
}

@(private = "file")
rgb_to_hsl :: proc(r, g, b: f64) -> (h, s, l: f64) {
	high := max(r, g, b)
	low := min(r, g, b)
	delta := high - low
	l = (high + low) / 2
	if delta == 0 do return
	s = delta / (2 - high - low) if l > 0.5 else delta / (high + low)
	switch high {
	case r: h = ((g - b) / delta + (6 if g < b else 0)) / 6
	case g: h = ((b - r) / delta + 2) / 6
	case b: h = ((r - g) / delta + 4) / 6
	}
	return
}

@(private = "file")
hsl_to_rgb :: proc(h, s, l: f64) -> (r, g, b: f64) {
	hue_to_rgb :: proc(p, q, hue: f64) -> f64 {
		t := hue
		if t < 0 do t += 1
		if t > 1 do t -= 1
		if t < 1.0 / 6 do return p + (q - p) * 6 * t
		if t < 1.0 / 2 do return q
		if t < 2.0 / 3 do return p + (q - p) * (2.0 / 3 - t) * 6
		return p
	}
	if s == 0 do return l, l, l
	q := l * (1 + s) if l < 0.5 else l + s - l * s
	p := 2 * l - q
	return hue_to_rgb(p, q, h + 1.0 / 3), hue_to_rgb(p, q, h), hue_to_rgb(p, q, h - 1.0 / 3)
}

// Uses the wider gamut: boosts saturation by 15-30% and, for vivid mid-tones, luminance by about 5%. Grays and colors near
// black or white stay as they are.
@(private = "file")
enhance_for_p3_gamut :: proc(r, g, b: f64) -> (f64, f64, f64) {
	h, s, l := rgb_to_hsl(r, g, b)
	if s < 0.1 || l < 0.1 || l > 0.9 do return r, g, b
	saturation := min(1, s + s * (0.15 + s * 0.15))
	luminance := min(0.9, l + l * 0.05) if s > 0.5 && l < 0.7 else l
	return hsl_to_rgb(h, saturation, luminance)
}

// Converts #rrggbb or #rrggbbaa to "color(display-p3 r g b)" or "color(display-p3 r g b / a)". Owned by the caller.
srgb_hex_to_p3_color :: proc(srgb_hex: string, enhance := true, allocator := context.allocator) -> string {
	has_alpha := len(srgb_hex) == 9
	sr, sg, sb := hex_to_rgb01(srgb_hex[:7] if has_alpha else srgb_hex)
	r, g, b := srgb_to_linear(sr), srgb_to_linear(sg), srgb_to_linear(sb)
	pr := linear_to_srgb(0.82246197 * r + 0.17753803 * g)
	pg := linear_to_srgb(0.0331942 * r + 0.9668058 * g)
	pb := linear_to_srgb(0.01708263 * r + 0.07239744 * g + 0.91051993 * b)
	if enhance do pr, pg, pb = enhance_for_p3_gamut(pr, pg, pb)
	pr, pg, pb = clamp(pr, 0, 1), clamp(pg, 0, 1), clamp(pb, 0, 1)
	if !has_alpha do return fmt.aprintf("color(display-p3 %.6f %.6f %.6f)", pr, pg, pb, allocator = allocator)
	alpha, _ := strconv.parse_u64_of_base(srgb_hex[7:], 16)
	return fmt.aprintf("color(display-p3 %.6f %.6f %.6f / %.6f)", pr, pg, pb, f64(alpha) / 255, allocator = allocator)
}

// Converts every hex color of a role set to Display P3. Free with roles_destroy.
convert_roles_to_p3 :: proc(roles: Roles, allocator := context.allocator) -> (out: Roles) {
	for color, role in roles {
		is_hex_color := (len(color) == 7 || len(color) == 9) && color[0] == '#'
		if is_hex_color do for c in transmute([]u8)color[1:] do switch c {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case: is_hex_color = false
		}
		out[role] = srgb_hex_to_p3_color(color, allocator = allocator) if is_hex_color else strings.clone(color, allocator)
	}
	return
}

roles_destroy :: proc(roles: ^Roles, allocator := context.allocator) {
	for color in roles do delete(color, allocator)
	roles^ = {}
}

// Reads color(display-p3 r g b) and color(display-p3 r g b / a), with plain numbers as in Pierre Highlights' theme colors.
// Channels are 0..1 in Display P3.
parse_display_p3 :: proc(text: string) -> (color: [4]f64, ok: bool) {
	PREFIX :: "color(display-p3"
	if len(text) < len(PREFIX) + 2 || !strings.equal_fold(text[:len(PREFIX)], PREFIX) || text[len(text) - 1] != ')' do return
	color.a = 1
	rest := text[len(PREFIX):len(text) - 1]
	for i in 0 ..< 4 {
		trimmed := strings.trim_left_space(rest)
		if i == 3 {
			if trimmed == "" do break
			if trimmed[0] != '/' do return {}, false
			trimmed = strings.trim_left_space(trimmed[1:])
		} else if len(trimmed) == len(rest) {
			return {}, false
		}
		end := 0
		for end < len(trimmed) && (trimmed[end] >= '0' && trimmed[end] <= '9' || trimmed[end] == '.' || trimmed[end] == '+' || trimmed[end] == '-') do end += 1
		color[i] = strconv.parse_f64(trimmed[:end]) or_return
		rest = trimmed[end:]
	}
	color.a = clamp(color.a, 0, 1)
	return color, strings.trim_space(rest) == ""
}

// The inverse of the matrix above, without enhancement. The result can be outside 0..1.
p3_to_srgb :: proc(r, g, b: f64) -> (f64, f64, f64) {
	signed :: proc(c: f64, curve: proc(c: f64) -> f64) -> f64 {
		return -curve(-c) if c < 0 else curve(c)
	}
	lr, lg, lb := signed(r, srgb_to_linear), signed(g, srgb_to_linear), signed(b, srgb_to_linear)
	return signed(1.22494018 * lr - 0.22494018 * lg, linear_to_srgb),
		signed(-0.04205695 * lr + 1.04205695 * lg, linear_to_srgb),
		signed(-0.01963755 * lr - 0.07863605 * lg + 1.09827360 * lb, linear_to_srgb)
}
