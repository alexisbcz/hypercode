// Ported from pierrecomputer/pierre/packages/trees/src/utils/themeToTreeStyles.ts (Apache-2.0)
package trees

import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:theming"

// Sets the colors of a VS Code theme on the host of a tree: the properties --trees-theme-*, which the stylesheet uses unless a
// --trees-*-override is set. Themes of package `theming` have their fallbacks resolved.
apply_theme_to_tree :: proc(host: ^dom.Element, theme: ^theming.Theme) {
	get :: proc(theme: ^theming.Theme, id: string) -> string {return base.js_map_get(&theme.colors, id)}
	first :: proc(values: ..string) -> string {
		for value in values do if value != "" do return value
		return ""
	}
	is_dark := theme.type == .Dark
	sidebar_bg := get(theme, "sideBar.background")
	sidebar_fg := get(theme, "sideBar.foreground")

	// The surface decides, not the type: some light themes have a dark sidebar.
	luminance, known := theming.relative_luminance(sidebar_bg)
	sidebar_is_dark := luminance < 0.5 if known else is_dark

	// A selection in the color of the sidebar would be invisible.
	selection := get(theme, "list.activeSelectionBackground")
	if selection != "" && strings.equal_fold(selection, sidebar_bg) do selection = get(theme, "list.focusBackground")
	selection = first(selection, get(theme, "editor.selectionBackground"), "transparent")

	dom.style_set_property(host, "color-scheme", "dark" if is_dark else "light")
	dom.style_set_property(host, "background-color", sidebar_bg)
	dom.style_set_property(host, "color", sidebar_fg)
	dom.style_set_property(host, "border-color", "var(--trees-theme-sidebar-border, light-dark(oklch(0% 0 0 / 0.15), oklch(100% 0 0 / 0.15)))")
	// An empty value removes the property, and with it the color of an earlier theme.
	properties := [][2]string {
		{"--trees-theme-sidebar-bg", sidebar_bg},
		{"--trees-theme-sidebar-fg", sidebar_fg},
		{"--trees-theme-sidebar-header-fg", get(theme, "sideBarSectionHeader.foreground")},
		{"--trees-theme-list-active-selection-fg", get(theme, "list.activeSelectionForeground")},
		{"--trees-theme-list-active-selection-bg", selection},
		{"--trees-theme-list-hover-bg", first(get(theme, "list.hoverBackground"), "rgba(255,255,255,0.08)" if sidebar_is_dark else "rgba(0,0,0,0.06)")},
		{"--trees-theme-focus-ring", first(get(theme, "list.focusOutline"), sidebar_fg)},
		{"--trees-theme-input-bg", get(theme, "input.background")},
		{"--trees-theme-sidebar-border", get(theme, "sideBar.border")},
		{"--trees-theme-input-border", get(theme, "input.border")},
		{"--trees-theme-scrollbar-thumb", get(theme, "scrollbarSlider.background")},
		{"--trees-theme-git-added-fg", get(theme, "gitDecoration.addedResourceForeground")},
		{"--trees-theme-git-modified-fg", get(theme, "gitDecoration.modifiedResourceForeground")},
		{"--trees-theme-git-deleted-fg", get(theme, "gitDecoration.deletedResourceForeground")},
		// Additions: the highlighted part of a label in filtered lists, and invalid names.
		{"--trees-theme-list-highlight-fg", get(theme, "list.highlightForeground")},
		{"--trees-theme-error-fg", first(get(theme, "inputValidation.errorBorder"), get(theme, "errorForeground"))},
	}
	for property in properties do dom.style_set_property(host, property[0], property[1])
}
