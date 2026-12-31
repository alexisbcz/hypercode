// Ported from vscode/src/vs/workbench/contrib/terminal/common/terminalColorRegistry.ts (MIT)
// Also the terminal colours of terminalContrib/stickyScroll/browser/terminalStickyScrollColorRegistry.ts.
// The colours of a terminal from a VS Code theme, with the defaults that VS Code registers for the missing ones.
package terminal_ui

import "core:math"
import "hc:dom"
import "hc:gfx"
import "hc:terminal"
import "hc:theming"

Theme_Kind :: enum u8 {
	Dark,
	Light,
	High_Contrast_Dark,
	High_Contrast_Light,
}

// Colours that the view uses besides those of terminal.Theme.
Ui_Colors :: struct {
	kind:                  Theme_Kind,
	background:            gfx.Color,
	border:                gfx.Color, // terminal.border
	overview_ruler_border: gfx.Color,
	drop_background:       gfx.Color,
	initial_hint:          gfx.Color,
	focus_border:          gfx.Color,
	contrast_border:       gfx.Color, // transparent outside high contrast
	sticky_background:     gfx.Color,
	sticky_hover:          gfx.Color,
	sticky_border:         gfx.Color,
	scrollbar_shadow:      gfx.Color,
	slider, slider_hover, slider_active: gfx.Color,
	widget_background, widget_foreground, widget_border: gfx.Color,
	sash_border:           gfx.Color,
	input_background, input_foreground, input_border, input_placeholder: gfx.Color,
	option_border, option_background, option_foreground, option_hover: gfx.Color,
	error_foreground:      gfx.Color,
	error_background, error_border: gfx.Color,
	toolbar_hover:         gfx.Color,
}

theme_kind :: proc(t: ^theming.Theme, high_contrast: bool) -> Theme_Kind {
	if t.type == .Light do return .High_Contrast_Light if high_contrast else .Light
	return .High_Contrast_Dark if high_contrast else .Dark
}

// `background_id` is the colour of the place that holds the terminal, used when the theme sets no terminal.background:
// "panel.background", "editor.background" or "sideBar.background". The results own nothing.
theme_colors :: proc(t: ^theming.Theme, kind: Theme_Kind, background_id := "panel.background") -> (theme: terminal.Theme, ui: Ui_Colors) {
	Lookup :: struct {
		theme: ^theming.Theme,
		kind:  Theme_Kind,
	}
	l := Lookup{t, kind}
	// Defaults are 0xRRGGBBAA for dark, light, high contrast dark, high contrast light.
	get :: proc(l: Lookup, id: string, dark, light, hc_dark, hc_light: u32) -> gfx.Color {
		if c, ok := theming.theme_get_color(l.theme, id); ok do return c
		switch l.kind {
		case .Dark:                return hex(dark)
		case .Light:               return hex(light)
		case .High_Contrast_Dark:  return hex(hc_dark)
		case .High_Contrast_Light: return hex(hc_light)
		}
		return {}
	}
	maybe :: proc(l: Lookup, id: string) -> (color: Maybe(gfx.Color)) {
		if c, ok := theming.theme_get_color(l.theme, id); ok do color = c
		return
	}
	fade :: proc(c: gfx.Color, factor: f32) -> gfx.Color {return {c.r, c.g, c.b, c.a * factor}}

	is_high_contrast := kind == .High_Contrast_Dark || kind == .High_Contrast_Light
	theme.dark = kind == .Dark || kind == .High_Contrast_Dark
	editor_background := get(l, "editor.background", 0x1e1e1eff, 0xffffffff, 0x000000ff, 0xffffffff)
	place := maybe(l, background_id).? or_else editor_background
	background := maybe(l, "terminal.background").? or_else place
	// A terminal is opaque: programs ask for this colour and contrast is measured against it.
	background = blend(gfx.Color{editor_background.r, editor_background.g, editor_background.b, 1}, background)
	theme.background = to_rgb(background)
	theme.foreground = to_rgb(blend(background, get(l, "terminal.foreground", 0xccccccff, 0x333333ff, 0xffffffff, 0x292929ff)))
	if c, ok := maybe(l, "terminalCursor.foreground").?; ok do theme.cursor = to_rgb(blend(background, c))
	if c, ok := maybe(l, "terminalCursor.background").?; ok do theme.cursor_text = blend(background, c)

	@(static, rodata) ansi := [Theme_Kind][16]u32 {
		.Dark                = {0x000000, 0xcd3131, 0x0dbc79, 0xe5e510, 0x2472c8, 0xbc3fbc, 0x11a8cd, 0xe5e5e5, 0x666666, 0xf14c4c, 0x23d18b, 0xf5f543, 0x3b8eea, 0xd670d6, 0x29b8db, 0xe5e5e5},
		.Light               = {0x000000, 0xcd3131, 0x107c10, 0x949800, 0x0451a5, 0xbc05bc, 0x0598bc, 0x555555, 0x666666, 0xf14c4c, 0x14ce14, 0xb5ba00, 0x3b8eea, 0xd670d6, 0x29b8db, 0xa5a5a5},
		.High_Contrast_Dark  = {0x000000, 0xcd0000, 0x00cd00, 0xcdcd00, 0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5, 0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00, 0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff},
		.High_Contrast_Light = {0x292929, 0xcd3131, 0x136c13, 0x949800, 0x0451a5, 0xbc05bc, 0x0598bc, 0x555555, 0x666666, 0xcd3131, 0x00bc00, 0xb5ba00, 0x0451a5, 0xbc05bc, 0x0598bc, 0xa5a5a5},
	}
	for id, i in theming.ANSI_COLOR_IDS {
		theme.ansi[i] = to_rgb(blend(background, maybe(l, id).? or_else hex(ansi[kind][i] << 8 | 0xff)))
	}

	theme.selection_background = maybe(l, "terminal.selectionBackground").? or_else get(l, "editor.selectionBackground", 0x264f78ff, 0xadd6ffff, 0xf3f518ff, 0x0f4a85ff)
	theme.selection_inactive = maybe(l, "terminal.inactiveSelectionBackground").? or_else fade(theme.selection_background, 0.7 if kind == .High_Contrast_Dark else 0.5)
	theme.selection_foreground = maybe(l, "terminal.selectionForeground")
	if is_high_contrast && theme.selection_foreground == nil do theme.selection_foreground = hex(0x000000ff if theme.dark else 0xffffffff)
	theme.find_match_background = maybe(l, "terminal.findMatchBackground").? or_else get(l, "editor.findMatchBackground", 0x515c6aff, 0xa8ac94ff, 0, 0x0f4a85ff)
	theme.find_match_border = get(l, "terminal.findMatchBorder", 0, 0, 0xf38518ff, 0x0f4a85ff)
	theme.find_highlight = maybe(l, "terminal.findMatchHighlightBackground").? or_else get(l, "editor.findMatchHighlightBackground", 0xea5c0055, 0xea5c0055, 0, 0)
	theme.find_highlight_border = get(l, "terminal.findMatchHighlightBorder", 0, 0, 0xf38518ff, 0x0f4a85ff)
	theme.hover_highlight = maybe(l, "terminal.hoverHighlightBackground").? or_else fade(get(l, "editor.hoverHighlightBackground", 0x264f7840, 0xadd6ff26, 0xadd6ff26, 0), 0.5)
	theme.overview_ruler_find = get(l, "terminalOverviewRuler.findMatchForeground", 0xd186167e, 0xd186167e, 0xf38518ff, 0x0f4a85ff)
	theme.overview_ruler_cursor = get(l, "terminalOverviewRuler.cursorForeground", 0xa0a0a0cc, 0xa0a0a0cc, 0xa0a0a0cc, 0xa0a0a0cc)
	theme.command_default = get(l, "terminalCommandDecoration.defaultBackground", 0xffffff40, 0x00000040, 0xffffff80, 0x00000040)
	theme.command_success = get(l, "terminalCommandDecoration.successBackground", 0x1b81a8ff, 0x2090d3ff, 0x1b81a8ff, 0x007100ff)
	theme.command_error = get(l, "terminalCommandDecoration.errorBackground", 0xf14c4cff, 0xe51400ff, 0xf14c4cff, 0xb5200dff)

	ui.kind = kind
	ui.background = background
	ui.border = maybe(l, "terminal.border").? or_else get(l, "panel.border", 0x80808059, 0x80808059, 0x6fc3dfff, 0x0f4a85ff)
	ui.overview_ruler_border = maybe(l, "terminalOverviewRuler.border").? or_else get(l, "editorOverviewRuler.border", 0, 0, 0x7f7f7f4d, 0x666666ff) // VS Code's own themes make it nearly invisible
	ui.drop_background = maybe(l, "terminal.dropBackground").? or_else get(l, "editorGroup.dropBackground", 0x53595d80, 0x2677cb2e, 0, 0x0f4a8580)
	ui.initial_hint = get(l, "terminal.initialHintForeground", 0xffffff56, 0x00000077, 0, 0)
	ui.focus_border = get(l, "focusBorder", 0x007fd4ff, 0x0090f1ff, 0xf38518ff, 0x006bbdff)
	ui.contrast_border = get(l, "contrastActiveBorder", 0, 0, 0xf38518ff, 0x006bbdff)
	ui.sticky_background = blend(background, maybe(l, "terminalStickyScroll.background").? or_else background)
	ui.sticky_hover = get(l, "terminalStickyScrollHover.background", 0x2a2d2eff, 0xf0f0f0ff, 0xe48b39ff, 0x0f4a8519)
	ui.sticky_border = get(l, "terminalStickyScroll.border", 0, 0, 0x6fc3dfff, 0x0f4a85ff)
	ui.scrollbar_shadow = get(l, "scrollbar.shadow", 0x000000ff, 0xddddddff, 0, 0)
	ui.slider = get(l, "scrollbarSlider.background", 0x79797966, 0x64646466, 0x6fc3df99, 0x0f4a8566)
	ui.slider_hover = get(l, "scrollbarSlider.hoverBackground", 0x646464b3, 0x646464b3, 0x6fc3dfcc, 0x0f4a85cc)
	ui.slider_active = get(l, "scrollbarSlider.activeBackground", 0xbfbfbf66, 0x00000099, 0x6fc3dfff, 0x0f4a85ff)
	ui.widget_background = get(l, "editorWidget.background", 0x252526ff, 0xf3f3f3ff, 0x0c141fff, 0xffffffff)
	ui.widget_foreground = maybe(l, "editorWidget.foreground").? or_else get(l, "foreground", 0xccccccff, 0x616161ff, 0xffffffff, 0x292929ff)
	ui.widget_border = get(l, "widget.border", 0, 0, 0x6fc3dfff, 0x0f4a85ff)
	ui.sash_border = get(l, "simpleFindWidget.sashBorder", 0x454545ff, 0xc8c8c8ff, 0x6fc3dfff, 0x0f4a85ff)
	ui.input_background = get(l, "input.background", 0x3c3c3cff, 0xffffffff, 0x000000ff, 0xffffffff)
	ui.input_foreground = maybe(l, "input.foreground").? or_else get(l, "foreground", 0xccccccff, 0x616161ff, 0xffffffff, 0x292929ff)
	ui.input_border = get(l, "input.border", 0, 0, 0x6fc3dfff, 0x0f4a85ff)
	ui.input_placeholder = maybe(l, "input.placeholderForeground").? or_else fade(ui.input_foreground, 0.5 if !is_high_contrast else 0.7)
	ui.option_border = get(l, "inputOption.activeBorder", 0x007accff, 0x007accff, 0xf38518ff, 0x0f4a85ff)
	ui.option_background = maybe(l, "inputOption.activeBackground").? or_else (gfx.Color{} if kind == .High_Contrast_Dark else fade(ui.focus_border, 0.4 if kind == .Dark else 0.2))
	ui.option_foreground = get(l, "inputOption.activeForeground", 0xffffffff, 0x000000ff, 0xffffffff, 0x292929ff)
	ui.option_hover = get(l, "inputOption.hoverBackground", 0x5a5d5e80, 0xb8b8b850, 0, 0)
	ui.error_foreground = get(l, "errorForeground", 0xf48771ff, 0xa1260dff, 0xf48771ff, 0xb5200dff)
	ui.error_background = get(l, "inputValidation.errorBackground", 0x5a1d1dff, 0xf2dedeff, 0x000000ff, 0xffffffff)
	ui.error_border = get(l, "inputValidation.errorBorder", 0xbe1100ff, 0xbe1100ff, 0x6fc3dfff, 0x0f4a85ff)
	ui.toolbar_hover = get(l, "toolbar.hoverBackground", 0x5a5d5e50, 0xb8b8b850, 0, 0)
	return
}

// The colours without a VS Code theme.
default_colors :: proc(dark: bool) -> (theme: terminal.Theme, ui: Ui_Colors) {
	empty: theming.Theme
	return theme_colors(&empty, .Dark if dark else .Light)
}

@(private = "file")
hex :: proc "contextless" (c: u32) -> gfx.Color {
	return {f32(c >> 24) / 255, f32(c >> 16 & 0xff) / 255, f32(c >> 8 & 0xff) / 255, f32(c & 0xff) / 255}
}

@(private)
to_rgb :: proc(c: gfx.Color) -> terminal.Rgb {
	byte_of :: proc(v: f32) -> u8 {return u8(math.round(clamp(v, 0, 1) * 255))}
	return {byte_of(c.r), byte_of(c.g), byte_of(c.b)}
}

// `top` over `bottom`; the result has the alpha of an opaque bottom.
@(private)
blend :: proc(bottom, top: gfx.Color) -> gfx.Color {
	a := top.a + bottom.a * (1 - top.a)
	if a <= 0 do return {}
	mix :: proc(b, t, ba, ta, a: f32) -> f32 {return (t * ta + b * ba * (1 - ta)) / a}
	return {mix(bottom.r, top.r, bottom.a, top.a, a), mix(bottom.g, top.g, bottom.a, top.a, a), mix(bottom.b, top.b, bottom.a, top.a, a), a}
}

// Makes the colours known to the stylesheet of the view, on its root element.
@(private)
colors_apply :: proc(root: ^dom.Element, theme: ^terminal.Theme, ui: ^Ui_Colors) {
	set :: proc(root: ^dom.Element, name: string, c: gfx.Color) {dom.style_set_property(root, name, dom.color_to_string(c))}
	set(root, "--terminal-background", ui.background)
	set(root, "--terminal-foreground", terminal.to_gfx_color(theme.foreground))
	set(root, "--terminal-command-default", theme.command_default)
	set(root, "--terminal-command-success", theme.command_success)
	set(root, "--terminal-command-error", theme.command_error)
	set(root, "--terminal-drop-background", ui.drop_background)
	set(root, "--terminal-contrast-border", ui.contrast_border)
	set(root, "--terminal-focus-border", ui.focus_border)
	set(root, "--terminal-sticky-background", ui.sticky_background)
	set(root, "--terminal-sticky-hover", ui.sticky_hover)
	set(root, "--terminal-sticky-border", ui.sticky_border)
	set(root, "--terminal-widget-background", ui.widget_background)
	set(root, "--terminal-widget-foreground", ui.widget_foreground)
	set(root, "--terminal-widget-border", ui.widget_border)
	set(root, "--terminal-sash-border", ui.sash_border)
	set(root, "--terminal-input-background", ui.input_background)
	set(root, "--terminal-input-foreground", ui.input_foreground)
	set(root, "--terminal-input-border", ui.input_border)
	set(root, "--terminal-input-placeholder", ui.input_placeholder)
	set(root, "--terminal-option-border", ui.option_border)
	set(root, "--terminal-option-background", ui.option_background)
	set(root, "--terminal-option-foreground", ui.option_foreground)
	set(root, "--terminal-option-hover", ui.option_hover)
	set(root, "--terminal-error-foreground", ui.error_foreground)
	set(root, "--terminal-error-background", ui.error_background)
	set(root, "--terminal-error-border", ui.error_border)
	set(root, "--terminal-toolbar-hover", ui.toolbar_hover)
	// Names that the widgets of base_ui use
	set(root, "--vscode-scrollbar-shadow", ui.scrollbar_shadow)
	set(root, "--vscode-scrollbarSlider-background", ui.slider)
	set(root, "--vscode-scrollbarSlider-hoverBackground", ui.slider_hover)
	set(root, "--vscode-scrollbarSlider-activeBackground", ui.slider_active)
	set(root, "--vscode-sash-hoverBorder", ui.focus_border)
}
