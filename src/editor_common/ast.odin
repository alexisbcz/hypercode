// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/ast.ts (MIT)
//
// The nodes of the bracket tree. Upstream has a class per kind; here one struct of 48 bytes holds them all. Nodes live in an
// Ast_Store. A node that is no longer used is not freed on its own: when half of a store is garbage, the tree is copied to a
// new one (bracket_pairs_tree.odin).
package editor_common

import "base:runtime"

Ast_Node_Kind :: enum u8 {
	Text,
	Bracket,
	Pair,
	Unexpected_Closing_Bracket,
	List,
}

AST_NO_INDENTATION :: int(max(i32))

Ast_Node :: struct {
	length:                      Length,
	missing_opening_bracket_ids: Small_Immutable_Set, // of closing brackets inside that nothing inside opens
	kind:                        Ast_Node_Kind,
	list_height:                 u8, // 0 for all other kinds
	children_length:             u8, // lists: 0 (the empty document), 2 or 3; pairs: 3, of which some may be nil
	immutable:                   bool, // lists only: shared between trees
	cached_min_indentation:      i32, // lists only; -1 = unknown
	using data:                  struct #raw_union {
		children:     [3]^Ast_Node, // lists, and pairs as opening bracket, child, closing bracket
		using bracket: struct {
			bracket_info: Bracket_Kind,
			bracket_ids:  Small_Immutable_Set,
		},
	},
}
#assert(size_of(Ast_Node) <= 56)

// #region Store

@(private = "file")
NODES_PER_BLOCK :: 512
@(private = "file")
SMALL_TEXT_COLUMNS :: 60

Ast_Store :: struct {
	blocks:    [dynamic]^[NODES_PER_BLOCK]Ast_Node,
	used:      int, // nodes ever handed out
	small:     [2][SMALL_TEXT_COLUMNS]^Ast_Node, // texts by lines and columns; they carry no state, so trees share them
	sets:      ^Small_Immutable_Sets, // borrowed
	allocator: runtime.Allocator,
}

ast_store_init :: proc(s: ^Ast_Store, sets: ^Small_Immutable_Sets, allocator := context.allocator) {
	s^ = {sets = sets, allocator = allocator}
	s.blocks.allocator = allocator
}

ast_store_destroy :: proc(s: ^Ast_Store) {
	for block in s.blocks do free(block, s.allocator)
	delete(s.blocks)
	s^ = {}
}

@(private = "file")
new_node :: proc(s: ^Ast_Store) -> ^Ast_Node {
	at := s.used % NODES_PER_BLOCK
	if at == 0 do append(&s.blocks, new([NODES_PER_BLOCK]Ast_Node, s.allocator))
	s.used += 1
	return &s.blocks[len(s.blocks) - 1][at]
}

// Copies a tree into a store. Bracket nodes belong to the tokens and are shared.
ast_node_deep_clone :: proc(s: ^Ast_Store, node: ^Ast_Node) -> ^Ast_Node {
	if node == nil || node.kind == .Bracket do return node
	if node.kind == .Text do return ast_text_create(s, node.length)
	n := new_node(s)
	n^ = node^
	if node.kind == .List || node.kind == .Pair {
		for i in 0 ..< int(node.children_length) do n.children[i] = ast_node_deep_clone(s, node.children[i])
	}
	return n
}

// #endregion

ast_text_create :: proc(s: ^Ast_Store, length: Length) -> ^Ast_Node {
	l := length_to_obj(length)
	is_small := l.line_count < 2 && l.column_count < SMALL_TEXT_COLUMNS
	if is_small && s.small[l.line_count][l.column_count] != nil do return s.small[l.line_count][l.column_count]
	n := new_node(s)
	n.kind = .Text
	n.length = length
	if is_small do s.small[l.line_count][l.column_count] = n
	return n
}

ast_invalid_bracket_create :: proc(s: ^Ast_Store, closing_brackets: Small_Immutable_Set, length: Length) -> ^Ast_Node {
	n := new_node(s)
	n.kind = .Unexpected_Closing_Bracket
	n.length = length
	n.missing_opening_bracket_ids = closing_brackets
	return n
}

// child and closing_bracket may be nil.
ast_pair_create :: proc(s: ^Ast_Store, opening_bracket, child, closing_bracket: ^Ast_Node) -> ^Ast_Node {
	n := new_node(s)
	n.kind = .Pair
	n.children_length = 3
	n.children = {opening_bracket, child, closing_bracket}
	n.length = opening_bracket.length
	if child != nil {
		n.length = length_add(n.length, child.length)
		n.missing_opening_bracket_ids = child.missing_opening_bracket_ids
	}
	if closing_bracket != nil do n.length = length_add(n.length, closing_bracket.length)
	return n
}

ast_list_create_empty :: proc(s: ^Ast_Store) -> ^Ast_Node {
	n := new_node(s)
	n.kind = .List
	n.immutable = true
	n.cached_min_indentation = -1
	return n
}

// This list has the height of the items plus 1; all items must have the same height. item3 may be nil.
ast_list_create23 :: proc(s: ^Ast_Store, item1, item2, item3: ^Ast_Node, immutable := false) -> ^Ast_Node {
	assert(item1.list_height == item2.list_height, "Invalid list heights")
	assert(item3 == nil || item1.list_height == item3.list_height, "Invalid list heights")
	n := new_node(s)
	n.kind = .List
	n.immutable = immutable
	n.list_height = item1.list_height + 1
	n.children = {item1, item2, item3}
	n.children_length = 2 if item3 == nil else 3
	update_list(s, n)
	return n
}

@(private = "file")
update_list :: proc(s: ^Ast_Store, n: ^Ast_Node) {
	length := n.children[0].length
	missing := n.children[0].missing_opening_bracket_ids
	for child in n.children[1:n.children_length] {
		length = length_add(length, child.length)
		missing = small_immutable_set_merge(s.sets, missing, child.missing_opening_bracket_ids)
	}
	n.length = length
	n.missing_opening_bracket_ids = missing
	n.cached_min_indentation = -1
}

ast_list_handle_children_changed :: proc(s: ^Ast_Store, n: ^Ast_Node) {
	assert(!n.immutable)
	update_list(s, n)
}

ast_list_to_mutable :: proc(s: ^Ast_Store, n: ^Ast_Node) -> ^Ast_Node {
	if !n.immutable do return n
	copied := new_node(s)
	copied^ = n^
	copied.immutable = false
	copied.cached_min_indentation = -1
	return copied
}

ast_list_make_last_element_mutable :: proc(s: ^Ast_Store, n: ^Ast_Node) -> ^Ast_Node {
	return make_element_mutable(s, n, int(n.children_length) - 1)
}

ast_list_make_first_element_mutable :: proc(s: ^Ast_Store, n: ^Ast_Node) -> ^Ast_Node {
	return make_element_mutable(s, n, 0)
}

@(private = "file")
make_element_mutable :: proc(s: ^Ast_Store, n: ^Ast_Node, index: int) -> ^Ast_Node {
	assert(!n.immutable)
	if n.children_length == 0 do return nil
	if child := n.children[index]; child.kind == .List do n.children[index] = ast_list_to_mutable(s, child)
	return n.children[index]
}

ast_list_append_child_of_same_height :: proc(s: ^Ast_Store, n, node: ^Ast_Node) {
	assert(!n.immutable && n.children_length == 2, "Cannot append to a full (2,3) tree node")
	n.children[2] = node
	n.children_length = 3
	update_list(s, n)
}

ast_list_unappend_child :: proc(s: ^Ast_Store, n: ^Ast_Node) -> ^Ast_Node {
	assert(!n.immutable && n.children_length == 3, "Cannot remove from a non-full (2,3) tree node")
	result := n.children[2]
	n.children[2] = nil
	n.children_length = 2
	update_list(s, n)
	return result
}

ast_list_prepend_child_of_same_height :: proc(s: ^Ast_Store, n, node: ^Ast_Node) {
	assert(!n.immutable && n.children_length == 2, "Cannot prepend to a full (2,3) tree node")
	n.children = {node, n.children[0], n.children[1]}
	n.children_length = 3
	update_list(s, n)
}

ast_list_unprepend_child :: proc(s: ^Ast_Store, n: ^Ast_Node) -> ^Ast_Node {
	assert(!n.immutable && n.children_length == 3, "Cannot remove from a non-full (2,3) tree node")
	result := n.children[0]
	n.children = {n.children[1], n.children[2], nil}
	n.children_length = 2
	update_list(s, n)
	return result
}

// Whether a node of the old tree still means the same after the brackets of open_bracket_ids.
ast_node_can_be_reused :: proc(sets: ^Small_Immutable_Sets, node: ^Ast_Node, open_bracket_ids: Small_Immutable_Set) -> bool {
	n := node
	for {
		switch n.kind {
		case .Text: return true
		case .Bracket: return false
		case .Unexpected_Closing_Bracket: return !small_immutable_set_intersects(sets, open_bracket_ids, n.missing_opening_bracket_ids)
		case .Pair:
			// Unclosed pair ast nodes only end at the end of the document or when a parent node is closed.
			// This could be improved: Only return false if some next token is neither "undefined" nor closing in this context.
			return n.children[2] != nil && !small_immutable_set_intersects(sets, open_bracket_ids, n.missing_opening_bracket_ids)
		case .List:
			// Don't reuse empty lists, or lists that would now be closed earlier.
			if n.children_length == 0 || small_immutable_set_intersects(sets, open_bracket_ids, n.missing_opening_bracket_ids) do return false
			n = n.children[n.children_length - 1]
		}
	}
}

// The smallest visible column at which a line that starts in the node has text, AST_NO_INDENTATION if there is none.
ast_node_compute_min_indentation :: proc(n: ^Ast_Node, offset: Length, text_model: ^Text_Model) -> int {
	result := AST_NO_INDENTATION
	switch n.kind {
	case .Bracket, .Unexpected_Closing_Bracket:
	case .Pair:
		if n.children[1] != nil do return ast_node_compute_min_indentation(n.children[1], length_add(offset, n.children[0].length), text_model)
	case .List:
		if n.cached_min_indentation != -1 do return int(n.cached_min_indentation)
		child_offset := offset
		for child in n.children[:n.children_length] {
			result = min(result, ast_node_compute_min_indentation(child, child_offset, text_model))
			child_offset = length_add(child_offset, child.length)
		}
		n.cached_min_indentation = i32(result)
	case .Text:
		start := length_to_obj(offset)
		// Text ast nodes don't have partial indentation (ensured by the tokenizer).
		// Thus, if this text node does not start at column 0, the first line cannot have any indentation at all.
		start_line_number := (start.line_count if start.column_count == 0 else start.line_count + 1) + 1
		end_line_number := length_get_line_count(length_add(offset, n.length)) + 1
		tab_size := text_model.options.tab_size
		for line_number in start_line_number ..= end_line_number {
			column := text_model_get_line_first_non_whitespace_column(text_model, line_number)
			if column == 0 do continue
			result = min(result, cursor_columns_visible_column_from_column(text_model_get_line_content(text_model, line_number), column, tab_size))
		}
	}
	return result
}
