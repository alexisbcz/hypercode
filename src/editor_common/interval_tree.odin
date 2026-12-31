// Ported from vscode/src/vs/editor/common/model/intervalTree.ts (MIT)
//
// A red-black tree of intervals, sorted by start then end. The offsets of a node are relative: `delta` of a node applies to every
// node of its right subtree. So an edit moves everything behind it by changing a few nodes.
//
// Upstream has one global sentinel. Here every tree has its own; nodes of a tree point to it.
package editor_common


EDITOR_HINT_DECORATION_CLASS :: "squiggly-hint"
EDITOR_INFO_DECORATION_CLASS :: "squiggly-info"
EDITOR_WARNING_DECORATION_CLASS :: "squiggly-warning"
EDITOR_ERROR_DECORATION_CLASS :: "squiggly-error"
EDITOR_UNNECESSARY_DECORATION_CLASS :: "squiggly-unnecessary"
EDITOR_UNNECESSARY_INLINE_DECORATION_CLASS :: "squiggly-inline-unnecessary"
EDITOR_DEPRECATED_INLINE_DECORATION_CLASS :: "squiggly-inline-deprecated"

// Offsets are 64-bit integers, but relative values stay small as upstream so that sums can never overflow.
@(private = "file")
MIN_SAFE_DELTA :: -(1 << 30)
@(private = "file")
MAX_SAFE_DELTA :: 1 << 30

Interval_Node :: struct {
	parent, left, right:      ^Interval_Node,
	start, end:               int, // relative, see above
	delta:                    int,
	max_end:                  int,
	id:                       string, // borrowed from the model
	owner_id:                 int,
	options:                  ^Model_Decoration_Options, // not nil once inserted
	cached_version_id:        int,
	cached_absolute_start:    int,
	cached_absolute_end:      int,
	range:                    Maybe(Range), // nil: not computed for the cached offsets
	color:                    Node_Color,
	stickiness:               Tracked_Range_Stickiness,
	is_visited:               bool,
	is_for_validation:        bool,
	is_in_glyph_margin:       bool,
	collapse_on_replace_edit: bool,
	affects_font:             bool,
}

interval_node_create :: proc(id: string, start, end: int, allocator := context.allocator) -> ^Interval_Node {
	n := new(Interval_Node, allocator)
	n^ = {
		id                    = id,
		start                 = start,
		end                   = end,
		max_end               = end,
		color                 = .Red,
		stickiness            = .Never_Grows_When_Typing_At_Edges,
		cached_absolute_start = start,
		cached_absolute_end   = end,
	}
	return n
}

interval_node_reset :: proc(n: ^Interval_Node, version_id, start, end: int, range: Range) {
	n.start = start
	n.end = end
	n.max_end = end
	n.cached_version_id = version_id
	n.cached_absolute_start = start
	n.cached_absolute_end = end
	n.range = range
}

// Does not touch the reference counts of the options.
interval_node_set_options :: proc(n: ^Interval_Node, options: ^Model_Decoration_Options) {
	n.options = options
	switch options.class_name {
	case EDITOR_ERROR_DECORATION_CLASS, EDITOR_WARNING_DECORATION_CLASS, EDITOR_INFO_DECORATION_CLASS: n.is_for_validation = true
	case: n.is_for_validation = false
	}
	n.is_in_glyph_margin = options.glyph_margin_class_name != ""
	n.stickiness = options.stickiness
	n.collapse_on_replace_edit = options.collapse_on_replace_edit
	n.affects_font = options.affects_font
}

@(private = "file")
set_cached_offsets :: proc(n: ^Interval_Node, absolute_start, absolute_end, cached_version_id: int) {
	if n.cached_version_id != cached_version_id do n.range = nil
	n.cached_version_id = cached_version_id
	n.cached_absolute_start = absolute_start
	n.cached_absolute_end = absolute_end
}

// Must be initialized with interval_tree_init and not move afterwards. Does not own its nodes.
Interval_Tree :: struct {
	root:                    ^Interval_Node,
	sentinel:                Interval_Node,
	request_normalize_delta: bool,
}

Interval_Filter :: struct {
	owner_id:                int, // 0 = everyone; nodes without an owner always match
	filter_out_validation:   bool,
	filter_font_decorations: bool, // leave decorations out that change the font
	only_margin_decorations: bool,
}

interval_tree_init :: proc(t: ^Interval_Tree) {
	t^ = {}
	t.root = &t.sentinel
	reset_sentinel(t)
}

@(private = "file")
filter_accepts :: proc(f: Interval_Filter, n: ^Interval_Node) -> bool {
	if f.owner_id != 0 && n.owner_id != 0 && n.owner_id != f.owner_id do return false
	if f.filter_out_validation && n.is_for_validation do return false
	if f.filter_font_decorations && n.affects_font do return false
	if f.only_margin_decorations && !n.is_in_glyph_margin do return false
	return true
}

// Appends the nodes that intersect or touch [start, end], in order, with their cached offsets brought up to date.
interval_tree_interval_search :: proc(t: ^Interval_Tree, start, end: int, filter: Interval_Filter, cached_version_id: int, result: ^[dynamic]^Interval_Node) {
	// https://en.wikipedia.org/wiki/Interval_tree#Augmented_tree
	// Now, it is known that two intervals A and B overlap only when both A.low <= B.high and A.high >= B.low. When searching
	// the trees for nodes overlapping with a given interval, you can immediately skip:
	// a) all nodes to the right of nodes whose low value is past the end of the given interval.
	// b) all nodes that have their maximum high value below the start of the given interval.
	node := t.root
	delta := 0
	for node != &t.sentinel {
		if node.is_visited {
			// going up from this node
			node.left.is_visited = false
			node.right.is_visited = false
			if node == node.parent.right do delta -= node.parent.delta
			node = node.parent
			continue
		}
		if !node.left.is_visited {
			// first time seeing this node
			if delta + node.max_end < start {
				// cover case b) from above
				// there is no need to search this node or its children
				node.is_visited = true
				continue
			}
			if node.left != &t.sentinel {
				node = node.left
				continue
			}
		}
		// handle current node
		node_start := delta + node.start
		if node_start > end {
			// cover case a) from above
			// there is no need to search this node or its right subtree
			node.is_visited = true
			continue
		}
		node_end := delta + node.end
		if node_end >= start {
			// There is overlap
			set_cached_offsets(node, node_start, node_end, cached_version_id)
			if filter_accepts(filter, node) do append(result, node)
		}
		node.is_visited = true
		if node.right != &t.sentinel && !node.right.is_visited {
			// go right
			delta += node.delta
			node = node.right
		}
	}
	t.root.is_visited = false
}

// Appends all nodes in order.
interval_tree_search :: proc(t: ^Interval_Tree, filter: Interval_Filter, cached_version_id: int, result: ^[dynamic]^Interval_Node) {
	node := t.root
	delta := 0
	for node != &t.sentinel {
		if node.is_visited {
			node.left.is_visited = false
			node.right.is_visited = false
			if node == node.parent.right do delta -= node.parent.delta
			node = node.parent
			continue
		}
		if node.left != &t.sentinel && !node.left.is_visited {
			node = node.left
			continue
		}
		set_cached_offsets(node, delta + node.start, delta + node.end, cached_version_id)
		if filter_accepts(filter, node) do append(result, node)
		node.is_visited = true
		if node.right != &t.sentinel && !node.right.is_visited {
			delta += node.delta
			node = node.right
		}
	}
	t.root.is_visited = false
}

// Will not set `cached_absolute_start` nor `cached_absolute_end` on the returned nodes!
interval_tree_collect_nodes_from_owner :: proc(t: ^Interval_Tree, owner_id: int, result: ^[dynamic]^Interval_Node) {
	node := t.root
	for node != &t.sentinel {
		if node.is_visited {
			node.left.is_visited = false
			node.right.is_visited = false
			node = node.parent
			continue
		}
		if node.left != &t.sentinel && !node.left.is_visited {
			node = node.left
			continue
		}
		if node.owner_id == owner_id do append(result, node)
		node.is_visited = true
		if node.right != &t.sentinel && !node.right.is_visited do node = node.right
	}
	t.root.is_visited = false
}

// Will not set `cached_absolute_start` nor `cached_absolute_end` on the returned nodes!
interval_tree_collect_nodes_post_order :: proc(t: ^Interval_Tree, result: ^[dynamic]^Interval_Node) {
	node := t.root
	for node != &t.sentinel {
		if node.is_visited {
			node.left.is_visited = false
			node.right.is_visited = false
			node = node.parent
			continue
		}
		if node.left != &t.sentinel && !node.left.is_visited {
			node = node.left
			continue
		}
		if node.right != &t.sentinel && !node.right.is_visited {
			node = node.right
			continue
		}
		append(result, node)
		node.is_visited = true
	}
	t.root.is_visited = false
}

interval_tree_insert :: proc(t: ^Interval_Tree, node: ^Interval_Node) {
	tree_insert_node(t, node)
	normalize_delta_if_necessary(t)
}

interval_tree_delete :: proc(t: ^Interval_Tree, node: ^Interval_Node) {
	tree_delete_node(t, node)
	normalize_delta_if_necessary(t)
}

// Brings the cached offsets of a node up to date.
interval_tree_resolve_node :: proc(t: ^Interval_Tree, node: ^Interval_Node, cached_version_id: int) {
	delta := 0
	for n := node; n != t.root; n = n.parent {
		if n == n.parent.right do delta += n.parent.delta
	}
	set_cached_offsets(node, node.start + delta, node.end + delta, cached_version_id)
}

// The text [offset, offset + length) was replaced by text_length units.
interval_tree_accept_replace :: proc(t: ^Interval_Tree, offset, length, text_length: int, force_move_markers: bool) {
	if t.root == &t.sentinel do return
	// Our strategy is to remove all directly impacted nodes, and then add them back to the tree.
	nodes_of_interest: [dynamic]^Interval_Node
	defer delete(nodes_of_interest)

	// (1) collect all nodes that are intersecting this edit as nodes of interest
	search_for_editing(t, offset, offset + length, &nodes_of_interest)
	// (2) remove all nodes that are intersecting this edit
	for node in nodes_of_interest do tree_delete_node(t, node)
	normalize_delta_if_necessary(t)
	// (3) edit all tree nodes except the nodes of interest
	no_overlap_replace(t, offset, offset + length, text_length)
	normalize_delta_if_necessary(t)
	// (4) edit the nodes of interest and insert them back in the tree
	for node in nodes_of_interest {
		node.start = node.cached_absolute_start
		node.end = node.cached_absolute_end
		interval_node_accept_edit(node, offset, offset + length, text_length, force_move_markers)
		node.max_end = node.end
		tree_insert_node(t, node)
	}
	normalize_delta_if_necessary(t)
}

interval_tree_get_all_in_order :: proc(t: ^Interval_Tree, result: ^[dynamic]^Interval_Node) {
	interval_tree_search(t, {}, 0, result)
}

// #region Delta Normalization

@(private = "file")
check_delta :: #force_inline proc(t: ^Interval_Tree, delta: int) {
	if delta < MIN_SAFE_DELTA || delta > MAX_SAFE_DELTA do t.request_normalize_delta = true
}

@(private = "file")
normalize_delta_if_necessary :: proc(t: ^Interval_Tree) {
	if !t.request_normalize_delta do return
	t.request_normalize_delta = false
	node := t.root
	delta := 0
	for node != &t.sentinel {
		if node.left != &t.sentinel && !node.left.is_visited {
			// go left
			node = node.left
			continue
		}
		if node.right != &t.sentinel && !node.right.is_visited {
			// go right
			delta += node.delta
			node = node.right
			continue
		}
		// handle current node
		node.start += delta
		node.end += delta
		node.delta = 0
		interval_tree_recompute_max_end(t, node)
		node.is_visited = true
		node.left.is_visited = false
		node.right.is_visited = false
		// going up from this node
		if node == node.parent.right do delta -= node.parent.delta
		node = node.parent
	}
	t.root.is_visited = false
}

// #endregion
// #region Editing

@(private = "file")
Marker_Move_Semantics :: enum u8 {
	Marker_Defined,
	Force_Move,
	Force_Stay,
}

@(private = "file")
adjust_marker_before_column :: proc(marker_offset: int, marker_stick_to_previous_character: bool, check_offset: int, move_semantics: Marker_Move_Semantics) -> bool {
	if marker_offset < check_offset do return true
	if marker_offset > check_offset do return false
	switch move_semantics {
	case .Force_Move: return false
	case .Force_Stay: return true
	case .Marker_Defined:
	}
	return marker_stick_to_previous_character
}

// This is a lot more complicated than strictly necessary to maintain the same behaviour as when decorations were implemented
// using two markers.
interval_node_accept_edit :: proc(node: ^Interval_Node, start, end, text_length: int, force_move_markers: bool) {
	start_sticks := node.stickiness == .Always_Grows_When_Typing_At_Edges || node.stickiness == .Grows_Only_When_Typing_Before
	end_sticks := node.stickiness == .Never_Grows_When_Typing_At_Edges || node.stickiness == .Grows_Only_When_Typing_Before
	deleting_cnt := end - start
	inserting_cnt := text_length
	common_length := min(deleting_cnt, inserting_cnt)

	node_start, node_end := node.start, node.end
	start_done, end_done := false, false

	if start <= node_start && node_end <= end && node.collapse_on_replace_edit {
		node.start, node.end = start, start
		start_done, end_done = true, true
	}
	{
		move_semantics: Marker_Move_Semantics = .Force_Move if force_move_markers else (.Force_Stay if deleting_cnt > 0 else .Marker_Defined)
		if !start_done && adjust_marker_before_column(node_start, start_sticks, start, move_semantics) do start_done = true
		if !end_done && adjust_marker_before_column(node_end, end_sticks, start, move_semantics) do end_done = true
	}
	if common_length > 0 && !force_move_markers {
		move_semantics: Marker_Move_Semantics = .Force_Stay if deleting_cnt > inserting_cnt else .Marker_Defined
		if !start_done && adjust_marker_before_column(node_start, start_sticks, start + common_length, move_semantics) do start_done = true
		if !end_done && adjust_marker_before_column(node_end, end_sticks, start + common_length, move_semantics) do end_done = true
	}
	{
		move_semantics: Marker_Move_Semantics = .Force_Move if force_move_markers else .Marker_Defined
		if !start_done && adjust_marker_before_column(node_start, start_sticks, end, move_semantics) {
			node.start = start + inserting_cnt
			start_done = true
		}
		if !end_done && adjust_marker_before_column(node_end, end_sticks, end, move_semantics) {
			node.end = start + inserting_cnt
			end_done = true
		}
	}
	// Finish
	delta_column := inserting_cnt - deleting_cnt
	if !start_done do node.start = max(0, node_start + delta_column)
	if !end_done do node.end = max(0, node_end + delta_column)
	if node.start > node.end do node.end = node.start
}

@(private = "file")
search_for_editing :: proc(t: ^Interval_Tree, start, end: int, result: ^[dynamic]^Interval_Node) {
	// See interval_tree_interval_search. Version 0 marks the cached offsets as scratch.
	interval_tree_interval_search(t, start, end, {}, 0, result)
}

@(private = "file")
no_overlap_replace :: proc(t: ^Interval_Tree, start, end, text_length: int) {
	node := t.root
	delta := 0
	edit_delta := text_length - (end - start)
	for node != &t.sentinel {
		if node.is_visited {
			// going up from this node
			node.left.is_visited = false
			node.right.is_visited = false
			if node == node.parent.right do delta -= node.parent.delta
			interval_tree_recompute_max_end(t, node)
			node = node.parent
			continue
		}
		if !node.left.is_visited {
			// first time seeing this node
			if delta + node.max_end < start {
				// there is no need to search this node or its children
				node.is_visited = true
				continue
			}
			if node.left != &t.sentinel {
				node = node.left
				continue
			}
		}
		// handle current node
		if delta + node.start > end {
			node.start += edit_delta
			node.end += edit_delta
			node.delta += edit_delta
			check_delta(t, node.delta)
			// there is no need to search this node or its right subtree
			node.is_visited = true
			continue
		}
		node.is_visited = true
		if node.right != &t.sentinel && !node.right.is_visited {
			delta += node.delta
			node = node.right
		}
	}
	t.root.is_visited = false
}

// #endregion
// #region Insertion

@(private = "file")
tree_insert_node :: proc(t: ^Interval_Tree, new_node: ^Interval_Node) {
	new_node.is_visited = false
	new_node.delta = 0
	if t.root == &t.sentinel {
		new_node.parent, new_node.left, new_node.right = &t.sentinel, &t.sentinel, &t.sentinel
		new_node.color = .Black
		t.root = new_node
		return
	}
	plain_insert(t, new_node)
	recompute_max_end_walk_to_root(t, new_node.parent)

	// repair tree
	x := new_node
	for x != t.root && x.parent.color == .Red {
		if x.parent == x.parent.parent.left {
			y := x.parent.parent.right
			if y.color == .Red {
				x.parent.color = .Black
				y.color = .Black
				x.parent.parent.color = .Red
				x = x.parent.parent
			} else {
				if x == x.parent.right {
					x = x.parent
					left_rotate(t, x)
				}
				x.parent.color = .Black
				x.parent.parent.color = .Red
				right_rotate(t, x.parent.parent)
			}
		} else {
			y := x.parent.parent.left
			if y.color == .Red {
				x.parent.color = .Black
				y.color = .Black
				x.parent.parent.color = .Red
				x = x.parent.parent
			} else {
				if x == x.parent.left {
					x = x.parent
					right_rotate(t, x)
				}
				x.parent.color = .Black
				x.parent.parent.color = .Red
				left_rotate(t, x.parent.parent)
			}
		}
	}
	t.root.color = .Black
}

@(private = "file")
plain_insert :: proc(t: ^Interval_Tree, z: ^Interval_Node) {
	delta := 0
	x := t.root
	z_absolute_start, z_absolute_end := z.start, z.end
	for {
		if interval_compare(z_absolute_start, z_absolute_end, x.start + delta, x.end + delta) < 0 {
			// this node should be inserted to the left => it is not affected by the node's delta
			if x.left == &t.sentinel {
				x.left = z
				break
			}
			x = x.left
		} else {
			// this node should be inserted to the right => it is affected by the node's delta
			delta += x.delta
			if x.right == &t.sentinel {
				x.right = z
				break
			}
			x = x.right
		}
	}
	z.start -= delta
	z.end -= delta
	z.max_end -= delta
	z.parent = x
	z.left, z.right = &t.sentinel, &t.sentinel
	z.color = .Red
}

// #endregion
// #region Deletion

@(private = "file")
tree_delete_node :: proc(t: ^Interval_Tree, z: ^Interval_Node) {
	x, y: ^Interval_Node
	// RB-DELETE except we don't swap z and y in case c)
	// i.e. we always delete what's pointed at by z.
	if z.left == &t.sentinel {
		x = z.right
		y = z
		// x's delta is no longer influenced by z's delta
		x.delta += z.delta
		check_delta(t, x.delta)
		x.start += z.delta
		x.end += z.delta
	} else if z.right == &t.sentinel {
		x = z.left
		y = z
	} else {
		y = z.right
		for y.left != &t.sentinel do y = y.left
		x = y.right
		// y's delta is no longer influenced by z's delta,
		// but we don't want to walk the entire right-hand-side subtree of x.
		// we therefore maintain z's delta in y, and adjust only x
		x.start += y.delta
		x.end += y.delta
		x.delta += y.delta
		check_delta(t, x.delta)
		y.start += z.delta
		y.end += z.delta
		y.delta = z.delta
		check_delta(t, y.delta)
	}

	if y == t.root {
		t.root = x
		x.color = .Black
		detach(z)
		reset_sentinel(t)
		interval_tree_recompute_max_end(t, x)
		t.root.parent = &t.sentinel
		return
	}

	y_was_red := y.color == .Red
	if y == y.parent.left do y.parent.left = x
	else do y.parent.right = x

	if y == z {
		x.parent = y.parent
	} else {
		x.parent = y if y.parent == z else y.parent
		y.left = z.left
		y.right = z.right
		y.parent = z.parent
		y.color = z.color
		if z == t.root {
			t.root = y
		} else if z == z.parent.left {
			z.parent.left = y
		} else {
			z.parent.right = y
		}
		if y.left != &t.sentinel do y.left.parent = y
		if y.right != &t.sentinel do y.right.parent = y
	}
	detach(z)

	if y_was_red {
		recompute_max_end_walk_to_root(t, x.parent)
		if y != z {
			recompute_max_end_walk_to_root(t, y)
			recompute_max_end_walk_to_root(t, y.parent)
		}
		reset_sentinel(t)
		return
	}

	recompute_max_end_walk_to_root(t, x)
	recompute_max_end_walk_to_root(t, x.parent)
	if y != z {
		recompute_max_end_walk_to_root(t, y)
		recompute_max_end_walk_to_root(t, y.parent)
	}

	// RB-DELETE-FIXUP
	for x != t.root && x.color == .Black {
		if x == x.parent.left {
			w := x.parent.right
			if w.color == .Red {
				w.color = .Black
				x.parent.color = .Red
				left_rotate(t, x.parent)
				w = x.parent.right
			}
			if w.left.color == .Black && w.right.color == .Black {
				w.color = .Red
				x = x.parent
			} else {
				if w.right.color == .Black {
					w.left.color = .Black
					w.color = .Red
					right_rotate(t, w)
					w = x.parent.right
				}
				w.color = x.parent.color
				x.parent.color = .Black
				w.right.color = .Black
				left_rotate(t, x.parent)
				x = t.root
			}
		} else {
			w := x.parent.left
			if w.color == .Red {
				w.color = .Black
				x.parent.color = .Red
				right_rotate(t, x.parent)
				w = x.parent.left
			}
			if w.left.color == .Black && w.right.color == .Black {
				w.color = .Red
				x = x.parent
			} else {
				if w.left.color == .Black {
					w.right.color = .Black
					w.color = .Red
					left_rotate(t, w)
					w = x.parent.left
				}
				w.color = x.parent.color
				x.parent.color = .Black
				w.left.color = .Black
				right_rotate(t, x.parent)
				x = t.root
			}
		}
	}
	x.color = .Black
	reset_sentinel(t)
}

@(private = "file")
detach :: proc(n: ^Interval_Node) {
	n.parent, n.left, n.right = nil, nil, nil
}

@(private = "file")
reset_sentinel :: proc(t: ^Interval_Tree) {
	t.sentinel = {parent = &t.sentinel, left = &t.sentinel, right = &t.sentinel, color = .Black}
}

// #endregion
// #region Rotations

@(private = "file")
left_rotate :: proc(t: ^Interval_Tree, x: ^Interval_Node) {
	y := x.right
	y.delta += x.delta // y's delta is no longer influenced by x's delta
	check_delta(t, y.delta)
	y.start += x.delta
	y.end += x.delta

	x.right = y.left // turn y's left subtree into x's right subtree.
	if y.left != &t.sentinel do y.left.parent = x
	y.parent = x.parent // link x's parent to y.
	if x.parent == &t.sentinel do t.root = y
	else if x == x.parent.left do x.parent.left = y
	else do x.parent.right = y
	y.left = x // put x on y's left.
	x.parent = y
	interval_tree_recompute_max_end(t, x)
	interval_tree_recompute_max_end(t, y)
}

@(private = "file")
right_rotate :: proc(t: ^Interval_Tree, y: ^Interval_Node) {
	x := y.left
	y.delta -= x.delta
	check_delta(t, y.delta)
	y.start -= x.delta
	y.end -= x.delta

	y.left = x.right
	if x.right != &t.sentinel do x.right.parent = y
	x.parent = y.parent
	if y.parent == &t.sentinel do t.root = x
	else if y == y.parent.right do y.parent.right = x
	else do y.parent.left = x
	x.right = y
	y.parent = x
	interval_tree_recompute_max_end(t, y)
	interval_tree_recompute_max_end(t, x)
}

// #endregion
// #region max end computation

@(private = "file")
compute_max_end :: proc(t: ^Interval_Tree, node: ^Interval_Node) -> int {
	max_end := node.end
	if node.left != &t.sentinel do max_end = max(max_end, node.left.max_end)
	if node.right != &t.sentinel do max_end = max(max_end, node.right.max_end + node.delta)
	return max_end
}

interval_tree_recompute_max_end :: proc(t: ^Interval_Tree, node: ^Interval_Node) {
	node.max_end = compute_max_end(t, node)
}

@(private = "file")
recompute_max_end_walk_to_root :: proc(t: ^Interval_Tree, node: ^Interval_Node) {
	for n := node; n != &t.sentinel; n = n.parent {
		max_end := compute_max_end(t, n)
		if n.max_end == max_end do return // no need to go further
		n.max_end = max_end
	}
}

// #endregion

interval_compare :: proc "contextless" (a_start, a_end, b_start, b_end: int) -> int {
	if a_start == b_start do return a_end - b_end
	return a_start - b_start
}
