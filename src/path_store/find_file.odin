// Ported from pierrecomputer/pierre/packages/path-store-wat/lib/findFile.ts (Apache-2.0)
package path_store

import "core:strings"
import "core:time"
import "hc:base"

@(private = "file")
Match :: enum u8 {
	Unknown,
	No,
	Yes,
}

@(private = "file")
Search_Frame :: struct {
	dir, index: i32,
	prefix:     int, // length of File_Search.prefix for this directory
	matched:    bool, // the directory path contains the query, so every file matches
	eligible:   bool, // a file name can complete a match
}

// Finds the first file in tree order whose path contains the query, ignoring case. Runs in slices, so that a huge tree does
// not block a frame. An edit between two slices makes the search start over.
File_Search :: struct {
	store:        ^Path_Store,
	query:        string, // lower-cased
	parent_part:  string, // up to and including the last '/'
	tail:         string, // the rest
	folder:       string, // last whole directory name in the query
	frames:       [dynamic]Search_Frame,
	prefix:       [dynamic]u8,
	matches:      []Match, // of file names, by segment id
	branches:     []bool, // directories (by record) on the way to `folder`; nil until the first slice has ended
	revision:     u64,
}

// Owned by the caller: file_search_destroy, before the store is destroyed.
file_search_create :: proc(s: ^Path_Store, query: string, allocator := context.allocator) -> ^File_Search {
	f := new(File_Search, allocator)
	f.store = s
	f.query = base.text_to_lower_case(query, allocator)
	slash := strings.last_index_byte(f.query, '/')
	f.parent_part = f.query[:slash + 1]
	f.tail = f.query[slash + 1:]
	if slash > 0 {
		if previous := strings.last_index_byte(f.query[:slash], '/'); previous >= 0 do f.folder = f.query[previous + 1:slash]
	}
	f.frames.allocator = allocator
	f.prefix.allocator = allocator
	search_restart(f)
	return f
}

file_search_destroy :: proc(f: ^File_Search) {
	allocator := f.frames.allocator
	delete(f.query, allocator)
	delete(f.frames)
	delete(f.prefix)
	delete(f.matches, allocator)
	delete(f.branches, allocator)
	free(f, allocator)
}

@(private = "file")
search_restart :: proc(f: ^File_Search) {
	allocator := f.frames.allocator
	delete(f.matches, allocator)
	delete(f.branches, allocator)
	f.branches = nil
	f.matches = make([]Match, len(f.store.segments.items), allocator)
	clear(&f.frames)
	append(&f.frames, Search_Frame{eligible = len(f.parent_part) == 0})
	f.revision = f.store.revision
}

// Searches for about `budget`. When done, `path` is the match (allocated) and `found` tells whether there is one.
file_search_step :: proc(f: ^File_Search, budget := 3 * time.Millisecond, allocator := context.allocator) -> (path: string, found, done: bool) {
	s := f.store
	started := time.tick_now()
	if f.revision != s.revision do search_restart(f)
	by_name := len(f.parent_part) == 0
	scratch: [dynamic]u8
	scratch.allocator = f.frames.allocator
	defer delete(scratch)
	for steps := 1; len(f.frames) > 0; steps += 1 {
		if steps % 512 == 0 && time.tick_since(started) >= budget {
			// Early matches stay cheap: prune only after a whole slice.
			if f.branches == nil && len(f.folder) > 0 do mark_branches(f)
			return
		}
		frame := &f.frames[len(f.frames) - 1]
		children := children_of(s, frame.dir)
		if int(frame.index) >= len(children) {
			pop(&f.frames)
			continue
		}
		id := children[frame.index]
		frame.index += 1
		name := s.nodes[id].name
		if dir := s.nodes[id].dir; dir >= 0 {
			if !frame.matched && !frame.eligible && f.branches != nil && !f.branches[dir] do continue
			// Without a '/' in the query only single names count.
			resize(&f.prefix, 0 if by_name else frame.prefix)
			append_lower(&f.prefix, s, name)
			append(&f.prefix, '/')
			prefix := string(f.prefix[:])
			append(&f.frames, Search_Frame {
				dir = dir,
				prefix = len(prefix),
				matched = frame.matched || strings.contains(prefix, f.query),
				eligible = by_name || strings.has_suffix(prefix, f.parent_part),
			})
			continue
		}
		if !frame.matched {
			if !frame.eligible do continue
			if f.matches[name] == .Unknown {
				clear(&scratch)
				append_lower(&scratch, s, name)
				text := string(scratch[:])
				ok := strings.contains(text, f.tail) if by_name else strings.has_prefix(text, f.tail)
				f.matches[name] = .Yes if ok else .No
			}
			if f.matches[name] == .No do continue
		}
		clear(&f.frames)
		return node_path(s, id, allocator), true, true
	}
	return "", false, true
}

// Runs a search to its end. `path` is allocated.
path_store_find_first_file :: proc(s: ^Path_Store, query: string, allocator := context.allocator) -> (path: string, found: bool) {
	f := file_search_create(s, query, allocator)
	defer file_search_destroy(f)
	for {
		done: bool
		path, found, done = file_search_step(f, allocator = allocator)
		if done do return
	}
}

@(private = "file")
append_lower :: proc(buf: ^[dynamic]u8, s: ^Path_Store, name: i32) {
	for c in transmute([]u8)segment_lower(&s.segments, name) do append(buf, c + 32 if c >= 'A' && c <= 'Z' else c)
}

// A query with two or more '/' contains a whole directory name. Only branches that lead to that name can match.
@(private = "file")
mark_branches :: proc(f: ^File_Search) {
	s := f.store
	f.branches = make([]bool, len(s.dirs), f.frames.allocator)
	f.branches[0] = true
	for i in 1 ..< len(s.dirs) {
		id := s.dirs[i].node
		if has_flag(s, id, .Removed) do continue
		name := segment_lower(&s.segments, s.nodes[id].name)
		if len(name) != len(f.folder) || !base.equals_ignore_case(name, f.folder) do continue
		for current := id; !f.branches[s.nodes[current].dir]; current = s.nodes[current].parent do f.branches[s.nodes[current].dir] = true
	}
}
