// Ported from pierrecomputer/pierre/packages/path-store-wat/src/ingest.wat and lib/store.ts (Apache-2.0)
package path_store

import "core:slice"
import "core:strings"

// Creates the tables from paths in tree order. Each path shares its directory prefix with the previous one, so only the rest
// is scanned, and equal neighbours are duplicates. `validate` also checks the default order.
@(private)
ingest :: proc(s: ^Path_Store, paths: []string, validate: bool) -> Error {
	tables_init(s, len(paths))
	// Intern pinned names first, so that their segment ids are their ranks. Id 0 is reserved for the empty name.
	if len(s.root_order) > 0 {
		for name in s.root_order do segment_intern(&s.segments, name)
		s.unlisted_rank = i32(len(s.segments.items))
		empty, found := slice.linear_search(s.root_order, "")
		s.empty_rank = i32(empty) if found else s.unlisted_rank
	}

	stack := make([dynamic]Node_Id, 0, 64, s.allocator) // stack[n] = directory of the first n components
	defer delete(stack)
	append(&stack, ROOT_ID)
	push :: proc(s: ^Path_Store, stack: ^[dynamic]Node_Id, depth: int, name: string, flags: Node_Flags) {
		parent := stack[depth]
		id := push_node(s, parent, segment_intern(&s.segments, name), i32(depth + 1), flags)
		s.dirs[s.nodes[parent].dir].child_count += 1
		if .Dir in flags {
			resize(stack, depth + 2)
			stack[depth + 1] = id
		}
	}

	previous: string
	previous_dir: string // the directory prefix of `previous`, with its '/'
	previous_depth := 0
	for path, index in paths {
		depth, start := 0, 0
		if len(previous_dir) > 0 && strings.has_prefix(path, previous_dir) {
			depth, start = previous_depth, len(previous_dir)
		} else {
			for i in 0 ..< min(len(path), len(previous)) {
				if path[i] != previous[i] do break
				if path[i] == '/' {
					depth += 1
					start = i + 1
				}
			}
		}
		for i := start; i < len(path); i += 1 {
			if path[i] != '/' do continue
			push(s, &stack, depth, path[start:i], {.Dir})
			depth += 1
			start = i + 1
		}
		if index > 0 && path == previous do return duplicate_error(path)
		if start == len(path) && start > 0 {
			// Explicit directory. A second listing is a duplicate even when it is not adjacent.
			id := stack[depth]
			if has_flag(s, id, .Explicit) do return duplicate_error(path)
			s.nodes[id].flags += {.Explicit}
		} else {
			push(s, &stack, depth, path[start:], {})
		}
		previous_dir, previous_depth = path[:start], depth
		if validate && index > 0 && compare_paths(previous, path) > 0 {
			return error("Builder input must be sorted before appendPaths(): \"%s\"", path)
		}
		previous = path
	}
	link_children(s)
	if s.unlisted_rank > 0 do order_roots(s)
	return nil
}

@(private = "file")
duplicate_error :: proc(path: string) -> Error {return error("Duplicate path: \"%s\"", path)}

// Builds the child lists. Ids are in tree order, so visiting them in order leaves each list sorted.
@(private)
link_children :: proc(s: ^Path_Store) #no_bounds_check {
	total: i32
	for dir in 0 ..< len(s.dirs) {
		count := s.dirs[dir].child_count
		s.dirs[dir].child_base = total
		s.dirs[dir].child_cap = count
		s.dirs[dir].child_count = 0
		total += count
	}
	resize(&s.pool, int(total))
	for id in 1 ..< len(s.nodes) {
		dir := s.nodes[s.nodes[id].parent].dir
		pos := s.dirs[dir].child_count
		s.pool[s.dirs[dir].child_base + pos] = Node_Id(id)
		s.nodes[id].pos = pos
		s.dirs[dir].child_count = pos + 1
	}
	s.lookup_budget = len(s.nodes)
}

// Rank of a root entry: pinned names have the segment ids 1, 2, ... in priority order. The empty name always has id 0, so
// a pinned empty name leaves a gap.
@(private = "file")
root_rank :: proc(s: ^Path_Store, id: Node_Id) -> i32 {
	name := s.nodes[id].name
	if name >= s.unlisted_rank do return s.unlisted_rank
	if name == 0 do return s.empty_rank
	return name - i32(name <= s.empty_rank)
}

@(private)
compare_root_priority :: proc(s: ^Path_Store, a, b: Node_Id) -> int {return int(root_rank(s, a) - root_rank(s, b))}

@(private = "file")
order_roots :: proc(s: ^Path_Store) {
	children := children_of(s, 0)
	context.user_ptr = s
	slice.stable_sort_by(children, proc(a, b: Node_Id) -> bool {
		return compare_root_priority(cast(^Path_Store)context.user_ptr, a, b) < 0
	})
	for id, i in children do s.nodes[id].pos = i32(i)
}

// Opens every directory named by the paths; a trailing '/' is optional. A path that is unknown or names a file opens nothing.
// Neighbouring paths usually share a prefix, so only the rest is looked up.
@(private)
resolve_expanded_paths :: proc(s: ^Path_Store, paths: []string) {
	stack := make([dynamic]Node_Id, 0, 64, s.allocator)
	defer delete(stack)
	append(&stack, ROOT_ID)
	previous: string // the last resolved path; `stack` holds its directories
	previous_depth := 0
	for full_path in paths {
		if len(full_path) == 0 do continue
		path := strings.trim_suffix(full_path, "/")
		depth, start := 0, 0
		i := 0
		for ; i < min(len(path), len(previous)) && path[i] == previous[i]; i += 1 {
			if path[i] == '/' {
				depth += 1
				start = i + 1
			}
		}
		if previous_depth > 0 && i == len(previous) && (len(path) > i && path[i] == '/') {
			depth += 1
			start = i + 1
		}
		shared := depth
		current := stack[depth]
		for start <= len(path) && current != NO_NODE {
			end := strings.index_byte(path[start:], '/')
			end = len(path) if end < 0 else start + end
			current = initial_directory(s, current, segment_find(&s.segments, path[start:end]))
			if current != NO_NODE {
				depth += 1
				resize(&stack, max(len(stack), depth + 1))
				stack[depth] = current
			}
			start = end + 1
		}
		if current == NO_NODE {
			previous, previous_depth = "", 0
			continue
		}
		for id in stack[shared + 1:depth + 1] do if !is_expanded(s, id) do set_expanded(s, id, true)
		previous, previous_depth = path, depth
	}
}

// Presorted input may contain a file and a directory with the same name; here the directory wins.
@(private = "file")
initial_directory :: proc(s: ^Path_Store, parent: Node_Id, name: i32) -> Node_Id {
	if name < 0 do return NO_NODE
	child := find_child(s, parent, name)
	if child == NO_NODE || is_dir(s, child) do return child
	for sibling in children_of(s, s.nodes[parent].dir) {
		if s.nodes[sibling].name == name && is_dir(s, sibling) do return sibling
	}
	return NO_NODE
}
