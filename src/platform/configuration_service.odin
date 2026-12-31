// Ported from vscode/src/vs/platform/configuration/common/configurationService.ts and the UserSettings class of
// vscode/src/vs/platform/configuration/common/configurationModels.ts (MIT)
package platform

import "core:slice"
import "core:strings"
import "hc:base"

// Settings: the defaults of the registry, the user's settings.json and the layers that the application adds. Owned by Services.
// All values are borrowed: they stay valid until the change after the next one begins, so clone what you keep.
Configuration_Service :: struct {
	on_did_change_configuration: base.Emitter(^Configuration_Change_Event),
	files:                       ^File_Service, // nil without a settings file
	settings_resource:           base.Uri, // owned; without a scheme the user layer lives in memory only
	configuration:               Configuration,
	default_configuration:       Default_Configuration,
	user_parser:                 Configuration_Model_Parser,
	user_parse_options:          Configuration_Parse_Options, // borrowed slices
	workspace:                   ^Workspace, // borrowed
	reload_scheduler:            base.Run_Once_Scheduler,
	write_queue:                 base.Sequencer,
	store:                       base.Disposable_Store,
	life:                        ^Life,
}

// Loads the defaults at once; call configuration_service_initialize to load the user's settings.
configuration_service_create :: proc(files: ^File_Service = nil, settings_resource := base.Uri{}) -> ^Configuration_Service {
	s := new(Configuration_Service, heap())
	s.life = life_create()
	s.files = files if settings_resource.scheme != "" else nil
	s.settings_resource = base.uri_clone(settings_resource, heap())
	default_configuration_init(&s.default_configuration)
	default_configuration_initialize(&s.default_configuration)
	configuration_init(&s.configuration, &{defaults = s.default_configuration.model})
	configuration_model_parser_init(&s.user_parser, base.uri_to_string(settings_resource, allocator = heap()) if settings_resource.scheme != "" else "")
	base.run_once_scheduler_init(&s.reload_scheduler, s, proc(data: rawptr) {
		base.promise_release(configuration_service_reload_configuration(cast(^Configuration_Service)data))
	}, 50)
	base.store_add(&s.store, base.subscribe(&s.default_configuration.on_did_change_configuration, s, on_default_configuration_change))
	if s.files != nil {
		directory := base.resources_dirname(s.settings_resource, context.temp_allocator)
		base.store_add(&s.store, file_service_watch(s.files, directory))
		// Also listen to the resource in case the resource is a symlink - https://github.com/microsoft/vscode/issues/118134
		base.store_add(&s.store, file_service_watch(s.files, s.settings_resource))
		base.store_add(&s.store, base.subscribe(&s.files.on_did_files_change, s, proc(data: rawptr, e: ^File_Changes_Event) {
			service := cast(^Configuration_Service)data
			if file_changes_event_contains(e, service.settings_resource) do base.run_once_scheduler_schedule(&service.reload_scheduler)
		}))
		base.store_add(&s.store, base.subscribe(&s.files.on_did_run_operation, s, proc(data: rawptr, e: File_Operation_Event) {
			service := cast(^Configuration_Service)data
			if e.operation == .Move do return
			if base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, e.resource, service.settings_resource) {
				base.run_once_scheduler_schedule(&service.reload_scheduler)
			}
		}))
	}
	return s
}

configuration_service_destroy :: proc(s: ^Configuration_Service) {
	life_end(s.life)
	base.store_destroy(&s.store)
	base.run_once_scheduler_destroy(&s.reload_scheduler)
	base.sequencer_destroy(&s.write_queue)
	default_configuration_destroy(&s.default_configuration)
	configuration_destroy(&s.configuration)
	delete(s.user_parser.name, heap())
	configuration_model_parser_destroy(&s.user_parser)
	base.uri_destroy(s.settings_resource, heap())
	base.emitter_destroy(&s.on_did_change_configuration)
	free(s, heap())
}

// Loads the user's settings. The reference belongs to the caller; the promise is never rejected while the service lives.
configuration_service_initialize :: proc(s: ^Configuration_Service) -> ^base.Promise(struct{}) {
	return configuration_service_reload_configuration(s)
}

@(private = "file")
Pending :: struct {
	life:    ^Life,
	service: ^Configuration_Service,
	out:     ^base.Promise(struct{}),
}

@(private = "file")
pending_create :: proc(s: ^Configuration_Service) -> ^Pending {
	p := new(Pending, heap())
	p^ = {life_retain(s.life), s, base.promise_create(struct{})}
	return p
}

@(private = "file")
pending_free :: proc(data: rawptr) {
	p := cast(^Pending)data
	life_release(p.life)
	base.promise_release(p.out)
	free(p, heap())
}

// Reads settings.json again.
configuration_service_reload_configuration :: proc(s: ^Configuration_Service) -> ^base.Promise(struct{}) {
	if s.files == nil do return base.promise_resolved(struct{}{})
	pending := pending_create(s)
	out := base.promise_retain(pending.out)
	read := file_service_read_file(s.files, s.settings_resource)
	_ = base.promise_then(read, pending, proc(data: rawptr, content: File_Content, err: base.Error) {
		p := cast(^Pending)data
		defer pending_free(p)
		if p.life.dead {
			base.promise_reject(p.out, base.cancellation_error())
			return
		}
		if err != nil {
			empty := configuration_model_create()
			set_user_model(p.service, empty)
			configuration_model_release(empty)
		} else {
			text := strip_bom(string(content.value))
			configuration_model_parser_parse(&p.service.user_parser, text if text != "" else "{}", p.service.user_parse_options)
			set_user_model(p.service, p.service.user_parser.model)
		}
		base.promise_resolve(p.out, struct{}{})
	}, pending_free)
	base.promise_release(read)
	return out
}

@(private)
strip_bom :: proc(text: string) -> string {
	return strings.trim_prefix(text, "\ufeff")
}

@(private = "file")
set_user_model :: proc(s: ^Configuration_Service, model: ^Configuration_Model) {
	previous := begin_change(s)
	change := configuration_compare_and_update_local_user(&s.configuration, model, heap())
	trigger(s, change, &previous, s.workspace, .User)
}

@(private = "file")
on_default_configuration_change :: proc(data: rawptr, e: Default_Configuration_Change) {
	s := cast(^Configuration_Service)data
	previous := begin_change(s)
	change := configuration_compare_and_update_default(&s.configuration, e.defaults, e.properties, heap())
	trigger(s, change, &previous, s.workspace, .Default)
}

@(private = "file")
begin_change :: proc(s: ^Configuration_Service) -> Configuration_Data {
	configuration_release_retired(&s.configuration)
	return configuration_to_data(&s.configuration)
}

// Takes over the change and the data.
@(private = "file")
trigger :: proc(s: ^Configuration_Service, change: Configuration_Change, previous: ^Configuration_Data, previous_workspace: ^Workspace, source: Configuration_Target) {
	e := Configuration_Change_Event {
		source                = source,
		change                = change,
		previous_data         = previous,
		previous_workspace    = previous_workspace,
		current_configuration = &s.configuration,
		current_workspace     = s.workspace,
	}
	configuration_change_event_init(&e, heap())
	base.fire(&s.on_did_change_configuration, &e)
	configuration_change_event_destroy(&e, heap())
	configuration_change_destroy(change, heap())
	configuration_data_destroy(previous)
}

// The value of a setting or of a whole section; "" is everything. nil when undefined.
configuration_service_get_value :: proc(s: ^Configuration_Service, section := "", overrides := Configuration_Overrides{}) -> base.Js_Value {
	return configuration_get_value(&s.configuration, section, overrides, s.workspace)
}

configuration_service_get_bool :: proc(s: ^Configuration_Service, section: string, default := false, overrides := Configuration_Overrides{}) -> bool {
	return configuration_service_get_value(s, section, overrides).(bool) or_else default
}

configuration_service_get_number :: proc(s: ^Configuration_Service, section: string, default: f64 = 0, overrides := Configuration_Overrides{}) -> f64 {
	return configuration_service_get_value(s, section, overrides).(f64) or_else default
}

configuration_service_get_string :: proc(s: ^Configuration_Service, section: string, default := "", overrides := Configuration_Overrides{}) -> string {
	return configuration_service_get_value(s, section, overrides).(string) or_else default
}

// Allocates the lists of the result; use the temp allocator.
configuration_service_inspect :: proc(s: ^Configuration_Service, key: string, overrides := Configuration_Inspect_Overrides{}, allocator := context.temp_allocator) -> Configuration_Value {
	return configuration_inspect(&s.configuration, key, overrides, s.workspace, allocator)
}

// The slices are owned by the caller, the keys are borrowed.
configuration_service_keys :: proc(s: ^Configuration_Service, allocator := context.allocator) -> Configuration_Keys {
	return configuration_keys(&s.configuration, allocator)
}

// References for the caller: configuration_data_destroy.
configuration_service_get_configuration_data :: proc(s: ^Configuration_Service) -> Configuration_Data {
	return configuration_to_data(&s.configuration)
}

// ---------------------------------------------------------------------------------------------------------------------
// Layers of the application. Each call retains the model and fires on_did_change_configuration.

// Folder and workspace settings only apply with a workspace. Borrowed: pass nil before destroying it. Fires with the changed
// values only when the layers change afterwards.
configuration_service_set_workspace :: proc(s: ^Configuration_Service, workspace: ^Workspace) {
	s.workspace = workspace
}

configuration_service_update_application_configuration :: proc(s: ^Configuration_Service, model: ^Configuration_Model) {
	previous := begin_change(s)
	trigger(s, configuration_compare_and_update_application(&s.configuration, model, heap()), &previous, s.workspace, .Application)
}

configuration_service_update_workspace_configuration :: proc(s: ^Configuration_Service, model: ^Configuration_Model) {
	previous := begin_change(s)
	trigger(s, configuration_compare_and_update_workspace(&s.configuration, model, heap()), &previous, s.workspace, .Workspace)
}

// A nil model removes the settings of the folder.
configuration_service_update_folder_configuration :: proc(s: ^Configuration_Service, folder: base.Uri, model: ^Configuration_Model) {
	if model == nil && !base.resource_map_has(&s.configuration.folders, folder) do return
	previous := begin_change(s)
	change: Configuration_Change
	if model != nil do change = configuration_compare_and_update_folder(&s.configuration, folder, model, heap())
	else do change = configuration_compare_and_delete_folder(&s.configuration, folder, heap())
	trigger(s, change, &previous, s.workspace, .Workspace_Folder)
}

configuration_service_update_layout_configuration :: proc(s: ^Configuration_Service, model: ^Configuration_Model) {
	previous := begin_change(s)
	trigger(s, configuration_compare_and_update_layout(&s.configuration, model, heap()), &previous, s.workspace, .Layout)
}

// Changes the options of the user layer, e.g. after new settings were registered, and applies them to the text read last.
configuration_service_reparse_user_configuration :: proc(s: ^Configuration_Service, options: Configuration_Parse_Options) {
	s.user_parse_options = options
	if s.files == nil do return
	configuration_model_parser_reparse(&s.user_parser, options)
	set_user_model(s, s.user_parser.model)
}

// ---------------------------------------------------------------------------------------------------------------------
// Writing

@(private = "file")
Edit :: struct {
	using pending: Pending,
	path:          [dynamic]string, // owned segments
	value:         base.Js_Value, // owned; nil removes the setting
}

@(private = "file")
edit_free :: proc(data: rawptr) {
	e := cast(^Edit)data
	life_release(e.life)
	base.promise_release(e.out)
	for segment in e.path do delete(segment, heap())
	delete(e.path)
	base.js_value_destroy(e.value, heap())
	free(e, heap())
}

@(private = "file")
edit_reject :: proc(e: ^Edit, err: base.Error) {
	base.promise_reject(e.out, err)
	edit_free(e)
}

// Writes a user setting into settings.json, or into the memory layer for the target Memory. nil or the default value removes
// it. The value is copied. Resolves after the change was applied. The reference belongs to the caller.
configuration_service_update_value :: proc(
	s: ^Configuration_Service,
	key: string,
	new_value: base.Js_Value,
	overrides := Configuration_Update_Overrides{},
	target: Configuration_Target = .User,
) -> ^base.Promise(struct{}) {
	if target == .Memory {
		update_memory(s, key, new_value, overrides)
		return base.promise_resolved(struct{}{})
	}
	if target != .User && target != .User_Local {
		err := base.error_format(.Error, "Unable to write %s to target %s.", key, configuration_target_to_string(target))
		defer base.error_destroy(err)
		return base.promise_rejected(struct{}, err)
	}
	identifiers := make([dynamic]string, context.temp_allocator)
	for id in overrides.override_identifiers do if !slice.contains(identifiers[:], id) do append(&identifiers, id)
	inspect := configuration_service_inspect(s, key, {overrides = {identifiers[0] if len(identifiers) > 0 else "", overrides.resource}})
	// Remove the setting, if the value is same as default value
	value := new_value
	if base.js_value_equals(value, inspect.targets[.Default].merged) do value = nil
	if len(identifiers) > 1 {
		slice.sort(identifiers[:])
		for o in s.configuration.user_local.overrides {
			sorted := slice.clone(o.identifiers, context.temp_allocator)
			slice.sort(sorted)
			if !slice.equal(sorted, identifiers[:]) do continue
			clear(&identifiers)
			append(&identifiers, ..o.identifiers)
			break
		}
	}

	if s.files == nil {
		update_user_in_memory(s, key, value, identifiers[:])
		return base.promise_resolved(struct{}{})
	}
	e := new(Edit, heap())
	e.pending = {life_retain(s.life), s, base.promise_create(struct{})}
	e.path.allocator = heap()
	if len(identifiers) > 0 do append(&e.path, key_from_override_identifiers(identifiers[:], heap()))
	append(&e.path, strings.clone(key, heap()))
	e.value = base.js_value_clone(value, heap())
	// queue up writes to prevent race conditions
	return base.sequencer_queue(&s.write_queue, base.Task(struct{}){e, run_edit})
}

@(private = "file")
update_memory :: proc(s: ^Configuration_Service, key: string, value: base.Js_Value, overrides: Configuration_Update_Overrides) {
	previous := begin_change(s)
	target_key, target_value := key, value
	if len(overrides.override_identifiers) > 0 {
		target_key = key_from_override_identifiers(overrides.override_identifiers, context.temp_allocator)
		block := base.js_object_create(context.temp_allocator)
		existing, ok := base.js_object_get(s.configuration.memory.contents, target_key).(^base.Js_Object)
		if ok do configuration_merge(block, existing, true)
		if value != nil do base.js_object_set(block, key, base.js_value_clone(value, context.temp_allocator))
		else do base.js_object_delete(block, key)
		target_value = block
	}
	configuration_update_value(&s.configuration, target_key, target_value, overrides.resource)
	change := Configuration_Change {
		keys = slice.clone([]string{intern(target_key)}, heap()),
	}
	if len(overrides.override_identifiers) > 0 {
		o := make([]Configuration_Override_Change, len(overrides.override_identifiers), heap())
		for id, i in overrides.override_identifiers do o[i] = {intern(id), slice.clone([]string{intern(key)}, heap())}
		change.overrides = o
	}
	trigger(s, change, &previous, s.workspace, .Memory)
}

@(private = "file")
update_user_in_memory :: proc(s: ^Configuration_Service, key: string, value: base.Js_Value, identifiers: []string) {
	model := configuration_model_merge(s.configuration.user_local)
	defer configuration_model_release(model)
	target_key, target_value := key, value
	if len(identifiers) > 0 {
		target_key = key_from_override_identifiers(identifiers, context.temp_allocator)
		block := base.js_object_create(context.temp_allocator)
		if existing, ok := base.js_object_get(model.contents, target_key).(^base.Js_Object); ok do configuration_merge(block, existing, true)
		if value != nil do base.js_object_set(block, key, base.js_value_clone(value, context.temp_allocator))
		else do base.js_object_delete(block, key)
		target_value = block if base.js_map_len(&block.props) > 0 else nil
	}
	if target_value == nil do configuration_model_remove_value(model, target_key)
	else do configuration_model_set_value(model, target_key, target_value)
	set_user_model(s, model)
}

@(private = "file")
run_edit :: proc(data: rawptr) -> ^base.Promise(struct{}) {
	e := cast(^Edit)data
	out := base.promise_retain(e.out)
	if e.life.dead {
		edit_reject(e, base.cancellation_error())
		return out
	}
	read := file_service_read_file(e.service.files, e.service.settings_resource)
	_ = base.promise_then(read, e, on_settings_read, edit_free)
	base.promise_release(read)
	return out
}

@(private = "file")
on_settings_read :: proc(data: rawptr, file: File_Content, err: base.Error) {
	e := cast(^Edit)data
	if e.life.dead {
		edit_reject(e, base.cancellation_error())
		return
	}
	text := "{}"
	if err == nil {
		text = strip_bom(string(file.value))
	} else if to_file_operation_result(err) != .File_Not_Found {
		edit_reject(e, err)
		return
	}
	errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
	parsed := base.json_parse(text, &errors, {allow_trailing_comma = true, allow_empty_content = true}, heap())
	base.js_value_destroy(parsed, heap())
	if len(errors) > 0 {
		edit_reject(e, base.error_create("Unable to write into the settings file. Please open the file to correct errors/warnings in the file and try again."))
		return
	}

	content := base.string_to_utf16(text, heap())
	defer base.text_delete_utf16(content, heap())
	path := make([]base.Json_Segment, len(e.path), context.temp_allocator)
	for segment, i in e.path do path[i] = segment
	edits, ok := base.json_set_property(content, path, e.value, formatting_options(e.service), allocator = heap())
	if ok {
		defer base.json_edits_destroy(edits, heap())
		result: string16
		result, ok = base.json_apply_edits(content, edits, heap())
		if ok {
			defer base.text_delete_utf16(result, heap())
			bytes := base.utf16_to_string(result, heap())
			defer delete(bytes, heap())
			write := file_service_write_file(e.service.files, e.service.settings_resource, transmute([]u8)bytes)
			_ = base.promise_then(write, e, on_settings_written, edit_free)
			base.promise_release(write)
			return
		}
	}
	edit_reject(e, base.error_create("Unable to write into the settings file."))
}

@(private = "file")
on_settings_written :: proc(data: rawptr, _: File_Stat, err: base.Error) {
	e := cast(^Edit)data
	if err != nil || e.life.dead {
		edit_reject(e, err if err != nil else base.cancellation_error())
		return
	}
	reload := configuration_service_reload_configuration(e.service)
	base.promise_follow(e.out, reload)
	base.promise_release(reload)
	edit_free(e)
}

@(private = "file")
formatting_options :: proc(s: ^Configuration_Service) -> base.Json_Formatting_Options {
	jsonc := Configuration_Overrides{override_identifier = "jsonc"}
	eol: string16 = "\r\n" if base.IS_WINDOWS else "\n"
	switch configuration_service_get_string(s, "files.eol", "", jsonc) {
	case "\n": eol = "\n"
	case "\r\n": eol = "\r\n"
	}
	return {
		tab_size      = int(configuration_service_get_number(s, "editor.tabSize", 4, jsonc)),
		insert_spaces = configuration_service_get_bool(s, "editor.insertSpaces", false, jsonc),
		eol           = eol,
	}
}
