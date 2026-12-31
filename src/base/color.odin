// Ported from vscode/src/vs/base/common/color.ts (MIT)
package base

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

// Create it with rgba_create, which clamps and rounds the components.
RGBA :: struct {
	r, g, b: int, // [0-255]
	a:       f64, // [0-1], rounded to 3 decimals
}

HSLA :: struct {
	h:       int, // [0, 360]
	s, l, a: f64, // [0, 1]
}

HSVA :: struct {
	h:       int, // [0, 360]
	s, v, a: f64, // [0, 1]
}

// `Math.round`: ties go up.
js_round :: proc(x: f64) -> f64 {
	r := math.floor(x)
	return r + 1 if x - r >= 0.5 else r
}

@(private = "file")
round_float :: proc(number: f64, decimal_points: int) -> f64 {
	decimal: f64 = 1
	for _ in 0 ..< decimal_points do decimal *= 10
	return js_round(number * decimal) / decimal
}

// Clamps, truncates and turns NaN into 0.
@(private = "file")
component :: proc(x, high: f64) -> int {
	return 0 if math.is_nan(x) else int(clamp(x, 0, high))
}

@(private = "file")
unit :: proc(x: f64) -> f64 {
	return x if math.is_nan(x) else round_float(clamp(x, 0, 1), 3)
}

rgba_create :: proc(r, g, b: f64, a: f64 = 1) -> RGBA {
	return {component(r, 255), component(g, 255), component(b, 255), unit(a)}
}

hsla_create :: proc(h, s, l, a: f64) -> HSLA {
	return {component(h, 360), unit(s), unit(l), unit(a)}
}

hsva_create :: proc(h, s, v, a: f64) -> HSVA {
	return {component(h, 360), unit(s), unit(v), unit(a)}
}

hsla_from_rgba :: proc(rgba: RGBA) -> HSLA {
	r, g, b := f64(rgba.r) / 255, f64(rgba.g) / 255, f64(rgba.b) / 255
	high, low := max(r, g, b), min(r, g, b)
	h, s: f64
	l := (low + high) / 2
	chroma := high - low
	if chroma > 0 {
		s = min(chroma / (2 * l) if l <= 0.5 else chroma / (2 - 2 * l), 1)
		switch high {
		case r: h = (g - b) / chroma + (6 if g < b else 0)
		case g: h = (b - r) / chroma + 2
		case b: h = (r - g) / chroma + 4
		}
		h = js_round(h * 60)
	}
	return hsla_create(h, s, l, rgba.a)
}

hsla_to_rgba :: proc(hsla: HSLA) -> RGBA {
	hue_to_rgb :: proc(p, q, t: f64) -> f64 {
		t := t
		if t < 0 do t += 1
		if t > 1 do t -= 1
		if t < 1.0 / 6 do return p + (q - p) * 6 * t
		if t < 1.0 / 2 do return q
		if t < 2.0 / 3 do return p + (q - p) * (2.0 / 3 - t) * 6
		return p
	}
	h := f64(hsla.h) / 360
	s, l := hsla.s, hsla.l
	r, g, b := l, l, l // achromatic
	if s != 0 {
		q := l * (1 + s) if l < 0.5 else l + s - l * s
		p := 2 * l - q
		r = hue_to_rgb(p, q, h + 1.0 / 3)
		g = hue_to_rgb(p, q, h)
		b = hue_to_rgb(p, q, h - 1.0 / 3)
	}
	return rgba_create(js_round(r * 255), js_round(g * 255), js_round(b * 255), hsla.a)
}

hsva_from_rgba :: proc(rgba: RGBA) -> HSVA {
	r, g, b := f64(rgba.r) / 255, f64(rgba.g) / 255, f64(rgba.b) / 255
	high, low := max(r, g, b), min(r, g, b)
	delta := high - low
	s := 0 if high == 0 else delta / high
	m: f64
	switch {
	case delta == 0: m = 0
	case high == r: m = math.mod(math.mod((g - b) / delta, 6) + 6, 6)
	case high == g: m = (b - r) / delta + 2
	case: m = (r - g) / delta + 4
	}
	return hsva_create(js_round(m * 60), s, high, rgba.a)
}

hsva_to_rgba :: proc(hsva: HSVA) -> RGBA {
	h := f64(hsva.h)
	c := hsva.v * hsva.s
	x := c * (1 - abs(math.mod(h / 60, 2) - 1))
	m := hsva.v - c
	r, g, b: f64
	switch {
	case h < 60: r, g = c, x
	case h < 120: r, g = x, c
	case h < 180: g, b = c, x
	case h < 240: g, b = x, c
	case h < 300: r, b = x, c
	case h <= 360: r, b = c, x
	}
	return rgba_create(js_round((r + m) * 255), js_round((g + m) * 255), js_round((b + m) * 255), hsva.a)
}

// Remembers the HSLA or HSVA it was made from, because the conversion to RGBA loses precision. Compare with color_equals.
Color :: struct {
	rgba: RGBA,
	hsla: Maybe(HSLA),
	hsva: Maybe(HSVA),
}

COLOR_WHITE :: Color{rgba = {255, 255, 255, 1}}
COLOR_BLACK :: Color{rgba = {0, 0, 0, 1}}
COLOR_RED :: Color{rgba = {255, 0, 0, 1}}
COLOR_BLUE :: Color{rgba = {0, 0, 255, 1}}
COLOR_GREEN :: Color{rgba = {0, 255, 0, 1}}
COLOR_CYAN :: Color{rgba = {0, 255, 255, 1}}
COLOR_LIGHTGREY :: Color{rgba = {211, 211, 211, 1}}
COLOR_TRANSPARENT :: Color{}

color_from_rgba :: proc(rgba: RGBA) -> Color {return {rgba = rgba}}
color_from_hsla :: proc(hsla: HSLA) -> Color {return {rgba = hsla_to_rgba(hsla), hsla = hsla}}
color_from_hsva :: proc(hsva: HSVA) -> Color {return {rgba = hsva_to_rgba(hsva), hsva = hsva}}
color_create :: proc {
	color_from_rgba,
	color_from_hsla,
	color_from_hsva,
}

// Red if `hex` is invalid.
color_from_hex :: proc(hex: string) -> Color {
	return color_css_parse_hex(hex) or_else COLOR_RED
}

color_hsla :: proc(c: Color) -> HSLA {
	return c.hsla.? or_else hsla_from_rgba(c.rgba)
}

color_hsva :: proc(c: Color) -> HSVA {
	return c.hsva.? or_else hsva_from_rgba(c.rgba)
}

color_equals :: proc(a, b: Color) -> bool {
	return a.rgba == b.rgba && color_hsla(a) == color_hsla(b) && color_hsva(a) == color_hsva(b)
}

// http://www.w3.org/TR/WCAG20/#relativeluminancedef. Returns the number in the set [0, 1]. O => Darkest Black. 1 => Lightest white.
color_get_relative_luminance :: proc(c: Color) -> f64 {
	linear :: proc(color: int) -> f64 {
		x := f64(color) / 255
		return x / 12.92 if x <= 0.03928 else math.pow((x + 0.055) / 1.055, 2.4)
	}
	return round_float(0.2126 * linear(c.rgba.r) + 0.7152 * linear(c.rgba.g) + 0.0722 * linear(c.rgba.b), 4)
}

// Reduces the "foreground" color on this "background" color until it is below the relative luminance ratio.
color_reduce_relative_luminance :: proc(background, foreground: Color, ratio: f64) -> Color {
	fg := foreground.rgba
	cr := color_get_contrast_ratio(background, foreground)
	for cr < ratio && (fg.r > 0 || fg.g > 0 || fg.b > 0) {
		// Reduce by 10% until the ratio is hit
		for c in ([3]^int{&fg.r, &fg.g, &fg.b}) do c^ -= int(math.ceil(f64(c^) * 0.1))
		cr = color_get_contrast_ratio(background, {rgba = {fg.r, fg.g, fg.b, 1}})
	}
	return {rgba = {fg.r, fg.g, fg.b, 1}}
}

// Increases the "foreground" color on this "background" color until it is below the relative luminance ratio.
color_increase_relative_luminance :: proc(background, foreground: Color, ratio: f64) -> Color {
	fg := foreground.rgba
	cr := color_get_contrast_ratio(background, foreground)
	for cr < ratio && (fg.r < 255 || fg.g < 255 || fg.b < 255) {
		for c in ([3]^int{&fg.r, &fg.g, &fg.b}) do c^ = min(255, c^ + int(math.ceil(f64(255 - c^) * 0.1)))
		cr = color_get_contrast_ratio(background, {rgba = {fg.r, fg.g, fg.b, 1}})
	}
	return {rgba = {fg.r, fg.g, fg.b, 1}}
}

// http://www.w3.org/TR/WCAG20/#contrast-ratiodef. Returns the contrast ration number in the set [1, 21].
color_get_contrast_ratio :: proc(a, b: Color) -> f64 {
	lum1, lum2 := color_get_relative_luminance(a), color_get_relative_luminance(b)
	return (lum1 + 0.05) / (lum2 + 0.05) if lum1 > lum2 else (lum2 + 0.05) / (lum1 + 0.05)
}

// http://24ways.org/2010/calculating-color-contrast
color_is_darker :: proc(c: Color) -> bool {
	return c.rgba.r * 299 + c.rgba.g * 587 + c.rgba.b * 114 < 128 * 1000
}

color_is_lighter :: proc(c: Color) -> bool {
	return !color_is_darker(c)
}

color_is_lighter_than :: proc(c, another: Color) -> bool {
	return color_get_relative_luminance(c) > color_get_relative_luminance(another)
}

color_is_darker_than :: proc(c, another: Color) -> bool {
	return color_get_relative_luminance(c) < color_get_relative_luminance(another)
}

// Based on xterm.js: https://github.com/xtermjs/xterm.js/blob/44f9fa39ae03e2ca6d28354d88a399608686770e/src/common/Color.ts#L288
// Changes `foreground` so that it has at least the contrast `ratio` on `background`, as far as that is possible.
color_ensure_constrast :: proc(background, foreground: Color, ratio: f64) -> Color {
	if color_get_contrast_ratio(background, foreground) >= ratio do return foreground
	first, second := color_increase_relative_luminance, color_reduce_relative_luminance
	if color_get_relative_luminance(foreground) < color_get_relative_luminance(background) do first, second = second, first
	a := first(background, foreground, ratio)
	a_ratio := color_get_contrast_ratio(background, a)
	if a_ratio >= ratio do return a
	b := second(background, foreground, ratio)
	return a if a_ratio > color_get_contrast_ratio(background, b) else b
}

color_lighten :: proc(c: Color, factor: f64) -> Color {
	hsla := color_hsla(c)
	return color_from_hsla(hsla_create(f64(hsla.h), hsla.s, hsla.l + hsla.l * factor, hsla.a))
}

color_darken :: proc(c: Color, factor: f64) -> Color {
	return color_lighten(c, -factor)
}

color_transparent :: proc(c: Color, factor: f64) -> Color {
	return {rgba = {c.rgba.r, c.rgba.g, c.rgba.b, unit(c.rgba.a * factor)}}
}

color_is_transparent :: proc(c: Color) -> bool {return c.rgba.a == 0}

color_is_opaque :: proc(c: Color) -> bool {return c.rgba.a == 1}

color_opposite :: proc(c: Color) -> Color {
	return {rgba = {255 - c.rgba.r, 255 - c.rgba.g, 255 - c.rgba.b, c.rgba.a}}
}

@(private = "file")
channels :: proc(c: Color) -> [3]f64 {
	return {f64(c.rgba.r), f64(c.rgba.g), f64(c.rgba.b)}
}

@(private = "file")
from_channels :: proc(c: [3]f64, a: f64) -> Color {
	return {rgba = rgba_create(c.r, c.g, c.b, a)}
}

// `c` over `other`
color_blend :: proc(c, other: Color) -> Color {
	this_a, color_a := c.rgba.a, other.rgba.a
	a := this_a + color_a * (1 - this_a)
	if a < 1e-6 do return COLOR_TRANSPARENT
	return from_channels(channels(c) * this_a / a + channels(other) * color_a * (1 - this_a) / a, a)
}

// Factor 0 gives `c`, factor 1 gives `other`.
color_mix :: proc(c, other: Color, factor: f64 = 0.5) -> Color {
	f := clamp(factor, 0, 1)
	from, to := channels(c), channels(other)
	return from_channels(from + (to - from) * f, c.rgba.a + (other.rgba.a - c.rgba.a) * f)
}

color_make_opaque :: proc(c, opaque_background: Color) -> Color {
	// only allow to blend onto a non-opaque color onto a opaque color
	if color_is_opaque(c) || !color_is_opaque(opaque_background) do return c
	// https://stackoverflow.com/questions/12228548/finding-equivalent-color-with-opacity
	bg := channels(opaque_background)
	return from_channels(bg - c.rgba.a * (bg - channels(c)), 1)
}

// Puts `c` on top of the backgrounds, the last of which is the lowest. There must be at least one.
color_flatten :: proc(c: Color, backgrounds: ..Color) -> Color {
	flatten_one :: proc(fg, bg: Color) -> Color {
		return from_channels((1 - fg.rgba.a) * channels(bg) + fg.rgba.a * channels(fg), 1)
	}
	background := backgrounds[len(backgrounds) - 1]
	#reverse for color in backgrounds[:len(backgrounds) - 1] do background = flatten_one(color, background)
	return flatten_one(c, background)
}

// 0xRRGGBBAA
color_to_number_32_bit :: proc(c: Color) -> u32 {
	return u32(c.rgba.r) << 24 | u32(c.rgba.g) << 16 | u32(c.rgba.b) << 8 | u32(c.rgba.a * 255)
}

color_get_lighter_color :: proc(of, relative: Color, factor: f64 = 0.5) -> Color {
	lum1, lum2 := color_get_relative_luminance(of), color_get_relative_luminance(relative)
	if lum1 > lum2 do return of
	return color_lighten(of, (factor if factor != 0 else 0.5) * (lum2 - lum1) / lum2)
}

color_get_darker_color :: proc(of, relative: Color, factor: f64 = 0.5) -> Color {
	lum1, lum2 := color_get_relative_luminance(of), color_get_relative_luminance(relative)
	if lum1 < lum2 do return of
	return color_darken(of, (factor if factor != 0 else 0.5) * (lum1 - lum2) / lum1)
}

// The CSS form: #rrggbb if opaque, else rgba(r, g, b, a).
color_to_string :: proc(c: Color, allocator := context.allocator) -> string {
	return color_css_format(c, allocator)
}

// `x.toFixed(2)` for x in [0, 1]. Ties round up; the only ones are at odd multiples of 1/8.
@(private = "file")
to_fixed_2 :: proc(x: f64) -> string {
	if e := x * 8; e == math.floor(e) && int(e) & 1 == 1 {
		return fmt.tprintf("0.%02d", int(x * 100) + 1)
	}
	return fmt.tprintf("%.2f", x)
}

@(private = "file")
percent :: proc(x: f64) -> int {return int(js_round(x * 100))}

color_css_format_rgb :: proc(c: Color, allocator := context.allocator) -> string {
	if c.rgba.a != 1 do return color_css_format_rgba(c, allocator)
	return fmt.aprintf("rgb(%d, %d, %d)", c.rgba.r, c.rgba.g, c.rgba.b, allocator = allocator)
}

color_css_format_rgba :: proc(c: Color, allocator := context.allocator) -> string {
	alpha := strings.trim_right(strings.trim_right(to_fixed_2(c.rgba.a), "0"), ".")
	if alpha == "" do alpha = "0"
	return fmt.aprintf("rgba(%d, %d, %d, %s)", c.rgba.r, c.rgba.g, c.rgba.b, alpha, allocator = allocator)
}

color_css_format_hsl :: proc(c: Color, allocator := context.allocator) -> string {
	hsla := color_hsla(c)
	if hsla.a != 1 do return color_css_format_hsla(c, allocator)
	return fmt.aprintf("hsl(%d, %d%%, %d%%)", hsla.h, percent(hsla.s), percent(hsla.l), allocator = allocator)
}

color_css_format_hsla :: proc(c: Color, allocator := context.allocator) -> string {
	hsla := color_hsla(c)
	return fmt.aprintf(
		"hsla(%d, %d%%, %d%%, %s)",
		hsla.h, percent(hsla.s), percent(hsla.l), to_fixed_2(hsla.a), allocator = allocator,
	)
}

// #RRGGBB; ignores alpha
color_css_format_hex :: proc(c: Color, allocator := context.allocator) -> string {
	return fmt.aprintf("#%02x%02x%02x", c.rgba.r, c.rgba.g, c.rgba.b, allocator = allocator)
}

// #RRGGBBAA, or #RRGGBB if `compact` and opaque
color_css_format_hex_a :: proc(c: Color, compact := false, allocator := context.allocator) -> string {
	if compact && c.rgba.a == 1 do return color_css_format_hex(c, allocator)
	return fmt.aprintf(
		"#%02x%02x%02x%02x",
		c.rgba.r, c.rgba.g, c.rgba.b, int(js_round(c.rgba.a * 255)), allocator = allocator,
	)
}

color_css_format :: proc(c: Color, allocator := context.allocator) -> string {
	if color_is_opaque(c) do return color_css_format_hex(c, allocator)
	return color_css_format_rgba(c, allocator)
}

Color_Css_Error :: enum u8 {
	None,
	Unknown, // upstream returns null
	Invalid_Format, // upstream throws: a malformed rgb() or rgba()
}

// Parses `transparent`, #-notations, rgb(r, g, b), rgba(r, g, b, a) and named colors.
color_css_parse :: proc(css: string) -> (color: Color, err: Color_Css_Error) {
	if css == "transparent" do return COLOR_TRANSPARENT, nil
	if strings.has_prefix(css, "#") {
		c, ok := color_css_parse_hex(css)
		return c, nil if ok else .Unknown
	}
	// Upstream's expressions are not anchored, so they can also match further inside.
	if strings.has_prefix(css, "rgba(") do return search_function(css, "rgba(", 4)
	if strings.has_prefix(css, "rgb(") do return search_function(css, "rgb(", 3)
	i, ok := slice.binary_search_by(
		COLOR_NAMES[:],
		css,
		proc(e: Color_Name, name: string) -> slice.Ordering {return slice.cmp(e.name, name)},
	)
	if !ok do return {}, .Unknown
	rgb := COLOR_NAMES[i].rgb
	return {rgba = {int(rgb.r), int(rgb.g), int(rgb.b), 1}}, nil
}

@(private = "file")
search_function :: proc(css, name: string, count: int) -> (Color, Color_Css_Error) {
	digits :: proc(s: string, i: ^int) -> bool {
		start := i^
		for i^ < len(s) && s[i^] >= '0' && s[i^] <= '9' do i^ += 1
		return i^ > start
	}
	match :: proc(s: string, count: int) -> (v: [4]f64, ok: bool) {
		v[3] = 1
		i := 0
		for k in 0 ..< count {
			if k > 0 {
				if i >= len(s) || s[i] != ',' do return
				i += 1
				for i < len(s) && s[i] == ' ' do i += 1
			}
			start := i
			if i < len(s) && (s[i] == '+' || s[i] == '-') do i += 1
			digits(s, &i) or_return
			if k == 3 && i < len(s) && s[i] == '.' {
				i += 1
				digits(s, &i) or_return
			}
			v[k] = strconv.parse_f64(s[start:i]) or_return
		}
		return v, i < len(s) && s[i] == ')'
	}
	rest := css
	for {
		at := strings.index(rest, name)
		if at < 0 do return {}, .Invalid_Format
		rest = rest[at + len(name):]
		if v, ok := match(rest, count); ok do return {rgba = rgba_create(v[0], v[1], v[2], v[3])}, nil
	}
}

// #RRGGBB, #RRGGBBAA, #RGB or #RGBA. Like upstream, characters that are not hexadecimal digits count as 0.
color_css_parse_hex :: proc(hex: string) -> (color: Color, ok: bool) #optional_ok {
	if len(hex) == 0 || hex[0] != '#' do return
	digit :: proc(c: u8) -> int {
		switch c {
		case '0' ..= '9': return int(c - '0')
		case 'a' ..= 'f': return int(c - 'a') + 10
		case 'A' ..= 'F': return int(c - 'A') + 10
		}
		return 0
	}
	v := [4]int{3 = 255}
	switch len(hex) {
	case 7, 9:
		for i in 0 ..< (len(hex) - 1) / 2 do v[i] = 16 * digit(hex[1 + 2 * i]) + digit(hex[2 + 2 * i])
	case 4, 5:
		for i in 0 ..< len(hex) - 1 do v[i] = 17 * digit(hex[1 + i])
	case: return
	}
	return {rgba = {v[0], v[1], v[2], unit(f64(v[3]) / 255)}}, true
}
