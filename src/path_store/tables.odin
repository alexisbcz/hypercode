// Ported from pierrecomputer/pierre/packages/path-store-wat/src/{memory,state}.wat (Apache-2.0)
package path_store

import "base:runtime"
import "hc:base"

@(private)
Node_Flag :: enum u8 {
	Explicit, // the directory itself was listed, so it stays when it is empty
	Root,
	Removed,
	Dir,
	Override, // expansion differs from the default
	Expanded, // the override value
	Pending_Order, // children were appended out of order during a run of adds
	Shadowed, // a later sibling has the same name; only that one can be looked up
}

@(private)
Node_Flags :: bit_set[Node_Flag;u8]

@(private)
Node :: struct {
	parent:  Node_Id,
	name:    i32, // segment id
	depth:   i32,
	flags:   Node_Flags,
	subtree: i32, // nodes in this subtree, itself included
	visible: i32, // rows this subtree contributes while its parent is open
	dir:     i32, // index in Path_Store.dirs, or -1
	pos:     i32, // index in the parent's child list
}

@(private)
Dir :: struct {
	node:          Node_Id,
	child_base:    i32, // offset in Path_Store.pool
	child_count:   i32,
	child_cap:     i32,
	total_subtree: i32, // sums over the children
	total_visible: i32,
	chunk:         i32, // offset in the pool of the visible sums per 32 children, or -1
}

@(private)
CHUNK_SHIFT :: 5
@(private)
CHUNK_SIZE :: 1 << CHUNK_SHIFT
@(private)
CHUNK_THRESHOLD :: 128

// Rows of one visible window, see collect_rows.
@(private)
Row_Record :: struct {
	head, terminal: Node_Id, // they differ when directories are flattened into one row
	depth:          i32,
	pos:            i32,
	set_size:       i32,
	parent_row:     i32, // index of the parent's record, -1 = not in the window
	index:          i32, // visible index; only set by collect_row_context
}

@(private)
Frame :: struct {
	dir, pos, depth: i32,
	owner:           i32, // row index or node id
}

@(private)
Load_Info :: struct {
	active_attempt_id: int, // 0 = none
	error_message:     string, // owned by the store
	next_attempt_id:   int,
	state:             Directory_Load_State,
}

@(private)
Pending_Order :: struct {
	dir:          i32,
	sorted_count: i32,
}

Path_Store :: struct {
	allocator:         runtime.Allocator,
	flatten:           bool,
	sort:              Path_Comparator,
	root_order:        []string,

	using tables:      Tables,
	default_expansion: i32, // directories up to this depth are open by default
	load_info:         base.Js_Map(Node_Id, Load_Info),

	collect_pending:   bool, // see for_each_mutation
	pending:           [dynamic]Pending_Order,

	on_event:          [Event_Type]base.Emitter(^Event),
	on_any_event:      base.Emitter(^Event),
	event_arena:       runtime.Arena,
	event_users:       int, // the arena is reset when this drops to 0
	transactions:      [dynamic]Transaction,
	revision:          u64, // counts edits, for File_Search

	records:           [dynamic]Row_Record, // scratch of collect_rows and row_context
	frames:            [dynamic]Frame, // scratch of all walks
	ids:               [dynamic]Node_Id, // scratch: created or removed nodes of the last mutation
}

// Everything that a rebuild replaces.
@(private)
Tables :: struct {
	nodes:         #soa[dynamic]Node,
	dirs:          #soa[dynamic]Dir,
	pool:          [dynamic]i32, // child lists and chunk sums
	segments:      Segments,
	active_count:  int, // live nodes without the root
	child_table:   []i32, // (parent, name) -> node id + 1, 0 = empty, -1 = tombstone; built on demand
	child_used:    int,
	lookup_budget: int, // < 0 = always use child_table
	recent:        [512]Node_Id, // lookups made before child_table exists
	unlisted_rank: i32, // number of pinned names + 1; 0 = no root order
	empty_rank:    i32,
}

@(private)
tables_init :: proc(s: ^Path_Store, expected_paths: int) {
	a := s.allocator
	s.tables = {}
	s.nodes = make(#soa[dynamic]Node, 0, expected_paths + expected_paths / 4 + 64, a)
	s.dirs = make(#soa[dynamic]Dir, 0, expected_paths / 4 + 64, a)
	s.pool.allocator = a
	segments_init(&s.segments, expected_paths, a)
	push_node(s, ROOT_ID, 0, 0, {.Explicit, .Root, .Dir})
	s.active_count = 0
}

@(private)
tables_destroy :: proc(s: ^Path_Store) {
	delete(s.nodes)
	delete(s.dirs)
	delete(s.pool)
	segments_destroy(&s.segments, s.allocator)
	delete(s.child_table, s.allocator)
	s.tables = {}
}

@(private)
push_node :: proc(s: ^Path_Store, parent: Node_Id, name, depth: i32, flags: Node_Flags) -> Node_Id {
	id := Node_Id(len(s.nodes))
	dir := i32(-1)
	if .Dir in flags {
		dir = i32(len(s.dirs))
		append(&s.dirs, Dir{node = id, chunk = -1})
	}
	append(&s.nodes, Node{parent = parent, name = name, depth = depth, flags = flags, subtree = 1, visible = 1, dir = dir})
	s.active_count += 1
	return id
}

@(private)
has_flag :: #force_inline proc(s: ^Path_Store, id: Node_Id, flag: Node_Flag) -> bool {
	return flag in s.nodes[id].flags
}

@(private)
is_dir :: #force_inline proc(s: ^Path_Store, id: Node_Id) -> bool {return .Dir in s.nodes[id].flags}

@(private)
is_live :: proc(s: ^Path_Store, id: Node_Id) -> bool {
	return id >= 0 && int(id) < len(s.nodes) && .Removed not_in s.nodes[id].flags
}

@(private)
name_of :: proc(s: ^Path_Store, id: Node_Id) -> string {return s.segments.items[s.nodes[id].name].text}

@(private)
children_of :: proc(s: ^Path_Store, dir: i32) -> []Node_Id {
	base_at := s.dirs[dir].child_base
	return s.pool[base_at:][:s.dirs[dir].child_count]
}

@(private)
child_count_of :: proc(s: ^Path_Store, id: Node_Id) -> int {return int(s.dirs[s.nodes[id].dir].child_count)}

@(private)
expanded_by_default :: proc(s: ^Path_Store, id: Node_Id) -> bool {return s.nodes[id].depth <= s.default_expansion}

@(private)
is_expanded :: proc(s: ^Path_Store, id: Node_Id) -> bool {
	flags := s.nodes[id].flags
	if .Dir not_in flags do return false
	if .Override in flags do return .Expanded in flags
	return expanded_by_default(s, id)
}

// Stores an override only where it differs from the default.
@(private)
set_expanded :: proc(s: ^Path_Store, id: Node_Id, expanded: bool) {
	flags := s.nodes[id].flags
	if .Dir not_in flags do return
	flags -= {.Override, .Expanded}
	if expanded != expanded_by_default(s, id) {
		flags += {.Override}
		if expanded do flags += {.Expanded}
	}
	s.nodes[id].flags = flags
}

// The sole child directory that a directory shares its row with, or NO_NODE.
@(private)
flattened_child :: proc(s: ^Path_Store, id: Node_Id) -> Node_Id {
	if !s.flatten || s.nodes[id].flags & {.Dir, .Root, .Removed} != {.Dir} do return NO_NODE
	dir := s.nodes[id].dir
	if s.dirs[dir].child_count != 1 do return NO_NODE
	child := s.pool[s.dirs[dir].child_base]
	return child if is_dir(s, child) else NO_NODE
}

// The last directory of the row that starts at `id`; `id` itself for files.
@(private)
flatten_terminal :: proc(s: ^Path_Store, id: Node_Id) -> Node_Id {
	id := id
	for {
		next := flattened_child(s, id)
		if next == NO_NODE do return id
		id = next
	}
}

// resize allocates exactly what is asked for; this grows geometrically.
@(private)
extend :: proc(a: ^[dynamic]$T, n: int) {
	if len(a) + n > cap(a) do reserve(a, max(len(a) + n, cap(a) * 2))
	resize(a, len(a) + n)
}

// Reserves n slots at the end of the pool.
@(private)
pool_alloc :: proc(s: ^Path_Store, n: i32) -> i32 {
	at := i32(len(s.pool))
	extend(&s.pool, int(n))
	return at
}

// Recomputes the visible sums per 32 children of a wide directory. Their capacity follows the child capacity.
@(private)
rebuild_chunks :: proc(s: ^Path_Store, dir: i32) #no_bounds_check {
	n := s.dirs[dir].child_count
	if n < CHUNK_THRESHOLD {
		s.dirs[dir].chunk = -1
		return
	}
	if s.dirs[dir].chunk < 0 do s.dirs[dir].chunk = pool_alloc(s, (s.dirs[dir].child_cap + CHUNK_SIZE - 1) >> CHUNK_SHIFT)
	sums := s.pool[s.dirs[dir].chunk:][:(n + CHUNK_SIZE - 1) >> CHUNK_SHIFT]
	for &sum in sums do sum = 0
	for child, i in children_of(s, dir) do sums[i >> CHUNK_SHIFT] += s.nodes[child].visible
}

@(private)
rebuild_aggregates :: proc(s: ^Path_Store, dir: i32) #no_bounds_check {
	subtree, visible: i32
	for child in children_of(s, dir) {
		subtree += s.nodes[child].subtree
		visible += s.nodes[child].visible
	}
	s.dirs[dir].total_subtree = subtree
	s.dirs[dir].total_visible = visible
	rebuild_chunks(s, dir)
}

// Adds a child's count changes to its directory. A child in the list also updates its chunk; otherwise the caller rebuilds
// the chunks after editing the list.
@(private)
apply_aggregate_delta :: proc(s: ^Path_Store, dir: i32, child: Node_Id, subtree, visible: i32, in_list: bool) {
	s.dirs[dir].total_subtree += subtree
	s.dirs[dir].total_visible += visible
	if in_list && visible != 0 && s.dirs[dir].chunk >= 0 {
		s.pool[s.dirs[dir].chunk + s.nodes[child].pos >> CHUNK_SHIFT] += visible
	}
}

@(private = "file")
dir_visible_count :: proc(s: ^Path_Store, id: Node_Id, total_visible: i32) -> i32 {
	if id == ROOT_ID || flattened_child(s, id) != NO_NODE do return total_visible
	return total_visible + 1 if is_expanded(s, id) else 1
}

@(private)
recompute_node_counts :: proc(s: ^Path_Store, id: Node_Id) {
	dir := s.nodes[id].dir
	if dir < 0 {
		s.nodes[id].subtree = 1
		s.nodes[id].visible = 1
		return
	}
	s.nodes[id].subtree = s.dirs[dir].total_subtree + 1
	s.nodes[id].visible = dir_visible_count(s, id, s.dirs[dir].total_visible)
}

@(private)
recompute_upward :: proc(s: ^Path_Store, id: Node_Id) {
	id := id
	for {
		subtree, visible := s.nodes[id].subtree, s.nodes[id].visible
		recompute_node_counts(s, id)
		if id == ROOT_ID do return
		subtree = s.nodes[id].subtree - subtree
		visible = s.nodes[id].visible - visible
		parent := s.nodes[id].parent
		if subtree != 0 || visible != 0 do apply_aggregate_delta(s, s.nodes[parent].dir, id, subtree, visible, true)
		id = parent
	}
}

// Counts of a freshly ingested tree: ids are in preorder, so a reverse pass sees children before parents.
@(private)
init_counts :: proc(s: ^Path_Store) #no_bounds_check {
	for dir in 0 ..< len(s.dirs) {
		s.dirs[dir].total_subtree = 0
		s.dirs[dir].total_visible = 0
	}
	for id := Node_Id(len(s.nodes)) - 1; id > 0; id -= 1 {
		subtree, visible: i32 = 1, 1
		if dir := s.nodes[id].dir; dir >= 0 {
			subtree += s.dirs[dir].total_subtree
			visible = dir_visible_count(s, id, s.dirs[dir].total_visible)
			if s.dirs[dir].child_count >= CHUNK_THRESHOLD do rebuild_chunks(s, dir)
		}
		s.nodes[id].subtree = subtree
		s.nodes[id].visible = visible
		parent := s.nodes[s.nodes[id].parent].dir
		s.dirs[parent].total_subtree += subtree
		s.dirs[parent].total_visible += visible
	}
	recompute_node_counts(s, ROOT_ID)
	rebuild_chunks(s, 0)
}
