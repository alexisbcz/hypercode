// Written for Hypercode: upstream (monaco-editor/monaco-lsp-client, MIT) has no files
// File operations and watched files: what a server wants to know about changes on disk. Main thread only.
package lsp

import "base:runtime"
import "hc:base"

// A file or folder that is created or deleted, or that moves to `new_uri`.
File_Operation :: struct {
	uri:       base.Uri,
	new_uri:   base.Uri, // only for renaming
	is_folder: bool,
}

@(private = "file")
filters_match :: proc(options: ^File_Operation_Registration_Options, operation: File_Operation) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	path := base.uri_fs_path(operation.uri, context.temp_allocator)
	for filter in options.filters {
		if scheme, ok := filter.scheme.?; ok && scheme != operation.uri.scheme do continue
		if kind, ok := filter.pattern.matches.?; ok && (kind == .Folder) != operation.is_folder do continue
		glob_options: base.Glob_Options
		if o, ok := filter.pattern.options.?; ok do glob_options.ignore_case = o.ignore_case
		if base.glob_match(filter.pattern.glob, path, glob_options) do return true
	}
	return false
}

// The operations that at least one registration of the server asks for.
@(private = "file")
wanted_operations :: proc(c: ^Client, capability: Capability(File_Operation_Registration_Options), operations: []File_Operation, allocator: runtime.Allocator) -> []File_Operation {
	wanted := make([dynamic]File_Operation, allocator)
	if c.state != .Running do return nil
	registrations := capabilities_registry_get_options(c.capabilities, capability, allocator)
	for operation in operations do for options in registrations do if filters_match(options, operation) {
		append(&wanted, operation)
		break
	}
	return wanted[:]
}

@(private = "file")
create_params :: proc(operations: []File_Operation, allocator: runtime.Allocator) -> Create_Files_Params {
	files := make([]File_Create, len(operations), allocator)
	for o, i in operations do files[i] = {base.uri_to_string(o.uri, false, allocator)}
	return {files}
}

@(private = "file")
rename_params :: proc(operations: []File_Operation, allocator: runtime.Allocator) -> Rename_Files_Params {
	files := make([]File_Rename, len(operations), allocator)
	for o, i in operations do files[i] = {base.uri_to_string(o.uri, false, allocator), base.uri_to_string(o.new_uri, false, allocator)}
	return {files}
}

@(private = "file")
delete_params :: proc(operations: []File_Operation, allocator: runtime.Allocator) -> Delete_Files_Params {
	files := make([]File_Delete, len(operations), allocator)
	for o, i in operations do files[i] = {base.uri_to_string(o.uri, false, allocator)}
	return {files}
}

// The `will` procedures ask before the operation; the edit must be applied before it. They return nil if the server is not
// interested, otherwise the same as client_request. The `did` procedures tell the server afterwards.

client_will_create_files :: proc(c: ^Client, operations: []File_Operation, options := Request_Options{}) -> ^base.Promise(Maybe(Workspace_Edit)) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	wanted := wanted_operations(c, CAPABILITY_WORKSPACE_WILL_CREATE_FILES, operations, allocator)
	if len(wanted) == 0 do return nil
	return client_request(c, WORKSPACE_WILL_CREATE_FILES, create_params(wanted, allocator), options)
}

client_did_create_files :: proc(c: ^Client, operations: []File_Operation) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	wanted := wanted_operations(c, CAPABILITY_WORKSPACE_DID_CREATE_FILES, operations, allocator)
	if len(wanted) > 0 do client_notify(c, WORKSPACE_DID_CREATE_FILES, create_params(wanted, allocator))
}

client_will_rename_files :: proc(c: ^Client, operations: []File_Operation, options := Request_Options{}) -> ^base.Promise(Maybe(Workspace_Edit)) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	wanted := wanted_operations(c, CAPABILITY_WORKSPACE_WILL_RENAME_FILES, operations, allocator)
	if len(wanted) == 0 do return nil
	return client_request(c, WORKSPACE_WILL_RENAME_FILES, rename_params(wanted, allocator), options)
}

client_did_rename_files :: proc(c: ^Client, operations: []File_Operation) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	wanted := wanted_operations(c, CAPABILITY_WORKSPACE_DID_RENAME_FILES, operations, allocator)
	if len(wanted) > 0 do client_notify(c, WORKSPACE_DID_RENAME_FILES, rename_params(wanted, allocator))
}

client_will_delete_files :: proc(c: ^Client, operations: []File_Operation, options := Request_Options{}) -> ^base.Promise(Maybe(Workspace_Edit)) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	wanted := wanted_operations(c, CAPABILITY_WORKSPACE_WILL_DELETE_FILES, operations, allocator)
	if len(wanted) == 0 do return nil
	return client_request(c, WORKSPACE_WILL_DELETE_FILES, delete_params(wanted, allocator), options)
}

client_did_delete_files :: proc(c: ^Client, operations: []File_Operation) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	wanted := wanted_operations(c, CAPABILITY_WORKSPACE_DID_DELETE_FILES, operations, allocator)
	if len(wanted) > 0 do client_notify(c, WORKSPACE_DID_DELETE_FILES, delete_params(wanted, allocator))
}

// ---------------------------------------------------------------------------------------------------------------------
// Watched files. The editor watches the workspace folders itself and reports everything here; this package does not watch.

Watched_File_Event :: struct {
	uri:  base.Uri,
	type: File_Change_Type,
}

// False while no server registration asks for file events, so the editor may skip watching.
client_wants_file_events :: proc(c: ^Client) -> bool {
	return capabilities_registry_has(c.capabilities, CAPABILITY_WORKSPACE_DID_CHANGE_WATCHED_FILES.method)
}

// Sends the events that match a watcher of the server. Collect events for a moment instead of calling it for each one.
client_did_change_watched_files :: proc(c: ^Client, events: []Watched_File_Event) {
	if c.state != .Running do return
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	registrations := capabilities_registry_get_options(c.capabilities, CAPABILITY_WORKSPACE_DID_CHANGE_WATCHED_FILES, allocator)
	changes := make([dynamic]File_Event, allocator)
	next_event: for event in events {
		for options in registrations do for watcher in options.watchers do if watcher_matches(c, watcher, event) {
			append(&changes, File_Event{base.uri_to_string(event.uri, false, allocator), event.type})
			continue next_event
		}
	}
	if len(changes) > 0 do client_notify(c, WORKSPACE_DID_CHANGE_WATCHED_FILES, Did_Change_Watched_Files_Params{changes[:]})
}

@(private = "file")
watcher_matches :: proc(c: ^Client, watcher: File_System_Watcher, event: Watched_File_Event) -> bool {
	kinds := watcher.kind.? or_else {.Create, .Change, .Delete}
	switch event.type {
	case .Created: if .Create not_in kinds do return false
	case .Changed: if .Change not_in kinds do return false
	case .Deleted: if .Delete not_in kinds do return false
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	path := base.uri_fs_path(event.uri, context.temp_allocator)
	folder_path :: proc(uri: string) -> (path: string, ok: bool) {
		parsed := base.uri_parse(uri, false, context.temp_allocator) or_return
		return base.uri_fs_path(parsed, context.temp_allocator), true
	}
	switch pattern in watcher.glob_pattern {
	case string:
		if base.glob_match(pattern, path) do return true
		// A pattern may also be meant relative to the workspace.
		for folder in c.workspace_folders {
			base_path := folder_path(folder.uri) or_continue
			if base.glob_match(base.Relative_Pattern{base_path, pattern}, path) do return true
		}
	case Relative_Pattern:
		uri: string
		switch b in pattern.base_uri {
		case string: uri = b
		case Workspace_Folder: uri = b.uri
		}
		if base_path, ok := folder_path(uri); ok do return base.glob_match(base.Relative_Pattern{base_path, pattern.pattern}, path)
	}
	return false
}
