// Ported from pierrecomputer/pierre/packages/path-store-wat/src/lookup.wat (Apache-2.0)
package path_store

import "core:strings"

@(private = "file")
child_hash :: #force_inline proc(parent: Node_Id, name: i32) -> u32 {
	h := (u32(parent) ~ u32(name) * 0x9e3779b1) * 0x85ebca6b
	return h ~ h >> 15
}

@(private = "file")
is_child :: #force_inline proc(s: ^Path_Store, id, parent: Node_Id, name: i32) -> bool {
	return s.nodes[id].parent == parent && s.nodes[id].name == name
}

// Presorted input can contain a file and a directory with the same name. Both keep their row, but only the last one can be
// looked up, and removing it does not bring the first one back.
@(private = "file")
child_table_insert_raw :: proc(s: ^Path_Store, id: Node_Id) #no_bounds_check {
	parent, name := s.nodes[id].parent, s.nodes[id].name
	mask := u32(len(s.child_table) - 1)
	slot := child_hash(parent, name) & mask
	for s.child_table[slot] > 0 {
		other := s.child_table[slot] - 1
		if is_child(s, other, parent, name) {
			s.nodes[other].flags += {.Shadowed}
			break
		}
		slot = (slot + 1) & mask
	}
	s.child_table[slot] = id + 1
}

@(private = "file")
child_table_rebuild :: proc(s: ^Path_Store) {
	s.lookup_budget = -1 // edits can change the order, so stop scanning the child lists
	size := 256
	for size < (s.active_count + 64) * 2 do size *= 2
	delete(s.child_table, s.allocator)
	s.child_table = make([]i32, size, s.allocator)
	s.child_used = 0
	for id in 1 ..< len(s.nodes) do if s.nodes[id].flags & {.Removed, .Shadowed} == {} {
		child_table_insert_raw(s, Node_Id(id))
		s.child_used += 1
	}
}

// Child of `parent` with this name (a segment id), or NO_NODE.
@(private)
find_child :: proc(s: ^Path_Store, parent: Node_Id, name: i32) -> Node_Id #no_bounds_check {
	if s.child_table == nil do child_table_rebuild(s)
	mask := u32(len(s.child_table) - 1)
	slot := child_hash(parent, name) & mask
	for s.child_table[slot] != 0 {
		id := s.child_table[slot] - 1
		if id >= 0 && is_child(s, id, parent, name) && !has_flag(s, id, .Removed) do return id
		slot = (slot + 1) & mask
	}
	return NO_NODE
}

// Registers a node that is already linked to its parent.
@(private)
child_table_insert :: proc(s: ^Path_Store, id: Node_Id) {
	if s.child_table == nil do return
	if (s.child_used + 1) * 2 >= len(s.child_table) {
		child_table_rebuild(s)
		return
	}
	child_table_insert_raw(s, id)
	s.child_used += 1
}

// The node's parent and name must still be current.
@(private)
child_table_remove :: proc(s: ^Path_Store, id: Node_Id) #no_bounds_check {
	// Build the table before unlinking, so that shadowed names stay hidden.
	if s.child_table == nil do child_table_rebuild(s)
	mask := u32(len(s.child_table) - 1)
	slot := child_hash(s.nodes[id].parent, s.nodes[id].name) & mask
	for s.child_table[slot] != 0 {
		if s.child_table[slot] == id + 1 {
			s.child_table[slot] = -1
			return
		}
		slot = (slot + 1) & mask
	}
}

// find_child for reads. A tree that is never edited does not need the table: scan the child list for the last sibling with
// this name, remember it, and build the table only after as many steps as there are nodes.
@(private = "file")
lookup_child :: proc(s: ^Path_Store, parent: Node_Id, name: i32) -> Node_Id {
	if s.lookup_budget < 0 do return find_child(s, parent, name)
	dir := s.nodes[parent].dir
	if dir < 0 do return NO_NODE
	recent := &s.recent[child_hash(parent, name) % len(s.recent)]
	if recent^ != 0 && is_child(s, recent^, parent, name) do return recent^
	children := children_of(s, dir)
	if len(children) > s.lookup_budget do return find_child(s, parent, name)
	#reverse for id, i in children do if s.nodes[id].name == name {
		s.lookup_budget -= len(children) - i
		recent^ = id
		return id
	}
	s.lookup_budget -= len(children)
	return NO_NODE
}

// Node of a canonical path, or NO_NODE. A trailing '/' demands a directory. "" is the root.
@(private)
lookup_path :: proc(s: ^Path_Store, path: string, directory_only := false) -> Node_Id {
	if len(path) == 0 do return ROOT_ID
	rest := strings.trim_suffix(path, "/")
	require_dir := directory_only || len(rest) < len(path)
	current := ROOT_ID
	for {
		end := strings.index_byte(rest, '/')
		name := segment_find(&s.segments, rest if end < 0 else rest[:end])
		if name < 0 do return NO_NODE
		current = lookup_child(s, current, name)
		if current == NO_NODE do return NO_NODE
		if end < 0 do break
		rest = rest[end + 1:]
	}
	return NO_NODE if require_dir && !is_dir(s, current) else current
}

// Bytes of the path from below `above` to `id`, with a trailing '/' for directories.
@(private)
path_length :: proc(s: ^Path_Store, id: Node_Id, above := ROOT_ID) -> (n: int) {
	for current := id; current != above; current = s.nodes[current].parent do n += len(name_of(s, current)) + 1
	if n > 0 && !is_dir(s, id) do n -= 1
	return
}

// Fills `buf`, which has exactly path_length bytes.
@(private)
write_path :: proc(s: ^Path_Store, id: Node_Id, buf: []u8, above := ROOT_ID) {
	end := len(buf)
	for current := id; current != above; current = s.nodes[current].parent {
		if current != id || is_dir(s, id) {
			end -= 1
			buf[end] = '/'
		}
		name := name_of(s, current)
		end -= len(name)
		copy(buf[end:], name)
	}
}

// Canonical path of a node, "" for the root. Allocated.
@(private)
node_path :: proc(s: ^Path_Store, id: Node_Id, allocator := context.allocator) -> string {
	buf := make([]u8, path_length(s, id), allocator)
	write_path(s, id, buf)
	return string(buf)
}

// Collects paths into one text block. The strings are cut out at the end, when the text no longer moves.
@(private)
Path_Writer :: struct {
	text: [dynamic]u8,
	ends: [dynamic]int,
}

@(private)
path_writer_init :: proc(capacity: int, allocator := context.allocator) -> (w: Path_Writer) {
	w.text.allocator = allocator
	w.ends = make([dynamic]int, 0, capacity, allocator)
	return
}

@(private)
path_writer_add :: proc(w: ^Path_Writer, s: ^Path_Store, id: Node_Id) {
	start := len(w.text)
	extend(&w.text, path_length(s, id))
	write_path(s, id, w.text[start:])
	append(&w.ends, len(w.text))
}

@(private)
path_writer_finish :: proc(w: ^Path_Writer) -> (list: Path_List) {
	list.text = w.text[:]
	list.paths = make([]string, len(w.ends), w.text.allocator)
	start := 0
	for end, i in w.ends {
		list.paths[i] = string(list.text[start:end])
		start = end
	}
	delete(w.ends)
	return
}

path_list_destroy :: proc(list: Path_List, allocator := context.allocator) {
	delete(list.paths, allocator)
	delete(list.text, allocator)
}

// Adds the canonical entries under `id` in tree order: all files and the explicit empty directories.
@(private)
write_listing :: proc(s: ^Path_Store, id: Node_Id, w: ^Path_Writer) {
	if !is_live(s, id) do return
	if !is_dir(s, id) || child_count_of(s, id) == 0 {
		if id != ROOT_ID && (!is_dir(s, id) || has_flag(s, id, .Explicit)) do path_writer_add(w, s, id)
		return
	}
	prefix := make([dynamic]u8, path_length(s, id), s.allocator)
	defer delete(prefix)
	write_path(s, id, prefix[:])
	clear(&s.frames)
	append(&s.frames, Frame{dir = s.nodes[id].dir, owner = i32(len(prefix))})
	for len(s.frames) > 0 {
		frame := &s.frames[len(s.frames) - 1]
		children := children_of(s, frame.dir)
		if int(frame.pos) >= len(children) {
			pop(&s.frames)
			continue
		}
		child := children[frame.pos]
		frame.pos += 1
		resize(&prefix, int(frame.owner))
		if is_dir(s, child) && child_count_of(s, child) > 0 {
			append(&prefix, name_of(s, child))
			append(&prefix, '/')
			append(&s.frames, Frame{dir = s.nodes[child].dir, owner = i32(len(prefix))})
			continue
		}
		if is_dir(s, child) && !has_flag(s, child, .Explicit) do continue
		append(&w.text, ..prefix[:])
		append(&w.text, name_of(s, child))
		if is_dir(s, child) do append(&w.text, '/')
		append(&w.ends, len(w.text))
	}
}
