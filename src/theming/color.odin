// Ported from pierre/packages/theming/src/modules/color.ts (Apache-2.0)
// Color and contrast primitives on color text. "" stands for upstream's `undefined`.
package theming

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "hc:base"

// The primary-foreground floor (WCAG AA large text), used when picking the most legible foreground for a surface.
MIN_READABLE_RATIO :: 3.0
// The muted-text floor (WCAG AA normal text), used when deciding whether a muted token is readable on a surface.
MIN_MUTED_RATIO :: 4.5

// Math.round
@(private)
js_round :: proc(x: f64) -> f64 {
	return math.floor(x + 0.5)
}

@(private = "file")
is_hex :: proc(s: string) -> bool {
	for c in transmute([]u8)s do switch c {
	case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
	case: return false
	}
	return true
}

// The alpha component of a functional color notation: `rgb(0 0 0 / 0)` or `rgba(0, 0, 0, 0)`. "" if there is none.
@(private = "file")
get_functional_alpha :: proc(color: string) -> string {
	open := strings.index_byte(color, '(')
	if open <= 0 || !strings.has_suffix(color, ")") do return ""
	name := base.text_trim(color[:open])
	known := false
	for f in ([?]string{"rgb", "rgba", "hsl", "hsla", "hwb", "lab", "lch", "oklab", "oklch", "color"}) do known ||= f == name
	if !known do return ""

	inner := base.text_trim(color[open + 1:len(color) - 1])
	if slash := strings.last_index_byte(inner, '/'); slash >= 0 do return base.text_trim(inner[slash + 1:])
	if (name == "rgba" || name == "hsla") && strings.count(inner, ",") == 3 {
		return base.text_trim(inner[strings.last_index_byte(inner, ',') + 1:])
	}
	return ""
}

// ^0(\.0+)?%?$
@(private = "file")
is_alpha_zero :: proc(alpha: string) -> bool {
	s := strings.trim_suffix(alpha, "%")
	if len(s) == 0 || s[0] != '0' do return false
	if len(s) == 1 do return true
	if len(s) < 3 || s[1] != '.' do return false
	for c in transmute([]u8)s[2:] do if c != '0' do return false
	return true
}

// Parses #rgb, #rrggbb and #rrggbbaa. Channels are 0..255, alpha is 0..1.
parse_hex_rgba :: proc(color: string) -> (rgba: [4]f64, ok: bool) {
	s := base.text_trim(color)
	if len(s) == 0 || s[0] != '#' do return
	// Upstream's expression ends with \b: anything may follow the digits, except for another word character.
	n := 1
	for n < len(s) && (s[n] == '_' || s[n] >= '0' && s[n] <= '9' || s[n] | 0x20 >= 'a' && s[n] | 0x20 <= 'z') do n += 1
	hex := s[1:n]
	if !is_hex(hex) do return
	value, _ := strconv.parse_u64_of_base(hex, 16)
	switch len(hex) {
	case 3:
		return {f64(value >> 8 * 17), f64(value >> 4 & 15 * 17), f64(value & 15 * 17), 1}, true
	case 6:
		return {f64(value >> 16), f64(value >> 8 & 255), f64(value & 255), 1}, true
	case 8:
		return {f64(value >> 24), f64(value >> 16 & 255), f64(value >> 8 & 255), f64(value & 255) / 255}, true
	}
	return
}

// WCAG relative luminance in 0..1. Not ok for anything but hex colors. The alpha byte is IGNORED.
relative_luminance :: proc(color: string) -> (luminance: f64, ok: bool) {
	channel :: proc(v: f64) -> f64 {
		return v / 12.92 if v <= 0.03928 else math.pow((v + 0.055) / 1.055, 2.4)
	}
	rgba := parse_hex_rgba(color) or_return
	return 0.2126 * channel(rgba.r / 255) + 0.7152 * channel(rgba.g / 255) + 0.0722 * channel(rgba.b / 255), true
}

// WCAG contrast ratio between two luminances; symmetric.
contrast_ratio :: proc(a, b: f64) -> f64 {
	return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

// #rrggbb of the mix fg * weight + bg * (1 - weight), with JavaScript's rounding.
@(private = "file")
mix_hex :: proc(fg, bg: [4]f64, weight: f64, allocator: runtime.Allocator) -> string {
	v: [3]int
	for i in 0 ..< 3 do v[i] = int(js_round(fg[i] * weight + bg[i] * (1 - weight)))
	return fmt.aprintf("#%02x%02x%02x", v.r, v.g, v.b, allocator = allocator)
}

// Composites a hex foreground over a hex background, to measure the contrast that a semi-transparent token really has.
// The alpha of the background is ignored. Not ok when either color is missing or not a hex color. Owned by the caller.
composite_over_bg :: proc(fg_color, bg_color: string, allocator := context.allocator) -> (color: string, ok: bool) {
	fg := parse_hex_rgba(fg_color) or_return
	bg := parse_hex_rgba(bg_color) or_return
	return mix_hex(fg, bg, fg.a, allocator), true
}

// True for `transparent`, a zero-alpha hex color and a functional color whose alpha is zero. False for "".
is_fully_transparent :: proc(color: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	s := strings.to_lower(base.text_trim(color), context.temp_allocator)
	if s == "transparent" do return true
	if len(s) > 0 && s[0] == '#' && is_hex(s[1:]) do return len(s) == 5 && s[4] == '0' || len(s) == 9 && s[7:] == "00"
	return is_alpha_zero(get_functional_alpha(s))
}

// True when a surface is perceptually dark. Falls back to a light foreground hint when the background is not a hex color.
is_dark_surface :: proc(bg: string, fg_hint := "") -> bool {
	if l, ok := relative_luminance(bg); ok do return l < 0.4
	l, ok := relative_luminance(fg_hint)
	return ok && l > 0.6
}

// True when two colors read as the same surface: equal text, or close enough in luminance that a border tuned for one looks
// right on the other. Missing colors never match.
surfaces_match :: proc(a, b: string) -> bool {
	if a == "" || b == "" do return false
	if base.equals_ignore_case(base.text_trim(a), base.text_trim(b)) do return true
	la, a_ok := relative_luminance(a)
	lb, b_ok := relative_luminance(b)
	return a_ok && b_ok && abs(la - lb) < 0.06
}

// True when `hover` is closer in luminance to `fg` than to `bg`, so that the hover surface would erase the row text.
// False when a color is missing or not hex: unknown formats are trusted.
hover_would_erase_text :: proc(hover, bg, fg: string) -> bool {
	hover_l, hover_ok := relative_luminance(hover)
	bg_l, bg_ok := relative_luminance(bg)
	fg_l, fg_ok := relative_luminance(fg)
	return hover_ok && bg_ok && fg_ok && abs(hover_l - fg_l) < abs(hover_l - bg_l)
}

// The first candidate that is readable on `bg`; else the one with the highest contrast; else the first that is not "".
// The result is one of the candidates, or "".
pick_readable_foreground :: proc(bg: string, candidates: []string) -> string {
	first_defined := ""
	for c in candidates do if c != "" {
		first_defined = c
		break
	}
	bg_l, bg_ok := relative_luminance(bg)
	if !bg_ok do return first_defined
	best := ""
	best_ratio := -1.0
	for candidate in candidates {
		l := relative_luminance(candidate) or_continue
		ratio := contrast_ratio(bg_l, l)
		if ratio >= MIN_READABLE_RATIO do return candidate
		if ratio > best_ratio {
			best = candidate
			best_ratio = ratio
		}
	}
	return best if best != "" else first_defined
}

// Mixes the foreground toward `bg` until it clears MIN_MUTED_RATIO, stepping from 60% up to 90%; the foreground itself is the
// final fallback. For colors that are not hex, upstream returns a CSS color-mix() at 70% for the browser to evaluate; this
// evaluates it, and returns the foreground if a color cannot be read. Owned by the caller.
derive_muted_fg :: proc(primary_fg, bg: string, allocator := context.allocator) -> string {
	fg_rgba, fg_ok := parse_hex_rgba(primary_fg)
	bg_rgba, bg_ok := parse_hex_rgba(bg)
	if !fg_ok || !bg_ok {
		a, a_ok := parse_color(primary_fg)
		b, b_ok := parse_color(bg)
		if !a_ok || !b_ok do return strings.clone(primary_fg, allocator)
		// color-mix interpolates premultiplied channels.
		alpha := a.a * 0.7 + b.a * 0.3
		if alpha <= 0 do return strings.clone("#00000000", allocator)
		return format_hex({
			(a.r * a.a * 0.7 + b.r * b.a * 0.3) / alpha,
			(a.g * a.a * 0.7 + b.g * b.a * 0.3) / alpha,
			(a.b * a.a * 0.7 + b.b * b.a * 0.3) / alpha,
			alpha,
		}, allocator)
	}
	bg_l, _ := relative_luminance(bg)
	for weight in ([?]f64{0.6, 0.7, 0.8, 0.9}) {
		hex := mix_hex(fg_rgba, bg_rgba, weight, allocator)
		l, _ := relative_luminance(hex)
		if contrast_ratio(bg_l, l) >= MIN_MUTED_RATIO do return hex
		delete(hex, allocator)
	}
	return strings.clone(primary_fg, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Native additions: from color text to numbers and back

// Reads hex colors, `transparent`, rgb(), rgba(), named colors and color(display-p3 r g b / a). Display P3 colors are
// converted to sRGB and clipped to its gamut.
parse_color :: proc(text: string) -> (color: Color, ok: bool) #optional_ok {
	s := base.text_trim(text)
	if s == "" do return
	if s[0] == '#' && !is_hex(s[1:]) do return
	if p3, is_p3 := parse_display_p3(s); is_p3 {
		r, g, b := p3_to_srgb(p3.r, p3.g, p3.b)
		return {f32(clamp(r, 0, 1)), f32(clamp(g, 0, 1)), f32(clamp(b, 0, 1)), f32(p3.a)}, true
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	parsed, err := base.color_css_parse(strings.to_lower(s, context.temp_allocator))
	if err != nil do return
	c := parsed.rgba
	return {f32(c.r) / 255, f32(c.g) / 255, f32(c.b) / 255, f32(c.a)}, true
}

// #rrggbb, or #rrggbbaa if the color is not opaque. Owned by the caller.
format_hex :: proc(color: Color, allocator := context.allocator) -> string {
	v: [4]int
	for i in 0 ..< 4 do v[i] = int(js_round(f64(clamp(color[i], 0, 1)) * 255))
	if v.a == 255 do return fmt.aprintf("#%02x%02x%02x", v.r, v.g, v.b, allocator = allocator)
	return fmt.aprintf("#%02x%02x%02x%02x", v.r, v.g, v.b, v.a, allocator = allocator)
}
