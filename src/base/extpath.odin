// Ported from vscode/src/vs/base/common/extpath.ts (MIT)
package base

import "base:runtime"
import "core:strings"

is_path_separator :: proc(code: int) -> bool {return code == '/' || code == '\\'}

@(private = "file")
replace_separators :: proc(path: string, separator: string, allocator: runtime.Allocator) -> string {
	buf := text_buffer(u8, len(path), allocator)
	for c in transmute([]u8)path {
		if is_path_separator(int(c)) do text_append(&buf, separator)
		else do append(&buf, c)
	}
	return text_finish(buf)
}

// Takes a Windows OS path and changes backward slashes to forward slashes.
// This should only be done for OS paths from Windows (or user provided paths potentially from Windows).
// Using it on a Linux or MacOS path might change it.
to_slashes :: proc(os_path: string, allocator := context.allocator) -> string {
	return replace_separators(os_path, POSIX_SEP, allocator)
}

// Takes a Windows OS path (using backward or forward slashes) and turns it into a posix path:
// - turns backward slashes into forward slashes
// - makes it absolute if it starts with a drive letter
// The restriction of to_slashes applies here too.
to_posix_path :: proc(os_path: string, allocator := context.allocator) -> string {
	has_drive :=
		len(os_path) >= 2 &&
		is_windows_drive_letter(int(os_path[0])) &&
		os_path[1] == ':' &&
		(len(os_path) == 2 || os_path[2] == '/' || (os_path[2] == '\\' && !strings.contains(os_path, "/")))
	buf := text_buffer(u8, len(os_path) + 1, allocator)
	if has_drive do append(&buf, '/')
	if strings.contains(os_path, "/") {
		text_append(&buf, os_path)
	} else {
		for c in transmute([]u8)os_path do append(&buf, '/' if c == '\\' else c)
	}
	return text_finish(buf)
}

// Computes the _root_ of this path, like `get_root("c:\files") == "c:\"`,
// `get_root("files:///files/path") == "files:///"`, or `get_root("\\server\shares\path") == "\\server\shares\"`.
get_root :: proc(path: string, sep := POSIX_SEP, allocator := context.allocator) -> string {
	if path == "" do return strings.clone("", allocator)
	is_sep_at :: proc(s: string, i: int) -> bool {return is_path_separator(text_char_code_at(s, i))}

	n := len(path)
	if is_sep_at(path, 0) {
		if is_sep_at(path, 1) && !is_sep_at(path, 2) {
			// UNC candidate \\localhost\shares\ddd
			//               ^^^^^^^^^^^^^^^^^^^
			pos := 3
			start := pos
			for pos < n && !is_sep_at(path, pos) do pos += 1
			if start != pos && !is_sep_at(path, pos + 1) {
				for pos += 1; pos < n; pos += 1 {
					// consume this separator
					if is_sep_at(path, pos) do return replace_separators(path[:pos + 1], sep, allocator)
				}
			}
		}
		// /user/far
		// ^
		return strings.clone(sep, allocator)
	} else if is_windows_drive_letter(int(path[0])) && text_char_code_at(path, 1) == ':' {
		// C:\fff gives C:\ and C: gives C:
		if is_sep_at(path, 2) do return strings.concatenate({path[:2], sep}, allocator)
		return strings.clone(path[:2], allocator)
	}

	// check for URI
	// scheme://authority/path
	// ^^^^^^^^^^^^^^^^^^^
	if at := strings.index(path, "://"); at != -1 {
		for pos := at + 3; pos < n; pos += 1 {
			if is_sep_at(path, pos) do return strings.clone(path[:pos + 1], allocator) // consume this separator
		}
	}
	return strings.clone("", allocator)
}

// Upstream name: `isEqualOrParent`. Prefer the resource variant where a URI is available.
extpath_is_equal_or_parent :: proc(
	base, parent_candidate: string,
	ignore_case := false,
	force_posix_semantics := false,
) -> bool {
	separator := POSIX_SEP if force_posix_semantics else PATH_SEP
	if base == parent_candidate do return true
	if base == "" || parent_candidate == "" do return false

	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	path, parent := base, parent_candidate
	if strings.contains(path, "..") || strings.contains(parent, "..") {
		normalize := posix_normalize if force_posix_semantics else path_normalize
		path = normalize(path, context.temp_allocator)
		parent = normalize(parent, context.temp_allocator)
	}

	if ignore_case {
		// Upstream compares UTF-16 lengths, which matters for case pairs of different UTF-8 length.
		end, fits := utf8_offset_forward(path, utf16_length(parent))
		if !fits || !starts_with_ignore_case(path, parent) do return false
		if end == len(path) do return true // same path, different casing
		// the candidate may already end in a separator character
		if text_ends_with(parent, separator) do return path[end - 1] == separator[0]
		return path[end] == separator[0]
	}

	if len(parent) > len(path) do return false
	if text_ends_with(parent, separator) do return text_starts_with(path, parent)
	return text_starts_with(path, parent) && text_starts_with(path, separator, len(parent))
}

is_windows_drive_letter :: proc(char0: int) -> bool {
	return (char0 >= 'A' && char0 <= 'Z') || (char0 >= 'a' && char0 <= 'z')
}

has_drive_letter :: proc(path: string, is_windows_os := ODIN_OS == .Windows) -> bool {
	return is_windows_os && len(path) >= 2 && is_windows_drive_letter(int(path[0])) && path[1] == ':'
}
