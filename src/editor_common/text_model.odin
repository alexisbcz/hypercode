// Ported from vscode/src/vs/editor/common/model/textModel.ts (MIT)
//
// `ITextModel` is this struct. Main thread only; other threads read snapshots.
//
// Memory:
// - Line contents are borrowed from the buffer until the next edit.
// - Slices returned by queries belong to the caller, but the decorations, ids and options inside belong to the model.
// - Decoration ids stay valid as long as the model, also after the decoration is gone.
// - Everything in an event is borrowed for the duration of the call.
// - The texts in events live in `event_arena`, which is reset when no edit of this model is running any more.
package editor_common

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"

// #region Text buffers

// The factory is used up. The snapshot is read to its end and destroyed.
Text_Model_Source :: union {
	string16,
	^Piece_Tree_Text_Buffer_Factory,
	Text_Snapshot,
}

create_text_buffer_factory :: proc(text: string16, allocator := context.allocator) -> Piece_Tree_Text_Buffer_Factory {
	b: Piece_Tree_Text_Buffer_Builder
	piece_tree_text_buffer_builder_init(&b, allocator)
	piece_tree_text_buffer_builder_accept_chunk(&b, text)
	return piece_tree_text_buffer_builder_finish(&b)
}

create_text_buffer_factory_from_snapshot :: proc(snapshot: Text_Snapshot, allocator := context.allocator) -> Piece_Tree_Text_Buffer_Factory {
	b: Piece_Tree_Text_Buffer_Builder
	piece_tree_text_buffer_builder_init(&b, allocator)
	for {
		chunk, ok := snapshot.read(snapshot.data)
		if !ok do break
		piece_tree_text_buffer_builder_accept_chunk(&b, chunk)
	}
	if snapshot.destroy != nil do snapshot.destroy(snapshot.data)
	return piece_tree_text_buffer_builder_finish(&b)
}

create_text_buffer :: proc(value: Text_Model_Source, default_eol: Default_End_Of_Line, allocator := context.allocator) -> ^Piece_Tree_Text_Buffer {
	f: Piece_Tree_Text_Buffer_Factory
	switch v in value {
	case ^Piece_Tree_Text_Buffer_Factory: return piece_tree_text_buffer_factory_create_buffer(v, default_eol)
	case Text_Snapshot: f = create_text_buffer_factory_from_snapshot(v, allocator)
	case string16: f = create_text_buffer_factory(v, allocator)
	case: f = create_text_buffer_factory("", allocator)
	}
	return piece_tree_text_buffer_factory_create_buffer(&f, default_eol)
}

// #endregion

@(private = "file")
LIMIT_FIND_COUNT :: 999
@(private = "file")
LONG_LINE_BOUNDARY :: 10000
@(private = "file")
LINE_HEIGHT_CEILING :: 300

@(private = "file")
MODEL_SYNC_LIMIT :: 50 * 1024 * 1024 // 50 MB
@(private = "file")
LARGE_FILE_SIZE_THRESHOLD :: 20 * 1024 * 1024 // 20 MB
@(private = "file")
LARGE_FILE_LINE_COUNT_THRESHOLD :: 300 * 1000 // 300K lines
@(private = "file")
LARGE_FILE_HEAP_OPERATION_THRESHOLD :: 256 * 1024 * 1024 // 256M characters

@(private = "file")
model_id: int

// `string | ILanguageSelection`
Language_Id_Or_Selection :: union {
	string,
	^Language_Selection, // must outlive the model or the next text_model_set_language
}

Text_Model_Services :: struct {
	undo_redo:              ^platform.Undo_Redo_Service,
	language:               ^Language_Service,
	language_configuration: ^Language_Configuration_Service,
}

Text_Model :: struct {
	id:                             string, // `$model1`, owned
	uri:                            base.Uri, // owned
	is_for_simple_widget:           bool,
	buffer:                         ^Piece_Tree_Text_Buffer,
	options:                        Text_Model_Resolved_Options,
	using services:                 Text_Model_Services,

	tokenization:                   ^Tokenization_Text_Model_Part,
	bracket_pairs:                  ^Bracket_Pairs_Text_Model_Part,
	guides:                         ^Guides_Text_Model_Part,
	attached_views:                 Attached_Views,

	on_will_dispose:                base.Emitter(struct{}),
	on_did_change_content:          base.Emitter(Model_Content_Changed_Event),
	on_did_change_decorations:      base.Emitter(Model_Decorations_Changed_Event),
	on_did_change_options:          base.Emitter(Model_Options_Changed_Event),
	on_did_change_attached:         base.Emitter(struct{}),
	on_did_change_line_height:      base.Emitter(Model_Line_Height_Changed_Event),
	on_did_change_font:             base.Emitter(Model_Font_Changed_Event),
	// Fired by the tokenization part.
	on_did_change_language:         base.Emitter(Model_Language_Changed_Event),
	on_did_change_language_configuration: base.Emitter(Model_Language_Configuration_Changed_Event),
	on_did_change_tokens:           base.Emitter(Model_Tokens_Changed_Event),

	// The rest is private to the model.
	attached_editor_count:          int,
	language_selection_listener:    base.Mutable_Disposable,
	language_selection:             ^Language_Selection,
	language_selection_source:      string, // owned
	language_configuration_listener: base.Disposable,
	is_disposed:                    bool,
	is_disposing:                   bool,
	version_id:                     int,
	alternative_version_id:         int, // is incremented on edits but reverts on undo
	initial_undo_redo_snapshot:     Maybe(platform.Resource_Edit_Stack_Snapshot),
	is_too_large_for_syncing:       bool,
	is_too_large_for_tokenization:  bool,
	is_too_large_for_heap_operation: bool,
	command_manager:                Edit_Stack,
	is_undoing:                     bool,
	is_redoing:                     bool,
	trim_auto_whitespace_lines:     [dynamic]int,

	instance_id:                    u8,
	last_decoration_id:             int,
	decorations:                    map[string]^Interval_Node,
	decorations_tree:               Decorations_Trees,
	decoration_ids:                 virtual.Arena,
	decoration_provider:            ^Colorized_Bracket_Pairs_Decoration_Provider,
	delta_decoration_call_cnt:      int,
	decorations_emitter:            Did_Change_Decorations_Emitter,

	view_models:                    [dynamic]^View_Model,
	content_deferred_cnt:           int,
	content_deferred_event:         Maybe(Internal_Model_Content_Change_Event),
	event_arena:                    virtual.Arena,
	event_users:                    int,
	allocator:                      runtime.Allocator,
}

// #region Creation

TEXT_MODEL_DEFAULT_CREATION_OPTIONS :: Text_Model_Creation_Options {
	is_for_simple_widget              = false,
	tab_size                          = EDITOR_MODEL_DEFAULTS_TAB_SIZE,
	indent_size                       = INDENT_SIZE_TAB_SIZE,
	insert_spaces                     = true,
	detect_indentation                = false,
	default_eol                       = .LF,
	trim_auto_whitespace              = true,
	large_file_optimizations          = true,
	bracket_pair_colorization_options = {enabled = true, independent_color_pool_per_bracket_type = false},
}

@(private = "file")
EDITOR_MODEL_DEFAULTS_TAB_SIZE :: 4

text_model_resolve_options :: proc(buffer: ^Piece_Tree_Text_Buffer, o: Text_Model_Creation_Options) -> Text_Model_Resolved_Options {
	tab_size, indent_size, insert_spaces := o.tab_size, o.indent_size, o.insert_spaces
	if o.detect_indentation {
		guessed := guess_indentation(buffer, o.tab_size, o.insert_spaces)
		tab_size, indent_size, insert_spaces = guessed.tab_size, INDENT_SIZE_TAB_SIZE, guessed.insert_spaces
	}
	return text_model_resolved_options_create(tab_size, indent_size, insert_spaces, o.default_eol, o.trim_auto_whitespace, o.bracket_pair_colorization_options)
}

// Copies the uri; without one the model gets inmemory://model/<number>. The services must outlive the model.
text_model_create :: proc(
	source: Text_Model_Source,
	language_id_or_selection: Language_Id_Or_Selection,
	creation_options: Text_Model_Creation_Options,
	associated_resource: Maybe(base.Uri),
	services: Text_Model_Services,
	allocator := context.allocator,
) -> ^Text_Model {
	context.allocator = allocator
	m := new(Text_Model)
	m.allocator = allocator
	m.services = services
	model_id += 1
	m.id = fmt.aprintf("$model%d", model_id)
	m.is_for_simple_widget = creation_options.is_for_simple_widget
	if resource, ok := associated_resource.?; ok {
		m.uri = base.uri_clone(resource)
	} else {
		text: [48]u8
		m.uri, _ = base.uri_parse(fmt.bprintf(text[:], "inmemory://model/%d", model_id))
	}
	_ = virtual.arena_init_growing(&m.event_arena)
	_ = virtual.arena_init_growing(&m.decoration_ids)

	m.buffer = create_text_buffer(source, creation_options.default_eol)
	buffer_line_count := piece_tree_text_buffer_get_line_count(m.buffer)
	buffer_text_length := piece_tree_text_buffer_get_length(m.buffer)
	// !!! Make a decision in the ctor and permanently respect this decision !!!
	// If a model is too large at construction time, it will never get tokenized,
	// under no circumstances.
	if creation_options.large_file_optimizations {
		m.is_too_large_for_tokenization = buffer_text_length > LARGE_FILE_SIZE_THRESHOLD || buffer_line_count > LARGE_FILE_LINE_COUNT_THRESHOLD
		m.is_too_large_for_heap_operation = buffer_text_length > LARGE_FILE_HEAP_OPERATION_THRESHOLD
	}
	m.options = text_model_resolve_options(m.buffer, creation_options)
	m.is_too_large_for_syncing = buffer_text_length > MODEL_SYNC_LIMIT
	m.version_id = 1
	m.alternative_version_id = 1
	m.instance_id = base.single_letter_hash(model_id)
	decorations_trees_init(&m.decorations_tree)
	m.command_manager = {m, services.undo_redo}

	language_id: string
	switch v in language_id_or_selection {
	case string: language_id = v
	case ^Language_Selection:
		language_id = v.language_id
		listen_to_language_selection(m, v, "")
	}
	attached_views_init(&m.attached_views)
	m.bracket_pairs = bracket_pairs_text_model_part_create(m, services.language_configuration)
	m.guides = guides_text_model_part_create(m, services.language_configuration)
	m.decoration_provider = colorized_bracket_pairs_decoration_provider_create(m)
	m.tokenization = tokenization_text_model_part_create(m, m.bracket_pairs, language_id, &m.attached_views, services.language, services.language_configuration)

	base.subscribe(&m.decoration_provider.on_did_change, m, proc(data: rawptr, _: struct{}) {
		text_model_fire_all_decorations_changed((^Text_Model)(data))
	})
	language_service_request_rich_language_features(services.language, language_id)
	m.language_configuration_listener = base.subscribe(&services.language_configuration.on_did_change, m, proc(data: rawptr, e: Language_Configuration_Service_Change_Event) {
		model := (^Text_Model)(data)
		bracket_pairs_text_model_part_handle_language_configuration_service_change(model.bracket_pairs, e)
		tokenization_text_model_part_handle_language_configuration_service_change(model.tokenization, e)
	})
	return m
}

// Decorations that are computed changed: everything may look different.
@(private = "file")
text_model_fire_all_decorations_changed :: proc(m: ^Text_Model) {
	decorations_begin_deferred_emit(m)
	decorations_fire(m)
	decorations_end_deferred_emit(m)
}

text_model_destroy :: proc(m: ^Text_Model) {
	context.allocator = m.allocator
	m.is_disposing = true
	base.fire(&m.on_will_dispose, struct{}{})
	base.dispose(&m.language_configuration_listener)
	base.mutable_disposable_destroy(&m.language_selection_listener)
	tokenization_text_model_part_destroy(m.tokenization)
	m.is_disposed = true
	colorized_bracket_pairs_decoration_provider_destroy(m.decoration_provider)
	guides_text_model_part_destroy(m.guides)
	bracket_pairs_text_model_part_destroy(m.bracket_pairs)
	attached_views_destroy(&m.attached_views)

	base.emitter_destroy(&m.on_will_dispose)
	base.emitter_destroy(&m.on_did_change_content)
	base.emitter_destroy(&m.on_did_change_decorations)
	base.emitter_destroy(&m.on_did_change_options)
	base.emitter_destroy(&m.on_did_change_attached)
	base.emitter_destroy(&m.on_did_change_line_height)
	base.emitter_destroy(&m.on_did_change_font)
	base.emitter_destroy(&m.on_did_change_language)
	base.emitter_destroy(&m.on_did_change_language_configuration)
	base.emitter_destroy(&m.on_did_change_tokens)

	drop_all_decorations(m)
	decorations_emitter_clear(&m.decorations_emitter)
	delete(m.decorations)
	piece_tree_text_buffer_destroy(m.buffer)
	if snapshot, ok := m.initial_undo_redo_snapshot.?; ok do platform.resource_edit_stack_snapshot_destroy(&snapshot)
	delete(m.trim_auto_whitespace_lines)
	delete(m.view_models)
	delete(m.language_selection_source)
	virtual.arena_destroy(&m.event_arena)
	virtual.arena_destroy(&m.decoration_ids)
	delete(m.id)
	base.uri_destroy(m.uri)
	free(m)
}

text_model_has_listeners :: proc(m: ^Text_Model) -> bool {
	return base.emitter_has_listeners(&m.on_will_dispose) ||
	       base.emitter_has_listeners(&m.on_did_change_decorations) ||
	       base.emitter_has_listeners(&m.on_did_change_language) ||
	       base.emitter_has_listeners(&m.on_did_change_language_configuration) ||
	       base.emitter_has_listeners(&m.on_did_change_tokens) ||
	       base.emitter_has_listeners(&m.on_did_change_options) ||
	       base.emitter_has_listeners(&m.on_did_change_attached) ||
	       base.emitter_has_listeners(&m.on_did_change_line_height) ||
	       base.emitter_has_listeners(&m.on_did_change_font) ||
	       base.emitter_has_listeners(&m.on_did_change_content)
}

@(private = "file")
assert_not_disposed :: #force_inline proc(m: ^Text_Model, loc := #caller_location) {
	assert(!m.is_disposed, "Model is disposed!", loc)
}

@(private = "file")
assert_line_number :: proc(m: ^Text_Model, line_number: int, loc := #caller_location) {
	assert_not_disposed(m, loc)
	assert(line_number >= 1 && line_number <= piece_tree_text_buffer_get_line_count(m.buffer), "Illegal value for lineNumber", loc)
}

text_model_register_view_model :: proc(m: ^Text_Model, view_model: ^View_Model) {
	if !slice.contains(m.view_models[:], view_model) {
		if m.view_models.allocator.procedure == nil do m.view_models.allocator = m.allocator
		append(&m.view_models, view_model)
	}
}

text_model_unregister_view_model :: proc(m: ^Text_Model, view_model: ^View_Model) {
	if i, ok := slice.linear_search(m.view_models[:], view_model); ok do ordered_remove(&m.view_models, i)
}

text_model_equals_text_buffer :: proc(m: ^Text_Model, other: ^Piece_Tree_Text_Buffer) -> bool {
	assert_not_disposed(m)
	return piece_tree_text_buffer_equals(m.buffer, other)
}

text_model_get_text_buffer :: proc(m: ^Text_Model) -> ^Piece_Tree_Text_Buffer {
	assert_not_disposed(m)
	return m.buffer
}

// #endregion
// #region Content events

// Memory for the events and undo operations of the running edit.
@(private = "file")
event_allocator :: proc(m: ^Text_Model) -> runtime.Allocator {
	return virtual.arena_allocator(&m.event_arena)
}

@(private = "file")
begin_event_memory :: proc(m: ^Text_Model) {
	m.event_users += 1
}

@(private = "file")
end_event_memory :: proc(m: ^Text_Model) {
	m.event_users -= 1
	if m.event_users == 0 do virtual.arena_free_all(&m.event_arena)
}

@(private = "file")
begin_edit :: proc(m: ^Text_Model) {
	begin_event_memory(m)
	decorations_begin_deferred_emit(m)
	m.content_deferred_cnt += 1
}

@(private = "file")
end_edit :: proc(m: ^Text_Model, resulting_selection: []Selection = nil) {
	m.content_deferred_cnt -= 1
	if m.content_deferred_cnt == 0 {
		if e, ok := m.content_deferred_event.?; ok {
			m.content_deferred_event = nil
			e.raw_content_changed_event.resulting_selection = resulting_selection
			base.fire(&m.on_did_change_content, e.content_changed_event)
		}
	}
	decorations_end_deferred_emit(m)
	end_event_memory(m)
}

@(private = "file")
emit_content_changed_event :: proc(m: ^Text_Model, raw_change: Model_Raw_Content_Changed_Event, change: Model_Content_Changed_Event, resulting_selection: []Selection = nil) {
	if m.is_disposing do return
	tokenization_text_model_part_handle_did_change_content(m.tokenization, change)
	bracket_pairs_text_model_part_handle_did_change_content(m.bracket_pairs, change)

	e := Internal_Model_Content_Change_Event{raw_change, change}
	if resulting_selection != nil do e.raw_content_changed_event.resulting_selection = resulting_selection
	on_did_change_content_or_injected_text(m, e)
	if m.content_deferred_cnt > 0 {
		if previous, ok := m.content_deferred_event.?; ok {
			m.content_deferred_event = internal_model_content_change_event_merge(previous, e, event_allocator(m))
		} else {
			m.content_deferred_event = e
		}
		return
	}
	base.fire(&m.on_did_change_content, e.content_changed_event)
}

@(private = "file")
on_did_change_content_or_injected_text :: proc(m: ^Text_Model, e: Content_Or_Injected_Text_Changed_Event) {
	// A view model may go away during the calls.
	view_models := slice.clone(m.view_models[:])
	defer delete(view_models)
	// First all view models update their lines, then they tell others.
	for vm in view_models do if slice.contains(m.view_models[:], vm) do view_model_on_did_change_content_or_injected_text(vm, e)
	for vm in view_models do if slice.contains(m.view_models[:], vm) do view_model_emit_content_change_event(vm, e)
}

// `text` of the change is empty: who needs the text of the whole document reads the model.
@(private = "file")
create_content_changed2 :: proc(m: ^Text_Model, range: Range, range_length: int, is_flush, is_eol_change: bool, reason: ^Text_Model_Edit_Source) -> Model_Content_Changed_Event {
	allocator := event_allocator(m)
	changes := make([]Model_Content_Change, 1, allocator)
	changes[0] = {range = range, range_offset = 0, range_length = range_length}
	reasons := make([]^Text_Model_Edit_Source, 1, allocator)
	reasons[0] = reason
	lengths := make([]int, 1, allocator)
	lengths[0] = 1
	return {
		changes = changes,
		eol = piece_tree_text_buffer_get_eol(m.buffer),
		is_eol_change = is_eol_change,
		version_id = m.version_id,
		is_flush = is_flush,
		detailed_reasons = reasons,
		detailed_reasons_change_lengths = lengths,
	}
}

@(private = "file")
single_raw_change :: proc(m: ^Text_Model, change: Model_Raw_Change) -> Model_Raw_Content_Changed_Event {
	changes := make([]Model_Raw_Change, 1, event_allocator(m))
	changes[0] = change
	return {changes = changes, version_id = m.version_id}
}

// Loses undo history and decorations.
text_model_set_value :: proc(m: ^Text_Model, value: Text_Model_Source, reason: ^Text_Model_Edit_Source = nil) {
	assert_not_disposed(m)
	text_model_set_value_from_text_buffer(m, create_text_buffer(value, m.options.default_eol, m.allocator), reason)
}

// Takes over the buffer.
text_model_set_value_from_text_buffer :: proc(m: ^Text_Model, buffer: ^Piece_Tree_Text_Buffer, reason: ^Text_Model_Edit_Source = nil) {
	assert_not_disposed(m)
	begin_event_memory(m)
	defer end_event_memory(m)
	old_full_model_range := text_model_get_full_model_range(m)
	old_model_value_length := text_model_get_value_length_in_range(m, old_full_model_range)

	piece_tree_text_buffer_destroy(m.buffer)
	m.buffer = buffer
	increase_version_id(m)

	// Destroy all my decorations
	drop_all_decorations(m)
	// Destroy my edit history and settings
	edit_stack_clear(&m.command_manager)
	clear(&m.trim_auto_whitespace_lines)

	emit_content_changed_event(
		m,
		single_raw_change(m, Model_Raw_Flush{}),
		create_content_changed2(m, old_full_model_range, old_model_value_length, true, false, reason if reason != nil else edit_sources_set_value()),
	)
}

@(private = "file")
eol_text :: proc(eol: End_Of_Line_Sequence) -> string16 {
	return "\r\n" if eol == .CRLF else "\n"
}

// Not undoable, see text_model_push_eol.
text_model_set_eol :: proc(m: ^Text_Model, eol: End_Of_Line_Sequence) {
	assert_not_disposed(m)
	if text_model_get_end_of_line_sequence(m) == eol do return // Nothing to do
	begin_event_memory(m)
	defer end_event_memory(m)
	old_full_model_range := text_model_get_full_model_range(m)
	old_model_value_length := text_model_get_value_length_in_range(m, old_full_model_range)

	// Ensure all decorations get their `range` set.
	nodes: [dynamic]^Interval_Node
	defer delete(nodes)
	decorations_trees_ensure_all_nodes_have_ranges(&m.decorations_tree, m)
	piece_tree_text_buffer_set_eol(m.buffer, eol_text(eol))
	increase_version_id(m)

	// Transform back `range` to offsets
	for tree in decorations_trees_all(&m.decorations_tree) {
		clear(&nodes)
		interval_tree_collect_nodes_post_order(tree, &nodes)
		for node in nodes {
			range := node.range.?
			delta := node.cached_absolute_start - node.start
			start_offset := piece_tree_text_buffer_get_offset_at(m.buffer, range.start_line_number, range.start_column)
			end_offset := piece_tree_text_buffer_get_offset_at(m.buffer, range.end_line_number, range.end_column)
			node.cached_absolute_start = start_offset
			node.cached_absolute_end = end_offset
			node.cached_version_id = m.version_id
			node.start = start_offset - delta
			node.end = end_offset - delta
			interval_tree_recompute_max_end(tree, node)
		}
	}

	emit_content_changed_event(
		m,
		single_raw_change(m, Model_Raw_EOL_Changed{}),
		create_content_changed2(m, old_full_model_range, old_model_value_length, false, true, edit_sources_eol_change()),
	)
}

// #endregion
// #region Attached views, sizes and options

// Call it before a view shows the model, and text_model_on_before_detached with the result when it stops.
text_model_on_before_attached :: proc(m: ^Text_Model) -> Attached_View {
	m.attached_editor_count += 1
	if m.attached_editor_count == 1 {
		// Warm up tokens for the editor
		tokenization_text_model_part_handle_did_change_attached(m.tokenization)
		base.fire(&m.on_did_change_attached, struct{}{})
	}
	return attached_views_attach_view(&m.attached_views)
}

text_model_on_before_detached :: proc(m: ^Text_Model, view: Attached_View) {
	m.attached_editor_count -= 1
	if m.attached_editor_count == 0 {
		tokenization_text_model_part_handle_did_change_attached(m.tokenization)
		base.fire(&m.on_did_change_attached, struct{}{})
	}
	attached_views_detach_view(&m.attached_views, view)
}

text_model_is_attached_to_editor :: proc(m: ^Text_Model) -> bool {return m.attached_editor_count > 0}

text_model_get_attached_editor_count :: proc(m: ^Text_Model) -> int {return m.attached_editor_count}

text_model_is_too_large_for_syncing :: proc(m: ^Text_Model) -> bool {return m.is_too_large_for_syncing}

text_model_is_too_large_for_tokenization :: proc(m: ^Text_Model) -> bool {return m.is_too_large_for_tokenization}

text_model_is_too_large_for_heap_operation :: proc(m: ^Text_Model) -> bool {return m.is_too_large_for_heap_operation}

text_model_is_disposed :: proc(m: ^Text_Model) -> bool {return m.is_disposed}

text_model_is_dominated_by_long_lines :: proc(m: ^Text_Model) -> bool {
	assert_not_disposed(m)
	// Cannot word wrap huge files anyways, so it doesn't really matter
	if m.is_too_large_for_tokenization do return false
	small_line_char_count, long_line_char_count := 0, 0
	for line_number in 1 ..= piece_tree_text_buffer_get_line_count(m.buffer) {
		line_length := piece_tree_text_buffer_get_line_length(m.buffer, line_number)
		if line_length >= LONG_LINE_BOUNDARY do long_line_char_count += line_length
		else do small_line_char_count += line_length
	}
	return long_line_char_count > small_line_char_count
}

text_model_get_options :: proc(m: ^Text_Model) -> Text_Model_Resolved_Options {
	assert_not_disposed(m)
	return m.options
}

text_model_get_formatting_options :: proc(m: ^Text_Model) -> Formatting_Options {
	return {tab_size = m.options.indent_size, insert_spaces = m.options.insert_spaces}
}

text_model_update_options :: proc(m: ^Text_Model, o: Text_Model_Update_Options) {
	assert_not_disposed(m)
	new_opts := text_model_resolved_options_create(
		o.tab_size.? or_else m.options.tab_size,
		o.indent_size.? or_else text_model_resolved_options_original_indent_size(m.options),
		o.insert_spaces.? or_else m.options.insert_spaces,
		m.options.default_eol,
		o.trim_auto_whitespace.? or_else m.options.trim_auto_whitespace,
		o.bracket_colorization_options.? or_else m.options.bracket_pair_colorization_options,
	)
	if text_model_resolved_options_equals(m.options, new_opts) do return
	e := text_model_resolved_options_create_change_event(m.options, new_opts)
	m.options = new_opts
	bracket_pairs_text_model_part_handle_did_change_options(m.bracket_pairs, e)
	colorized_bracket_pairs_decoration_provider_handle_did_change_options(m.decoration_provider, e)
	base.fire(&m.on_did_change_options, e)
}

text_model_detect_indentation :: proc(m: ^Text_Model, default_insert_spaces: bool, default_tab_size: int) {
	assert_not_disposed(m)
	guessed := guess_indentation(m.buffer, default_tab_size, default_insert_spaces)
	text_model_update_options(m, {insert_spaces = guessed.insert_spaces, tab_size = guessed.tab_size, indent_size = guessed.tab_size})
}

// Owned by the caller.
text_model_normalize_indentation :: proc(m: ^Text_Model, str: string16, allocator := context.allocator) -> string16 {
	assert_not_disposed(m)
	return normalize_indentation(str, m.options.indent_size, m.options.insert_spaces, allocator)
}

// #endregion
// #region Reading

text_model_get_version_id :: proc(m: ^Text_Model) -> int {
	assert_not_disposed(m)
	return m.version_id
}

text_model_get_alternative_version_id :: proc(m: ^Text_Model) -> int {
	assert_not_disposed(m)
	return m.alternative_version_id
}

text_model_might_contain_rtl :: proc(m: ^Text_Model) -> bool {return m.buffer.might_contain_rtl}

text_model_might_contain_unusual_line_terminators :: proc(m: ^Text_Model) -> bool {return m.buffer.might_contain_unusual_line_terminators}

text_model_might_contain_non_basic_ascii :: proc(m: ^Text_Model) -> bool {return m.buffer.might_contain_non_basic_ascii}

text_model_remove_unusual_line_terminators :: proc(m: ^Text_Model, selections: []Selection = nil) {
	matches := text_model_find_matches(m, base.UNUSUAL_LINE_TERMINATORS, nil, true, false, "", false, max(int))
	defer find_matches_destroy(matches)
	piece_tree_text_buffer_reset_might_contain_unusual_line_terminators(m.buffer)
	edits := make([]Identified_Single_Edit_Operation, len(matches))
	defer delete(edits)
	for match, i in matches do edits[i].range = match.range
	text_model_push_edit_operations(m, selections, edits, {})
}

// Borrowed from the model. nil before the first undoable edit.
text_model_get_initial_undo_redo_snapshot :: proc(m: ^Text_Model) -> ^platform.Resource_Edit_Stack_Snapshot {
	assert_not_disposed(m)
	return &m.initial_undo_redo_snapshot.? if m.initial_undo_redo_snapshot != nil else nil
}

text_model_get_offset_at :: proc(m: ^Text_Model, raw_position: Position) -> int {
	assert_not_disposed(m)
	position := validate_position(m, raw_position.line_number, raw_position.column, false)
	return piece_tree_text_buffer_get_offset_at(m.buffer, position.line_number, position.column)
}

text_model_get_position_at :: proc(m: ^Text_Model, raw_offset: int) -> Position {
	assert_not_disposed(m)
	return piece_tree_text_buffer_get_position_at(m.buffer, clamp(raw_offset, 0, piece_tree_text_buffer_get_length(m.buffer)))
}

@(private = "file")
increase_version_id :: proc(m: ^Text_Model) {
	m.version_id += 1
	m.alternative_version_id = m.version_id
}

text_model_overwrite_version_id :: proc(m: ^Text_Model, version_id: int) {
	m.version_id = version_id
}

text_model_overwrite_alternative_version_id :: proc(m: ^Text_Model, new_alternative_version_id: int) {
	m.alternative_version_id = new_alternative_version_id
}

// Takes the snapshot over; it must come from the allocator of the model.
text_model_overwrite_initial_undo_redo_snapshot :: proc(m: ^Text_Model, snapshot: Maybe(platform.Resource_Edit_Stack_Snapshot)) {
	if old, ok := m.initial_undo_redo_snapshot.?; ok do platform.resource_edit_stack_snapshot_destroy(&old, m.allocator)
	m.initial_undo_redo_snapshot = snapshot
}

@(private = "file")
ensure_initial_undo_redo_snapshot :: proc(m: ^Text_Model) {
	if m.initial_undo_redo_snapshot == nil {
		m.initial_undo_redo_snapshot = platform.undo_redo_service_create_snapshot(m.undo_redo, m.uri, m.allocator)
	}
}

// The whole text, owned by the caller.
text_model_get_value :: proc(m: ^Text_Model, eol := End_Of_Line_Preference.Text_Defined, preserve_bom := false, allocator := context.allocator) -> string16 {
	assert_not_disposed(m)
	if preserve_bom && len(m.buffer.bom) > 0 {
		out := make([dynamic]u16, allocator)
		base.text_append(&out, m.buffer.bom)
		eol_string := piece_tree_text_buffer_get_eol(m.buffer) if eol == .Text_Defined else eol_text(.CRLF if eol == .CRLF else .LF)
		piece_tree_base_append_value_in_range(&m.buffer.tree, &out, text_model_get_full_model_range(m), eol_string)
		return string16(out[:])
	}
	return text_model_get_value_in_range(m, text_model_get_full_model_range(m), eol, allocator)
}

// Reads the present text in chunks, whatever happens to the model later. Any thread may read it. Upstream joins small chunks;
// here they come as they are stored, without copies.
text_model_create_snapshot :: proc(m: ^Text_Model, preserve_bom := false, allocator := context.allocator) -> Text_Snapshot {
	return piece_tree_snapshot_as_text_snapshot(piece_tree_text_buffer_create_snapshot(m.buffer, preserve_bom, allocator))
}

text_model_get_value_length :: proc(m: ^Text_Model, eol := End_Of_Line_Preference.Text_Defined, preserve_bom := false) -> int {
	assert_not_disposed(m)
	length := text_model_get_value_length_in_range(m, text_model_get_full_model_range(m), eol)
	return length + len(m.buffer.bom) if preserve_bom else length
}

// Owned by the caller.
text_model_get_value_in_range :: proc(m: ^Text_Model, raw_range: Range, eol := End_Of_Line_Preference.Text_Defined, allocator := context.allocator) -> string16 {
	assert_not_disposed(m)
	return piece_tree_text_buffer_get_value_in_range(m.buffer, text_model_validate_range(m, raw_range), eol, allocator)
}

text_model_get_value_length_in_range :: proc(m: ^Text_Model, raw_range: Range, eol := End_Of_Line_Preference.Text_Defined) -> int {
	assert_not_disposed(m)
	return piece_tree_text_buffer_get_value_length_in_range(m.buffer, text_model_validate_range(m, raw_range), eol)
}

text_model_get_character_count_in_range :: proc(m: ^Text_Model, raw_range: Range, eol := End_Of_Line_Preference.Text_Defined) -> int {
	assert_not_disposed(m)
	return piece_tree_text_buffer_get_character_count_in_range(m.buffer, text_model_validate_range(m, raw_range), eol)
}

text_model_get_line_count :: proc(m: ^Text_Model) -> int {
	assert_not_disposed(m)
	return piece_tree_text_buffer_get_line_count(m.buffer)
}

// Without the line break. Borrowed until the next edit.
text_model_get_line_content :: proc(m: ^Text_Model, line_number: int) -> string16 {
	assert_line_number(m, line_number)
	return piece_tree_text_buffer_get_line_content(m.buffer, line_number)
}

text_model_get_line_length :: proc(m: ^Text_Model, line_number: int) -> int {
	assert_line_number(m, line_number)
	return piece_tree_text_buffer_get_line_length(m.buffer, line_number)
}

// The array belongs to the caller, the lines are borrowed until the next edit.
text_model_get_lines_content :: proc(m: ^Text_Model, allocator := context.allocator) -> []string16 {
	assert_not_disposed(m)
	return piece_tree_text_buffer_get_lines_content(m.buffer, allocator)
}

// Static.
text_model_get_eol :: proc(m: ^Text_Model) -> string16 {
	assert_not_disposed(m)
	return piece_tree_text_buffer_get_eol(m.buffer)
}

text_model_get_end_of_line_sequence :: proc(m: ^Text_Model) -> End_Of_Line_Sequence {
	assert_not_disposed(m)
	return .LF if len(piece_tree_text_buffer_get_eol(m.buffer)) == 1 else .CRLF
}

text_model_get_line_min_column :: proc(m: ^Text_Model, line_number: int) -> int {
	assert_not_disposed(m)
	return 1
}

text_model_get_line_max_column :: proc(m: ^Text_Model, line_number: int) -> int {
	assert_line_number(m, line_number)
	return piece_tree_text_buffer_get_line_length(m.buffer, line_number) + 1
}

// 0 for a line with only white space.
text_model_get_line_first_non_whitespace_column :: proc(m: ^Text_Model, line_number: int) -> int {
	assert_line_number(m, line_number)
	return piece_tree_text_buffer_get_line_first_non_whitespace_column(m.buffer, line_number)
}

// 0 for a line with only white space.
text_model_get_line_last_non_whitespace_column :: proc(m: ^Text_Model, line_number: int) -> int {
	assert_line_number(m, line_number)
	return piece_tree_text_buffer_get_line_last_non_whitespace_column(m.buffer, line_number)
}

// Validates `range` is within buffer bounds, but allows it to sit in between surrogate pairs, etc.
text_model_validate_range_relaxed :: proc(m: ^Text_Model, range: Range) -> Range {
	start := validate_position(m, range.start_line_number, range.start_column, false)
	end := validate_position(m, range.end_line_number, range.end_column, false)
	return range_create(start.line_number, start.column, end.line_number, end.column)
}

@(private = "file")
is_inside_surrogate_pair :: proc(m: ^Text_Model, line_number, column: int) -> bool {
	return column > 1 && base.is_high_surrogate(piece_tree_text_buffer_get_line_char_code(m.buffer, line_number, column - 2))
}

@(private = "file")
is_valid_position :: proc(m: ^Text_Model, line_number, column: int, surrogate_pairs: bool) -> bool {
	if line_number < 1 || column < 1 || line_number > piece_tree_text_buffer_get_line_count(m.buffer) do return false
	if column == 1 do return true
	if column > piece_tree_text_buffer_get_line_length(m.buffer, line_number) + 1 do return false
	return !surrogate_pairs || !is_inside_surrogate_pair(m, line_number, column)
}

@(private = "file")
validate_position :: proc(m: ^Text_Model, line_number, column: int, surrogate_pairs: bool) -> Position {
	line_count := piece_tree_text_buffer_get_line_count(m.buffer)
	if line_number < 1 do return {1, 1}
	if line_number > line_count do return {line_count, piece_tree_text_buffer_get_line_max_column(m.buffer, line_count)}
	if column <= 1 do return {line_number, 1}
	max_column := piece_tree_text_buffer_get_line_max_column(m.buffer, line_number)
	if column >= max_column do return {line_number, max_column}
	// If the position would end up in the middle of a high-low surrogate pair, we move it to before the pair
	// !!At this point, column > 1
	if surrogate_pairs && is_inside_surrogate_pair(m, line_number, column) do return {line_number, column - 1}
	return {line_number, column}
}

text_model_validate_position :: proc(m: ^Text_Model, position: Position) -> Position {
	assert_not_disposed(m)
	return validate_position(m, position.line_number, position.column, true)
}

text_model_is_valid_range :: proc(m: ^Text_Model, range: Range) -> bool {
	if !is_valid_position(m, range.start_line_number, range.start_column, false) do return false
	if !is_valid_position(m, range.end_line_number, range.end_column, false) do return false
	if is_inside_surrogate_pair(m, range.start_line_number, range.start_column) do return false
	return range.end_column > piece_tree_text_buffer_get_line_length(m.buffer, range.end_line_number) ||
	       !is_inside_surrogate_pair(m, range.end_line_number, range.end_column)
}

text_model_validate_range :: proc(m: ^Text_Model, raw_range: Range) -> Range {
	assert_not_disposed(m)
	start := validate_position(m, raw_range.start_line_number, raw_range.start_column, false)
	end := validate_position(m, raw_range.end_line_number, raw_range.end_column, false)
	start_inside := is_inside_surrogate_pair(m, start.line_number, start.column)
	end_inside := end.column <= piece_tree_text_buffer_get_line_length(m.buffer, end.line_number) && is_inside_surrogate_pair(m, end.line_number, end.column)
	if start_inside || end_inside {
		if start == end {
			// do not expand a collapsed range, simply move it to a valid location
			start.column -= 1
			end.column -= 1
		} else {
			// expand range at the sides that are inside of a pair
			if start_inside do start.column -= 1
			if end_inside do end.column += 1
		}
	}
	return range_create(start.line_number, start.column, end.line_number, end.column)
}

// Moves a position by a number of UTF-16 units.
text_model_modify_position :: proc(m: ^Text_Model, raw_position: Position, offset: int) -> Position {
	return text_model_get_position_at(m, text_model_get_offset_at(m, raw_position) + offset)
}

text_model_get_full_model_range :: proc(m: ^Text_Model) -> Range {
	assert_not_disposed(m)
	line_count := piece_tree_text_buffer_get_line_count(m.buffer)
	return {1, 1, line_count, piece_tree_text_buffer_get_line_max_column(m.buffer, line_count)}
}

text_model_get_range_at :: proc(m: ^Text_Model, start, end: int) -> Range {
	return piece_tree_text_buffer_get_range_at(m.buffer, start, end - start)
}

// #endregion
// #region Search

// search_scope nil searches the whole model. word_separators "" = no whole word search. Owned by the caller, free it with
// find_matches_destroy.
text_model_find_matches :: proc(
	m: ^Text_Model,
	search_string: string16,
	search_scope: []Range,
	is_regex, match_case: bool,
	word_separators: string,
	capture_matches: bool,
	limit_result_count := LIMIT_FIND_COUNT,
	allocator := context.allocator,
) -> []Find_Match {
	assert_not_disposed(m)
	params := Search_Params{search_string, is_regex, match_case, word_separators}

	ranges: []Range
	if search_scope == nil {
		ranges = make([]Range, 1)
		ranges[0] = text_model_get_full_model_range(m)
	} else {
		ranges = make([]Range, len(search_scope))
		for r, i in search_scope do ranges[i] = text_model_validate_range(m, r)
	}
	defer delete(ranges)
	slice.stable_sort_by(ranges, proc(a, b: Range) -> bool {
		return position_is_before(range_get_start_position(a), range_get_start_position(b))
	})
	unique: [dynamic]Range
	defer delete(unique)
	for r in ranges {
		if n := len(unique); n > 0 && range_are_intersecting(unique[n - 1], r) do unique[n - 1] = range_plus_range(unique[n - 1], r)
		else do append(&unique, r)
	}

	// not regex, not multi line: search the pieces of the buffer
	data: Search_Data
	in_buffer := !is_regex && base.text_index_of(search_string, string16("\n")) < 0
	if in_buffer {
		ok: bool
		data, ok = search_params_parse_search_request(params)
		if !ok do return nil
	}
	defer if in_buffer do search_data_destroy(data)

	result: [dynamic]Find_Match
	result.allocator = allocator
	for r in unique {
		part: []Find_Match
		if in_buffer do part = piece_tree_text_buffer_find_matches_line_by_line(m.buffer, r, data, capture_matches, limit_result_count, allocator)
		else do part = text_model_search_find_matches(m, params, r, capture_matches, limit_result_count, allocator)
		if len(unique) == 1 do return part
		append(&result, ..part)
		delete(part, allocator)
	}
	return result[:]
}

// Free the match with find_match_destroy.
text_model_find_next_match :: proc(
	m: ^Text_Model,
	search_string: string16,
	raw_search_start: Position,
	is_regex, match_case: bool,
	word_separators: string,
	capture_matches: bool,
	allocator := context.allocator,
) -> (match: Find_Match, ok: bool) #optional_ok {
	assert_not_disposed(m)
	params := Search_Params{search_string, is_regex, match_case, word_separators}
	search_start := text_model_validate_position(m, raw_search_start)
	if is_regex || base.text_index_of(search_string, string16("\n")) >= 0 {
		return text_model_search_find_next_match(m, params, search_start, capture_matches, allocator)
	}
	data: Search_Data
	data, ok = search_params_parse_search_request(params)
	if !ok do return
	defer search_data_destroy(data)
	full := text_model_get_full_model_range(m)
	first := Range{search_start.line_number, search_start.column, full.end_line_number, full.end_column}
	rest := Range{1, 1, search_start.line_number, text_model_get_line_max_column(m, search_start.line_number)}
	for range in ([2]Range{first, rest}) {
		found := piece_tree_text_buffer_find_matches_line_by_line(m.buffer, range, data, capture_matches, 1, allocator)
		defer delete(found, allocator)
		if len(found) > 0 do return found[0], true
	}
	return {}, false
}

// Free the match with find_match_destroy.
text_model_find_previous_match :: proc(
	m: ^Text_Model,
	search_string: string16,
	raw_search_start: Position,
	is_regex, match_case: bool,
	word_separators: string,
	capture_matches: bool,
	allocator := context.allocator,
) -> (match: Find_Match, ok: bool) #optional_ok {
	assert_not_disposed(m)
	search_start := text_model_validate_position(m, raw_search_start)
	return text_model_search_find_previous_match(m, {search_string, is_regex, match_case, word_separators}, search_start, capture_matches, allocator)
}

// #endregion
// #region Editing

// Closes the current undo element: the next edit starts a new one.
text_model_push_stack_element :: proc(m: ^Text_Model) {
	edit_stack_push_stack_element(&m.command_manager)
}

// Opens the last undo element again.
text_model_pop_stack_element :: proc(m: ^Text_Model) {
	edit_stack_pop_stack_element(&m.command_manager)
}

// Undoable.
text_model_push_eol :: proc(m: ^Text_Model, eol: End_Of_Line_Sequence) {
	if text_model_get_end_of_line_sequence(m) == eol do return
	begin_edit(m)
	defer end_edit(m)
	ensure_initial_undo_redo_snapshot(m)
	edit_stack_push_eol(&m.command_manager, eol)
}

@(private = "file")
validate_edit_operations :: proc(m: ^Text_Model, raw_operations: []Identified_Single_Edit_Operation, allocator: runtime.Allocator) -> [dynamic]Valid_Annotated_Edit_Operation {
	result := make([dynamic]Valid_Annotated_Edit_Operation, 0, len(raw_operations), allocator)
	for raw in raw_operations {
		op := raw
		op.range = text_model_validate_range(m, raw.range)
		if n := len(op.text); n > 0 && base.text_units(op.text)[n - 1] == '\r' {
			// The text ends with a lone CR. At the end of a CRLF line it would join the line feed that follows.
			if len(text_model_get_eol(m)) == 2 && op.range.end_column == text_model_get_line_max_column(m, op.range.end_line_number) {
				op.text = op.text[:n - 1]
			}
		}
		append(&result, op)
	}
	return result
}

// `edit(edit: TextEdit)`: undoable, without cursors.
text_model_edit :: proc(m: ^Text_Model, edit: Text_Edit, reason: ^Text_Model_Edit_Source = nil) {
	operations := make([]Identified_Single_Edit_Operation, len(edit.replacements))
	defer delete(operations)
	for r, i in edit.replacements do operations[i].operation = {range = r.range, text = r.text}
	text_model_push_edit_operations(m, nil, operations, {}, nil, reason)
}

// Undoable edits; ranges refer to the text before all of them and must not overlap. Returns the selections of
// cursor_state_computer, owned by the caller, or nil.
text_model_push_edit_operations :: proc(
	m: ^Text_Model,
	before_cursor_state: []Selection,
	edit_operations: []Identified_Single_Edit_Operation,
	cursor_state_computer: Cursor_State_Computer,
	group: ^platform.Undo_Redo_Group = nil,
	reason: ^Text_Model_Edit_Source = nil,
	allocator := context.allocator,
) -> []Selection {
	begin_edit(m)
	defer end_edit(m)
	operations := validate_edit_operations(m, edit_operations, event_allocator(m))

	if m.options.trim_auto_whitespace && len(m.trim_auto_whitespace_lines) > 0 {
		// Go through each saved line number and insert a trim whitespace edit
		// if it is safe to do so (no conflicts with other edits).
		incoming := len(operations)

		// Sometimes, auto-formatters change ranges automatically which can cause undesired auto whitespace trimming near the cursor
		// We'll use the following heuristic: if the edits occur near the cursor, then it's ok to trim auto whitespace
		edits_are_near_cursors := true
		for sel in before_cursor_state {
			found_edit_near_sel := false
			for op in operations {
				sel_is_above := op.range.start_line_number > sel.end_line_number
				sel_is_below := sel.start_line_number > op.range.end_line_number
				if !sel_is_above && !sel_is_below {
					found_edit_near_sel = true
					break
				}
			}
			if !found_edit_near_sel {
				edits_are_near_cursors = false
				break
			}
		}

		if edits_are_near_cursors {
			for trim_line_number in m.trim_auto_whitespace_lines {
				max_line_column := text_model_get_line_max_column(m, trim_line_number)
				allow_trim_line := true
				for op in operations[:incoming] {
					r := op.range
					// `trimLine` is completely outside this edit
					if trim_line_number < r.start_line_number || trim_line_number > r.end_line_number do continue
					// At this point:
					//   editRange.startLineNumber <= trimLine <= editRange.endLineNumber
					if trim_line_number == r.start_line_number && range_is_empty(r) && len(op.text) > 0 {
						units := base.text_units(op.text)
						// This edit inserts a new line (and maybe other text) after `trimLine`
						if r.start_column == max_line_column && units[0] == '\n' do continue
						// This edit inserts a new line (and maybe other text) before `trimLine`
						if r.start_column == 1 && units[len(units) - 1] == '\n' do continue
					}
					// Looks like we can't trim this line as it would interfere with an incoming edit
					allow_trim_line = false
					break
				}
				if allow_trim_line {
					append(&operations, Valid_Annotated_Edit_Operation{operation = {range = {trim_line_number, 1, trim_line_number, max_line_column}}})
				}
			}
		}
		clear(&m.trim_auto_whitespace_lines)
	}
	ensure_initial_undo_redo_snapshot(m)
	return edit_stack_push_edit_operation(&m.command_manager, before_cursor_state, operations[:], cursor_state_computer, group, reason, allocator)
}

// Internal: for the edit stack.
text_model_apply_undo :: proc(m: ^Text_Model, changes: []Text_Change, eol: End_Of_Line_Sequence, resulting_alternative_version_id: int, resulting_selection: []Selection) {
	edits := make([]Identified_Single_Edit_Operation, len(changes))
	defer delete(edits)
	for c, i in changes {
		edits[i].range = range_from_positions(text_model_get_position_at(m, c.new_position), text_model_get_position_at(m, text_change_new_end(c)))
		edits[i].text = c.old_text
	}
	apply_undo_redo_edits(m, edits, eol, true, false, resulting_alternative_version_id, resulting_selection)
}

// Internal: for the edit stack.
text_model_apply_redo :: proc(m: ^Text_Model, changes: []Text_Change, eol: End_Of_Line_Sequence, resulting_alternative_version_id: int, resulting_selection: []Selection) {
	edits := make([]Identified_Single_Edit_Operation, len(changes))
	defer delete(edits)
	for c, i in changes {
		edits[i].range = range_from_positions(text_model_get_position_at(m, c.old_position), text_model_get_position_at(m, text_change_old_end(c)))
		edits[i].text = c.new_text
	}
	apply_undo_redo_edits(m, edits, eol, false, true, resulting_alternative_version_id, resulting_selection)
}

@(private = "file")
apply_undo_redo_edits :: proc(
	m: ^Text_Model,
	edits: []Identified_Single_Edit_Operation,
	eol: End_Of_Line_Sequence,
	is_undoing, is_redoing: bool,
	resulting_alternative_version_id: int,
	resulting_selection: []Selection,
) {
	begin_edit(m)
	m.is_undoing = is_undoing
	m.is_redoing = is_redoing
	operations := validate_edit_operations(m, edits, event_allocator(m))
	do_apply_edits(m, operations[:], false, edit_sources_apply_edits(), resulting_selection)
	text_model_set_eol(m, eol)
	text_model_overwrite_alternative_version_id(m, resulting_alternative_version_id)
	m.is_undoing = false
	m.is_redoing = false
	end_edit(m, resulting_selection)
}

// Edits without undo. With compute_undo_edits it returns the edits that revert the change, owned by the caller; free them with
// valid_edit_operations_destroy.
text_model_apply_edits :: proc(
	m: ^Text_Model,
	raw_operations: []Identified_Single_Edit_Operation,
	compute_undo_edits := false,
	reason: ^Text_Model_Edit_Source = nil,
	allocator := context.allocator,
) -> []Valid_Edit_Operation {
	begin_edit(m)
	defer end_edit(m)
	operations := validate_edit_operations(m, raw_operations, event_allocator(m))
	reverse := do_apply_edits(m, operations[:], compute_undo_edits, reason if reason != nil else edit_sources_apply_edits())
	if !compute_undo_edits do return nil
	result := slice.clone(reverse, allocator)
	for &r in result {
		r.text_change = text_change_clone(r.text_change, allocator)
		r.text = r.text_change.old_text
	}
	return result
}

// For the results of text_model_apply_edits.
valid_edit_operations_destroy :: proc(operations: []Valid_Edit_Operation, allocator := context.allocator) {
	for op in operations do text_change_destroy(op.text_change, allocator) // `text` is its old text
	delete(operations, allocator)
}

// Internal: for the edit stack, inside of text_model_push_edit_operations. The result lives as long as that edit.
text_model_apply_validated_edits :: proc(m: ^Text_Model, operations: []Valid_Annotated_Edit_Operation, reason: ^Text_Model_Edit_Source) -> []Valid_Edit_Operation {
	assert(m.event_users > 0)
	begin_edit(m)
	defer end_edit(m)
	return do_apply_edits(m, operations, true, reason)
}

@(private = "file")
do_apply_edits :: proc(
	m: ^Text_Model,
	raw_operations: []Valid_Annotated_Edit_Operation,
	compute_undo_edits: bool,
	reason: ^Text_Model_Edit_Source,
	resulting_selection: []Selection = nil,
) -> []Valid_Edit_Operation {
	allocator := event_allocator(m)
	old_line_count := piece_tree_text_buffer_get_line_count(m.buffer)
	result, ok := piece_tree_text_buffer_apply_edits(m.buffer, raw_operations, m.options.trim_auto_whitespace, compute_undo_edits, allocator)
	if !ok {
		base.on_unexpected_error(base.error_create("Overlapping ranges are not allowed!"))
		return nil
	}
	new_line_count := piece_tree_text_buffer_get_line_count(m.buffer)

	clear(&m.trim_auto_whitespace_lines)
	if len(result.trim_auto_whitespace_line_numbers) > 0 {
		if m.trim_auto_whitespace_lines.allocator.procedure == nil do m.trim_auto_whitespace_lines.allocator = m.allocator
		append(&m.trim_auto_whitespace_lines, ..result.trim_auto_whitespace_line_numbers)
	}

	if len(result.changes) == 0 do return result.reverse_edits

	// We do a first pass to update decorations
	// because we want to read decorations in the second pass
	// where we will emit content change events
	// and we want to read the final decorations
	for change in result.changes {
		decorations_trees_accept_replace(&m.decorations_tree, change.range_offset, change.range_length, len(change.text), change.force_move_markers)
	}

	increase_version_id(m)
	raw_content_changes := make([dynamic]Model_Raw_Change, allocator)
	content_changes := make([]Model_Content_Change, len(result.changes), allocator)
	line_count := old_line_count
	for change, i in result.changes {
		content_changes[i] = change.change
		eol_count, _, _, _ := count_eol(change.text)
		decorations_fire(m)

		start_line_number := change.range.start_line_number
		end_line_number := change.range.end_line_number
		deleting_lines_cnt := end_line_number - start_line_number
		inserting_lines_cnt := eol_count
		editing_lines_cnt := min(deleting_lines_cnt, inserting_lines_cnt)
		change_line_count_delta := inserting_lines_cnt - deleting_lines_cnt
		current_edit_start_line_number := new_line_count - line_count - change_line_count_delta + start_line_number

		for j := editing_lines_cnt; j >= 0; j -= 1 {
			append(&raw_content_changes, Model_Raw_Line_Changed{start_line_number + j, current_edit_start_line_number + j})
		}
		if editing_lines_cnt < deleting_lines_cnt {
			// Must delete some lines
			splice_start_line_number := start_line_number + editing_lines_cnt
			cnt := inserting_lines_cnt - deleting_lines_cnt
			last_untouched_line_post_edit := new_line_count - line_count - cnt + splice_start_line_number
			append(&raw_content_changes, Model_Raw_Lines_Deleted{splice_start_line_number + 1, end_line_number, last_untouched_line_post_edit})
		}
		if editing_lines_cnt < inserting_lines_cnt {
			// Must insert some lines
			splice_line_number := start_line_number + editing_lines_cnt
			cnt := inserting_lines_cnt - editing_lines_cnt
			from_line_number := new_line_count - line_count - cnt + splice_line_number + 1
			append(&raw_content_changes, Model_Raw_Lines_Inserted{splice_line_number + 1, from_line_number, cnt})
		}
		line_count += change_line_count_delta
	}

	reasons := make([]^Text_Model_Edit_Source, 1, allocator)
	reasons[0] = reason
	lengths := make([]int, 1, allocator)
	lengths[0] = len(content_changes)
	emit_content_changed_event(
		m,
		{changes = raw_content_changes[:], version_id = m.version_id, is_undoing = m.is_undoing, is_redoing = m.is_redoing},
		{
			changes = content_changes,
			eol = piece_tree_text_buffer_get_eol(m.buffer),
			version_id = m.version_id,
			is_undoing = m.is_undoing,
			is_redoing = m.is_redoing,
			detailed_reasons = reasons,
			detailed_reasons_change_lengths = lengths,
		},
		resulting_selection,
	)
	return result.reverse_edits
}

// nil when it is done; otherwise the reference is the caller's.
text_model_undo :: proc(m: ^Text_Model) -> ^base.Promise(struct{}) {
	return platform.undo_redo_service_undo(m.undo_redo, m.uri)
}

text_model_can_undo :: proc(m: ^Text_Model) -> bool {
	return platform.undo_redo_service_can_undo(m.undo_redo, m.uri)
}

// nil when it is done; otherwise the reference is the caller's.
text_model_redo :: proc(m: ^Text_Model) -> ^base.Promise(struct{}) {
	return platform.undo_redo_service_redo(m.undo_redo, m.uri)
}

text_model_can_redo :: proc(m: ^Text_Model) -> bool {
	return platform.undo_redo_service_can_redo(m.undo_redo, m.uri)
}

// #endregion
// #region Decorations

// Calls callback(data, accessor). The accessor must not be used afterwards. Decoration events wait until callback returns.
text_model_change_decorations :: proc(m: ^Text_Model, data: rawptr, callback: proc(data: rawptr, accessor: ^Model_Decorations_Change_Accessor), owner_id := 0) {
	assert_not_disposed(m)
	decorations_begin_deferred_emit(m)
	defer decorations_end_deferred_emit(m)
	scope := Accessor_Scope{m, owner_id}
	accessor := Model_Decorations_Change_Accessor {
		data = &scope,
		add_decoration = proc(scope_data: rawptr, range: Range, options: ^Model_Decoration_Options) -> string {
			s := (^Accessor_Scope)(scope_data)
			ids := delta_decorations_impl(s.model, s.owner_id, nil, {{range, options}})
			defer delete(ids)
			return ids[0]
		},
		change_decoration = proc(scope_data: rawptr, id: string, new_range: Range) {
			s := (^Accessor_Scope)(scope_data)
			change_decoration_impl(s.model, s.owner_id, id, new_range)
		},
		change_decoration_options = proc(scope_data: rawptr, id: string, new_options: ^Model_Decoration_Options) {
			s := (^Accessor_Scope)(scope_data)
			change_decoration_options_impl(s.model, s.owner_id, id, new_options)
		},
		remove_decoration = proc(scope_data: rawptr, id: string) {
			s := (^Accessor_Scope)(scope_data)
			delete(delta_decorations_impl(s.model, s.owner_id, {id}, nil))
		},
		delta_decorations = proc(scope_data: rawptr, old_decorations: []string, new_decorations: []Model_Delta_Decoration) -> []string {
			s := (^Accessor_Scope)(scope_data)
			return delta_decorations_impl(s.model, s.owner_id, old_decorations, new_decorations)
		},
	}
	callback(data, &accessor)
}

@(private = "file")
Accessor_Scope :: struct {
	model:    ^Text_Model,
	owner_id: int,
}

// Replaces decorations by others in one step. The slice belongs to the caller, the ids to the model.
// Options that are neither registered nor dynamic are copied.
text_model_delta_decorations :: proc(
	m: ^Text_Model,
	old_decorations: []string,
	new_decorations: []Model_Delta_Decoration,
	owner_id := 0,
	allocator := context.allocator,
) -> []string {
	assert_not_disposed(m)
	if len(old_decorations) == 0 && len(new_decorations) == 0 do return nil // nothing to do
	m.delta_decoration_call_cnt += 1
	defer m.delta_decoration_call_cnt -= 1
	if m.delta_decoration_call_cnt > 1 {
		base.on_unexpected_error(base.error_create("Invoking deltaDecorations recursively could lead to leaking decorations."))
	}
	decorations_begin_deferred_emit(m)
	defer decorations_end_deferred_emit(m)
	return delta_decorations_impl(m, owner_id, old_decorations, new_decorations, false, allocator)
}

// Internal: ranges that follow edits, without events. nil if the id is unknown.
text_model_get_tracked_range :: proc(m: ^Text_Model, id: string) -> Maybe(Range) {
	range, ok := text_model_get_decoration_range(m, id)
	return range if ok else nil
}

// Internal: creates (id ""), changes or, with new_range nil, removes a tracked range. Returns its id, "" if there is none.
text_model_set_tracked_range :: proc(m: ^Text_Model, id: string, new_range: Maybe(Range), new_stickiness: Tracked_Range_Stickiness) -> string {
	node := m.decorations[id] if id != "" else nil
	raw_range, has_range := new_range.?
	if node == nil {
		if !has_range do return "" // node doesn't exist, the request is to delete => nothing to do
		// node doesn't exist, the request is to set => add the tracked range
		ids := delta_decorations_impl(m, 0, nil, {{raw_range, &tracked_range_options[new_stickiness]}}, true)
		defer delete(ids)
		return ids[0]
	}
	if !has_range {
		// node exists, the request is to delete => delete node
		decorations_trees_delete(&m.decorations_tree, node)
		destroy_decoration(m, node)
		return ""
	}
	// node exists, the request is to set => change the tracked range and its options
	range := text_model_validate_range_relaxed(m, raw_range)
	decorations_trees_delete(&m.decorations_tree, node)
	reset_node(m, node, range)
	set_node_options(node, &tracked_range_options[new_stickiness])
	decorations_trees_insert(&m.decorations_tree, node)
	return node.id
}

text_model_remove_all_decorations_with_owner_id :: proc(m: ^Text_Model, owner_id: int) {
	if m.is_disposed do return
	nodes: [dynamic]^Interval_Node
	defer delete(nodes)
	for tree in decorations_trees_all(&m.decorations_tree) do interval_tree_collect_nodes_from_owner(tree, owner_id, &nodes)
	for node in nodes {
		decorations_trees_delete(&m.decorations_tree, node)
		destroy_decoration(m, node)
	}
}

// Borrowed; nil if the id is unknown.
text_model_get_decoration_options :: proc(m: ^Text_Model, decoration_id: string) -> ^Model_Decoration_Options {
	node := m.decorations[decoration_id]
	return node.options if node != nil else nil
}

text_model_get_decoration_range :: proc(m: ^Text_Model, decoration_id: string) -> (range: Range, ok: bool) #optional_ok {
	node := m.decorations[decoration_id]
	if node == nil do return
	return decorations_trees_get_node_range(&m.decorations_tree, m, node), true
}

// owner_id 0 returns the decorations of every owner. The slice belongs to the caller, its content to the model.
text_model_get_line_decorations :: proc(m: ^Text_Model, line_number: int, owner_id := 0, filter_out_validation := false, filter_font_decorations := false, allocator := context.allocator) -> []Model_Decoration {
	if line_number < 1 || line_number > text_model_get_line_count(m) do return nil
	return text_model_get_lines_decorations(m, line_number, line_number, owner_id, filter_out_validation, filter_font_decorations, false, allocator)
}

text_model_get_lines_decorations :: proc(
	m: ^Text_Model,
	raw_start_line_number, raw_end_line_number: int,
	owner_id := 0,
	filter_out_validation := false,
	filter_font_decorations := false,
	only_margin_decorations := false,
	allocator := context.allocator,
) -> []Model_Decoration {
	line_count := text_model_get_line_count(m)
	start_line_number := clamp(raw_start_line_number, 1, line_count)
	end_line_number := clamp(raw_end_line_number, 1, line_count)
	range := Range{start_line_number, 1, end_line_number, text_model_get_line_max_column(m, end_line_number)}
	result := make([dynamic]Model_Decoration, allocator)
	get_decorations_in_range(m, range, {owner_id, filter_out_validation, filter_font_decorations, only_margin_decorations}, &result)
	colorized_bracket_pairs_decoration_provider_get_decorations_in_range(m.decoration_provider, range, owner_id, filter_out_validation, false, &result)
	return result[:]
}

text_model_get_decorations_in_range :: proc(
	m: ^Text_Model,
	range: Range,
	owner_id := 0,
	filter_out_validation := false,
	filter_font_decorations := false,
	only_minimap_decorations := false,
	only_margin_decorations := false,
	allocator := context.allocator,
) -> []Model_Decoration {
	validated := text_model_validate_range(m, range)
	result := make([dynamic]Model_Decoration, allocator)
	get_decorations_in_range(m, validated, {owner_id, filter_out_validation, filter_font_decorations, only_margin_decorations}, &result)
	colorized_bracket_pairs_decoration_provider_get_decorations_in_range(m.decoration_provider, validated, owner_id, filter_out_validation, only_minimap_decorations, &result)
	return result[:]
}

@(private = "file")
range_offsets :: proc(m: ^Text_Model, range: Range) -> (start, end: int) {
	return piece_tree_text_buffer_get_offset_at(m.buffer, range.start_line_number, range.start_column),
	       piece_tree_text_buffer_get_offset_at(m.buffer, range.end_line_number, range.end_column)
}

@(private = "file")
get_decorations_in_range :: proc(m: ^Text_Model, range: Range, filter: Interval_Filter, result: ^[dynamic]Model_Decoration) {
	start, end := range_offsets(m, range)
	query := Decorations_Query{filter = filter, interval = [2]int{start, end}}
	decorations_trees_query(&m.decorations_tree, m, query, result)
}

text_model_get_overview_ruler_decorations :: proc(m: ^Text_Model, owner_id := 0, filter_out_validation := false, filter_font_decorations := false, allocator := context.allocator) -> []Model_Decoration {
	return query_decorations(m, {filter = {owner_id, filter_out_validation, filter_font_decorations, false}, trees = {.Overview_Ruler}}, allocator)
}

text_model_get_injected_text_decorations :: proc(m: ^Text_Model, owner_id := 0, allocator := context.allocator) -> []Model_Decoration {
	return query_decorations(m, {filter = {owner_id = owner_id}, trees = {.Injected_Text}, test = .Visible_Injected_Text}, allocator)
}

text_model_get_custom_line_heights_decorations :: proc(m: ^Text_Model, owner_id := 0, allocator := context.allocator) -> []Model_Decoration {
	return query_decorations(m, {filter = {owner_id = owner_id}, test = .Line_Height}, allocator)
}

text_model_get_custom_line_heights_decorations_in_range :: proc(m: ^Text_Model, range: Range, owner_id := 0, allocator := context.allocator) -> []Model_Decoration {
	interval := [2]int{text_model_get_offset_at(m, range_get_start_position(range)), text_model_get_offset_at(m, range_get_end_position(range))}
	return query_decorations(m, {filter = {owner_id = owner_id}, interval = interval, test = .Line_Height}, allocator)
}

// Sorted by column. The slice belongs to the caller, the options to the decorations.
text_model_get_line_injected_text :: proc(m: ^Text_Model, line_number: int, owner_id := 0, allocator := context.allocator) -> []Line_Injected_Text {
	start := piece_tree_text_buffer_get_offset_at(m.buffer, line_number, 1)
	end := start + piece_tree_text_buffer_get_line_length(m.buffer, line_number)
	decorations := query_decorations(m, {filter = {owner_id = owner_id}, interval = [2]int{start, end}, trees = {.Injected_Text}, test = .Visible_Injected_Text})
	defer delete(decorations)
	if len(decorations) == 0 do return nil
	all := line_injected_text_from_decorations(decorations)
	defer delete(all)
	result := make([dynamic]Line_Injected_Text, 0, len(all), allocator)
	for t in all do if t.line_number == line_number do append(&result, t)
	return result[:]
}

text_model_get_font_decorations_in_range :: proc(m: ^Text_Model, range: Range, owner_id := 0, allocator := context.allocator) -> []Model_Decoration {
	start, end := range_offsets(m, range)
	return query_decorations(m, {filter = {owner_id = owner_id}, interval = [2]int{start, end}, trees = {.Normal}, test = .Affects_Font}, allocator)
}

text_model_get_all_decorations :: proc(m: ^Text_Model, owner_id := 0, filter_out_validation := false, filter_font_decorations := false, allocator := context.allocator) -> []Model_Decoration {
	result := make([dynamic]Model_Decoration, allocator)
	decorations_trees_query(&m.decorations_tree, m, {filter = {owner_id, filter_out_validation, filter_font_decorations, false}}, &result)
	colorized_bracket_pairs_decoration_provider_get_all_decorations(m.decoration_provider, owner_id, filter_out_validation, &result)
	return result[:]
}

text_model_get_all_margin_decorations :: proc(m: ^Text_Model, owner_id := 0, allocator := context.allocator) -> []Model_Decoration {
	return query_decorations(m, {filter = {owner_id = owner_id, only_margin_decorations = true}}, allocator)
}

@(private = "file")
query_decorations :: proc(m: ^Text_Model, query: Decorations_Query, allocator := context.allocator) -> []Model_Decoration {
	result := make([dynamic]Model_Decoration, allocator)
	decorations_trees_query(&m.decorations_tree, m, query, &result)
	return result[:]
}

@(private = "file")
reset_node :: proc(m: ^Text_Model, node: ^Interval_Node, range: Range) {
	start, end := range_offsets(m, range)
	interval_node_reset(node, m.version_id, start, end, range)
}

// The node must be out of the trees.
@(private = "file")
destroy_decoration :: proc(m: ^Text_Model, node: ^Interval_Node) {
	delete_key(&m.decorations, node.id)
	model_decoration_options_release(node.options)
	free(node, m.allocator)
}

@(private = "file")
drop_all_decorations :: proc(m: ^Text_Model) {
	for _, node in m.decorations {
		model_decoration_options_release(node.options)
		free(node, m.allocator)
	}
	clear(&m.decorations)
	decorations_trees_init(&m.decorations_tree)
}

// Remembers which lines look different because of a decoration at this range. `removed`: it goes away.
@(private = "file")
record_affected_lines :: proc(m: ^Text_Model, owner_id: int, node: ^Interval_Node, options: ^Model_Decoration_Options, range: Range, removed: bool) {
	e := &m.decorations_emitter
	if options.after != nil do base.js_map_set(&e.affected_injected_text_lines, range.end_line_number, struct{}{})
	if options.before != nil do base.js_map_set(&e.affected_injected_text_lines, range.start_line_number, struct{}{})
	key := Affected_Line{owner_id, node.id, range.start_line_number}
	if options.line_height != 0 {
		line_height: Maybe(f64)
		if !removed do line_height = options.line_height
		base.js_map_set(&e.affected_line_heights, key, line_height)
	}
	if options.affects_font do base.js_map_set(&e.affected_font_lines, key, struct{}{})
}

@(private = "file")
change_decoration_impl :: proc(m: ^Text_Model, owner_id: int, decoration_id: string, raw_range: Range) {
	node := m.decorations[decoration_id]
	if node == nil do return
	record_affected_lines(m, owner_id, node, node.options, decorations_trees_get_node_range(&m.decorations_tree, m, node), true)

	range := text_model_validate_range_relaxed(m, raw_range)
	decorations_trees_delete(&m.decorations_tree, node)
	reset_node(m, node, range)
	decorations_trees_insert(&m.decorations_tree, node)
	decorations_check_affected_and_fire(m, node.options)
	record_affected_lines(m, owner_id, node, node.options, range, false)
}

@(private = "file")
change_decoration_options_impl :: proc(m: ^Text_Model, owner_id: int, decoration_id: string, raw_options: ^Model_Decoration_Options) {
	node := m.decorations[decoration_id]
	if node == nil do return
	options := model_decoration_options_retain(raw_options)
	defer model_decoration_options_release(options)

	decorations_check_affected_and_fire(m, node.options)
	decorations_check_affected_and_fire(m, options)

	range := decorations_trees_get_node_range(&m.decorations_tree, m, node)
	record_affected_lines(m, owner_id, node, node.options, range, true)
	record_affected_lines(m, owner_id, node, options, range, false)

	if tree_kind_of(node.options) != tree_kind_of(options) {
		// Delete + Insert due to overview ruler or injected text status change. The offsets of the node are relative to its
		// place in the old tree (upstream forgets that), so take the absolute ones.
		decorations_trees_delete(&m.decorations_tree, node)
		interval_node_reset(node, m.version_id, node.cached_absolute_start, node.cached_absolute_end, range)
		set_node_options(node, options)
		decorations_trees_insert(&m.decorations_tree, node)
	} else {
		set_node_options(node, options)
	}
}

@(private = "file")
delta_decorations_impl :: proc(
	m: ^Text_Model,
	owner_id: int,
	old_decorations_ids: []string,
	new_decorations: []Model_Delta_Decoration,
	suppress_events := false,
	allocator := context.allocator,
) -> []string {
	decorations_begin_deferred_emit(m)
	defer decorations_end_deferred_emit(m)
	if m.decorations.allocator.procedure == nil do m.decorations.allocator = m.allocator

	result := make([]string, len(new_decorations), allocator)
	old_index, new_index := 0, 0
	for old_index < len(old_decorations_ids) || new_index < len(new_decorations) {
		node: ^Interval_Node
		for node == nil && old_index < len(old_decorations_ids) {
			// (1) get ourselves an old node
			node = m.decorations[old_decorations_ids[old_index]]
			old_index += 1
		}
		if node != nil {
			// (2) remove the node from the tree (if it exists)
			options := node.options
			if options.after != nil || options.before != nil || options.line_height != 0 || options.affects_font {
				record_affected_lines(m, owner_id, node, options, decorations_trees_get_node_range(&m.decorations_tree, m, node), true)
			}
			decorations_trees_delete(&m.decorations_tree, node)
			if !suppress_events do decorations_check_affected_and_fire(m, options)
		}

		if new_index < len(new_decorations) {
			// (3) create a new node if necessary
			if node == nil {
				m.last_decoration_id += 1
				id := fmt.aprintf("%c;%d", rune(m.instance_id), m.last_decoration_id, allocator = virtual.arena_allocator(&m.decoration_ids))
				node = interval_node_create(id, 0, 0, m.allocator)
				m.decorations[id] = node
			}
			// (4) initialize node
			range := text_model_validate_range_relaxed(m, new_decorations[new_index].range)
			node.owner_id = owner_id
			reset_node(m, node, range)
			set_node_options(node, new_decorations[new_index].options)
			record_affected_lines(m, owner_id, node, node.options, range, false)
			if !suppress_events do decorations_check_affected_and_fire(m, node.options)

			decorations_trees_insert(&m.decorations_tree, node)
			result[new_index] = node.id
			new_index += 1
		} else if node != nil {
			destroy_decoration(m, node)
		}
	}
	return result
}

// Takes a reference to the new options and drops the one to the old.
@(private = "file")
set_node_options :: proc(node: ^Interval_Node, options: ^Model_Decoration_Options) {
	old := node.options
	interval_node_set_options(node, model_decoration_options_retain(options))
	if old != nil do model_decoration_options_release(old)
}

// #endregion
// #region Tokenization

text_model_get_language_id :: proc(m: ^Text_Model) -> string {
	return tokenization_text_model_part_get_language_id(m.tokenization)
}

@(private = "file")
listen_to_language_selection :: proc(m: ^Text_Model, selection: ^Language_Selection, source: string) {
	m.language_selection = selection
	delete(m.language_selection_source, m.allocator)
	m.language_selection_source = strings.clone(source, m.allocator)
	base.mutable_disposable_set(&m.language_selection_listener, base.subscribe(&selection.on_did_change, m, proc(data: rawptr, language_id: string) {
		model := (^Text_Model)(data)
		set_language(model, language_id, model.language_selection_source)
	}))
}

// source says who asked; "" = "api".
text_model_set_language :: proc(m: ^Text_Model, language_id_or_selection: Language_Id_Or_Selection, source := "") {
	switch v in language_id_or_selection {
	case string:
		base.mutable_disposable_clear(&m.language_selection_listener)
		m.language_selection = nil
		set_language(m, v, source)
	case ^Language_Selection:
		listen_to_language_selection(m, v, source)
		set_language(m, v.language_id, source)
	}
}

@(private = "file")
set_language :: proc(m: ^Text_Model, language_id, source: string) {
	tokenization_text_model_part_set_language_id(m.tokenization, language_id, source)
	language_service_request_rich_language_features(m.language, language_id)
}

text_model_get_language_id_at_position :: proc(m: ^Text_Model, line_number, column: int) -> string {
	return tokenization_text_model_part_get_language_id_at_position(m.tokenization, line_number, column)
}

// The word is borrowed until the next edit.
text_model_get_word_at_position :: proc(m: ^Text_Model, position: Position) -> (word: Word_At_Position, ok: bool) #optional_ok {
	return tokenization_text_model_part_get_word_at_position(m.tokenization, position)
}

// The part of the word before the position, "" if there is none. Borrowed until the next edit.
text_model_get_word_until_position :: proc(m: ^Text_Model, position: Position) -> Word_At_Position {
	return tokenization_text_model_part_get_word_until_position(m.tokenization, position)
}

// #endregion

text_model_normalize_position :: proc(m: ^Text_Model, position: Position, affinity: Position_Affinity) -> Position {
	return position
}

// Gets the column at which indentation stops at a given line.
text_model_get_line_indent_column :: proc(m: ^Text_Model, line_number: int) -> int {
	// Columns start with 1.
	return indent_of_line(text_model_get_line_content(m, line_number)) + 1
}

// For logs. Owned by the caller.
text_model_to_string :: proc(m: ^Text_Model, allocator := context.allocator) -> string {
	uri := base.uri_to_string(m.uri)
	defer delete(uri)
	return fmt.aprintf("TextModel(%s)", uri, allocator = allocator)
}

// The tokens of a line with injected text applied. injection_offsets nil returns `tokens`; otherwise the result owns its memory:
// use an arena, or line_tokens_destroy(..., true).
get_line_tokens_with_injections :: proc(tokens: Line_Tokens, injection_options: []^Injected_Text_Options, injection_offsets: []int, allocator := context.allocator) -> Line_Tokens {
	if len(injection_offsets) == 0 do return tokens
	to_insert: [dynamic]Inserted_Token
	defer delete(to_insert)
	for offset, i in injection_offsets {
		options := injection_options[i]
		if options.tokens != nil {
			at := 0
			for info in options.tokens.token_info {
				end := min(at + info.length, len(options.content))
				append(&to_insert, Inserted_Token{offset, options.content[min(at, end):end], info.metadata})
				at = end
			}
		} else {
			append(&to_insert, Inserted_Token{offset, options.content, LINE_TOKENS_DEFAULT_TOKEN_METADATA})
		}
	}
	return line_tokens_with_inserted(tokens, to_insert[:], allocator)
}

indent_of_line :: proc(line: string16) -> int {
	for c, i in base.text_units(line) do if c != ' ' && c != '\t' do return i
	return len(line)
}

// #region Decorations trees

Decorations_Tree_Kind :: enum u8 {
	Normal, // all the simple decorations
	Overview_Ruler, // decorations that render in the overview ruler, to get them quickly
	Injected_Text,
}

Decorations_Trees :: struct {
	trees: [Decorations_Tree_Kind]Interval_Tree,
}

@(private = "file")
Decoration_Test :: enum u8 {
	None,
	Visible_Injected_Text,
	Line_Height,
	Affects_Font,
}

@(private = "file")
Decorations_Query :: struct {
	filter:   Interval_Filter,
	interval: Maybe([2]int), // nil: everywhere
	trees:    bit_set[Decorations_Tree_Kind; u8], // empty: all
	test:     Decoration_Test,
}

@(private = "file")
decorations_trees_init :: proc(d: ^Decorations_Trees) {
	for &t in d.trees do interval_tree_init(&t)
}

@(private = "file")
decorations_trees_all :: proc(d: ^Decorations_Trees) -> [3]^Interval_Tree {
	return {&d.trees[.Normal], &d.trees[.Overview_Ruler], &d.trees[.Injected_Text]}
}

@(private = "file")
tree_kind_of :: proc(options: ^Model_Decoration_Options) -> Decorations_Tree_Kind {
	if options.after != nil || options.before != nil do return .Injected_Text
	if options.overview_ruler != nil && has_color(options.overview_ruler.color) do return .Overview_Ruler
	return .Normal
}

@(private = "file")
has_color :: proc(c: Decoration_Color) -> bool {
	text, is_text := c.(string)
	return c != nil && (!is_text || text != "")
}

@(private = "file")
decorations_trees_ensure_all_nodes_have_ranges :: proc(d: ^Decorations_Trees, m: ^Text_Model) {
	nodes: [dynamic]^Interval_Node
	defer delete(nodes)
	for tree in decorations_trees_all(d) do interval_tree_search(tree, {}, m.version_id, &nodes)
	for node in nodes do ensure_node_has_range(m, node)
}

@(private = "file")
ensure_node_has_range :: proc(m: ^Text_Model, node: ^Interval_Node) -> Range {
	range, ok := node.range.?
	if !ok {
		range = text_model_get_range_at(m, node.cached_absolute_start, node.cached_absolute_end)
		node.range = range
	}
	return range
}

@(private = "file")
decorations_trees_query :: proc(d: ^Decorations_Trees, m: ^Text_Model, q: Decorations_Query, result: ^[dynamic]Model_Decoration) {
	nodes: [dynamic]^Interval_Node
	defer delete(nodes)
	for &tree, kind in d.trees {
		if q.trees != {} && kind not_in q.trees do continue
		if interval, ok := q.interval.?; ok do interval_tree_interval_search(&tree, interval[0], interval[1], q.filter, m.version_id, &nodes)
		else do interval_tree_search(&tree, q.filter, m.version_id, &nodes)
	}
	for node in nodes {
		range := ensure_node_has_range(m, node)
		switch q.test {
		case .None:
		case .Visible_Injected_Text: if !node.options.show_if_collapsed && range_is_empty(range) do continue
		case .Line_Height: if node.options.line_height == 0 do continue
		case .Affects_Font: if !node.options.affects_font do continue
		}
		append(result, Model_Decoration{node.id, node.owner_id, range, node.options})
	}
}

@(private = "file")
decorations_trees_insert :: proc(d: ^Decorations_Trees, node: ^Interval_Node) {
	interval_tree_insert(&d.trees[tree_kind_of(node.options)], node)
}

@(private = "file")
decorations_trees_delete :: proc(d: ^Decorations_Trees, node: ^Interval_Node) {
	interval_tree_delete(&d.trees[tree_kind_of(node.options)], node)
}

@(private = "file")
decorations_trees_get_node_range :: proc(d: ^Decorations_Trees, m: ^Text_Model, node: ^Interval_Node) -> Range {
	if node.cached_version_id != m.version_id do interval_tree_resolve_node(&d.trees[tree_kind_of(node.options)], node, m.version_id)
	return ensure_node_has_range(m, node)
}

@(private = "file")
decorations_trees_accept_replace :: proc(d: ^Decorations_Trees, offset, length, text_length: int, force_move_markers: bool) {
	for &tree in d.trees do interval_tree_accept_replace(&tree, offset, length, text_length, force_move_markers)
}

// #endregion
// #region Decoration options

@(private = "file")
REGISTERED :: -1 // `refs` of options that live forever

@(private = "file")
tracked_range_options := [Tracked_Range_Stickiness]Model_Decoration_Options {
	.Always_Grows_When_Typing_At_Edges = {refs = REGISTERED, description = "tracked-range-always-grows-when-typing-at-edges", stickiness = .Always_Grows_When_Typing_At_Edges},
	.Never_Grows_When_Typing_At_Edges = {refs = REGISTERED, description = "tracked-range-never-grows-when-typing-at-edges", stickiness = .Never_Grows_When_Typing_At_Edges},
	.Grows_Only_When_Typing_Before = {refs = REGISTERED, description = "tracked-range-grows-only-when-typing-before", stickiness = .Grows_Only_When_Typing_Before},
	.Grows_Only_When_Typing_After = {refs = REGISTERED, description = "tracked-range-grows-only-when-typing-after", stickiness = .Grows_Only_When_Typing_After},
}

// `ModelDecorationOptions.EMPTY`. Lives forever.
model_decoration_options_empty := Model_Decoration_Options {
	refs        = REGISTERED,
	description = "empty",
}

@(private = "file")
clean_class_name :: proc(class_name: string, allocator: runtime.Allocator) -> string {
	out := make([]u8, len(class_name), allocator)
	for c, i in transmute([]u8)class_name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_': out[i] = c
		case: out[i] = ' '
		}
	}
	return string(out)
}

@(private = "file")
clone_messages :: proc(messages: []base.Markdown_String, allocator: runtime.Allocator) -> []base.Markdown_String {
	if len(messages) == 0 do return nil
	out := make([]base.Markdown_String, len(messages), allocator)
	for message, i in messages do out[i] = base.markdown_string_clone(message, allocator)
	return out
}

@(private = "file")
destroy_messages :: proc(messages: []base.Markdown_String, allocator: runtime.Allocator) {
	for &message in messages do base.markdown_string_destroy(&message)
	delete(messages, allocator)
}

@(private = "file")
clone_color :: proc(c: Decoration_Color, allocator: runtime.Allocator) -> Decoration_Color {
	switch v in c {
	case string: return strings.clone(v, allocator)
	case base.Theme_Color: return base.Theme_Color{strings.clone(v.id, allocator)}
	}
	return nil
}

@(private = "file")
destroy_color :: proc(c: Decoration_Color, allocator: runtime.Allocator) {
	switch v in c {
	case string: delete(v, allocator)
	case base.Theme_Color: delete(v.id, allocator)
	}
}

@(private = "file")
clone_injected_text :: proc(options: ^Injected_Text_Options, allocator: runtime.Allocator) -> ^Injected_Text_Options {
	if options == nil do return nil
	o := new_clone(options^, allocator)
	o.content = base.text_clone(o.content, allocator)
	if o.tokens != nil do o.tokens = token_array_create(o.tokens.token_info, allocator)
	o.inline_class_name = clean_class_name(o.inline_class_name, allocator)
	if width, ok := o.width_in_em.?; ok && !(width >= 0 && width < max(f64)) do o.width_in_em = nil
	return o
}

@(private = "file")
destroy_injected_text :: proc(o: ^Injected_Text_Options, allocator: runtime.Allocator) {
	if o == nil do return
	base.text_delete_utf16(o.content, allocator)
	token_array_destroy(o.tokens)
	delete(o.inline_class_name, allocator)
	free(o, allocator)
}

@(private = "file")
options_create :: proc(source: Model_Decoration_Options, refs: int) -> ^Model_Decoration_Options {
	allocator := runtime.heap_allocator()
	o := new_clone(source, allocator)
	o.refs = refs
	o.description = strings.clone(o.description, allocator)
	for name in class_names(o) do name^ = clean_class_name(name^, allocator)
	o.glyph_margin_hover_message = clone_messages(o.glyph_margin_hover_message, allocator)
	o.hover_message = clone_messages(o.hover_message, allocator)
	o.line_number_hover_message = clone_messages(o.line_number_hover_message, allocator)
	o.hover_message_copy_content = base.text_clone(o.hover_message_copy_content, allocator)
	o.lines_decorations_tooltip = base.html_attribute_encode_value(o.lines_decorations_tooltip, allocator)
	o.line_height = min(o.line_height, LINE_HEIGHT_CEILING)
	o.affects_font = o.font_size != "" || o.font_family != "" || o.font_weight != "" || o.font_style != ""
	o.font_family = strings.clone(o.font_family, allocator)
	o.font_size = strings.clone(o.font_size, allocator)
	o.font_weight = strings.clone(o.font_weight, allocator)
	o.font_style = strings.clone(o.font_style, allocator)
	if o.overview_ruler != nil {
		r := new_clone(o.overview_ruler^, allocator)
		r.color = clone_color(r.color, allocator)
		r.dark_color = clone_color(r.dark_color, allocator)
		if r.position == Overview_Ruler_Lane(0) do r.position = .Center
		r.resolved_color = ""
		o.overview_ruler = r
	}
	if o.minimap != nil {
		r := new_clone(o.minimap^, allocator)
		r.color = clone_color(r.color, allocator)
		r.dark_color = clone_color(r.dark_color, allocator)
		r.section_header_text = strings.clone(r.section_header_text, allocator)
		r.resolved_color = nil
		o.minimap = r
	}
	if o.glyph_margin_class_name == "" {
		o.glyph_margin = nil
	} else {
		glyph_margin := o.glyph_margin.? or_else {}
		if glyph_margin.position == Glyph_Margin_Lane(0) do glyph_margin.position = .Center
		o.glyph_margin = glyph_margin
	}
	o.after = clone_injected_text(o.after, allocator)
	o.before = clone_injected_text(o.before, allocator)
	return o
}

@(private = "file")
class_names :: proc(o: ^Model_Decoration_Options) -> [11]^string {
	return {
		&o.class_name, &o.block_class_name, &o.glyph_margin_class_name, &o.lines_decorations_class_name, &o.line_number_class_name,
		&o.first_line_decoration_class_name, &o.margin_class_name, &o.inline_class_name, &o.before_content_class_name,
		&o.after_content_class_name, &o.description,
	}
}

// Copies options that then live forever: for constants. `ModelDecorationOptions.register`.
model_decoration_options_register :: proc(options: Model_Decoration_Options) -> ^Model_Decoration_Options {
	return options_create(options, REGISTERED)
}

// Copies options. The caller owns one reference; drop it with model_decoration_options_release.
model_decoration_options_create_dynamic :: proc(options: Model_Decoration_Options) -> ^Model_Decoration_Options {
	return options_create(options, 1)
}

// One more reference. Plain options, with `refs` 0, are copied (`_normalizeOptions`), so use the result.
model_decoration_options_retain :: proc(options: ^Model_Decoration_Options) -> ^Model_Decoration_Options {
	if options.refs == 0 do return options_create(options^, 1)
	if options.refs > 0 do options.refs += 1
	return options
}

model_decoration_options_release :: proc(o: ^Model_Decoration_Options) {
	if o == nil || o.refs <= 0 do return
	o.refs -= 1
	if o.refs > 0 do return
	allocator := runtime.heap_allocator()
	for name in class_names(o) do delete(name^, allocator)
	destroy_messages(o.glyph_margin_hover_message, allocator)
	destroy_messages(o.hover_message, allocator)
	destroy_messages(o.line_number_hover_message, allocator)
	base.text_delete_utf16(o.hover_message_copy_content, allocator)
	delete(o.lines_decorations_tooltip, allocator)
	delete(o.font_family, allocator)
	delete(o.font_size, allocator)
	delete(o.font_weight, allocator)
	delete(o.font_style, allocator)
	if r := o.overview_ruler; r != nil {
		destroy_color(r.color, allocator)
		destroy_color(r.dark_color, allocator)
		model_decoration_overview_ruler_options_invalidate_cached_color(r)
		free(r, allocator)
	}
	if r := o.minimap; r != nil {
		destroy_color(r.color, allocator)
		destroy_color(r.dark_color, allocator)
		delete(r.section_header_text, allocator)
		free(r, allocator)
	}
	destroy_injected_text(o.after, allocator)
	destroy_injected_text(o.before, allocator)
	free(o, allocator)
}

// #endregion
// #region Decoration events

@(private = "file")
Affected_Line :: struct {
	owner_id:      int,
	decoration_id: string,
	line_number:   int,
}

Did_Change_Decorations_Emitter :: struct {
	deferred_cnt:                 int,
	should_fire_deferred:         bool,
	event:                        Model_Decorations_Changed_Event,
	affected_injected_text_lines: base.Js_Map(int, struct{}),
	affected_line_heights:        base.Js_Map(Affected_Line, Maybe(f64)),
	affected_font_lines:          base.Js_Map(Affected_Line, struct{}),
}

@(private = "file")
decorations_emitter_clear :: proc(e: ^Did_Change_Decorations_Emitter) {
	base.js_map_destroy(&e.affected_injected_text_lines)
	base.js_map_destroy(&e.affected_line_heights)
	base.js_map_destroy(&e.affected_font_lines)
	e.affected_injected_text_lines, e.affected_line_heights, e.affected_font_lines = {}, {}, {}
}

@(private = "file")
decorations_begin_deferred_emit :: proc(m: ^Text_Model) {
	m.decorations_emitter.deferred_cnt += 1
}

@(private = "file")
decorations_end_deferred_emit :: proc(m: ^Text_Model) {
	e := &m.decorations_emitter
	e.deferred_cnt -= 1
	if e.deferred_cnt != 0 do return
	if e.should_fire_deferred do decorations_do_fire(m)
	else do decorations_emitter_clear(e)
}

@(private = "file")
decorations_check_affected_and_fire :: proc(m: ^Text_Model, o: ^Model_Decoration_Options) {
	e := &m.decorations_emitter.event
	e.affects_minimap ||= o.minimap != nil && o.minimap.position != Minimap_Position(0)
	e.affects_overview_ruler ||= o.overview_ruler != nil && has_color(o.overview_ruler.color)
	e.affects_glyph_margin ||= o.glyph_margin_class_name != ""
	e.affects_line_number ||= o.line_number_class_name != ""
	decorations_try_fire(m)
}

@(private = "file")
decorations_fire :: proc(m: ^Text_Model) {
	e := &m.decorations_emitter.event
	e.affects_minimap = true
	e.affects_overview_ruler = true
	e.affects_glyph_margin = true
	decorations_try_fire(m)
}

@(private = "file")
decorations_try_fire :: proc(m: ^Text_Model) {
	if m.decorations_emitter.deferred_cnt == 0 do decorations_do_fire(m)
	else do m.decorations_emitter.should_fire_deferred = true
}

@(private = "file")
decorations_do_fire :: proc(m: ^Text_Model) {
	// Take the state out first: listeners may change decorations again.
	fired := m.decorations_emitter
	defer decorations_emitter_clear(&fired)
	m.decorations_emitter = {deferred_cnt = fired.deferred_cnt}

	if n := base.js_map_len(&fired.affected_injected_text_lines); n > 0 {
		changes := make([dynamic]Model_Raw_Line_Changed, 0, n)
		defer delete(changes)
		cursor: base.Js_Map_Cursor
		for line in base.js_map_next(&fired.affected_injected_text_lines, &cursor) do append(&changes, Model_Raw_Line_Changed{line, line})
		on_did_change_content_or_injected_text(m, Model_Injected_Text_Changed_Event{changes[:]})
	}
	if n := base.js_map_len(&fired.affected_line_heights); n > 0 {
		changes := make([dynamic]Model_Line_Height_Changed, 0, n)
		defer delete(changes)
		cursor: base.Js_Map_Cursor
		for line, height in base.js_map_next(&fired.affected_line_heights, &cursor) {
			append(&changes, Model_Line_Height_Changed{line.owner_id, line.decoration_id, line.line_number, height})
		}
		base.fire(&m.on_did_change_line_height, Model_Line_Height_Changed_Event{changes[:]})
	}
	if n := base.js_map_len(&fired.affected_font_lines); n > 0 {
		changes := make([dynamic]Model_Font_Changed, 0, n)
		defer delete(changes)
		cursor: base.Js_Map_Cursor
		for line in base.js_map_next(&fired.affected_font_lines, &cursor) do append(&changes, Model_Font_Changed{line.owner_id, line.line_number})
		base.fire(&m.on_did_change_font, Model_Font_Changed_Event{changes[:]})
	}
	base.fire(&m.on_did_change_decorations, fired.event)
}

// #endregion

// #region Colours of decorations

// The colour as CSS text, "" = none. The result is cached for one theme and borrowed until the cache is invalidated.
model_decoration_overview_ruler_options_get_color :: proc(o: ^Model_Decoration_Overview_Ruler_Options, theme: ^platform.Color_Theme) -> string {
	if o.resolved_color == "" {
		color := o.dark_color if platform.is_dark(theme.type) && has_color(o.dark_color) else o.color
		switch c in color {
		case string: o.resolved_color = strings.clone(c, runtime.heap_allocator())
		case base.Theme_Color:
			if rgba, ok := platform.color_theme_get_color(theme, c.id).?; ok do o.resolved_color = base.color_to_string(rgba, runtime.heap_allocator())
		}
	}
	return o.resolved_color
}

model_decoration_overview_ruler_options_invalidate_cached_color :: proc(o: ^Model_Decoration_Overview_Ruler_Options) {
	delete(o.resolved_color, runtime.heap_allocator())
	o.resolved_color = ""
}

// nil = none, or not a colour.
model_decoration_minimap_options_get_color :: proc(o: ^Model_Decoration_Minimap_Options, theme: ^platform.Color_Theme) -> Maybe(base.Color) {
	if o.resolved_color == nil {
		color := o.dark_color if platform.is_dark(theme.type) && has_color(o.dark_color) else o.color
		switch c in color {
		case string: o.resolved_color = base.color_from_hex(c) // red if it is not one
		case nil: o.resolved_color = base.color_from_hex("")
		case base.Theme_Color: o.resolved_color = platform.color_theme_get_color(theme, c.id)
		}
	}
	return o.resolved_color
}

model_decoration_minimap_options_invalidate_cached_color :: proc(o: ^Model_Decoration_Minimap_Options) {
	o.resolved_color = nil
}

// #endregion
