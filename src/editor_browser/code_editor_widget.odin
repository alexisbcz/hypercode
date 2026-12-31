// Ported from vscode/src/vs/editor/browser/widget/codeEditor/codeEditorWidget.ts (MIT)
//
// One concrete type for `ICodeEditor`, `IActiveCodeEditor`, `CodeEditorWidget` and, with a parent, `EmbeddedCodeEditorWidget`.
// Events are `base.subscribe(&editor.on_did_…)`. Their content is borrowed for the duration of the call.
//
// Lifetimes: listeners may show another model or destroy the editor; what is still running then goes away a little later.
// Do not destroy a *model* inside an event of an editor that shows it; postpone it with base.queue_microtask.
//
// Services beside those of platform.Services, found with services_get: Code_Editor_Service, ec.Model_Service and
// ec.Language_Features_Service.
//
// Dropped: telemetry data, editorViewBackgrounds (GPU renderer) and the overload of setModel for diff editors.
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

Context_Key_Value :: struct {
	key:   string,
	value: base.Js_Value,
}

Code_Editor_Widget_Options :: struct {
	is_simple_widget:   bool, // not a real code editor
	// Contributions to instantiate. nil: all registered ones; get_some_editor_contributions picks from them.
	contributions:      Maybe([]Editor_Contribution_Description),
	context_menu_id:    platform.Menu_Id, // "": MENU_SIMPLE_EDITOR_CONTEXT or MENU_EDITOR_CONTEXT
	context_key_values: []Context_Key_Value, // extra keys in the scope of the editor
	context_keys:       ^platform.Context_Key_Service, // the scope around the editor; nil: the root
}

// `ModelData`
@(private = "file")
Model_Data :: struct {
	editor:            ^Code_Editor,
	model:             ^ec.Text_Model,
	view_model:        ^ec.View_Model,
	view:              ^View,
	listeners:         base.Disposable_Store,
	attached_view:     ec.Attached_View,
	monospace_factory: ^ec.Monospace_Line_Breaks_Computer_Factory,
	user_input_events: View_User_Input_Events,
}

// What the fields say about focus; fires only when the value changes. `BooleanEventEmitter`.
Boolean_Event_Emitter :: struct {
	on_did_change_to_true:  base.Emitter(struct{}),
	on_did_change_to_false: base.Emitter(struct{}),
	value:                  Maybe(bool),
}

@(private = "file")
Action_Binding :: struct {
	using action: ec.Editor_Action,
	editor:       ^Code_Editor,
	description:  ^Editor_Action_Description,
}

@(private = "file")
Decoration_Type_Use :: struct {
	key:       string, // owned
	ids:       []string, // live decorations; owned slice, the ids belong to the model
	sub_types: [dynamic]string, // keys of the registered sub types, owned
}

@(private = "file")
Running_Delivery :: struct {
	state:  rawptr, // nil = none
	finish: proc(state: rawptr),
}

Code_Editor :: struct {
	services:                                   ^platform.Services,
	context_key_service:                        ^platform.Context_Key_Service, // the scope of this editor
	configuration:                              ^Code_Editor_Configuration,
	dom_element:                                ^dom.Element, // the container, borrowed
	overflow_widgets_dom_node:                  ^dom.Element, // borrowed, may be nil
	is_simple_widget:                           bool,
	context_menu_id:                            platform.Menu_Id,
	in_composition:                             bool,

	on_did_dispose:                             base.Emitter(struct{}),
	on_did_change_model_content:                base.Emitter(ec.Model_Content_Changed_Event),
	on_did_change_model_language:               base.Emitter(ec.Model_Language_Changed_Event),
	on_did_change_model_language_configuration: base.Emitter(ec.Model_Language_Configuration_Changed_Event),
	on_did_change_model_options:                base.Emitter(ec.Model_Options_Changed_Event),
	on_did_change_model_decorations:            base.Emitter(ec.Model_Decorations_Changed_Event),
	on_did_change_line_height:                  base.Emitter(ec.Model_Line_Height_Changed_Event),
	on_did_change_font:                         base.Emitter(ec.Model_Font_Changed_Event),
	on_did_change_model_tokens:                 base.Emitter(ec.Model_Tokens_Changed_Event),
	on_did_change_configuration:                base.Emitter(ec.Configuration_Changed_Event),
	on_will_change_model:                       base.Emitter(ec.Model_Changed_Event),
	on_did_change_model:                        base.Emitter(ec.Model_Changed_Event),
	on_did_change_cursor_position:              base.Emitter(ec.Cursor_Position_Changed_Event),
	on_did_change_cursor_selection:             base.Emitter(ec.Cursor_Selection_Changed_Event),
	on_did_attempt_read_only_edit:              base.Emitter(struct{}),
	on_did_layout_change:                       base.Emitter(ec.Editor_Layout_Info),
	editor_text_focus:                          Boolean_Event_Emitter, // see code_editor_on_did_focus_editor_text and so on
	editor_widget_focus:                        Boolean_Event_Emitter,
	on_will_type:                               base.Emitter(string16), // only from the keyboard, like the next one
	on_did_type:                                base.Emitter(string16),
	on_did_composition_start:                   base.Emitter(struct{}),
	on_did_composition_end:                     base.Emitter(struct{}),
	on_did_paste:                               base.Emitter(Paste_Event),
	on_will_copy:                               base.Emitter(^Clipboard_Copy_Event),
	on_will_cut:                                base.Emitter(^Clipboard_Copy_Event),
	on_will_paste:                              base.Emitter(^Clipboard_Paste_Event),
	on_mouse_up:                                base.Emitter(Editor_Mouse_Event),
	on_did_end_mouse_selection:                 base.Emitter(struct{}),
	on_mouse_down:                              base.Emitter(Editor_Mouse_Event),
	on_mouse_drag:                              base.Emitter(Editor_Mouse_Event),
	on_mouse_drop:                              base.Emitter(Partial_Editor_Mouse_Event),
	on_mouse_drop_canceled:                     base.Emitter(struct{}),
	on_drop_into_editor:                        base.Emitter(Drop_Into_Editor_Event), // set `is_handled^` to insert it yourself
	on_context_menu:                            base.Emitter(Editor_Mouse_Event),
	on_mouse_move:                              base.Emitter(Editor_Mouse_Event),
	on_mouse_leave:                             base.Emitter(Partial_Editor_Mouse_Event),
	on_mouse_wheel:                             base.Emitter(^ui.Standard_Wheel_Event),
	on_key_up:                                  base.Emitter(^ui.Standard_Keyboard_Event),
	on_key_down:                                base.Emitter(^ui.Standard_Keyboard_Event),
	on_did_content_size_change:                 base.Emitter(ec.Content_Size_Changed_Event),
	on_did_scroll_change:                       base.Emitter(ec.Scroll_Event),
	on_did_change_view_zones:                   base.Emitter(struct{}),
	on_did_change_hidden_areas:                 base.Emitter(struct{}),
	on_will_trigger_editor_operation:           base.Emitter(ec.Trigger_Editor_Operation_Event), // the payload is a base.Js_Value
	on_begin_update:                            base.Emitter(struct{}),
	on_end_update:                              base.Emitter(struct{}),
	on_before_execute_edit:                     base.Emitter(string), // the source, "" = unknown

	// The rest is private.
	embedded:                                   Embedded_Code_Editor_Data,
	contributions:                              Code_Editor_Contributions,
	contributions_disposable:                   base.Disposable,
	id:                                         int,
	string_id:                                  string,
	model_data:                                 ^Model_Data, // nil without a model
	model_generation:                           int, // changes when a model goes away, and its decorations with it
	retired_model_data:                         [dynamic]^Model_Data, // detached while they were running
	actions:                                    base.Js_Map(string, ^Action_Binding),
	content_widgets:                            base.Js_Map(string, Content_Widget_Data), // by id, which the widget owns
	overlay_widgets:                            base.Js_Map(string, Overlay_Widget_Data),
	glyph_margin_widgets:                       base.Js_Map(string, Glyph_Margin_Widget_Registration),
	decoration_types:                           [dynamic]^Decoration_Type_Use,
	banner_dom_node:                            ^dom.Element,
	drop_into_editor_decorations:               Editor_Decorations_Collection,
	drag_and_drop_observer:                     ui.Drag_And_Drop_Observer,
	context_key_values:                         Editor_Context_Key_Set,
	update_counter:                             int,
	view_busy:                                  int, // > 0: procedures of the view or view model are on the stack
	trigger_depth:                              int,
	delivery:                                   Running_Delivery,
	is_disposed:                                bool,
	cleanup_scheduled:                          bool,
	store:                                      base.Disposable_Store,
}

@(private = "file")
last_editor_id: int
@(private = "file")
drop_into_editor_decoration_options: ^ec.Model_Decoration_Options

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// ---------------------------------------------------------------------------------------------------------------------
// Creation

// Fills `dom_element`, which stays with the caller. The options are copied. Give it a model with code_editor_set_model; free with
// code_editor_destroy.
code_editor_create :: proc(services: ^platform.Services, dom_element: ^dom.Element, options: ^Editor_Construction_Options, widget_options := Code_Editor_Widget_Options{}) -> ^Code_Editor {
	context.allocator = heap()
	code_editors := platform.services_get(services, Code_Editor_Service)
	assert(code_editors != nil, "Create a Code_Editor_Service first")
	code_editor_service_will_create_code_editor(code_editors)

	e := new(Code_Editor)
	e.services = services
	e.dom_element = dom_element
	e.overflow_widgets_dom_node = options.overflow_widgets_dom_node
	last_editor_id += 1
	e.id = last_editor_id
	e.string_id = fmt.aprintf("%s:%d", ec.EDITOR_TYPE_CODE_EDITOR, e.id)
	e.is_simple_widget = widget_options.is_simple_widget
	e.context_menu_id = widget_options.context_menu_id
	if e.context_menu_id == "" do e.context_menu_id = platform.MENU_SIMPLE_EDITOR_CONTEXT if e.is_simple_widget else platform.MENU_EDITOR_CONTEXT
	e.store.items.allocator = heap()
	e.retired_model_data.allocator = heap()
	e.decoration_types.allocator = heap()
	base.js_map_init(&e.actions)
	base.js_map_init(&e.content_widgets)
	base.js_map_init(&e.overlay_widgets)
	base.js_map_init(&e.glyph_margin_widgets)
	e.drop_into_editor_decorations = {editor = e}

	e.configuration = code_editor_configuration_create(e.is_simple_widget, e.context_menu_id, options, dom_element, services.accessibility)
	update_font_size_variable(e)
	base.store_add(&e.store, base.subscribe(&e.configuration.on_did_change, e, on_configuration_changed))

	parent_keys := widget_options.context_keys if widget_options.context_keys != nil else services.context_keys
	e.context_key_service = platform.context_key_service_create_scoped(parent_keys, dom_element)
	for v in widget_options.context_key_values do code_editor_set_context_value(e, v.key, v.value)
	editor_context_keys_init(e)
	editor_mode_context_init(e)

	contributions, has_contributions := widget_options.contributions.?
	if !has_contributions do contributions = get_editor_contributions()
	code_editor_contributions_initialize(&e.contributions, e, slice.clone(contributions, context.temp_allocator))

	for description in get_editor_actions() {
		if base.js_map_has(&e.actions, description.id) {
			base.on_unexpected_error(base.error_format(.Error, "Cannot have two actions with the same id %s", description.id, allocator = context.temp_allocator))
			continue
		}
		binding := new(Action_Binding)
		binding.editor = e
		binding.description = description
		binding.action = {
			id = description.id, label = description.label, alias = description.alias, metadata = description.metadata,
			precondition = description.precondition, data = binding, context_key_service = e.context_key_service,
			run = proc(data: rawptr, args: base.Js_Value) -> ^base.Promise(struct{}) {
				b := cast(^Action_Binding)data
				p := b.description.run(b.description.data, b.editor.services, b.editor, args)
				return p if p != nil else base.promise_resolved(struct{}{})
			},
		}
		base.js_map_set(&e.actions, binding.id, binding)
	}

	ui.drag_and_drop_observer_init(&e.drag_and_drop_observer, dom_element, e, {
		on_drag_over = proc(data: rawptr, event: ^dom.Event, _: f64) {
			e := cast(^Code_Editor)data
			if !is_drop_into_enabled(e) do return
			target := code_editor_get_target_at_client_point(e, event.client_x, event.client_y).? or_else {}
			if position, ok := target.position.?; ok do show_drop_indicator_at(e, position)
		},
		on_drop = on_drop,
		on_drag_leave = proc(data: rawptr, _: ^dom.Event) {remove_drop_indicator(cast(^Code_Editor)data)},
		on_drag_end = proc(data: rawptr, _: ^dom.Event) {remove_drop_indicator(cast(^Code_Editor)data)},
	})

	code_editor_service_add_code_editor(code_editors, e)
	return e
}

@(private = "file")
is_drop_into_enabled :: proc(e: ^Code_Editor) -> bool {
	options := code_editor_get_options(e)
	return !options.read_only && options.drop_into_editor.enabled
}

@(private = "file")
on_drop :: proc(data: rawptr, event: ^dom.Event) {
	e := cast(^Code_Editor)data
	if !is_drop_into_enabled(e) do return
	remove_drop_indicator(e)
	if event.transfer == nil do return
	target := code_editor_get_target_at_client_point(e, event.client_x, event.client_y).? or_else {}
	position, ok := target.position.?
	if !ok do return

	generation := e.model_generation
	is_handled := false
	e.view_busy += 1
	fire_interaction(e, &e.on_drop_into_editor, Drop_Into_Editor_Event{position, event, &is_handled})
	// Nobody took it: insert the text here, as the text area of upstream does.
	if !is_handled && e.model_data != nil && e.model_generation == generation {
		code_editor_focus(e)
		edit_context_drop_transfer(&e.model_data.view.view_controller, position, event.transfer)
	}
	e.view_busy -= 1
}

@(private = "file")
update_font_size_variable :: proc(e: ^Code_Editor) {
	dom.style_set_property(e.dom_element, "--editor-font-size", fmt.tprintf("%vpx", code_editor_get_options(e).font_size))
}

@(private = "file")
on_configuration_changed :: proc(data: rawptr, event: ec.Configuration_Changed_Event) {
	e := cast(^Code_Editor)data
	e.view_busy += 1
	defer e.view_busy -= 1
	fire_queued(e, &e.on_did_change_configuration, event)
	if e.is_disposed do return
	if event.values[.Layout_Info] do fire_queued(e, &e.on_did_layout_change, code_editor_get_options(e).layout_info)
	if event.values[.Font_Size] do update_font_size_variable(e)
}

// Everything that was added to the editor stays with its owner. The model is not destroyed.
code_editor_destroy :: proc(e: ^Code_Editor) {
	if e == nil || e.is_disposed do return
	if s := platform.services_get(e.services, Code_Editor_Service); s != nil do code_editor_service_remove_code_editor(s, e)
	e.is_disposed = true
	base.js_map_clear(&e.content_widgets)
	base.js_map_clear(&e.overlay_widgets)
	base.js_map_clear(&e.glyph_margin_widgets)
	remove_decoration_types(e)
	post_detach_model_cleanup(e, detach_model(e))
	base.fire(&e.on_did_dispose, struct{}{})

	code_editor_contributions_destroy(&e.contributions)
	embedded_code_editor_data_destroy(&e.embedded)
	ui.drag_and_drop_observer_destroy(&e.drag_and_drop_observer)
	base.store_destroy(&e.store)
	destroy_emitters(e)
	code_editor_decorations_collection_destroy(&e.drop_into_editor_decorations)
	schedule_cleanup(e)
}

@(private = "file")
destroy_emitters :: proc(e: ^Code_Editor) {
	base.emitter_destroy(&e.on_did_dispose)
	base.emitter_destroy(&e.on_did_change_model_content)
	base.emitter_destroy(&e.on_did_change_model_language)
	base.emitter_destroy(&e.on_did_change_model_language_configuration)
	base.emitter_destroy(&e.on_did_change_model_options)
	base.emitter_destroy(&e.on_did_change_model_decorations)
	base.emitter_destroy(&e.on_did_change_line_height)
	base.emitter_destroy(&e.on_did_change_font)
	base.emitter_destroy(&e.on_did_change_model_tokens)
	base.emitter_destroy(&e.on_did_change_configuration)
	base.emitter_destroy(&e.on_will_change_model)
	base.emitter_destroy(&e.on_did_change_model)
	base.emitter_destroy(&e.on_did_change_cursor_position)
	base.emitter_destroy(&e.on_did_change_cursor_selection)
	base.emitter_destroy(&e.on_did_attempt_read_only_edit)
	base.emitter_destroy(&e.on_did_layout_change)
	for f in ([?]^Boolean_Event_Emitter{&e.editor_text_focus, &e.editor_widget_focus}) {
		base.emitter_destroy(&f.on_did_change_to_true)
		base.emitter_destroy(&f.on_did_change_to_false)
	}
	base.emitter_destroy(&e.on_will_type)
	base.emitter_destroy(&e.on_did_type)
	base.emitter_destroy(&e.on_did_composition_start)
	base.emitter_destroy(&e.on_did_composition_end)
	base.emitter_destroy(&e.on_did_paste)
	base.emitter_destroy(&e.on_will_copy)
	base.emitter_destroy(&e.on_will_cut)
	base.emitter_destroy(&e.on_will_paste)
	base.emitter_destroy(&e.on_mouse_up)
	base.emitter_destroy(&e.on_did_end_mouse_selection)
	base.emitter_destroy(&e.on_mouse_down)
	base.emitter_destroy(&e.on_mouse_drag)
	base.emitter_destroy(&e.on_mouse_drop)
	base.emitter_destroy(&e.on_mouse_drop_canceled)
	base.emitter_destroy(&e.on_drop_into_editor)
	base.emitter_destroy(&e.on_context_menu)
	base.emitter_destroy(&e.on_mouse_move)
	base.emitter_destroy(&e.on_mouse_leave)
	base.emitter_destroy(&e.on_mouse_wheel)
	base.emitter_destroy(&e.on_key_up)
	base.emitter_destroy(&e.on_key_down)
	base.emitter_destroy(&e.on_did_content_size_change)
	base.emitter_destroy(&e.on_did_scroll_change)
	base.emitter_destroy(&e.on_did_change_view_zones)
	base.emitter_destroy(&e.on_did_change_hidden_areas)
	base.emitter_destroy(&e.on_will_trigger_editor_operation)
	base.emitter_destroy(&e.on_begin_update)
	base.emitter_destroy(&e.on_end_update)
	base.emitter_destroy(&e.on_before_execute_edit)
}

// Frees what is no longer used: now, or when nothing of it can be on the stack any more.
@(private = "file")
schedule_cleanup :: proc(e: ^Code_Editor) {
	if e.cleanup_scheduled do return
	if e.view_busy == 0 && (!e.is_disposed || e.update_counter == 0 && e.trigger_depth == 0) {
		cleanup(e)
		return
	}
	e.cleanup_scheduled = true
	retry :: proc(data: rawptr) {
		e := cast(^Code_Editor)data
		e.cleanup_scheduled = false
		schedule_cleanup(e)
	}
	// A timer, not a microtask: when a nested event loop runs inside the event, microtasks that queue themselves would never end.
	base.set_timeout(0, e, retry)
}

@(private = "file")
cleanup :: proc(e: ^Code_Editor) {
	context.allocator = heap()
	for len(e.retired_model_data) > 0 do free_model_data(pop(&e.retired_model_data))
	if !e.is_disposed do return

	delete(e.retired_model_data)
	cursor: base.Js_Map_Cursor
	for _, binding in base.js_map_next(&e.actions, &cursor) do free(binding)
	base.js_map_destroy(&e.actions)
	base.js_map_destroy(&e.content_widgets)
	base.js_map_destroy(&e.overlay_widgets)
	base.js_map_destroy(&e.glyph_margin_widgets)
	delete(e.decoration_types)
	platform.context_key_service_destroy(e.context_key_service)
	code_editor_configuration_destroy(e.configuration)
	delete(e.string_id)
	free(e)
}

@(private = "file")
free_model_data :: proc(d: ^Model_Data) {
	base.store_destroy(&d.listeners)
	view_destroy(d.view)
	ec.view_model_destroy(d.view_model)
	ec.monospace_line_breaks_computer_factory_destroy(d.monospace_factory)
	free(d, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Events

code_editor_on_did_focus_editor_text :: proc(e: ^Code_Editor) -> ^base.Emitter(struct{}) {return &e.editor_text_focus.on_did_change_to_true}
code_editor_on_did_blur_editor_text :: proc(e: ^Code_Editor) -> ^base.Emitter(struct{}) {return &e.editor_text_focus.on_did_change_to_false}
// The focus is in the text or in a widget such as the find widget.
code_editor_on_did_focus_editor_widget :: proc(e: ^Code_Editor) -> ^base.Emitter(struct{}) {return &e.editor_widget_focus.on_did_change_to_true}
code_editor_on_did_blur_editor_widget :: proc(e: ^Code_Editor) -> ^base.Emitter(struct{}) {return &e.editor_widget_focus.on_did_change_to_false}

// Fires with upstream's shared delivery queue: an event that is still being delivered, of whatever kind, reaches all its listeners
// before this one starts.
@(private = "file")
fire_queued :: proc(e: ^Code_Editor, emitter: ^base.Emitter($T), event: T) {
	if e.delivery.state != nil do e.delivery.finish(e.delivery.state)
	state := emitter.state
	if state == nil do return
	previous := e.delivery
	e.delivery = {state, proc(data: rawptr) {
		s := cast(^base.Emitter_State(T))data
		d := s.current
		if d == nil do return
		for d.next < d.end && !s.disposed {
			entry := s.entries[d.next]
			d.next += 1
			if entry.id != 0 && entry.listener.call != nil do entry.listener.call(entry.listener.data, d.event)
		}
	}}
	base.fire(emitter, event)
	e.delivery = previous
}

// Makes sure that the contributions exist before the user does something. `InteractionEmitter`.
@(private = "file")
fire_interaction :: proc(e: ^Code_Editor, emitter: ^base.Emitter($T), event: T) {
	code_editor_contributions_on_before_interaction_event(&e.contributions)
	fire_queued(e, emitter, event)
}

// The same for events that come from a view, which must survive them.
@(private = "file")
fire_from_view :: proc(e: ^Code_Editor, emitter: ^base.Emitter($T), event: T) {
	e.view_busy += 1
	fire_interaction(e, emitter, event)
	e.view_busy -= 1
}

@(private = "file")
boolean_event_emitter_set_value :: proc(e: ^Code_Editor, b: ^Boolean_Event_Emitter, value: bool) {
	if old, ok := b.value.?; ok && old == value do return
	b.value = value
	fire_queued(e, &b.on_did_change_to_true if value else &b.on_did_change_to_false, struct{}{})
}

@(private = "file")
begin_update :: proc(e: ^Code_Editor) {
	e.update_counter += 1
	if e.update_counter == 1 do base.fire(&e.on_begin_update, struct{}{})
}

@(private = "file")
end_update :: proc(e: ^Code_Editor) {
	e.update_counter -= 1
	if e.update_counter == 0 do base.fire(&e.on_end_update, struct{}{})
}

// ---------------------------------------------------------------------------------------------------------------------
// General

// Unique and constant. Borrowed.
code_editor_get_id :: proc(e: ^Code_Editor) -> string {return e.string_id}

code_editor_get_editor_type :: proc(e: ^Code_Editor) -> string {return ec.EDITOR_TYPE_CODE_EDITOR}

code_editor_write_screen_reader_content :: proc(e: ^Code_Editor, reason: string) {
	if e.model_data != nil do view_write_screen_reader_content(e.model_data.view, reason)
}

// Changes only the options that `new_options` has. Copies the values.
code_editor_update_options :: proc(e: ^Code_Editor, new_options: ^ec.Editor_Options) {
	if e.embedded.parent_editor != nil {
		embedded_code_editor_mixin_options(e, new_options)
		e.configuration.update_options(e.configuration.data, &e.embedded.overwrite_options)
		return
	}
	e.configuration.update_options(e.configuration.data, new_options)
}

// `getOption(id)` is a field of the result. Replaced when options change: do not keep it.
code_editor_get_options :: proc(e: ^Code_Editor) -> ^ec.Computed_Editor_Options {return e.configuration.configuration.options}

// The options as they were given, before validation. Borrowed.
code_editor_get_raw_options :: proc(e: ^Code_Editor) -> ^ec.Editor_Options {return e.configuration.get_raw_options(e.configuration.data)}

// May be nil.
code_editor_get_overflow_widgets_dom_node :: proc(e: ^Code_Editor) -> ^dom.Element {return e.overflow_widgets_dom_node}

// Uses the word separators of the options instead of those of the language. The word is owned by the caller.
code_editor_get_configured_word_at_position :: proc(e: ^Code_Editor, position: ec.Position, allocator := context.allocator) -> Maybe(ec.Word_At_Position) {
	if e.model_data == nil do return nil
	options := code_editor_get_options(e)
	return ec.word_operations_get_word_at_position(e.model_data.model, options.word_separators, options.word_segmenter_locales, position, allocator)
}

// Owned by the caller; "" without a model.
code_editor_get_value :: proc(e: ^Code_Editor, eol := ec.End_Of_Line_Preference.Text_Defined, preserve_bom := false, allocator := context.allocator) -> string16 {
	if e.model_data == nil do return ""
	return ec.text_model_get_value(e.model_data.model, eol, preserve_bom, allocator)
}

code_editor_set_value :: proc(e: ^Code_Editor, new_value: ec.Text_Model_Source) {
	begin_update(e)
	if e.model_data != nil do ec.text_model_set_value(e.model_data.model, new_value)
	end_update(e)
}

// nil without a model.
code_editor_get_model :: proc(e: ^Code_Editor) -> ^ec.Text_Model {return e.model_data.model if e.model_data != nil else nil}

code_editor_has_model :: proc(e: ^Code_Editor) -> bool {return e.model_data != nil}

// nil without a model. `_getViewModel`.
code_editor_get_view_model :: proc(e: ^Code_Editor) -> ^ec.View_Model {return e.model_data.view_model if e.model_data != nil else nil}

// The model is borrowed. The editor lets go of it by itself when it is destroyed. nil shows nothing.
code_editor_set_model :: proc(e: ^Code_Editor, model: ^ec.Text_Model) {
	if e.is_disposed || code_editor_get_model(e) == model do return
	context.allocator = heap()
	begin_update(e)
	defer end_update(e)

	event: ec.Model_Changed_Event
	if old := code_editor_get_model(e); old != nil do event.old_model_url = base.uri_clone(old.uri, context.temp_allocator)
	if model != nil do event.new_model_url = base.uri_clone(model.uri, context.temp_allocator)
	fire_queued(e, &e.on_will_change_model, event)
	if e.is_disposed do return

	has_text_focus := code_editor_has_text_focus(e)
	detached_model := detach_model(e)
	if model != nil do attach_model(e, model)
	if e.model_data != nil {
		// we have a new model (with a new view)!
		if has_text_focus do code_editor_focus(e)
	} else {
		// we have no model (and no view) anymore
		// make sure the outside world knows we are not focused
		boolean_event_emitter_set_value(e, &e.editor_text_focus, false)
		boolean_event_emitter_set_value(e, &e.editor_widget_focus, false)
	}

	remove_decoration_types(e)
	post_detach_model_cleanup(e, detached_model)
	fire_queued(e, &e.on_did_change_model, event)
	if e.is_disposed do return

	base.dispose(&e.contributions_disposable)
	e.contributions_disposable = code_editor_contributions_on_after_model_attached(&e.contributions)
}

@(private = "file")
remove_decoration_types :: proc(e: ^Code_Editor) {
	types := e.decoration_types
	e.decoration_types = {}
	e.decoration_types.allocator = heap()
	for type in types do free_decoration_type(e, type)
	delete(types)
}

@(private = "file")
post_detach_model_cleanup :: proc(e: ^Code_Editor, detached_model: ^ec.Text_Model) {
	if detached_model != nil do ec.text_model_remove_all_decorations_with_owner_id(detached_model, e.id)
}

// ---------------------------------------------------------------------------------------------------------------------
// Geometry

// In model coordinates, without folded lines. Owned by the caller.
code_editor_get_visible_ranges :: proc(e: ^Code_Editor, allocator := context.allocator) -> []ec.Range {
	return ec.view_model_get_visible_ranges(e.model_data.view_model, allocator) if e.model_data != nil else nil
}

code_editor_get_visible_ranges_plus_viewport_above_below :: proc(e: ^Code_Editor, allocator := context.allocator) -> []ec.Range {
	return ec.view_model_get_visible_ranges_plus_viewport_above_below(e.model_data.view_model, allocator) if e.model_data != nil else nil
}

// The view zones of the layout. Owned by the caller.
code_editor_get_whitespaces :: proc(e: ^Code_Editor, allocator := context.allocator) -> []ec.Editor_Whitespace {
	return ec.view_layout_get_whitespaces(e.model_data.view_model.view_layout, allocator) if e.model_data != nil else nil
}

@(private = "file")
view_line_of :: proc(d: ^Model_Data, line_number, column: int) -> int {
	position := ec.text_model_validate_position(d.model, {line_number, column})
	c := d.view_model.coordinates_converter
	return c.convert_model_position_to_view_position(c.data, position).line_number
}

// -1 without a model, like the other numbers here.
code_editor_get_top_for_line_number :: proc(e: ^Code_Editor, line_number: int, include_view_zones := false) -> f64 {
	if e.model_data == nil do return -1
	return ec.view_layout_get_vertical_offset_for_line_number(e.model_data.view_model.view_layout, view_line_of(e.model_data, line_number, 1), include_view_zones)
}

code_editor_get_top_for_position :: proc(e: ^Code_Editor, line_number, column: int) -> f64 {
	if e.model_data == nil do return -1
	return ec.view_layout_get_vertical_offset_for_line_number(e.model_data.view_model.view_layout, view_line_of(e.model_data, line_number, column))
}

code_editor_get_bottom_for_line_number :: proc(e: ^Code_Editor, line_number: int, include_view_zones := false) -> f64 {
	if e.model_data == nil do return -1
	return ec.view_layout_get_vertical_offset_after_line_number(e.model_data.view_model.view_layout, view_line_of(e.model_data, line_number, int(max(i32))), include_view_zones)
}

// 0 for a hidden position.
code_editor_get_line_height_for_position :: proc(e: ^Code_Editor, position: ec.Position) -> f64 {
	if e.model_data == nil do return -1
	vm := e.model_data.view_model
	c := vm.coordinates_converter
	if !c.model_position_is_visible(c.data, position) do return 0
	return ec.view_layout_get_line_height_for_line_number(vm.view_layout, c.convert_model_position_to_view_position(c.data, position).line_number)
}

// Each `source` has its own hidden areas, the union of which is hidden.
code_editor_set_hidden_areas :: proc(e: ^Code_Editor, ranges: []ec.Range, source: rawptr = nil, force_update := false) {
	if e.model_data != nil do ec.view_model_set_hidden_areas(e.model_data.view_model, ranges, source, force_update)
}

// With tabs expanded.
code_editor_get_visible_column_from_position :: proc(e: ^Code_Editor, raw_position: ec.Position) -> int {
	if e.model_data == nil do return raw_position.column
	model := e.model_data.model
	position := ec.text_model_validate_position(model, raw_position)
	return ec.cursor_columns_visible_column_from_column(ec.text_model_get_line_content(model, position.line_number), position.column, ec.text_model_get_options(model).tab_size) + 1
}

code_editor_get_statusbar_column :: proc(e: ^Code_Editor, raw_position: ec.Position) -> int {
	if e.model_data == nil do return raw_position.column
	model := e.model_data.model
	position := ec.text_model_validate_position(model, raw_position)
	return ec.cursor_columns_to_statusbar_column(ec.text_model_get_line_content(model, position.line_number), position.column, ec.text_model_get_options(model).tab_size)
}

code_editor_get_content_width :: proc(e: ^Code_Editor) -> f64 {
	return ec.view_layout_get_content_width(e.model_data.view_model.view_layout) if e.model_data != nil else -1
}
code_editor_get_scroll_width :: proc(e: ^Code_Editor) -> f64 {
	return ec.view_layout_get_scroll_width(e.model_data.view_model.view_layout) if e.model_data != nil else -1
}
code_editor_get_scroll_left :: proc(e: ^Code_Editor) -> f64 {
	return ec.view_layout_get_current_scroll_left(e.model_data.view_model.view_layout) if e.model_data != nil else -1
}
code_editor_get_content_height :: proc(e: ^Code_Editor) -> f64 {
	return ec.view_layout_get_content_height(e.model_data.view_model.view_layout) if e.model_data != nil else -1
}
code_editor_get_scroll_height :: proc(e: ^Code_Editor) -> f64 {
	return ec.view_layout_get_scroll_height(e.model_data.view_model.view_layout) if e.model_data != nil else -1
}
code_editor_get_scroll_top :: proc(e: ^Code_Editor) -> f64 {
	return ec.view_layout_get_current_scroll_top(e.model_data.view_model.view_layout) if e.model_data != nil else -1
}

code_editor_set_scroll_left :: proc(e: ^Code_Editor, new_scroll_left: f64, scroll_type := ec.Scroll_Type.Immediate) {
	code_editor_set_scroll_position(e, {scroll_left = new_scroll_left}, scroll_type)
}
code_editor_set_scroll_top :: proc(e: ^Code_Editor, new_scroll_top: f64, scroll_type := ec.Scroll_Type.Immediate) {
	code_editor_set_scroll_position(e, {scroll_top = new_scroll_top}, scroll_type)
}
code_editor_set_scroll_position :: proc(e: ^Code_Editor, position: ec.New_Scroll_Position, scroll_type := ec.Scroll_Type.Immediate) {
	if e.model_data != nil do ec.view_layout_set_scroll_position(e.model_data.view_model.view_layout, position, scroll_type)
}
code_editor_has_pending_scroll_animation :: proc(e: ^Code_Editor) -> bool {
	return e.model_data != nil && ec.view_layout_has_pending_scroll_animation(e.model_data.view_model.view_layout)
}

code_editor_get_layout_info :: proc(e: ^Code_Editor) -> ec.Editor_Layout_Info {return code_editor_get_options(e).layout_info}

// Relative to the editor. nil without a model.
code_editor_get_scrolled_visible_position :: proc(e: ^Code_Editor, raw_position: ec.Position) -> Maybe(Scrolled_Visible_Position) {
	if e.model_data == nil do return nil
	position := ec.text_model_validate_position(e.model_data.model, raw_position)
	layout_info := code_editor_get_layout_info(e)
	offset := view_get_offset_for_column(e.model_data.view, position.line_number, position.column)
	return Scrolled_Visible_Position {
		top    = code_editor_get_top_for_position(e, position.line_number, position.column) - code_editor_get_scroll_top(e),
		left   = offset + f64(layout_info.glyph_margin_width + layout_info.line_numbers_width + layout_info.decorations_width) - code_editor_get_scroll_left(e),
		height = code_editor_get_line_height_for_position(e, position),
	}
}

code_editor_get_offset_for_column :: proc(e: ^Code_Editor, line_number, column: int) -> f64 {
	return view_get_offset_for_column(e.model_data.view, line_number, column) if e.model_data != nil else -1
}

code_editor_get_width_of_line :: proc(e: ^Code_Editor, line_number: int) -> f64 {
	return view_get_line_width(e.model_data.view, line_number) if e.model_data != nil else -1
}

code_editor_reset_line_width_caches :: proc(e: ^Code_Editor) {
	if e.model_data != nil do view_reset_line_width_caches(e.model_data.view)
}

// In model coordinates.
code_editor_get_target_at_client_point :: proc(e: ^Code_Editor, client_x, client_y: f64) -> Maybe(Mouse_Target) {
	return view_get_target_at_client_point(e.model_data.view, client_x, client_y) if e.model_data != nil else nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Position, selections and revealing

code_editor_get_position :: proc(e: ^Code_Editor) -> Maybe(ec.Position) {
	if e.model_data == nil do return nil
	return ec.view_model_get_position(e.model_data.view_model)
}

code_editor_set_position :: proc(e: ^Code_Editor, position: ec.Position, source := "api") {
	set_one_selection(e, ec.selection_from_positions(position, position), source)
}

code_editor_get_selection :: proc(e: ^Code_Editor) -> Maybe(ec.Selection) {
	if e.model_data == nil do return nil
	return ec.view_model_get_selection(e.model_data.view_model)
}

// The first is the primary one. Owned by the caller; nil without a model.
code_editor_get_selections :: proc(e: ^Code_Editor, allocator := context.allocator) -> []ec.Selection {
	return ec.view_model_get_selections(e.model_data.view_model, allocator) if e.model_data != nil else nil
}

// Accepts a Selection, or a Range whose end becomes the position.
code_editor_set_selection :: proc {
	set_one_selection,
	set_selection_from_range,
}

@(private = "file")
set_one_selection :: proc(e: ^Code_Editor, selection: ec.Selection, source := "api") {
	if e.model_data != nil do ec.view_model_set_selections(e.model_data.view_model, source, {selection})
}

@(private = "file")
set_selection_from_range :: proc(e: ^Code_Editor, range: ec.Range, source := "api") {
	set_one_selection(e, ec.selection_create(range.start_line_number, range.start_column, range.end_line_number, range.end_column), source)
}

// There must be at least one.
code_editor_set_selections :: proc(e: ^Code_Editor, selections: []ec.Selection, source := "api", reason := ec.Cursor_Change_Reason.Not_Set) {
	if e.model_data == nil do return
	assert(len(selections) > 0, "Invalid arguments")
	ec.view_model_set_selections(e.model_data.view_model, source, selections, reason)
}

@(private = "file")
send_reveal_range :: proc(e: ^Code_Editor, model_range: ec.Range, vertical_type: ec.Vertical_Reveal_Type, reveal_horizontal: bool, scroll_type: ec.Scroll_Type) {
	if e.model_data == nil do return
	vm := e.model_data.view_model
	c := vm.coordinates_converter
	view_range := c.convert_model_range_to_view_range(c.data, ec.text_model_validate_range(e.model_data.model, model_range))
	ec.view_model_reveal_range(vm, "api", reveal_horizontal, view_range, vertical_type, scroll_type)
}

code_editor_reveal_all_cursors :: proc(e: ^Code_Editor, reveal_horizontal: bool, minimal_reveal := false) {
	if e.model_data != nil do ec.view_model_reveal_all_cursors(e.model_data.view_model, "api", reveal_horizontal, minimal_reveal)
}

code_editor_reveal_line :: proc(e: ^Code_Editor, line_number: int, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, {line_number, 1, line_number, 1}, .Simple, false, scroll_type)
}
code_editor_reveal_line_in_center :: proc(e: ^Code_Editor, line_number: int, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, {line_number, 1, line_number, 1}, .Center, false, scroll_type)
}
code_editor_reveal_line_in_center_if_outside_viewport :: proc(e: ^Code_Editor, line_number: int, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, {line_number, 1, line_number, 1}, .Center_If_Outside_Viewport, false, scroll_type)
}
code_editor_reveal_line_near_top :: proc(e: ^Code_Editor, line_number: int, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, {line_number, 1, line_number, 1}, .Near_Top, false, scroll_type)
}

@(private = "file")
position_range :: proc(p: ec.Position) -> ec.Range {return {p.line_number, p.column, p.line_number, p.column}}

code_editor_reveal_position :: proc(e: ^Code_Editor, position: ec.Position, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, position_range(position), .Simple, true, scroll_type)
}
code_editor_reveal_position_in_center :: proc(e: ^Code_Editor, position: ec.Position, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, position_range(position), .Center, true, scroll_type)
}
code_editor_reveal_position_in_center_if_outside_viewport :: proc(e: ^Code_Editor, position: ec.Position, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, position_range(position), .Center_If_Outside_Viewport, true, scroll_type)
}
code_editor_reveal_position_near_top :: proc(e: ^Code_Editor, position: ec.Position, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, position_range(position), .Near_Top, true, scroll_type)
}

code_editor_reveal_lines :: proc(e: ^Code_Editor, start_line_number, end_line_number: int, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, {start_line_number, 1, end_line_number, 1}, .Simple, false, scroll_type)
}
code_editor_reveal_lines_in_center :: proc(e: ^Code_Editor, start_line_number, end_line_number: int, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, {start_line_number, 1, end_line_number, 1}, .Center, false, scroll_type)
}
code_editor_reveal_lines_in_center_if_outside_viewport :: proc(e: ^Code_Editor, start_line_number, end_line_number: int, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, {start_line_number, 1, end_line_number, 1}, .Center_If_Outside_Viewport, false, scroll_type)
}
code_editor_reveal_lines_near_top :: proc(e: ^Code_Editor, start_line_number, end_line_number: int, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, {start_line_number, 1, end_line_number, 1}, .Near_Top, false, scroll_type)
}

code_editor_reveal_range :: proc(e: ^Code_Editor, range: ec.Range, scroll_type := ec.Scroll_Type.Smooth, reveal_vertical_in_center := false, reveal_horizontal := true) {
	send_reveal_range(e, range, .Center if reveal_vertical_in_center else .Simple, reveal_horizontal, scroll_type)
}
code_editor_reveal_range_in_center :: proc(e: ^Code_Editor, range: ec.Range, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, range, .Center, true, scroll_type)
}
code_editor_reveal_range_in_center_if_outside_viewport :: proc(e: ^Code_Editor, range: ec.Range, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, range, .Center_If_Outside_Viewport, true, scroll_type)
}
code_editor_reveal_range_near_top :: proc(e: ^Code_Editor, range: ec.Range, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, range, .Near_Top, true, scroll_type)
}
code_editor_reveal_range_near_top_if_outside_viewport :: proc(e: ^Code_Editor, range: ec.Range, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, range, .Near_Top_If_Outside_Viewport, true, scroll_type)
}
code_editor_reveal_range_at_top :: proc(e: ^Code_Editor, range: ec.Range, scroll_type := ec.Scroll_Type.Smooth) {
	send_reveal_range(e, range, .Top, true, scroll_type)
}

// ---------------------------------------------------------------------------------------------------------------------
// View state

// nil without a model. Free it with ec.code_editor_view_state_destroy and the same allocator.
code_editor_save_view_state :: proc(e: ^Code_Editor, allocator := context.allocator) -> Maybe(ec.Code_Editor_View_State) {
	if e.model_data == nil do return nil
	return ec.Code_Editor_View_State {
		contributions_state = code_editor_contributions_save_view_state(&e.contributions, allocator),
		cursor_state        = ec.view_model_save_cursor_state(e.model_data.view_model, allocator),
		view_state          = ec.view_model_save_state(e.model_data.view_model),
	}
}

// The state is borrowed for the call. nil does nothing.
code_editor_restore_view_state :: proc(e: ^Code_Editor, state: ^ec.Code_Editor_View_State) {
	if e.model_data == nil || state == nil do return
	if len(state.cursor_state) > 0 do ec.view_model_restore_cursor_state(e.model_data.view_model, state.cursor_state)
	code_editor_contributions_restore_view_state(&e.contributions, state.contributions_state)
	if e.model_data == nil do return
	scroll_left, scroll_top := ec.view_model_reduce_restore_state(e.model_data.view_model, state.view_state)
	view_restore_state(e.model_data.view, scroll_left, scroll_top)
}

// The owner restored the state: the visible lines are final.
code_editor_handle_initialized :: proc(e: ^Code_Editor) {
	if e.model_data != nil do ec.view_model_visible_lines_stabilized(e.model_data.view_model)
}

// The owner showed or hid the editor.
code_editor_on_visible :: proc(e: ^Code_Editor) {
	if e.model_data != nil do view_refresh_focus_state(e.model_data.view)
}
code_editor_on_hide :: proc(e: ^Code_Editor) {
	if e.model_data != nil do view_refresh_focus_state(e.model_data.view)
}

// ---------------------------------------------------------------------------------------------------------------------
// Contributions, actions and triggers

// The `data` of the contribution, which it casts itself; created now if it was pending. nil: there is none.
code_editor_get_contribution :: proc(e: ^Code_Editor, id: string) -> rawptr {
	contribution, ok := code_editor_contributions_get(&e.contributions, id)
	return contribution.data if ok else nil
}

// The slice is owned by the caller, the actions live as long as the editor.
code_editor_get_actions :: proc(e: ^Code_Editor, allocator := context.allocator) -> []^ec.Editor_Action {
	out := make([dynamic]^ec.Editor_Action, 0, base.js_map_len(&e.actions), allocator)
	cursor: base.Js_Map_Cursor
	for _, binding in base.js_map_next(&e.actions, &cursor) do append(&out, &binding.action)
	return out[:]
}

code_editor_get_supported_actions :: proc(e: ^Code_Editor, allocator := context.allocator) -> []^ec.Editor_Action {
	out := make([dynamic]^ec.Editor_Action, allocator)
	cursor: base.Js_Map_Cursor
	for _, binding in base.js_map_next(&e.actions, &cursor) do if ec.editor_action_is_supported(&binding.action) do append(&out, &binding.action)
	return out[:]
}

// Run it with ec.editor_action_run. nil: there is none.
code_editor_get_action :: proc(e: ^Code_Editor, id: string) -> ^ec.Editor_Action {
	binding := base.js_map_get(&e.actions, id) or_else nil
	return &binding.action if binding != nil else nil
}

// Takes over the promise, which may be nil.
@(private = "file")
report_failure :: proc(p: ^base.Promise(struct{})) {
	if p == nil do return
	_ = base.promise_then(p, nil, proc(_: rawptr, _: struct{}, err: base.Error) {
		if err != nil do base.on_unexpected_error(err)
	})
	base.promise_release(p)
}

@(private = "file")
js_int :: proc(o: ^base.Js_Object, key: string) -> int {
	return int(base.js_object_get(o, key).(f64) or_else 0)
}

@(private = "file")
js_text :: proc(o: ^base.Js_Object, key: string) -> string16 {
	return base.string_to_utf16(base.js_object_get(o, key).(string) or_else "", context.temp_allocator)
}

// Runs a handler of the text input (ec.HANDLER_*), an action, an editor command or any other command. The payload is borrowed.
code_editor_trigger :: proc(e: ^Code_Editor, source, handler_id: string, payload: base.Js_Value = nil) {
	payload := payload
	args, is_object := payload.(^base.Js_Object)
	if base.js_value_is_falsy(payload) || !is_object do args = base.js_object_create(context.temp_allocator)
	if base.js_value_is_falsy(payload) do payload = args

	e.trigger_depth += 1
	defer e.trigger_depth -= 1
	base.fire(&e.on_will_trigger_editor_operation, ec.Trigger_Editor_Operation_Event{source, handler_id, payload})
	begin_update(e)
	defer end_update(e)

	switch handler_id {
	case ec.HANDLER_COMPOSITION_START:
		start_composition(e)
		return
	case ec.HANDLER_COMPOSITION_END:
		end_composition(e, source)
		return
	case ec.HANDLER_TYPE:
		type(e, source, js_text(args, "text"))
		return
	case ec.HANDLER_REPLACE_PREVIOUS_CHAR:
		composition_type(e, source, js_text(args, "text"), js_int(args, "replaceCharCnt"), 0, 0)
		return
	case ec.HANDLER_COMPOSITION_TYPE:
		composition_type(e, source, js_text(args, "text"), js_int(args, "replacePrevCharCnt"), js_int(args, "replaceNextCharCnt"), js_int(args, "positionDelta"))
		return
	case ec.HANDLER_PASTE:
		multicursor_text: []string16
		if list, ok := base.js_object_get(args, "multicursorText").(^base.Js_Array); ok {
			multicursor_text = make([]string16, len(list.items), context.temp_allocator)
			for item, i in list.items do multicursor_text[i] = base.string_to_utf16(item.(string) or_else "", context.temp_allocator)
		}
		code_editor_paste(e, source, {
			text              = js_text(args, "text"),
			paste_on_new_line = base.js_object_get(args, "pasteOnNewLine").(bool) or_else false,
			multicursor_text  = multicursor_text,
			mode              = base.js_object_get(args, "mode").(string) or_else "",
			is_block          = base.js_object_get(args, "isBlock").(bool) or_else false,
		})
		return
	case ec.HANDLER_CUT:
		cut(e, source)
		return
	}

	if action := code_editor_get_action(e, handler_id); action != nil {
		report_failure(ec.editor_action_run(action, payload))
		return
	}
	if e.model_data == nil do return
	if command := get_editor_command(handler_id); command != nil {
		if is_object && source != "" do base.js_object_set(args, "source", base.js_string(source, args.allocator))
		report_failure(command.run(command.data, e.services, e, payload))
		return
	}
	platform.command_service_run(e.services.commands, handler_id, payload)
}

@(private = "file")
start_composition :: proc(e: ^Code_Editor) {
	if e.model_data == nil do return
	e.in_composition = true
	ec.view_model_start_composition(e.model_data.view_model)
	fire_interaction(e, &e.on_did_composition_start, struct{}{})
}

@(private = "file")
end_composition :: proc(e: ^Code_Editor, source: string) {
	if e.model_data == nil do return
	e.in_composition = false
	ec.view_model_end_composition(e.model_data.view_model, source)
	fire_interaction(e, &e.on_did_composition_end, struct{}{})
}

@(private = "file")
type :: proc(e: ^Code_Editor, source: string, text: string16) {
	if e.model_data == nil || len(text) == 0 do return
	if source == "keyboard" do fire_interaction(e, &e.on_will_type, text)
	if e.model_data == nil do return
	ec.view_model_type(e.model_data.view_model, text, source)
	if source == "keyboard" do fire_interaction(e, &e.on_did_type, text)
}

@(private = "file")
composition_type :: proc(e: ^Code_Editor, source: string, text: string16, replace_prev_char_cnt, replace_next_char_cnt, position_delta: int) {
	if e.model_data == nil do return
	ec.view_model_composition_type(e.model_data.view_model, text, replace_prev_char_cnt, replace_next_char_cnt, position_delta, source)
}

// The handler ec.HANDLER_PASTE with a payload that is not a Js_Value.
code_editor_paste :: proc(e: ^Code_Editor, source: string, payload: Paste_Payload) {
	if e.model_data == nil do return
	vm := e.model_data.view_model
	start := ec.view_model_get_selection(vm)
	ec.view_model_paste(vm, payload.text, payload.paste_on_new_line, payload.multicursor_text, source, payload.is_block)
	if source != "keyboard" || e.model_data == nil do return
	end := ec.view_model_get_selection(e.model_data.view_model)
	fire_interaction(e, &e.on_did_paste, Paste_Event {
		clipboard_event = payload.clipboard_event,
		range           = ec.range_create(start.start_line_number, start.start_column, end.start_line_number, end.start_column),
		language_id     = payload.mode,
	})
}

@(private = "file")
cut :: proc(e: ^Code_Editor, source: string) {
	if e.model_data != nil do ec.view_model_cut(e.model_data.view_model, source)
}

// ---------------------------------------------------------------------------------------------------------------------
// Edits

// Ends the current undo step. false when there is no model or the editor is read-only.
code_editor_push_undo_stop :: proc(e: ^Code_Editor) -> bool {
	if e.model_data == nil || code_editor_get_options(e).read_only do return false
	ec.text_model_push_stack_element(e.model_data.model)
	return true
}

// Removes the last undo stop, so that the next edit joins the previous step.
code_editor_pop_undo_stop :: proc(e: ^Code_Editor) -> bool {
	if e.model_data == nil || code_editor_get_options(e).read_only do return false
	ec.text_model_pop_stack_element(e.model_data.model)
	return true
}

code_editor_edit :: proc(e: ^Code_Editor, edit: ec.Text_Edit, reason: ^ec.Text_Model_Edit_Source) -> bool {
	edits := make([]ec.Identified_Single_Edit_Operation, len(edit.replacements), context.temp_allocator)
	for r, i in edit.replacements {
		edits[i].range = r.range
		edits[i].text = r.text
	}
	return code_editor_execute_edits(e, reason, edits)
}

Execute_Edits_Source :: union {
	string,
	^ec.Text_Model_Edit_Source,
}

// Where the cursors go. nil: they follow the edits.
End_Cursor_State :: union {
	ec.Cursor_State_Computer,
	[]ec.Selection,
}

// Not an undo stop. false when there is no model or the editor is read-only. Everything is borrowed for the call.
code_editor_execute_edits :: proc(e: ^Code_Editor, source: Execute_Edits_Source, edits: []ec.Identified_Single_Edit_Operation, end_cursor_state: End_Cursor_State = nil) -> bool {
	if e.model_data == nil || code_editor_get_options(e).read_only do return false

	end_cursor_state := end_cursor_state
	computer: ec.Cursor_State_Computer
	switch &state in end_cursor_state {
	case ec.Cursor_State_Computer: computer = state
	case []ec.Selection:
		computer = {&state, proc(data: rawptr, _: []ec.Valid_Edit_Operation) -> []ec.Selection {return slice.clone((cast(^[]ec.Selection)data)^)}}
	case:
		computer = {nil, proc(_: rawptr, _: []ec.Valid_Edit_Operation) -> []ec.Selection {return nil}}
	}

	source_string: string
	reason: ^ec.Text_Model_Edit_Source
	switch s in source {
	case string: source_string, reason = s, ec.edit_sources_unknown(s)
	case ^ec.Text_Model_Edit_Source: source_string, reason = s.source, s
	case: reason = ec.edit_sources_unknown()
	}
	base.fire(&e.on_before_execute_edit, source_string)
	if e.model_data == nil do return false
	ec.view_model_execute_edits(e.model_data.view_model, source_string, edits, computer, reason)
	return true
}

// Destroys the command in any case.
code_editor_execute_command :: proc(e: ^Code_Editor, source: string, command: ec.I_Command) {
	if e.model_data == nil do ec.i_command_destroy(command)
	else do ec.view_model_execute_command(e.model_data.view_model, command, source)
}

// One command per cursor; an entry can be nil. Destroys the commands in any case, the slice stays with the caller.
code_editor_execute_commands :: proc(e: ^Code_Editor, source: string, commands: []ec.I_Command) {
	if e.model_data == nil do for command in commands do ec.i_command_destroy(command)
	else do ec.view_model_execute_commands(e.model_data.view_model, commands, source)
}

// ---------------------------------------------------------------------------------------------------------------------
// Decorations

// `callback` is not called without a model, and the result is false. The decorations belong to this editor.
code_editor_change_decorations :: proc(e: ^Code_Editor, data: rawptr, callback: proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor)) -> bool {
	if e.model_data == nil do return false
	ec.text_model_change_decorations(e.model_data.model, data, callback, e.id)
	return true
}

// Including those that belong to nobody. The slice is owned by the caller, its content borrowed from the model.
code_editor_get_line_decorations :: proc(e: ^Code_Editor, line_number: int, allocator := context.allocator) -> []ec.Model_Decoration {
	if e.model_data == nil do return nil
	o := code_editor_get_options(e)
	return ec.text_model_get_line_decorations(e.model_data.model, line_number, e.id, ec.filter_validation_decorations(o), ec.filter_font_decorations(o), allocator)
}

code_editor_get_decorations_in_range :: proc(e: ^Code_Editor, range: ec.Range, allocator := context.allocator) -> []ec.Model_Decoration {
	if e.model_data == nil do return nil
	o := code_editor_get_options(e)
	return ec.text_model_get_decorations_in_range(e.model_data.model, range, e.id, ec.filter_validation_decorations(o), ec.filter_font_decorations(o), allocator = allocator)
}

// A CSS size, owned by the caller.
code_editor_get_font_size_at_position :: proc(e: ^Code_Editor, position: ec.Position, allocator := context.allocator) -> (font_size: string, ok: bool) {
	if e.model_data == nil do return
	return ec.view_model_get_font_size_at_position(e.model_data.view_model, position, allocator)
}

// Deprecated upstream: prefer an Editor_Decorations_Collection. The slice is owned by the caller, the ids by the model.
code_editor_delta_decorations :: proc(e: ^Code_Editor, old_decorations: []string, new_decorations: []ec.Model_Delta_Decoration, allocator := context.allocator) -> []string {
	if e.model_data == nil do return nil
	return ec.text_model_delta_decorations(e.model_data.model, old_decorations, new_decorations, e.id, allocator)
}

code_editor_remove_decorations :: proc(e: ^Code_Editor, decoration_ids: []string) {
	if e.model_data == nil || len(decoration_ids) == 0 do return
	delete(ec.text_model_delta_decorations(e.model_data.model, decoration_ids, nil))
}

@(private = "file")
find_decoration_type :: proc(e: ^Code_Editor, key: string) -> ^Decoration_Type_Use {
	for t in e.decoration_types do if t.key == key do return t
	return nil
}

@(private = "file")
find_or_add_decoration_type :: proc(e: ^Code_Editor, key: string) -> ^Decoration_Type_Use {
	if t := find_decoration_type(e, key); t != nil do return t
	t := new(Decoration_Type_Use, heap())
	t.key = strings.clone(key, heap())
	t.sub_types.allocator = heap()
	append(&e.decoration_types, t)
	return t
}

@(private = "file")
free_decoration_type :: proc(e: ^Code_Editor, t: ^Decoration_Type_Use) {
	service := platform.services_get(e.services, Code_Editor_Service)
	for key in t.sub_types {
		if service != nil do code_editor_service_remove_decoration_type(service, key)
		delete(key, heap())
	}
	delete(t.sub_types)
	delete(t.ids, heap())
	delete(t.key, heap())
	free(t, heap())
}

// A key that is the same for the same options, `hash(renderOptions).toString(16)`.
@(private = "file")
render_options_key :: proc(parent_key: string, options: ^ec.Decoration_Instance_Render_Options) -> string {
	add_text :: proc(h: ^i32, name, value: string) {
		if value == "" do return
		h^ = base.string_hash_utf8(name, h^)
		h^ = base.string_hash_utf8(value, h^)
	}
	add_color :: proc(h: ^i32, name: string, value: ec.Decoration_Color) {
		switch v in value {
		case string: add_text(h, name, v)
		case base.Theme_Color:
			add_text(h, name, "theme")
			add_text(h, name, v.id)
		}
	}
	add_uri :: proc(h: ^i32, name: string, value: Maybe(base.Uri)) {
		if uri, ok := value.?; ok do add_text(h, name, base.uri_to_string(uri, false, context.temp_allocator))
	}
	add_content :: proc(h: ^i32, name: string, o: ^ec.Content_Decoration_Render_Options) {
		if o == nil do return
		add_text(h, "content", name)
		if text, ok := o.content_text.?; ok {
			h^ = base.string_hash_utf8("content_text", h^)
			h^ = base.string_hash_utf8(text, h^)
		}
		add_uri(h, "content_icon_path", o.content_icon_path)
		add_text(h, "border", o.border)
		add_color(h, "border_color", o.border_color)
		add_text(h, "border_radius", o.border_radius)
		add_text(h, "font_style", o.font_style)
		add_text(h, "font_weight", o.font_weight)
		add_text(h, "font_size", o.font_size)
		add_text(h, "font_family", o.font_family)
		add_text(h, "text_decoration", o.text_decoration)
		add_color(h, "color", o.color)
		add_color(h, "background_color", o.background_color)
		add_text(h, "opacity", o.opacity)
		add_text(h, "vertical_align", o.vertical_align)
		add_text(h, "margin", o.margin)
		add_text(h, "padding", o.padding)
		add_text(h, "width", o.width)
		add_text(h, "height", o.height)
	}
	h: i32
	add_content(&h, "before", options.before)
	add_content(&h, "after", options.after)
	if options.light != nil {
		add_content(&h, "light before", options.light.before)
		add_content(&h, "light after", options.light.after)
	}
	if options.dark != nil {
		add_content(&h, "dark before", options.dark.before)
		add_content(&h, "dark after", options.dark.after)
	}
	return fmt.tprintf("%s-%x", parent_key, u32(h))
}

// Replaces the decorations of the type. Options of single decorations become sub types. The ids are borrowed until the next change
// of this type.
code_editor_set_decorations_by_type :: proc(e: ^Code_Editor, description, decoration_type_key: string, decoration_options: []ec.Decoration_Options) -> []string {
	service := platform.services_get(e.services, Code_Editor_Service)
	t := find_or_add_decoration_type(e, decoration_type_key)
	old_sub_types := t.sub_types
	t.sub_types = make([dynamic]string, heap())

	new_decorations := make([]ec.Model_Delta_Decoration, len(decoration_options), context.temp_allocator)
	own_options := make([dynamic]^ec.Model_Decoration_Options, context.temp_allocator)
	for option, i in decoration_options {
		type_key := t.key
		if option.render_options != nil {
			// identify custom render options by a hash code over all keys and values
			// For custom render options register a decoration type if necessary
			// The fact that `decoration_type_key` appears in the type key has no influence
			// it is just a mechanism to get predictable and unique keys (repeatable for the same options and unique across clients)
			type_key = render_options_key(t.key, option.render_options)
			is_new := !slice.contains(t.sub_types[:], type_key)
			if is_new && !slice.contains(old_sub_types[:], type_key) {
				// decoration type did not exist before, register new one
				r := option.render_options
				full := ec.Decoration_Render_Options{theme = {before = r.before, after = r.after}}
				light, dark: ec.Theme_Decoration_Render_Options
				if r.light != nil {
					light = {before = r.light.before, after = r.light.after}
					full.light = &light
				}
				if r.dark != nil {
					dark = {before = r.dark.before, after = r.dark.after}
					full.dark = &dark
				}
				code_editor_service_acquire_decoration_type(service, description, type_key, full, t.key, e)
			}
			if is_new do append(&t.sub_types, strings.clone(type_key, heap()))
		}
		options := code_editor_service_get_shared_decoration_options(service, type_key)
		if option.hover_message != nil {
			with_hover := code_editor_service_resolve_decoration_options(service, type_key)
			with_hover.hover_message = option.hover_message
			options = ec.model_decoration_options_create_dynamic(with_hover)
			append(&own_options, options)
		}
		new_decorations[i] = {option.range, options}
	}

	// remove decoration sub types that are no longer used, deregister decoration type if necessary
	for key in old_sub_types {
		if !slice.contains(t.sub_types[:], key) do code_editor_service_remove_decoration_type(service, key)
		delete(key, heap())
	}
	delete(old_sub_types)

	update_decorations_of_type(e, t, new_decorations)
	for o in own_options do ec.model_decoration_options_release(o)
	return t.ids
}

@(private = "file")
update_decorations_of_type :: proc(e: ^Code_Editor, t: ^Decoration_Type_Use, decorations: []ec.Model_Delta_Decoration) {
	if e.model_data == nil do return
	old := t.ids
	t.ids = ec.text_model_delta_decorations(e.model_data.model, old, decorations, e.id, heap())
	delete(old, heap())
}

// Without options for single decorations.
code_editor_set_decorations_by_type_fast :: proc(e: ^Code_Editor, decoration_type_key: string, ranges: []ec.Range) {
	service := platform.services_get(e.services, Code_Editor_Service)
	t := find_or_add_decoration_type(e, decoration_type_key)
	// remove decoration sub types that are no longer used, deregister decoration type if necessary
	for key in t.sub_types {
		code_editor_service_remove_decoration_type(service, key)
		delete(key, heap())
	}
	clear(&t.sub_types)

	options := code_editor_service_get_shared_decoration_options(service, decoration_type_key)
	decorations := make([]ec.Model_Delta_Decoration, len(ranges), context.temp_allocator)
	for range, i in ranges do decorations[i] = {range, options}
	update_decorations_of_type(e, t, decorations)
}

code_editor_remove_decorations_by_type :: proc(e: ^Code_Editor, decoration_type_key: string) {
	for t, i in e.decoration_types do if t.key == decoration_type_key {
		ordered_remove(&e.decoration_types, i)
		update_decorations_of_type(e, t, nil)
		free_decoration_type(e, t)
		return
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// DOM, layout and focus

// nil without a model. Destroy it before the model changes; on_will_change_model tells.
code_editor_create_overview_ruler :: proc(e: ^Code_Editor, css_class_name: string) -> ^Overview_Ruler {
	return view_create_overview_ruler(e.model_data.view, css_class_name) if e.model_data != nil else nil
}

code_editor_get_container_dom_node :: proc(e: ^Code_Editor) -> ^dom.Element {return e.dom_element}

// The node of the view, which changes with the model. nil without one.
code_editor_get_dom_node :: proc(e: ^Code_Editor) -> ^dom.Element {return e.model_data.view.dom_node if e.model_data != nil else nil}

code_editor_delegate_vertical_scrollbar_pointer_down :: proc(e: ^Code_Editor, browser_event: ^dom.Event) {
	if e.model_data != nil do view_delegate_vertical_scrollbar_pointer_down(e.model_data.view, browser_event)
}

code_editor_delegate_scroll_from_mouse_wheel_event :: proc(e: ^Code_Editor, browser_event: ^ui.Standard_Wheel_Event) {
	if e.model_data != nil do view_delegate_scroll_from_mouse_wheel_event(e.model_data.view, browser_event)
}

// Call it when the size of the container changed, unless the option automatic_layout does. nil measures the container.
code_editor_layout :: proc(e: ^Code_Editor, dimension: Maybe(ec.Dimension) = nil, postpone_rendering := false) {
	e.configuration.observe_container(e.configuration.data, dimension)
	if !postpone_rendering do code_editor_render(e)
}

code_editor_focus :: proc(e: ^Code_Editor) {
	if e.model_data != nil do view_focus(e.model_data.view)
}

// The cursor blinks.
code_editor_has_text_focus :: proc(e: ^Code_Editor) -> bool {return e.model_data != nil && view_is_focused(e.model_data.view)}

// The focus is in the text or in a widget of the editor.
code_editor_has_widget_focus :: proc(e: ^Code_Editor) -> bool {return e.model_data != nil && view_is_widget_focused(e.model_data.view)}

@(private = "file")
Render_Request :: struct {
	view:              ^View,
	now, force_redraw: bool,
}

@(private = "file")
render :: proc(e: ^Code_Editor, now, force_redraw: bool) {
	if e.model_data == nil do return
	r := Render_Request{e.model_data.view, now, force_redraw}
	ec.view_model_batch_events(e.model_data.view_model, &r, proc(data: rawptr) {
		r := cast(^Render_Request)data
		view_render(r.view, r.now, r.force_redraw)
	})
}

code_editor_render :: proc(e: ^Code_Editor, force_redraw := false) {render(e, true, force_redraw)}

// With the next frame.
code_editor_render_async :: proc(e: ^Code_Editor, force_redraw := false) {render(e, false, force_redraw)}

code_editor_set_aria_options :: proc(e: ^Code_Editor, options: Editor_Aria_Options) {
	if e.model_data != nil do view_set_aria_options(e.model_data.view, options)
}

// Gives `target` the font of the editor.
code_editor_apply_font_info :: proc(e: ^Code_Editor, target: ^dom.Element) {
	apply_font_info(target, code_editor_get_options(e).font_info)
}

// Shows `dom_node`, which stays with the caller, above the text. nil removes it.
code_editor_set_banner :: proc(e: ^Code_Editor, dom_node: ^dom.Element, dom_node_height: int) {
	if e.banner_dom_node != nil && dom.contains(e.dom_element, e.banner_dom_node) do dom.remove(e.banner_dom_node)
	e.banner_dom_node = dom_node
	e.configuration.set_reserved_height(e.configuration.data, dom_node_height if dom_node != nil else 0)
	if e.banner_dom_node != nil do dom.prepend_child(e.dom_element, e.banner_dom_node)
}

// The value is copied.
code_editor_set_context_value :: proc(e: ^Code_Editor, key: string, value: base.Js_Value) {
	platform.context_key_service_create_key(e.context_key_service, key, value)
}

// ---------------------------------------------------------------------------------------------------------------------
// Widgets and view zones. They are borrowed: remove them before they go away. They survive a change of the model, unlike view zones.

@(private = "file")
warn_overwritten :: proc(kind, id: string) {fmt.eprintfln("Overwriting %s with the same id: %s", kind, id)}

code_editor_add_content_widget :: proc(e: ^Code_Editor, widget: ^Content_Widget) {
	data := Content_Widget_Data{widget, widget.get_position(widget.data)}
	id := widget.get_id(widget.data)
	if base.js_map_has(&e.content_widgets, id) {
		warn_overwritten("a content widget", id)
		base.js_map_delete(&e.content_widgets, id) // the key belongs to the old widget
	}
	base.js_map_set(&e.content_widgets, id, data)
	if e.model_data != nil do view_add_content_widget(e.model_data.view, data)
}

// Asks the widget for its position again.
code_editor_layout_content_widget :: proc(e: ^Code_Editor, widget: ^Content_Widget) {
	data := base.js_map_get_ptr(&e.content_widgets, widget.get_id(widget.data))
	if data == nil do return
	position := widget.get_position(widget.data)
	data = base.js_map_get_ptr(&e.content_widgets, widget.get_id(widget.data)) // get_position may add widgets
	if data == nil do return
	data.position = position
	if e.model_data != nil do view_layout_content_widget(e.model_data.view, data^)
}

code_editor_remove_content_widget :: proc(e: ^Code_Editor, widget: ^Content_Widget) {
	data, ok := base.js_map_delete(&e.content_widgets, widget.get_id(widget.data))
	if ok && e.model_data != nil do view_remove_content_widget(e.model_data.view, data.widget)
}

code_editor_add_overlay_widget :: proc(e: ^Code_Editor, widget: ^Overlay_Widget) {
	data := Overlay_Widget_Data{widget, widget.get_position(widget.data)}
	id := widget.get_id(widget.data)
	if base.js_map_has(&e.overlay_widgets, id) {
		warn_overwritten("an overlay widget", id)
		base.js_map_delete(&e.overlay_widgets, id)
	}
	base.js_map_set(&e.overlay_widgets, id, data)
	if e.model_data != nil do view_add_overlay_widget(e.model_data.view, data)
}

code_editor_layout_overlay_widget :: proc(e: ^Code_Editor, widget: ^Overlay_Widget) {
	position := widget.get_position(widget.data)
	data := base.js_map_get_ptr(&e.overlay_widgets, widget.get_id(widget.data))
	if data == nil do return
	data.position = position
	if e.model_data != nil do view_layout_overlay_widget(e.model_data.view, data^)
}

code_editor_remove_overlay_widget :: proc(e: ^Code_Editor, widget: ^Overlay_Widget) {
	data, ok := base.js_map_delete(&e.overlay_widgets, widget.get_id(widget.data))
	if ok && e.model_data != nil do view_remove_overlay_widget(e.model_data.view, data.widget)
}

code_editor_add_glyph_margin_widget :: proc(e: ^Code_Editor, widget: ^Glyph_Margin_Widget) {
	data := Glyph_Margin_Widget_Registration{widget, widget.get_position(widget.data)}
	id := widget.get_id(widget.data)
	if base.js_map_has(&e.glyph_margin_widgets, id) {
		warn_overwritten("a glyph margin widget", id)
		base.js_map_delete(&e.glyph_margin_widgets, id)
	}
	base.js_map_set(&e.glyph_margin_widgets, id, data)
	if e.model_data != nil do view_add_glyph_margin_widget(e.model_data.view, data)
}

code_editor_layout_glyph_margin_widget :: proc(e: ^Code_Editor, widget: ^Glyph_Margin_Widget) {
	position := widget.get_position(widget.data)
	data := base.js_map_get_ptr(&e.glyph_margin_widgets, widget.get_id(widget.data))
	if data == nil do return
	data.position = position
	if e.model_data != nil do view_layout_glyph_margin_widget(e.model_data.view, data^)
}

code_editor_remove_glyph_margin_widget :: proc(e: ^Code_Editor, widget: ^Glyph_Margin_Widget) {
	data, ok := base.js_map_delete(&e.glyph_margin_widgets, widget.get_id(widget.data))
	if ok && e.model_data != nil do view_remove_glyph_margin_widget(e.model_data.view, data.widget)
}

// All view zones go away with the model. The callback is not called without one.
code_editor_change_view_zones :: proc(e: ^Code_Editor, data: rawptr, callback: View_Zone_Change_Callback) {
	if e.model_data != nil do view_change(e.model_data.view, data, callback)
}

// ---------------------------------------------------------------------------------------------------------------------
// The model and its view

@(private = "file")
attach_model :: proc(e: ^Code_Editor, model: ^ec.Text_Model) {
	context.allocator = heap()
	doc := e.dom_element.doc
	dom.set_attribute(e.dom_element, "data-mode-id", ec.text_model_get_language_id(model))
	c := e.configuration
	c.set_is_dominated_by_long_lines(c.data, ec.text_model_is_dominated_by_long_lines(model))
	c.set_model_line_count(c.data, ec.text_model_get_line_count(model))

	d := new(Model_Data)
	d.editor = e
	d.model = model
	d.listeners.items.allocator = heap()
	d.attached_view = ec.text_model_on_before_attached(model)
	d.monospace_factory = ec.monospace_line_breaks_computer_factory_create(code_editor_get_options(e))
	models := platform.services_get(e.services, ec.Model_Service)
	assert(models != nil, "Create an ec.Model_Service first")

	vm := ec.view_model_create({
		editor_id                              = e.id,
		configuration                          = &c.configuration,
		model                                  = model,
		dom_line_breaks_computer_factory       = dom_line_breaks_computer_factory_create(doc),
		monospace_line_breaks_computer_factory = ec.monospace_line_breaks_computer_factory_interface(d.monospace_factory),
		schedule_data                          = doc,
		schedule_at_next_animation_frame       = proc(data: rawptr, callback_data: rawptr, callback: proc(data: rawptr)) -> base.Disposable {
			return ui.schedule_at_next_animation_frame(cast(^dom.Document)data, callback_data, callback)
		},
		language_configuration_service         = models.services.language_configuration,
		theme_service                          = e.services.theme,
		attached_view                          = d.attached_view,
		transactional_target                   = {
			data = e,
			begin_batch_changes = proc(data: rawptr) {
				e := cast(^Code_Editor)data
				e.view_busy += 1
				begin_update(e)
			},
			end_batch_changes = proc(data: rawptr) {
				e := cast(^Code_Editor)data
				end_update(e)
				e.view_busy -= 1
			},
		},
	})
	d.view_model = vm

	// Someone might destroy the model from under the editor, so prevent any exceptions by setting a null model
	base.store_add(&d.listeners, base.subscribe(&model.on_will_dispose, e, proc(data: rawptr, _: struct{}) {
		e := cast(^Code_Editor)data
		assert(e.view_busy == 0, "A text model must not be destroyed inside an event of its editor")
		code_editor_set_model(e, nil)
	}))
	base.store_add(&d.listeners, base.subscribe(&vm.event_dispatcher.on_event, d, on_view_model_event))

	d.user_input_events = view_user_input_events(e, vm)
	view := view_create({
		editor_container          = e.dom_element,
		owner_id                  = e.string_id,
		command_delegate          = command_delegate(e),
		configuration             = &c.configuration,
		color_theme               = platform.theme_service_get_color_theme(e.services.theme),
		model                     = vm,
		user_input_events         = &d.user_input_events,
		overflow_widgets_dom_node = e.overflow_widgets_dom_node,
	})
	d.view = view
	dom.append_child(e.dom_element, view.dom_node)

	content_cursor, overlay_cursor, glyph_cursor: base.Js_Map_Cursor
	for _, data in base.js_map_next(&e.content_widgets, &content_cursor) do view_add_content_widget(view, data)
	for _, data in base.js_map_next(&e.overlay_widgets, &overlay_cursor) do view_add_overlay_widget(view, data)
	for _, data in base.js_map_next(&e.glyph_margin_widgets, &glyph_cursor) do view_add_glyph_margin_widget(view, data)

	view_render(view, false, true)
	dom.set_attribute(view.dom_node, "data-uri", base.uri_to_string(model.uri, false, context.temp_allocator))

	// Connect clipboard events from View
	base.store_add(&d.listeners, base.subscribe(&view.on_will_copy, e, proc(data: rawptr, event: ^Clipboard_Copy_Event) {
		e := cast(^Code_Editor)data
		fire_from_view(e, &e.on_will_copy, event)
	}))
	base.store_add(&d.listeners, base.subscribe(&view.on_will_cut, e, proc(data: rawptr, event: ^Clipboard_Copy_Event) {
		e := cast(^Code_Editor)data
		fire_from_view(e, &e.on_will_cut, event)
	}))
	base.store_add(&d.listeners, base.subscribe(&view.on_will_paste, e, proc(data: rawptr, event: ^Clipboard_Paste_Event) {
		e := cast(^Code_Editor)data
		fire_from_view(e, &e.on_will_paste, event)
	}))
	e.model_data = d
}

@(private = "file")
detach_model :: proc(e: ^Code_Editor) -> ^ec.Text_Model {
	base.dispose(&e.contributions_disposable)
	d := e.model_data
	if d == nil do return nil
	model := d.model
	e.model_data = nil
	e.model_generation += 1
	base.store_clear(&d.listeners)
	ec.text_model_on_before_detached(model, d.attached_view)
	dom.remove_attribute(e.dom_element, "data-mode-id")
	if dom.contains(e.dom_element, d.view.dom_node) do dom.remove(d.view.dom_node)
	if e.banner_dom_node != nil && dom.contains(e.dom_element, e.banner_dom_node) do dom.remove(e.banner_dom_node)

	append(&e.retired_model_data, d)
	if e.view_busy == 0 {
		for len(e.retired_model_data) > 0 do free_model_data(pop(&e.retired_model_data))
	} else {
		// It must not render any more, and the model must survive until it is gone.
		base.dispose(&d.view.render_animation_frame)
		base.store_add(&d.listeners, base.subscribe(&model.on_will_dispose, nil, proc(_: rawptr, _: struct{}) {
			panic("A text model must not be destroyed inside an event of its editor")
		}))
		schedule_cleanup(e)
	}
	return model
}

@(private = "file")
on_view_model_event :: proc(data: rawptr, event: ec.Outgoing_View_Model_Event) {
	d := cast(^Model_Data)data
	e := d.editor
	e.view_busy += 1
	defer e.view_busy -= 1
	switch v in event {
	case ec.Content_Size_Changed_Event: fire_queued(e, &e.on_did_content_size_change, v)
	case ec.Focus_Changed_Event: boolean_event_emitter_set_value(e, &e.editor_text_focus, v.has_focus)
	case ec.Widget_Focus_Changed_Event: boolean_event_emitter_set_value(e, &e.editor_widget_focus, v.has_focus)
	case ec.Scroll_Changed_Event: fire_queued(e, &e.on_did_scroll_change, v.event)
	case ec.Outgoing_View_Zones_Changed_Event: fire_queued(e, &e.on_did_change_view_zones, struct{}{})
	case ec.Hidden_Areas_Changed_Event: fire_queued(e, &e.on_did_change_hidden_areas, struct{}{})
	case ec.Read_Only_Edit_Attempt_Event: fire_interaction(e, &e.on_did_attempt_read_only_edit, struct{}{})
	case ec.Cursor_State_Changed_Event:
		if v.reached_max_cursor_count do notify_cursor_limit(e)
		positions := make([]ec.Position, len(v.selections), context.temp_allocator)
		for s, i in v.selections do positions[i] = ec.selection_get_position(s)
		fire_queued(e, &e.on_did_change_cursor_position, ec.Cursor_Position_Changed_Event {
			position = positions[0], secondary_positions = positions[1:], reason = v.reason, source = v.source,
		})
		fire_queued(e, &e.on_did_change_cursor_selection, ec.Cursor_Selection_Changed_Event {
			selection = v.selections[0], secondary_selections = v.selections[1:], model_version_id = v.model_version_id,
			old_selections = v.old_selections, old_model_version_id = v.old_model_version_id, source = v.source, reason = v.reason,
		})
	case ec.Model_Decorations_Changed_Event: fire_queued(e, &e.on_did_change_model_decorations, v)
	case ec.Model_Language_Changed_Event:
		dom.set_attribute(e.dom_element, "data-mode-id", ec.text_model_get_language_id(d.model))
		fire_queued(e, &e.on_did_change_model_language, v)
	case ec.Model_Language_Configuration_Changed_Event: fire_queued(e, &e.on_did_change_model_language_configuration, v)
	case ec.Model_Content_Changed_Event: fire_queued(e, &e.on_did_change_model_content, v)
	case ec.Model_Options_Changed_Event: fire_queued(e, &e.on_did_change_model_options, v)
	case ec.Model_Tokens_Changed_Event: fire_queued(e, &e.on_did_change_model_tokens, v)
	case ec.Model_Line_Height_Changed_Event: fire_queued(e, &e.on_did_change_line_height, v)
	case ec.Model_Font_Changed_Event: fire_queued(e, &e.on_did_change_font, v)
	}
}

@(private = "file")
notify_cursor_limit :: proc(e: ^Code_Editor) {
	n := e.services.notification
	if n == nil do return
	message := platform.notification_text_format(
		"The number of cursors has been limited to {0}. Consider using {1} for larger changes or increase the editor multi cursor limit setting.",
		fmt.tprint(code_editor_get_options(e).multi_cursor_limit),
		platform.notification_text_link("find and replace", "https://code.visualstudio.com/docs/editor/codebasics#_find-and-replace", allocator = context.temp_allocator),
		allocator = context.temp_allocator,
	)
	n.prompt(n.data, .Warning, message, {
		{label = "Find and Replace", data = e.services, run = proc(data: rawptr) {
			platform.command_service_run((cast(^platform.Services)data).commands, "editor.action.startFindReplaceAction")
		}},
		{label = "Increase Multi Cursor Limit", data = e.services, run = proc(data: rawptr) {
			args := base.js_object_create(context.temp_allocator)
			base.js_object_set(args, "query", base.js_string("editor.multiCursorLimit", context.temp_allocator))
			platform.command_service_run((cast(^platform.Services)data).commands, "workbench.action.openSettings2", base.Js_Value(args))
		}},
	}, {}, nil, nil)
}

@(private = "file")
execute_handler :: proc(e: ^Code_Editor, id: string, payload: ^base.Js_Object) {
	e.view_busy += 1
	platform.command_service_run(e.services.commands, id, base.Js_Value(payload))
	e.view_busy -= 1
}

@(private = "file")
js_from_text :: proc(text: string16) -> base.Js_Value {return base.utf16_to_string(text, context.temp_allocator)}

@(private = "file")
command_delegate :: proc(e: ^Code_Editor) -> Command_Delegate {
	if e.is_simple_widget {
		return {
			data = e,
			paste = proc(data: rawptr, text: string16, paste_on_new_line: bool, multicursor_text: []string16, mode: string, is_block: bool) {
				e := cast(^Code_Editor)data
				e.view_busy += 1
				code_editor_paste(e, "keyboard", {text, paste_on_new_line, multicursor_text, mode, is_block, nil})
				e.view_busy -= 1
			},
			type = proc(data: rawptr, text: string16) {
				e := cast(^Code_Editor)data
				e.view_busy += 1
				type(e, "keyboard", text)
				e.view_busy -= 1
			},
			composition_type = proc(data: rawptr, text: string16, replace_prev_char_cnt, replace_next_char_cnt, position_delta: int) {
				e := cast(^Code_Editor)data
				e.view_busy += 1
				composition_type(e, "keyboard", text, replace_prev_char_cnt, replace_next_char_cnt, position_delta)
				e.view_busy -= 1
			},
			start_composition = proc(data: rawptr) {
				e := cast(^Code_Editor)data
				e.view_busy += 1
				start_composition(e)
				e.view_busy -= 1
			},
			end_composition = proc(data: rawptr) {
				e := cast(^Code_Editor)data
				e.view_busy += 1
				end_composition(e, "keyboard")
				e.view_busy -= 1
			},
			cut = proc(data: rawptr) {
				e := cast(^Code_Editor)data
				e.view_busy += 1
				cut(e, "keyboard")
				e.view_busy -= 1
			},
		}
	}
	return {
		data = e,
		paste = proc(data: rawptr, text: string16, paste_on_new_line: bool, multicursor_text: []string16, mode: string, is_block: bool) {
			payload := base.js_object_create(context.temp_allocator)
			base.js_object_set(payload, "text", js_from_text(text))
			base.js_object_set(payload, "pasteOnNewLine", paste_on_new_line)
			if multicursor_text != nil {
				list := base.js_array_create(context.temp_allocator)
				for t in multicursor_text do append(&list.items, js_from_text(t))
				base.js_object_set(payload, "multicursorText", list)
			} else {
				base.js_object_set(payload, "multicursorText", base.Js_Null{})
			}
			if mode != "" do base.js_object_set(payload, "mode", base.js_string(mode, context.temp_allocator))
			else do base.js_object_set(payload, "mode", base.Js_Null{})
			base.js_object_set(payload, "isBlock", is_block)
			execute_handler(cast(^Code_Editor)data, ec.HANDLER_PASTE, payload)
		},
		type = proc(data: rawptr, text: string16) {
			payload := base.js_object_create(context.temp_allocator)
			base.js_object_set(payload, "text", js_from_text(text))
			execute_handler(cast(^Code_Editor)data, ec.HANDLER_TYPE, payload)
		},
		composition_type = proc(data: rawptr, text: string16, replace_prev_char_cnt, replace_next_char_cnt, position_delta: int) {
			payload := base.js_object_create(context.temp_allocator)
			base.js_object_set(payload, "text", js_from_text(text))
			// Try if possible to go through the existing `replacePreviousChar` command
			if replace_next_char_cnt != 0 || position_delta != 0 {
				// must be handled through the new command
				base.js_object_set(payload, "replacePrevCharCnt", f64(replace_prev_char_cnt))
				base.js_object_set(payload, "replaceNextCharCnt", f64(replace_next_char_cnt))
				base.js_object_set(payload, "positionDelta", f64(position_delta))
				execute_handler(cast(^Code_Editor)data, ec.HANDLER_COMPOSITION_TYPE, payload)
			} else {
				base.js_object_set(payload, "replaceCharCnt", f64(replace_prev_char_cnt))
				execute_handler(cast(^Code_Editor)data, ec.HANDLER_REPLACE_PREVIOUS_CHAR, payload)
			}
		},
		start_composition = proc(data: rawptr) {
			execute_handler(cast(^Code_Editor)data, ec.HANDLER_COMPOSITION_START, base.js_object_create(context.temp_allocator))
		},
		end_composition = proc(data: rawptr) {
			execute_handler(cast(^Code_Editor)data, ec.HANDLER_COMPOSITION_END, base.js_object_create(context.temp_allocator))
		},
		cut = proc(data: rawptr) {
			execute_handler(cast(^Code_Editor)data, ec.HANDLER_CUT, base.js_object_create(context.temp_allocator))
		},
	}
}

@(private = "file")
view_user_input_events :: proc(e: ^Code_Editor, vm: ^ec.View_Model) -> View_User_Input_Events {
	return {
		data = e,
		coordinates_converter = vm.coordinates_converter,
		on_key_down = proc(data: rawptr, event: ^ui.Standard_Keyboard_Event) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_key_down, event)
		},
		on_key_up = proc(data: rawptr, event: ^ui.Standard_Keyboard_Event) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_key_up, event)
		},
		on_context_menu = proc(data: rawptr, event: Editor_Mouse_Event) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_context_menu, event)
		},
		on_mouse_move = proc(data: rawptr, event: Editor_Mouse_Event) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_mouse_move, event)
		},
		on_mouse_leave = proc(data: rawptr, event: Partial_Editor_Mouse_Event) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_mouse_leave, event)
		},
		on_mouse_down = proc(data: rawptr, event: Editor_Mouse_Event) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_mouse_down, event)
		},
		on_mouse_up = proc(data: rawptr, event: Editor_Mouse_Event) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_mouse_up, event)
		},
		on_mouse_selection_end = proc(data: rawptr) {
			e := cast(^Code_Editor)data
			e.view_busy += 1
			fire_queued(e, &e.on_did_end_mouse_selection, struct{}{})
			e.view_busy -= 1
		},
		on_mouse_drag = proc(data: rawptr, event: Editor_Mouse_Event) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_mouse_drag, event)
		},
		on_mouse_drop = proc(data: rawptr, event: Partial_Editor_Mouse_Event) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_mouse_drop, event)
		},
		on_mouse_drop_canceled = proc(data: rawptr) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_mouse_drop_canceled, struct{}{})
		},
		on_mouse_wheel = proc(data: rawptr, event: ^ui.Standard_Wheel_Event) {
			e := cast(^Code_Editor)data
			fire_from_view(e, &e.on_mouse_wheel, event)
		},
	}
}

@(private = "file")
show_drop_indicator_at :: proc(e: ^Code_Editor, position: ec.Position) {
	if drop_into_editor_decoration_options == nil {
		drop_into_editor_decoration_options = ec.model_decoration_options_register({description = "workbench-dnd-target", class_name = "dnd-target"})
	}
	editor_decorations_collection_set(&e.drop_into_editor_decorations, {{position_range(position), drop_into_editor_decoration_options}})
	code_editor_reveal_position(e, position, .Immediate)
}

@(private = "file")
remove_drop_indicator :: proc(e: ^Code_Editor) {editor_decorations_collection_clear(&e.drop_into_editor_decorations)}
