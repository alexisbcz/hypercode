// Ported from vscode/src/vs/editor/common/editorTheme.ts (MIT)
package editor_common

import "hc:base"
import "hc:platform"

// The theme of one editor. The colour theme is borrowed.
Editor_Theme :: struct {
	value: ^platform.Color_Theme,
}

editor_theme_create :: proc(theme: ^platform.Color_Theme) -> Editor_Theme {return {theme}}

editor_theme_type :: proc(t: ^Editor_Theme) -> platform.Color_Scheme {return t.value.type}

editor_theme_update :: proc(t: ^Editor_Theme, theme: ^platform.Color_Theme) {t.value = theme}

editor_theme_get_color :: proc(t: ^Editor_Theme, color: platform.Color_Identifier) -> Maybe(base.Color) {
	return platform.color_theme_get_color(t.value, color)
}
