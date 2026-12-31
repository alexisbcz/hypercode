// Ported from vscode/src/vs/workbench/contrib/terminal/common/terminalColorRegistry.ts (MIT)
// Theme colours of a session, and the colour rules that a renderer applies to cells (xterm.js/src/common/Color.ts, MIT).
package hc_terminal

import "core:math"
import "hc:base"
import "hc:ghostty"
import "hc:gfx"

Rgb :: ghostty.Color_Rgb

// Colours that programs can see and change are opaque. The rest is for the renderer only.
Theme :: struct {
	dark:                    bool,
	background, foreground:  Rgb,
	cursor:                  Maybe(Rgb), // nil = foreground
	ansi:                    [16]Rgb,
	extended:                Maybe([240]Rgb), // colours 16..255; nil = the xterm cube and greys

	cursor_text:             Maybe(gfx.Color), // nil = background
	selection_background:    gfx.Color,
	selection_inactive:      gfx.Color,
	selection_foreground:    Maybe(gfx.Color),
	find_match_background:   gfx.Color, // the selected match
	find_match_border:       gfx.Color,
	find_highlight:          gfx.Color, // the other matches
	find_highlight_border:   gfx.Color,
	hover_highlight:         gfx.Color,
	overview_ruler_find:     gfx.Color,
	overview_ruler_cursor:   gfx.Color,
	command_success:         gfx.Color, // decorations beside commands
	command_error:           gfx.Color,
	command_default:         gfx.Color,
}

rgb :: proc "contextless" (hex: u32) -> Rgb {
	return {u8(hex >> 16), u8(hex >> 8), u8(hex)}
}

@(private = "file")
rgba :: proc "contextless" (hex: u32, alpha: f32 = 1) -> gfx.Color {
	c := rgb(hex)
	return {f32(c.r) / 255, f32(c.g) / 255, f32(c.b) / 255, alpha}
}

to_gfx_color :: proc "contextless" (c: Rgb, alpha: f32 = 1) -> gfx.Color {
	return {f32(c.r) / 255, f32(c.g) / 255, f32(c.b) / 255, alpha}
}

// VS Code's registered defaults on top of the editor background of its default themes.
default_theme :: proc(dark: bool) -> (t: Theme) {
	t.dark = dark
	DARK := [16]u32{0x000000, 0xcd3131, 0x0dbc79, 0xe5e510, 0x2472c8, 0xbc3fbc, 0x11a8cd, 0xe5e5e5, 0x666666, 0xf14c4c, 0x23d18b, 0xf5f543, 0x3b8eea, 0xd670d6, 0x29b8db, 0xe5e5e5}
	LIGHT := [16]u32{0x000000, 0xcd3131, 0x107c10, 0x949800, 0x0451a5, 0xbc05bc, 0x0598bc, 0x555555, 0x666666, 0xf14c4c, 0x14ce14, 0xb5ba00, 0x3b8eea, 0xd670d6, 0x29b8db, 0xa5a5a5}
	for &c, i in t.ansi do c = rgb(DARK[i] if dark else LIGHT[i])
	if dark {
		t.background, t.foreground = rgb(0x1e1e1e), rgb(0xcccccc)
		t.selection_background, t.selection_inactive = rgba(0x264f78), rgba(0x3a3d41)
		t.find_match_background, t.find_highlight = rgba(0x515c6a), rgba(0xea5c00, 0.33)
		t.hover_highlight = rgba(0x264f78, 0.25)
		t.command_default = rgba(0xffffff, 0.25)
		t.command_success = rgba(0x1b81a8)
	} else {
		t.background, t.foreground = rgb(0xffffff), rgb(0x333333)
		t.selection_background, t.selection_inactive = rgba(0xadd6ff), rgba(0xe5ebf1)
		t.find_match_background, t.find_highlight = rgba(0xa8ac94), rgba(0xea5c00, 0.33)
		t.hover_highlight = rgba(0xadd6ff, 0.15)
		t.command_default = rgba(0x000000, 0.25)
		t.command_success = rgba(0x2090d3)
	}
	t.command_error = rgba(0xf14c4c if dark else 0xe51400)
	t.overview_ruler_cursor = rgba(0xa0a0a0, 0.8)
	t.overview_ruler_find = rgba(0xd18616, 0.49)
	return
}

@(private)
theme_destroy :: proc(s: ^Session) {} // a Theme owns nothing

// Programs that asked for it (mode 2031) are told when dark and light change.
session_set_theme :: proc(s: ^Session, theme: Theme) {
	changed_scheme := s.theme != {} && s.theme.dark != theme.dark
	s.theme = theme
	t := theme
	palette: [256]Rgb
	ghostty.color_palette_default(&palette)
	copy(palette[:16], t.ansi[:])
	if extended, ok := t.extended.?; ok do copy(palette[16:], extended[:])
	ghostty.terminal_set(s.vt, .Color_Palette, &palette)
	ghostty.terminal_set(s.vt, .Color_Foreground, &t.foreground)
	ghostty.terminal_set(s.vt, .Color_Background, &t.background)
	cursor, has_cursor := t.cursor.?
	ghostty.terminal_set(s.vt, .Color_Cursor, &cursor if has_cursor else nil)
	if changed_scheme && mode_is_set(s, ghostty.MODE_REPORT_COLOR_SCHEME) {
		buffer: [32]u8
		written: uint
		scheme := ghostty.Color_Scheme.Dark if theme.dark else .Light
		if ghostty.color_scheme_report_encode(scheme, &buffer[0], len(buffer), &written) == .Success do write_raw(s, buffer[:written])
	}
	request_frame(s)
	dispatch_events(s)
}

session_set_settings :: proc(s: ^Session, settings: Settings) {
	s.settings = settings
	v := settings
	ghostty.terminal_set(s.vt, .Default_Cursor_Style, &v.cursor_style)
	ghostty.terminal_set(s.vt, .Default_Cursor_Blink, &v.cursor_blink)
	ghostty.terminal_set(s.vt, .Title_Report, &v.title_reports)
	limit := u64(IMAGE_STORAGE_LIMIT) if v.enable_images else 0
	ghostty.terminal_set(s.vt, .Kitty_Image_Storage_Limit, &limit)
	selection_apply_settings(s)
	request_frame(s)
	dispatch_events(s)
}

// ---------------------------------------------------------------------------------------------------------------------
// Minimum contrast

@(private = "file")
luminance :: proc(c: Rgb) -> f64 {
	channel :: proc(v: u8) -> f64 {
		x := f64(v) / 255
		return x / 12.92 if x <= 0.03928 else math.pow((x + 0.055) / 1.055, 2.4)
	}
	return channel(c.r) * 0.2126 + channel(c.g) * 0.7152 + channel(c.b) * 0.0722
}

@(private = "file")
contrast :: proc(a, b: f64) -> f64 {
	return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

// The foreground moved towards black or white in steps of 10% until it has the wanted contrast, or as close as it gets.
ensure_contrast :: proc(background, foreground: Rgb, ratio: f32) -> Rgb {
	target := f64(ratio)
	bg := luminance(background)
	fg := luminance(foreground)
	if ratio <= 1 || contrast(bg, fg) >= target do return foreground

	move :: proc(bg: f64, start: Rgb, target: f64, lighter: bool) -> (c: Rgb, reached: f64) {
		c = start
		reached = contrast(bg, luminance(c))
		limit := Rgb{255, 255, 255} if lighter else Rgb{}
		for reached < target && c != limit {
			for v in ([3]^u8{&c.r, &c.g, &c.b}) {
				if lighter do v^ += u8((255 - int(v^) + 9) / 10)
				else do v^ -= u8((int(v^) + 9) / 10)
			}
			reached = contrast(bg, luminance(c))
		}
		return
	}
	lighter := fg >= bg
	first, first_ratio := move(bg, foreground, target, lighter)
	if first_ratio >= target do return first
	second, second_ratio := move(bg, foreground, target, !lighter)
	return first if first_ratio > second_ratio else second
}

// Converts a theme colour ("#rrggbb", "rgb(..)"), without its alpha.
rgb_from_base_color :: proc(c: base.Color) -> Rgb {
	return {u8(c.rgba.r), u8(c.rgba.g), u8(c.rgba.b)}
}
