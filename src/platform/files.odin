// Ported from vscode/src/vs/platform/files/common/files.ts (MIT)
package platform

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"

File_Type :: enum u8 {
	File,
	Directory,
	Symbolic_Link, // in addition to the type of the target
}
File_Types :: bit_set[File_Type;u8] // empty: unknown, also a dangling link

File_Permission :: enum u8 {
	Readonly, // cannot be changed
	Locked, // write protected, can be unlocked
	Executable,
}
File_Permissions :: bit_set[File_Permission;u8]

// What a provider knows about a file. Times are milliseconds since 1970.
Provider_Stat :: struct {
	type:        File_Types,
	mtime:       i64,
	ctime:       i64, // creation
	size:        i64,
	permissions: File_Permissions,
}

Directory_Entry :: struct {
	name: string,
	type: File_Types,
}

directory_entries_destroy :: proc(entries: []Directory_Entry, allocator := context.allocator) {
	for e in entries do delete(e.name, allocator)
	delete(entries, allocator)
}

File_System_Capability :: enum u8 {
	File_Read_Write,
	File_Open_Read_Write_Close,
	File_Folder_Copy,
	Path_Case_Sensitive,
	Readonly,
	Trash,
	File_Write_Unlock,
	File_Atomic_Read,
	File_Atomic_Write,
	File_Atomic_Delete,
	File_Atomic_Rename,
	File_Clone,
	File_Realpath,
	File_Append,
}
File_System_Capabilities :: bit_set[File_System_Capability;u32]

// `atomic_postfix`: "" for a plain operation, else the suffix of the temporary file that makes it atomic.
File_Write_Options :: struct {
	create:         bool,
	overwrite:      bool,
	unlock:         bool,
	append:         bool,
	atomic_postfix: string,
}

File_Open_Options :: struct {
	write:  bool, // creates or truncates the file
	unlock: bool,
	append: bool,
}

File_Delete_Options :: struct {
	recursive:      bool,
	use_trash:      bool,
	atomic_postfix: string,
}

// A file system. The file procedures block: the file service calls them on worker threads, several at a time, so they must be
// thread safe. `job` can be nil; it tells whether the caller lost interest. Results are allocated with context.allocator and
// errors come from file_error or have a code of File_System_Error_Code. `watch` runs on the main thread, where the events must
// be fired. Procedures are optional when the matching capability is missing.
File_System_Provider :: struct {
	data:                       rawptr,
	capabilities:               File_System_Capabilities,
	on_did_change_capabilities: base.Emitter(struct{}),
	on_did_change_file:         base.Emitter([]File_Change), // borrowed for the call
	on_did_watch_error:         base.Emitter(string),
	watch:                      proc(data: rawptr, resource: base.Uri, options: Watch_Options) -> base.Disposable,
	stat:                       proc(data: rawptr, resource: base.Uri) -> (Provider_Stat, base.Error),
	mkdir:                      proc(data: rawptr, resource: base.Uri) -> base.Error,
	readdir:                    proc(data: rawptr, resource: base.Uri, max_children: Maybe(int)) -> ([]Directory_Entry, base.Error),
	delete:                     proc(data: rawptr, resource: base.Uri, options: File_Delete_Options) -> base.Error,
	rename:                     proc(data: rawptr, from, to: base.Uri, overwrite: bool) -> base.Error,
	rename_file_atomic:         proc(data: rawptr, from, to: base.Uri, overwrite: bool) -> base.Error,
	copy:                       proc(data: rawptr, from, to: base.Uri, overwrite: bool) -> base.Error,
	read_file:                  proc(data: rawptr, resource: base.Uri, atomic: bool, job: ^base.Job) -> ([]u8, base.Error),
	write_file:                 proc(data: rawptr, resource: base.Uri, content: []u8, options: File_Write_Options) -> base.Error,
	open:                       proc(data: rawptr, resource: base.Uri, options: File_Open_Options) -> (int, base.Error),
	close:                      proc(data: rawptr, fd: int) -> base.Error,
	read:                       proc(data: rawptr, fd: int, position: i64, buffer: []u8, job: ^base.Job) -> (int, base.Error),
	write:                      proc(data: rawptr, fd: int, position: i64, buffer: []u8) -> (int, base.Error),
	clone_file:                 proc(data: rawptr, from, to: base.Uri) -> base.Error,
	realpath:                   proc(data: rawptr, resource: base.Uri) -> (string, base.Error),
	enforce_atomic_read_file:   proc(data: rawptr, resource: base.Uri) -> bool,
	enforce_atomic_write_file:  proc(data: rawptr, resource: base.Uri) -> string, // the postfix, or ""
	enforce_atomic_delete:      proc(data: rawptr, resource: base.Uri) -> string,
	read_only_message:          Maybe(base.Markdown_String),
}

// Destroys the emitters; for the implementer.
file_system_provider_destroy_events :: proc(p: ^File_System_Provider) {
	base.emitter_destroy(&p.on_did_change_capabilities)
	base.emitter_destroy(&p.on_did_change_file)
	base.emitter_destroy(&p.on_did_watch_error)
}

// ---------------------------------------------------------------------------------------------------------------------
// Errors. A base.Error carries one of these codes as text.

File_System_Error_Code :: enum u8 {
	Unknown,
	File_Exists,
	File_Not_Found,
	File_Not_A_Directory,
	File_Is_A_Directory,
	File_Exceeds_Storage_Quota,
	File_Too_Large,
	File_Write_Locked,
	No_Permissions,
	Unavailable,
}

@(private = "file", rodata)
FILE_SYSTEM_ERROR_CODES := [File_System_Error_Code]string {
	.Unknown                    = "Unknown",
	.File_Exists                = "EntryExists",
	.File_Not_Found             = "EntryNotFound",
	.File_Not_A_Directory       = "EntryNotADirectory",
	.File_Is_A_Directory        = "EntryIsADirectory",
	.File_Exceeds_Storage_Quota = "EntryExceedsStorageQuota",
	.File_Too_Large             = "EntryTooLarge",
	.File_Write_Locked          = "EntryWriteLocked",
	.No_Permissions             = "NoPermissions",
	.Unavailable                = "Unavailable",
}

File_Operation_Result :: enum u8 {
	File_Is_Directory,
	File_Not_Found,
	File_Not_Modified_Since,
	File_Modified_Since,
	File_Move_Conflict,
	File_Write_Locked,
	File_Permission_Denied,
	File_Too_Large,
	File_Invalid_Path,
	File_Not_Directory,
	File_Other_Error,
}

@(private = "file", rodata)
FILE_OPERATION_RESULTS := [File_Operation_Result]string {
	.File_Is_Directory       = "FILE_IS_DIRECTORY",
	.File_Not_Found          = "FILE_NOT_FOUND",
	.File_Not_Modified_Since = "FILE_NOT_MODIFIED_SINCE",
	.File_Modified_Since     = "FILE_MODIFIED_SINCE",
	.File_Move_Conflict      = "FILE_MOVE_CONFLICT",
	.File_Write_Locked       = "FILE_WRITE_LOCKED",
	.File_Permission_Denied  = "FILE_PERMISSION_DENIED",
	.File_Too_Large          = "FILE_TOO_LARGE",
	.File_Invalid_Path       = "FILE_INVALID_PATH",
	.File_Not_Directory      = "FILE_NOT_DIRECTORY",
	.File_Other_Error        = "FILE_OTHER_ERROR",
}

@(private = "file")
error_with_code :: proc(code: string, format: string, args: []any, allocator: runtime.Allocator) -> base.Error {
	return base.Error_Info {
		message = fmt.aprintf(format, ..args, allocator = allocator),
		code = strings.clone(code, allocator),
		allocator = allocator,
	}
}

// An error of a file system. Owns its text.
file_error :: proc(code: File_System_Error_Code, format: string, args: ..any, allocator := context.allocator) -> base.Error {
	return error_with_code(FILE_SYSTEM_ERROR_CODES[code], format, args, allocator)
}

// An error of the file service. Owns its text.
file_operation_error :: proc(result: File_Operation_Result, format: string, args: ..any, allocator := context.allocator) -> base.Error {
	return error_with_code(FILE_OPERATION_RESULTS[result], format, args, allocator)
}

to_file_system_error_code :: proc(err: base.Error) -> File_System_Error_Code {
	info, ok := err.?
	if !ok do return .Unknown
	for text, code in FILE_SYSTEM_ERROR_CODES do if text == info.code do return code
	return .Unknown
}

to_file_operation_result :: proc(err: base.Error) -> File_Operation_Result {
	info, ok := err.?
	if !ok do return .File_Other_Error
	for text, result in FILE_OPERATION_RESULTS do if text == info.code do return result
	switch to_file_system_error_code(err) {
	case .File_Not_Found: return .File_Not_Found
	case .File_Is_A_Directory: return .File_Is_Directory
	case .File_Not_A_Directory: return .File_Not_Directory
	case .File_Write_Locked: return .File_Write_Locked
	case .No_Permissions: return .File_Permission_Denied
	case .File_Exists: return .File_Move_Conflict
	case .File_Too_Large: return .File_Too_Large
	case .Unknown, .File_Exceeds_Storage_Quota, .Unavailable:
	}
	return .File_Other_Error
}

// ---------------------------------------------------------------------------------------------------------------------
// Events

File_System_Provider_Registration_Event :: struct {
	added:    bool,
	scheme:   string,
	provider: ^File_System_Provider,
}

File_System_Provider_Capabilities_Change_Event :: struct {
	provider: ^File_System_Provider,
	scheme:   string,
}

// Listeners can register the provider during the call, or join a promise that settles after they did. The promise is retained.
File_System_Provider_Activation_Event :: struct {
	scheme: string,
	data:   rawptr,
	join:   proc(data: rawptr, promise: ^base.Promise(struct{})),
}

File_Operation :: enum u8 {
	Create,
	Delete,
	Move,
	Copy,
	Write,
}

// Borrowed for the call.
File_Operation_Event :: struct {
	resource:  base.Uri,
	operation: File_Operation,
	target:    ^File_Stat, // for create, move and copy
}

File_Change_Type :: enum u8 {
	Updated,
	Added,
	Deleted,
}

File_Change :: struct {
	type:           File_Change_Type,
	resource:       base.Uri,
	correlation_id: Maybe(int), // of the watch request that asked for it
}

@(private = "file")
Change_Tree :: base.Ternary_Search_Tree(base.Uri, bool)

// Borrowed for the call.
File_Changes_Event :: struct {
	added, updated, deleted: []base.Uri,
	ignore_path_casing:      bool,
	correlation_id:          Maybe(int), // when all changes have the same one
	mixed_correlation:       bool,
	trees:                   [File_Change_Type]Change_Tree,
	has_tree:                bit_set[File_Change_Type],
}

file_changes_event_init :: proc(e: ^File_Changes_Event, changes: []File_Change, ignore_path_casing: bool, allocator := context.allocator) {
	e^ = {ignore_path_casing = ignore_path_casing}
	lists: [File_Change_Type][dynamic]base.Uri
	for &l in lists do l.allocator = allocator
	for change, i in changes {
		append(&lists[change.type], change.resource)
		if i == 0 do e.correlation_id = change.correlation_id
		else if e.correlation_id != change.correlation_id do e.mixed_correlation = true
	}
	if e.mixed_correlation do e.correlation_id = nil
	e.added, e.updated, e.deleted = lists[.Added][:], lists[.Updated][:], lists[.Deleted][:]
}

file_changes_event_destroy :: proc(e: ^File_Changes_Event, allocator := context.allocator) {
	for type in e.has_tree do base.ternary_search_tree_destroy(&e.trees[type])
	delete(e.added, allocator)
	delete(e.updated, allocator)
	delete(e.deleted, allocator)
	e^ = {}
}

File_Change_Types :: bit_set[File_Change_Type;u8]
ALL_FILE_CHANGES :: File_Change_Types{.Added, .Updated, .Deleted}

// Whether the resource itself changed. A deletion also counts for everything below it.
file_changes_event_contains :: proc(e: ^File_Changes_Event, resource: base.Uri, types := ALL_FILE_CHANGES) -> bool {
	return changes_contain(e, resource, types, false)
}

// Whether the resource or something below it changed.
file_changes_event_affects :: proc(e: ^File_Changes_Event, resource: base.Uri, types := ALL_FILE_CHANGES) -> bool {
	return changes_contain(e, resource, types, true)
}

@(private = "file")
changes_contain :: proc(e: ^File_Changes_Event, resource: base.Uri, types: File_Change_Types, include_children: bool) -> bool {
	for type in types {
		resources := e.added if type == .Added else e.updated if type == .Updated else e.deleted
		if len(resources) == 0 do continue
		tree := &e.trees[type]
		if type not_in e.has_tree {
			casing := base.Uri_Predicate{e, proc(data: rawptr, _: base.Uri) -> bool {return (cast(^File_Changes_Event)data).ignore_path_casing}}
			tree^ = base.ternary_search_tree_for_uris(bool, casing, {}, heap())
			for r in resources do _ = base.ternary_search_tree_set(tree, r, true)
			e.has_tree += {type}
		}
		if type == .Deleted {
			if base.ternary_search_tree_find_substr(tree, resource) or_else false do return true
		} else if base.ternary_search_tree_get(tree, resource) or_else false {
			return true
		}
		if include_children && len(base.ternary_search_tree_find_superstr(tree, resource, context.temp_allocator)) > 0 do return true
	}
	return false
}

file_changes_event_correlates :: proc(e: ^File_Changes_Event, correlation_id: int) -> bool {
	id, ok := e.correlation_id.?
	return ok && id == correlation_id
}

file_changes_event_has_correlation :: proc(e: ^File_Changes_Event) -> bool {
	return e.correlation_id != nil
}

// Whether `path` is inside of `candidate`.
is_parent :: proc(path, candidate: string, ignore_case := false) -> bool {
	if path == "" || candidate == "" || path == candidate || len(candidate) > len(path) do return false
	parent := strings.trim_suffix(candidate, base.PATH_SEP)
	if len(path) <= len(parent) || path[len(parent)] != base.PATH_SEP[0] do return false
	return strings.equal_fold(path[:len(parent)], parent) if ignore_case else path[:len(parent)] == parent
}

// ---------------------------------------------------------------------------------------------------------------------
// Watching

Watch_Pattern :: union {
	string, // absolute, or relative to the watched path, or starting with **
	base.Relative_Pattern,
}

Watch_Options :: struct {
	recursive:      bool,
	excludes:       []string,
	includes:       []Watch_Pattern, // empty: everything
	filter:         Maybe(File_Change_Types), // only for requests with a correlation id
	correlation_id: Maybe(int),
}

// ---------------------------------------------------------------------------------------------------------------------
// Stats

// Owns its strings and children when it comes from the file service (see file_stat_destroy).
File_Stat :: struct {
	resource:                base.Uri,
	name:                    string,
	is_file:                 bool,
	is_directory:            bool,
	is_symbolic_link:        bool,
	has_metadata:            bool, // false for children that were resolved without: the next fields are zero
	mtime:                   i64,
	ctime:                   i64,
	size:                    i64,
	etag:                    string, // "" without metadata
	readonly:                bool,
	locked:                  bool,
	executable:              bool,
	has_children:            bool, // whether `children` was resolved
	children:                []File_Stat,
	children_limit_exceeded: bool,
}

file_stat_destroy :: proc(stat: File_Stat, allocator := context.allocator) {
	base.uri_destroy(stat.resource, allocator)
	delete(stat.name, allocator)
	delete(stat.etag, allocator)
	for child in stat.children do file_stat_destroy(child, allocator)
	delete(stat.children, allocator)
}

file_stat_clone :: proc(stat: File_Stat, allocator := context.allocator) -> File_Stat {
	out := stat
	out.resource = base.uri_clone(stat.resource, allocator)
	out.name = strings.clone(stat.name, allocator)
	out.etag = strings.clone(stat.etag, allocator)
	out.children = make([]File_Stat, len(stat.children), allocator)
	for child, i in stat.children do out.children[i] = file_stat_clone(child, allocator)
	return out
}

File_Stat_Result :: struct {
	stat:    File_Stat,
	success: bool,
}

File_Content :: struct {
	using stat: File_Stat,
	value:      []u8,
}

file_content_destroy :: proc(content: File_Content, allocator := context.allocator) {
	file_stat_destroy(content.stat, allocator)
	delete(content.value, allocator)
}

Read_File_Options :: struct {
	position:   Maybe(i64),
	length:     Maybe(i64),
	size_limit: Maybe(i64), // larger files fail with File_Too_Large
	etag:       string, // fails with File_Not_Modified_Since when the file still has it
	atomic:     bool, // waits for writes to the file
}

Write_File_Options :: struct {
	mtime:          Maybe(i64), // with `etag`: what the file was when it was read. Fails with File_Modified_Since
	etag:           string,
	unlock:         bool,
	append:         bool,
	atomic_postfix: string,
}

Resolve_File_Options :: struct {
	max_children:                     Maybe(int),
	resolve_to:                       []base.Uri, // also resolve the folders that lead to these
	resolve_single_child_descendants: bool,
	resolve_metadata:                 bool,
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings and utilities

AUTO_SAVE_OFF :: "off"
AUTO_SAVE_AFTER_DELAY :: "afterDelay"
AUTO_SAVE_ON_FOCUS_CHANGE :: "onFocusChange"
AUTO_SAVE_ON_WINDOW_CHANGE :: "onWindowChange"

HOT_EXIT_OFF :: "off"
HOT_EXIT_ON_EXIT :: "onExit"
HOT_EXIT_ON_EXIT_AND_WINDOW_CLOSE :: "onExitAndWindowClose"

FILES_ASSOCIATIONS_CONFIG :: "files.associations"
FILES_EXCLUDE_CONFIG :: "files.exclude"
FILES_READONLY_INCLUDE_CONFIG :: "files.readonlyInclude"
FILES_READONLY_EXCLUDE_CONFIG :: "files.readonlyExclude"
FILES_READONLY_FROM_PERMISSIONS_CONFIG :: "files.readonlyFromPermissions"

File_Kind :: enum u8 {
	File,
	Folder,
	Root_Folder,
}

ETAG_DISABLED :: ""

file_etag :: proc(mtime, size: i64, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	write_radix :: proc(b: ^strings.Builder, value: i64, radix: i64) {
		digits := "0123456789abcdefghijklmnopqrstuvwxyz"
		buffer: [66]u8
		n := len(buffer)
		v := abs(value)
		for {
			n -= 1
			buffer[n] = digits[v % radix]
			v /= radix
			if v == 0 do break
		}
		if value < 0 do strings.write_byte(b, '-')
		strings.write_bytes(b, buffer[n:])
	}
	write_radix(&b, mtime, 29)
	write_radix(&b, size, 31)
	return strings.to_string(b)
}

KB :: 1024
MB :: KB * 1024
GB :: MB * 1024
TB :: GB * 1024

format_byte_size :: proc(size: i64, allocator := context.allocator) -> string {
	switch {
	case size < KB: return fmt.aprintf("%dB", size, allocator = allocator)
	case size < MB: return fmt.aprintf("%.2fKB", f64(size) / KB, allocator = allocator)
	case size < GB: return fmt.aprintf("%.2fMB", f64(size) / MB, allocator = allocator)
	case size < TB: return fmt.aprintf("%.2fGB", f64(size) / GB, allocator = allocator)
	}
	return fmt.aprintf("%.2fTB", f64(size) / TB, allocator = allocator)
}

// Larger files are only opened after a question.
get_large_file_confirmation_limit :: proc(uri: Maybe(base.Uri) = nil) -> i64 {
	u, ok := uri.?
	return 10 * MB if ok && u.scheme == base.SCHEMAS_VSCODE_REMOTE else 1024 * MB
}
