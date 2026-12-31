// Ported from vscode/src/vs/base/common/resources.ts (MIT)
package base

import "core:strings"

@(private = "file")
fs_path :: proc(u: Uri) -> string {return uri_to_fs_path(u, true, context.temp_allocator)}

// Compares and computes with resources. Uris that are returned are owned by the caller, uri arguments are borrowed.
// The resources_* procedures below use EXT_URI.
Ext_Uri :: struct {
	data:   rawptr,
	// Whether the casing of the path of `uri` should be ignored.
	ignore: proc(data: rawptr, uri: Uri) -> bool,
}

// Takes uris as they are: two uris are equal iff their uri_to_string is equal.
EXT_URI :: Ext_Uri{nil, proc(_: rawptr, _: Uri) -> bool {return false}}

// Ignores the casing of `file` paths except on Linux, and of all other paths. Not interchangeable with uri_to_string.
EXT_URI_BIASED_IGNORE_PATH_CASE :: Ext_Uri{nil, proc(_: rawptr, uri: Uri) -> bool {
	return !IS_LINUX if uri.scheme == SCHEMAS_FILE else true
}}

// Always ignores the casing of paths. Not interchangeable with uri_to_string.
EXT_URI_IGNORE_PATH_CASE :: Ext_Uri{nil, proc(_: rawptr, _: Uri) -> bool {return true}}

ext_uri_ignore_path_casing :: proc(e: Ext_Uri, uri: Uri) -> bool {
	return e.ignore(e.data, uri)
}

ext_uri_compare :: proc(e: Ext_Uri, a, b: Uri, ignore_fragment := false) -> int {
	if a == b do return 0
	return compare(
		ext_uri_get_comparison_key(e, a, ignore_fragment, context.temp_allocator),
		ext_uri_get_comparison_key(e, b, ignore_fragment, context.temp_allocator),
	)
}

ext_uri_is_equal :: proc(e: Ext_Uri, a, b: Uri, ignore_fragment := false) -> bool {
	return ext_uri_compare(e, a, b, ignore_fragment) == 0
}

// A key for resource comparison and for resource maps, owned by the caller.
ext_uri_get_comparison_key :: proc(
	e: Ext_Uri,
	uri: Uri,
	ignore_fragment := false,
	allocator := context.allocator,
) -> string {
	u := uri
	if e.ignore(e.data, uri) do u.path = text_to_lower_case(uri.path, context.temp_allocator)
	if ignore_fragment do u.fragment = ""
	return uri_to_string(u, false, allocator)
}

// Whether `parent_candidate` is a parent of or equal to `base`. Paths of other schemes than `file` must be contained with
// both POSIX and Windows semantics, unless `force_posix_semantics` is set for a provider that is known to use POSIX paths.
ext_uri_is_equal_or_parent :: proc(
	e: Ext_Uri,
	base, parent_candidate: Uri,
	ignore_fragment := false,
	force_posix_semantics := false,
) -> bool {
	if base.scheme != parent_candidate.scheme do return false
	if base.query != parent_candidate.query do return false
	if !ignore_fragment && base.fragment != parent_candidate.fragment do return false
	ignore_case := e.ignore(e.data, base)
	if base.scheme == SCHEMAS_FILE {
		return extpath_is_equal_or_parent(fs_path(base), fs_path(parent_candidate), ignore_case)
	}
	if !resources_is_equal_authority(base.authority, parent_candidate.authority) do return false
	if !extpath_is_equal_or_parent(base.path, parent_candidate.path, ignore_case, true) do return false
	// Non-file uris can still be backed by a Windows filesystem.
	if !force_posix_semantics && (strings.contains(base.path, "\\") || strings.contains(parent_candidate.path, "\\")) {
		windows_path :: proc(u: Uri) -> string {
			return to_slashes(win32_normalize(fs_path(u), context.temp_allocator), context.temp_allocator)
		}
		return extpath_is_equal_or_parent(windows_path(base), windows_path(parent_candidate), ignore_case, true)
	}
	return true
}

// With a different casing than `to`, `from` still counts as the same folder if the path casing is ignored. nil if the
// scheme or the authority differs.
ext_uri_relative_path :: proc(e: Ext_Uri, from, to: Uri, allocator := context.allocator) -> Maybe(string) {
	if from.scheme != to.scheme || !resources_is_equal_authority(from.authority, to.authority) do return nil
	if from.scheme == SCHEMAS_FILE {
		relative := path_relative(fs_path(from), fs_path(to), context.temp_allocator)
		return to_slashes(relative, allocator) if IS_WINDOWS else strings.clone(relative, allocator)
	}
	from_path := from.path if from.path != "" else "/"
	to_path := to.path if to.path != "" else "/"
	if e.ignore(e.data, from) {
		// make casing of from_path match to_path
		i, j := 0, 0
		for i < len(from_path) && j < len(to_path) {
			a, a_width := text_code_point_at(from_path, i)
			b, b_width := text_code_point_at(to_path, j)
			if a != b {
				lower_a := text_to_lower_case(from_path[i:i + a_width], context.temp_allocator)
				lower_b := text_to_lower_case(to_path[j:j + b_width], context.temp_allocator)
				if lower_a != lower_b do break
			}
			i += a_width
			j += b_width
		}
		from_path = strings.concatenate({to_path[:j], from_path[i:]}, context.temp_allocator)
	}
	return posix_relative(from_path, to_path, allocator)
}

resources_compare :: proc(a, b: Uri, ignore_fragment := false) -> int {
	return ext_uri_compare(EXT_URI, a, b, ignore_fragment)
}
resources_is_equal :: proc(a, b: Uri, ignore_fragment := false) -> bool {
	return ext_uri_is_equal(EXT_URI, a, b, ignore_fragment)
}
resources_is_equal_or_parent :: proc(base, parent_candidate: Uri, ignore_fragment := false, force_posix_semantics := false) -> bool {
	return ext_uri_is_equal_or_parent(EXT_URI, base, parent_candidate, ignore_fragment, force_posix_semantics)
}
resources_get_comparison_key :: proc(uri: Uri, ignore_fragment := false, allocator := context.allocator) -> string {
	return ext_uri_get_comparison_key(EXT_URI, uri, ignore_fragment, allocator)
}
resources_relative_path :: proc(from, to: Uri, allocator := context.allocator) -> Maybe(string) {
	return ext_uri_relative_path(EXT_URI, from, to, allocator)
}

// The procedures below do not depend on path casing, so there is no ext_uri_* form of them.

// The file system path with the original casing of the drive letter, owned by the caller.
original_fs_path :: proc(uri: Uri, allocator := context.allocator) -> string {
	return uri_to_fs_path(uri, true, allocator)
}

resources_is_equal_authority :: proc(a, b: string) -> bool {
	return a == b || equals_ignore_case(a, b)
}

// Borrowed from `resource`.
resources_basename :: proc(resource: Uri, suffix := "") -> string {
	return posix_basename(resource.path, suffix)
}

// Borrowed from `resource`.
resources_basename_or_authority :: proc(resource: Uri) -> string {
	name := resources_basename(resource)
	return name if name != "" else resource.authority
}

// Borrowed from `resource`.
resources_extname :: proc(resource: Uri) -> string {
	return posix_extname(resource.path)
}

@(private = "file")
with_file_path :: proc(resource: Uri, path: string, allocator := context.allocator) -> Uri {
	return uri_with(resource, {path = uri_file(path, context.temp_allocator).path}, allocator)
}

resources_dirname :: proc(resource: Uri, allocator := context.allocator) -> Uri {
	if resource.path == "" do return uri_clone(resource, allocator)
	if resource.scheme == SCHEMAS_FILE do return with_file_path(resource, path_dirname(fs_path(resource)), allocator)
	dirname := posix_dirname(resource.path)
	// With an authority, the path must either be empty or begin with a slash.
	if resource.authority != "" && dirname != "" && dirname[0] != '/' do dirname = "/"
	return uri_with(resource, {path = dirname}, allocator)
}

// Joins path fragments to the path and normalizes the result.
resources_join_path :: proc(resource: Uri, fragments: ..string, allocator := context.allocator) -> Uri {
	return uri_join_path(resource, ..fragments, allocator = allocator)
}

// Resolves `.` and `..` elements.
resources_normalize_path :: proc(resource: Uri, allocator := context.allocator) -> Uri {
	if resource.path == "" do return uri_clone(resource, allocator)
	if resource.scheme == SCHEMAS_FILE {
		return with_file_path(resource, path_normalize(fs_path(resource), context.temp_allocator), allocator)
	}
	return uri_with(resource, {path = posix_normalize(resource.path, context.temp_allocator)}, allocator)
}

// Resolves an absolute or relative path, POSIX or Windows, against a base uri.
resources_resolve_path :: proc(base: Uri, path: string, allocator := context.allocator) -> Uri {
	if base.scheme == SCHEMAS_FILE {
		file := uri_file(path_resolve(fs_path(base), path, allocator = context.temp_allocator), context.temp_allocator)
		return uri_with(base, {authority = file.authority, path = file.path}, allocator)
	}
	resolved := posix_resolve(base.path, to_posix_path(path, context.temp_allocator), allocator = context.temp_allocator)
	return uri_with(base, {path = resolved}, allocator)
}

resources_is_absolute_path :: proc(resource: Uri) -> bool {
	return strings.has_prefix(resource.path, "/")
}

resources_has_trailing_path_separator :: proc(resource: Uri, sep := PATH_SEP) -> bool {
	if resource.scheme == SCHEMAS_FILE {
		path := fs_path(resource)
		return len(path) > len(get_root(path, allocator = context.temp_allocator)) && path[len(path) - 1:] == sep
	}
	p := resource.path
	if len(p) <= 1 || p[len(p) - 1] != '/' do return false // ignore the slash at offset 0
	// Not for a drive letter: ^[a-zA-Z]:(\/$|\\$)
	path := uri_fs_path(resource, context.temp_allocator)
	return !(len(path) == 3 && has_drive_letter(path, true) && (path[2] == '/' || path[2] == '\\'))
}

// Keeps the first slash and the one behind a drive letter; they are not removable.
resources_remove_trailing_path_separator :: proc(resource: Uri, sep := PATH_SEP, allocator := context.allocator) -> Uri {
	if !resources_has_trailing_path_separator(resource, sep) do return uri_clone(resource, allocator)
	return uri_with(resource, {path = resource.path[:len(resource.path) - 1]}, allocator)
}

// For example, c:\ would be unchanged, but c:\users would become c:\users\
resources_add_trailing_path_separator :: proc(resource: Uri, sep := PATH_SEP, allocator := context.allocator) -> Uri {
	is_root := resource.path == "/"
	if resource.scheme == SCHEMAS_FILE {
		path := fs_path(resource)
		is_root = path != "" && len(path) == len(get_root(path, allocator = context.temp_allocator)) && path[len(path) - 1:] == sep
	}
	if is_root || resources_has_trailing_path_separator(resource, sep) do return uri_clone(resource, allocator)
	return uri_with(resource, {path = strings.concatenate({resource.path, "/"}, context.temp_allocator)}, allocator)
}

DATA_URI_META_DATA_LABEL :: "label"
DATA_URI_META_DATA_DESCRIPTION :: "description"
DATA_URI_META_DATA_SIZE :: "size"
DATA_URI_META_DATA_MIME :: "mime"

// Given data:image/png;size:2313;label:SomeLabel;description:SomeDescription;base64,77+9UE5...
// the metadata is size:2313;label:SomeLabel;description:SomeDescription, and the mime is image/png.
// The strings borrow from `data_uri`. Free the map with js_map_destroy.
data_uri_parse_meta_data :: proc(data_uri: Uri, allocator := context.allocator) -> (metadata: Js_Map(string, string)) {
	js_map_init(&metadata, allocator)
	path := data_uri.path
	first, last := strings.index_byte(path, ';'), strings.last_index_byte(path, ';')
	// `substring` swaps its arguments if there is only one semicolon.
	from, to := min(first + 1, max(last, 0)), max(first + 1, last)
	for property in text_split(path[from:to], ";", context.temp_allocator) {
		parts := text_split(property, ":", context.temp_allocator)
		if len(parts) > 1 && parts[0] != "" && parts[1] != "" do js_map_set(&metadata, parts[0], parts[1])
	}
	if first > 0 do js_map_set(&metadata, DATA_URI_META_DATA_MIME, path[:first])
	return
}
