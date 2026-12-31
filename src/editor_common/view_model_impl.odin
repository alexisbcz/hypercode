// Ported from vscode/src/vs/editor/common/viewModel/viewModelImpl.ts (MIT)
package editor_common

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"

// Connects one editor with a model: which lines are visible and how they are wrapped, scrolling, cursors and decorations.
// Outgoing events: subscribe to `event_dispatcher.on_event` (upstream's `onEvent`).
View_Model :: struct {
	editor_id:                             int,
	configuration:                         ^Editor_Configuration, // borrowed
	model:                                 ^Text_Model, // borrowed
	event_dispatcher:                      View_Model_Event_Dispatcher,
	cursor_config:                         Cursor_Configuration,
	language_configuration_service:        ^Language_Configuration_Service, // borrowed
	attached_view:                         Attached_View,
	transactional_target:                  Batchable_Target,
	theme:                                 Editor_Theme, // the one of the last theme event
	update_configuration_view_line_count:  base.Run_Once_Scheduler,
	has_focus:                             bool,
	viewport_start:                        Viewport_Start,
	lines:                                 View_Model_Lines,
	coordinates_converter:                 Coordinates_Converter,
	view_layout:                           ^View_Layout,
	cursor:                                Cursors_Controller,
	decorations:                           View_Model_Decorations,
	glyph_lanes:                           Glyph_Margin_Lanes_Model,
	hidden_areas_model:                    Hidden_Areas_Model,
	listeners:                             base.Disposable_Store,
	allocator:                             runtime.Allocator,
}

// `IBatchableTarget`: may apply all changes between the two calls in one step. Calls can be nested. Both may be nil.
Batchable_Target :: struct {
	data:                rawptr,
	begin_batch_changes: proc(data: rawptr),
	end_batch_changes:   proc(data: rawptr),
}

View_Model_Options :: struct {
	editor_id:                              int,
	configuration:                          ^Editor_Configuration,
	model:                                  ^Text_Model,
	// For wrappingStrategy "advanced": measures the text. It is created by the view layer, which has the fonts.
	dom_line_breaks_computer_factory:       Line_Breaks_Computer_Factory,
	monospace_line_breaks_computer_factory: Line_Breaks_Computer_Factory,
	schedule_data:                          rawptr,
	schedule_at_next_animation_frame:       proc(data: rawptr, callback_data: rawptr, callback: proc(data: rawptr)) -> base.Disposable,
	language_configuration_service:         ^Language_Configuration_Service,
	theme_service:                          ^platform.Theme_Service,
	attached_view:                          Attached_View,
	transactional_target:                   Batchable_Target,
}

// Release it with view_model_destroy. Everything in the options is borrowed.
view_model_create :: proc(o: View_Model_Options) -> ^View_Model {
	vm := new(View_Model)
	vm.allocator = context.allocator
	vm.editor_id = o.editor_id
	vm.configuration = o.configuration
	vm.model = o.model
	vm.language_configuration_service = o.language_configuration_service
	vm.attached_view = o.attached_view
	vm.transactional_target = o.transactional_target
	view_model_event_dispatcher_init(&vm.event_dispatcher)
	vm.cursor_config = create_cursor_config(vm)
	base.run_once_scheduler_init(&vm.update_configuration_view_line_count, vm, proc(data: rawptr) {
		update_configuration_view_line_count_now((^View_Model)(data))
	}, 0)
	vm.viewport_start = viewport_start_create(vm.model)
	glyph_margin_lanes_model_init(&vm.glyph_lanes, 0)

	options := vm.configuration.options
	if text_model_is_too_large_for_tokenization(vm.model) {
		vm.lines = View_Model_Lines_From_Model_As_Is{vm.model}
	} else {
		vm.lines = view_model_lines_from_projected_model_create(
			vm.editor_id,
			vm.model,
			o.dom_line_breaks_computer_factory,
			o.monospace_line_breaks_computer_factory,
			options.font_info,
			text_model_get_options(vm.model).tab_size,
			options.wrapping_strategy,
			options.wrapping_info.wrapping_column,
			options.wrapping_indent,
			options.word_break,
			options.wrap_on_escaped_line_feeds,
			options.effective_fullwidth_character_width == .Two_Cells,
		)
	}
	vm.coordinates_converter = view_model_lines_create_coordinates_converter(vm.lines)

	cursors_controller_init(
		&vm.cursor,
		vm.model,
		view_model_as_cursor_simple_model(vm),
		vm.coordinates_converter,
		&vm.cursor_config,
	)
	vm.view_layout = view_layout_create(
		vm.configuration,
		view_model_get_line_count(vm),
		get_custom_line_heights(vm),
		o.schedule_data,
		o.schedule_at_next_animation_frame,
	)
	base.store_add(&vm.listeners, base.subscribe(&vm.view_layout.scrollable.on_scroll, vm, on_did_scroll))
	base.store_add(
		&vm.listeners,
		base.subscribe(&vm.view_layout.on_did_content_size_change, vm, proc(data: rawptr, e: Content_Size_Changed_Event) {
			view_model_event_dispatcher_emit_outgoing_event(&(^View_Model)(data).event_dispatcher, e)
		}),
	)
	view_model_decorations_init(&vm.decorations, vm.editor_id, vm.model, vm.configuration, vm.lines, vm.coordinates_converter)

	register_model_events(vm)
	base.store_add(
		&vm.listeners,
		base.subscribe(&vm.configuration.on_did_change_fast, vm, proc(data: rawptr, e: Configuration_Changed_Event) {
			self := (^View_Model)(data)
			event := e
			collector := view_model_event_dispatcher_begin_emit_view_events(&self.event_dispatcher)
			on_configuration_changed(self, collector, &event)
			view_model_event_dispatcher_end_emit_view_events(&self.event_dispatcher)
		}),
	)
	base.store_add(
		&vm.listeners,
		base.subscribe(&minimap_tokens_color_tracker_get().on_did_change, vm, proc(data: rawptr, _: struct{}) {
			emit_single(data, View_Tokens_Colors_Changed_Event{})
		}),
	)
	base.store_add(
		&vm.listeners,
		base.subscribe(&o.theme_service.on_did_color_theme_change, vm, proc(data: rawptr, theme: ^platform.Color_Theme) {
			self := (^View_Model)(data)
			invalidate_decorations_color_cache(self)
			self.theme = editor_theme_create(theme)
			emit_single(self, View_Theme_Changed_Event{&self.theme})
		}),
	)

	update_configuration_view_line_count_now(vm)
	text_model_register_view_model(vm.model, vm)
	return vm
}

view_model_destroy :: proc(vm: ^View_Model) {
	context.allocator = vm.allocator
	// First remove listeners, as disposing the lines might end up sending model decoration changed events ... and we no longer
	// care about them ...
	base.store_destroy(&vm.listeners)
	base.run_once_scheduler_destroy(&vm.update_configuration_view_line_count)
	cursors_controller_destroy(&vm.cursor)
	view_layout_destroy(vm.view_layout)
	view_model_decorations_destroy(&vm.decorations)
	view_model_lines_destroy(vm.lines)
	viewport_start_destroy(&vm.viewport_start, vm.model)
	view_model_event_dispatcher_destroy(&vm.event_dispatcher)
	text_model_unregister_view_model(vm.model, vm)
	glyph_margin_lanes_model_destroy(&vm.glyph_lanes)
	hidden_areas_model_destroy(&vm.hidden_areas_model)
	cursor_configuration_destroy(&vm.cursor_config)
	free(vm)
}

// ---- pieces for the interfaces of other layers

// Valid while the view model lives.
view_model_as_cursor_simple_model :: proc(vm: ^View_Model) -> Cursor_Simple_Model {
	return {
		data = vm,
		get_line_count = proc(data: rawptr) -> int {return view_model_get_line_count((^View_Model)(data))},
		get_line_content = proc(data: rawptr, line_number: int, allocator := context.allocator) -> string16 {
			return view_model_get_line_content((^View_Model)(data), line_number, allocator)
		},
		get_line_min_column = proc(data: rawptr, line_number: int) -> int {
			return view_model_get_line_min_column((^View_Model)(data), line_number)
		},
		get_line_max_column = proc(data: rawptr, line_number: int) -> int {
			return view_model_get_line_max_column((^View_Model)(data), line_number)
		},
		get_line_first_non_whitespace_column = proc(data: rawptr, line_number: int) -> int {
			return view_model_get_line_first_non_whitespace_column((^View_Model)(data), line_number)
		},
		get_line_last_non_whitespace_column = proc(data: rawptr, line_number: int) -> int {
			return view_model_get_line_last_non_whitespace_column((^View_Model)(data), line_number)
		},
		normalize_position = proc(data: rawptr, position: Position, affinity: Position_Affinity) -> Position {
			return view_model_normalize_position((^View_Model)(data), position, affinity)
		},
		get_line_indent_column = proc(data: rawptr, line_number: int) -> int {
			return view_model_get_line_indent_column((^View_Model)(data), line_number)
		},
	}
}

// Valid while the view model lives.
view_model_as_screen_reader_simple_model :: proc(vm: ^View_Model) -> Screen_Reader_Simple_Model {
	return {
		data = vm,
		get_line_content = proc(data: rawptr, line_number: int, allocator := context.allocator) -> string16 {
			return view_model_get_line_content((^View_Model)(data), line_number, allocator)
		},
		get_line_count = proc(data: rawptr) -> int {return view_model_get_line_count((^View_Model)(data))},
		get_line_max_column = proc(data: rawptr, line_number: int) -> int {
			return view_model_get_line_max_column((^View_Model)(data), line_number)
		},
		get_value_in_range = proc(data: rawptr, range: Range, eol: End_Of_Line_Preference, allocator := context.allocator) -> string16 {
			return view_model_get_value_in_range((^View_Model)(data), range, eol, allocator)
		},
		get_value_length_in_range = proc(data: rawptr, range: Range, eol: End_Of_Line_Preference) -> int {
			return view_model_get_value_length_in_range((^View_Model)(data), range, eol)
		},
		modify_position = proc(data: rawptr, position: Position, offset: int) -> Position {
			return view_model_modify_position((^View_Model)(data), position, offset)
		},
	}
}

// ----

@(private = "file")
emit_single :: proc(data: rawptr, event: View_Event) {
	view_model_event_dispatcher_emit_single_view_event(&(^View_Model)(data).event_dispatcher, event)
}

@(private = "file")
create_cursor_config :: proc(vm: ^View_Model) -> Cursor_Configuration {
	return cursor_configuration_create(
		text_model_get_language_id(vm.model),
		text_model_get_options(vm.model),
		vm.configuration.options,
		vm.language_configuration_service,
	)
}

@(private = "file")
recreate_cursor_config :: proc(vm: ^View_Model) {
	context.allocator = vm.allocator
	cursor_configuration_destroy(&vm.cursor_config)
	vm.cursor_config = create_cursor_config(vm)
	cursors_controller_update_configuration(&vm.cursor, &vm.cursor_config)
}

// Borrowed; its content changes when options or the language change.
view_model_get_cursor_config :: proc(vm: ^View_Model) -> ^Cursor_Configuration {return &vm.cursor_config}

// `getEditorOption`: all options, borrowed until they change.
view_model_get_editor_options :: proc(vm: ^View_Model) -> ^Computed_Editor_Options {return vm.configuration.options}

view_model_create_line_breaks_computer :: proc(
	vm: ^View_Model,
	line_context: Maybe(Line_Breaks_Computer_Context) = nil,
) -> Line_Breaks_Computer {
	return view_model_lines_create_line_breaks_computer(vm.lines, line_context)
}

view_model_add_view_event_handler :: proc(vm: ^View_Model, event_handler: ^View_Event_Handler) {
	view_model_event_dispatcher_add_view_event_handler(&vm.event_dispatcher, event_handler)
}

view_model_remove_view_event_handler :: proc(vm: ^View_Model, event_handler: ^View_Event_Handler) {
	view_model_event_dispatcher_remove_view_event_handler(&vm.event_dispatcher, event_handler)
}

// Temporary, like the result of get_custom_line_heights_for_lines.
@(private = "file")
get_custom_line_heights :: proc(vm: ^View_Model) -> []Custom_Line_Height_Data {
	options := vm.configuration.options
	if !options.allow_variable_line_heights do return nil
	decorations := text_model_get_custom_line_heights_decorations(vm.model, vm.editor_id, context.temp_allocator)
	return custom_line_height_data_from_decorations(
		decorations,
		vm.coordinates_converter,
		int(options.line_height),
		context.temp_allocator,
	)
}

@(private = "file")
get_custom_line_heights_for_lines :: proc(vm: ^View_Model, from_line_number, to_line_number: int) -> []Custom_Line_Height_Data {
	options := vm.configuration.options
	if !options.allow_variable_line_heights do return nil
	model_range := Range{from_line_number, 1, to_line_number, text_model_get_line_max_column(vm.model, to_line_number)}
	decorations := text_model_get_custom_line_heights_decorations_in_range(
		vm.model,
		model_range,
		vm.editor_id,
		context.temp_allocator,
	)
	return custom_line_height_data_from_decorations(
		decorations,
		vm.coordinates_converter,
		int(options.line_height),
		context.temp_allocator,
	)
}

@(private = "file")
update_configuration_view_line_count_now :: proc(vm: ^View_Model) {
	vm.configuration.set_view_line_count(vm.configuration.data, view_model_lines_get_view_line_count(vm.lines))
}

@(private = "file")
set_visible_lines :: proc(vm: ^View_Model, stabilized: bool) {
	data := view_layout_get_lines_viewport_data(vm.view_layout, context.temp_allocator)
	ranges := to_model_visible_ranges(vm, full_view_lines(vm, data.start_line_number, data.end_line_number), context.temp_allocator)
	visible_lines := make([]Visible_Lines, len(ranges), context.temp_allocator)
	for r, i in ranges do visible_lines[i] = {r.start_line_number, r.end_line_number}
	vm.attached_view.set_visible_lines(vm.attached_view.data, visible_lines, stabilized)
}

// Call it when the user stopped scrolling.
view_model_visible_lines_stabilized :: proc(vm: ^View_Model) {set_visible_lines(vm, true)}

@(private = "file")
on_did_scroll :: proc(data: rawptr, e: base.Scroll_Event) {
	vm := (^View_Model)(data)
	if e.scroll_top_changed {
		set_visible_lines(vm, false)
		vm.viewport_start.is_valid = false
	}
	emit_single(vm, view_scroll_changed_event_create(e))
	view_model_event_dispatcher_emit_outgoing_event(
		&vm.event_dispatcher,
		scroll_changed_event_create(
			e.old_scroll_width,
			e.old_scroll_left,
			e.old_scroll_height,
			e.old_scroll_top,
			e.scroll_width,
			e.scroll_left,
			e.scroll_height,
			e.scroll_top,
		),
	)
}

view_model_set_has_focus :: proc(vm: ^View_Model, has_focus: bool) {
	vm.has_focus = has_focus
	cursors_controller_set_has_focus(&vm.cursor, has_focus)
	emit_single(vm, View_Focus_Changed_Event{has_focus})
	view_model_event_dispatcher_emit_outgoing_event(&vm.event_dispatcher, Focus_Changed_Event{!has_focus, has_focus})
}

view_model_set_has_widget_focus :: proc(vm: ^View_Model, has_widget_focus: bool) {
	event := Widget_Focus_Changed_Event{!has_widget_focus, has_widget_focus}
	view_model_event_dispatcher_emit_outgoing_event(&vm.event_dispatcher, event)
}

view_model_on_composition_start :: proc(vm: ^View_Model) {emit_single(vm, View_Composition_Start_Event{})}

view_model_on_composition_end :: proc(vm: ^View_Model) {emit_single(vm, View_Composition_End_Event{})}

// How model lines map to view lines has changed completely.
@(private = "file")
on_lines_reconstructed :: proc(vm: ^View_Model, collector: ^View_Model_Events_Collector) {
	view_model_events_collector_emit_view_event(collector, View_Flushed_Event{})
	on_line_mapping_changed(vm, collector)
	view_layout_on_flushed(vm.view_layout, view_model_get_line_count(vm), get_custom_line_heights(vm))
}

@(private = "file")
on_line_mapping_changed :: proc(vm: ^View_Model, collector: ^View_Model_Events_Collector) {
	view_model_events_collector_emit_view_event(collector, View_Line_Mapping_Changed_Event{})
	view_model_events_collector_emit_view_event(collector, view_decorations_changed_event_create(nil))
	cursors_controller_on_line_mapping_changed(&vm.cursor, collector)
	view_model_decorations_on_line_mapping_changed(&vm.decorations)
}

@(private = "file")
on_configuration_changed :: proc(vm: ^View_Model, collector: ^View_Model_Events_Collector, e: ^Configuration_Changed_Event) {
	context.allocator = vm.allocator
	stable_viewport := capture_stable_viewport(vm)
	options := vm.configuration.options
	if view_model_lines_set_wrapping_settings(
		vm.lines,
		options.font_info,
		options.wrapping_strategy,
		options.wrapping_info.wrapping_column,
		options.wrapping_indent,
		options.word_break,
		options.effective_fullwidth_character_width == .Two_Cells,
	) {
		on_lines_reconstructed(vm, collector)
		base.run_once_scheduler_schedule(&vm.update_configuration_view_line_count)
	}

	// Must read again all decorations due to filtering
	for option in ([?]Editor_Option{.Read_Only, .Render_Validation_Decorations}) {
		if !configuration_changed_event_has_changed(e, option) do continue
		view_model_decorations_reset(&vm.decorations)
		view_model_events_collector_emit_view_event(collector, view_decorations_changed_event_create(nil))
	}

	view_model_events_collector_emit_view_event(collector, View_Configuration_Changed_Event{e})
	view_layout_on_configuration_changed(vm.view_layout, e)
	recover_viewport_start(vm, stable_viewport)

	// Upstream asks CursorConfiguration.shouldRecreate first. Here the old options, whose strings are borrowed, may be gone.
	recreate_cursor_config(vm)
}

// Gets called directly by the text model, for all its view models before view_model_emit_content_change_event.
view_model_on_did_change_content_or_injected_text :: proc(vm: ^View_Model, e: Content_Or_Injected_Text_Changed_Event) {
	context.allocator = vm.allocator
	collector := view_model_event_dispatcher_begin_emit_view_events(&vm.event_dispatcher)
	apply_model_changes(vm, collector, e)
	view_model_event_dispatcher_end_emit_view_events(&vm.event_dispatcher)

	// Update the configuration and reset the centered view line
	viewport_start_was_valid := vm.viewport_start.is_valid
	vm.viewport_start.is_valid = false
	vm.configuration.set_model_line_count(vm.configuration.data, text_model_get_line_count(vm.model))
	update_configuration_view_line_count_now(vm)

	// Recover viewport
	if !vm.has_focus && text_model_get_attached_editor_count(vm.model) >= 2 && viewport_start_was_valid {
		if range, ok := text_model_get_tracked_range(vm.model, vm.viewport_start.model_tracked_range).?; ok {
			recover_viewport_start(vm, {range_get_start_position(range), vm.viewport_start.start_line_delta})
		}
	}
	set_visible_lines(vm, false)
}

@(private = "file")
Model_Lines :: struct {
	from_line_number: int,
	to_line_number:   int,
}

@(private = "file")
apply_model_changes :: proc(vm: ^View_Model, collector: ^View_Model_Events_Collector, e: Content_Or_Injected_Text_Changed_Event) {
	changes: []Model_Raw_Change
	version_id: Maybe(int)
	switch event in e {
	case Internal_Model_Content_Change_Event:
		changes = event.raw_content_changed_event.changes
		version_id = event.raw_content_changed_event.version_id
	case Model_Injected_Text_Changed_Event:
		changes = make([]Model_Raw_Change, len(event.changes), context.temp_allocator)
		for change, i in event.changes do changes[i] = change
	}

	// Do a first pass to compute line mappings, and a second pass to actually interpret them
	computer := view_model_lines_create_line_breaks_computer(vm.lines)
	for change in changes {
		#partial switch c in change {
		case Model_Raw_Lines_Inserted:
			for i in 0 ..< c.count do computer.add_request(computer.data, c.from_line_number_post_edit + i, nil)
		case Model_Raw_Line_Changed:
			computer.add_request(computer.data, c.line_number_post_edit, nil)
		}
	}
	line_breaks := computer.finalize(computer.data, context.temp_allocator)
	next_line_break := 0

	// Collect model line ranges that need custom line height computation. We defer this until after the loop because the
	// coordinates converter relies on projections that may not yet reflect all changes in the batch.
	line_height_ranges := make([dynamic]Model_Lines, context.temp_allocator)
	had_other_model_change := false
	had_line_change_that_changed_mapping := false

	on_deleted :: proc(vm: ^View_Model, collector: ^View_Model_Events_Collector, event: View_Lines_Deleted_Event) {
		view_model_events_collector_emit_view_event(collector, event)
		view_layout_on_lines_deleted(vm.view_layout, event.from_line_number, event.to_line_number)
	}
	on_inserted :: proc(vm: ^View_Model, collector: ^View_Model_Events_Collector, event: View_Lines_Inserted_Event) {
		view_model_events_collector_emit_view_event(collector, event)
		view_layout_on_lines_inserted(vm.view_layout, event.from_line_number, event.to_line_number)
	}

	for change in changes {
		switch c in change {
		case Model_Raw_Flush:
			view_model_lines_on_model_flushed(vm.lines)
			view_model_events_collector_emit_view_event(collector, View_Flushed_Event{})
			view_model_decorations_reset(&vm.decorations)
			view_layout_on_flushed(vm.view_layout, view_model_get_line_count(vm), get_custom_line_heights(vm))
			had_other_model_change = true

		case Model_Raw_Lines_Deleted:
			event, ok := view_model_lines_on_model_lines_deleted(vm.lines, version_id, c.from_line_number, c.to_line_number).?
			if ok {
				on_deleted(vm, collector, event)
				append(&line_height_ranges, Model_Lines{c.last_untouched_line_post_edit, c.last_untouched_line_post_edit})
			}
			had_other_model_change = true

		case Model_Raw_Lines_Inserted:
			inserted := line_breaks[next_line_break:next_line_break + c.count]
			next_line_break += c.count
			to_line_number := c.from_line_number + c.count - 1
			event, ok := view_model_lines_on_model_lines_inserted(vm.lines, version_id, c.from_line_number, to_line_number, inserted).?
			if ok {
				on_inserted(vm, collector, event)
				append(&line_height_ranges, Model_Lines{c.from_line_number_post_edit, c.from_line_number_post_edit + c.count - 1})
			}
			had_other_model_change = true

		case Model_Raw_Line_Changed:
			result := view_model_lines_on_model_line_changed(vm.lines, version_id, c.line_number, line_breaks[next_line_break])
			next_line_break += 1
			had_line_change_that_changed_mapping = result.line_mapping_changed
			lines := Model_Lines{c.line_number_post_edit, c.line_number_post_edit}
			if event, ok := result.changed.?; ok do view_model_events_collector_emit_view_event(collector, event)
			if event, ok := result.inserted.?; ok {
				on_inserted(vm, collector, event)
				append(&line_height_ranges, lines)
			}
			if event, ok := result.deleted.?; ok {
				on_deleted(vm, collector, event)
				append(&line_height_ranges, lines)
			}

		case Model_Raw_EOL_Changed:
		// Nothing to do. The new version will be accepted below
		}
	}
	if id, ok := version_id.?; ok do view_model_lines_accept_version_id(vm.lines, id)

	// Apply deferred custom line heights now that projections are stable
	if len(line_height_ranges) > 0 && vm.configuration.options.allow_variable_line_heights {
		Data :: struct {
			vm:     ^View_Model,
			ranges: []Model_Lines,
		}
		data := Data{vm, line_height_ranges[:]}
		view_layout_change_special_line_heights(
			vm.view_layout,
			&data,
			proc(raw: rawptr, accessor: ^Line_Height_Change_Accessor) {
				d := (^Data)(raw)
				for r in d.ranges {
					for h in get_custom_line_heights_for_lines(d.vm, r.from_line_number, r.to_line_number) {
						accessor.insert_or_change_custom_line_height(
							accessor.data,
							h.decoration_id,
							h.start_line_number,
							h.end_line_number,
							h.line_height,
						)
					}
				}
			},
		)
	}
	view_layout_on_height_maybe_changed(vm.view_layout)

	if !had_other_model_change && had_line_change_that_changed_mapping do on_line_mapping_changed(vm, collector)
}

// Gets called directly by the text model, after all its view models know the new lines.
view_model_emit_content_change_event :: proc(vm: ^View_Model, e: Content_Or_Injected_Text_Changed_Event) {
	context.allocator = vm.allocator
	collector := view_model_event_dispatcher_begin_emit_view_events(&vm.event_dispatcher)
	if event, ok := e.(Internal_Model_Content_Change_Event); ok {
		view_model_events_collector_emit_outgoing_event(collector, event.content_changed_event)
	}
	cursors_controller_on_model_content_changed(&vm.cursor, collector, e)
	view_model_event_dispatcher_end_emit_view_events(&vm.event_dispatcher)
}

@(private = "file")
register_model_events :: proc(vm: ^View_Model) {
	options := vm.configuration.options
	model := vm.model
	if options.allow_variable_line_heights {
		base.store_add(&vm.listeners, base.subscribe(&model.on_did_change_line_height, vm, on_model_line_height_changed))
	}
	if options.effective_allow_variable_fonts {
		base.store_add(&vm.listeners, base.subscribe(&model.on_did_change_font, vm, proc(data: rawptr, e: Model_Font_Changed_Event) {
			self := (^View_Model)(data)
			filtered := make([dynamic]Model_Font_Changed, context.temp_allocator)
			for change in e.changes do if change.owner_id == self.editor_id || change.owner_id == 0 do append(&filtered, change)
			// recreate the model event using the filtered changes
			if len(filtered) == 0 do return
			view_model_event_dispatcher_emit_outgoing_event(&self.event_dispatcher, Model_Font_Changed_Event{filtered[:]})
		}))
	}
	base.store_add(&vm.listeners, base.subscribe(&model.on_did_change_tokens, vm, on_model_tokens_changed))
	base.store_add(
		&vm.listeners,
		base.subscribe(
			&model.on_did_change_language_configuration,
			vm,
			proc(data: rawptr, e: Model_Language_Configuration_Changed_Event) {
				self := (^View_Model)(data)
				emit_single(self, View_Language_Configuration_Event{})
				recreate_cursor_config(self)
				view_model_event_dispatcher_emit_outgoing_event(&self.event_dispatcher, e)
			},
		),
	)
	base.store_add(
		&vm.listeners,
		base.subscribe(&model.on_did_change_language, vm, proc(data: rawptr, e: Model_Language_Changed_Event) {
			self := (^View_Model)(data)
			recreate_cursor_config(self)
			view_model_event_dispatcher_emit_outgoing_event(&self.event_dispatcher, e)
		}),
	)
	base.store_add(&vm.listeners, base.subscribe(&model.on_did_change_options, vm, on_model_options_changed))
	base.store_add(
		&vm.listeners,
		base.subscribe(&model.on_did_change_decorations, vm, proc(data: rawptr, e: Model_Decorations_Changed_Event) {
			self := (^View_Model)(data)
			view_model_decorations_on_model_decorations_changed(&self.decorations)
			emit_single(self, view_decorations_changed_event_create(e))
			view_model_event_dispatcher_emit_outgoing_event(&self.event_dispatcher, e)
		}),
	)
}

@(private = "file")
on_model_line_height_changed :: proc(data: rawptr, e: Model_Line_Height_Changed_Event) {
	Data :: struct {
		vm:      ^View_Model,
		changes: []Model_Line_Height_Changed,
	}
	vm := (^View_Model)(data)
	context.allocator = vm.allocator
	filtered := make([dynamic]Model_Line_Height_Changed, context.temp_allocator)
	for change in e.changes do if change.owner_id == vm.editor_id || change.owner_id == 0 do append(&filtered, change)

	d := Data{vm, filtered[:]}
	view_layout_change_special_line_heights(vm.view_layout, &d, proc(raw: rawptr, accessor: ^Line_Height_Change_Accessor) {
		self := (^Data)(raw).vm
		converter := self.coordinates_converter
		for change in (^Data)(raw).changes {
			line_number := change.line_number
			multiplier, has_multiplier := change.line_height_multiplier.?
			if !has_multiplier {
				accessor.remove_custom_line_height(accessor.data, change.decoration_id)
				continue
			}
			view_range := converter.convert_model_range_to_view_range(
				converter.data,
				{line_number, 1, line_number, text_model_get_line_max_column(self.model, line_number)},
			)
			accessor.insert_or_change_custom_line_height(
				accessor.data,
				change.decoration_id,
				view_range.start_line_number,
				view_range.end_line_number,
				multiplier * self.configuration.options.line_height,
			)
		}
	})
	// recreate the model event using the filtered changes
	if len(filtered) > 0 {
		view_model_event_dispatcher_emit_outgoing_event(&vm.event_dispatcher, Model_Line_Height_Changed_Event{filtered[:]})
	}
}

@(private = "file")
on_model_tokens_changed :: proc(data: rawptr, e: Model_Tokens_Changed_Event) {
	vm := (^View_Model)(data)
	view_ranges := make([]Line_Number_Range, len(e.ranges), context.temp_allocator)
	for r, i in e.ranges {
		end := Position{r.to_line_number, text_model_get_line_max_column(vm.model, r.to_line_number)}
		view_ranges[i] = {to_view_position(vm, {r.from_line_number, 1}).line_number, to_view_position(vm, end).line_number}
	}
	emit_single(vm, View_Tokens_Changed_Event{view_ranges})
	view_model_event_dispatcher_emit_outgoing_event(&vm.event_dispatcher, e)
}

@(private = "file")
on_model_options_changed :: proc(data: rawptr, e: Model_Options_Changed_Event) {
	vm := (^View_Model)(data)
	context.allocator = vm.allocator
	// A tab size change causes a line mapping changed event => all view parts will repaint OK, no further event needed here
	if view_model_lines_set_tab_size(vm.lines, text_model_get_options(vm.model).tab_size) {
		collector := view_model_event_dispatcher_begin_emit_view_events(&vm.event_dispatcher)
		on_lines_reconstructed(vm, collector)
		view_model_event_dispatcher_end_emit_view_events(&vm.event_dispatcher)
		base.run_once_scheduler_schedule(&vm.update_configuration_view_line_count)
	}
	recreate_cursor_config(vm)
	view_model_event_dispatcher_emit_outgoing_event(&vm.event_dispatcher, e)
}

@(private = "file")
to_view_position :: proc(vm: ^View_Model, position: Position) -> Position {
	return vm.coordinates_converter.convert_model_position_to_view_position(vm.coordinates_converter.data, position)
}

@(private = "file")
to_model_position :: proc(vm: ^View_Model, position: Position) -> Position {
	return vm.coordinates_converter.convert_view_position_to_model_position(vm.coordinates_converter.data, position)
}

@(private = "file")
to_model_range :: proc(vm: ^View_Model, range: Range) -> Range {
	return vm.coordinates_converter.convert_view_range_to_model_range(vm.coordinates_converter.data, range)
}

// ok is false if fonts cannot vary. The size (CSS) belongs to the caller.
view_model_get_font_size_at_position :: proc(
	vm: ^View_Model,
	position: Position,
	allocator := context.allocator,
) -> (
	font_size: string,
	ok: bool,
) {
	options := vm.configuration.options
	if !options.effective_allow_variable_fonts do return
	decorations := text_model_get_font_decorations_in_range(
		vm.model,
		range_from_positions(position),
		vm.editor_id,
		context.temp_allocator,
	)
	for d in decorations do if d.options.font_size != "" do return strings.clone(d.options.font_size, allocator), true
	return fmt.aprintf("%vpx", options.font_info.font_size, allocator = allocator), true
}

// `source` identifies who hides the lines; ranges of different sources are merged. The ranges are sorted and are copied.
// With `force_update`, the hidden areas are set even if the new ranges are the same as the previous ranges. This is because the
// model might have changed, which resets the hidden areas, but not the last cached value.
view_model_set_hidden_areas :: proc(vm: ^View_Model, ranges: []Range, source: rawptr = nil, force_update := false) {
	context.allocator = vm.allocator
	merged, changed := hidden_areas_model_set(&vm.hidden_areas_model, source, ranges)
	if !changed && !force_update do return

	stable_viewport := capture_stable_viewport(vm)
	collector := view_model_event_dispatcher_begin_emit_view_events(&vm.event_dispatcher)
	line_mapping_changed := view_model_lines_set_hidden_areas(vm.lines, merged)
	if line_mapping_changed {
		on_lines_reconstructed(vm, collector)
		view_layout_on_height_maybe_changed(vm.view_layout)
	}
	first_line_is_hidden := false
	if first, ok := stable_viewport.viewport_start_model_position.?; ok {
		for r in merged {
			if r.start_line_number <= first.line_number && first.line_number <= r.end_line_number do first_line_is_hidden = true
		}
	}
	if !first_line_is_hidden do recover_viewport_start(vm, stable_viewport)
	view_model_event_dispatcher_end_emit_view_events(&vm.event_dispatcher)

	base.run_once_scheduler_schedule(&vm.update_configuration_view_line_count)
	if line_mapping_changed do view_model_event_dispatcher_emit_outgoing_event(&vm.event_dispatcher, Hidden_Areas_Changed_Event{})
}

// The range of whole view lines.
@(private = "file")
full_view_lines :: proc(vm: ^View_Model, start_line_number, end_line_number: int) -> Range {
	return range_create(
		start_line_number,
		view_model_get_line_min_column(vm, start_line_number),
		end_line_number,
		view_model_get_line_max_column(vm, end_line_number),
	)
}

// In model coordinates. Owned by the caller.
view_model_get_visible_ranges_plus_viewport_above_below :: proc(vm: ^View_Model, allocator := context.allocator) -> []Range {
	options := vm.configuration.options
	lines_around := max(20, int(math.floor(f64(options.layout_info.height) / options.line_height + 0.5)))
	data := view_layout_get_lines_viewport_data(vm.view_layout, context.temp_allocator)
	start := max(1, data.completely_visible_start_line_number - lines_around)
	end := min(view_model_get_line_count(vm), data.completely_visible_end_line_number + lines_around)
	return to_model_visible_ranges(vm, full_view_lines(vm, start, end), allocator)
}

// In model coordinates. Owned by the caller.
view_model_get_visible_ranges :: proc(vm: ^View_Model, allocator := context.allocator) -> []Range {
	return to_model_visible_ranges(vm, view_model_get_completely_visible_view_range(vm), allocator)
}

// Owned by the caller.
view_model_get_hidden_areas :: proc(vm: ^View_Model, allocator := context.allocator) -> []Range {
	return view_model_lines_get_hidden_areas(vm.lines, allocator)
}

@(private = "file")
to_model_visible_ranges :: proc(vm: ^View_Model, visible_view_range: Range, allocator := context.allocator) -> []Range {
	visible := to_model_range(vm, visible_view_range)
	hidden_areas := view_model_lines_get_hidden_areas(vm.lines, context.temp_allocator)
	result := make([dynamic]Range, 0, 1, allocator)
	if len(hidden_areas) == 0 {
		append(&result, visible)
		return result[:]
	}
	start := range_get_start_position(visible)
	end := range_get_end_position(visible)
	for hidden in hidden_areas {
		if hidden.end_line_number < start.line_number || hidden.start_line_number > end.line_number do continue
		if start.line_number < hidden.start_line_number {
			last := hidden.start_line_number - 1
			append(&result, range_create(start.line_number, start.column, last, text_model_get_line_max_column(vm.model, last)))
		}
		start = {hidden.end_line_number + 1, 1}
	}
	if position_is_before(start, end) do append(&result, range_from_positions(start, end))
	return result[:]
}

view_model_get_completely_visible_view_range :: proc(vm: ^View_Model) -> Range {
	data := view_layout_get_lines_viewport_data(vm.view_layout, context.temp_allocator)
	return full_view_lines(vm, data.completely_visible_start_line_number, data.completely_visible_end_line_number)
}

view_model_get_completely_visible_view_range_at_scroll_top :: proc(vm: ^View_Model, scroll_top: f64) -> Range {
	data := view_layout_get_lines_viewport_data_at_scroll_top(vm.view_layout, scroll_top, context.temp_allocator)
	return full_view_lines(vm, data.completely_visible_start_line_number, data.completely_visible_end_line_number)
}

// Applies `cursorSurroundingLines` and `stickyScroll` padding to the given view range.
view_model_get_view_range_with_cursor_padding :: proc(vm: ^View_Model, view_range: Range) -> Range {
	options := vm.configuration.options
	sticky_lines := options.sticky_scroll.enabled ? options.sticky_scroll.max_line_count : 0
	start, end := view_range.start_line_number, view_range.end_line_number
	padding := min(max(options.cursor_surrounding_lines, sticky_lines), (end - start + 1) / 2)
	start += padding
	end -= max(0, padding - 1)
	if padding == 0 || start > end do return view_range
	return full_view_lines(vm, start, end)
}

view_model_save_state :: proc(vm: ^View_Model) -> View_State {
	state := view_layout_save_state(vm.view_layout)
	first_line := view_layout_get_line_number_at_vertical_offset(vm.view_layout, state.scroll_top)
	return {
		scroll_left              = state.scroll_left,
		first_position           = to_model_position(vm, {first_line, view_model_get_line_min_column(vm, first_line)}),
		first_position_delta_top = view_layout_get_vertical_offset_for_line_number(vm.view_layout, first_line) - state.scroll_top,
	}
}

view_model_reduce_restore_state :: proc(vm: ^View_Model, state: View_State) -> (scroll_left, scroll_top: f64) {
	if state.first_position == {} {
		// This is a view state serialized by an older version
		return state.scroll_left, state.scroll_top_without_view_zones.? or_else 0
	}
	view_position := to_view_position(vm, text_model_validate_position(vm.model, state.first_position))
	top := view_layout_get_vertical_offset_for_line_number(vm.view_layout, view_position.line_number)
	return state.scroll_left, top - state.first_position_delta_top
}

view_model_get_line_count :: proc(vm: ^View_Model) -> int {
	return view_model_lines_get_view_line_count(vm.lines)
}

// Gives a hint that a lot of requests are about to come in for these line numbers.
view_model_set_viewport :: proc(vm: ^View_Model, start_line_number, end_line_number, centered_line_number: int) {
	viewport_start_update(vm, start_line_number)
}

view_model_get_active_indent_guide :: proc(vm: ^View_Model, line_number, min_line_number, max_line_number: int) -> Active_Indent_Guide_Info {
	return view_model_lines_get_active_indent_guide(vm.lines, line_number, min_line_number, max_line_number)
}

// Owned by the caller.
view_model_get_lines_indent_guides :: proc(vm: ^View_Model, start_line_number, end_line_number: int, allocator := context.allocator) -> []int {
	return view_model_lines_get_view_lines_indent_guides(vm.lines, start_line_number, end_line_number, allocator)
}

// Everything is allocated with `allocator`.
view_model_get_bracket_guides_in_range_by_line :: proc(
	vm: ^View_Model,
	start_line_number, end_line_number: int,
	active_position: Maybe(Position),
	options: Bracket_Guide_Options,
	allocator := context.allocator,
) -> [][]Indent_Guide {
	return view_model_lines_get_view_lines_bracket_guides(
		vm.lines,
		start_line_number,
		end_line_number,
		active_position,
		options,
		allocator,
	)
}

// Owned by the caller.
view_model_get_line_content :: proc(vm: ^View_Model, line_number: int, allocator := context.allocator) -> string16 {
	return view_model_lines_get_view_line_content(vm.lines, line_number, allocator)
}

view_model_get_line_length :: proc(vm: ^View_Model, line_number: int) -> int {
	return view_model_lines_get_view_line_length(vm.lines, line_number)
}

view_model_get_line_min_column :: proc(vm: ^View_Model, line_number: int) -> int {
	return view_model_lines_get_view_line_min_column(vm.lines, line_number)
}

view_model_get_line_max_column :: proc(vm: ^View_Model, line_number: int) -> int {
	return view_model_lines_get_view_line_max_column(vm.lines, line_number)
}

// 0 if the line is blank.
view_model_get_line_first_non_whitespace_column :: proc(vm: ^View_Model, line_number: int) -> int {
	return base.first_non_whitespace_index(view_model_get_line_content(vm, line_number, context.temp_allocator)) + 1
}

// 0 if the line is blank.
view_model_get_line_last_non_whitespace_column :: proc(vm: ^View_Model, line_number: int) -> int {
	result := base.last_non_whitespace_index(view_model_get_line_content(vm, line_number, context.temp_allocator))
	return result == -1 ? 0 : result + 2
}

// Owned by the caller.
view_model_get_minimap_decorations_in_range :: proc(vm: ^View_Model, range: Range, allocator := context.allocator) -> []View_Model_Decoration {
	return view_model_decorations_get_minimap_decorations_in_range(&vm.decorations, range, allocator)
}

// Borrowed until decorations are requested for another viewport or change.
view_model_get_decorations_in_viewport :: proc(vm: ^View_Model, visible_range: Range) -> []View_Model_Decoration {
	return view_model_decorations_get_decorations_viewport_data(&vm.decorations, visible_range).decorations
}

view_model_get_injected_text_at :: proc(vm: ^View_Model, view_position: Position) -> Maybe(Injected_Text) {
	return view_model_lines_get_injected_text_at(vm.lines, view_position)
}

@(private = "file")
text_direction_from_decorations :: proc(line_number: int, decorations: []View_Model_Decoration) -> Text_Direction {
	rtl_count := 0
	for d in decorations {
		if d.range.start_line_number > line_number || d.range.end_line_number < line_number do continue
		direction := d.options.text_direction.? or_continue
		rtl_count += direction == .RTL ? 1 : -1
	}
	return rtl_count > 0 ? .RTL : .LTR
}

view_model_get_text_direction :: proc(vm: ^View_Model, line_number: int) -> Text_Direction {
	collection := view_model_decorations_get_decorations_on_line(
		&vm.decorations,
		line_number,
		allocator = context.temp_allocator,
	)
	return text_direction_from_decorations(line_number, collection.decorations)
}

// The data is either allocated with `allocator` (use an arena or the temp allocator) or borrowed from the cache of the viewport's
// decorations, so it is only valid until these change.
view_model_get_viewport_view_line_rendering_data :: proc(
	vm: ^View_Model,
	visible_range: Range,
	line_number: int,
	allocator := context.allocator,
) -> View_Line_Rendering_Data {
	collection := view_model_decorations_get_decorations_viewport_data(&vm.decorations, visible_range)
	index := line_number - visible_range.start_line_number
	return line_rendering_data(
		vm,
		line_number,
		collection.inline_decorations[index],
		collection.has_variable_fonts[index],
		collection.decorations,
		allocator,
	)
}

// Everything is allocated with `allocator`; use an arena or the temp allocator.
view_model_get_view_line_rendering_data :: proc(vm: ^View_Model, line_number: int, allocator := context.allocator) -> View_Line_Rendering_Data {
	collection := view_model_decorations_get_decorations_on_line(&vm.decorations, line_number, allocator = allocator)
	return line_rendering_data(
		vm,
		line_number,
		collection.inline_decorations[0],
		collection.has_variable_fonts[0],
		collection.decorations,
		allocator,
	)
}

@(private = "file")
line_rendering_data :: proc(
	vm: ^View_Model,
	line_number: int,
	inline_decorations: []Inline_Decoration,
	has_variable_fonts: bool,
	decorations: []View_Model_Decoration,
	allocator := context.allocator,
) -> View_Line_Rendering_Data {
	line := view_model_lines_get_view_line_data(vm.lines, line_number, allocator)
	all_inline_decorations := inline_decorations
	if len(line.inline_decorations) > 0 {
		all_inline_decorations = slice.concatenate([][]Inline_Decoration{inline_decorations, line.inline_decorations}, allocator)
	}
	return view_line_rendering_data_create(
		line.min_column,
		line.max_column,
		line.content,
		line.continues_with_wrapped_line,
		text_model_might_contain_rtl(vm.model),
		text_model_might_contain_non_basic_ascii(vm.model),
		line.tokens,
		all_inline_decorations,
		get_tab_size(vm),
		line.start_visible_column,
		text_direction_from_decorations(line_number, decorations),
		has_variable_fonts,
	)
}

@(private = "file")
get_tab_size :: proc(vm: ^View_Model) -> int {return text_model_get_options(vm.model).tab_size}

// Everything is allocated with `allocator`; use an arena or the temp allocator.
view_model_get_view_line_data :: proc(vm: ^View_Model, line_number: int, allocator := context.allocator) -> View_Line_Data {
	return view_model_lines_get_view_line_data(vm.lines, line_number, allocator)
}

view_model_get_view_line_continues_with_wrapped_line :: proc(vm: ^View_Model, line_number: int) -> bool {
	return view_model_lines_get_view_line_continues_with_wrapped_line(vm.lines, line_number)
}

// Everything is allocated with `allocator`; use an arena or the temp allocator.
view_model_get_minimap_lines_rendering_data :: proc(
	vm: ^View_Model,
	start_line_number, end_line_number: int,
	needed: []bool,
	allocator := context.allocator,
) -> Minimap_Lines_Rendering_Data {
	return {get_tab_size(vm), view_model_lines_get_view_lines_data(vm.lines, start_line_number, end_line_number, needed, allocator)}
}

// One group per colour, in the order in which the colours are found. Free the result with overview_ruler_decorations_groups_destroy.
view_model_get_all_overview_ruler_decorations :: proc(
	vm: ^View_Model,
	theme: Editor_Theme,
	allocator := context.allocator,
) -> []Overview_Ruler_Decorations_Group {
	options := vm.configuration.options
	decorations := text_model_get_overview_ruler_decorations(
		vm.model,
		vm.editor_id,
		filter_validation_decorations(options),
		filter_font_decorations(options),
		context.temp_allocator,
	)
	groups := make([dynamic]Overview_Ruler_Decorations_Group, allocator)
	by_color := make(map[string]int, context.temp_allocator)
	converter := vm.coordinates_converter
	for d in decorations {
		overview_ruler := d.options.overview_ruler
		if overview_ruler == nil || int(overview_ruler.position) == 0 do continue
		lane := int(overview_ruler.position)
		color := model_decoration_overview_ruler_options_get_color(overview_ruler, theme.value)
		start := converter.get_view_line_number_of_model_position(converter.data, d.range.start_line_number, d.range.start_column)
		end := converter.get_view_line_number_of_model_position(converter.data, d.range.end_line_number, d.range.end_column)

		index, found := by_color[color]
		if !found {
			index = len(groups)
			group := Overview_Ruler_Decorations_Group{strings.clone(color, allocator), d.options.z_index, make([dynamic]int, allocator)}
			by_color[group.color] = index
			append(&groups, group)
		} else {
			data := groups[index].data[:]
			previous_end := &data[len(data) - 1]
			if data[len(data) - 3] == lane && previous_end^ + 1 >= start {
				// merge into prev
				previous_end^ = max(previous_end^, end)
				continue
			}
		}
		append(&groups[index].data, lane, start, end)
	}
	return groups[:]
}

overview_ruler_decorations_groups_destroy :: proc(groups: []Overview_Ruler_Decorations_Group, allocator := context.allocator) {
	for g in groups {
		delete(g.color, allocator)
		delete(g.data)
	}
	delete(groups, allocator)
}

@(private = "file")
invalidate_decorations_color_cache :: proc(vm: ^View_Model) {
	for d in text_model_get_overview_ruler_decorations(vm.model, allocator = context.temp_allocator) {
		if d.options.overview_ruler != nil do model_decoration_overview_ruler_options_invalidate_cached_color(d.options.overview_ruler)
		if d.options.minimap != nil do model_decoration_minimap_options_invalidate_cached_color(d.options.minimap)
	}
}

// Owned by the caller.
view_model_get_value_in_range :: proc(vm: ^View_Model, range: Range, eol: End_Of_Line_Preference, allocator := context.allocator) -> string16 {
	return text_model_get_value_in_range(vm.model, to_model_range(vm, range), eol, allocator)
}

view_model_get_value_length_in_range :: proc(vm: ^View_Model, range: Range, eol: End_Of_Line_Preference) -> int {
	return text_model_get_value_length_in_range(vm.model, to_model_range(vm, range), eol)
}

view_model_modify_position :: proc(vm: ^View_Model, position: Position, offset: int) -> Position {
	return to_view_position(vm, text_model_modify_position(vm.model, to_model_position(vm, position), offset))
}

view_model_deduce_model_position_relative_to_view_position :: proc(
	vm: ^View_Model,
	view_anchor_position: Position,
	delta_offset, line_feed_cnt: int,
) -> Position {
	delta := delta_offset
	// If the model uses CRLF, the delta must take that into account
	if len(text_model_get_eol(vm.model)) == 2 do delta += delta < 0 ? -line_feed_cnt : line_feed_cnt
	anchor_offset := text_model_get_offset_at(vm.model, to_model_position(vm, view_anchor_position))
	return text_model_get_position_at(vm.model, anchor_offset + delta)
}

// One text per range. Upstream gives a single string instead of an array when there is one text, and "" when there is none.
Plain_Text_To_Copy :: struct {
	source_ranges: []Range,
	source_text:   []string16,
}

plain_text_to_copy_destroy :: proc(p: Plain_Text_To_Copy, allocator := context.allocator) {
	for text in p.source_text do base.text_delete_utf16(text, allocator)
	delete(p.source_text, allocator)
	delete(p.source_ranges, allocator)
}

// Free the result with plain_text_to_copy_destroy.
view_model_get_plain_text_to_copy :: proc(
	vm: ^View_Model,
	model_ranges: []Range,
	empty_selection_clipboard, force_crlf: bool,
	allocator := context.allocator,
) -> Plain_Text_To_Copy {
	model := vm.model
	sorted := slice.clone(model_ranges, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: Range) -> bool {return range_compare_ranges_using_starts(a, b) < 0})

	ranges := make([dynamic]Range, 0, len(sorted), allocator)
	texts := make([dynamic]string16, 0, len(sorted), allocator)
	eol: End_Of_Line_Preference = force_crlf ? .CRLF : .Text_Defined
	previous_line_number := 0
	for r in sorted {
		line_number := r.start_line_number
		if !range_is_empty(r) {
			append(&ranges, r)
			append(&texts, text_model_get_value_in_range(model, r, eol, allocator))
		} else if empty_selection_clipboard && line_number != previous_line_number {
			// An empty selection copies its line
			line := Range {
				line_number,
				text_model_get_line_min_column(model, line_number),
				line_number,
				text_model_get_line_max_column(model, line_number),
			}
			new_line: string16 = force_crlf ? "\r\n" : text_model_get_eol(model)
			text := text_model_get_value_in_range(model, line, eol, context.temp_allocator)
			append(&ranges, line)
			append(&texts, base.text_join([]string16{text, new_line}, "", allocator))
		}
		previous_line_number = line_number
	}
	return {ranges[:], texts[:]}
}

Rich_Text_To_Copy :: struct {
	html: string,
	mode: string, // language id, borrowed
}

// ok = false if there is nothing to copy as rich text. `html` belongs to the caller.
view_model_get_rich_text_to_copy :: proc(
	vm: ^View_Model,
	model_ranges: []Range,
	empty_selection_clipboard: bool,
	allocator := context.allocator,
) -> (
	result: Rich_Text_To_Copy,
	ok: bool,
) {
	language_id := text_model_get_language_id(vm.model)
	if language_id == PLAINTEXT_LANGUAGE_ID do return
	if len(model_ranges) != 1 do return // no multiple selection support at this time
	range := model_ranges[0]
	if range_is_empty(range) {
		if !empty_selection_clipboard do return // nothing to copy
		line_number := range.start_line_number
		range = {
			line_number,
			text_model_get_line_min_column(vm.model, line_number),
			line_number,
			text_model_get_line_max_column(vm.model, line_number),
		}
	}

	font_info := &vm.configuration.options.font_info
	color_map := get_color_map()
	font_family: string = EDITOR_FONT_DEFAULT_FAMILY
	if !strings.contains_any(font_info.font_family, ":;\\/<>") && font_info.font_family != EDITOR_FONT_DEFAULT_FAMILY {
		family, _ := strings.replace_all(font_info.font_family, "\"", "'", context.temp_allocator)
		has_quotes_or_is_list := strings.contains_any(family, ",'")
		quote := !has_quotes_or_is_list && strings.contains_any(family, "+ ") ? "'" : ""
		font_family = fmt.tprintf("%s%s%s, %s", quote, family, quote, EDITOR_FONT_DEFAULT_FAMILY)
	}
	sb := strings.builder_make(allocator)
	fmt.sbprintf(
		&sb,
		`<div style="color: %s;background-color: %s;font-family: %s;font-weight: %s;font-size: %vpx;line-height: %vpx;white-space: pre;">`,
		color_map[COLOR_ID_DEFAULT_FOREGROUND],
		color_map[COLOR_ID_DEFAULT_BACKGROUND],
		font_family,
		font_info.font_weight,
		font_info.font_size,
		font_info.line_height,
	)
	write_html_to_copy(vm, &sb, range, color_map)
	strings.write_string(&sb, "</div>")
	return {strings.to_string(sb), language_id}, true
}

@(private = "file")
write_html_to_copy :: proc(vm: ^View_Model, sb: ^strings.Builder, range: Range, color_map: []string) {
	tab_size := get_tab_size(vm)
	when base.IS_LINUX {
		// Some rich-text importers ignore CSS white-space; <pre> preserves spaces without inserting non-breaking characters.
		strings.write_string(sb, `<pre data-vscode-editor-copy="true" style="margin: 0; font: inherit;">`)
	}
	for line_number in range.start_line_number ..= range.end_line_number {
		tokens := tokenization_text_model_part_get_line_tokens(vm.model.tokenization, line_number)
		content := line_tokens_get_line_content(tokens)
		start_offset := line_number == range.start_line_number ? range.start_column - 1 : 0
		end_offset := line_number == range.end_line_number ? range.end_column - 1 : len(content)
		when base.IS_LINUX {
			if line_number > range.start_line_number do strings.write_byte(sb, '\n')
		} else {
			if len(content) == 0 {
				strings.write_string(sb, "<br>")
				continue
			}
		}
		html := tokenize_line_to_html(
			content,
			line_tokens_inflate(tokens),
			color_map,
			start_offset,
			end_offset,
			tab_size,
			base.IS_WINDOWS,
			base.IS_LINUX ? "span" : "div",
			context.temp_allocator,
		)
		strings.write_string(sb, html)
	}
	when base.IS_LINUX {
		// Copying a blank line without a selection leaves the expanded range empty.
		if range_is_empty(range) do strings.write_byte(sb, '\n')
		strings.write_string(sb, "</pre>")
	}
}

// CSS colours by Color_Id, in temporary memory.
@(private = "file")
get_color_map :: proc() -> []string {
	colors := tokenization_registry_get_color_map(&tokenization_registry)
	result := make([]string, max(len(colors), int(COLOR_ID_DEFAULT_BACKGROUND) + 1), context.temp_allocator)
	// Upstream writes "undefined" for colours that are missing when there is no colour map.
	for &color in result do color = "#000000"
	for i in 1 ..< len(colors) do result[i] = base.color_css_format_hex(colors[i], context.temp_allocator)
	return result
}

// ---- cursor operations
//
// Cursor states and selections that are returned belong to the caller.

view_model_get_primary_cursor_state :: proc(vm: ^View_Model) -> Cursor_State {
	return cursors_controller_get_primary_cursor_state(&vm.cursor)
}

view_model_get_last_added_cursor_index :: proc(vm: ^View_Model) -> int {
	return cursors_controller_get_last_added_cursor_index(&vm.cursor)
}

view_model_get_cursor_states :: proc(vm: ^View_Model, allocator := context.allocator) -> []Cursor_State {
	return cursors_controller_get_cursor_states(&vm.cursor, allocator)
}

// Returns whether something changed.
view_model_set_cursor_states :: proc(
	vm: ^View_Model,
	source: string,
	reason: Cursor_Change_Reason,
	states: []Partial_Cursor_State,
) -> bool {
	collector := begin_batch(vm)
	defer end_batch(vm)
	return cursors_controller_set_states(&vm.cursor, collector, source, reason, states)
}

view_model_get_cursor_column_select_data :: proc(vm: ^View_Model) -> Column_Select_Data {
	return cursors_controller_get_cursor_column_select_data(&vm.cursor)
}

view_model_get_cursor_auto_closed_characters :: proc(vm: ^View_Model, allocator := context.allocator) -> []Range {
	return cursors_controller_get_auto_closed_characters(&vm.cursor, allocator)
}

view_model_set_cursor_column_select_data :: proc(vm: ^View_Model, data: Column_Select_Data) {
	cursors_controller_set_cursor_column_select_data(&vm.cursor, data)
}

view_model_get_prev_edit_operation_type :: proc(vm: ^View_Model) -> Edit_Operation_Type {
	return cursors_controller_get_prev_edit_operation_type(&vm.cursor)
}

view_model_set_prev_edit_operation_type :: proc(vm: ^View_Model, type: Edit_Operation_Type) {
	cursors_controller_set_prev_edit_operation_type(&vm.cursor, type)
}

view_model_get_selection :: proc(vm: ^View_Model) -> Selection {
	return cursors_controller_get_selection(&vm.cursor)
}

view_model_get_selections :: proc(vm: ^View_Model, allocator := context.allocator) -> []Selection {
	return cursors_controller_get_selections(&vm.cursor, allocator)
}

view_model_get_position :: proc(vm: ^View_Model) -> Position {
	return cursors_controller_get_position(&vm.cursor)
}

view_model_set_selections :: proc(vm: ^View_Model, source: string, selections: []Selection, reason := Cursor_Change_Reason.Not_Set) {
	collector := begin_batch(vm)
	defer end_batch(vm)
	cursors_controller_set_selections(&vm.cursor, collector, source, selections, reason)
}

view_model_save_cursor_state :: proc(vm: ^View_Model, allocator := context.allocator) -> []Cursor_State_View_State {
	return cursors_controller_save_state(&vm.cursor, allocator)
}

view_model_restore_cursor_state :: proc(vm: ^View_Model, states: []Cursor_State_View_State) {
	collector := begin_batch(vm)
	defer end_batch(vm)
	cursors_controller_restore_state(&vm.cursor, collector, states)
}

// Like begin_batch, but ok is false if the editor is read only. Without ok there is nothing to end.
@(private = "file")
begin_cursor_edit :: proc(vm: ^View_Model) -> (collector: ^View_Model_Events_Collector, ok: bool) {
	if vm.cursor_config.read_only {
		// we cannot edit when read only...
		view_model_event_dispatcher_emit_outgoing_event(&vm.event_dispatcher, Read_Only_Edit_Attempt_Event{})
		return
	}
	return begin_batch(vm), true
}

// See cursors_controller_execute_edits.
view_model_execute_edits :: proc(
	vm: ^View_Model,
	source: string,
	edits: []Identified_Single_Edit_Operation,
	cursor_state_computer: Cursor_State_Computer,
	reason: ^Text_Model_Edit_Source,
) {
	context.allocator = vm.allocator
	collector, ok := begin_cursor_edit(vm)
	if !ok do return
	defer end_batch(vm)
	cursors_controller_execute_edits(&vm.cursor, collector, source, edits, cursor_state_computer, reason)
}

view_model_start_composition :: proc(vm: ^View_Model) {
	context.allocator = vm.allocator
	_, ok := begin_cursor_edit(vm)
	if !ok do return
	defer end_batch(vm)
	cursors_controller_start_composition(&vm.cursor)
}

view_model_end_composition :: proc(vm: ^View_Model, source := "") {
	context.allocator = vm.allocator
	collector, ok := begin_cursor_edit(vm)
	if !ok do return
	defer end_batch(vm)
	cursors_controller_end_composition(&vm.cursor, collector, source)
}

view_model_type :: proc(vm: ^View_Model, text: string16, source := "") {
	context.allocator = vm.allocator
	collector, ok := begin_cursor_edit(vm)
	if !ok do return
	defer end_batch(vm)
	cursors_controller_type(&vm.cursor, collector, text, source)
}

view_model_composition_type :: proc(
	vm: ^View_Model,
	text: string16,
	replace_prev_char_cnt, replace_next_char_cnt, position_delta: int,
	source := "",
) {
	context.allocator = vm.allocator
	collector, ok := begin_cursor_edit(vm)
	if !ok do return
	defer end_batch(vm)
	cursors_controller_composition_type(
		&vm.cursor,
		collector,
		text,
		replace_prev_char_cnt,
		replace_next_char_cnt,
		position_delta,
		source,
	)
}

view_model_paste :: proc(
	vm: ^View_Model,
	text: string16,
	paste_on_new_line: bool,
	multicursor_text: []string16 = nil,
	source := "",
	is_block := false,
) {
	context.allocator = vm.allocator
	collector, ok := begin_cursor_edit(vm)
	if !ok do return
	defer end_batch(vm)
	cursors_controller_paste(&vm.cursor, collector, text, paste_on_new_line, multicursor_text, source, is_block)
}

view_model_cut :: proc(vm: ^View_Model, source := "") {
	context.allocator = vm.allocator
	collector, ok := begin_cursor_edit(vm)
	if !ok do return
	defer end_batch(vm)
	cursors_controller_cut(&vm.cursor, collector, source)
}

// Destroys the command in any case.
view_model_execute_command :: proc(vm: ^View_Model, command: I_Command, source := "") {
	context.allocator = vm.allocator
	collector, ok := begin_cursor_edit(vm)
	if !ok {
		i_command_destroy(command)
		return
	}
	defer end_batch(vm)
	cursors_controller_execute_command(&vm.cursor, collector, command, source)
}

// Destroys the commands in any case. The slice stays with the caller.
view_model_execute_commands :: proc(vm: ^View_Model, commands: []I_Command, source := "") {
	context.allocator = vm.allocator
	collector, ok := begin_cursor_edit(vm)
	if !ok {
		for command in commands do i_command_destroy(command)
		return
	}
	defer end_batch(vm)
	cursors_controller_execute_commands(&vm.cursor, collector, commands, source)
}

view_model_reveal_all_cursors :: proc(vm: ^View_Model, source: string, reveal_horizontal: bool, minimal_reveal := false) {
	collector := begin_batch(vm)
	defer end_batch(vm)
	cursors_controller_reveal_all(&vm.cursor, collector, source, minimal_reveal, .Simple, reveal_horizontal, .Smooth)
}

view_model_reveal_primary_cursor :: proc(vm: ^View_Model, source: string, reveal_horizontal: bool, minimal_reveal := false) {
	collector := begin_batch(vm)
	defer end_batch(vm)
	cursors_controller_reveal_primary(&vm.cursor, collector, source, minimal_reveal, .Simple, reveal_horizontal, .Smooth)
}

view_model_reveal_top_most_cursor :: proc(vm: ^View_Model, source: string) {
	position := cursors_controller_get_top_most_view_position(&vm.cursor)
	view_model_reveal_range(vm, source, true, range_from_positions(position), .Simple, .Smooth)
}

view_model_reveal_bottom_most_cursor :: proc(vm: ^View_Model, source: string) {
	position := cursors_controller_get_bottom_most_view_position(&vm.cursor)
	view_model_reveal_range(vm, source, true, range_from_positions(position), .Simple, .Smooth)
}

view_model_reveal_range :: proc(
	vm: ^View_Model,
	source: string,
	reveal_horizontal: bool,
	view_range: Range,
	vertical_type: Vertical_Reveal_Type,
	scroll_type: Scroll_Type,
) {
	collector := begin_batch(vm)
	defer end_batch(vm)
	view_model_events_collector_emit_view_event(
		collector,
		View_Reveal_Range_Request_Event {
			source = source,
			range = view_range,
			vertical_type = vertical_type,
			reveal_horizontal = reveal_horizontal,
			scroll_type = scroll_type,
		},
	)
}

// The accessor is only valid during the callback.
view_model_change_whitespace :: proc(
	vm: ^View_Model,
	data: rawptr,
	callback: proc(data: rawptr, accessor: ^Whitespace_Change_Accessor),
) {
	if !view_layout_change_whitespace(vm.view_layout, data, callback) do return
	emit_single(vm, View_Zones_Changed_Event{})
	view_model_event_dispatcher_emit_outgoing_event(&vm.event_dispatcher, Outgoing_View_Zones_Changed_Event{})
}

// `_withViewEventsCollector`. Every begin_batch needs an end_batch.
@(private = "file")
begin_batch :: proc(vm: ^View_Model) -> ^View_Model_Events_Collector {
	target := vm.transactional_target
	if target.begin_batch_changes != nil do target.begin_batch_changes(target.data)
	return view_model_event_dispatcher_begin_emit_view_events(&vm.event_dispatcher)
}

@(private = "file")
end_batch :: proc(vm: ^View_Model) {
	target := vm.transactional_target // read before: listeners may destroy the view model
	view_model_event_dispatcher_end_emit_view_events(&vm.event_dispatcher)
	if target.end_batch_changes != nil do target.end_batch_changes(target.data)
}

// Runs the callback; all events wait until it returns.
view_model_batch_events :: proc(vm: ^View_Model, data: rawptr, callback: proc(data: rawptr)) {
	begin_batch(vm)
	defer end_batch(vm)
	callback(data)
}

view_model_normalize_position :: proc(vm: ^View_Model, position: Position, affinity: Position_Affinity) -> Position {
	return view_model_lines_normalize_position(vm.lines, position, affinity)
}

// Gets the column at which indentation stops at a given line.
view_model_get_line_indent_column :: proc(vm: ^View_Model, line_number: int) -> int {
	return view_model_lines_get_line_indent_column(vm.lines, line_number)
}

// ---------------------------------------------------------------------------------------------------------------------

// The first line of the viewport, tracked through edits.
Viewport_Start :: struct {
	view_line_number:    int,
	is_valid:            bool,
	model_tracked_range: string, // borrowed from the model
	start_line_delta:    f64,
}

@(private = "file")
viewport_start_create :: proc(model: ^Text_Model) -> Viewport_Start {
	id := text_model_set_tracked_range(model, "", Range{1, 1, 1, 1}, .Never_Grows_When_Typing_At_Edges)
	return {view_line_number = 1, model_tracked_range = id}
}

@(private = "file")
viewport_start_destroy :: proc(s: ^Viewport_Start, model: ^Text_Model) {
	text_model_set_tracked_range(model, s.model_tracked_range, nil, .Never_Grows_When_Typing_At_Edges)
	s^ = {}
}

@(private = "file")
viewport_start_update :: proc(vm: ^View_Model, start_line_number: int) {
	s := &vm.viewport_start
	position := to_model_position(vm, {start_line_number, view_model_get_line_min_column(vm, start_line_number)})
	s.model_tracked_range = text_model_set_tracked_range(
		vm.model,
		s.model_tracked_range,
		range_from_positions(position),
		.Never_Grows_When_Typing_At_Edges,
	)
	s.view_line_number = start_line_number
	s.is_valid = true
	s.start_line_delta =
		view_layout_get_current_scroll_top(vm.view_layout) -
		view_layout_get_vertical_offset_for_line_number(vm.view_layout, start_line_number)
}

// ---------------------------------------------------------------------------------------------------------------------

// Maintain a stable viewport by trying to keep the first line in the viewport constant.
@(private = "file")
Stable_Viewport :: struct {
	viewport_start_model_position: Maybe(Position),
	start_line_delta:              f64,
}

@(private = "file")
capture_stable_viewport :: proc(vm: ^View_Model) -> Stable_Viewport {
	// We might need to restore the current start view range, so save it (if available)
	// But only if the scroll position is not at the top of the file
	start := vm.viewport_start
	if !start.is_valid || view_layout_get_current_scroll_top(vm.view_layout) <= 0 do return {}
	view_position := Position{start.view_line_number, view_model_get_line_min_column(vm, start.view_line_number)}
	return {to_model_position(vm, view_position), start.start_line_delta}
}

@(private = "file")
recover_viewport_start :: proc(vm: ^View_Model, s: Stable_Viewport) {
	model_position, ok := s.viewport_start_model_position.?
	if !ok do return
	line_number := to_view_position(vm, model_position).line_number
	top := view_layout_get_vertical_offset_for_line_number(vm.view_layout, line_number)
	view_layout_set_scroll_position(vm.view_layout, {scroll_top = top + s.start_line_delta}, .Immediate)
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Hidden_Areas_Of_Source :: struct {
	source: rawptr,
	ranges: []Range, // owned
}

Hidden_Areas_Model :: struct {
	hidden_areas: [dynamic]Hidden_Areas_Of_Source,
	ranges:       []Range, // owned, merged from all sources
	was_read:     bool,
}

@(private = "file")
hidden_areas_model_destroy :: proc(m: ^Hidden_Areas_Model) {
	for h in m.hidden_areas do delete(h.ranges)
	delete(m.hidden_areas)
	delete(m.ranges)
	m^ = {}
}

// Returns the merged ranges, borrowed until the next call, and whether they differ from the last ones. The first call counts as
// a change.
@(private = "file")
hidden_areas_model_set :: proc(m: ^Hidden_Areas_Model, source: rawptr, ranges: []Range) -> (merged: []Range, changed: bool) {
	changed = !m.was_read
	m.was_read = true
	index := -1
	for h, i in m.hidden_areas do if h.source == source do index = i
	if index == -1 {
		append(&m.hidden_areas, Hidden_Areas_Of_Source{source, slice.clone(ranges)})
	} else {
		if slice.equal(m.hidden_areas[index].ranges, ranges) do return m.ranges, changed
		delete(m.hidden_areas[index].ranges)
		m.hidden_areas[index].ranges = slice.clone(ranges)
	}

	new_ranges: []Range
	for h in m.hidden_areas do new_ranges = merge_line_range_array(new_ranges, h.ranges)
	if slice.equal(m.ranges, new_ranges) do return m.ranges, changed
	delete(m.ranges)
	m.ranges = slice.clone(new_ranges)
	return m.ranges, true
}

// Temporary.
@(private = "file")
merge_line_range_array :: proc(a, b: []Range) -> []Range {
	result := make([dynamic]Range, 0, len(a) + len(b), context.temp_allocator)
	i, j := 0, 0
	for i < len(a) && j < len(b) {
		x, y := a[i], b[j]
		if x.end_line_number < y.start_line_number - 1 {
			append(&result, x)
			i += 1
		} else if y.end_line_number < x.start_line_number - 1 {
			append(&result, y)
			j += 1
		} else {
			start := min(x.start_line_number, y.start_line_number)
			append(&result, Range{start, 1, max(x.end_line_number, y.end_line_number), 1})
			i += 1
			j += 1
		}
	}
	append(&result, ..a[i:])
	append(&result, ..b[j:])
	return result[:]
}
