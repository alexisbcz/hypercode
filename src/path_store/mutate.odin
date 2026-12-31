// Ported from pierrecomputer/pierre/packages/path-store-wat/src/mutate.wat and lib/store.ts (Apache-2.0)
package path_store

import "base:runtime"
import "core:slice"
import "core:strings"
import "hc:base"

@(private = "file")
compare_nodes_with_sort :: proc(s: ^Path_Store, a, b: Node_Id) -> int {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	entry :: proc(s: ^Path_Store, id: Node_Id) -> Compare_Entry {
		return compare_entry_create(node_path(s, id, context.temp_allocator), context.temp_allocator)
	}
	left, right := entry(s, a), entry(s, b)
	return s.sort.call(s.sort.data, &left, &right)
}

// Root priority comes before the custom sort or the default order.
@(private)
compare_siblings :: proc(s: ^Path_Store, a, b: Node_Id) -> int {
	if s.unlisted_rank > 0 && s.nodes[a].parent == ROOT_ID {
		if r := compare_root_priority(s, a, b); r != 0 do return r
	}
	if s.sort.call != nil do return compare_nodes_with_sort(s, a, b)
	if a_dir := is_dir(s, a); a_dir != is_dir(s, b) do return -1 if a_dir else 1
	x, y := s.nodes[a].name, s.nodes[b].name
	if x != y {
		if r := compare_natural(segment_lower(&s.segments, x), segment_lower(&s.segments, y)); r != 0 do return r
		return -1 if base.text_less(name_of(s, a), name_of(s, b)) else 1
	}
	return -1 if a < b else 1
}

// Where `child` belongs in the first `high` children.
@(private = "file")
find_insert_index :: proc(s: ^Path_Store, dir: i32, child: Node_Id, high: int) -> int {
	children := children_of(s, dir)
	low, high := 0, high
	// Appending is the common case. A custom sort may be expensive or inconsistent, so it gets the plain search.
	if high > 0 && s.sort.call == nil && compare_siblings(s, child, children[high - 1]) >= 0 do return high
	for low < high {
		mid := (low + high) / 2
		if compare_siblings(s, child, children[mid]) < 0 do high = mid
		else do low = mid + 1
	}
	return low
}

@(private = "file")
child_list_reserve :: proc(s: ^Path_Store, dir: i32, min_count: i32) {
	capacity := s.dirs[dir].child_cap
	if capacity >= min_count do return
	capacity = max(capacity * 2, min_count, 4)
	at := pool_alloc(s, capacity)
	copy(s.pool[at:], children_of(s, dir))
	s.dirs[dir].child_base = at
	s.dirs[dir].child_cap = capacity
	s.dirs[dir].chunk = -1 // its size follows the capacity
}

// Appending touches only the last chunk, unless the list moved or just became wide.
@(private = "file")
append_chunk :: proc(s: ^Path_Store, dir, pos, visible: i32) {
	if pos < CHUNK_THRESHOLD - 1 do return
	chunk := s.dirs[dir].chunk
	if chunk < 0 {
		rebuild_chunks(s, dir)
		return
	}
	sum := &s.pool[chunk + pos >> CHUNK_SHIFT]
	// The slot of a new chunk may hold an old sum after a removal.
	sum^ = visible if pos % CHUNK_SIZE == 0 else sum^ + visible
}

// Repairs positions and sums after an insertion, removal or merge at `from`.
@(private = "file")
reindex_children :: proc(s: ^Path_Store, dir: i32, from: int) {
	s.nodes[s.dirs[dir].node].flags -= {.Pending_Order}
	children := children_of(s, dir)
	for i in from ..< len(children) do s.nodes[children[i]].pos = i32(i)
	rebuild_chunks(s, dir)
}

@(private = "file")
insert_child_ref :: proc(s: ^Path_Store, parent, child: Node_Id) {
	dir := s.nodes[parent].dir
	child_table_insert(s, child)
	apply_aggregate_delta(s, dir, child, s.nodes[child].subtree, s.nodes[child].visible, false)
	n := s.dirs[dir].child_count
	index := n
	if !has_flag(s, parent, .Pending_Order) {
		index = i32(find_insert_index(s, dir, child, int(n)))
		if index < n && n >= CHUNK_THRESHOLD && s.collect_pending {
			// During a run of adds: append now, sort once at the end.
			append(&s.pending, Pending_Order{dir, n})
			s.nodes[parent].flags += {.Pending_Order}
			index = n
		}
	}
	child_list_reserve(s, dir, n + 1)
	s.dirs[dir].child_count = n + 1
	children := children_of(s, dir)
	copy(children[index + 1:], children[index:n])
	children[index] = child
	if index == n {
		s.nodes[child].pos = n
		append_chunk(s, dir, n, s.nodes[child].visible)
	} else do reindex_children(s, dir, int(index))
}

// The child's parent and name must still be current.
@(private = "file")
remove_child_ref :: proc(s: ^Path_Store, parent, child: Node_Id) {
	dir := s.nodes[parent].dir
	pos := int(s.nodes[child].pos)
	child_table_remove(s, child)
	apply_aggregate_delta(s, dir, child, -s.nodes[child].subtree, -s.nodes[child].visible, false)
	children := children_of(s, dir)
	copy(children[pos:], children[pos + 1:])
	s.dirs[dir].child_count -= 1
	reindex_children(s, dir, pos)
}

// Sorts the appended ids of each directory and merges them into the sorted part from the back, so that each block moves once.
@(private)
flush_child_order :: proc(s: ^Path_Store) {
	for entry in s.pending {
		children := children_of(s, entry.dir)
		clear(&s.ids)
		append(&s.ids, ..children[entry.sorted_count:])
		context.user_ptr = s
		slice.stable_sort_by(s.ids[:], proc(a, b: Node_Id) -> bool {
			return compare_siblings(cast(^Path_Store)context.user_ptr, a, b) < 0
		})
		end := int(entry.sorted_count)
		#reverse for child, i in s.ids {
			position := find_insert_index(s, entry.dir, child, end)
			copy(children[position + i + 1:], children[position:end])
			children[position + i] = child
			end = position
		}
		reindex_children(s, entry.dir, end)
	}
	clear(&s.pending)
}

@(private = "file")
create_node :: proc(s: ^Path_Store, parent: Node_Id, name: i32, flags: Node_Flags) -> Node_Id {
	id := push_node(s, parent, name, s.nodes[parent].depth + 1, flags)
	// A new directory is empty, so its own count does not depend on expansion.
	insert_child_ref(s, parent, id)
	append(&s.ids, id)
	return id
}

// Resolves or creates the directories of a path that ends in '/' (or is empty). Created ids are left in s.ids. A component
// that is a file is returned as `collision`; nothing has been created then, because new directories are empty.
@(private)
ensure_dir_chain :: proc(s: ^Path_Store, path: string) -> (id, collision: Node_Id) {
	clear(&s.ids)
	rest := path
	for len(rest) > 0 {
		end := strings.index_byte(rest, '/')
		name := segment_intern(&s.segments, rest[:end])
		child := find_child(s, id, name)
		if child == NO_NODE do child = create_node(s, id, name, {.Dir})
		else if !is_dir(s, child) do return NO_NODE, child
		id = child
		rest = rest[end + 1:]
	}
	return id, NO_NODE
}

// The part of the chain above that exists already.
@(private)
deepest_existing_dir :: proc(s: ^Path_Store, path: string) -> (id: Node_Id) {
	rest := path
	for len(rest) > 0 {
		end := strings.index_byte(rest, '/')
		name := segment_find(&s.segments, rest[:end])
		if name < 0 do return
		child := find_child(s, id, name)
		if child == NO_NODE || !is_dir(s, child) do return
		id = child
		rest = rest[end + 1:]
	}
	return
}

// NO_NODE when the name exists. Adds the id to s.ids.
@(private)
create_file :: proc(s: ^Path_Store, parent: Node_Id, name: string) -> Node_Id {
	segment := segment_intern(&s.segments, name)
	if find_child(s, parent, segment) != NO_NODE do return NO_NODE
	return create_node(s, parent, segment, {})
}

@(private = "file")
promote_empty_ancestors :: proc(s: ^Path_Store, id: Node_Id) {
	for id := id; id != ROOT_ID && child_count_of(s, id) == 0; id = s.nodes[id].parent {
		s.nodes[id].flags += {.Explicit}
	}
}

// Removes a node with its subtree. The removed ids are left in s.ids, children before parents.
@(private)
remove_node :: proc(s: ^Path_Store, id: Node_Id) {
	parent := s.nodes[id].parent
	remove_child_ref(s, parent, id)

	clear(&s.ids)
	clear(&s.frames)
	remove_one :: proc(s: ^Path_Store, id: Node_Id) {
		s.nodes[id].flags = s.nodes[id].flags - {.Override, .Expanded} + {.Removed}
		s.active_count -= 1
		append(&s.ids, id)
	}
	if !is_dir(s, id) do remove_one(s, id)
	else do append(&s.frames, Frame{dir = s.nodes[id].dir, owner = id})
	for len(s.frames) > 0 {
		frame := &s.frames[len(s.frames) - 1]
		children := children_of(s, frame.dir)
		if int(frame.pos) >= len(children) {
			remove_one(s, frame.owner)
			pop(&s.frames)
			continue
		}
		child := children[frame.pos]
		frame.pos += 1
		if is_dir(s, child) do append(&s.frames, Frame{dir = s.nodes[child].dir, owner = child})
		else do remove_one(s, child)
	}

	promote_empty_ancestors(s, parent)
	recompute_upward(s, parent)
}

@(private)
is_ancestor :: proc(s: ^Path_Store, ancestor, id: Node_Id) -> bool {
	for id := id; ; id = s.nodes[id].parent {
		if id == ancestor do return true
		if id == ROOT_ID do return false
	}
}

// Visits the subtree of `id` and calls `leave` for each directory after its children and for each file.
@(private)
walk_postorder :: proc(s: ^Path_Store, id: Node_Id, enter, leave: proc(s: ^Path_Store, id: Node_Id)) {
	enter(s, id)
	clear(&s.frames)
	if is_dir(s, id) do append(&s.frames, Frame{dir = s.nodes[id].dir, owner = id})
	else do leave(s, id)
	for len(s.frames) > 0 {
		frame := &s.frames[len(s.frames) - 1]
		children := children_of(s, frame.dir)
		if int(frame.pos) >= len(children) {
			owner := frame.owner
			pop(&s.frames)
			leave(s, owner)
			continue
		}
		child := children[frame.pos]
		frame.pos += 1
		enter(s, child)
		if is_dir(s, child) do append(&s.frames, Frame{dir = s.nodes[child].dir, owner = child})
		else do leave(s, child)
	}
}

// Changes parent and name, and returns the previous parent.
@(private)
move_node :: proc(s: ^Path_Store, source, target_parent: Node_Id, target_name: i32) -> Node_Id {
	previous_parent := s.nodes[source].parent
	remove_child_ref(s, previous_parent, source)
	s.nodes[source].parent = target_parent
	s.nodes[source].name = target_name
	if s.nodes[source].depth != s.nodes[target_parent].depth + 1 {
		// Under a depth limit a move also changes expansion, so recount bottom-up before linking the subtree.
		walk_postorder(s, source, proc(s: ^Path_Store, id: Node_Id) {
			s.nodes[id].depth = s.nodes[s.nodes[id].parent].depth + 1
		}, proc(s: ^Path_Store, id: Node_Id) {
			if s.default_expansion == 0 || s.default_expansion == max(i32) || !is_dir(s, id) do return
			rebuild_aggregates(s, s.nodes[id].dir)
			recompute_node_counts(s, id)
		})
	}
	insert_child_ref(s, target_parent, source)
	promote_empty_ancestors(s, previous_parent)
	recompute_upward(s, previous_parent)
	if target_parent != previous_parent do recompute_upward(s, target_parent)
	return previous_parent
}

// What the nearest collapsed ancestor's row shows. Two equal signatures mean that an edit below it changed no visible row.
@(private)
Projection_Signature :: struct {
	collapsed:    Node_Id, // NO_NODE = every ancestor is open
	terminal:     Node_Id,
	has_children: bool,
	hash:         u32, // ids and names of the row's directories
}

@(private)
projection_signature :: proc(s: ^Path_Store, id: Node_Id) -> Projection_Signature {
	collapsed := id
	for is_dir(s, collapsed) && collapsed != ROOT_ID && is_expanded(s, collapsed) do collapsed = s.nodes[collapsed].parent
	if !is_dir(s, collapsed) || collapsed == ROOT_ID do return {collapsed = NO_NODE}
	hash: u32
	terminal := collapsed
	for {
		hash = (hash * 31 + u32(terminal)) * 31 + u32(s.nodes[terminal].name)
		next := flattened_child(s, terminal)
		if next == NO_NODE do break
		terminal = next
	}
	return {collapsed, terminal, child_count_of(s, terminal) > 0, hash}
}

@(private)
did_projection_change :: proc(before, after: Projection_Signature) -> bool {
	return before.collapsed == NO_NODE || after.collapsed == NO_NODE || before != after
}
