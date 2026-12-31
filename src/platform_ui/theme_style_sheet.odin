// Ported from vscode/src/vs/editor/standalone/browser/standaloneThemeService.ts and theme/browser/iconsStyleSheet.ts (MIT)
// Publishes the current themes to CSS: every registered colour as `--vscode-*` on `:root`, the rules of the theming participants, and
// the product icons. Themes come from package `theming`: see theming_color_theme_create.
package platform_ui

import "core:fmt"
import "core:math"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import "hc:theming"

// One for the application; covers all windows registered with base_ui.
Theme_Style_Sheet :: struct {
	services:    ^platform.Services,
	icons:       platform.Icons_Style_Sheet,
	color_sheet: ^dom.Sheet,
	icon_sheet:  ^dom.Sheet,
	color_css:   string, // owned; what the sheets hold
	icon_css:    string,
	shadows:     [dynamic]Shadow_Sheets,
	scheduler:   base.Run_Once_Scheduler,
	store:       base.Disposable_Store,
}

@(private = "file")
Shadow_Sheets :: struct {
	colors, icons: ^dom.Sheet,
}

// Free with theme_style_sheet_destroy, before the services.
theme_style_sheet_create :: proc(services: ^platform.Services) -> ^Theme_Style_Sheet {
	t := make_new(Theme_Style_Sheet)
	t.services = services
	t.shadows.allocator = heap()
	t.store.items.allocator = heap()
	platform.icons_style_sheet_init(&t.icons, services.theme)
	t.color_css = make_color_css(t)
	t.icon_css = platform.icons_style_sheet_get_css(&t.icons, heap())
	t.icon_sheet = base_ui.create_style_sheet(nil, t.icon_css)
	t.color_sheet = base_ui.create_style_sheet(nil, t.color_css)

	base.store_add(&t.store, base.subscribe(&t.icons.on_did_change, t, proc(data: rawptr, _: struct{}) {
		t := (^Theme_Style_Sheet)(data)
		drop(t.icon_css)
		t.icon_css = platform.icons_style_sheet_get_css(&t.icons, heap())
		dom.sheet_set_text(t.icon_sheet, t.icon_css)
		for s in t.shadows do dom.sheet_set_text(s.icons, t.icon_css)
	}))
	base.store_add(&t.store, base.subscribe(&services.theme.on_did_color_theme_change, t, proc(data: rawptr, _: ^platform.Color_Theme) {
		theme_style_sheet_update((^Theme_Style_Sheet)(data))
	}))
	// Colours and participants that arrive later, for example when a feature registers them.
	base.run_once_scheduler_init(&t.scheduler, t, proc(data: rawptr) {theme_style_sheet_update((^Theme_Style_Sheet)(data))}, 0)
	base.store_add(&t.store, base.subscribe(&platform.get_color_registry().on_did_change_schema, t, proc(data: rawptr, _: struct{}) {
		base.run_once_scheduler_schedule(&(^Theme_Style_Sheet)(data).scheduler)
	}))
	base.store_add(&t.store, base.event_subscribe(platform.on_theming_participant_added(), t, proc(data: rawptr, _: platform.Theming_Participant) {
		base.run_once_scheduler_schedule(&(^Theme_Style_Sheet)(data).scheduler)
	}))
	for w in base_ui.get_windows() do set_theme_class(t, w.doc)
	base.store_add(&t.store, base.event_subscribe(base_ui.on_did_register_window(), t, proc(data: rawptr, w: ^base_ui.Registered_Code_Window) {
		set_theme_class((^Theme_Style_Sheet)(data), w.doc)
	}))
	return t
}

theme_style_sheet_destroy :: proc(t: ^Theme_Style_Sheet) {
	base.store_destroy(&t.store)
	base.run_once_scheduler_destroy(&t.scheduler)
	platform.icons_style_sheet_destroy(&t.icons)
	base_ui.destroy_style_sheet(t.color_sheet)
	base_ui.destroy_style_sheet(t.icon_sheet)
	for s in t.shadows {
		dom.sheet_destroy(s.colors)
		dom.sheet_destroy(s.icons)
	}
	delete(t.shadows)
	drop(t.color_css)
	drop(t.icon_css)
	free(t, heap())
}

// Writes the colours of the current theme again. Theme changes do this by themselves.
theme_style_sheet_update :: proc(t: ^Theme_Style_Sheet) {
	drop(t.color_css)
	t.color_css = make_color_css(t)
	dom.sheet_set_text(t.color_sheet, t.color_css)
	for s in t.shadows do dom.sheet_set_text(s.colors, t.color_css)
	for w in base_ui.get_windows() do set_theme_class(t, w.doc)
}

// Rules, such as those of icons, do not reach into a shadow tree by themselves. `node` is in the tree. Dispose the result before the
// tree goes away. Does nothing outside of a shadow tree.
theme_style_sheet_register_container :: proc(t: ^Theme_Style_Sheet, node: ^dom.Node) -> base.Disposable {
	if !base_ui.is_in_shadow_dom(node) do return {}
	s := Shadow_Sheets{base_ui.create_style_sheet(node, t.color_css), base_ui.create_style_sheet(node, t.icon_css)}
	append(&t.shadows, s)
	return {t, s.colors.id, proc(data: rawptr, id: u64) {
		t := (^Theme_Style_Sheet)(data)
		for s, i in t.shadows do if s.colors.id == id {
			unordered_remove(&t.shadows, i)
			dom.sheet_destroy(s.colors)
			dom.sheet_destroy(s.icons)
			return
		}
	}}
}

// The class vs, vs-dark, hc-black or hc-light on the body, for selectors like `.hc-black .monaco-menu`.
@(private = "file")
set_theme_class :: proc(t: ^Theme_Style_Sheet, doc: ^dom.Document) {
	selector := platform.get_theme_type_selector(platform.theme_service_get_color_theme(t.services.theme).type)
	for name, s in platform.THEME_TYPE_SELECTOR_NAMES do if s != selector do dom.remove_class(doc.body, name)
	dom.add_class(doc.body, platform.THEME_TYPE_SELECTOR_NAMES[selector])
}

@(private = "file")
make_color_css :: proc(t: ^Theme_Style_Sheet) -> string {
	Rules :: struct {
		b:    strings.Builder,
		seen: map[string]bool, // borrows from `kept`
		kept: [dynamic]string,
	}
	theme := platform.theme_service_get_color_theme(t.services.theme)
	r := Rules{b = strings.builder_make(heap()), seen = make(map[string]bool, heap()), kept = make([dynamic]string, heap())}
	defer {
		delete(r.seen)
		for s in r.kept do drop(s)
		delete(r.kept)
	}
	collector := platform.Css_Style_Collector{&r, proc(data: rawptr, rule: string) {
		r := (^Rules)(data)
		if rule in r.seen do return
		s := clone(rule)
		append(&r.kept, s)
		r.seen[s] = true
		strings.write_string(&r.b, s)
		strings.write_byte(&r.b, '\n')
	}}
	for p in platform.get_theming_participants() do p.call(p.data, theme, collector)

	strings.write_string(&r.b, ":root {")
	for item in platform.color_registry_get_colors(platform.get_color_registry(), context.temp_allocator) {
		color := platform.color_theme_get_color(theme, item.id).? or_continue
		fmt.sbprintf(&r.b, "%s: %s;\n", platform.as_css_variable_name(item.id, context.temp_allocator), base.color_to_string(color, context.temp_allocator))
	}
	strings.write_string(&r.b, "}\n")
	return strings.to_string(r.b)
}

// A theme of package `theming` in the form that the theme service and the editor use.
Theming_Color_Theme :: struct {
	data:            ^platform.Color_Theme_Data,
	source:          ^theming.Theme, // borrowed
	first_color:     int,
	color_index:     map[u32]int, // 0xRRGGBBAA -> index in semantic_colors
	semantic_colors: [dynamic]base.Color,
	color_map:       []string, // token_color_map of the theme
}

// `source` must outlive the result. `type` nil: that of the source; pass a high-contrast scheme to get those defaults.
// The colours of semantic tokens get the ids first_semantic_color, first_semantic_color + 1, ...: pass
// editor_common.FIRST_SEMANTIC_TOKEN_COLOR, and give `semantic_colors` to editor_common.set_token_theme. Set `&result.data.theme`
// on the theme service. Owned by the caller; the service must have another theme before theming_color_theme_destroy.
theming_color_theme_create :: proc(source: ^theming.Theme, first_semantic_color: int, type: Maybe(platform.Color_Scheme) = nil) -> ^Theming_Color_Theme {
	t := make_new(Theming_Color_Theme)
	t.source, t.first_color = source, first_semantic_color
	t.color_index.allocator = heap()
	t.semantic_colors.allocator = heap()

	colors := make(map[string]base.Color, context.temp_allocator)
	for id, color in source.resolved_colors do colors[id] = theming_color(color)
	scheme := type.? or_else (platform.Color_Scheme.Dark if source.type == .Dark else .Light)
	t.data = platform.color_theme_create(source.display_name if source.display_name != "" else source.name, scheme, colors)

	add :: proc(t: ^Theming_Color_Theme, color: theming.Color) {
		c := theming_color(color)
		key := base.color_to_number_32_bit(c)
		if key in t.color_index do return
		t.color_index[key] = len(t.semantic_colors)
		append(&t.semantic_colors, c)
	}
	// Every colour that theme_get_semantic_style can return.
	for rule in source.semantic_rules do if c, ok := theming.parse_color(rule.foreground); ok do add(t, c)
	for rule in source.token_rules do if c, ok := theming.parse_color(rule.foreground); ok do add(t, c)

	t.color_map = make([]string, first_semantic_color + len(t.semantic_colors), heap())
	for c, i in t.semantic_colors do t.color_map[first_semantic_color + i] = base.color_css_format_hex_a(c, true, heap())
	t.data.theme.token_color_map = t.color_map
	t.data.theme.semantic_highlighting = source.semantic_highlighting
	// Callbacks of Color_Theme get the Color_Theme_Data, hence the table.
	t.data.theme.get_token_style_metadata = token_style_metadata
	if themes.allocator.procedure == nil do themes.allocator = heap()
	themes[t.data] = t
	return t
}

theming_color_theme_destroy :: proc(t: ^Theming_Color_Theme) {
	delete_key(&themes, t.data)
	if len(themes) == 0 {
		delete(themes)
		themes = nil
	}
	platform.color_theme_destroy(t.data)
	for s in t.color_map do drop(s)
	delete(t.color_map, heap())
	delete(t.color_index)
	delete(t.semantic_colors)
	free(t, heap())
}

@(private = "file")
themes: map[rawptr]^Theming_Color_Theme

@(private = "file")
theming_color :: proc(c: theming.Color) -> base.Color {
	channel :: proc(v: f32) -> f64 {return math.round(f64(v) * 255)}
	return base.color_from_rgba(base.rgba_create(channel(c.r), channel(c.g), channel(c.b), f64(c.a)))
}

@(private = "file")
token_style_metadata :: proc(data: rawptr, type: string, modifiers: []string, model_language: string) -> Maybe(platform.Token_Style) {
	t := themes[data] or_else nil
	if t == nil do return nil
	style, ok := theming.theme_get_semantic_style(t.source, type, modifiers, model_language)
	if !ok do return nil
	out: platform.Token_Style
	if style.has_color {
		if i, found := t.color_index[base.color_to_number_32_bit(theming_color(style.color))]; found do out.foreground = t.first_color + i
	}
	if style.has_font_style {
		out.bold = .Bold in style.font_style
		out.italic = .Italic in style.font_style
		out.underline = .Underline in style.font_style
		out.strikethrough = .Strikethrough in style.font_style
	}
	return out
}
