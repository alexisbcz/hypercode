// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/bracketPairsTree.ts (MIT)
package editor_common

import "base:runtime"
import "hc:base"

Bracket_Pairs_Tree :: struct {
	/*
		There are two trees:
		* The initial tree that has no token information and is used for performant initial bracket colorization.
		* The tree that used token information to detect bracket pairs.

		To prevent flickering, we only switch from the initial tree to tree with token information
		when tokenization completes.
		Since the text can be edited while background tokenization is in progress, we need to update both trees.
	*/
	initial_ast_without_tokens:     ^Ast_Node, // may be nil
	ast_with_tokens:                ^Ast_Node,
	// The queued edits since the trees were updated last; owned.
	queued_edits_for_initial:       []Text_Edit_Info,
	queued_edits:                   []Text_Edit_Info,
	store:                          Ast_Store,
	live_nodes:                     int, // about how many nodes of the store were in use after the last compaction
	brackets:                       Language_Agnostic_Bracket_Tokens,
	text_model:                     ^Text_Model,
	on_did_change:                  base.Emitter(struct{}),
	allocator:                      runtime.Allocator,
}

bracket_pairs_tree_create :: proc(model: ^Text_Model, configurations: ^Language_Configuration_Service, allocator := context.allocator) -> ^Bracket_Pairs_Tree {
	context.allocator = allocator
	t := new(Bracket_Pairs_Tree)
	t.allocator = allocator
	t.text_model = model
	language_agnostic_bracket_tokens_init(&t.brackets, configurations, allocator)
	ast_store_init(&t.store, &t.brackets.sets, allocator)

	if !tokenization_text_model_part_has_tokens(model.tokenization) {
		// There are no token information yet
		tokenizer := bracket_tokenizer_create(.Fast, model, &t.brackets, &t.store)
		t.initial_ast_without_tokens = parse_document(&tokenizer, nil, nil, true)
		t.ast_with_tokens = t.initial_ast_without_tokens
	} else if tokenization_text_model_part_get_background_tokenization_state(model.tokenization) == .Completed {
		// Skip the initial ast, as there is no flickering.
		// Directly create the tree with token information.
		t.ast_with_tokens = parse_from_text_buffer(t, nil, nil, false)
	} else {
		// We missed some token changes already, so we cannot use the fast tokenizer + delta increments
		t.initial_ast_without_tokens = parse_from_text_buffer(t, nil, nil, true)
		t.ast_with_tokens = t.initial_ast_without_tokens
	}
	t.live_nodes = t.store.used
	return t
}

bracket_pairs_tree_destroy :: proc(t: ^Bracket_Pairs_Tree) {
	base.emitter_destroy(&t.on_did_change)
	delete(t.queued_edits, t.allocator)
	delete(t.queued_edits_for_initial, t.allocator)
	ast_store_destroy(&t.store)
	language_agnostic_bracket_tokens_destroy(&t.brackets)
	free(t, t.allocator)
}

bracket_pairs_tree_did_language_change :: proc(t: ^Bracket_Pairs_Tree, language_id: string) -> bool {
	return language_agnostic_bracket_tokens_did_language_change(&t.brackets, language_id)
}

// #region TextModel events

bracket_pairs_tree_handle_did_change_background_tokenization_state :: proc(t: ^Bracket_Pairs_Tree) {
	if tokenization_text_model_part_get_background_tokenization_state(t.text_model.tokenization) != .Completed do return
	if t.initial_ast_without_tokens == nil do return
	// Clear the initial tree as we can use the tree with token information now.
	t.initial_ast_without_tokens = nil
	base.fire(&t.on_did_change, struct{}{})
}

bracket_pairs_tree_handle_did_change_tokens :: proc(t: ^Bracket_Pairs_Tree, e: Model_Tokens_Changed_Event) {
	edits := make([]Text_Edit_Info, len(e.ranges))
	defer delete(edits)
	for r, i in e.ranges {
		edits[i] = {to_length(r.from_line_number - 1, 0), to_length(r.to_line_number, 0), to_length(r.to_line_number - r.from_line_number + 1, 0)}
	}
	handle_edits(t, edits, true)
	if t.initial_ast_without_tokens == nil do base.fire(&t.on_did_change, struct{}{})
}

bracket_pairs_tree_handle_content_changed :: proc(t: ^Bracket_Pairs_Tree, change: Model_Content_Changed_Event) {
	edits := text_edit_infos_from_model_content_changes(change.changes)
	defer delete(edits)
	handle_edits(t, edits, false)
}

@(private = "file")
handle_edits :: proc(t: ^Bracket_Pairs_Tree, edits: []Text_Edit_Info, token_change: bool) {
	// Lazily queue the edits and only apply them when the tree is accessed.
	queue :: proc(queued: ^[]Text_Edit_Info, edits: []Text_Edit_Info, allocator: runtime.Allocator) {
		combined := combine_text_edit_infos(queued^, edits, allocator)
		delete(queued^, allocator)
		queued^ = combined
	}
	queue(&t.queued_edits, edits, t.allocator)
	if t.initial_ast_without_tokens != nil && !token_change do queue(&t.queued_edits_for_initial, edits, t.allocator)
}

// #endregion

@(private = "file")
flush_queue :: proc(t: ^Bracket_Pairs_Tree) {
	if len(t.queued_edits) > 0 {
		t.ast_with_tokens = parse_from_text_buffer(t, t.queued_edits, t.ast_with_tokens, false)
		delete(t.queued_edits, t.allocator)
		t.queued_edits = nil
	}
	if len(t.queued_edits_for_initial) > 0 {
		if t.initial_ast_without_tokens != nil {
			t.initial_ast_without_tokens = parse_from_text_buffer(t, t.queued_edits_for_initial, t.initial_ast_without_tokens, false)
		}
		delete(t.queued_edits_for_initial, t.allocator)
		t.queued_edits_for_initial = nil
	}
	// Collect the garbage: copy what is still in use.
	if t.store.used > 2 * t.live_nodes + 8192 {
		old := t.store
		ast_store_init(&t.store, &t.brackets.sets, t.allocator)
		same := t.initial_ast_without_tokens == t.ast_with_tokens
		t.ast_with_tokens = ast_node_deep_clone(&t.store, t.ast_with_tokens)
		t.initial_ast_without_tokens = t.ast_with_tokens if same else ast_node_deep_clone(&t.store, t.initial_ast_without_tokens)
		ast_store_destroy(&old)
		t.live_nodes = t.store.used
	}
}

@(private = "file")
parse_from_text_buffer :: proc(t: ^Bracket_Pairs_Tree, edits: []Text_Edit_Info, previous_ast: ^Ast_Node, immutable: bool) -> ^Ast_Node {
	context.allocator = t.allocator
	tokenizer := bracket_tokenizer_create(.Text_Buffer, t.text_model, &t.brackets, &t.store)
	return parse_document(&tokenizer, edits, previous_ast, immutable)
}

@(private = "file")
current_ast :: proc(t: ^Bracket_Pairs_Tree) -> ^Ast_Node {
	return t.initial_ast_without_tokens if t.initial_ast_without_tokens != nil else t.ast_with_tokens
}

// Appends the brackets that intersect or touch the range, in order.
bracket_pairs_tree_get_brackets_in_range :: proc(t: ^Bracket_Pairs_Tree, range: Range, only_colorized_brackets: bool, result: ^[dynamic]Bracket_Info) {
	flush_queue(t)
	node := current_ast(t)
	c := Collector {
		start = position_to_length(range_get_start_position(range)),
		end = position_to_length(range_get_end_position(range)),
		only_colorized_brackets = only_colorized_brackets,
		brackets = result,
	}
	defer delete(c.levels)
	collect_brackets(&c, node, LENGTH_ZERO, node.length, 0, 0, false)
}

// Appends the pairs that intersect or touch the range, ordered by their opening bracket.
bracket_pairs_tree_get_bracket_pairs_in_range :: proc(t: ^Bracket_Pairs_Tree, range: Range, include_min_indentation: bool, result: ^[dynamic]Bracket_Pair_With_Min_Indentation_Info) {
	flush_queue(t)
	node := current_ast(t)
	c := Collector {
		start = position_to_length(range_get_start_position(range)),
		end = position_to_length(range_get_end_position(range)),
		include_min_indentation = include_min_indentation,
		text_model = t.text_model,
		pairs = result,
	}
	defer delete(c.levels)
	collect_bracket_pairs(&c, node, LENGTH_ZERO, node.length, 0)
}

// Whether a closing bracket behind the position closes nothing but would close the given one.
bracket_pairs_tree_has_unmatched_closing_bracket_after :: proc(t: ^Bracket_Pairs_Tree, position: Position, opening_bracket: ^Opening_Bracket_Kind) -> bool {
	model := t.text_model
	if !tokenization_text_model_part_has_accurate_tokens_for_line(model.tokenization, text_model_get_line_count(model)) do return false
	flush_queue(t)
	token := language_agnostic_bracket_tokens_get_token(&t.brackets, opening_bracket.bracket_text, bracket_kind_language_id(opening_bracket))
	if token == nil || token.kind != .Opening_Bracket do return false

	sets := &t.brackets.sets
	if !small_immutable_set_intersects(sets, t.ast_with_tokens.missing_opening_bracket_ids, token.bracket_ids) do return false
	at := position_to_length(position)
	Visit :: struct {
		node:   ^Ast_Node,
		offset: Length,
	}
	nodes_to_visit: [dynamic]Visit
	defer delete(nodes_to_visit)
	append(&nodes_to_visit, Visit{t.ast_with_tokens, LENGTH_ZERO})
	for len(nodes_to_visit) > 0 {
		visit := pop(&nodes_to_visit)
		if visit.node.kind == .Unexpected_Closing_Bracket {
			if visit.offset >= at do return true
			continue
		}
		child_offset := visit.offset
		for i in 0 ..< int(visit.node.children_length) {
			child := visit.node.children[i]
			if child == nil do continue
			child_end := length_add(child_offset, child.length)
			if child_end >= at && small_immutable_set_intersects(sets, child.missing_opening_bracket_ids, token.bracket_ids) {
				append(&nodes_to_visit, Visit{child, child_offset})
			}
			child_offset = child_end
		}
	}
	return false
}

bracket_pairs_tree_get_first_bracket_after :: proc(t: ^Bracket_Pairs_Tree, position: Position) -> (found: Found_Bracket, ok: bool) {
	flush_queue(t)
	return first_bracket_after(current_ast(t), LENGTH_ZERO, position_to_length(position))
}

bracket_pairs_tree_get_first_bracket_before :: proc(t: ^Bracket_Pairs_Tree, position: Position) -> (found: Found_Bracket, ok: bool) {
	flush_queue(t)
	return first_bracket_before(current_ast(t), LENGTH_ZERO, position_to_length(position))
}

@(private = "file")
first_bracket_before :: proc(node: ^Ast_Node, start, position: Length) -> (found: Found_Bracket, ok: bool) {
	#partial switch node.kind {
	case .List, .Pair:
		starts: [3]Length
		offset := start
		for child, i in node.children[:node.children_length] {
			starts[i] = offset
			if child != nil do offset = length_add(offset, child.length)
		}
		#reverse for child, i in node.children[:node.children_length] {
			if child == nil || starts[i] >= position do continue
			if found, ok = first_bracket_before(child, starts[i], position); ok do return
		}
	case .Bracket:
		return {lengths_to_range(start, length_add(start, node.length)), node.bracket_info}, true
	}
	return
}

@(private = "file")
first_bracket_after :: proc(node: ^Ast_Node, start, position: Length) -> (found: Found_Bracket, ok: bool) {
	#partial switch node.kind {
	case .List, .Pair:
		offset := start
		for child in node.children[:node.children_length] {
			if child == nil do continue
			end := length_add(offset, child.length)
			if position < end {
				if found, ok = first_bracket_after(child, offset, position); ok do return
			}
			offset = end
		}
	case .Bracket:
		return {lengths_to_range(start, length_add(start, node.length)), node.bracket_info}, true
	}
	return
}

@(private = "file")
Collector :: struct {
	start, end:              Length,
	levels:                  map[string16]int, // nesting level per text of the opening bracket
	only_colorized_brackets: bool,
	brackets:                ^[dynamic]Bracket_Info,
	include_min_indentation: bool,
	text_model:              ^Text_Model,
	pairs:                   ^[dynamic]Bracket_Pair_With_Min_Indentation_Info,
}

@(private = "file")
bracket_text :: proc(node: ^Ast_Node) -> string16 {
	switch k in node.bracket_info {
	case ^Opening_Bracket_Kind: return k.bracket_text
	case ^Closing_Bracket_Kind: return k.bracket_text
	}
	return ""
}

@(private = "file")
collect_brackets :: proc(
	c: ^Collector,
	raw_node: ^Ast_Node,
	raw_start, raw_end: Length,
	raw_level, raw_nesting_level_of_equal_bracket_type: int,
	parent_pair_is_incomplete: bool,
) {
	node, start, end, level, equal_level := raw_node, raw_start, raw_end, raw_level, raw_nesting_level_of_equal_bracket_type
	if level > 200 do return

	loop: for {
		switch node.kind {
		case .Text:
			return
		case .Unexpected_Closing_Bracket:
			append(c.brackets, Bracket_Info{lengths_to_range(start, end), level - 1, 0, true})
			return
		case .Bracket:
			append(c.brackets, Bracket_Info{lengths_to_range(start, end), level - 1, equal_level - 1, parent_pair_is_incomplete})
			return
		case .List:
			for child in node.children[:node.children_length] {
				end = length_add(start, child.length)
				if start <= c.end && end >= c.start {
					if end >= c.end {
						// No child after this child in the requested window, don't recurse
						node = child
						continue loop
					}
					collect_brackets(c, child, start, end, level, 0, false)
				}
				start = end
			}
			return
		case .Pair:
			opening, closing := node.children[0], node.children[2]
			colorize := true
			if c.only_colorized_brackets && closing != nil {
				colorize = closing_bracket_kind_closes_colorized(closing.bracket_info.(^Closing_Bracket_Kind), opening.bracket_info.(^Opening_Bracket_Kind))
			}
			text := bracket_text(opening)
			level_per_bracket := c.levels[text]
			if colorize do c.levels[text] = level_per_bracket + 1

			for child in node.children {
				if child == nil do continue
				end = length_add(start, child.length)
				if start <= c.end && end >= c.start {
					if end >= c.end && child.kind != .Bracket {
						// No child after this child in the requested window, don't recurse
						node = child
						if colorize {
							level += 1
							equal_level = level_per_bracket + 1
						} else {
							equal_level = level_per_bracket
						}
						continue loop
					}
					if colorize || child.kind != .Bracket || closing == nil {
						extra := 1 if colorize else 0
						collect_brackets(c, child, start, end, level + extra, level_per_bracket + extra, closing == nil)
					}
				}
				start = end
			}
			c.levels[text] = level_per_bracket
			return
		}
	}
}

@(private = "file")
collect_bracket_pairs :: proc(c: ^Collector, node: ^Ast_Node, start, end: Length, level: int) {
	if level > 200 do return
	#partial switch node.kind {
	case .Pair:
		opening, child, closing := node.children[0], node.children[1], node.children[2]
		text := bracket_text(opening)
		level_per_bracket := c.levels[text]
		c.levels[text] = level_per_bracket + 1

		opening_end := length_add(start, opening.length)
		info := Bracket_Pair_With_Min_Indentation_Info {
			pair = {
				range = lengths_to_range(start, end),
				opening_bracket_range = lengths_to_range(start, opening_end),
				nesting_level = level,
				nesting_level_of_equal_bracket_type = level_per_bracket,
				opening_bracket_info = opening.bracket_info.(^Opening_Bracket_Kind),
			},
			min_visible_column_indentation = -1,
		}
		if closing != nil {
			info.closing_bracket_range = lengths_to_range(length_add(opening_end, child.length if child != nil else LENGTH_ZERO), end)
			info.closing_bracket_info = closing.bracket_info.(^Closing_Bracket_Kind)
		}
		if c.include_min_indentation do info.min_visible_column_indentation = ast_node_compute_min_indentation(node, start, c.text_model)
		append(c.pairs, info)

		if child != nil {
			child_end := length_add(opening_end, child.length)
			if opening_end <= c.end && child_end >= c.start do collect_bracket_pairs(c, child, opening_end, child_end, level + 1)
		}
		c.levels[text] = level_per_bracket
	case .List:
		offset := start
		for child in node.children[:node.children_length] {
			child_offset := offset
			offset = length_add(offset, child.length)
			if child_offset <= c.end && c.start <= offset do collect_bracket_pairs(c, child, child_offset, offset, level)
		}
	}
}
