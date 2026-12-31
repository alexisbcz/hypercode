// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/concat23Trees.ts (MIT)
package editor_common

// Concatenates a list of (2,3) trees of any height into one, in linear time. Changes items. nil if there are none.
concat23_trees :: proc(s: ^Ast_Store, items: []^Ast_Node) -> ^Ast_Node {
	if len(items) == 0 do return nil
	if len(items) == 1 do return items[0]

	// Reads nodes of same height and concatenates them to a single node
	read_node :: proc(s: ^Ast_Store, items: []^Ast_Node, i: ^int) -> ^Ast_Node {
		if i^ >= len(items) do return nil
		start := i^
		height := items[start].list_height
		i^ += 1
		for i^ < len(items) && items[i^].list_height == height do i^ += 1
		return concat23_trees_of_same_height(s, items[start:i^])
	}

	// The items are stored in the order they are concatenated.
	// We can collect at most two trees to be able to choose the neighbours with the smaller height difference.
	i := 0
	first := read_node(s, items, &i)
	second := read_node(s, items, &i)
	if second == nil do return first
	for item := read_node(s, items, &i); item != nil; item = read_node(s, items, &i) {
		// Prefer concatenating smaller trees, as the runtime of concat depends on the tree height.
		if height_diff(first, second) <= height_diff(second, item) {
			first = concat(s, first, second)
			second = item
		} else {
			second = concat(s, second, item)
		}
	}
	return concat(s, first, second)
}

// Changes items. nil if there are none.
concat23_trees_of_same_height :: proc(s: ^Ast_Store, items: []^Ast_Node, create_immutable_lists := false) -> ^Ast_Node {
	if len(items) == 0 do return nil
	if len(items) == 1 do return items[0]
	length := len(items)
	// All trees have same height, just create parent nodes.
	for length > 3 {
		new_length := length / 2
		for i in 0 ..< new_length {
			j := i * 2
			items[i] = ast_list_create23(s, items[j], items[j + 1], items[j + 2] if j + 3 == length else nil, create_immutable_lists)
		}
		length = new_length
	}
	return ast_list_create23(s, items[0], items[1], items[2] if length >= 3 else nil, create_immutable_lists)
}

@(private = "file")
height_diff :: proc(a, b: ^Ast_Node) -> int {
	return abs(int(a.list_height) - int(b.list_height))
}

@(private = "file")
concat :: proc(s: ^Ast_Store, a, b: ^Ast_Node) -> ^Ast_Node {
	if a.list_height == b.list_height do return ast_list_create23(s, a, b, nil)
	// a is the tree we want to append to, or b the one we want to prepend to
	if a.list_height > b.list_height do return insert_at_edge(s, a, b, true)
	return insert_at_edge(s, b, a, false)
}

// Appends the given node to the end (or, not at_end, to the start) of this (2,3) tree. Returns the new root.
@(private = "file")
insert_at_edge :: proc(s: ^Ast_Store, raw_list, node: ^Ast_Node, at_end: bool) -> ^Ast_Node {
	list := ast_list_to_mutable(s, raw_list)
	parents: [64]^Ast_Node // a tree of height 64 has more than 2^64 leaves
	count := 0
	for cur := list; cur.list_height != node.list_height; {
		assert(cur.kind == .List)
		parents[count] = cur
		count += 1
		cur = ast_list_make_last_element_mutable(s, cur) if at_end else ast_list_make_first_element_mutable(s, cur)
	}
	carry := node
	for count > 0 {
		count -= 1
		parent := parents[count]
		if carry == nil {
			ast_list_handle_children_changed(s, parent)
		} else if parent.children_length >= 3 {
			// invariant: carry.list_height + 1 == parent.list_height
			if at_end do carry = ast_list_create23(s, ast_list_unappend_child(s, parent), carry, nil)
			else do carry = ast_list_create23(s, carry, ast_list_unprepend_child(s, parent), nil)
		} else {
			if at_end do ast_list_append_child_of_same_height(s, parent, carry)
			else do ast_list_prepend_child_of_same_height(s, parent, carry)
			carry = nil
		}
	}
	if carry == nil do return list
	return ast_list_create23(s, list, carry, nil) if at_end else ast_list_create23(s, carry, list, nil)
}
