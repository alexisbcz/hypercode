// Ported from pierre/packages/theming/src/modules/types.ts (Apache-2.0)
// The only theme source of the application. Input: VS Code color themes (JSON). Output, all plain data:
// - UI colors by VS Code color id: theme_get_color(theme, "sideBar.background");
// - one style per token id of the `highlights` package: theme.token_styles;
// - styles for TextMate scopes and for language server semantic tokens: theme_match_scopes, theme_get_semantic_style;
// - the 16 terminal colors: theme.ansi.
package theming

import "base:runtime"
import "hc:base"

Color_Scheme :: enum u8 {
	Light,
	Dark,
}

Color_Mode :: enum u8 {
	System,
	Light,
	Dark,
}

// Straight-alpha sRGB in 0..1, the format of gfx.Color.
Color :: [4]f32

Font_Style :: enum u8 {
	Italic,
	Bold,
	Underline,
	Strikethrough,
}

// The bits are those of Shiki and Pierre Highlights: italic 1, bold 2, underline 4, strikethrough 8.
Font_Styles :: bit_set[Font_Style;u8]

Token_Style :: struct {
	color:          Color,
	has_color:      bool, // false: inherit the editor foreground
	has_font_style: bool, // false: nothing in the theme decides about the font style
	font_style:     Font_Styles,
	weight:         int, // 100 to 900; 0 = not set
}

// One entry of a theme's `tokenColors`. Colors are the theme's own text.
Token_Rule :: struct {
	name:           string,
	scopes:         []string, // selectors; empty applies to everything
	foreground:     string, // "" = not set
	background:     string,
	font_style:     Font_Styles,
	has_font_style: bool,
}

// One entry of a theme's `semanticTokenColors`, e.g. "variable.readonly:typescript".
Semantic_Rule :: struct {
	type:       string, // "*" matches every type
	modifiers:  []string,
	language:   string, // "" = every language
	foreground: string, // "" = not set
	set, on:    Font_Styles, // `set`: styles the rule decides about, `on`: their values
}

// Created by theme_parse, theme_load_file or create_theme; freed as a whole by theme_destroy. Must not be copied or moved.
// After changing `colors`, `token_rules` or `semantic_rules`, call theme_resolve.
Theme :: struct {
	name, display_name:    string,
	type:                  Color_Scheme,
	fg, bg:                string,
	colors:                base.Js_Map(string, string), // VS Code color id -> color text, in the theme's order
	token_rules:           []Token_Rule,
	semantic_highlighting: bool,
	semantic_rules:        []Semantic_Rule,

	// Written by theme_resolve
	resolved_colors:       map[string]Color, // `colors` without the values that are not colors
	token_styles:          [TOKEN_COUNT]Token_Style, // by token id, see TOKEN_TYPES; the last two hold the editor's background and foreground
	ansi:                  [16]Color, // black, red, green, yellow, blue, magenta, cyan, white, then the bright ones

	arena:                 runtime.Arena, // owns everything above
	allocator:             runtime.Allocator, // of the struct itself
}
