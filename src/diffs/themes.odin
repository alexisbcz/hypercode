// Ported from pierre/packages/diffs/src/{highlighter/shared_highlighter.ts,highlighter/themes/*,renderers/LocalHighlight.ts,utils/getHighlighterThemeStyles.ts,utils/cssWrappers.ts,utils/scrollbarGutter.ts,utils/tokenStyle.ts} (Apache-2.0)
// The themes the diff viewer uses and the CSS made from them. Main thread only.
package diffs

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:highlights"
import "hc:theming"

@(private = "file")
shared_resolver: ^theming.Theme_Resolver

// Uses the application's themes. Call it before the first view exists; `r` is borrowed and must outlive all views. Without
// it the package has a resolver of its own with the Pierre themes.
set_theme_resolver :: proc(r: ^theming.Theme_Resolver) {
	shared_resolver = r
}

get_theme_resolver :: proc() -> ^theming.Theme_Resolver {
	if shared_resolver == nil {
		context.allocator = runtime.heap_allocator()
		collection := theming.pierre_themes_create()
		shared_resolver = theming.theme_resolver_create()
		theming.theme_collection_register_into(&collection, shared_resolver)
		theming.theme_collection_destroy(&collection)
	}
	return shared_resolver
}

// registerCustomTheme: later uses of `name` run `loader`. Logs when the name is taken.
register_custom_theme :: proc(name: Diffs_Theme_Names, loader: theming.Theme_Loader) {
	if err := theming.theme_resolver_register_theme(get_theme_resolver(), name, loader); err != nil {
		log.errorf("register_custom_theme: %q is already registered", name)
		base.error_destroy(err)
	}
}

// The loaded themes of a setting: `first` is the single or the dark theme, `second` the light one or nil.
@(private = "file")
loaded_themes :: proc(theme: Themes_Type) -> (first, second: ^theming.Theme, ok: bool) {
	names, count := get_themes(theme)
	r := get_theme_resolver()
	first = theming.theme_resolver_get_resolved_theme(r, names[0])
	if first == nil do return
	if count == 2 {
		second = theming.theme_resolver_get_resolved_theme(r, names[1])
		if second == nil do return
	}
	return first, second, true
}

are_themes_loaded :: proc(theme: Themes_Type) -> bool {
	_, _, ok := loaded_themes(theme)
	return ok
}

// ---------------------------------------------------------------------------------------------------------------------
// Waiting for a theme

@(private = "file")
Theme_Wait :: struct {
	owner: rawptr,
	theme: Themes_Type, // owned strings
	call:  proc(owner: rawptr),
}

@(private = "file")
theme_waits: [dynamic]Theme_Wait

@(private = "file")
free_wait :: proc(w: Theme_Wait) {
	delete(w.theme.single, runtime.heap_allocator())
	delete(w.theme.dark, runtime.heap_allocator())
	delete(w.theme.light, runtime.heap_allocator())
}

// Calls `call` once when the theme has loaded. An owner waits for one theme at a time. When loading fails, the owner keeps
// waiting until something asks for the theme again.
wait_for_theme :: proc(owner: rawptr, theme: Themes_Type, call: proc(owner: rawptr)) {
	heap := runtime.heap_allocator()
	if theme_waits.allocator.procedure == nil do theme_waits.allocator = heap
	cancel_theme_wait(owner)
	t := effective_theme(theme)
	append(&theme_waits, Theme_Wait{owner, {strings.clone(t.single, heap), strings.clone(t.dark, heap), strings.clone(t.light, heap)}, call})
	load_themes(t)
}

cancel_theme_wait :: proc(owner: rawptr) {
	for w, i in theme_waits do if w.owner == owner {
		free_wait(w)
		ordered_remove(&theme_waits, i)
		return
	}
}

// Starts loading the themes of a setting.
load_themes :: proc(theme: Themes_Type) {
	names, count := get_themes(theme)
	for name in names[:count] {
		theming.theme_resolver_resolve_theme(get_theme_resolver(), name, nil, proc(data: rawptr, loaded: ^theming.Theme, err: base.Error) {
			if info, failed := err.?; failed do log.errorf("diffs: a theme could not be loaded: %s", info.message)
			// Views may destroy each other in their callbacks, so this starts over after each one.
			for found := true; found; {
				found = false
				for w, i in theme_waits {
					if !are_themes_loaded(w.theme) do continue
					ordered_remove(&theme_waits, i)
					free_wait(w)
					w.call(w.owner)
					found = true
					break
				}
			}
		})
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Styles

// Splits theme styles into the declarations of the host and the rules of the token classes.
@(private = "file")
TOKEN_RULES_MARKER :: "\n/* token rules */\n"

@(private = "file")
Cached_Styles :: struct {
	first, second: ^theming.Theme,
	styles:        string,
	base_type:     Maybe(Base_Theme_Type),
}

// One entry for each theme or pair that was used. The resolver keeps replaced themes alive, so a pointer always means the
// same theme.
@(private = "file")
cached_styles: [dynamic]Cached_Styles

// getHighlighterThemeStyles: the CSS of the loaded themes for wrap_theme_css, and the appearance of a single theme (nil for
// a pair). ok = false until the themes have loaded. The string lives as long as the program.
get_theme_styles :: proc(theme: Themes_Type) -> (styles: string, base_theme_type: Maybe(Base_Theme_Type), ok: bool) {
	first, second := loaded_themes(theme) or_return
	for c in cached_styles do if c.first == first && c.second == second do return c.styles, c.base_type, true

	b := strings.builder_make(runtime.heap_allocator())
	if second == nil {
		fmt.sbprintf(&b, "color:%s;background-color:%s;--diffs-fg:%s;--diffs-bg:%s;", first.fg, first.bg, first.fg, first.bg)
		write_git_variables(&b, first, "")
		write_search_variables(&b, first, "")
		base_theme_type = .Dark if first.type == .Dark else .Light
	} else {
		fmt.sbprintf(&b, "--diffs-dark:%s;--diffs-dark-bg:%s;", first.fg, first.bg)
		write_git_variables(&b, first, "dark-")
		write_search_variables(&b, first, "dark-")
		fmt.sbprintf(&b, "--diffs-light:%s;--diffs-light-bg:%s;", second.fg, second.bg)
		write_git_variables(&b, second, "light-")
		write_search_variables(&b, second, "light-")
	}
	strings.write_string(&b, TOKEN_RULES_MARKER)
	for type in highlights.Token_Type {
		if type == .None do continue
		start := len(b.buf)
		fmt.sbprintf(&b, "[data-line] .%s{{", token_class_name(type))
		opened := len(b.buf)
		if second == nil {
			write_token_style(&b, first.token_styles[int(type)], "")
		} else {
			write_token_style(&b, first.token_styles[int(type)], "dark")
			write_token_style(&b, second.token_styles[int(type)], "light")
		}
		if len(b.buf) == opened do resize(&b.buf, start)
		else do strings.write_string(&b, "}\n")
	}
	styles = strings.to_string(b)
	if cached_styles.allocator.procedure == nil do cached_styles.allocator = runtime.heap_allocator()
	append(&cached_styles, Cached_Styles{first, second, styles, base_theme_type})
	return styles, base_theme_type, true
}

// The class of a token's <span>. .None has no span.
token_class_name :: proc(type: highlights.Token_Type) -> string {
	@(static) names: [highlights.Token_Type]string
	if names[type] == "" {
		name, _ := strings.replace_all(highlights.token_type_name(type), ".", "-", context.temp_allocator)
		names[type] = strings.concatenate({"dt-", name}, runtime.heap_allocator())
	}
	return names[type]
}

// A single theme sets the properties, a pair sets the variables that style.css and wrap_theme_css choose from.
@(private = "file")
write_token_style :: proc(b: ^strings.Builder, style: theming.Token_Style, mode: string) {
	if style.has_color {
		color := theming.format_hex(style.color, context.temp_allocator)
		if mode == "" do fmt.sbprintf(b, "color:%s;", color)
		else do fmt.sbprintf(b, "--diffs-token-%s:%s;", mode, color)
	}
	property :: proc(b: ^strings.Builder, mode, name, value: string) {
		if mode == "" do fmt.sbprintf(b, "%s:%s;", name, value)
		else do fmt.sbprintf(b, "--diffs-token-%s-%s:%s;", mode, name, value)
	}
	weight := style.weight
	if weight == 0 && style.has_font_style && .Bold in style.font_style do weight = 700
	if weight != 0 do property(b, mode, "font-weight", fmt.tprintf("%d", weight))
	if !style.has_font_style do return
	if .Italic in style.font_style do property(b, mode, "font-style", "italic")
	switch {
	case style.font_style >= {.Underline, .Strikethrough}: property(b, mode, "text-decoration", "underline line-through")
	case .Underline in style.font_style: property(b, mode, "text-decoration", "underline")
	case .Strikethrough in style.font_style: property(b, mode, "text-decoration", "line-through")
	}
}

@(private = "file")
theme_color :: proc(t: ^theming.Theme, id: string) -> string {
	color, _ := base.js_map_get(&t.colors, id)
	return color
}

@(private = "file")
write_git_variables :: proc(b: ^strings.Builder, t: ^theming.Theme, mode: string) {
	sources := [?][4]string {
		{"addition", "gitDecoration.addedResourceForeground", "terminal.ansiGreen", "editorGutter.addedBackground"},
		{"deletion", "gitDecoration.deletedResourceForeground", "terminal.ansiRed", "editorGutter.deletedBackground"},
		{"modified", "gitDecoration.modifiedResourceForeground", "terminal.ansiBlue", "editorGutter.modifiedBackground"},
	}
	for source in sources {
		color := theme_color(t, source[1])
		// `theming` fills a missing git color from the gutter. That color would change the diff backgrounds of themes that
		// upstream leaves at the default, so it does not count.
		if theme_color(t, source[2]) == "" && color == theme_color(t, source[3]) do continue
		if color == "" do color = theme_color(t, source[2])
		if color != "" do fmt.sbprintf(b, "--diffs-%s%s-color:%s;", mode, source[0], color)
	}
}

// A find background and foreground are a pair: most themes have no find foreground, and their background under arbitrary
// syntax colors can be unreadable. Incomplete pairs leave the choice to style.css.
@(private = "file")
write_search_variables :: proc(b: ^strings.Builder, t: ^theming.Theme, mode: string) {
	sources := [?][3]string {
		{"search-match", "editor.findMatchHighlightBackground", "editor.findMatchHighlightForeground"},
		{"search-match-current", "editor.findMatchBackground", "editor.findMatchForeground"},
	}
	for source in sources {
		bg, fg := theme_color(t, source[1]), theme_color(t, source[2])
		if bg == "" || fg == "" do continue
		fmt.sbprintf(b, "--diffs-%sbg-%s-theme:%s;--diffs-%sfg-%s-theme:%s;", mode, source[0], bg, mode, source[0], fg)
	}
}

@(private = "file")
LAYER_ORDER :: "@layer base, theme, rendered, unsafe;\n"

// The package's stylesheet. It starts with the layer order it relies on.
CORE_CSS :: string(#load("style.css"))

// CORE_CSS parsed once, shared by all shadow roots.
core_style_sheet :: proc() -> ^dom.Sheet {
	@(static) sheet: ^dom.Sheet
	if sheet == nil do sheet = dom.sheet_create(CORE_CSS)
	return sheet
}

wrap_unsafe_css :: proc(unsafe_css: string, allocator := context.allocator) -> string {
	return strings.concatenate({LAYER_ORDER, "@layer unsafe {\n", unsafe_css, "\n}"}, allocator)
}

// The style element of a view from get_theme_styles. `scrollbar_gutter` is the measured height of the horizontal scrollbar.
wrap_theme_css :: proc(theme_styles: string, theme_type := Theme_Types.System, scrollbar_gutter: Maybe(f64) = nil, allocator := context.allocator) -> string {
	declarations, rules := theme_styles, ""
	if at := strings.index(theme_styles, TOKEN_RULES_MARKER); at >= 0 {
		declarations, rules = theme_styles[:at], theme_styles[at + len(TOKEN_RULES_MARKER):]
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, LAYER_ORDER)
	strings.write_string(&b, "@layer base {\n")
	font_styles :: proc(b: ^strings.Builder, mode: string) {
		strings.write_string(b, "[data-line] span {")
		for name in ([?]string{"font-weight", "font-style", "text-decoration"}) {
			fmt.sbprintf(b, "%s: var(--diffs-token-%s-%s, inherit);", name, mode, name)
		}
		strings.write_string(b, "}\n")
	}
	switch theme_type {
	case .System:
		font_styles(&b, "light")
		strings.write_string(&b, "@media (prefers-color-scheme: dark) {\n")
		font_styles(&b, "dark")
		strings.write_string(&b, "}\n")
	case .Light: font_styles(&b, "light")
	case .Dark: font_styles(&b, "dark")
	}
	strings.write_string(&b, "}\n@layer rendered {\n:host {\n")
	switch theme_type {
	case .System:
	case .Light: strings.write_string(&b, "color-scheme: light;\n")
	case .Dark: strings.write_string(&b, "color-scheme: dark;\n")
	}
	strings.write_string(&b, DIFFS_SCROLLBAR_GUTTER_MEASURED_PROPERTY)
	if gutter, ok := scrollbar_gutter.?; ok do fmt.sbprintf(&b, ": %vpx;\n", gutter)
	else do strings.write_string(&b, ": var(--diffs-scrollbar-gutter-fallback);\n")
	strings.write_string(&b, declarations)
	strings.write_string(&b, "\n}\n")
	strings.write_string(&b, rules)
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}
