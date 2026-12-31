// Colour themes: which one the settings and the system ask for, and how it reaches the widgets, the editors and the native windows.
// Behaviour follows vscode/src/vs/workbench/services/themes/browser/workbenchThemeService.ts (MIT).
package workbench

import "base:runtime"
import "core:math"
import "core:strings"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"
import "hc:gfx"
import "hc:highlights"
import "hc:platform"
import "hc:platform_ui"
import "hc:theming"

@(private)
DEFAULT_DARK_THEME :: "pierre-dark"
@(private)
DEFAULT_LIGHT_THEME :: "pierre-light"

// What `on_did_change` brings: the theme that is on the screen now.
Theme_Change :: ^theming.Theme

Theme_Manager :: struct {
	app:           ^Application,
	collection:    theming.Theme_Collection,
	catalog:       theming.Theme_Catalog,
	resolver:      ^theming.Theme_Resolver,
	controller:    ^theming.Theme_Controller,
	color_theme:   ^platform_ui.Theming_Color_Theme, // the one in use
	chosen:        ^theming.Theme, // borrowed from the controller
	source:        ^theming.Theme, // what everybody uses: `chosen`, or `custom` with the changes of the user
	custom:        ^theming.Theme,
	old_custom:    ^theming.Theme, // somebody may still have it, until the next change
	high_contrast: bool,
	preview:       string, // owned: shown instead of the setting while the user chooses
	lists:         [dynamic]^Theme_List, // of the installed themes, the newest last
	known:         [dynamic]theming.Theme_Descriptor, // built-in and installed colour themes; nothing to load
	failed:        [dynamic]string, // broken at the start, when there was nothing else to show
	reported:      [dynamic]string,
	messages:      [dynamic]string, // wait for a window
	reload:        int,
	icon_theme:    ^Icon_Theme, // an installed one, or nil
	icon_name:     string,
	icon_preview:  string,
	icon_generation: int,
	on_did_change: base.Emitter(Theme_Change), // after everything has the new colours
	on_did_change_icons: base.Emitter(struct{}), // another theme for file icons, or other icons in it
	on_did_change_list: base.Emitter(struct{}), // after application_reload_themes
	store:         base.Disposable_Store,
}

@(private)
theme_manager_create :: proc(app: ^Application) -> ^Theme_Manager {
	context.allocator = sh_heap()
	t := sh_new(Theme_Manager)
	t.app = app
	t.store.items.allocator = sh_heap()
	t.collection = theming.pierre_themes_create(sh_heap())
	catalog, err := theming.theme_catalog_create(t.collection, DEFAULT_LIGHT_THEME, DEFAULT_DARK_THEME)
	assert(err == nil, "The default themes are missing")
	t.catalog = catalog
	t.lists.allocator, t.known.allocator, t.failed.allocator, t.reported.allocator, t.messages.allocator = sh_heap(), sh_heap(), sh_heap(), sh_heap(), sh_heap()
	theme_list_set(t, theme_list_read(app.paths.themes, application_extension_contributions().theme_folders))
	t.resolver = theming.theme_resolver_create({fallback_loader = installed_theme_loader()}, sh_heap())
	theming.theme_collection_register_into(&t.catalog.collection, t.resolver)
	appearance := gfx.app_appearance()
	t.high_contrast = appearance.high_contrast
	mode, dark, light := wanted(t)
	// The first frame needs colours. A broken theme must not leave it without
	first := dark if mode == .Dark || mode == .System && appearance.dark else light
	if _, broken := theming.theme_resolver_resolve_theme_now(t.resolver, first); broken != nil {
		report_failure(t, first, broken)
		append(&t.failed, sh_clone(first))
		base.error_destroy(broken)
		mode, dark, light = wanted(t)
	}
	t.controller = theming.theme_controller_create({
		catalog = &t.catalog, resolver = t.resolver, default_dark_theme_name = dark, default_light_theme_name = light, default_mode = mode,
		system_prefers_dark = appearance.dark, resolve_initial_now = true, preload_inactive = true,
		on_resolution_error = {t, proc(data: rawptr, err: base.Error, failed: theming.Pending_Theme_Resolution) {report_failure((^Theme_Manager)(data), failed.name, err)}},
	}, sh_heap())
	base.store_add(&t.store, base.subscribe(&t.controller.on_did_change, t, proc(data: rawptr, _: ^theming.Theme_Controller_State) {
		apply((^Theme_Manager)(data))
	}))
	base.store_add(&t.store, base.subscribe(&app.services.configuration.on_did_change_configuration, t, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if sh_affects(e, "workbench.colorTheme", "workbench.preferredDarkColorTheme", "workbench.preferredLightColorTheme", "window.autoDetectColorScheme") do update((^Theme_Manager)(data))
		if sh_affects(e, "workbench.colorCustomizations", "window.autoDetectHighContrast") do apply((^Theme_Manager)(data), true)
		if sh_affects(e, "workbench.iconTheme") do icon_theme_update((^Theme_Manager)(data))
	}))
	base.store_add(&t.store, base.subscribe(&app.on_did_open_window, t, proc(data: rawptr, w: ^Workbench) {theme_messages_flush((^Theme_Manager)(data), w)}))
	apply(t)
	icon_theme_update(t)
	return t
}

@(private)
theme_manager_destroy :: proc(t: ^Theme_Manager) {
	if t == nil do return
	base.store_destroy(&t.store)
	platform.theme_service_set_color_theme(t.app.services.theme, nil)
	if t.color_theme != nil do platform_ui.theming_color_theme_destroy(t.color_theme)
	theming.theme_controller_destroy(t.controller)
	theming.theme_resolver_destroy(t.resolver)
	theming.theme_destroy(t.custom)
	theming.theme_destroy(t.old_custom)
	theming.theme_collection_destroy(&t.collection, sh_heap())
	icon_theme_destroy(t.icon_theme)
	theme_lists_destroy(t)
	clear_reported(t)
	delete(t.reported)
	delete(t.failed)
	for m in t.messages do sh_drop(m)
	delete(t.messages)
	base.emitter_destroy(&t.on_did_change)
	base.emitter_destroy(&t.on_did_change_icons)
	base.emitter_destroy(&t.on_did_change_list)
	sh_drop(t.preview)
	sh_drop(t.icon_name)
	sh_drop(t.icon_preview)
	t.app.themes = nil
	free(t, sh_heap())
}

// The theme on the screen; nil only before the first window. Ask again after application().themes.on_did_change: the old one ends then.
application_theme :: proc() -> ^theming.Theme {return the_application.themes.source if the_application != nil && the_application.themes != nil else nil}

// The settings in the terms of the controller. Unknown names fall back to the defaults.
@(private = "file")
wanted :: proc(t: ^Theme_Manager) -> (mode: theming.Color_Mode, dark, light: string) {
	c := t.app.services.configuration
	known :: proc(t: ^Theme_Manager, name: string, scheme: theming.Color_Scheme) -> bool {
		for x in t.failed do if x == name do return false
		d := find_known(t, name)
		return d != nil && (d.color_scheme.? or_else scheme) == scheme
	}
	pick :: proc(t: ^Theme_Manager, name: string, scheme: theming.Color_Scheme, default: string) -> string {
		return name if known(t, name, scheme) else default
	}
	dark = pick(t, platform.configuration_service_get_string(c, "workbench.preferredDarkColorTheme", DEFAULT_DARK_THEME), .Dark, DEFAULT_DARK_THEME)
	light = pick(t, platform.configuration_service_get_string(c, "workbench.preferredLightColorTheme", DEFAULT_LIGHT_THEME), .Light, DEFAULT_LIGHT_THEME)
	chosen := platform.configuration_service_get_string(c, "workbench.colorTheme", DEFAULT_DARK_THEME)
	if t.preview != "" do chosen = t.preview
	else if platform.configuration_service_get_bool(c, "window.autoDetectColorScheme", true) do return .System, dark, light
	if known(t, chosen, .Light) do return .Light, dark, chosen
	return .Dark, pick(t, chosen, .Dark, DEFAULT_DARK_THEME), light
}

@(private)
application_installed_themes_of :: proc(t: ^Theme_Manager) -> []Installed_Theme {return t.lists[len(t.lists) - 1].themes if len(t.lists) > 0 else nil}

@(private = "file")
find_known :: proc(t: ^Theme_Manager, name: string) -> ^theming.Theme_Descriptor {
	for &d in t.known do if d.name == name do return &d
	return nil
}

@(private = "file")
report_failure :: proc(t: ^Theme_Manager, name: string, err: base.Error) {
	message := joined("Unable to load the color theme '", name, "': ", base.get_error_message(err))
	theme_report(t, message, message)
}

// The installed files are others: whatever was loaded from them has to be read again.
@(private)
theme_manager_reload :: proc(t: ^Theme_Manager) {
	theming.theme_resolver_clear_resolved_themes(t.resolver)
	update(t)
	state := t.controller.state
	if state.pending_theme_resolution != nil do return // the controller loads it now
	name := state.dark_theme_name if state.resolved_color_scheme == .Dark else state.light_theme_name
	Again :: struct {
		name:   string,
		reload: int,
	}
	again := sh_new(Again)
	again^ = {sh_clone(name), t.reload}
	theming.theme_resolver_resolve_theme(t.resolver, name, again, proc(data: rawptr, theme: ^theming.Theme, err: base.Error) {
		again := (^Again)(data)
		defer {
			sh_drop(again.name)
			free(again, sh_heap())
		}
		t := the_application.themes if the_application != nil else nil
		if t == nil || base.is_cancellation_error(err) || again.reload != t.reload do return
		if err != nil {
			report_failure(t, again.name, err) // the one on the screen stays
			return
		}
		s := &t.controller.state
		if s.pending_theme_resolution != nil || (s.dark_theme_name if s.resolved_color_scheme == .Dark else s.light_theme_name) != again.name do return
		s.resolved_theme = theme
		apply(t)
	})
}

@(private = "file")
update :: proc(t: ^Theme_Manager) {
	mode, dark, light := wanted(t)
	theming.theme_controller_set_theme_name_for_scheme(t.controller, .Dark, dark)
	theming.theme_controller_set_theme_name_for_scheme(t.controller, .Light, light)
	theming.theme_controller_set_color_mode(t.controller, mode)
}

// The system changed between light and dark, or its contrast.
@(private)
theme_manager_appearance_changed :: proc(t: ^Theme_Manager) {
	if t == nil do return
	appearance := gfx.app_appearance()
	theming.theme_controller_set_system_prefers_dark(t.controller, appearance.dark)
	if t.high_contrast != appearance.high_contrast {
		t.high_contrast = appearance.high_contrast
		apply(t, true) // the same theme with other defaults
	}
}

@(private = "file")
apply :: proc(t: ^Theme_Manager, force := false) {
	if t.controller == nil || t.controller.state.resolved_theme == nil || t.controller.state.resolved_theme == t.chosen && !force do return
	t.chosen = t.controller.state.resolved_theme
	theming.theme_destroy(t.old_custom)
	t.old_custom, t.custom = t.custom, customized(t, t.chosen)
	theme := t.custom if t.custom != nil else t.chosen
	t.source = theme
	dark := theme.type == .Dark
	scheme: platform.Color_Scheme = .Dark if dark else .Light
	if t.high_contrast && platform.configuration_service_get_bool(t.app.services.configuration, "window.autoDetectHighContrast", true) do scheme = .High_Contrast_Dark if dark else .High_Contrast_Light
	old := t.color_theme
	t.color_theme = platform_ui.theming_color_theme_create(theme, int(ec.FIRST_SEMANTIC_TOKEN_COLOR), scheme)

	// The editors first: their views paint with the next frame, which then has all new colours
	color :: proc(t: ^Theme_Manager, text: string, default: string) -> base.Color {
		c, ok := theming.parse_color(text)
		if !ok do c, _ = theming.parse_color(default)
		return theming_color(c)
	}
	styles: [highlights.Token_Type]ec.Token_Style
	for type in highlights.Token_Type {
		if int(type) >= len(theme.token_styles) do break
		s := theme.token_styles[int(type)]
		out := &styles[type]
		if s.has_color do out.foreground = theming_color(s.color)
		if .Italic in s.font_style do out.font_style += {.Italic}
		if .Bold in s.font_style || s.weight >= 600 do out.font_style += {.Bold}
		if .Underline in s.font_style do out.font_style += {.Underline}
		if .Strikethrough in s.font_style do out.font_style += {.Strikethrough}
	}
	ec.set_token_theme(color(t, theme.fg, "#cccccc" if dark else "#333333"), color(t, theme.bg, "#1e1e1e" if dark else "#ffffff"), styles, t.color_theme.semantic_colors[:])
	platform.theme_service_set_color_theme(t.app.services.theme, &t.color_theme.data.theme)
	if old != nil do platform_ui.theming_color_theme_destroy(old)
	for w in t.app.windows do if w.window != nil do theme_manager_apply_to_window(t, w)
	base.fire(&t.on_did_change, theme)
	icon_theme_scheme_changed(t)
}

// A copy of the theme with workbench.colorCustomizations: {"color id": "#rrggbb", "[Theme Name]": {...}}. "default" and null take a
// colour out of the theme. nil if there is nothing to change. The copy borrows from the original.
@(private = "file")
customized :: proc(t: ^Theme_Manager, theme: ^theming.Theme) -> ^theming.Theme {
	settings, ok := platform.configuration_service_get_value(t.app.services.configuration, "workbench.colorCustomizations").(^base.Js_Object)
	if !ok || base.js_map_len(&settings.props) == 0 do return nil
	out := theming.theme_create(sh_heap())
	a := theming.theme_allocator(out)
	out.name, out.display_name, out.type, out.fg, out.bg = theme.name, theme.display_name, theme.type, theme.fg, theme.bg
	out.token_rules, out.semantic_rules, out.semantic_highlighting = theme.token_rules, theme.semantic_rules, theme.semantic_highlighting
	cursor: base.Js_Map_Cursor
	for id, value in base.js_map_next(&theme.colors, &cursor) do base.js_map_set(&out.colors, id, value)
	overlay :: proc(t: ^theming.Theme, colors: ^base.Js_Object, a: runtime.Allocator) {
		cursor: base.Js_Map_Cursor
		for id, value in base.js_map_next(&colors.props, &cursor) {
			if strings.has_prefix(id, "[") do continue
			#partial switch v in value {
			case base.Js_Null: base.js_map_delete(&t.colors, id)
			case string:
				if v == "default" {
					base.js_map_delete(&t.colors, id)
					continue
				}
				if _, valid := theming.parse_color(v); !valid do continue // half typed
				text := strings.clone(v, a)
				base.js_map_set(&t.colors, strings.clone(id, a), text)
				switch id {
				case "editor.background": t.bg = text
				case "editor.foreground": t.fg = text
				}
			}
		}
	}
	overlay(out, settings, a)
	cursor = {}
	for key, value in base.js_map_next(&settings.props, &cursor) {
		block := value.(^base.Js_Object) or_continue
		if names_theme(key, theme.name) || names_theme(key, theme.display_name) do overlay(out, block, a)
	}
	theming.theme_resolve(out)
	return out
}

// Whether "[One][Two *]" means the theme.
@(private = "file")
names_theme :: proc(key, name: string) -> bool {
	if name == "" || !strings.has_prefix(key, "[") do return false
	matches :: proc(pattern, text: string) -> bool {
		star := strings.index_byte(pattern, '*')
		if star < 0 do return pattern == text
		if !strings.has_prefix(text, pattern[:star]) do return false
		for i in star ..= len(text) do if matches(pattern[star + 1:], text[i:]) do return true
		return false
	}
	rest := key
	for part in strings.split_iterator(&rest, "[") {
		end := strings.index_byte(part, ']')
		if end > 0 && matches(part[:end], name) do return true
	}
	return false
}

// Native parts, such as menus and scroll bars, follow the theme unless the theme follows the system.
@(private)
theme_manager_apply_to_window :: proc(t: ^Theme_Manager, w: ^Workbench) {
	if t == nil || t.source == nil do return
	mode := t.controller.state.mode
	gfx.window_set_appearance(w.window, .System if mode == .System else .Dark if t.source.type == .Dark else .Light)
	if w.container == nil do return
	for s in platform.Color_Scheme do dom.remove_class(w.container, SCHEME_CLASSES[s])
	dom.add_class(w.container, SCHEME_CLASSES[t.color_theme.data.theme.type])
}

@(private = "file")
SCHEME_CLASSES := [platform.Color_Scheme]string {
	.Dark = "vs-dark",
	.Light = "vs",
	.High_Contrast_Dark = "hc-black",
	.High_Contrast_Light = "hc-light",
}

// ---------------------------------------------------------------------------------------------------------------------
// Choosing. `scheme` nil: the theme of now; else the preferred one for a dark or light system.

@(private = "file")
Theme_Choice :: struct {
	window: int,
	picker: ^platform_ui.Quick_Pick,
	items:  []platform_ui.Quick_Pick_Item,
	scheme: Maybe(theming.Color_Scheme),
	icons:  bool, // a theme for file icons
	timer:  base.Timer,
	store:  base.Disposable_Store,
}

@(private)
theme_choose :: proc(w: ^Workbench, scheme: Maybe(theming.Color_Scheme) = nil, file_icons := false) {
	t := w.app.themes
	c := sh_new(Theme_Choice)
	c.window, c.scheme, c.icons = w.id, scheme, file_icons
	c.store.items.allocator = sh_heap()
	c.picker = platform_ui.quick_pick_create(w.ui.quick_input)
	c.picker.placeholder = "Select File Icon Theme (Up/Down Keys to Preview)" if file_icons else "Select Color Theme (Up/Down Keys to Preview)"
	c.picker.match_on_description = true
	schemes := [?]theming.Color_Scheme{.Light, .Dark}
	if t.source != nil && t.source.type == .Dark do schemes = {.Dark, .Light}
	h := sh_heap()
	items := make([dynamic]platform_ui.Quick_Pick_Item, h)
	current := -1
	if file_icons {
		s := t.lists[len(t.lists) - 1].schemas
		for v, i in s.icons {
			if application_icon_theme().name == v.(string) do current = len(items)
			append(&items, platform_ui.Quick_Pick_Item{id = v.(string), label = base.string_to_utf16(s.icon_labels[i], h)})
		}
	} else do for s in schemes {
		if wanted_scheme, only := scheme.?; only && wanted_scheme != s do continue
		append(&items, platform_ui.Quick_Pick_Item{type = .Separator, label = "dark themes" if s == .Dark else "light themes"})
		for &d in t.known do if (d.color_scheme.? or_else .Dark) == s {
			if t.source != nil && t.source.name == d.name do current = len(items)
			append(&items, platform_ui.Quick_Pick_Item{id = d.name, label = base.string_to_utf16(d.display_name if d.display_name != "" else d.name, h)})
		}
	}
	c.items = items[:]
	list := make([]^platform_ui.Quick_Pick_Item, len(c.items), context.temp_allocator)
	for &item, i in c.items do list[i] = &item
	platform_ui.quick_pick_set_items(c.picker, list)
	if current >= 0 do platform_ui.quick_pick_set_active_items(c.picker, {list[current]})
	base.store_add(&c.store, base.subscribe(&c.picker.on_did_change_active, c, proc(data: rawptr, active: []^platform_ui.Quick_Pick_Item) {
		c := (^Theme_Choice)(data)
		if len(active) == 0 do return
		sh_assign(&the_application.themes.icon_preview if c.icons else &the_application.themes.preview, active[0].id)
		sh_clear_timer(&c.timer)
		c.timer = base.set_timeout(100, c, proc(data: rawptr) {
			c := (^Theme_Choice)(data)
			c.timer = 0
			if c.icons do icon_theme_update(the_application.themes)
			else do update(the_application.themes)
		})
	}))
	base.store_add(&c.store, base.subscribe(&c.picker.on_did_accept, c, proc(data: rawptr, _: platform_ui.Quick_Pick_Accept_Event) {
		c := (^Theme_Choice)(data)
		w := application_get_window(c.window)
		if w != nil && len(c.picker.selected_items) > 0 {
			if c.icons do setting_update(w, "workbench.iconTheme", c.picker.selected_items[0].id, .User)
			else do choose(w, c.picker.selected_items[0].id, c.scheme)
		}
		platform_ui.quick_input_hide(c.picker)
	}))
	base.store_add(&c.store, base.subscribe(&c.picker.on_did_hide, c, proc(data: rawptr, _: platform_ui.Quick_Input_Hide_Reason) {
		c := (^Theme_Choice)(data)
		sh_clear_timer(&c.timer)
		t := the_application.themes
		if t != nil {
			sh_assign(&t.icon_preview if c.icons else &t.preview, "")
			if c.icons do icon_theme_update(t)
			else do update(t)
		}
		base.store_destroy(&c.store)
		platform_ui.quick_input_destroy(c.picker)
		for item in c.items do if item.type == .Item do delete(item.label, sh_heap())
		delete(c.items, sh_heap())
		free(c, sh_heap())
	}))
	platform_ui.quick_input_show(c.picker)
}

// The colours of this theme from now on, whatever the system says.
theme_use :: proc(w: ^Workbench, name: string) {choose(w, name, nil)}

// Writes the setting that decides: with a theme that follows the system, the one for the scheme of the chosen theme.
@(private = "file")
choose :: proc(w: ^Workbench, name: string, scheme: Maybe(theming.Color_Scheme)) {
	t := w.app.themes
	d := find_known(t, name)
	if d == nil do return
	of_theme := d.color_scheme.? or_else .Dark
	key := "workbench.colorTheme"
	if s, only := scheme.?; only do key = preferred_key(s)
	else if sh_bool(w, "window.autoDetectColorScheme", true) {
		if (of_theme == .Dark) == gfx.app_appearance().dark do key = preferred_key(of_theme)
		else do setting_update(w, "window.autoDetectColorScheme", false, .User)
	}
	setting_update(w, key, strings.clone(d.name, context.temp_allocator), .User)
}

@(private = "file")
preferred_key :: proc(s: theming.Color_Scheme) -> string {return "workbench.preferredDarkColorTheme" if s == .Dark else "workbench.preferredLightColorTheme"}

// From light to dark or back, whatever the system says.
@(private)
theme_toggle :: proc(w: ^Workbench) {
	t := w.app.themes
	if t.source == nil do return
	key := preferred_key(.Light if t.source.type == .Dark else .Dark)
	name := sh_string(w, key, DEFAULT_LIGHT_THEME if t.source.type == .Dark else DEFAULT_DARK_THEME)
	name = strings.clone(name, context.temp_allocator)
	if sh_bool(w, "window.autoDetectColorScheme", true) do setting_update(w, "window.autoDetectColorScheme", false, .User)
	setting_update(w, "workbench.colorTheme", name, .User)
}

@(private = "file")
theming_color :: proc(c: theming.Color) -> base.Color {
	channel :: proc(v: f32) -> f64 {return math.round(f64(v) * 255)}
	return base.color_from_rgba(base.rgba_create(channel(c.r), channel(c.g), channel(c.b), f64(c.a)))
}
