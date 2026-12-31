#+build darwin, linux
// Written for Hypercode: upstream does not look at where symbolic links lead
package editor_lsp

import "base:runtime"
import "core:strings"
import "core:sys/posix"

// Where a path really leads: symbolic links in the part of it that exists are resolved, the rest is kept. ok is false for a link
// that leads nowhere or cannot be followed. Blocks; any thread. `path` is absolute and normalized.
@(private)
resolve_real_path :: proc(path: string, allocator: runtime.Allocator) -> (resolved: string, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator.data == context.temp_allocator.data)
	existing := path
	for {
		c_path := strings.clone_to_cstring(existing, context.temp_allocator)
		buffer: [posix.PATH_MAX]byte
		if found := posix.realpath(c_path, raw_data(buffer[:])); found != nil {
			rest := path[len(existing):]
			start := string(cstring(raw_data(buffer[:])))
			if start == "/" && strings.has_prefix(rest, "/") do start = ""
			return strings.concatenate({start, rest}, allocator), true
		}
		stat: posix.stat_t
		if posix.lstat(c_path, &stat) == .OK do return "", false
		if posix.errno() != .ENOENT do return "", false
		slash := strings.last_index_byte(existing, '/')
		if slash < 0 || existing == "/" do return "", false
		existing = existing[:slash] if slash > 0 else "/"
		if existing == "/" do return strings.clone(path, allocator), true
	}
}
