// Ported from vscode/src/vs/editor/browser/services/codeEditorService.ts and
// vscode/src/vs/editor/browser/services/abstractCodeEditorService.ts (MIT)
//
// Get it with platform.services_get(services, Code_Editor_Service). Diff editors are not ported, nor are their events.
package editor_browser

import "base:runtime"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

// `ITextResourceEditorInput`
Text_Resource_Editor_Input :: struct {
	resource: base.Uri,
	options:  ^platform.Text_Editor_Options, // may be nil
}

// Resolves to nil when it is not responsible for the input. The input is borrowed until the promise settles.
Code_Editor_Open_Handler :: struct {
	data: rawptr,
	open: proc(data: rawptr, input: Text_Resource_Editor_Input, source: ^Code_Editor, side_by_side, modal: bool) -> ^base.Promise(^Code_Editor),
}

Code_Editor_Service :: struct {
	theme:                                 ^platform.Theme_Service,
	on_will_create_code_editor:            base.Emitter(struct{}),
	on_code_editor_add:                    base.Emitter(^Code_Editor),
	on_code_editor_remove:                 base.Emitter(^Code_Editor),
	on_did_change_transient_model_property: base.Emitter(^ec.Text_Model),
	on_decoration_type_registered:         base.Emitter(string), // the key

	// Abstract upstream: whoever knows the editor layout sets it. nil: there is no active editor.
	active_data:                           rawptr,
	active_code_editor:                    proc(data: rawptr) -> ^Code_Editor,

	// The rest is private.
	code_editors:                          [dynamic]^Code_Editor,
	global_style_sheet:                    ^Decoration_Style_Sheet,
	editor_style_sheets:                   [dynamic]^Decoration_Style_Sheet, // of editors in a shadow tree
	decoration_option_providers:           base.Js_Map(string, ^Decoration_Option_Provider), // the provider owns the key
	model_properties:                      map[string]^base.Js_Object, // by uri; owns the keys
	transient_watchers:                    map[string]^Transient_Watcher, // by uri; the watcher owns the key
	open_handlers:                         [dynamic]Open_Handler_Entry, // asked in this order
	last_open_handler_id:                  u64,
	open_requests:                         [dynamic]^Open_Request,
	theming_participant:                   base.Disposable,
	services:                              ^platform.Services,
	features:                              base.Disposable_Store, // ec.get_editor_features()
	features_created:                      bool,
}

@(private = "file")
Open_Handler_Entry :: struct {
	id:      u64,
	handler: Code_Editor_Open_Handler,
}

@(private = "file")
Open_Request :: struct {
	service:             ^Code_Editor_Service, // nil once the service is gone
	handlers:            []Open_Handler_Entry, // when the request started
	next:                int,
	input:               Text_Resource_Editor_Input,
	source:              ^Code_Editor,
	side_by_side, modal: bool,
	result:              ^base.Promise(^Code_Editor),
}

// `ModelTransientSettingWatcher`
@(private = "file")
Transient_Watcher :: struct {
	service:         ^Code_Editor_Service,
	uri:             string,
	values:          ^base.Js_Object,
	on_will_dispose: base.Disposable,
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// Registers itself with the services. Free with code_editor_service_destroy, after all editors.
code_editor_service_create :: proc(services: ^platform.Services) -> ^Code_Editor_Service {
	s := new(Code_Editor_Service, heap())
	s.theme = services.theme
	s.services = services
	s.features.items.allocator = heap()
	s.code_editors.allocator = heap()
	s.editor_style_sheets.allocator = heap()
	s.model_properties.allocator = heap()
	s.transient_watchers.allocator = heap()
	s.open_handlers.allocator = heap()
	s.open_requests.allocator = heap()
	base.js_map_init(&s.decoration_option_providers, heap())
	s.theming_participant = register_code_editor_theming_participant()
	platform.services_set(services, s)
	return s
}

code_editor_service_destroy :: proc(services: ^platform.Services, s: ^Code_Editor_Service) {
	if s == nil do return
	if platform.services_get(services, Code_Editor_Service) == s do platform.services_set(services, (^Code_Editor_Service)(nil))
	base.store_destroy(&s.features) // first: the features use the services
	base.dispose(&s.theming_participant)
	for r in s.open_requests do r.service = nil
	delete(s.open_requests)
	delete(s.open_handlers)

	providers := base.js_map_values(&s.decoration_option_providers, context.temp_allocator)
	base.js_map_destroy(&s.decoration_option_providers)
	for p in providers do provider_destroy(p)
	if s.global_style_sheet != nil {
		ui.destroy_style_sheet(s.global_style_sheet.sheet)
		free(s.global_style_sheet, heap())
	}
	delete(s.editor_style_sheets) // the providers released them

	for _, w in s.transient_watchers do watcher_free(w)
	delete(s.transient_watchers)
	for uri, values in s.model_properties {
		delete(uri, heap())
		base.js_value_destroy(values, heap())
	}
	delete(s.model_properties)
	delete(s.code_editors)

	base.emitter_destroy(&s.on_will_create_code_editor)
	base.emitter_destroy(&s.on_code_editor_add)
	base.emitter_destroy(&s.on_code_editor_remove)
	base.emitter_destroy(&s.on_did_change_transient_model_property)
	base.emitter_destroy(&s.on_decoration_type_registered)
	free(s, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Editors

code_editor_service_will_create_code_editor :: proc(s: ^Code_Editor_Service) {
	if !s.features_created {
		s.features_created = true
		for feature in ec.get_editor_features() do base.store_add(&s.features, feature.create(s.services))
	}
	base.fire(&s.on_will_create_code_editor, struct{}{})
}

code_editor_service_add_code_editor :: proc(s: ^Code_Editor_Service, editor: ^Code_Editor) {
	append(&s.code_editors, editor)
	base.fire(&s.on_code_editor_add, editor)
}

code_editor_service_remove_code_editor :: proc(s: ^Code_Editor_Service, editor: ^Code_Editor) {
	for e, i in s.code_editors do if e == editor {
		ordered_remove(&s.code_editors, i)
		base.fire(&s.on_code_editor_remove, editor)
		return
	}
}

// Borrowed until an editor is created or destroyed.
code_editor_service_list_code_editors :: proc(s: ^Code_Editor_Service) -> []^Code_Editor {return s.code_editors[:]}

// The editor with focus in its text, or else in one of its widgets. nil = none.
code_editor_service_get_focused_code_editor :: proc(s: ^Code_Editor_Service) -> ^Code_Editor {
	editor_with_widget_focus: ^Code_Editor
	for editor in s.code_editors {
		if code_editor_has_text_focus(editor) do return editor
		if code_editor_has_widget_focus(editor) do editor_with_widget_focus = editor
	}
	return editor_with_widget_focus
}

code_editor_service_get_active_code_editor :: proc(s: ^Code_Editor_Service) -> ^Code_Editor {
	return s.active_code_editor(s.active_data) if s.active_code_editor != nil else nil
}

// Asks the handlers one after the other. The input is borrowed until the promise, which the caller releases, settles. Resolves to
// nil if no handler is responsible.
code_editor_service_open_code_editor :: proc(
	s: ^Code_Editor_Service,
	input: Text_Resource_Editor_Input,
	source: ^Code_Editor,
	side_by_side := false,
	modal := false,
) -> ^base.Promise(^Code_Editor) {
	r := new(Open_Request, heap())
	r^ = {service = s, input = input, source = source, side_by_side = side_by_side, modal = modal}
	r.handlers = make([]Open_Handler_Entry, len(s.open_handlers), heap())
	copy(r.handlers, s.open_handlers[:])
	r.result = base.promise_create(^Code_Editor)
	append(&s.open_requests, r)
	result := base.promise_retain(r.result)
	open_next(r)
	return result
}

@(private = "file")
open_next :: proc(r: ^Open_Request) {
	for r.service != nil && r.next < len(r.handlers) {
		entry := r.handlers[r.next]
		r.next += 1
		registered := false
		for h in r.service.open_handlers do if h.id == entry.id do registered = true
		if !registered do continue
		h := entry.handler
		p := h.open(h.data, r.input, r.source, r.side_by_side, r.modal)
		if p == nil do continue
		_ = base.promise_then(p, r, proc(data: rawptr, editor: ^Code_Editor, err: base.Error) {
			r := cast(^Open_Request)data
			switch {
			case err != nil: open_finish(r, nil, err)
			case editor != nil: open_finish(r, editor, nil)
			case: open_next(r)
			}
		})
		base.promise_release(p)
		return
	}
	open_finish(r, nil, base.cancellation_error() if r.service == nil else nil)
}

@(private = "file")
open_finish :: proc(r: ^Open_Request, editor: ^Code_Editor, err: base.Error) {
	if s := r.service; s != nil do for other, i in s.open_requests do if other == r {
		ordered_remove(&s.open_requests, i)
		break
	}
	if err != nil do base.promise_reject(r.result, err)
	else do base.promise_resolve(r.result, editor)
	base.promise_release(r.result)
	delete(r.handlers, heap())
	free(r, heap())
}

// The handler that was registered last is asked first.
code_editor_service_register_code_editor_open_handler :: proc(s: ^Code_Editor_Service, handler: Code_Editor_Open_Handler) -> base.Disposable {
	s.last_open_handler_id += 1
	inject_at(&s.open_handlers, 0, Open_Handler_Entry{s.last_open_handler_id, handler})
	return {s, s.last_open_handler_id, proc(data: rawptr, id: u64) {
		s := cast(^Code_Editor_Service)data
		for h, i in s.open_handlers do if h.id == id {
			ordered_remove(&s.open_handlers, i)
			return
		}
	}}
}

// ---------------------------------------------------------------------------------------------------------------------
// Properties of models

@(private = "file")
uri_key :: proc(uri: base.Uri) -> string {return base.uri_to_string(uri, false, context.temp_allocator)}

// Copies the value. The property stays when the model is closed.
code_editor_service_set_model_property :: proc(s: ^Code_Editor_Service, resource: base.Uri, key: string, value: base.Js_Value) {
	uri := uri_key(resource)
	values := s.model_properties[uri]
	if values == nil {
		values = base.js_object_create(heap())
		s.model_properties[strings.clone(uri, heap())] = values
	}
	base.js_object_set(values, key, base.js_value_clone(value, heap()))
}

// Borrowed until the property changes; nil if it is not set.
code_editor_service_get_model_property :: proc(s: ^Code_Editor_Service, resource: base.Uri, key: string) -> base.Js_Value {
	values := s.model_properties[uri_key(resource)]
	return base.js_object_get(values, key) if values != nil else nil
}

// Copies the value. The property goes away with the model.
code_editor_service_set_transient_model_property :: proc(s: ^Code_Editor_Service, model: ^ec.Text_Model, key: string, value: base.Js_Value) {
	uri := uri_key(model.uri)
	w := s.transient_watchers[uri]
	if w == nil {
		w = new(Transient_Watcher, heap())
		w^ = {service = s, uri = strings.clone(uri, heap()), values = base.js_object_create(heap())}
		w.on_will_dispose = base.subscribe(&model.on_will_dispose, w, proc(data: rawptr, _: struct{}) {
			w := cast(^Transient_Watcher)data
			delete_key(&w.service.transient_watchers, w.uri)
			watcher_free(w)
		})
		s.transient_watchers[w.uri] = w
	}
	if base.js_value_equals(base.js_object_get(w.values, key), value) do return
	base.js_object_set(w.values, key, base.js_value_clone(value, heap()))
	base.fire(&s.on_did_change_transient_model_property, model)
}

@(private = "file")
watcher_free :: proc(w: ^Transient_Watcher) {
	base.dispose(&w.on_will_dispose)
	delete(w.uri, heap())
	base.js_value_destroy(w.values, heap())
	free(w, heap())
}

// Borrowed until the property changes; nil if it is not set.
code_editor_service_get_transient_model_property :: proc(s: ^Code_Editor_Service, model: ^ec.Text_Model, key: string) -> base.Js_Value {
	w := s.transient_watchers[uri_key(model.uri)]
	return base.js_object_get(w.values, key) if w != nil else nil
}

// Borrowed; nil if there are none. Iterate over `props`.
code_editor_service_get_transient_model_properties :: proc(s: ^Code_Editor_Service, model: ^ec.Text_Model) -> ^base.Js_Object {
	w := s.transient_watchers[uri_key(model.uri)]
	return w.values if w != nil else nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Decoration types

// `GlobalStyleSheet` and `RefCountedStyleSheet`
@(private = "file")
Decoration_Style_Sheet :: struct {
	sheet:     ^dom.Sheet,
	editor:    ^Code_Editor, // nil: the global one, which is not counted
	ref_count: int,
}

// `DecorationTypeOptionsProvider` and `DecorationSubTypeOptionsProvider`
@(private = "file")
Decoration_Option_Provider :: struct {
	service:         ^Code_Editor_Service,
	ref_count:       int,
	key:             string,
	parent_type_key: string, // "" = none
	style_sheet:     ^Decoration_Style_Sheet,
	render_options:  ec.Decoration_Render_Options, // a copy
	rules:           [dynamic]^Decoration_Css_Rules,
	options:         ec.Model_Decoration_Options, // its strings and pointers live as long as the provider
	shared:          ^ec.Model_Decoration_Options, // `options` in the form that models share; made on demand
	arena:           runtime.Arena,
}

@(private = "file")
get_or_create_style_sheet :: proc(s: ^Code_Editor_Service, editor: ^Code_Editor) -> ^Decoration_Style_Sheet {
	if editor == nil || ui.get_shadow_root(code_editor_get_container_dom_node(editor)) == nil {
		if s.global_style_sheet == nil {
			s.global_style_sheet = new(Decoration_Style_Sheet, heap())
			s.global_style_sheet.sheet = ui.create_style_sheet()
		}
		return s.global_style_sheet
	}
	for sheet in s.editor_style_sheets do if sheet.editor == editor do return sheet
	sheet := new(Decoration_Style_Sheet, heap())
	sheet^ = {sheet = ui.create_style_sheet(code_editor_get_container_dom_node(editor)), editor = editor}
	append(&s.editor_style_sheets, sheet)
	return sheet
}

@(private = "file")
style_sheet_unref :: proc(s: ^Code_Editor_Service, sheet: ^Decoration_Style_Sheet) {
	if sheet.editor == nil do return
	sheet.ref_count -= 1
	if sheet.ref_count > 0 do return
	for other, i in s.editor_style_sheets do if other == sheet {
		ordered_remove(&s.editor_style_sheets, i)
		break
	}
	ui.destroy_style_sheet(sheet.sheet)
	free(sheet, heap())
}

// Counts the registrations of a key; only the first one's options are used, and copied. Undo it with
// code_editor_service_remove_decoration_type. `editor` matters only for editors in a shadow tree.
code_editor_service_acquire_decoration_type :: proc(
	s: ^Code_Editor_Service,
	description, key: string,
	options: ec.Decoration_Render_Options,
	parent_type_key := "",
	editor: ^Code_Editor = nil,
) {
	provider := base.js_map_get(&s.decoration_option_providers, key) or_else nil
	if provider == nil {
		provider = provider_create(s, description, key, options, parent_type_key, get_or_create_style_sheet(s, editor))
		base.js_map_set(&s.decoration_option_providers, provider.key, provider)
		base.fire(&s.on_decoration_type_registered, provider.key)
	}
	provider.ref_count += 1
}

// The same, but undone by disposing the result.
code_editor_service_register_decoration_type :: proc(
	s: ^Code_Editor_Service,
	description, key: string,
	options: ec.Decoration_Render_Options,
	parent_type_key := "",
	editor: ^Code_Editor = nil,
) -> base.Disposable {
	code_editor_service_acquire_decoration_type(s, description, key, options, parent_type_key, editor)
	Registration :: struct {
		service: ^Code_Editor_Service,
		key:     string,
	}
	r := new(Registration, heap())
	r^ = {s, strings.clone(key, heap())}
	return base.to_disposable(r, proc(data: rawptr) {
		r := cast(^Registration)data
		code_editor_service_remove_decoration_type(r.service, r.key)
		delete(r.key, heap())
		free(r, heap())
	})
}

// The keys are borrowed, the slice belongs to the caller.
code_editor_service_list_decoration_types :: proc(s: ^Code_Editor_Service, allocator := context.allocator) -> []string {
	return base.js_map_keys(&s.decoration_option_providers, allocator)
}

code_editor_service_remove_decoration_type :: proc(s: ^Code_Editor_Service, key: string) {
	provider := base.js_map_get(&s.decoration_option_providers, key) or_else nil
	if provider == nil do return
	provider.ref_count -= 1
	if provider.ref_count > 0 do return
	base.js_map_delete(&s.decoration_option_providers, key)
	editors := make([]^Code_Editor, len(s.code_editors), context.temp_allocator)
	copy(editors, s.code_editors[:])
	for editor in editors do code_editor_remove_decorations_by_type(editor, provider.key)
	provider_destroy(provider)
}

// A copy that the caller may change; what it points to is borrowed until the type is removed.
code_editor_service_resolve_decoration_options :: proc(s: ^Code_Editor_Service, decoration_type_key: string) -> ec.Model_Decoration_Options {
	provider := base.js_map_get(&s.decoration_option_providers, decoration_type_key) or_else nil
	assert(provider != nil, "Unknown decoration type key")
	if provider.parent_type_key == "" do return provider.options
	options := code_editor_service_resolve_decoration_options(s, provider.parent_type_key)
	options.before_content_class_name = provider.options.before_content_class_name
	options.after_content_class_name = provider.options.after_content_class_name
	return options
}

// The same options for many decorations, without a copy for each. Borrowed until the type is removed; models keep a reference.
code_editor_service_get_shared_decoration_options :: proc(s: ^Code_Editor_Service, decoration_type_key: string) -> ^ec.Model_Decoration_Options {
	provider := base.js_map_get(&s.decoration_option_providers, decoration_type_key) or_else nil
	assert(provider != nil, "Unknown decoration type key")
	if provider.shared == nil {
		provider.shared = ec.model_decoration_options_create_dynamic(code_editor_service_resolve_decoration_options(s, decoration_type_key))
	}
	return provider.shared
}

// The sheet with the rules of the type; nil if there is no such type. Borrowed.
code_editor_service_resolve_decoration_css_rules :: proc(s: ^Code_Editor_Service, decoration_type_key: string) -> ^dom.Sheet {
	provider := base.js_map_get(&s.decoration_option_providers, decoration_type_key) or_else nil
	return provider.style_sheet.sheet if provider != nil else nil
}

@(private = "file")
provider_create :: proc(
	s: ^Code_Editor_Service,
	description, key: string,
	options: ec.Decoration_Render_Options,
	parent_type_key: string,
	style_sheet: ^Decoration_Style_Sheet,
) -> ^Decoration_Option_Provider {
	p := new(Decoration_Option_Provider, heap())
	p.arena.backing_allocator = heap()
	p.rules.allocator = heap()
	arena := runtime.arena_allocator(&p.arena)
	p.service = s
	p.key = strings.clone(key, arena)
	p.parent_type_key = strings.clone(parent_type_key, arena)
	p.style_sheet = style_sheet
	style_sheet.ref_count += 1
	p.render_options = clone_render_options(options, arena)
	o := &p.options

	if parent_type_key != "" {
		o.before_content_class_name = add_rules(p, .Before_Content_Class_Name).class_name
		o.after_content_class_name = add_rules(p, .After_Content_Class_Name).class_name
		return p
	}

	class_name_of :: proc(p: ^Decoration_Option_Provider, type: Decoration_Css_Rule_Type) -> string {
		rules := add_rules(p, type)
		return rules.class_name if rules.has_content else ""
	}
	injected_text_of :: proc(p: ^Decoration_Option_Provider, content: ^ec.Content_Decoration_Render_Options, type: Decoration_Css_Rule_Type) -> ^ec.Injected_Text_Options {
		if content == nil do return nil
		text := content.content_text.? or_else ""
		if text == "" do return nil
		arena := runtime.arena_allocator(&p.arena)
		rules := add_rules(p, type)
		injected := new(ec.Injected_Text_Options, arena)
		injected.content = base.string_to_utf16(text, arena)
		if rules.has_content do injected.inline_class_name = rules.class_name
		injected.inline_class_name_affects_letter_spacing = rules.has_content && rules.has_letter_spacing || content.affects_letter_spacing
		return injected
	}

	r := &p.render_options
	o.description = strings.clone(description, arena)
	o.class_name = class_name_of(p, .Class_Name)
	inline_rules := add_rules(p, .Inline_Class_Name)
	if inline_rules.has_content {
		o.inline_class_name = inline_rules.class_name
		o.inline_class_name_affects_letter_spacing = inline_rules.has_letter_spacing
	}
	o.before_content_class_name = class_name_of(p, .Before_Content_Class_Name)
	o.after_content_class_name = class_name_of(p, .After_Content_Class_Name)
	o.before = injected_text_of(p, r.before_injected_text, .Before_Injected_Text_Class_Name)
	o.after = injected_text_of(p, r.after_injected_text, .After_Injected_Text_Class_Name)
	o.glyph_margin_class_name = class_name_of(p, .Glyph_Margin_Class_Name)

	o.is_whole_line = r.is_whole_line
	o.line_height = r.line_height
	o.font_family = r.font_family
	o.font_size = r.font_size
	o.font_weight = r.font_weight
	o.font_style = r.font_style
	o.stickiness = r.range_behavior

	light, dark := r.overview_ruler_color, r.overview_ruler_color
	if r.light != nil && r.light.overview_ruler_color != nil do light = r.light.overview_ruler_color
	if r.dark != nil && r.dark.overview_ruler_color != nil do dark = r.dark.overview_ruler_color
	if light != nil || dark != nil {
		ruler := new(ec.Model_Decoration_Overview_Ruler_Options, arena)
		ruler.color = light if light != nil else dark
		ruler.dark_color = dark if dark != nil else light
		ruler.position = r.overview_ruler_lane if r.overview_ruler_lane != ec.Overview_Ruler_Lane(0) else .Center
		o.overview_ruler = ruler
	}
	return p
}

@(private = "file")
provider_destroy :: proc(p: ^Decoration_Option_Provider) {
	for rules in p.rules {
		if rules.has_content do remove_css(rules)
		base.dispose(&rules.theme_listener)
		free(rules, heap())
	}
	delete(p.rules)
	ec.model_decoration_options_release(p.shared)
	style_sheet_unref(p.service, p.style_sheet)
	runtime.arena_destroy(&p.arena)
	free(p, heap())
}

@(private = "file")
clone_color :: proc(color: ec.Decoration_Color, allocator: runtime.Allocator) -> ec.Decoration_Color {
	switch c in color {
	case string: return strings.clone(c, allocator)
	case base.Theme_Color:
		copy := c
		copy.id = strings.clone(c.id, allocator)
		return copy
	}
	return nil
}

@(private = "file")
clone_content_options :: proc(options: ^ec.Content_Decoration_Render_Options, allocator: runtime.Allocator) -> ^ec.Content_Decoration_Render_Options {
	if options == nil do return nil
	o := new_clone(options^, allocator)
	if text, ok := o.content_text.?; ok do o.content_text = strings.clone(text, allocator)
	if uri, ok := o.content_icon_path.?; ok do o.content_icon_path = base.uri_clone(uri, allocator)
	for field in ([?]^string {
			&o.border, &o.border_radius, &o.font_style, &o.font_weight, &o.font_size, &o.font_family, &o.text_decoration, &o.opacity,
			&o.vertical_align, &o.margin, &o.padding, &o.width, &o.height,
		}) {
		field^ = strings.clone(field^, allocator)
	}
	for field in ([?]^ec.Decoration_Color{&o.border_color, &o.color, &o.background_color}) do field^ = clone_color(field^, allocator)
	return o
}

@(private = "file")
clone_theme_options :: proc(options: ec.Theme_Decoration_Render_Options, allocator: runtime.Allocator) -> ec.Theme_Decoration_Render_Options {
	o := options
	for field in ([?]^string {
			&o.outline, &o.outline_style, &o.outline_width, &o.border, &o.border_radius, &o.border_spacing, &o.border_style,
			&o.border_width, &o.font_style, &o.font_weight, &o.font_family, &o.font_size, &o.text_decoration, &o.cursor, &o.opacity,
			&o.letter_spacing, &o.gutter_icon_size,
		}) {
		field^ = strings.clone(field^, allocator)
	}
	for field in ([?]^ec.Decoration_Color{&o.background_color, &o.outline_color, &o.border_color, &o.color, &o.overview_ruler_color}) {
		field^ = clone_color(field^, allocator)
	}
	if uri, ok := o.gutter_icon_path.?; ok do o.gutter_icon_path = base.uri_clone(uri, allocator)
	for field in ([?]^^ec.Content_Decoration_Render_Options{&o.before, &o.after, &o.before_injected_text, &o.after_injected_text}) {
		field^ = clone_content_options(field^, allocator)
	}
	return o
}

@(private = "file")
clone_render_options :: proc(options: ec.Decoration_Render_Options, allocator: runtime.Allocator) -> ec.Decoration_Render_Options {
	o := options
	o.theme = clone_theme_options(options.theme, allocator)
	if o.light != nil do o.light = new_clone(clone_theme_options(o.light^, allocator), allocator)
	if o.dark != nil do o.dark = new_clone(clone_theme_options(o.dark^, allocator), allocator)
	return o
}

// ---------------------------------------------------------------------------------------------------------------------
// CSS of decoration types

@(private = "file")
Decoration_Css_Rule_Type :: enum u8 {
	Class_Name                       = 0,
	Inline_Class_Name                = 1,
	Glyph_Margin_Class_Name          = 2,
	Before_Content_Class_Name        = 3,
	After_Content_Class_Name         = 4,
	Before_Injected_Text_Class_Name  = 5,
	After_Injected_Text_Class_Name   = 6,
}

@(private = "file")
Decoration_Css_Rules :: struct {
	provider:            ^Decoration_Option_Provider,
	type:                Decoration_Css_Rule_Type,
	class_name:          string, // in the provider's arena, like the selector
	un_themed_selector:  string,
	has_content:         bool,
	has_letter_spacing:  bool,
	uses_theme_colors:   bool,
	theme_listener:      base.Disposable,
}

@(private = "file")
css_class_name_of :: proc(key: string, type: Decoration_Css_Rule_Type) -> string {
	suffix := [1]u8{'0' + u8(type)}
	return strings.concatenate({"ced-", key, "-", string(suffix[:])}, context.temp_allocator)
}

@(private = "file")
add_rules :: proc(p: ^Decoration_Option_Provider, type: Decoration_Css_Rule_Type) -> ^Decoration_Css_Rules {
	arena := runtime.arena_allocator(&p.arena)
	r := new(Decoration_Css_Rules, heap())
	append(&p.rules, r)
	r.provider = p
	r.type = type

	own := css_class_name_of(p.key, type)
	pseudo := ""
	#partial switch type {
	case .Before_Content_Class_Name: pseudo = "::before"
	case .After_Content_Class_Name: pseudo = "::after"
	}
	if p.parent_type_key != "" {
		parent := css_class_name_of(p.parent_type_key, type)
		r.class_name = strings.concatenate({own, " ", parent}, arena)
		r.un_themed_selector = strings.concatenate({".monaco-editor .", own, ".", parent, pseudo}, arena)
	} else {
		r.class_name = strings.clone(own, arena)
		r.un_themed_selector = strings.concatenate({".monaco-editor .", own, pseudo}, arena)
	}

	build_css(r)
	if r.uses_theme_colors {
		r.theme_listener = base.subscribe(&p.service.theme.on_did_color_theme_change, r, proc(data: rawptr, _: ^platform.Color_Theme) {
			r := cast(^Decoration_Css_Rules)data
			remove_css(r)
			build_css(r)
		})
	}
	return r
}

@(private = "file")
remove_css :: proc(r: ^Decoration_Css_Rules) {
	ui.remove_css_rules_containing_selector(r.un_themed_selector, r.provider.style_sheet.sheet)
}

@(private = "file")
build_css :: proc(r: ^Decoration_Css_Rules) {
	o := &r.provider.render_options
	unthemed := css_text_for(r, &o.theme)
	light := css_text_for(r, o.light)
	dark := css_text_for(r, o.dark)
	sheet := r.provider.style_sheet.sheet
	selector := r.un_themed_selector
	if unthemed != "" do ui.create_css_rule(selector, unthemed, sheet)
	if light != "" do ui.create_css_rule(strings.concatenate({".vs", selector, ", .hc-light", selector}, context.temp_allocator), light, sheet)
	if dark != "" do ui.create_css_rule(strings.concatenate({".vs-dark", selector, ", .hc-black", selector}, context.temp_allocator), dark, sheet)
	r.has_content = unthemed != "" || light != "" || dark != ""
}

@(private = "file")
css_text_for :: proc(r: ^Decoration_Css_Rules, opts: ^ec.Theme_Decoration_Render_Options) -> string {
	if opts == nil do return ""
	b := strings.builder_make(context.temp_allocator)
	switch r.type {
	case .Class_Name:
		collect(r, &b, "background-color", opts.background_color)
		collect(r, &b, "outline", opts.outline)
		collect(r, &b, "outline-color", opts.outline_color)
		collect(r, &b, "outline-style", opts.outline_style)
		collect(r, &b, "outline-width", opts.outline_width)
		has_border := collect(r, &b, "border", opts.border)
		has_border |= collect(r, &b, "border-color", opts.border_color)
		has_border |= collect(r, &b, "border-radius", opts.border_radius)
		has_border |= collect(r, &b, "border-spacing", opts.border_spacing)
		has_border |= collect(r, &b, "border-style", opts.border_style)
		has_border |= collect(r, &b, "border-width", opts.border_width)
		if has_border do strings.write_string(&b, "box-sizing: border-box;")
	case .Inline_Class_Name:
		collect(r, &b, "font-style", opts.font_style)
		collect(r, &b, "font-weight", opts.font_weight)
		collect(r, &b, "font-family", opts.font_family)
		collect(r, &b, "font-size", opts.font_size)
		collect(r, &b, "text-decoration", opts.text_decoration)
		collect(r, &b, "cursor", opts.cursor)
		collect(r, &b, "color", opts.color)
		collect(r, &b, "opacity", opts.opacity)
		collect(r, &b, "letter-spacing", opts.letter_spacing)
		if opts.letter_spacing != "" do r.has_letter_spacing = true
	case .Glyph_Margin_Class_Name:
		if icon, ok := opts.gutter_icon_path.?; ok {
			strings.write_string(&b, "background:")
			strings.write_string(&b, ui.as_css_url(icon, context.temp_allocator))
			strings.write_string(&b, " center center no-repeat;")
			collect(r, &b, "background-size", opts.gutter_icon_size)
		}
	case .Before_Content_Class_Name: content_css_text(r, &b, opts.before)
	case .After_Content_Class_Name: content_css_text(r, &b, opts.after)
	case .Before_Injected_Text_Class_Name: content_css_text(r, &b, opts.before_injected_text)
	case .After_Injected_Text_Class_Name: content_css_text(r, &b, opts.after_injected_text)
	}
	return strings.to_string(b)
}

@(private = "file")
content_css_text :: proc(r: ^Decoration_Css_Rules, b: ^strings.Builder, opts: ^ec.Content_Decoration_Render_Options) {
	if opts == nil do return
	has_border := collect(r, b, "border", opts.border)
	has_border |= collect(r, b, "border-color", opts.border_color)
	has_border |= collect(r, b, "border-radius", opts.border_radius)
	if has_border do strings.write_string(b, "box-sizing: border-box;")
	if icon, ok := opts.content_icon_path.?; ok {
		strings.write_string(b, "content:")
		strings.write_string(b, ui.as_css_url(icon, context.temp_allocator))
		strings.write_byte(b, ';')
	}
	if text, ok := opts.content_text.?; ok {
		strings.write_string(b, "content:'")
		for c in transmute([]u8)text {
			if c == '\n' || c == '\r' do break // only take first line
			if c == '\'' || c == '\\' do strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		}
		strings.write_string(b, "';")
	}
	collect(r, b, "vertical-align", opts.vertical_align)
	collect(r, b, "font-style", opts.font_style)
	collect(r, b, "font-weight", opts.font_weight)
	collect(r, b, "font-size", opts.font_size)
	collect(r, b, "font-family", opts.font_family)
	collect(r, b, "text-decoration", opts.text_decoration)
	collect(r, b, "color", opts.color)
	collect(r, b, "opacity", opts.opacity)
	collect(r, b, "background-color", opts.background_color)
	collect(r, b, "margin", opts.margin)
	collect(r, b, "padding", opts.padding)
	has_size := collect(r, b, "width", opts.width)
	has_size |= collect(r, b, "height", opts.height)
	if has_size do strings.write_string(b, "display:inline-block;")
}

// Writes one declaration, if there is a value.
@(private = "file")
collect :: proc(r: ^Decoration_Css_Rules, b: ^strings.Builder, property: string, value: ec.Decoration_Color) -> bool {
	text: string
	switch v in value {
	case string: text = v
	case base.Theme_Color:
		r.uses_theme_colors = true
		color, ok := platform.theme_service_get_color(r.provider.service.theme, v.id).?
		text = base.color_to_string(color, context.temp_allocator) if ok else "transparent"
	}
	if text == "" do return false
	strings.write_string(b, property)
	strings.write_byte(b, ':')
	strings.write_string(b, text)
	strings.write_string(b, " !important;" if property == "color" else ";")
	return true
}
