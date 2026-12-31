// Ported from pierrecomputer/pierre/packages/path-store-wat/src/projection.wat (Apache-2.0)
package path_store

// Child of a directory that holds the visible index, and the index inside that child's subtree.
@(private = "file")
select_child :: proc(s: ^Path_Store, dir, visible: i32) -> (pos, rest: i32) #no_bounds_check {
	rest = visible
	children := children_of(s, dir)
	if chunk := s.dirs[dir].chunk; chunk >= 0 {
		chunks := (i32(len(children)) + CHUNK_SIZE - 1) >> CHUNK_SHIFT
		c: i32
		for c < chunks && rest >= s.pool[chunk + c] {
			rest -= s.pool[chunk + c]
			c += 1
		}
		pos = c << CHUNK_SHIFT
	}
	for int(pos) < len(children) {
		rows := s.nodes[children[pos]].visible
		if rest < rows do return
		rest -= rows
		pos += 1
	}
	panic("path_store: visible index out of range")
}

// Rows contributed by the siblings before `pos`.
@(private = "file")
visible_prefix_count :: proc(s: ^Path_Store, dir, pos: i32) -> (count: i32) #no_bounds_check {
	i: i32
	if chunk := s.dirs[dir].chunk; chunk >= 0 {
		for sum in s.pool[chunk:][:pos >> CHUNK_SHIFT] do count += sum
		i = pos >> CHUNK_SHIFT << CHUNK_SHIFT
	}
	for child in children_of(s, dir)[i:pos] do count += s.nodes[child].visible
	return
}

// Walks down to a visible row. `frames` receives the directories on the way, so that the caller can continue from there, and
// `records` the ancestor rows if `with_ancestors`.
@(private = "file")
descend :: proc(s: ^Path_Store, index: i32, with_ancestors: bool) -> (row: Row_Record) {
	clear(&s.records)
	clear(&s.frames)
	dir := s.nodes[ROOT_ID].dir
	visible := index
	depth, row_index: i32
	for {
		pos, rest := select_child(s, dir, visible)
		children := children_of(s, dir)
		row_index += visible - rest
		row = {children[pos], flatten_terminal(s, children[pos]), depth, pos, i32(len(children)), i32(len(s.records)) - 1, row_index}
		append(&s.frames, Frame{dir = dir, pos = pos + 1, depth = depth, owner = -1})
		if with_ancestors do append(&s.records, row)
		if rest == 0 do return
		// The row lies inside this expanded child.
		dir = s.nodes[row.terminal].dir
		visible = rest - 1
		row_index += 1
		depth += 1
	}
}

// Fills `records` with up to `count` rows from the visible index `start`.
@(private)
collect_rows :: proc(s: ^Path_Store, start, max_count: int) {
	clear(&s.records)
	total := int(s.nodes[ROOT_ID].visible)
	if max_count <= 0 || start >= total do return
	count := min(max_count, total - start)
	row := descend(s, i32(start), false)
	reserve(&s.records, count)
	row.parent_row = -1
	for {
		index := i32(len(s.records))
		append(&s.records, row)
		if int(index) + 1 >= count do return
		if is_expanded(s, row.terminal) do append(&s.frames, Frame{dir = s.nodes[row.terminal].dir, depth = row.depth + 1, owner = index})
		for {
			if len(s.frames) == 0 do return
			frame := &s.frames[len(s.frames) - 1]
			children := children_of(s, frame.dir)
			if int(frame.pos) < len(children) {
				child := children[frame.pos]
				row = {child, flatten_terminal(s, child), frame.depth, frame.pos, i32(len(children)), frame.owner, 0}
				frame.pos += 1
				break
			}
			pop(&s.frames)
		}
	}
}

// Fills `records` with the ancestor rows of a visible row, outermost first, then the row itself.
@(private)
collect_row_context :: proc(s: ^Path_Store, index: int) {
	descend(s, i32(index), true)
}

// Visible index of a node, or -1 when it is hidden or not the last directory of its row.
@(private)
visible_index_of :: proc(s: ^Path_Store, id: Node_Id) -> int {
	if id == ROOT_ID || flatten_terminal(s, id) != id do return -1
	id := id
	index: i32
	for {
		parent := s.nodes[id].parent
		index += visible_prefix_count(s, s.nodes[parent].dir, s.nodes[id].pos)
		if parent == ROOT_ID do return int(index)
		flattened := flattened_child(s, parent)
		if !is_expanded(s, parent) && flattened != id do return -1
		if flattened == NO_NODE do index += 1 // the parent has its own row
		id = parent
	}
}
