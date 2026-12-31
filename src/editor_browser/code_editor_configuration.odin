// Ported from vscode/src/vs/editor/browser/config/editorConfiguration.ts (MIT)
//
// Dropped: editorViewBackgrounds and the availability of GPU acceleration, which only concern the GPU renderer.
package editor_browser

import "base:runtime"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

// `IEditorConstructionOptions`. The values are borrowed: the editor copies them.
Editor_Construction_Options :: struct {
	using options:             ec.Editor_Options,
	// The initial editor dimension (to avoid measuring the container).
	dimension:                 Maybe(ec.Dimension),
	// Place overflow widgets inside an external DOM node. nil: an internal one.
	overflow_widgets_dom_node: ^dom.Element,
}

@(private = "file")
Option_Generation :: struct {
	options: ec.Computed_Editor_Options,
	arena:   runtime.Arena, // what the computation allocates
}

// The `EditorConfiguration` of upstream: options from settings, the size of the container, fonts and other surroundings.
Code_Editor_Configuration :: struct {
	using configuration:                ec.Editor_Configuration, // `options` is part of `current`
	accessibility:                      ^platform.Accessibility_Service, // may be nil
	doc:                                ^dom.Document,
	container_observer:                 Element_Size_Observer,
	is_dominated_by_long_lines:         bool,
	view_line_count:                    int,
	line_numbers_digit_count:           int,
	reserved_height:                    int,
	glyph_margin_decoration_lane_count: int,
	compute_options_memory:             ec.Compute_Options_Memory,
	raw_options:                        ec.Editor_Options, // merged with all calls to update_options; owned
	validated_options:                  ec.Computed_Editor_Options,
	validated_arena:                    runtime.Arena, // of all validated options so far, as others borrow strings while these stay equal
	current:                            ^Option_Generation,
	retired:                            [dynamic]^Option_Generation, // freed when nobody is being notified any more
	firing:                             int,
	store:                              base.Disposable_Store,
	allocator:                          runtime.Allocator,
}

// `container` may be nil. Free with code_editor_configuration_destroy.
code_editor_configuration_create :: proc(
	is_simple_widget: bool,
	context_menu_id: platform.Menu_Id,
	options: ^Editor_Construction_Options,
	container: ^dom.Element,
	accessibility: ^platform.Accessibility_Service,
) -> ^Code_Editor_Configuration {
	allocator := runtime.heap_allocator()
	c := new(Code_Editor_Configuration, allocator)
	c.allocator = allocator
	c.store.items.allocator = allocator
	c.retired.allocator = allocator
	c.validated_arena.backing_allocator = allocator
	c.is_simple_widget = is_simple_widget
	c.context_menu_id = string(context_menu_id)
	c.accessibility = accessibility
	c.doc = container != nil ? container.doc : ui.get_main_document()
	c.view_line_count = 1
	c.line_numbers_digit_count = 1
	c.glyph_margin_decoration_lane_count = 1
	element_size_observer_init(&c.container_observer, container, options.dimension)

	c.raw_options = clone_and_migrate(&options.options, allocator)
	c.validated_options = ec.editor_options_validate(&c.raw_options, runtime.arena_allocator(&c.validated_arena))
	c.current = compute_options(c)

	c.configuration.data = c
	c.configuration.options = &c.current.options
	c.get_raw_options = proc(data: rawptr) -> ^ec.Editor_Options {return &(cast(^Code_Editor_Configuration)data).raw_options}
	c.update_options = update_options
	c.observe_container = proc(data: rawptr, dimension: Maybe(ec.Dimension)) {
		element_size_observer_observe(&(cast(^Code_Editor_Configuration)data).container_observer, dimension)
	}
	c.set_is_dominated_by_long_lines = proc(data: rawptr, is_dominated_by_long_lines: bool) {
		self := cast(^Code_Editor_Configuration)data
		if self.is_dominated_by_long_lines == is_dominated_by_long_lines do return
		self.is_dominated_by_long_lines = is_dominated_by_long_lines
		recompute_options(self)
	}
	c.set_model_line_count = proc(data: rawptr, model_line_count: int) {
		self := cast(^Code_Editor_Configuration)data
		count := digit_count(model_line_count)
		if self.line_numbers_digit_count == count do return
		self.line_numbers_digit_count = count
		recompute_options(self)
	}
	c.set_view_line_count = proc(data: rawptr, view_line_count: int) {
		self := cast(^Code_Editor_Configuration)data
		if self.view_line_count == view_line_count do return
		self.view_line_count = view_line_count
		recompute_options(self)
	}
	c.set_reserved_height = proc(data: rawptr, reserved_height: int) {
		self := cast(^Code_Editor_Configuration)data
		if self.reserved_height == reserved_height do return
		self.reserved_height = reserved_height
		recompute_options(self)
	}
	c.set_glyph_margin_decoration_lane_count = proc(data: rawptr, decoration_lane_count: int) {
		self := cast(^Code_Editor_Configuration)data
		if self.glyph_margin_decoration_lane_count == decoration_lane_count do return
		self.glyph_margin_decoration_lane_count = decoration_lane_count
		recompute_options(self)
	}

	if c.configuration.options.automatic_layout do element_size_observer_start_observing(&c.container_observer)

	base.store_add(&c.store, base.subscribe(&ec.editor_zoom_on_did_change_zoom_level, c, proc(data: rawptr, _: f64) {recompute_options(cast(^Code_Editor_Configuration)data)}))
	base.store_add(&c.store, base.subscribe(&tab_focus_on_did_change, c, proc(data: rawptr, _: bool) {recompute_options(cast(^Code_Editor_Configuration)data)}))
	base.store_add(&c.store, base.subscribe(&c.container_observer.on_did_change, c, on_change))
	base.store_add(&c.store, base.subscribe(&font_measurements_on_did_change, c, on_change))
	base.store_add(&c.store, base.subscribe(&ui.pixel_ratio_get_instance(c.doc).on_did_change, c, proc(data: rawptr, _: f64) {recompute_options(cast(^Code_Editor_Configuration)data)}))
	if accessibility != nil do base.store_add(&c.store, base.subscribe(&accessibility.on_did_change_screen_reader_optimized, c, on_change))
	base.store_add(&c.store, base.subscribe(&ec.input_mode_on_did_change, c, proc(data: rawptr, _: ec.Input_Mode) {recompute_options(cast(^Code_Editor_Configuration)data)}))
	return c
}

code_editor_configuration_destroy :: proc(c: ^Code_Editor_Configuration) {
	base.store_destroy(&c.store)
	element_size_observer_destroy(&c.container_observer)
	base.emitter_destroy(&c.on_did_change_fast)
	base.emitter_destroy(&c.on_did_change)
	for value in c.raw_options.values do base.js_value_destroy(value, c.allocator)
	runtime.arena_destroy(&c.validated_arena)
	generation_free(c.current, c.allocator)
	for g in c.retired do generation_free(g, c.allocator)
	delete(c.retired)
	free(c, c.allocator)
}

@(private = "file")
generation_free :: proc(g: ^Option_Generation, allocator: runtime.Allocator) {
	runtime.arena_destroy(&g.arena)
	free(g, allocator)
}

@(private = "file")
on_change :: proc(data: rawptr, _: struct{}) {recompute_options(cast(^Code_Editor_Configuration)data)}

@(private = "file")
recompute_options :: proc(c: ^Code_Editor_Configuration) {
	new_options := compute_options(c)
	event, any_changed := ec.editor_options_compare(&c.current.options, &new_options.options)
	if !any_changed {
		generation_free(new_options, c.allocator) // nothing changed!
		return
	}
	append(&c.retired, c.current)
	c.current = new_options
	c.configuration.options = &new_options.options

	c.firing += 1
	base.fire(&c.on_did_change_fast, event)
	base.fire(&c.on_did_change, event)
	c.firing -= 1
	if c.firing > 0 do return
	for g in c.retired do generation_free(g, c.allocator)
	clear(&c.retired)
}

@(private = "file")
compute_options :: proc(c: ^Code_Editor_Configuration) -> ^Option_Generation {
	g := new(Option_Generation, c.allocator)
	g.arena.backing_allocator = c.allocator
	arena := runtime.arena_allocator(&g.arena)
	pixel_ratio := ui.pixel_ratio_get_instance(c.doc).value
	bare_font_info := ec.create_bare_font_info_from_validated_settings(&c.validated_options, pixel_ratio, c.is_simple_widget, context.temp_allocator)
	env := ec.Environmental_Options {
		memory                             = &c.compute_options_memory,
		outer_width                        = c.container_observer.width,
		outer_height                       = c.container_observer.height - f64(c.reserved_height),
		font_info                          = font_measurements_read_font_info(c.doc, bare_font_info),
		extra_editor_class_name            = EXTRA_EDITOR_CLASS_NAME,
		is_dominated_by_long_lines         = c.is_dominated_by_long_lines,
		view_line_count                    = c.view_line_count,
		line_numbers_digit_count           = c.line_numbers_digit_count,
		empty_selection_clipboard          = true,
		pixel_ratio                        = pixel_ratio,
		tab_focus_mode                     = c.validated_options.tab_focus_mode || tab_focus_get_mode(),
		input_mode                         = ec.Input_Mode_Kind(ec.input_mode_get()),
		accessibility_support              = read_accessibility_support(c),
		glyph_margin_decoration_lane_count = c.glyph_margin_decoration_lane_count,
		edit_context_supported             = true,
	}
	g.options = ec.editor_options_compute(&c.validated_options, &env, arena)
	return g
}

@(private = "file")
read_accessibility_support :: proc(c: ^Code_Editor_Configuration) -> platform.Accessibility_Support {
	a := c.accessibility
	if a == nil do return .Unknown
	if a.is_screen_reader_optimized(a.data) do return .Enabled
	// A screen reader can be detected while `editor.accessibilitySupport` is `off`.
	// Report it as disabled so editors that leave the option on `auto` honor that setting.
	support := a.get_accessibility_support(a.data)
	return support == .Enabled ? .Disabled : support
}

@(private = "file")
update_options :: proc(data: rawptr, new_options: ^ec.Editor_Options) {
	c := cast(^Code_Editor_Configuration)data
	options := clone_and_migrate(new_options, context.temp_allocator)
	if !ec.editor_options_apply_update(&c.raw_options, &options, c.allocator) do return
	c.validated_options = ec.editor_options_validate(&c.raw_options, runtime.arena_allocator(&c.validated_arena))
	recompute_options(c)
}

@(private = "file")
clone_and_migrate :: proc(options: ^ec.Editor_Options, allocator: runtime.Allocator) -> ec.Editor_Options {
	result := options^
	for &value in result.values do value = base.js_value_clone(value, allocator)
	migrate_options(&result, allocator)
	return result
}

@(private = "file")
digit_count :: proc(n: int) -> int {
	r := 0
	for rest := n; rest > 0; rest /= 10 do r += 1
	return max(r, 1)
}

// The text system is that of WebKit on macOS, so the classes are too.
@(private = "file")
EXTRA_EDITOR_CLASS_NAME :: "no-minimap-shadow enable-user-select mac " when base.IS_MACINTOSH else "no-user-select "
