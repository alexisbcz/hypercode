// Ported from pierre/packages/theming/src/modules/createThemeController.ts (Apache-2.0)
// Owns the selected light and dark themes, the color mode and the resolved theme for the current mode. Main-thread only.
//
// The host reports the appearance of the operating system (theme_controller_set_system_prefers_dark) and stores the
// selection (Theme_Persistence).
package theming

import "base:runtime"
import "core:log"
import "core:strings"
import "hc:base"

@(private = "file")
FALLBACK_LIGHT_THEME :: "pierre-light"
@(private = "file")
FALLBACK_DARK_THEME :: "pierre-dark"

Pending_Theme_Resolution :: struct {
	color_scheme: Color_Scheme,
	name:         string,
}

Theme_Resolution_Error :: struct {
	using pending: Pending_Theme_Resolution,
	message:       string,
}

// All strings live as long as the controller; the theme as long as the resolver.
Theme_Controller_State :: struct {
	dark_theme_name, light_theme_name: string,
	mode:                              Color_Mode,
	// Set while a change waits for its theme. Until then, the selection and resolved_theme are the last resolved pair.
	pending_theme_resolution:          Maybe(Pending_Theme_Resolution),
	// Set when the active theme failed to resolve; the last successful selection stays.
	resolution_error:                  Maybe(Theme_Resolution_Error),
	resolved_theme:                    ^Theme, // nil until the first theme is resolved
	resolved_color_scheme:             Color_Scheme, // `mode` with System resolved
}

// The user's stored selection. The theme itself is never stored.
Theme_Selection :: struct {
	dark_theme_name, light_theme_name: string,
	mode:                              Color_Mode,
}

// Stores the selection. The strings of a loaded selection are copied before `load` can be called again; those given to
// `save` are borrowed during the call. See theme_selection_to_json for a ready-made format.
Theme_Persistence :: struct {
	data: rawptr,
	load: proc(data: rawptr) -> (selection: Theme_Selection, ok: bool),
	save: proc(data: rawptr, selection: Theme_Selection),
}

Theme_Controller_Options :: struct {
	// At least one of these is required. The catalog's loaders are registered with the resolver; without a resolver, the
	// controller creates its own. Both are borrowed.
	catalog:                  ^Theme_Catalog,
	resolver:                 ^Theme_Resolver,
	// "" = the catalog's default, then pierre-light and pierre-dark.
	default_dark_theme_name:  string,
	default_light_theme_name: string,
	default_mode:             Color_Mode,
	persistence:              Theme_Persistence, // optional
	system_prefers_dark:      bool,
	// Resolve the inactive theme too, so that a change of mode is instant.
	preload_inactive:         bool,
	// Load the first theme before theme_controller_create returns, so that the first frame has its colors.
	resolve_initial_now:      bool,
	// Receives failures of the active theme; the default logs them. The error is borrowed.
	on_resolution_error:      struct {
		data: rawptr,
		call: proc(data: rawptr, err: base.Error, failed: Pending_Theme_Resolution),
	},
}

Theme_Controller :: struct {
	resolver:             ^Theme_Resolver,
	owns_resolver:        bool,
	state:                Theme_Controller_State, // read-only; use theme_controller_get_state or on_did_change
	on_did_change:        base.Emitter(^Theme_Controller_State), // the event is borrowed
	options:              Theme_Controller_Options,
	system_prefers_dark:  bool,
	active_resolution_id: int,
	pending_patch:        Selection_Patch,
	waiting:              [dynamic]^Resolution,
	strings:              map[string]string, // interned, so that states need no ownership
	allocator:            runtime.Allocator,
}

// A change of the selection that is not committed yet; nil keeps the value.
@(private)
Selection_Patch :: struct {
	dark_theme_name, light_theme_name: Maybe(string),
	mode:                              Maybe(Color_Mode),
	resolved_color_scheme:             Maybe(Color_Scheme),
}

@(private)
Resolution :: struct {
	controller:         ^Theme_Controller, // nil once the controller is destroyed
	id:                 int,
	request:            Pending_Theme_Resolution,
	persist_on_success: bool,
}

@(private = "file")
intern :: proc(c: ^Theme_Controller, s: string) -> string {
	if existing, ok := c.strings[s]; ok do return existing
	owned := strings.clone(s, c.allocator)
	c.strings[owned] = owned
	return owned
}

@(private = "file")
merge_patch :: proc(base_patch, patch: Selection_Patch) -> Selection_Patch {
	out := base_patch
	if patch.dark_theme_name != nil do out.dark_theme_name = patch.dark_theme_name
	if patch.light_theme_name != nil do out.light_theme_name = patch.light_theme_name
	if patch.mode != nil do out.mode = patch.mode
	if patch.resolved_color_scheme != nil do out.resolved_color_scheme = patch.resolved_color_scheme
	return out
}

@(private = "file")
apply_patch :: proc(state: Theme_Controller_State, patch: Selection_Patch) -> Theme_Controller_State {
	out := state
	out.dark_theme_name = patch.dark_theme_name.? or_else state.dark_theme_name
	out.light_theme_name = patch.light_theme_name.? or_else state.light_theme_name
	out.mode = patch.mode.? or_else state.mode
	out.resolved_color_scheme = patch.resolved_color_scheme.? or_else state.resolved_color_scheme
	return out
}

// The state once the pending change and `patch` are committed.
@(private = "file")
intended_state :: proc(c: ^Theme_Controller, patch := Selection_Patch{}) -> Theme_Controller_State {
	return apply_patch(apply_patch(c.state, c.pending_patch), patch)
}

@(private = "file")
resolve_color_scheme :: proc(c: ^Theme_Controller, mode: Color_Mode) -> Color_Scheme {
	switch mode {
	case .Dark: return .Dark
	case .Light: return .Light
	case .System:
	}
	return .Dark if c.system_prefers_dark else .Light
}

@(private = "file")
active_theme_name :: proc(s: Theme_Controller_State) -> string {
	return s.dark_theme_name if s.resolved_color_scheme == .Dark else s.light_theme_name
}

@(private = "file")
notify :: proc(c: ^Theme_Controller) {
	event := c.state
	base.fire(&c.on_did_change, &event)
}

@(private = "file")
persist :: proc(c: ^Theme_Controller) {
	if c.options.persistence.save == nil do return
	c.options.persistence.save(c.options.persistence.data, {c.state.dark_theme_name, c.state.light_theme_name, c.state.mode})
}

@(private = "file")
report_resolution_error :: proc(c: ^Theme_Controller, err: base.Error, failed: Pending_Theme_Resolution) {
	if handler := c.options.on_resolution_error; handler.call != nil {
		handler.call(handler.data, err, failed)
		return
	}
	scheme := "dark" if failed.color_scheme == .Dark else "light"
	log.errorf("[theming] Failed to resolve theme \"%s\" for %s color scheme: %s", failed.name, scheme, base.get_error_message(err))
}

@(private = "file")
preload_inactive_theme :: proc(c: ^Theme_Controller) {
	if !c.options.preload_inactive do return
	s := c.state
	inactive := s.light_theme_name if s.resolved_color_scheme == .Dark else s.dark_theme_name
	if inactive == active_theme_name(s) || theme_resolver_has_resolved_theme(c.resolver, inactive) do return
	theme_resolver_resolve_theme(c.resolver, inactive, nil, proc(data: rawptr, theme: ^Theme, err: base.Error) {})
}

@(private = "file")
commit :: proc(c: ^Theme_Controller, patch: Selection_Patch, theme: ^Theme, persist_selection: bool) {
	c.pending_patch = {}
	c.state = apply_patch(c.state, patch)
	c.state.pending_theme_resolution = nil
	c.state.resolution_error = nil
	c.state.resolved_theme = theme
	if persist_selection do persist(c)
	notify(c)
	preload_inactive_theme(c)
}

// Resolves the active theme and publishes the result. A change is committed only after its theme is there, so listeners never
// see a new name or mode together with the previous theme.
@(private = "file")
resolve_active :: proc(c: ^Theme_Controller, patch := Selection_Patch{}, notify_pending := false, persist_on_success := false) {
	selection_patch := merge_patch(c.pending_patch, patch)
	next := intended_state(c, patch)
	request := Pending_Theme_Resolution{next.resolved_color_scheme, active_theme_name(next)}

	c.active_resolution_id += 1
	if cached := theme_resolver_get_resolved_theme(c.resolver, request.name); cached != nil {
		commit(c, selection_patch, cached, persist_on_success)
		return
	}
	id := c.active_resolution_id
	c.pending_patch = selection_patch
	c.state.pending_theme_resolution = request
	c.state.resolution_error = nil
	if notify_pending {
		notify(c)
		if id != c.active_resolution_id do return // a listener changed the selection again
	}

	resolution := new(Resolution, runtime.heap_allocator())
	resolution^ = {c, id, request, persist_on_success}
	append(&c.waiting, resolution)
	theme_resolver_resolve_theme(c.resolver, request.name, resolution, finish_resolution)
}

@(private = "file")
finish_resolution :: proc(data: rawptr, theme: ^Theme, err: base.Error) {
	resolution := (^Resolution)(data)
	defer free(resolution, runtime.heap_allocator())
	c := resolution.controller
	if c == nil do return
	for other, i in c.waiting do if other == resolution {
		unordered_remove(&c.waiting, i)
		break
	}
	if resolution.id != c.active_resolution_id do return

	if err != nil {
		c.pending_patch = {}
		c.state.pending_theme_resolution = nil
		c.state.resolution_error = Theme_Resolution_Error{resolution.request, intern(c, base.get_error_message(err))}
		report_resolution_error(c, err, resolution.request)
		notify(c)
		return
	}
	intended := intended_state(c)
	if intended.resolved_color_scheme != resolution.request.color_scheme do return
	if active_theme_name(intended) != resolution.request.name do return
	commit(c, c.pending_patch, theme, resolution.persist_on_success)
}

// Owned by the caller. Resolves the initial theme.
theme_controller_create :: proc(options: Theme_Controller_Options, allocator := context.allocator) -> ^Theme_Controller {
	assert(options.catalog != nil || options.resolver != nil, "theme_controller_create requires a catalog or resolver")
	c := new(Theme_Controller, allocator)
	c.allocator = allocator
	c.options = options
	c.waiting.allocator = allocator
	c.strings.allocator = allocator
	c.system_prefers_dark = options.system_prefers_dark
	c.resolver = options.resolver
	if c.resolver == nil {
		c.resolver = theme_resolver_create(allocator = allocator)
		c.owns_resolver = true
	}
	dark, light := options.default_dark_theme_name, options.default_light_theme_name
	if options.catalog != nil {
		theme_collection_register_into(&options.catalog.collection, c.resolver)
		if dark == "" do dark = options.catalog.default_dark_theme_name
		if light == "" do light = options.catalog.default_light_theme_name
	}
	if dark == "" do dark = FALLBACK_DARK_THEME
	if light == "" do light = FALLBACK_LIGHT_THEME
	mode := options.default_mode
	if options.persistence.load != nil {
		if stored, ok := options.persistence.load(options.persistence.data); ok {
			mode = stored.mode
			if stored.dark_theme_name != "" do dark = stored.dark_theme_name
			if stored.light_theme_name != "" do light = stored.light_theme_name
		}
	}
	c.state = {
		dark_theme_name       = intern(c, dark),
		light_theme_name      = intern(c, light),
		mode                  = mode,
		resolved_color_scheme = resolve_color_scheme(c, mode),
	}
	if options.resolve_initial_now {
		// A failure is reported by resolve_active, which tries again.
		_, err := theme_resolver_resolve_theme_now(c.resolver, active_theme_name(c.state))
		base.error_destroy(err)
	}
	resolve_active(c)
	return c
}

theme_controller_destroy :: proc(c: ^Theme_Controller) {
	if c == nil do return
	for resolution in c.waiting do resolution.controller = nil
	base.emitter_destroy(&c.on_did_change)
	if c.owns_resolver do theme_resolver_destroy(c.resolver)
	for _, s in c.strings do delete(s, c.allocator)
	delete(c.strings)
	delete(c.waiting)
	free(c, c.allocator)
}

theme_controller_get_state :: proc(c: ^Theme_Controller) -> Theme_Controller_State {
	return c.state
}

theme_controller_set_color_mode :: proc(c: ^Theme_Controller, mode: Color_Mode) {
	if intended_state(c).mode == mode do return
	resolve_active(c, {mode = mode, resolved_color_scheme = resolve_color_scheme(c, mode)}, notify_pending = true, persist_on_success = true)
}

// Sets the theme of one color scheme. It does not change the mode, which decides which scheme is active.
theme_controller_set_theme_name_for_scheme :: proc(c: ^Theme_Controller, scheme: Color_Scheme, name: string) {
	intended := intended_state(c)
	if name == (intended.dark_theme_name if scheme == .Dark else intended.light_theme_name) do return
	owned := intern(c, name)
	if intended.resolved_color_scheme == scheme {
		patch: Selection_Patch
		if scheme == .Dark do patch.dark_theme_name = owned
		else do patch.light_theme_name = owned
		resolve_active(c, patch, notify_pending = true, persist_on_success = true)
		return
	}
	if scheme == .Dark do c.state.dark_theme_name = owned
	else do c.state.light_theme_name = owned
	c.state.resolution_error = nil
	persist(c)
	notify(c)
	preload_inactive_theme(c)
}

// The host calls this when the appearance of the operating system changes (NSApp.effectiveAppearance on macOS).
theme_controller_set_system_prefers_dark :: proc(c: ^Theme_Controller, prefers_dark: bool) {
	c.system_prefers_dark = prefers_dark
	intended := intended_state(c)
	if intended.mode != .System do return
	next := resolve_color_scheme(c, .System)
	if next != intended.resolved_color_scheme do resolve_active(c, {resolved_color_scheme = next}, notify_pending = true)
}

// ---------------------------------------------------------------------------------------------------------------------
// The JSON format of upstream's localStorage adapter

// {"darkThemeName":"...","lightThemeName":"...","mode":"system"}. Owned by the caller.
theme_selection_to_json :: proc(selection: Theme_Selection, allocator := context.allocator) -> string {
	mode: string
	switch selection.mode {
	case .System: mode = "system"
	case .Light: mode = "light"
	case .Dark: mode = "dark"
	}
	scratch := context.temp_allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == scratch)
	object := base.js_object_create(scratch)
	base.js_object_set(object, "darkThemeName", base.js_string(selection.dark_theme_name, scratch))
	base.js_object_set(object, "lightThemeName", base.js_string(selection.light_theme_name, scratch))
	base.js_object_set(object, "mode", base.js_string(mode, scratch))
	return base.js_value_stringify(object, allocator = allocator)
}

// Not ok for corrupt text or a missing mode. Missing names are "", which selects the controller's defaults; an unknown mode is
// System. The names are owned by the caller.
theme_selection_from_json :: proc(text: string, allocator := context.allocator) -> (selection: Theme_Selection, ok: bool) {
	errors: [dynamic]base.Json_Parse_Error
	defer delete(errors)
	value := base.json_parse_utf8(text, &errors)
	defer base.js_value_destroy(value)
	object := value.(^base.Js_Object) or_return
	if len(errors) > 0 do return
	mode := base.js_object_get(object, "mode").(string) or_return
	switch mode {
	case "light": selection.mode = .Light
	case "dark": selection.mode = .Dark
	}
	dark, _ := base.js_object_get(object, "darkThemeName").(string)
	light, _ := base.js_object_get(object, "lightThemeName").(string)
	selection.dark_theme_name = strings.clone(dark, allocator)
	selection.light_theme_name = strings.clone(light, allocator)
	return selection, true
}
