// Ported from vscode/src/vs/editor/common/services/modelService.ts and model.ts (MIT)
package editor_common

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:time"

import "hc:base"
import "hc:platform"

// Undo stacks of closed files take at most this much memory together.
MODEL_SERVICE_MAX_MEMORY_FOR_CLOSED_FILES_UNDO_STACK :: 20 * 1024 * 1024

// takes 200ms to compute a sha1 on a 10MB model on a new machine
@(private = "file")
MAX_SHA1_MODEL_SIZE :: 10 * 1024 * 1024

@(private = "file")
Model_Data :: struct {
	service:            ^Model_Service,
	model:              ^Text_Model,
	on_will_dispose:    base.Disposable,
	on_language_change: base.Disposable,
}

// What is kept of a closed document so that undo works again when it is reopened unchanged.
@(private = "file")
Disposed_Model_Info :: struct {
	uri:                        base.Uri, // owned
	initial_undo_redo_snapshot: Maybe(platform.Resource_Edit_Stack_Snapshot), // owned
	time:                       time.Time,
	shares_undo_redo_stack:     bool,
	heap_size:                  int,
	sha1:                       string, // owned
	version_id:                 int,
	alternative_version_id:     int,
}

Model_Language_Changed :: struct {
	model:           ^Text_Model,
	old_language_id: string,
}

// All documents, by uri. Main thread only. Models are owned by the service: destroy them with model_service_destroy_model or
// text_model_destroy.
Model_Service :: struct {
	services:                       Text_Model_Services, // for the models
	configuration:                  ^platform.Configuration_Service,
	on_model_added:                 base.Emitter(^Text_Model),
	on_model_removed:               base.Emitter(^Text_Model), // the model is still intact
	on_model_language_changed:      base.Emitter(Model_Language_Changed),
	// The rest is private.
	creation_options:               map[string]Text_Model_Creation_Options, // by language and resource; owns the keys
	models:                         base.Js_Map(string, ^Model_Data), // owns the keys
	disposed_models:                base.Js_Map(string, ^Disposed_Model_Info), // owns the keys
	disposed_models_heap_size:      int,
	on_did_change_configuration:    base.Disposable,
	allocator:                      runtime.Allocator,
}

// The services must outlive this one. Models are allocated from `allocator`.
model_service_create :: proc(services: Text_Model_Services, configuration: ^platform.Configuration_Service, allocator := context.allocator) -> ^Model_Service {
	s := new(Model_Service, allocator)
	s.allocator = allocator
	s.services = services
	s.configuration = configuration
	s.creation_options.allocator = allocator
	base.js_map_init(&s.models, allocator)
	base.js_map_init(&s.disposed_models, allocator)
	s.on_did_change_configuration = base.subscribe(&configuration.on_did_change_configuration, s, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		update_model_options(cast(^Model_Service)data, e)
	})
	return s
}

// Destroys the remaining models.
model_service_destroy :: proc(s: ^Model_Service) {
	if s == nil do return
	context.allocator = s.allocator
	base.dispose(&s.on_did_change_configuration)
	for base.js_map_len(&s.models) > 0 {
		cursor: base.Js_Map_Cursor
		_, data, _ := base.js_map_next(&s.models, &cursor)
		text_model_destroy(data.model) // removes it from the map
	}
	base.js_map_destroy(&s.models)
	cursor: base.Js_Map_Cursor
	for key, info in base.js_map_next(&s.disposed_models, &cursor) {
		delete(key)
		disposed_model_info_destroy(info)
	}
	base.js_map_destroy(&s.disposed_models)
	clear_creation_options(&s.creation_options)
	delete(s.creation_options)
	base.emitter_destroy(&s.on_model_added)
	base.emitter_destroy(&s.on_model_removed)
	base.emitter_destroy(&s.on_model_language_changed)
	free(s)
}

@(private = "file")
clear_creation_options :: proc(options: ^map[string]Text_Model_Creation_Options) {
	for key in options do delete(key, options.allocator)
	clear(options)
}

@(private = "file")
disposed_model_info_destroy :: proc(info: ^Disposed_Model_Info) {
	base.uri_destroy(info.uri)
	if snapshot, ok := info.initial_undo_redo_snapshot.?; ok do platform.resource_edit_stack_snapshot_destroy(&snapshot)
	delete(info.sha1)
	free(info)
}

@(private = "file")
model_id :: proc(resource: base.Uri) -> string {
	return base.uri_to_string(resource, allocator = context.temp_allocator)
}

// ---- Options

@(private = "file")
read_bool :: proc(value: base.Js_Value, default: bool) -> bool {
	switch v in value {
	case nil: return default
	case base.Js_Null: return false
	case bool: return v
	case f64: return v != 0 && v == v
	case string: return v != "false" && v != ""
	case ^base.Js_Array, ^base.Js_Object: return true
	}
	return default
}

@(private = "file")
read_model_options :: proc(s: ^Model_Service, language: string, resource: Maybe(base.Uri), is_for_simple_widget: bool) -> Text_Model_Creation_Options {
	overrides := platform.Configuration_Overrides{language, resource}
	get :: proc(s: ^Model_Service, key: string, overrides: platform.Configuration_Overrides) -> base.Js_Value {
		return platform.configuration_service_get_value(s.configuration, key, overrides)
	}
	o := Text_Model_Creation_Options {
		is_for_simple_widget              = is_for_simple_widget,
		tab_size                          = clamped_int(get(s, "editor.tabSize", overrides), EDITOR_MODEL_DEFAULT_TAB_SIZE, 1, 100),
		indent_size                       = INDENT_SIZE_TAB_SIZE,
		insert_spaces                     = read_bool(get(s, "editor.insertSpaces", overrides), EDITOR_MODEL_DEFAULT_INSERT_SPACES),
		detect_indentation                = read_bool(get(s, "editor.detectIndentation", overrides), EDITOR_MODEL_DEFAULT_DETECT_INDENTATION),
		trim_auto_whitespace              = read_bool(get(s, "editor.trimAutoWhitespace", overrides), EDITOR_MODEL_DEFAULT_TRIM_AUTO_WHITESPACE),
		large_file_optimizations          = read_bool(get(s, "editor.largeFileOptimizations", overrides), EDITOR_MODEL_DEFAULT_LARGE_FILE_OPTIMIZATIONS),
		bracket_pair_colorization_options = {EDITOR_MODEL_DEFAULT_BRACKET_PAIR_COLORIZATION_ENABLED, EDITOR_MODEL_DEFAULT_BRACKET_PAIR_COLORIZATION_INDEPENDENT_COLOR_POOL},
	}
	indent_size := get(s, "editor.indentSize", overrides)
	if text, is_text := indent_size.(string); !is_text || text != "tabSize" do o.indent_size = clamped_int(indent_size, INDENT_SIZE_TAB_SIZE, 1, 100)
	switch get_eol_for_resource(s.configuration, resource, language) {
	case "\r\n": o.default_eol = .CRLF
	case "\n": o.default_eol = .LF
	case: o.default_eol = .CRLF when base.IS_WINDOWS else .LF
	}
	if _, ok := get(s, "editor.bracketPairColorization", overrides).(^base.Js_Object); ok {
		o.bracket_pair_colorization_options = {
			enabled                                 = read_bool(get(s, "editor.bracketPairColorization.enabled", overrides), false),
			independent_color_pool_per_bracket_type = read_bool(get(s, "editor.bracketPairColorization.independentColorPoolPerBracketType", overrides), false),
		}
	}
	return o
}

model_service_get_creation_options :: proc(s: ^Model_Service, language: string, resource: Maybe(base.Uri), is_for_simple_widget: bool) -> Text_Model_Creation_Options {
	key := options_key(language, resource)
	if options, ok := s.creation_options[key]; ok do return options
	options := read_model_options(s, language, resource, is_for_simple_widget)
	s.creation_options[strings.clone(key, s.allocator)] = options
	return options
}

@(private = "file")
options_key :: proc(language: string, resource: Maybe(base.Uri)) -> string {
	uri, ok := resource.?
	return strings.concatenate({language, " ", model_id(uri) if ok else ""}, context.temp_allocator)
}

@(private = "file")
update_model_options :: proc(s: ^Model_Service, e: ^platform.Configuration_Change_Event) {
	old_options := s.creation_options
	s.creation_options = make(map[string]Text_Model_Creation_Options, s.allocator)
	defer {
		clear_creation_options(&old_options)
		delete(old_options)
	}
	for model in model_service_get_models(s, context.temp_allocator) {
		language := text_model_get_language_id(model)
		overrides := platform.Configuration_Overrides{language, model.uri}
		old, has_old := old_options[options_key(language, model.uri)]
		if !platform.configuration_change_event_affects_configuration(e, "editor", overrides) &&
		   !platform.configuration_change_event_affects_configuration(e, "files.eol", overrides) {
			// not affected; the options stay as they were
			if has_old do s.creation_options[strings.clone(options_key(language, model.uri), s.allocator)] = old
			continue
		}
		new := model_service_get_creation_options(s, language, model.uri, model.is_for_simple_widget)
		set_model_options(model, new, old if has_old else nil)
	}
}

@(private = "file")
set_model_options :: proc(model: ^Text_Model, new: Text_Model_Creation_Options, current: Maybe(Text_Model_Creation_Options)) {
	if old, ok := current.?; ok {
		if old.default_eol != new.default_eol && text_model_get_line_count(model) == 1 {
			text_model_set_eol(model, .LF if new.default_eol == .LF else .CRLF)
		}
		if old.detect_indentation == new.detect_indentation &&
		   old.insert_spaces == new.insert_spaces &&
		   old.tab_size == new.tab_size &&
		   old.indent_size == new.indent_size &&
		   old.trim_auto_whitespace == new.trim_auto_whitespace &&
		   old.bracket_pair_colorization_options == new.bracket_pair_colorization_options {
			return // Same indent opts, no need to touch the model
		}
	}
	update := Text_Model_Update_Options {
		trim_auto_whitespace         = new.trim_auto_whitespace,
		bracket_colorization_options = new.bracket_pair_colorization_options,
	}
	if new.detect_indentation {
		text_model_detect_indentation(model, new.insert_spaces, new.tab_size)
	} else {
		update.insert_spaces = new.insert_spaces
		update.tab_size = new.tab_size
		update.indent_size = new.indent_size
	}
	text_model_update_options(model, update)
}

// ---- Closed models

@(private = "file")
insert_disposed_model :: proc(s: ^Model_Service, info: ^Disposed_Model_Info) {
	key := model_id(info.uri)
	if old := take_disposed_model(s, info.uri); old != nil do disposed_model_info_destroy(old)
	base.js_map_set(&s.disposed_models, strings.clone(key), info)
	s.disposed_models_heap_size += info.heap_size
}

// The result belongs to the caller. nil if there is none.
@(private = "file")
take_disposed_model :: proc(s: ^Model_Service, resource: base.Uri) -> ^Disposed_Model_Info {
	id := model_id(resource)
	cursor: base.Js_Map_Cursor
	for key, info in base.js_map_next(&s.disposed_models, &cursor) do if key == id {
		s.disposed_models_heap_size -= info.heap_size
		base.js_map_delete(&s.disposed_models, key)
		delete(key)
		return info
	}
	return nil
}

@(private = "file")
restore_snapshot :: proc(s: ^Model_Service, snapshot: Maybe(platform.Resource_Edit_Stack_Snapshot)) {
	if v, ok := snapshot.?; ok do platform.undo_redo_service_restore_snapshot(s.services.undo_redo, v)
}

@(private = "file")
ensure_disposed_models_heap_size :: proc(s: ^Model_Service, max_heap_size: int) {
	if s.disposed_models_heap_size <= max_heap_size do return
	// we must remove some old undo stack elements to free up some memory
	infos := make([dynamic]^Disposed_Model_Info, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for _, info in base.js_map_next(&s.disposed_models, &cursor) do if !info.shares_undo_redo_stack do append(&infos, info)
	slice.stable_sort_by(infos[:], proc(a, b: ^Disposed_Model_Info) -> bool {return time.diff(a.time, b.time) > 0})
	for info in infos {
		if s.disposed_models_heap_size <= max_heap_size do break
		take_disposed_model(s, info.uri)
		restore_snapshot(s, info.initial_undo_redo_snapshot)
		disposed_model_info_destroy(info)
	}
}

@(private = "file")
is_element_of :: proc(element: ^platform.Undo_Redo_Element, resource: base.Uri) -> bool {
	#partial switch e in edit_stack_element_of(element) {
	case ^Single_Model_Edit_Stack_Element: return single_model_edit_stack_element_matches_resource(e, resource)
	case ^Multi_Model_Edit_Stack_Element: return multi_model_edit_stack_element_matches_resource(e, resource)
	}
	return false
}

// nil: the document was closed.
@(private = "file")
set_element_model :: proc(element: ^platform.Undo_Redo_Element, resource: base.Uri, model: ^Text_Model) {
	#partial switch e in edit_stack_element_of(element) {
	case ^Single_Model_Edit_Stack_Element: single_model_edit_stack_element_set_model(e, model)
	case ^Multi_Model_Edit_Stack_Element: multi_model_edit_stack_element_set_model(e, resource, model)
	}
}

@(private = "file")
element_heap_size :: proc(element: ^platform.Undo_Redo_Element, resource: base.Uri) -> int {
	#partial switch e in edit_stack_element_of(element) {
	case ^Single_Model_Edit_Stack_Element: return single_model_edit_stack_element_heap_size(e)
	case ^Multi_Model_Edit_Stack_Element: return multi_model_edit_stack_element_heap_size(e, resource)
	}
	return 0
}

// Declares the undo elements of the resource usable or not.
@(private = "file")
set_elements_valid :: proc(s: ^Model_Service, resource: base.Uri, valid: bool) {
	uri := resource
	platform.undo_redo_service_set_elements_valid_flag(s.services.undo_redo, resource, valid, &uri, proc(data: rawptr, element: ^platform.Undo_Redo_Element) -> bool {
		return is_element_of(element, (cast(^base.Uri)data)^)
	})
}

@(private = "file")
can_compute_sha1 :: proc(model: ^Text_Model) -> bool {
	return text_model_get_value_length(model) <= MAX_SHA1_MODEL_SIZE
}

@(private = "file")
compute_sha1 :: proc(model: ^Text_Model, allocator: runtime.Allocator) -> string {
	sha1: base.String_SHA1
	base.string_sha1_init(&sha1)
	snapshot := text_model_create_snapshot(model)
	defer if snapshot.destroy != nil do snapshot.destroy(snapshot.data)
	for {
		text, ok := snapshot.read(snapshot.data)
		if !ok do break
		base.string_sha1_update(&sha1, text)
	}
	return base.string_sha1_digest(&sha1, allocator)
}

// ---- Models

// Copies the text and the uri. There must not be a model for the resource yet. A snapshot as source is used up.
model_service_create_model :: proc(
	s: ^Model_Service,
	value: Text_Model_Source,
	language_selection: Language_Id_Or_Selection = nil, // nil: plain text
	resource: Maybe(base.Uri) = nil,
	is_for_simple_widget := false,
) -> ^Text_Model {
	context.allocator = s.allocator
	selection := language_selection
	language: string
	switch v in selection {
	case string: language = v
	case ^Language_Selection: language = v.language_id if v != nil else PLAINTEXT_LANGUAGE_ID
	}
	if language == "" {
		language = PLAINTEXT_LANGUAGE_ID
		selection = PLAINTEXT_LANGUAGE_ID
	}
	if uri, ok := resource.?; ok do assert(model_service_get_model(s, uri) == nil, "ModelService: Cannot add model because it already exists!")

	options := model_service_get_creation_options(s, language, resource, is_for_simple_widget)
	options.is_for_simple_widget = is_for_simple_widget
	model := text_model_create(value, selection, options, resource, s.services)
	if uri, ok := resource.?; ok {
		if info := take_disposed_model(s, uri); info != nil {
			restore_history(s, model, uri, info)
			disposed_model_info_destroy(info)
		}
	}

	data := new_clone(Model_Data{service = s, model = model})
	data.on_will_dispose = base.subscribe(&model.on_will_dispose, data, proc(data: rawptr, _: struct{}) {
		on_will_dispose(cast(^Model_Data)data)
	})
	data.on_language_change = base.subscribe(&model.on_did_change_language, data, proc(data: rawptr, e: Model_Language_Changed_Event) {
		d := cast(^Model_Data)data
		on_did_change_language(d.service, d.model, e.old_language)
	})
	base.js_map_set(&s.models, strings.clone(model_id(model.uri)), data)
	base.fire(&s.on_model_added, model)
	return model
}

// Connects the kept undo elements to the reopened document if its text is the same.
@(private = "file")
restore_history :: proc(s: ^Model_Service, model: ^Text_Model, resource: base.Uri, info: ^Disposed_Model_Info) {
	same_text := can_compute_sha1(model) && compute_sha1(model, context.temp_allocator) == info.sha1
	if !same_text && !info.shares_undo_redo_stack {
		restore_snapshot(s, info.initial_undo_redo_snapshot)
		return
	}
	elements := platform.undo_redo_service_get_elements(s.services.undo_redo, resource, context.temp_allocator)
	for element in elements.past do if is_element_of(element, resource) do set_element_model(element, resource, model)
	for element in elements.future do if is_element_of(element, resource) do set_element_model(element, resource, model)
	set_elements_valid(s, resource, true)
	if same_text {
		text_model_overwrite_version_id(model, info.version_id)
		text_model_overwrite_alternative_version_id(model, info.alternative_version_id)
		text_model_overwrite_initial_undo_redo_snapshot(model, info.initial_undo_redo_snapshot)
		info.initial_undo_redo_snapshot = nil
	}
}

// Changes the text of the model with one undoable edit that covers the lines that differ.
model_service_update_model :: proc(s: ^Model_Service, model: ^Text_Model, value: Text_Model_Source, reason: ^Text_Model_Edit_Source = nil) {
	options := model_service_get_creation_options(s, text_model_get_language_id(model), model.uri, model.is_for_simple_widget)
	buffer := create_text_buffer(value, options.default_eol)
	defer piece_tree_text_buffer_destroy(buffer)
	if text_model_equals_text_buffer(model, buffer) do return // the text is already set in that form

	text_model_push_stack_element(model)
	text_model_push_eol(model, .CRLF if piece_tree_text_buffer_get_eol(buffer) == "\r\n" else .LF)
	if edit, ok := compute_edit(model, buffer); ok {
		edits := [1]Identified_Single_Edit_Operation{{operation = edit}}
		text_model_push_edit_operations(model, nil, edits[:], {}, nil, reason if reason != nil else edit_sources_unknown("updateModel"))
		delete(edit.text)
	}
	text_model_push_stack_element(model)
}

// The edit that brings `model` to the state of `buffer`. Its text is owned by the caller.
@(private = "file")
compute_edit :: proc(model: ^Text_Model, buffer: ^Piece_Tree_Text_Buffer) -> (edit: Single_Edit_Operation, ok: bool) {
	model_lines := text_model_get_line_count(model)
	buffer_lines := piece_tree_text_buffer_get_line_count(buffer)

	prefix := 0
	for prefix < min(model_lines, buffer_lines) &&
	    text_model_get_line_content(model, 1 + prefix) == piece_tree_text_buffer_get_line_content(buffer, 1 + prefix) {
		prefix += 1
	}
	if model_lines == buffer_lines && prefix == model_lines do return // equality case

	suffix := 0
	for suffix < min(model_lines, buffer_lines) - prefix &&
	    text_model_get_line_content(model, model_lines - suffix) == piece_tree_text_buffer_get_line_content(buffer, buffer_lines - suffix) {
		suffix += 1
	}

	old_range, new_range: Range
	if suffix > 0 {
		old_range = {prefix + 1, 1, model_lines - suffix + 1, 1}
		new_range = {prefix + 1, 1, buffer_lines - suffix + 1, 1}
	} else if prefix > 0 {
		old_range = {prefix, text_model_get_line_max_column(model, prefix), model_lines, text_model_get_line_max_column(model, model_lines)}
		new_range = {prefix, 1 + piece_tree_text_buffer_get_line_length(buffer, prefix), buffer_lines, 1 + piece_tree_text_buffer_get_line_length(buffer, buffer_lines)}
	} else {
		old_range = {1, 1, model_lines, text_model_get_line_max_column(model, model_lines)}
		new_range = {1, 1, buffer_lines, 1 + piece_tree_text_buffer_get_line_length(buffer, buffer_lines)}
	}
	return edit_operation_replace_move(old_range, piece_tree_text_buffer_get_value_in_range(buffer, new_range)), true
}

// Models may also be destroyed with text_model_destroy.
model_service_destroy_model :: proc(s: ^Model_Service, resource: base.Uri) {
	if model := model_service_get_model(s, resource); model != nil do text_model_destroy(model)
}

// The slice is owned by the caller.
model_service_get_models :: proc(s: ^Model_Service, allocator := context.allocator) -> []^Text_Model {
	out := make([dynamic]^Text_Model, 0, base.js_map_len(&s.models), allocator)
	cursor: base.Js_Map_Cursor
	for _, data in base.js_map_next(&s.models, &cursor) do append(&out, data.model)
	return out[:]
}

// nil if there is no model for the resource.
model_service_get_model :: proc(s: ^Model_Service, resource: base.Uri) -> ^Text_Model {
	data := base.js_map_get(&s.models, model_id(resource)) or_else nil
	return data.model if data != nil else nil
}

@(private = "file")
should_maintain_undo_redo_elements :: proc(resource: base.Uri) -> bool {
	switch resource.scheme {
	case "file", "vscode-remote", "vscode-userdata", "vscode-notebook-cell": return true
	}
	return false
}

@(private = "file")
on_will_dispose :: proc(data: ^Model_Data) {
	s, model := data.service, data.model
	context.allocator = s.allocator
	undo_redo := s.services.undo_redo
	id := model_id(model.uri)

	shares_undo_redo_stack := platform.undo_redo_service_get_uri_comparison_key(undo_redo, model.uri, context.temp_allocator) != id
	maintain_undo_redo_stack := false
	heap_size := 0
	restore := platform.configuration_service_get_bool(s.configuration, "files.restoreUndoStack", true)
	if shares_undo_redo_stack || (restore && should_maintain_undo_redo_elements(model.uri)) {
		elements := platform.undo_redo_service_get_elements(undo_redo, model.uri, context.temp_allocator)
		for list in ([2][]^platform.Undo_Redo_Element{elements.past, elements.future}) {
			for element in list do if is_element_of(element, model.uri) {
				maintain_undo_redo_stack = true
				heap_size += element_heap_size(element, model.uri)
				set_element_model(element, model.uri, nil) // remove reference from text buffer instance
			}
		}
	}

	MAX_MEMORY :: MODEL_SERVICE_MAX_MEMORY_FOR_CLOSED_FILES_UNDO_STACK
	initial := text_model_get_initial_undo_redo_snapshot(model)
	// Without elements, or when the undo stack for this file would never fit in the configured memory or the file is very large,
	// nothing is kept.
	if !shares_undo_redo_stack && (!maintain_undo_redo_stack || heap_size > MAX_MEMORY || !can_compute_sha1(model)) {
		if initial != nil do platform.undo_redo_service_restore_snapshot(undo_redo, initial^)
	} else if maintain_undo_redo_stack {
		ensure_disposed_models_heap_size(s, MAX_MEMORY - heap_size)
		// We only invalidate the elements, but they remain in the undo-redo service.
		set_elements_valid(s, model.uri, false)
		info := new_clone(Disposed_Model_Info {
			uri                    = base.uri_clone(model.uri),
			time                   = time.now(),
			shares_undo_redo_stack = shares_undo_redo_stack,
			heap_size              = heap_size,
			sha1                   = compute_sha1(model, s.allocator),
			version_id             = text_model_get_version_id(model),
			alternative_version_id = text_model_get_alternative_version_id(model),
		})
		if initial != nil do info.initial_undo_redo_snapshot = platform.Resource_Edit_Stack_Snapshot{base.uri_clone(initial.resource), slice.clone(initial.elements)}
		insert_disposed_model(s, info)
	}

	cursor: base.Js_Map_Cursor
	for key, entry in base.js_map_next(&s.models, &cursor) do if entry == data {
		base.js_map_delete(&s.models, key)
		delete(key)
		break
	}
	base.dispose(&data.on_will_dispose)
	base.dispose(&data.on_language_change)
	free(data)

	// clean up cache
	options, _ := delete_key(&s.creation_options, options_key(text_model_get_language_id(model), model.uri))
	delete(options)
	base.fire(&s.on_model_removed, model)
}

@(private = "file")
on_did_change_language :: proc(s: ^Model_Service, model: ^Text_Model, old_language_id: string) {
	old := model_service_get_creation_options(s, old_language_id, model.uri, model.is_for_simple_widget)
	new := model_service_get_creation_options(s, text_model_get_language_id(model), model.uri, model.is_for_simple_widget)
	set_model_options(model, new, old)
	base.fire(&s.on_model_language_changed, Model_Language_Changed{model, old_language_id})
}
