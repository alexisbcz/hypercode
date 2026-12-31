// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/nodeReader.ts (MIT)
package editor_common

import "core:slice"

// Finds nodes in a tree by offset. Offsets must not decrease from call to call.
Node_Reader :: struct {
	path:        [dynamic]Node_Reader_Entry, // from the root to the next node
	last_offset: Length,
}

@(private)
Node_Reader_Entry :: struct {
	node:   ^Ast_Node,
	offset: Length,
	index:  int, // in the parent
}

node_reader_init :: proc(r: ^Node_Reader, node: ^Ast_Node, allocator := context.allocator) {
	r^ = {}
	r.path.allocator = allocator
	append(&r.path, Node_Reader_Entry{node = node})
}

node_reader_destroy :: proc(r: ^Node_Reader) {
	delete(r.path)
}

// Returns the longest node at offset that satisfies the predicate, nil if there is none.
node_reader_read_longest_node_at :: proc(r: ^Node_Reader, offset: Length, data: rawptr, predicate: proc(data: rawptr, node: ^Ast_Node) -> bool) -> ^Ast_Node {
	assert(offset >= r.last_offset, "Invalid offset")
	r.last_offset = offset

	// Find the longest node of all those that are closest to the current offset.
	for len(r.path) > 0 {
		current := slice.last(r.path[:])
		if offset < current.offset do return nil // The next best node is not here yet. The reader must advance before a cached node is hit.
		if current.offset < offset && length_add(current.offset, current.node.length) <= offset {
			// The reader is after the current node.
			next_node_after_current(r)
			continue
		}
		if current.offset == offset && predicate(data, current.node) {
			next_node_after_current(r)
			return current.node
		}
		// The reader is somewhere in the current node, or the node was not accepted: look at its first child.
		index := next_child_index(current.node, -1)
		if index != -1 {
			append(&r.path, Node_Reader_Entry{current.node.children[index], current.offset, index})
			continue
		}
		next_node_after_current(r)
		if current.offset == offset do return nil
	}
	return nil
}

// Navigates to the longest node that immediately follows the current node.
@(private = "file")
next_node_after_current :: proc(r: ^Node_Reader) {
	for {
		current := pop(&r.path)
		if len(r.path) == 0 do return // We just popped the root node, there is no next node.
		// Parent is not nil, because the root has no index
		parent := slice.last(r.path[:]).node
		index := next_child_index(parent, current.index)
		if index != -1 {
			append(&r.path, Node_Reader_Entry{parent.children[index], length_add(current.offset, current.node.length), index})
			return
		}
		// We fully consumed the parent. Current node is now parent, so call next_node_after_current again
	}
}

@(private = "file")
next_child_index :: proc(node: ^Ast_Node, current: int) -> int {
	for i in current + 1 ..< int(node.children_length) do if node.children[i] != nil do return i
	return -1
}
