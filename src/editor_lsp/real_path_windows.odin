// Written for Hypercode: upstream does not look at where symbolic links lead
package editor_lsp

import "base:runtime"
import "core:strings"
import "hc:base"

// Where a path really leads: symbolic links and junctions in the part of it that exists are resolved, the rest is kept. ok is false for a
// link that leads nowhere or cannot be followed. Blocks; any thread. `path` is absolute and normalized.
@(private)
resolve_real_path :: proc(path: string, allocator: runtime.Allocator) -> (resolved: string, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator.data == context.temp_allocator.data)
	if !base.win_is_full_path(path) do return "", false
	existing := path
	for {
		if start, error := base.win_real_path(existing); error == 0 {
			rest := path[len(existing):]
			if strings.has_suffix(start, "/") && strings.has_prefix(rest, "/") do rest = rest[1:]
			else if rest != "" && !strings.has_suffix(start, "/") && !strings.has_prefix(rest, "/") do start = strings.concatenate({start, "/"}, context.temp_allocator)
			return strings.concatenate({start, rest}, allocator), true
		}
		_, error := base.win_stat(existing, false)
		if error != base.WIN_FILE_NOT_FOUND && error != base.WIN_PATH_NOT_FOUND do return "", false // 0: a link that leads nowhere
		parent := base.path_dirname(existing)
		if len(parent) >= len(existing) do return "", false
		existing = path[:len(parent)]
	}
}
