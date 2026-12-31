// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/parser.ts (MIT)
package editor_common

@(private = "file")
Parser :: struct {
	tokenizer:              ^Bracket_Tokenizer,
	store:                  ^Ast_Store,
	reader:                 Node_Reader,
	has_old_node:           bool,
	position_mapper:        Before_Edit_Position_Mapper,
	create_immutable_lists: bool,
	items:                  [dynamic]^Ast_Node, // a stack: the items of the lists being parsed
}

// Builds the tree of the document. With old_node, the tree before the edits, it reuses and changes that tree; edits must be
// sorted and not touch each other. Immutable lists only without old_node.
parse_document :: proc(tokenizer: ^Bracket_Tokenizer, edits: []Text_Edit_Info, old_node: ^Ast_Node, create_immutable_lists: bool) -> ^Ast_Node {
	assert(old_node == nil || !create_immutable_lists, "Not supported")
	p := Parser {
		tokenizer              = tokenizer,
		store                  = tokenizer.store,
		has_old_node           = old_node != nil,
		position_mapper        = before_edit_position_mapper_create(edits),
		create_immutable_lists = create_immutable_lists,
	}
	defer delete(p.items)
	if old_node != nil do node_reader_init(&p.reader, old_node)
	defer if old_node != nil do node_reader_destroy(&p.reader)
	result := parse_list(&p, SMALL_IMMUTABLE_SET_EMPTY, 0)
	return result if result != nil else ast_list_create_empty(p.store)
}

@(private = "file")
parse_list :: proc(p: ^Parser, opened_bracket_ids: Small_Immutable_Set, level: int) -> ^Ast_Node {
	first := len(p.items)
	for {
		child := try_read_child_from_cache(p, opened_bracket_ids)
		if child == nil {
			token, ok := bracket_tokenizer_peek(p.tokenizer)
			if !ok || (token.kind == .Closing_Bracket && small_immutable_set_intersects(p.store.sets, token.bracket_ids, opened_bracket_ids)) do break
			child = parse_child(p, opened_bracket_ids, level + 1)
		}
		if child.kind == .List && child.children_length == 0 do continue
		append(&p.items, child)
	}
	// When there is no old node, all items are created from scratch and must have the same height.
	items := p.items[first:]
	result := concat23_trees(p.store, items) if p.has_old_node else concat23_trees_of_same_height(p.store, items, p.create_immutable_lists)
	resize(&p.items, first)
	return result
}

@(private = "file")
try_read_child_from_cache :: proc(p: ^Parser, opened_bracket_ids: Small_Immutable_Set) -> ^Ast_Node {
	if !p.has_old_node do return nil
	max_cacheable_length, has_change := before_edit_position_mapper_get_distance_to_next_change(&p.position_mapper, p.tokenizer.offset)
	if has_change && length_is_zero(max_cacheable_length) do return nil
	Request :: struct {
		sets:                 ^Small_Immutable_Sets,
		opened_bracket_ids:   Small_Immutable_Set,
		max_cacheable_length: Length,
		has_change:           bool,
	}
	request := Request{p.store.sets, opened_bracket_ids, max_cacheable_length, has_change}
	offset := before_edit_position_mapper_get_offset_before_change(&p.position_mapper, p.tokenizer.offset)
	cached := node_reader_read_longest_node_at(&p.reader, offset, &request, proc(data: rawptr, node: ^Ast_Node) -> bool {
		r := (^Request)(data)
		// The edit could extend the ending token, thus we cannot re-use nodes that touch the edit.
		// If there is no edit anymore, we can re-use the node in any case.
		if r.has_change && node.length >= r.max_cacheable_length do return false // Either the node contains edited text or touches edited text.
		return ast_node_can_be_reused(r.sets, node, r.opened_bracket_ids)
	})
	if cached != nil do bracket_tokenizer_skip(p.tokenizer, cached.length)
	return cached
}

@(private = "file")
parse_child :: proc(p: ^Parser, opened_bracket_ids: Small_Immutable_Set, level: int) -> ^Ast_Node {
	token, _ := bracket_tokenizer_read(p.tokenizer)
	if token.kind == .Closing_Bracket do return ast_invalid_bracket_create(p.store, token.bracket_ids, token.length)
	if token.kind == .Text do return token.ast_node
	// To prevent stack overflows
	if level > 300 do return ast_text_create(p.store, token.length)

	set := small_immutable_set_merge(p.store.sets, opened_bracket_ids, token.bracket_ids)
	child := parse_list(p, set, level + 1)
	next, ok := bracket_tokenizer_peek(p.tokenizer)
	if ok && next.kind == .Closing_Bracket &&
	   (next.bracket_id == token.bracket_id || small_immutable_set_intersects(p.store.sets, next.bracket_ids, token.bracket_ids)) {
		_, _ = bracket_tokenizer_read(p.tokenizer)
		return ast_pair_create(p.store, token.ast_node, child, next.ast_node)
	}
	return ast_pair_create(p.store, token.ast_node, child, nil)
}
