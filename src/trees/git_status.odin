// Ported from pierrecomputer/pierre/packages/trees/src/model/gitStatus.ts, utils/getGitStatusSignature.ts and utils/gitStatusPresentation.ts (Apache-2.0)
package trees

import "base:runtime"
import "core:strings"
import "hc:base"

GIT_STATUS_LABEL := [Git_Status]string {
	.None      = "",
	.Added     = "A",
	.Deleted   = "D",
	.Ignored   = "",
	.Modified  = "M",
	.Renamed   = "R",
	.Untracked = "U",
}

// Values of the data-item-git-status attribute.
GIT_STATUS_NAME := [Git_Status]string {
	.None      = "",
	.Added     = "added",
	.Deleted   = "deleted",
	.Ignored   = "ignored",
	.Modified  = "modified",
	.Renamed   = "renamed",
	.Untracked = "untracked",
}

@(private = "file")
Path_Status :: struct {
	path:   string, // owned, also the key
	status: Git_Status,
}

@(private = "file")
Path_Count :: struct {
	path:  string, // owned, also the key
	count: int,
}

// Status per path, and the number of changed paths below each directory. The zero value plus an allocator is ready to use.
Git_Status_State :: struct {
	status_by_path:                 base.Js_Map(string, Path_Status),
	change_count_by_directory_path: base.Js_Map(string, Path_Count),
	ignored_directory_count:        int,
	signature:                      string, // of the entries this was made from
	allocator:                      runtime.Allocator,
}

git_status_state_init :: proc(s: ^Git_Status_State, allocator := context.allocator) {
	s.allocator = allocator
	base.js_map_init(&s.status_by_path, allocator)
	base.js_map_init(&s.change_count_by_directory_path, allocator)
}

git_status_state_destroy :: proc(s: ^Git_Status_State) {
	git_status_clear(s)
	base.js_map_destroy(&s.status_by_path)
	base.js_map_destroy(&s.change_count_by_directory_path)
	s^ = {}
}

@(private = "file")
git_status_clear :: proc(s: ^Git_Status_State) {
	cursor: base.Js_Map_Cursor
	for _, entry in base.js_map_next(&s.status_by_path, &cursor) do delete(entry.path, s.allocator)
	cursor = {}
	for _, entry in base.js_map_next(&s.change_count_by_directory_path, &cursor) do delete(entry.path, s.allocator)
	base.js_map_clear(&s.status_by_path)
	base.js_map_clear(&s.change_count_by_directory_path)
	s.ignored_directory_count = 0
	delete(s.signature, s.allocator)
	s.signature = ""
}

// A stable cache key of a list of entries; "0" for an empty one.
get_git_status_signature :: proc(entries: []Git_Status_Entry, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_int(&b, len(entries))
	for entry in entries {
		strings.write_byte(&b, 0)
		strings.write_string(&b, entry.path)
		strings.write_byte(&b, 0)
		strings.write_string(&b, GIT_STATUS_NAME[entry.status])
	}
	return strings.to_string(b)
}

// Replaces all entries. Returns false when nothing changed.
git_status_state_set :: proc(s: ^Git_Status_State, entries: []Git_Status_Entry) -> (changed: bool) {
	if len(entries) == 0 {
		changed = base.js_map_len(&s.status_by_path) > 0
		git_status_clear(s)
		return
	}
	signature := get_git_status_signature(entries, s.allocator)
	if signature == s.signature {
		delete(signature, s.allocator)
		return false
	}
	git_status_clear(s)
	s.signature = signature
	for entry in entries {
		path := canonical_git_path(entry.path) or_continue
		set_git_status_path(s, path, entry.status)
	}
	return true
}

// Returns false when nothing changed.
git_status_state_patch :: proc(s: ^Git_Status_State, patch: Git_Status_Patch) -> (changed: bool) {
	for path in patch.remove {
		canonical := canonical_git_path(path) or_continue
		if remove_git_status_path(s, canonical) do changed = true
	}
	for entry in patch.set {
		canonical := canonical_git_path(entry.path) or_continue
		if set_git_status_path(s, canonical, entry.status) do changed = true
	}
	if changed {
		// Any later full list differs from this one, unless it is made of the same entries in the same order.
		entries := make([dynamic]Git_Status_Entry, 0, base.js_map_len(&s.status_by_path), context.temp_allocator)
		cursor: base.Js_Map_Cursor
		for path, entry in base.js_map_next(&s.status_by_path, &cursor) do append(&entries, Git_Status_Entry{path, entry.status})
		delete(s.signature, s.allocator)
		s.signature = get_git_status_signature(entries[:], s.allocator)
	}
	return
}

git_status_state_get :: proc(s: ^Git_Status_State, path: string) -> Git_Status {
	return base.js_map_get(&s.status_by_path, path).status
}

git_status_state_has_changes_below :: proc(s: ^Git_Status_State, directory: string) -> bool {
	return base.js_map_has(&s.change_count_by_directory_path, directory)
}

// Whether a directory above `path` is ignored.
git_status_state_is_in_ignored_directory :: proc(s: ^Git_Status_State, path: string) -> bool {
	if s.ignored_directory_count == 0 do return false
	rest := path
	for directory in next_ancestor_path(&rest) do if git_status_state_get(s, directory) == .Ignored do return true
	return false
}

@(private = "file")
canonical_git_path :: proc(path: string) -> (canonical: string, ok: bool) {
	normalized, is_directory := normalize_input_path(path) or_return
	return strings.concatenate({normalized, "/"}, context.temp_allocator) if is_directory else normalized, true
}

@(private = "file")
is_change :: proc(status: Git_Status) -> bool {return status != .None && status != .Ignored}

@(private = "file")
remove_git_status_path :: proc(s: ^Git_Status_State, path: string) -> bool {
	entry, ok := base.js_map_delete(&s.status_by_path, path)
	if !ok do return false
	if entry.status == .Ignored {
		if is_directory_path(path) do s.ignored_directory_count -= 1
	} else do change_ancestor_counts(s, path, -1)
	delete(entry.path, s.allocator)
	return true
}

@(private = "file")
set_git_status_path :: proc(s: ^Git_Status_State, path: string, status: Git_Status) -> bool {
	if status == .None do return remove_git_status_path(s, path)
	entry := base.js_map_get_ptr(&s.status_by_path, path)
	previous := entry.status if entry != nil else .None
	if previous == status do return false
	if is_change(previous) != is_change(status) do change_ancestor_counts(s, path, 1 if is_change(status) else -1)
	if is_directory_path(path) {
		s.ignored_directory_count += int(status == .Ignored) - int(previous == .Ignored)
	}
	if entry != nil do entry.status = status
	else {
		owned := strings.clone(path, s.allocator)
		base.js_map_set(&s.status_by_path, owned, Path_Status{owned, status})
	}
	return true
}

@(private = "file")
change_ancestor_counts :: proc(s: ^Git_Status_State, path: string, delta: int) {
	rest := path
	for directory in next_ancestor_path(&rest) {
		entry := base.js_map_get_ptr(&s.change_count_by_directory_path, directory)
		if entry == nil {
			if delta <= 0 do continue
			owned := strings.clone(directory, s.allocator)
			base.js_map_set(&s.change_count_by_directory_path, owned, Path_Count{owned, delta})
			continue
		}
		entry.count += delta
		if entry.count <= 0 {
			removed, _ := base.js_map_delete(&s.change_count_by_directory_path, directory)
			delete(removed.path, s.allocator)
		}
	}
}
