// Ported from vscode/src/vs/platform/theme/browser/iconsStyleSheet.ts (MIT)
package platform

import "core:fmt"
import "core:strings"
import "hc:base"

// Fires when the CSS of get_icons_style_sheet_css changes. Owned by the caller; must not move.
Icons_Style_Sheet :: struct {
	theme_service: ^Theme_Service, // optional
	on_did_change: base.Emitter(struct{}),
	store:         base.Disposable_Store,
}

icons_style_sheet_init :: proc(s: ^Icons_Style_Sheet, theme_service: ^Theme_Service) {
	s.theme_service = theme_service
	base.store_add(&s.store, base.subscribe(&get_icon_registry().on_did_change, s, proc(data: rawptr, _: struct{}) {
		base.fire(&(cast(^Icons_Style_Sheet)data).on_did_change, struct{}{})
	}))
	if theme_service == nil do return
	base.store_add(&s.store, base.subscribe(&theme_service.on_did_product_icon_theme_change, s, proc(data: rawptr, _: Product_Icon_Theme) {
		base.fire(&(cast(^Icons_Style_Sheet)data).on_did_change, struct{}{})
	}))
}

icons_style_sheet_destroy :: proc(s: ^Icons_Style_Sheet) {
	base.store_destroy(&s.store)
	base.emitter_destroy(&s.on_did_change)
}

@(private = "file")
css_class_name :: proc(id: string) -> string {
	out := make([]u8, len(id), context.temp_allocator)
	for i in 0 ..< len(id) {
		c := id[i]
		out[i] = c if base.text_is_word_char(u32(c)) || c == '-' else '_'
	}
	return string(out)
}

@(private = "file")
css_string :: proc(b: ^strings.Builder, value: string) {
	strings.write_byte(b, '\'')
	for c in value do switch {
	case c == '\'' || c == '\\':
		strings.write_byte(b, '\\')
		strings.write_rune(b, c)
	case c < 0x20 || c > 0x7e:
		fmt.sbprintf(b, "\\%06x", int(c))
	case:
		strings.write_rune(b, c)
	}
	strings.write_byte(b, '\'')
}

// The rules `.codicon-<id>:before`, the fonts and the `--vscode-icon-*` variables. Owned by the caller.
icons_style_sheet_get_css :: proc(s: ^Icons_Style_Sheet, allocator := context.allocator) -> string {
	registry := get_icon_registry()
	theme: Product_Icon_Theme
	if s.theme_service != nil do theme = s.theme_service.product_icon_theme
	rules := strings.builder_make(allocator)
	root := strings.builder_make(context.temp_allocator)
	used_fonts: base.Js_Map(string, ^Icon_Font_Contribution)
	base.js_map_init(&used_fonts, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for id, contribution in base.js_map_next(&registry.icons_by_id, &cursor) {
		definition := product_icon_theme_get_icon(theme, contribution) or_continue
		name := css_class_name(id)
		fmt.sbprintf(&root, "--vscode-icon-%s-content: ", name)
		css_string(&root, definition.font_character)
		fmt.sbprintf(&root, "; --vscode-icon-%s-font-family: ", name)
		fmt.sbprintf(&rules, ".codicon-%s:before {{ content: ", name)
		css_string(&rules, definition.font_character)
		if definition.font != nil {
			base.js_map_set(&used_fonts, definition.font.id, definition.font)
			css_string(&root, definition.font.id)
			strings.write_string(&rules, "; font-family: ")
			css_string(&rules, definition.font.id)
		} else {
			strings.write_string(&root, "'codicon'")
		}
		strings.write_string(&root, "; ")
		strings.write_string(&rules, "; }\n")
	}
	cursor = {}
	for id, font in base.js_map_next(&used_fonts, &cursor) {
		strings.write_string(&rules, "@font-face { src: ")
		for source, i in font.definition.src {
			if i > 0 do strings.write_string(&rules, ", ")
			strings.write_string(&rules, "url(")
			css_string(&rules, base.uri_to_string(source.location, allocator = context.temp_allocator))
			strings.write_string(&rules, ") format(")
			css_string(&rules, source.format)
			strings.write_byte(&rules, ')')
		}
		strings.write_string(&rules, "; font-family: ")
		css_string(&rules, id)
		strings.write_byte(&rules, ';')
		if font.definition.weight != "" do fmt.sbprintf(&rules, "font-weight: %s;", css_class_name(font.definition.weight))
		if font.definition.style != "" do fmt.sbprintf(&rules, "font-style: %s;", css_class_name(font.definition.style))
		strings.write_string(&rules, " font-display: block; }\n")
	}
	strings.write_string(&rules, ":root { ")
	strings.write_string(&rules, strings.to_string(root))
	strings.write_byte(&rules, '}')
	return strings.to_string(rules)
}

// The icon in a product icon theme; the zero theme is UnthemedProductIconTheme.
product_icon_theme_get_icon :: proc(theme: Product_Icon_Theme, icon: ^Icon_Contribution) -> (Icon_Definition, bool) {
	if theme.get_icon != nil do return theme.get_icon(theme.data, icon)
	return icon_contribution_get_definition(icon, get_icon_registry())
}
