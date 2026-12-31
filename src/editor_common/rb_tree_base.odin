// Ported from vscode/src/vs/editor/common/model/pieceTreeTextBuffer/rbTreeBase.ts (MIT)
//
// The red-black tree of the piece tree. Every tree has its own sentinel (`Piece_Tree_Base.sentinel`), so that trees on
// different threads share nothing.
package editor_common

Node_Color :: enum u8 {
	Black = 0,
	Red   = 1,
}

Tree_Node :: struct {
	parent, left, right: ^Tree_Node,
	color:               Node_Color,
	piece:               Piece,
	size_left:           int, // size of the left subtree (not inorder)
	lf_left:             int, // line feeds in the left subtree (not inorder)
}

@(private = "file")
sentinel_init :: proc(tree: ^Piece_Tree_Base) {
	s := &tree.sentinel
	s^ = {parent = s, left = s, right = s}
}

// Empties the tree without freeing nodes.
rb_reset :: proc(tree: ^Piece_Tree_Base) {
	sentinel_init(tree)
	tree.root = &tree.sentinel
}

// Frees every node.
rb_destroy_nodes :: proc(tree: ^Piece_Tree_Base) {
	free_subtree :: proc(tree: ^Piece_Tree_Base, node: ^Tree_Node) {
		if node == &tree.sentinel || node == nil do return
		free_subtree(tree, node.left)
		free_subtree(tree, node.right)
		free(node, tree.allocator)
	}
	free_subtree(tree, tree.root)
	rb_reset(tree)
}

rb_leftest :: proc(tree: ^Piece_Tree_Base, node: ^Tree_Node) -> ^Tree_Node {
	n := node
	for n.left != &tree.sentinel do n = n.left
	return n
}

rb_righttest :: proc(tree: ^Piece_Tree_Base, node: ^Tree_Node) -> ^Tree_Node {
	n := node
	for n.right != &tree.sentinel do n = n.right
	return n
}

// The next node in order, or the sentinel.
tree_node_next :: proc(tree: ^Piece_Tree_Base, n: ^Tree_Node) -> ^Tree_Node {
	nil_node := &tree.sentinel
	if n == nil_node do return nil_node
	if n.right != nil_node do return rb_leftest(tree, n.right)
	node := n
	for node.parent != nil_node {
		if node.parent.left == node do break
		node = node.parent
	}
	return node.parent
}

// The previous node in order, or the sentinel.
tree_node_prev :: proc(tree: ^Piece_Tree_Base, n: ^Tree_Node) -> ^Tree_Node {
	nil_node := &tree.sentinel
	if n == nil_node do return nil_node
	if n.left != nil_node do return rb_righttest(tree, n.left)
	node := n
	for node.parent != nil_node {
		if node.parent.right == node do break
		node = node.parent
	}
	return node.parent
}

@(private = "file")
calculate_size :: proc(tree: ^Piece_Tree_Base, node: ^Tree_Node) -> (size, lf: int) {
	for n := node; n != &tree.sentinel; n = n.right {
		size += n.size_left + n.piece.length
		lf += n.lf_left + n.piece.line_feed_cnt
	}
	return
}

@(private = "file")
reset_sentinel :: proc(tree: ^Piece_Tree_Base) {
	tree.sentinel.parent = &tree.sentinel
}

@(private = "file")
left_rotate :: proc(tree: ^Piece_Tree_Base, x: ^Tree_Node) {
	nil_node := &tree.sentinel
	y := x.right
	// fix size_left
	y.size_left += x.size_left + x.piece.length
	y.lf_left += x.lf_left + x.piece.line_feed_cnt
	x.right = y.left
	if y.left != nil_node do y.left.parent = x
	y.parent = x.parent
	if x.parent == nil_node do tree.root = y
	else if x.parent.left == x do x.parent.left = y
	else do x.parent.right = y
	y.left = x
	x.parent = y
}

@(private = "file")
right_rotate :: proc(tree: ^Piece_Tree_Base, y: ^Tree_Node) {
	nil_node := &tree.sentinel
	x := y.left
	y.left = x.right
	if x.right != nil_node do x.right.parent = y
	x.parent = y.parent
	// fix size_left
	y.size_left -= x.size_left + x.piece.length
	y.lf_left -= x.lf_left + x.piece.line_feed_cnt
	if y.parent == nil_node do tree.root = x
	else if y == y.parent.right do y.parent.right = x
	else do y.parent.left = x
	x.right = y
	y.parent = x
}

// Removes and frees z. Upstream keeps the detached node alive; here nothing may use z afterwards, and the search cache
// forgets it.
rb_delete :: proc(tree: ^Piece_Tree_Base, z: ^Tree_Node) {
	if tree.search_cache.node == z do tree.search_cache = {}
	unlink(tree, z)
	free(z, tree.allocator)
}

@(private = "file")
unlink :: proc(tree: ^Piece_Tree_Base, z: ^Tree_Node) {
	nil_node := &tree.sentinel
	x, y: ^Tree_Node
	if z.left == nil_node {
		y = z
		x = y.right
	} else if z.right == nil_node {
		y = z
		x = y.left
	} else {
		y = rb_leftest(tree, z.right)
		x = y.right
	}
	if y == tree.root {
		tree.root = x
		// if x is null, we are removing the only node
		x.color = .Black
		reset_sentinel(tree)
		tree.root.parent = nil_node
		return
	}
	y_was_red := y.color == .Red
	if y == y.parent.left do y.parent.left = x
	else do y.parent.right = x
	if y == z {
		x.parent = y.parent
		rb_recompute_tree_metadata(tree, x)
	} else {
		x.parent = y if y.parent == z else y.parent
		// as we make changes to x's hierarchy, update size_left of subtree first
		rb_recompute_tree_metadata(tree, x)
		y.left = z.left
		y.right = z.right
		y.parent = z.parent
		y.color = z.color
		if z == tree.root {
			tree.root = y
		} else {
			if z == z.parent.left do z.parent.left = y
			else do z.parent.right = y
		}
		if y.left != nil_node do y.left.parent = y
		if y.right != nil_node do y.right.parent = y
		// we replace z with y, so in this sub tree, the length change is z.piece.length
		y.size_left = z.size_left
		y.lf_left = z.lf_left
		rb_recompute_tree_metadata(tree, y)
	}
	if x.parent.left == x {
		new_size_left, new_lf_left := calculate_size(tree, x)
		if new_size_left != x.parent.size_left || new_lf_left != x.parent.lf_left {
			delta := new_size_left - x.parent.size_left
			lf_delta := new_lf_left - x.parent.lf_left
			x.parent.size_left = new_size_left
			x.parent.lf_left = new_lf_left
			rb_update_tree_metadata(tree, x.parent, delta, lf_delta)
		}
	}
	rb_recompute_tree_metadata(tree, x.parent)
	if y_was_red {
		reset_sentinel(tree)
		return
	}
	// RB-DELETE-FIXUP
	w: ^Tree_Node
	for x != tree.root && x.color == .Black {
		if x == x.parent.left {
			w = x.parent.right
			if w.color == .Red {
				w.color = .Black
				x.parent.color = .Red
				left_rotate(tree, x.parent)
				w = x.parent.right
			}
			if w.left.color == .Black && w.right.color == .Black {
				w.color = .Red
				x = x.parent
			} else {
				if w.right.color == .Black {
					w.left.color = .Black
					w.color = .Red
					right_rotate(tree, w)
					w = x.parent.right
				}
				w.color = x.parent.color
				x.parent.color = .Black
				w.right.color = .Black
				left_rotate(tree, x.parent)
				x = tree.root
			}
		} else {
			w = x.parent.left
			if w.color == .Red {
				w.color = .Black
				x.parent.color = .Red
				right_rotate(tree, x.parent)
				w = x.parent.left
			}
			if w.left.color == .Black && w.right.color == .Black {
				w.color = .Red
				x = x.parent
			} else {
				if w.left.color == .Black {
					w.right.color = .Black
					w.color = .Red
					left_rotate(tree, w)
					w = x.parent.left
				}
				w.color = x.parent.color
				x.parent.color = .Black
				w.left.color = .Black
				right_rotate(tree, x.parent)
				x = tree.root
			}
		}
	}
	x.color = .Black
	reset_sentinel(tree)
}

rb_fix_insert :: proc(tree: ^Piece_Tree_Base, node: ^Tree_Node) {
	x := node
	rb_recompute_tree_metadata(tree, x)
	for x != tree.root && x.parent.color == .Red {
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
					left_rotate(tree, x)
				}
				x.parent.color = .Black
				x.parent.parent.color = .Red
				right_rotate(tree, x.parent.parent)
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
					right_rotate(tree, x)
				}
				x.parent.color = .Black
				x.parent.parent.color = .Red
				left_rotate(tree, x.parent.parent)
			}
		}
	}
	tree.root.color = .Black
}

// Node length change or line feed count change.
rb_update_tree_metadata :: proc(tree: ^Piece_Tree_Base, node: ^Tree_Node, delta, line_feed_cnt_delta: int) {
	for x := node; x != tree.root && x != &tree.sentinel; x = x.parent {
		if x.parent.left == x {
			x.parent.size_left += delta
			x.parent.lf_left += line_feed_cnt_delta
		}
	}
}

rb_recompute_tree_metadata :: proc(tree: ^Piece_Tree_Base, node: ^Tree_Node) {
	x := node
	if x == tree.root do return
	// go upwards till the node whose left subtree is changed.
	for x != tree.root && x == x.parent.right do x = x.parent
	// well, it means we add a node to the end (inorder)
	if x == tree.root do return
	// x is the node whose right subtree is changed.
	x = x.parent
	size, lf := calculate_size(tree, x.left)
	delta := size - x.size_left
	lf_delta := lf - x.lf_left
	x.size_left += delta
	x.lf_left += lf_delta
	// go upwards till root. O(logN)
	for x != tree.root && (delta != 0 || lf_delta != 0) {
		if x.parent.left == x {
			x.parent.size_left += delta
			x.parent.lf_left += lf_delta
		}
		x = x.parent
	}
}
