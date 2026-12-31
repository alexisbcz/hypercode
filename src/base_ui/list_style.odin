// Ported from vscode/src/vs/base/browser/ui/list/listWidget.ts (MIT): IListStyles and DefaultStyleController
package base_ui

import "core:strings"

// CSS values; nil = not set. Borrowed during list_style.
List_Styles :: struct {
	list_background:                         Maybe(string),
	list_focus_background:                   Maybe(string),
	list_focus_foreground:                   Maybe(string),
	list_active_selection_background:        Maybe(string),
	list_active_selection_foreground:        Maybe(string),
	list_active_selection_icon_foreground:   Maybe(string),
	list_focus_and_selection_outline:        Maybe(string),
	list_focus_and_selection_background:     Maybe(string),
	list_focus_and_selection_foreground:     Maybe(string),
	list_inactive_selection_background:      Maybe(string),
	list_inactive_selection_icon_foreground: Maybe(string),
	list_inactive_selection_foreground:      Maybe(string),
	list_inactive_focus_foreground:          Maybe(string),
	list_inactive_focus_background:          Maybe(string),
	list_hover_background:                   Maybe(string),
	list_hover_foreground:                   Maybe(string),
	list_drop_over_background:               Maybe(string),
	list_drop_between_background:            Maybe(string),
	list_focus_outline:                      Maybe(string),
	list_inactive_focus_outline:             Maybe(string),
	list_selection_outline:                  Maybe(string),
	list_hover_outline:                      Maybe(string),
	tree_indent_guides_stroke:               Maybe(string),
	tree_inactive_indent_guides_stroke:      Maybe(string),
	tree_sticky_scroll_background:           Maybe(string),
	tree_sticky_scroll_border:               Maybe(string),
	tree_sticky_scroll_shadow:               Maybe(string),
	table_columns_border:                    Maybe(string),
	table_odd_rows_background_color:         Maybe(string),
}

UNTHEMED_LIST_STYLES :: List_Styles {
	list_focus_background                   = "#7FB0D0",
	list_active_selection_background        = "#0E639C",
	list_active_selection_foreground        = "#FFFFFF",
	list_active_selection_icon_foreground   = "#FFFFFF",
	list_focus_and_selection_outline        = "#90C2F9",
	list_focus_and_selection_background     = "#094771",
	list_focus_and_selection_foreground     = "#FFFFFF",
	list_inactive_selection_background      = "#3F3F46",
	list_inactive_selection_icon_foreground = "#FFFFFF",
	list_hover_background                   = "#2A2D2E",
	list_drop_over_background               = "#383B3D",
	list_drop_between_background            = "#EEEEEE",
	tree_indent_guides_stroke               = "#a9a9a9",
	tree_inactive_indent_guides_stroke      = "rgba(169, 169, 169, 0.4)",
	table_columns_border                    = "rgba(204, 204, 204, 0.2)",
	table_odd_rows_background_color         = "rgba(204, 204, 204, 0.04)",
}

// Appends `template` with `$S` replaced by the list's selector and `$V` by the value. Nothing without a value.
@(private = "file")
rule :: proc(b: ^strings.Builder, selector: string, value: Maybe(string), template: string) {
	v := value.? or_else ""
	if v == "" do return
	rest := template
	for {
		i := strings.index_byte(rest, '$')
		if i < 0 do break
		strings.write_string(b, rest[:i])
		strings.write_string(b, selector if rest[i + 1] == 'S' else v)
		rest = rest[i + 2:]
	}
	strings.write_string(b, rest)
	strings.write_byte(b, '\n')
}

// The CSS of DefaultStyleController for the list with the class `selector_suffix` ("" = all lists). In the temp allocator.
list_styles_to_css :: proc(styles: List_Styles, selector_suffix: string) -> string {
	st := styles
	builder := strings.builder_make(context.temp_allocator)
	b := &builder
	s := ".monaco-list"
	drag := ".monaco-drag-image"
	if selector_suffix != "" {
		s = strings.concatenate({".monaco-list.", selector_suffix}, context.temp_allocator)
		drag = strings.concatenate({".monaco-drag-image.", selector_suffix}, context.temp_allocator)
	}

	// `.hovered` renders a row's pointer-hover state without a pointer. Rules with :hover overwrite the hover style.
	rule(b, s, st.list_background, "$S .monaco-list-rows { background: $V; }")
	rule(b, s, st.list_focus_background, "$S:focus .monaco-list-row.focused { background-color: $V; }")
	rule(b, s, st.list_focus_background, "$S:focus .monaco-list-row.focused:is(:hover, .hovered) { background-color: $V; }")
	rule(b, s, st.list_focus_foreground, "$S:focus .monaco-list-row.focused { color: $V; }")
	rule(b, s, st.list_active_selection_background, "$S:focus .monaco-list-row.selected { background-color: $V; }")
	rule(b, s, st.list_active_selection_background, "$S:focus .monaco-list-row.selected:is(:hover, .hovered) { background-color: $V; }")
	rule(b, s, st.list_active_selection_foreground, "$S:focus .monaco-list-row.selected { color: $V; }")
	rule(b, s, st.list_active_selection_icon_foreground, "$S:focus .monaco-list-row.selected .codicon { color: $V; }")
	rule(b, drag, st.list_focus_and_selection_background, "$S { background-color: $V; }")
	rule(b, s, st.list_focus_and_selection_background, "$S:focus .monaco-list-row.selected.focused { background-color: $V; }")
	rule(b, drag, st.list_focus_and_selection_foreground, "$S { color: $V; }")
	rule(b, s, st.list_focus_and_selection_foreground, "$S:focus .monaco-list-row.selected.focused { color: $V; }")
	rule(b, s, st.list_inactive_focus_foreground, "$S .monaco-list-row.focused { color: $V; }")
	rule(b, s, st.list_inactive_focus_foreground, "$S .monaco-list-row.focused:is(:hover, .hovered) { color: $V; }")
	rule(b, s, st.list_inactive_selection_icon_foreground, "$S .monaco-list-row.focused .codicon { color: $V; }")
	rule(b, s, st.list_inactive_focus_background, "$S .monaco-list-row.focused { background-color: $V; }")
	rule(b, s, st.list_inactive_focus_background, "$S .monaco-list-row.focused:is(:hover, .hovered) { background-color: $V; }")
	rule(b, s, st.list_inactive_selection_background, "$S .monaco-list-row.selected { background-color: $V; }")
	rule(b, s, st.list_inactive_selection_background, "$S .monaco-list-row.selected:is(:hover, .hovered) { background-color: $V; }")
	rule(b, s, st.list_inactive_selection_foreground, "$S .monaco-list-row.selected { color: $V; }")
	rule(b, s, st.list_hover_background, "$S:not(.drop-target):not(.dragging) .monaco-list-row:is(:hover, .hovered):not(.selected):not(.focused) { background-color: $V; }")
	rule(b, s, st.list_hover_foreground, "$S:not(.drop-target):not(.dragging) .monaco-list-row:is(:hover, .hovered):not(.selected):not(.focused) { color: $V; }")

	// Outlines
	selection_or_focus := as_css_value_with_default(st.list_selection_outline, st.list_focus_outline.? or_else "")
	focus_and_selection := as_css_value_with_default(st.list_focus_and_selection_outline, selection_or_focus)
	rule(b, s, focus_and_selection, "$S:focus .monaco-list-row.focused.selected { outline: 1px solid $V; outline-offset: -1px; }")
	rule(b, drag, st.list_focus_outline, "$S { outline: 1px solid $V; outline-offset: -1px; }")
	rule(b, s, st.list_focus_outline, "$S:focus .monaco-list-row.focused, .context-menu-visible $S.last-focused .monaco-list-row.focused { outline: 1px solid $V; outline-offset: -1px; }")
	inactive := as_css_value_with_default(st.list_selection_outline, st.list_inactive_focus_outline.? or_else "")
	rule(b, s, inactive, "$S .monaco-list-row.focused.selected { outline: 1px dotted $V; outline-offset: -1px; }")
	rule(b, s, st.list_selection_outline, "$S .monaco-list-row.selected { outline: 1px dotted $V; outline-offset: -1px; }")
	rule(b, s, st.list_inactive_focus_outline, "$S .monaco-list-row.focused { outline: 1px dotted $V; outline-offset: -1px; }")
	rule(b, s, st.list_hover_outline, "$S .monaco-list-row:is(:hover, .hovered) { outline: 1px dashed $V; outline-offset: -1px; }")

	rule(b, s, st.list_drop_over_background, "$S.drop-target, $S .monaco-list-rows.drop-target, $S .monaco-list-row.drop-target { background-color: $V !important; color: inherit !important; }")
	if (st.list_drop_over_background.? or_else "") != "" {
		rule(b, s, st.list_hover_outline, "$S .monaco-list-row.drop-target { outline: 1px dashed $V; outline-offset: -1px; }")
	}
	rule(b, s, st.list_drop_between_background, `$S .monaco-list-rows.drop-target-before .monaco-list-row:first-child::before,
$S .monaco-list-row.drop-target-before::before {
	content: ""; position: absolute; top: 0px; left: 0px; width: 100%; height: 1px; background-color: $V;
}`)
	rule(b, s, st.list_drop_between_background, `$S .monaco-list-rows.drop-target-after .monaco-list-row:last-child::after,
$S .monaco-list-row.drop-target-after::after {
	content: ""; position: absolute; bottom: 0px; left: 0px; width: 100%; height: 1px; background-color: $V;
}`)
	// The rules for .monaco-table are gone with the table widget.
	return strings.to_string(builder)
}
