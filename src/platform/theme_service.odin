// Ported from vscode/src/vs/platform/theme/common/themeService.ts (MIT)
package platform

import "core:strings"
import "hc:base"

theme_color_from_id :: proc(id: Color_Identifier) -> base.Theme_Color {
	return {id}
}

FILE_THEME_ICON :: base.CODICON_FILE
FOLDER_THEME_ICON :: base.CODICON_FOLDER

get_theme_type_selector :: proc(type: Color_Scheme) -> Theme_Type_Selector {
	switch type {
	case .Dark: return .Vs_Dark
	case .High_Contrast_Dark: return .Hc_Black
	case .High_Contrast_Light: return .Hc_Light
	case .Light:
	}
	return .Vs
}

Token_Style :: struct {
	foreground:    Maybe(int), // index into the theme's token_color_map
	bold:          Maybe(bool),
	underline:     Maybe(bool),
	strikethrough: Maybe(bool),
	italic:        Maybe(bool),
}

Font_Token_Options :: struct {
	font_family:            Maybe(string),
	font_size_multiplier:   Maybe(f64),
	line_height_multiplier: Maybe(f64),
}

// Interface of a colour theme. This is the hook for the `theming` package: build one with color_theme_create from resolved
// colours, or fill the procedures. Owned by whoever sets it on the Theme_Service, and must live until it is replaced there.
Color_Theme :: struct {
	data:                     rawptr,
	type:                     Color_Scheme,
	label:                    string,
	// nil when undefined. Without `use_default` the registry defaults are not consulted.
	get_color:                proc(data: rawptr, color: Color_Identifier, use_default := true, ignore_overrides := false) -> Maybe(base.Color),
	// Whether the theme itself sets the colour.
	defines:                  proc(data: rawptr, color: Color_Identifier) -> bool,
	// Optional: the style of a semantic token.
	get_token_style_metadata: proc(data: rawptr, type: string, modifiers: []string, model_language: string) -> Maybe(Token_Style),
	token_color_map:          []string, // hex colours
	token_font_map:           []Font_Token_Options,
	semantic_highlighting:    bool,
}

color_theme_get_color :: proc(t: ^Color_Theme, color: Color_Identifier, use_default := true, ignore_overrides := false) -> Maybe(base.Color) {
	return t.get_color(t.data, color, use_default, ignore_overrides)
}

color_theme_defines :: proc(t: ^Color_Theme, color: Color_Identifier) -> bool {
	return t.defines(t.data, color)
}

File_Icon_Theme :: struct {
	has_file_icons:         bool,
	has_folder_icons:       bool,
	hides_explorer_arrows: bool,
}

// `get_icon` nil: the unthemed product icons, see product_icon_theme_get_icon.
Product_Icon_Theme :: struct {
	data:     rawptr,
	get_icon: proc(data: rawptr, icon: ^Icon_Contribution) -> (Icon_Definition, bool),
}

// Holds the current themes. The application changes them through the setters. Owned by Services.
Theme_Service :: struct {
	color_theme:                       ^Color_Theme,
	file_icon_theme:                   File_Icon_Theme,
	product_icon_theme:                Product_Icon_Theme,
	default_theme:                     ^Color_Theme_Data, // used until a theme is set
	on_did_color_theme_change:         base.Emitter(^Color_Theme),
	on_did_file_icon_theme_change:     base.Emitter(File_Icon_Theme),
	on_did_product_icon_theme_change:  base.Emitter(Product_Icon_Theme),
}

theme_service_create :: proc() -> ^Theme_Service {
	s := new(Theme_Service, heap())
	s.default_theme = color_theme_create("Default", .Dark)
	s.color_theme = &s.default_theme.theme
	return s
}

theme_service_destroy :: proc(s: ^Theme_Service) {
	base.emitter_destroy(&s.on_did_color_theme_change)
	base.emitter_destroy(&s.on_did_file_icon_theme_change)
	base.emitter_destroy(&s.on_did_product_icon_theme_change)
	color_theme_destroy(s.default_theme)
	free(s, heap())
}

// Never nil. Borrowed until the next theme change.
theme_service_get_color_theme :: proc(s: ^Theme_Service) -> ^Color_Theme {
	return s.color_theme
}

// nil goes back to the default theme. The previous theme may be freed once this returns.
theme_service_set_color_theme :: proc(s: ^Theme_Service, theme: ^Color_Theme) {
	s.color_theme = theme if theme != nil else &s.default_theme.theme
	color_registry_notify_theme_update(get_color_registry(), s.color_theme)
	base.fire(&s.on_did_color_theme_change, s.color_theme)
}

theme_service_set_file_icon_theme :: proc(s: ^Theme_Service, theme: File_Icon_Theme) {
	s.file_icon_theme = theme
	base.fire(&s.on_did_file_icon_theme_change, theme)
}

theme_service_set_product_icon_theme :: proc(s: ^Theme_Service, theme: Product_Icon_Theme) {
	s.product_icon_theme = theme
	base.fire(&s.on_did_product_icon_theme_change, theme)
}

// Shorthand for widgets: the colour in the current theme, with the registry default.
theme_service_get_color :: proc(s: ^Theme_Service, color: Color_Identifier) -> Maybe(base.Color) {
	return color_theme_get_color(s.color_theme, color)
}

// ---------------------------------------------------------------------------------------------------------------------
// A colour theme from a table of colours (upstream: StandaloneTheme.getColor/defines in standaloneThemeService.ts)

Color_Theme_Data :: struct {
	theme:          Color_Theme,
	colors:         map[string]base.Color, // keys owned
	default_colors: map[string]Maybe(base.Color), // cache of the registry defaults, keys owned
	listener:       base.Disposable,
}

// Owned by the caller. Set `theme.get_token_style_metadata` and the token maps afterwards when needed.
color_theme_create :: proc(label: string, type: Color_Scheme, colors: map[string]base.Color = nil) -> ^Color_Theme_Data {
	t := new(Color_Theme_Data, heap())
	t.colors.allocator = heap()
	t.default_colors.allocator = heap()
	for key, value in colors do t.colors[strings.clone(key, heap())] = value
	t.theme = {
		data  = t,
		type  = type,
		label = strings.clone(label, heap()),
		get_color = proc(data: rawptr, color: Color_Identifier, use_default := true, _ := false) -> Maybe(base.Color) {
			t := cast(^Color_Theme_Data)data
			if c, ok := t.colors[color]; ok do return c
			if !use_default do return nil
			if c, ok := t.default_colors[color]; ok do return c
			resolved := color_registry_resolve_default_color(get_color_registry(), color, &t.theme)
			t.default_colors[strings.clone(color, heap())] = resolved
			return resolved
		},
		defines = proc(data: rawptr, color: Color_Identifier) -> bool {
			return color in (cast(^Color_Theme_Data)data).colors
		},
	}
	// Colours may be registered or get new defaults after the theme was created.
	t.listener = base.subscribe(&get_color_registry().on_did_change_schema, t, proc(data: rawptr, _: struct{}) {
		clear_default_colors(cast(^Color_Theme_Data)data)
	})
	return t
}

@(private = "file")
clear_default_colors :: proc(t: ^Color_Theme_Data) {
	for key in t.default_colors do delete(key, heap())
	clear(&t.default_colors)
}

color_theme_destroy :: proc(t: ^Color_Theme_Data) {
	base.dispose(&t.listener)
	clear_default_colors(t)
	delete(t.default_colors)
	for key in t.colors do delete(key, heap())
	delete(t.colors)
	delete(t.theme.label, heap())
	free(t, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Theming participants

// Receives CSS rules, one call per rule.
Css_Style_Collector :: struct {
	data:     rawptr,
	add_rule: proc(data: rawptr, rule: string),
}

Theming_Participant :: struct {
	data: rawptr,
	id:   u64, // set by register_theming_participant
	call: proc(data: rawptr, theme: ^Color_Theme, collector: Css_Style_Collector),
}

@(private = "file")
Theming_Registry :: struct {
	participants:                  [dynamic]Theming_Participant,
	last_id:                       u64,
	on_theming_participant_added: base.Emitter(Theming_Participant),
}

@(private = "file")
theming_registry: Theming_Registry

// The participant runs for every new colour theme and contributes CSS that depends on it.
register_theming_participant :: proc(data: rawptr, call: proc(data: rawptr, theme: ^Color_Theme, collector: Css_Style_Collector)) -> base.Disposable {
	r := &theming_registry
	if r.participants.allocator.procedure == nil do r.participants.allocator = heap()
	r.last_id += 1
	p := Theming_Participant{data, r.last_id, call}
	append(&r.participants, p)
	base.fire(&r.on_theming_participant_added, p)
	return {nil, p.id, proc(_: rawptr, id: u64) {
		for p, i in theming_registry.participants do if p.id == id {
			ordered_remove(&theming_registry.participants, i)
			return
		}
	}}
}

// Borrowed until the next registration.
get_theming_participants :: proc() -> []Theming_Participant {
	return theming_registry.participants[:]
}

on_theming_participant_added :: proc() -> base.Event(Theming_Participant) {
	return base.emitter_event(&theming_registry.on_theming_participant_added)
}

@(private)
theming_registry_shutdown :: proc() {
	delete(theming_registry.participants)
	base.emitter_destroy(&theming_registry.on_theming_participant_added)
	theming_registry = {}
}

// ---------------------------------------------------------------------------------------------------------------------

// Base of parts that restyle themselves on a theme change. Embed it and call themable_init; `update_styles` gets `data`.
Themable :: struct {
	theme_service: ^Theme_Service,
	theme:         ^Color_Theme,
	data:          rawptr,
	update_styles: proc(data: rawptr),
	listener:      base.Disposable,
}

// Must not move while it is alive.
themable_init :: proc(t: ^Themable, theme_service: ^Theme_Service, data: rawptr, update_styles: proc(data: rawptr)) {
	t^ = {
		theme_service = theme_service,
		theme         = theme_service.color_theme,
		data          = data,
		update_styles = update_styles,
	}
	t.listener = base.subscribe(&theme_service.on_did_color_theme_change, t, proc(data: rawptr, theme: ^Color_Theme) {
		t := cast(^Themable)data
		t.theme = theme
		if t.update_styles != nil do t.update_styles(t.data)
	})
}

themable_destroy :: proc(t: ^Themable) {
	base.dispose(&t.listener)
}

themable_get_color :: proc(t: ^Themable, id: Color_Identifier) -> Maybe(base.Color) {
	return color_theme_get_color(t.theme, id)
}
