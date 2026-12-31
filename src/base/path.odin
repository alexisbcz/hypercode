// Ported from vscode/src/vs/base/common/path.ts (MIT)
//
// Copyright Joyent, Inc. and other Node contributors. MIT License, see the header of the upstream file.
// Upstream's `posix.join` is `posix_join`, `win32.join` is `win32_join` and the platform's `join` is `path_join`.
// *_normalize, *_join, *_resolve and *_relative return memory owned by the caller; *_dirname, *_basename and *_extname
// return a part of their argument or a constant.
package base

import "base:runtime"
import "core:os"
import "core:strings"

@(private = "file")
is_path_separator_code :: proc(code: int) -> bool {return code == '/' || code == '\\'}

@(private = "file")
is_posix_path_separator :: proc(code: int) -> bool {return code == '/'}

@(private = "file")
is_windows_device_root :: proc(code: int) -> bool {
	return (code >= 'A' && code <= 'Z') || (code >= 'a' && code <= 'z')
}

@(private = "file")
at :: proc(s: string, i: int) -> int {return text_char_code_at(s, i)}

// Resolves . and .. elements in a path with directory names. Returns temporary memory.
@(private = "file")
normalize_string :: proc(
	path: string,
	allow_above_root: bool,
	separator: u8,
	is_separator: proc(code: int) -> bool,
) -> string {
	res := make([dynamic]u8, 0, len(path) + 3, context.temp_allocator)
	last_segment_length := 0
	last_slash := -1
	dots := 0
	code := 0
	for i := 0; i <= len(path); i += 1 {
		if i < len(path) do code = int(path[i])
		else if is_separator(code) do break
		else do code = '/'

		if is_separator(code) {
			if last_slash == i - 1 || dots == 1 {
				// NOOP
			} else if dots == 2 {
				n := len(res)
				if n < 2 || last_segment_length != 2 || res[n - 1] != '.' || res[n - 2] != '.' {
					if n > 2 {
						last_slash_index := strings.last_index_byte(string(res[:]), separator)
						if last_slash_index == -1 {
							clear(&res)
							last_segment_length = 0
						} else {
							resize(&res, last_slash_index)
							last_segment_length = len(res) - 1 - strings.last_index_byte(string(res[:]), separator)
						}
						last_slash = i
						dots = 0
						continue
					} else if n != 0 {
						clear(&res)
						last_segment_length = 0
						last_slash = i
						dots = 0
						continue
					}
				}
				if allow_above_root {
					if len(res) > 0 do append(&res, separator)
					append(&res, "..")
					last_segment_length = 2
				}
			} else {
				if len(res) > 0 do append(&res, separator)
				append(&res, path[last_slash + 1:i])
				last_segment_length = i - last_slash - 1
			}
			last_slash = i
			dots = 0
		} else if code == '.' && dots != -1 {
			dots += 1
		} else {
			dots = -1
		}
	}
	return string(res[:])
}

@(private = "file")
concat :: proc(parts: ..string, allocator := context.allocator) -> string {
	return strings.concatenate(parts, allocator)
}

// `process.cwd()` of upstream's process.ts. Temporary memory.
@(private = "file")
process_cwd :: proc() -> string {
	if dir := os.get_env("VSCODE_CWD", context.temp_allocator); dir != "" do return dir
	dir, err := os.get_working_directory(context.temp_allocator)
	return dir if err == nil else "/"
}

//#region win32

// The root of a path that starts with a separator or a drive letter.
@(private = "file")
Win32_Root :: struct {
	end:         int, // length of the root part
	device:      string, // "C:" or "\\host\share"; temporary memory
	is_absolute: bool,
	is_bare_unc: bool, // the path is a UNC root only, without anything after the share
}

@(private = "file")
win32_scan_root :: proc(path: string) -> (root: Win32_Root) {
	n := len(path)
	code := at(path, 0)
	if is_path_separator_code(code) {
		// If we started with a separator, we know we at least have an absolute path of some kind (UNC or otherwise)
		root.is_absolute = true
		if !is_path_separator_code(at(path, 1)) {
			root.end = 1
			return
		}
		j := 2
		last := j
		for j < n && !is_path_separator_code(at(path, j)) do j += 1
		if j >= n || j == last do return
		first_part := path[last:j]
		last = j
		for j < n && is_path_separator_code(at(path, j)) do j += 1
		if j >= n || j == last do return
		last = j
		for j < n && !is_path_separator_code(at(path, j)) do j += 1
		// We matched a UNC root
		root.device = concat("\\\\", first_part, "\\", path[last:j], allocator = context.temp_allocator)
		root.end = j
		root.is_bare_unc = j == n
	} else if is_windows_device_root(code) && at(path, 1) == ':' {
		root.device = path[:2]
		root.end = 2
		if n > 2 && is_path_separator_code(at(path, 2)) {
			// Treat separator following drive name as an absolute path indicator
			root.is_absolute = true
			root.end = 3
		}
	}
	return
}

win32_resolve :: proc(path_segments: ..string, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	temp := context.temp_allocator
	resolved_device := ""
	resolved_tail := ""
	resolved_absolute := false

	for i := len(path_segments) - 1; i >= -1; i -= 1 {
		path: string
		if i >= 0 {
			path = path_segments[i]
			if len(path) == 0 do continue
		} else if len(resolved_device) == 0 {
			path = process_cwd()
		} else {
			// Windows has the concept of drive-specific current working directories, kept in variables like "=C:".
			path = os.get_env(concat("=", resolved_device, allocator = temp), temp)
			if path == "" do path = process_cwd()
			// Verify that a cwd was found and that it actually points to our drive. If not, default to the drive's root.
			if text_to_lower_case(path[:min(2, len(path))], temp) != text_to_lower_case(resolved_device, temp) &&
			   at(path, 2) == '\\' {
				path = concat(resolved_device, "\\", allocator = temp)
			}
		}

		root: Win32_Root
		if len(path) == 1 {
			// `path` contains just a path separator, or a relative one character name
			if is_path_separator_code(at(path, 0)) do root = {end = 1, is_absolute = true}
		} else {
			root = win32_scan_root(path)
		}

		if len(root.device) > 0 {
			if len(resolved_device) > 0 {
				// This path points to another device so it is not applicable
				if text_to_lower_case(root.device, temp) != text_to_lower_case(resolved_device, temp) do continue
			} else {
				resolved_device = root.device
			}
		}

		if resolved_absolute {
			if len(resolved_device) > 0 do break
		} else {
			resolved_tail = concat(path[root.end:], "\\", resolved_tail, allocator = temp)
			resolved_absolute = root.is_absolute
			if root.is_absolute && len(resolved_device) > 0 do break
		}
	}

	// At this point the path should be resolved to a full absolute path, but handle relative paths to be safe
	resolved_tail = normalize_string(resolved_tail, !resolved_absolute, '\\', is_path_separator_code)
	if resolved_absolute do return concat(resolved_device, "\\", resolved_tail, allocator = allocator)
	if len(resolved_device) + len(resolved_tail) == 0 do return strings.clone(".", allocator)
	return concat(resolved_device, resolved_tail, allocator = allocator)
}

win32_normalize :: proc(path: string, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	n := len(path)
	if n == 0 do return strings.clone(".", allocator)
	// `path` contains just a single char, exit early to avoid unnecessary work
	if n == 1 do return strings.clone("\\" if path[0] == '/' else path, allocator)

	root := win32_scan_root(path)
	// We matched a UNC root only: return the normalized version of the UNC root since there is nothing left to process
	if root.is_bare_unc do return concat(root.device, "\\", allocator = allocator)

	tail := ""
	if root.end < n do tail = normalize_string(path[root.end:], !root.is_absolute, '\\', is_path_separator_code)
	if len(tail) == 0 && !root.is_absolute do tail = "."
	if len(tail) > 0 && is_path_separator_code(at(path, n - 1)) do tail = concat(tail, "\\", allocator = context.temp_allocator)
	if !root.is_absolute && root.device == "" && strings.contains(path, ":") {
		// If the original path was not absolute and had not been resolved with a device, ensure that it does not
		// become an absolute path or a path with a drive letter by the normalization
		if len(tail) >= 2 && is_windows_device_root(at(tail, 0)) && at(tail, 1) == ':' {
			return concat(".\\", tail, allocator = allocator)
		}
		for i in 0 ..< n {
			if path[i] == ':' && (i == n - 1 || is_path_separator_code(at(path, i + 1))) {
				return concat(".\\", tail, allocator = allocator)
			}
		}
	}
	return concat(root.device, "\\" if root.is_absolute else "", tail, allocator = allocator)
}

win32_is_absolute :: proc(path: string) -> bool {
	if len(path) == 0 do return false
	code := at(path, 0)
	// Possible device root
	return(
		is_path_separator_code(code) ||
		(len(path) > 2 && is_windows_device_root(code) && path[1] == ':' && is_path_separator_code(at(path, 2))) \
	)
}

@(private = "file")
join_non_empty :: proc(paths: []string, separator: string) -> (joined, first: string) {
	kept := make([dynamic]string, 0, len(paths), context.temp_allocator)
	for p in paths do if len(p) > 0 do append(&kept, p)
	if len(kept) == 0 do return
	return strings.join(kept[:], separator, context.temp_allocator), kept[0]
}

win32_join :: proc(paths: ..string, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	joined, first_part := join_non_empty(paths, "\\")
	if joined == "" do return strings.clone(".", allocator)

	// Make sure that the joined path doesn't start with two slashes, because normalize() will mistake it for a UNC
	// path then. This step is skipped when it is very clear that the user actually intended to point at a UNC path.
	needs_replace := true
	slash_count := 0
	if is_path_separator_code(at(first_part, 0)) {
		slash_count += 1
		if len(first_part) > 1 && is_path_separator_code(at(first_part, 1)) {
			slash_count += 1
			if len(first_part) > 2 {
				if is_path_separator_code(at(first_part, 2)) do slash_count += 1
				else do needs_replace = false // We matched a UNC path in the first part
			}
		}
	}
	if needs_replace {
		// Find any more consecutive slashes we need to replace
		for slash_count < len(joined) && is_path_separator_code(at(joined, slash_count)) do slash_count += 1
		// Replace the slashes if needed
		if slash_count >= 2 do joined = concat("\\", joined[slash_count:], allocator = context.temp_allocator)
	}
	return win32_normalize(joined, allocator)
}

// It will solve the relative path from `from` to `to`, for instance:
//  from = 'C:\\orandea\\test\\aaa', to = 'C:\\orandea\\impl\\bbb' gives '..\\..\\impl\\bbb'
win32_relative :: proc(from, to: string, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	temp := context.temp_allocator
	if from == to do return strings.clone("", allocator)
	from_orig := win32_resolve(from, allocator = temp)
	to_orig := win32_resolve(to, allocator = temp)
	if from_orig == to_orig do return strings.clone("", allocator)
	from_low := text_to_lower_case(from_orig, temp)
	to_low := text_to_lower_case(to_orig, temp)
	if from_low == to_low do return strings.clone("", allocator)

	if len(from_orig) != len(from_low) || len(to_orig) != len(to_low) {
		from_split := strings.split(from_orig, "\\", temp)
		to_split := strings.split(to_orig, "\\", temp)
		if from_split[len(from_split) - 1] == "" do from_split = from_split[:len(from_split) - 1]
		if to_split[len(to_split) - 1] == "" do to_split = to_split[:len(to_split) - 1]
		from_len, to_len := len(from_split), len(to_split)
		length := min(from_len, to_len)
		i := 0
		for i < length && text_to_lower_case(from_split[i], temp) == text_to_lower_case(to_split[i], temp) do i += 1
		if i == 0 do return strings.clone(to_orig, allocator)
		if i == length {
			if to_len > length do return strings.join(to_split[i:], "\\", allocator)
			if from_len > length {
				return concat(strings.repeat("..\\", from_len - 1 - i, temp), "..", allocator = allocator)
			}
			return strings.clone("", allocator)
		}
		return concat(
			strings.repeat("..\\", from_len - i, temp),
			strings.join(to_split[i:], "\\", temp),
			allocator = allocator,
		)
	}

	// Trim any leading and trailing backslashes (the latter applicable to UNC paths only)
	trim_range :: proc(s: string) -> (start, end: int) {
		end = len(s)
		for start < len(s) && s[start] == '\\' do start += 1
		for end - 1 > start && s[end - 1] == '\\' do end -= 1
		return
	}
	from_start, from_end := trim_range(from_low)
	to_start, to_end := trim_range(to_low)
	from_len, to_len := from_end - from_start, to_end - to_start

	// Compare paths to find the longest common path from root
	length := min(from_len, to_len)
	last_common_sep := -1
	i := 0
	for ; i < length; i += 1 {
		from_code := from_low[from_start + i]
		if from_code != to_low[to_start + i] do break
		if from_code == '\\' do last_common_sep = i
	}

	if i != length {
		// We found a mismatch before the first common path separator was seen, so return the original `to`.
		if last_common_sep == -1 do return strings.clone(to_orig, allocator)
	} else {
		if to_len > length {
			// We get here if `from` is the exact base path for `to`, e.g. from='C:\\foo\\bar'; to='C:\\foo\\bar\\baz'
			if at(to_low, to_start + i) == '\\' do return strings.clone(to_orig[to_start + i + 1:], allocator)
			// We get here if `from` is the device root, e.g. from='C:\\'; to='C:\\foo'
			if i == 2 do return strings.clone(to_orig[to_start + i:], allocator)
		}
		if from_len > length {
			if at(from_low, from_start + i) == '\\' {
				// We get here if `to` is the exact base path for `from`
				last_common_sep = i
			} else if i == 2 {
				// We get here if `to` is the device root
				last_common_sep = 3
			}
		}
		if last_common_sep == -1 do last_common_sep = 0
	}

	// Generate the relative path based on the path difference between `to` and `from`
	out := make([dynamic]u8, 0, len(to), temp)
	for k := from_start + last_common_sep + 1; k <= from_end; k += 1 {
		if k == from_end || from_low[k] == '\\' do append(&out, ".." if len(out) == 0 else "\\..")
	}
	to_start += last_common_sep
	// Lastly, append the rest of the destination (`to`) path that comes after the common path parts
	if len(out) > 0 do return concat(string(out[:]), to_orig[min(to_start, to_end):to_end], allocator = allocator)
	if at(to_orig, to_start) == '\\' do to_start += 1
	return strings.clone(to_orig[min(to_start, to_end):to_end], allocator)
}

win32_dirname :: proc(path: string) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	n := len(path)
	if n == 0 do return "."
	// `path` contains just a path separator, exit early to avoid unnecessary work or a dot.
	if n == 1 do return path if is_path_separator_code(at(path, 0)) else "."

	root_end := -1
	offset := 0
	code := at(path, 0)
	if is_path_separator_code(code) {
		root_end, offset = 1, 1
		if is_path_separator_code(at(path, 1)) {
			root := win32_scan_root(path)
			// We matched a UNC root only
			if root.is_bare_unc do return path
			// Offset by 1 to include the separator after the UNC root, to treat it as a "normal root" on top of a (UNC) root
			if root.device != "" do root_end, offset = root.end + 1, root.end + 1
		}
	} else if is_windows_device_root(code) && at(path, 1) == ':' {
		root_end = 3 if n > 2 && is_path_separator_code(at(path, 2)) else 2
		offset = root_end
	}

	end := -1
	matched_slash := true
	for i := n - 1; i >= offset; i -= 1 {
		if is_path_separator_code(at(path, i)) {
			if !matched_slash {
				end = i
				break
			}
		} else {
			// We saw the first non-path separator
			matched_slash = false
		}
	}
	if end == -1 {
		if root_end == -1 do return "."
		end = root_end
	}
	return path[:end]
}

@(private = "file")
basename_of :: proc(path, suffix: string, first: int, is_separator: proc(code: int) -> bool) -> string {
	start := first
	end := -1
	matched_slash := true

	if len(suffix) > 0 && len(suffix) <= len(path) {
		if suffix == path do return ""
		ext_idx := len(suffix) - 1
		first_non_slash_end := -1
		for i := len(path) - 1; i >= first; i -= 1 {
			code := at(path, i)
			if is_separator(code) {
				// If we reached a path separator that was not part of a set of path separators at the end, stop now
				if !matched_slash {
					start = i + 1
					break
				}
			} else {
				if first_non_slash_end == -1 {
					// We saw the first non-path separator, remember this index in case we need it if the extension
					// ends up not matching
					matched_slash = false
					first_non_slash_end = i + 1
				}
				if ext_idx >= 0 {
					// Try to match the explicit extension
					if code == int(suffix[ext_idx]) {
						ext_idx -= 1
						// We matched the extension, so mark this as the end of our path component
						if ext_idx == -1 do end = i
					} else {
						// Extension does not match, so our result is the entire path component
						ext_idx = -1
						end = first_non_slash_end
					}
				}
			}
		}
		if start == end do end = first_non_slash_end
		else if end == -1 do end = len(path)
		return path[min(start, max(end, 0)):max(end, 0)]
	}

	for i := len(path) - 1; i >= first; i -= 1 {
		if is_separator(at(path, i)) {
			if !matched_slash {
				start = i + 1
				break
			}
		} else if end == -1 {
			// We saw the first non-path separator, mark this as the end of our path component
			matched_slash = false
			end = i + 1
		}
	}
	return "" if end == -1 else path[start:end]
}

@(private = "file")
drive_prefix_length :: proc(path: string) -> int {
	return 2 if len(path) >= 2 && is_windows_device_root(at(path, 0)) && path[1] == ':' else 0
}

win32_basename :: proc(path: string, suffix := "") -> string {
	// Check for a drive letter prefix so as not to mistake the following path separator as an extra separator at the
	// end of the path that can be disregarded
	return basename_of(path, suffix, drive_prefix_length(path), is_path_separator_code)
}

@(private = "file")
extname_of :: proc(path: string, first: int, is_separator: proc(code: int) -> bool) -> string {
	start_dot := -1
	start_part := first
	end := -1
	matched_slash := true
	// Track the state of characters (if any) we see before our first dot and after any path separator we find
	pre_dot_state := 0
	for i := len(path) - 1; i >= first; i -= 1 {
		code := at(path, i)
		if is_separator(code) {
			// If we reached a path separator that was not part of a set of path separators at the end, stop now
			if !matched_slash {
				start_part = i + 1
				break
			}
			continue
		}
		if end == -1 {
			// We saw the first non-path separator, mark this as the end of our extension
			matched_slash = false
			end = i + 1
		}
		if code == '.' {
			// If this is our first dot, mark it as the start of our extension
			if start_dot == -1 do start_dot = i
			else if pre_dot_state != 1 do pre_dot_state = 1
		} else if start_dot != -1 {
			// We saw a non-dot and non-path separator before our dot, so we should have a good chance at having a
			// non-empty extension
			pre_dot_state = -1
		}
	}
	if start_dot == -1 ||
	   end == -1 ||
	   // We saw a non-dot character immediately before the dot
	   pre_dot_state == 0 ||
	   // The (right-most) trimmed path component is exactly '..'
	   (pre_dot_state == 1 && start_dot == end - 1 && start_dot == start_part + 1) {
		return ""
	}
	return path[start_dot:end]
}

win32_extname :: proc(path: string) -> string {
	return extname_of(path, drive_prefix_length(path), is_path_separator_code)
}

WIN32_SEP :: "\\"

//#endregion

//#region posix

posix_resolve :: proc(path_segments: ..string, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	temp := context.temp_allocator
	resolved_path := ""
	resolved_absolute := false
	for i := len(path_segments) - 1; i >= 0 && !resolved_absolute; i -= 1 {
		path := path_segments[i]
		if len(path) == 0 do continue // Skip empty entries
		resolved_path = concat(path, "/", resolved_path, allocator = temp)
		resolved_absolute = path[0] == '/'
	}
	if !resolved_absolute {
		cwd := process_cwd()
		when ODIN_OS == .Windows {
			// Converts Windows' backslash path separators to POSIX forward slashes and truncates any drive indicator
			cwd = text_replace_byte(cwd, '\\', '/', temp)
			cwd = cwd[max(strings.index_byte(cwd, '/'), 0):]
		}
		resolved_path = concat(cwd, "/", resolved_path, allocator = temp)
		resolved_absolute = at(cwd, 0) == '/'
	}
	// At this point the path should be resolved to a full absolute path, but handle relative paths to be safe
	resolved_path = normalize_string(resolved_path, !resolved_absolute, '/', is_posix_path_separator)
	if resolved_absolute do return concat("/", resolved_path, allocator = allocator)
	return strings.clone(resolved_path if len(resolved_path) > 0 else ".", allocator)
}

posix_normalize :: proc(path: string, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	if len(path) == 0 do return strings.clone(".", allocator)
	is_absolute := path[0] == '/'
	trailing_separator := path[len(path) - 1] == '/'
	normalized := normalize_string(path, !is_absolute, '/', is_posix_path_separator)
	if len(normalized) == 0 {
		if is_absolute do return strings.clone("/", allocator)
		return strings.clone("./" if trailing_separator else ".", allocator)
	}
	return concat("/" if is_absolute else "", normalized, "/" if trailing_separator else "", allocator = allocator)
}

posix_is_absolute :: proc(path: string) -> bool {return len(path) > 0 && path[0] == '/'}

posix_join :: proc(paths: ..string, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	joined, _ := join_non_empty(paths, "/")
	return posix_normalize(joined, allocator) // "." for an empty path
}

posix_relative :: proc(from, to: string, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	if from == to do return strings.clone("", allocator)
	from_abs := posix_resolve(from, allocator = context.temp_allocator)
	to_abs := posix_resolve(to, allocator = context.temp_allocator)
	if from_abs == to_abs do return strings.clone("", allocator)

	START :: 1 // Trim leading forward slashes
	from_len, to_len := len(from_abs) - START, len(to_abs) - START
	// Compare paths to find the longest common path from root
	length := min(from_len, to_len)
	last_common_sep := -1
	i := 0
	for ; i < length; i += 1 {
		from_code := from_abs[START + i]
		if from_code != to_abs[START + i] do break
		if from_code == '/' do last_common_sep = i
	}
	if i == length {
		if to_len > length {
			// We get here if `from` is the exact base path for `to`, e.g. from='/foo/bar'; to='/foo/bar/baz'
			if to_abs[START + i] == '/' do return strings.clone(to_abs[START + i + 1:], allocator)
			// We get here if `from` is the root, e.g. from='/'; to='/foo'
			if i == 0 do return strings.clone(to_abs[START + i:], allocator)
		} else if from_len > length {
			if from_abs[START + i] == '/' {
				// We get here if `to` is the exact base path for `from`, e.g. from='/foo/bar/baz'; to='/foo/bar'
				last_common_sep = i
			} else if i == 0 {
				// We get here if `to` is the root, e.g. from='/foo/bar'; to='/'
				last_common_sep = 0
			}
		}
	}

	out := make([dynamic]u8, 0, len(to_abs), context.temp_allocator)
	// Generate the relative path based on the path difference between `to` and `from`.
	for k := START + last_common_sep + 1; k <= len(from_abs); k += 1 {
		if k == len(from_abs) || from_abs[k] == '/' do append(&out, ".." if len(out) == 0 else "/..")
	}
	// Lastly, append the rest of the destination (`to`) path that comes after the common path parts.
	return concat(string(out[:]), to_abs[START + last_common_sep:], allocator = allocator)
}

posix_dirname :: proc(path: string) -> string {
	if len(path) == 0 do return "."
	has_root := path[0] == '/'
	end := -1
	matched_slash := true
	for i := len(path) - 1; i >= 1; i -= 1 {
		if path[i] == '/' {
			if !matched_slash {
				end = i
				break
			}
		} else {
			// We saw the first non-path separator
			matched_slash = false
		}
	}
	if end == -1 do return "/" if has_root else "."
	if has_root && end == 1 do return "//"
	return path[:end]
}

posix_basename :: proc(path: string, suffix := "") -> string {
	return basename_of(path, suffix, 0, is_posix_path_separator)
}

posix_extname :: proc(path: string) -> string {return extname_of(path, 0, is_posix_path_separator)}

POSIX_SEP :: "/"

//#endregion

when ODIN_OS == .Windows {
	// Paths of the file system use "/" in the whole editor, on Windows too (docs/PLATFORMS.md); the Windows files convert. These follow
	// the Windows rules for drives and shares, take both separators and give "/".
	@(private = "file")
	with_slashes :: proc(owned: string) -> string {
		bytes := transmute([]u8)owned
		for &c in bytes do if c == '\\' do c = '/'
		// One spelling for a drive, so that equal paths are equal strings
		if len(bytes) >= 2 && bytes[1] == ':' && bytes[0] >= 'A' && bytes[0] <= 'Z' do bytes[0] |= 0x20
		return owned
	}
	path_normalize :: proc(path: string, allocator := context.allocator) -> string {return with_slashes(win32_normalize(path, allocator))}
	path_join :: proc(paths: ..string, allocator := context.allocator) -> string {return with_slashes(win32_join(..paths, allocator = allocator))}
	path_resolve :: proc(path_segments: ..string, allocator := context.allocator) -> string {return with_slashes(win32_resolve(..path_segments, allocator = allocator))}
	path_relative :: proc(from, to: string, allocator := context.allocator) -> string {return with_slashes(win32_relative(from, to, allocator))}
	path_is_absolute :: win32_is_absolute
	path_dirname :: win32_dirname
	path_basename :: win32_basename
	path_extname :: win32_extname
	PATH_SEP :: POSIX_SEP
} else {
	path_normalize :: posix_normalize
	path_is_absolute :: posix_is_absolute
	path_join :: posix_join
	path_resolve :: posix_resolve
	path_relative :: posix_relative
	path_dirname :: posix_dirname
	path_basename :: posix_basename
	path_extname :: posix_extname
	PATH_SEP :: POSIX_SEP
}
