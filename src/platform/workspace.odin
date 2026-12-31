// Ported from vscode/src/vs/platform/workspace/common/workspace.ts (MIT)
package platform

import "core:strings"
import "hc:base"

Workbench_State :: enum u8 {
	Empty = 1,
	Folder,
	Workspace,
}

Workspace_Folder :: struct {
	uri:   base.Uri,
	name:  string,
	index: int,
	raw:   Workspace_Folder_Raw, // how the workspace file writes it
}

Workspace_Folder_Raw :: struct {
	path: string, // "" when the folder is written as a uri
	uri:  string,
	name: string,
}

// Owns copies of everything that is given to it.
Workspace :: struct {
	id:                 string,
	folders:            []^Workspace_Folder,
	transient:          bool,
	configuration:      Maybe(base.Uri), // the workspace file
	name:               string, // "" when absent
	uri:                Maybe(base.Uri), // the workspace file or the only folder
	ignore_path_casing: base.Uri_Predicate,
	folders_map:        base.Ternary_Search_Tree(base.Uri, ^Workspace_Folder),
}

// Exactly one of the optional fields is set: a workspace file, a single folder, or none for an empty window.
Workspace_Identifier :: struct {
	id:          string,
	config_path: Maybe(base.Uri),
	uri:         Maybe(base.Uri),
}

is_single_folder_workspace_identifier :: proc(w: Workspace_Identifier) -> bool {return w.uri != nil}
is_workspace_identifier :: proc(w: Workspace_Identifier) -> bool {return w.config_path != nil}
is_empty_workspace_identifier :: proc(w: Workspace_Identifier) -> bool {return w.uri == nil && w.config_path == nil}

UNKNOWN_EMPTY_WINDOW_WORKSPACE :: Workspace_Identifier{id = "empty-window"}

to_workspace_identifier :: proc {
	to_workspace_identifier_from_workspace,
	to_workspace_identifier_from_backup_path,
}

// Borrows from the workspace.
to_workspace_identifier_from_workspace :: proc(w: ^Workspace) -> Workspace_Identifier {
	if w.configuration != nil do return {id = w.id, config_path = w.configuration}
	return {id = w.id, uri = w.uri}
}

// With a backup path, its basename identifies the empty workspace. Borrows from it.
to_workspace_identifier_from_backup_path :: proc(backup_path: string) -> Workspace_Identifier {
	if backup_path == "" do return UNKNOWN_EMPTY_WINDOW_WORKSPACE
	path := strings.trim_right(backup_path, "/")
	return {id = path[strings.last_index_byte(path, '/') + 1:]}
}

Workspace_Folders_Change_Event :: struct {
	added, removed, changed:   []^Workspace_Folder,
	is_folder_location_change: bool,
}

// `join` delays the change until the promise settles; the promise is retained.
Workspace_Folders_Will_Change_Event :: struct {
	changes:                   Workspace_Folders_Change_Event,
	from_cache:                bool,
	is_folder_location_change: bool,
	data:                      rawptr,
	join:                      proc(data: rawptr, promise: ^base.Promise(struct{})),
}

// Implemented by the application.
Workspace_Context_Service :: struct {
	data:                             rawptr,
	on_did_change_workbench_state:    base.Emitter(Workbench_State),
	on_did_change_workbench_scope:    base.Emitter(Maybe(base.Uri)),
	on_did_change_workspace_name:     base.Emitter(struct{}),
	on_will_change_workspace_folders: base.Emitter(Workspace_Folders_Will_Change_Event),
	on_did_change_workspace_folders:  base.Emitter(Workspace_Folders_Change_Event),
	get_complete_workspace:           proc(data: rawptr) -> ^base.Promise(^Workspace),
	get_workspace:                    proc(data: rawptr) -> ^Workspace, // borrowed
	get_workbench_state:              proc(data: rawptr) -> Workbench_State,
	is_current_workspace:             proc(data: rawptr, workspace: Workspace_Identifier) -> bool,
	is_inside_workspace:              proc(data: rawptr, resource: base.Uri) -> bool,
	has_workspace_data:               proc(data: rawptr) -> bool,
}

// Destroys the emitters; for the implementer.
workspace_context_service_destroy_events :: proc(s: ^Workspace_Context_Service) {
	base.emitter_destroy(&s.on_did_change_workbench_state)
	base.emitter_destroy(&s.on_did_change_workbench_scope)
	base.emitter_destroy(&s.on_did_change_workspace_name)
	base.emitter_destroy(&s.on_will_change_workspace_folders)
	base.emitter_destroy(&s.on_did_change_workspace_folders)
}

workspace_context_service_get_workspace_folder :: proc(s: ^Workspace_Context_Service, resource: base.Uri) -> ^Workspace_Folder {
	return workspace_get_folder(s.get_workspace(s.data), resource)
}

workspace_context_service_get_workbench_scope :: proc(s: ^Workspace_Context_Service) -> Maybe(base.Uri) {
	return get_workspace_scope(s.get_workspace(s.data))
}

// The workspace file or the only folder.
get_workspace_scope :: proc(w: ^Workspace) -> Maybe(base.Uri) {
	if w.configuration != nil do return w.configuration
	if len(w.folders) == 1 do return w.folders[0].uri
	return nil
}

workspace_create :: proc(
	id: string,
	folders: []Workspace_Folder,
	transient := false,
	configuration: Maybe(base.Uri) = nil,
	ignore_path_casing: base.Uri_Predicate = {},
	name := "",
	uri: Maybe(base.Uri) = nil,
) -> ^Workspace {
	w := new(Workspace, heap())
	w.id = strings.clone(id, heap())
	w.transient = transient
	w.name = strings.clone(name, heap())
	w.ignore_path_casing = ignore_path_casing
	if c, ok := configuration.?; ok do w.configuration = base.uri_clone(c, heap())
	source := uri
	if source == nil do source = configuration
	if source == nil && len(folders) == 1 do source = folders[0].uri
	if u, ok := source.?; ok do w.uri = base.uri_clone(u, heap())
	workspace_set_folders(w, folders)
	return w
}

@(private = "file")
folders_free :: proc(w: ^Workspace) {
	base.ternary_search_tree_destroy(&w.folders_map)
	for f in w.folders {
		base.uri_destroy(f.uri, heap())
		delete(f.name, heap())
		delete(f.raw.path, heap())
		delete(f.raw.uri, heap())
		delete(f.raw.name, heap())
		free(f, heap())
	}
	delete(w.folders, heap())
}

workspace_destroy :: proc(w: ^Workspace) {
	if w == nil do return
	folders_free(w)
	delete(w.id, heap())
	delete(w.name, heap())
	if c, ok := w.configuration.?; ok do base.uri_destroy(c, heap())
	if u, ok := w.uri.?; ok do base.uri_destroy(u, heap())
	free(w, heap())
}

// Replaces the folders with copies. `folders` must not come from `w`.
workspace_set_folders :: proc(w: ^Workspace, folders: []Workspace_Folder) {
	folders_free(w)
	w.folders = make([]^Workspace_Folder, len(folders), heap())
	w.folders_map = base.ternary_search_tree_for_uris(^Workspace_Folder, w.ignore_path_casing, {call = proc(_: rawptr, _: base.Uri) -> bool {return true}}, heap())
	for f, i in folders {
		copied := new(Workspace_Folder, heap())
		copied^ = {
			uri   = base.uri_clone(f.uri, heap()),
			name  = strings.clone(f.name, heap()),
			index = f.index,
			raw   = {strings.clone(f.raw.path, heap()), strings.clone(f.raw.uri, heap()), strings.clone(f.raw.name, heap())},
		}
		w.folders[i] = copied
		_ = base.ternary_search_tree_set(&w.folders_map, copied.uri, copied)
	}
}

// Becomes a copy of `other`, keeping the pointer.
workspace_update :: proc(w, other: ^Workspace) {
	if w == other do return
	folders := make([]Workspace_Folder, len(other.folders), context.temp_allocator)
	for f, i in other.folders do folders[i] = f^
	copied := workspace_create(other.id, folders, other.transient, other.configuration, other.ignore_path_casing, other.name, other.uri)
	w^, copied^ = copied^, w^
	workspace_destroy(copied)
}

// The folder that contains the resource; nil when there is none. Borrowed.
workspace_get_folder :: proc(w: ^Workspace, resource: base.Uri) -> ^Workspace_Folder {
	return base.ternary_search_tree_find_substr(&w.folders_map, resource) or_else nil
}

workspace_folder_to_resource :: proc(f: ^Workspace_Folder, relative_path: string, allocator := context.allocator) -> base.Uri {
	return base.resources_join_path(f.uri, relative_path, allocator = allocator)
}

// Borrows from the resource, except `raw.uri` which is allocated.
to_workspace_folder :: proc(resource: base.Uri, allocator := context.allocator) -> Workspace_Folder {
	return {uri = resource, name = base.resources_basename_or_authority(resource), raw = {uri = base.uri_to_string(resource, allocator = allocator)}}
}

WORKSPACE_EXTENSION :: "code-workspace"
WORKSPACE_SUFFIX :: "." + WORKSPACE_EXTENSION
WORKSPACE_FILTER_NAME :: "Code Workspace"
UNTITLED_WORKSPACE_NAME :: "workspace.json"
STANDALONE_EDITOR_WORKSPACE_ID :: "4064f6ec-cb38-4ad0-af64-ee6467e63c82"

// `untitled_workspaces_home` is the application's folder for them.
is_untitled_workspace :: proc(path, untitled_workspaces_home: base.Uri) -> bool {
	return base.ext_uri_is_equal_or_parent(base.EXT_URI_BIASED_IGNORE_PATH_CASE, path, untitled_workspaces_home)
}

is_temporary_workspace :: proc(path: base.Uri) -> bool {
	return path.scheme == base.SCHEMAS_TMP
}

is_standalone_editor_workspace :: proc(w: ^Workspace) -> bool {
	return w.id == STANDALONE_EDITOR_WORKSPACE_ID
}

is_saved_workspace :: proc(path, untitled_workspaces_home: base.Uri) -> bool {
	return !is_untitled_workspace(path, untitled_workspaces_home) && !is_temporary_workspace(path)
}

has_workspace_file_extension :: proc(path: base.Uri) -> bool {
	return base.resources_extname(path) == WORKSPACE_SUFFIX
}
