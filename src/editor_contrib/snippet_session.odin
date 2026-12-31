// Ported from vscode/src/vs/editor/contrib/snippet/browser/snippetSession.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:mem/virtual"
import "core:slice"
import "core:time"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"

@(private = "file")
Decoration_Kind :: enum u8 {
	Active,
	Inactive,
	Active_Final,
	Inactive_Final,
}

@(private = "file")
decoration_options: [Decoration_Kind]^ec.Model_Decoration_Options

// Part of `register_snippet`.
@(private)
snippet_session_register_decorations :: proc() {
	decoration_options = {
		.Active         = ec.model_decoration_options_register({description = "snippet-placeholder-1", stickiness = .Always_Grows_When_Typing_At_Edges, class_name = "snippet-placeholder"}),
		.Inactive       = ec.model_decoration_options_register({description = "snippet-placeholder-2", stickiness = .Never_Grows_When_Typing_At_Edges, class_name = "snippet-placeholder"}),
		.Active_Final   = ec.model_decoration_options_register({description = "snippet-placeholder-3", stickiness = .Never_Grows_When_Typing_At_Edges, class_name = "finish-snippet-placeholder"}),
		.Inactive_Final = ec.model_decoration_options_register({description = "snippet-placeholder-4", stickiness = .Never_Grows_When_Typing_At_Edges, class_name = "finish-snippet-placeholder"}),
	}
}

@(private = "file")
options_of :: proc(placeholder: ^Snippet_Marker, active: bool) -> ^ec.Model_Decoration_Options {
	if snippet_placeholder_is_final_tabstop(placeholder) do return decoration_options[.Active_Final if active else .Inactive_Final]
	return decoration_options[.Active if active else .Inactive]
}

// The placeholders of one inserted snippet and the decorations that follow them. Lives in the arena of its session.
@(private = "file")
One_Snippet :: struct {
	editor:                  ^eb.Code_Editor,
	snippet:                 ^Textmate_Snippet,
	line_leading_whitespace: string16,
	allocator:               runtime.Allocator,
	decorations:             base.Js_Map(^Snippet_Marker, string), // ids, valid with `has_decorations`
	has_decorations:         bool,
	groups:                  [][]^Snippet_Marker, // placeholders with the same index
	groups_idx:              int,
	offset:                  int, // -1: not inserted yet
	nesting_level:           f64,
}

@(private = "file")
one_snippet_create :: proc(editor: ^eb.Code_Editor, snippet: ^Textmate_Snippet, line_leading_whitespace: string16, allocator: runtime.Allocator) -> ^One_Snippet {
	s := new(One_Snippet, allocator)
	s^ = {
		editor                  = editor,
		snippet                 = snippet,
		line_leading_whitespace = line_leading_whitespace,
		allocator               = allocator,
		groups                  = group_placeholders(snippet, allocator),
		groups_idx              = -1,
		offset                  = -1,
		nesting_level           = 1,
	}
	base.js_map_init(&s.decorations, allocator)
	return s
}

@(private = "file")
group_placeholders :: proc(snippet: ^Textmate_Snippet, allocator: runtime.Allocator) -> [][]^Snippet_Marker {
	groups, _ := base.arrays_group_by(snippet_placeholders(snippet), base.Comparator(^Snippet_Marker){nil, proc(_: rawptr, a, b: ^Snippet_Marker) -> int {
		return snippet_placeholder_compare_by_index(a, b)
	}}, allocator)
	return groups
}

@(private = "file")
one_snippet_dispose :: proc(s: ^One_Snippet) {
	if s.has_decorations do eb.code_editor_remove_decorations(s.editor, base.js_map_values(&s.decorations, context.temp_allocator))
	s.groups = nil
}

@(private = "file")
active_group :: proc(s: ^One_Snippet) -> []^Snippet_Marker {
	return s.groups[s.groups_idx] if s.groups_idx >= 0 && s.groups_idx < len(s.groups) else nil
}

@(private = "file")
decoration_range :: proc(s: ^One_Snippet, placeholder: ^Snippet_Marker) -> (range: ec.Range, ok: bool) {
	id := base.js_map_get(&s.decorations, placeholder) or_return
	return ec.text_model_get_decoration_range(eb.code_editor_get_model(s.editor), id)
}

// `inner` is the snippet with the placeholder; it can be nested into `s`.
@(private = "file")
add_decoration :: proc(s: ^One_Snippet, inner: ^One_Snippet, placeholder: ^Snippet_Marker, options: ^ec.Model_Decoration_Options, accessor: ^ec.Model_Decorations_Change_Accessor) {
	model := eb.code_editor_get_model(s.editor)
	offset := inner.offset + snippet_offset(inner.snippet, placeholder)
	range := ec.range_from_positions(ec.text_model_get_position_at(model, offset), ec.text_model_get_position_at(model, offset + snippet_full_len(placeholder)))
	base.js_map_set(&s.decorations, placeholder, accessor.add_decoration(accessor.data, range, options))
}

@(private = "file")
init_decorations :: proc(s: ^One_Snippet) {
	assert(s.offset != -1, "Snippet not initialized!")
	if s.has_decorations do return
	s.has_decorations = true
	eb.code_editor_change_decorations(s.editor, s, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		// create a decoration for each placeholder
		s := cast(^One_Snippet)data
		for placeholder in snippet_placeholders(s.snippet) do add_decoration(s, s, placeholder, options_of(placeholder, false), accessor)
	})
}

// Appends the selections of the placeholders. `forward` nil restores the selections of the current one.
@(private = "file")
one_snippet_move :: proc(s: ^One_Snippet, forward: Maybe(bool), out: ^[dynamic]ec.Selection) {
	model := eb.code_editor_get_model(s.editor)
	if model == nil do return
	init_decorations(s)

	// Transform placeholder text if necessary
	operations := make([dynamic]ec.Identified_Single_Edit_Operation, context.temp_allocator)
	for placeholder in active_group(s) {
		// Check if the placeholder has a transformation
		if placeholder.transform == nil do continue
		range := decoration_range(s, placeholder) or_continue
		current_value := ec.text_model_get_value_in_range(model, range, allocator = context.temp_allocator)
		lines := base.split_lines(snippet_transform_resolve(placeholder.transform, current_value, context.temp_allocator), context.temp_allocator)
		// fix indentation for transformed lines
		for &line, i in lines do if i > 0 {
			line = ec.text_model_normalize_indentation(model, base.text_concat_utf16(context.temp_allocator, s.line_leading_whitespace, line), context.temp_allocator)
		}
		append(&operations, ec.Identified_Single_Edit_Operation{operation = {range = range, text = base.text_join(lines, ec.text_model_get_eol(model), context.temp_allocator)}})
	}
	if len(operations) > 0 do eb.code_editor_execute_edits(s.editor, "snippet.placeholderTransform", operations[:])

	could_skip_this_placeholder := false
	if direction, has_direction := forward.?; has_direction {
		if direction && s.groups_idx < len(s.groups) - 1 {
			s.groups_idx += 1
			could_skip_this_placeholder = true
		} else if !direction && s.groups_idx > 0 {
			s.groups_idx -= 1
			could_skip_this_placeholder = true
		}
		// else the selection of the current placeholder might not be accurate any more -> simply restore it
	}

	Move :: struct {
		snippet:    ^One_Snippet,
		could_skip: bool,
		selections: [dynamic]ec.Selection,
	}
	move := Move{s, could_skip_this_placeholder, {}}
	move.selections.allocator = context.temp_allocator
	eb.code_editor_change_decorations(s.editor, &move, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		move := cast(^Move)data
		s := move.snippet
		active_placeholders := make([dynamic]^Snippet_Marker, context.temp_allocator)

		// change stickiness to always grow when typing at its edges because these decorations represent the currently active tabstop.
		// Special case #1: reaching the final tabstop
		// Special case #2: placeholders enclosing active placeholders
		for placeholder in active_group(s) {
			range, has_range := decoration_range(s, placeholder)

			// consider to skip this placeholder index when the decoration range is empty but when the placeholder wasn't. that's a strong
			// hint that the placeholder has been deleted. (all placeholder must match this)
			move.could_skip = move.could_skip && has_placeholder_been_collapsed(s, placeholder)
			if !has_range do continue

			append(&move.selections, ec.selection_create(range.start_line_number, range.start_column, range.end_line_number, range.end_column))
			accessor.change_decoration_options(accessor.data, base.js_map_get(&s.decorations, placeholder), options_of(placeholder, true))
			append(&active_placeholders, placeholder)

			for enclosing in snippet_enclosing_placeholders(placeholder, context.temp_allocator) {
				id := base.js_map_get(&s.decorations, enclosing) or_continue
				accessor.change_decoration_options(accessor.data, id, options_of(enclosing, true))
				append(&active_placeholders, enclosing)
			}
		}

		// change stickness to never grow when typing at its edges so that in-active tabstops never grow
		cursor: base.Js_Map_Cursor
		for placeholder, id in base.js_map_next(&s.decorations, &cursor) {
			if !slice.contains(active_placeholders[:], placeholder) do accessor.change_decoration_options(accessor.data, id, options_of(placeholder, false))
		}
	})

	if move.could_skip do one_snippet_move(s, forward, out)
	else do append(out, ..move.selections[:])
}

// A placeholder is empty when it wasn't empty when authored but when its tracking decoration is empty. This also applies to all potential
// parent placeholders
@(private = "file")
has_placeholder_been_collapsed :: proc(s: ^One_Snippet, placeholder: ^Snippet_Marker) -> bool {
	for marker := placeholder; marker != nil; marker = marker.parent {
		if marker.kind != .Placeholder do continue
		range, ok := decoration_range(s, marker)
		if (!ok || ec.range_is_empty(range)) && len(snippet_marker_to_string(marker, context.temp_allocator)) > 0 do return true
	}
	return false
}

// A snippet is trivial when it has no placeholder or only a final placeholder at its very end
@(private = "file")
is_trivial_snippet :: proc(s: ^One_Snippet) -> bool {
	placeholders := snippet_placeholders(s.snippet)
	if len(placeholders) == 0 do return true
	return len(placeholders) == 1 && snippet_placeholder_is_final_tabstop(placeholders[0]) && snippet_marker_right_most_descendant(s.snippet) == placeholders[0]
}

@(private = "file")
Possible_Selections :: struct {
	index:  f64,
	ranges: [dynamic]ec.Range,
}

// Temporary.
@(private = "file")
compute_possible_selections :: proc(s: ^One_Snippet) -> []Possible_Selections {
	result := make([dynamic]Possible_Selections, context.temp_allocator)
	groups: for group in s.groups {
		if len(group) == 0 || snippet_placeholder_is_final_tabstop(group[0]) do continue // ignore those
		possible := Possible_Selections{group[0].index, make([dynamic]ec.Range, 0, len(group), context.temp_allocator)}
		for placeholder in group {
			// one of the placeholder lost its decoration and therefore we bail out and pretend the placeholder (with its mirrors) doesn't
			// exist anymore.
			append(&possible.ranges, decoration_range(s, placeholder) or_continue groups)
		}
		append(&result, possible)
	}
	return result[:]
}

@(private = "file")
one_snippet_active_choice :: proc(s: ^One_Snippet) -> (choice: ^Snippet_Marker, range: ec.Range, ok: bool) {
	group := active_group(s)
	if !s.has_decorations || len(group) == 0 do return
	choice = snippet_placeholder_choice(group[0])
	if choice == nil do return
	range = decoration_range(s, group[0]) or_return
	return choice, range, true
}

// Takes one snippet from `others` for each active placeholder and puts it in its place.
@(private = "file")
one_snippet_merge :: proc(s: ^One_Snippet, others: ^[]^One_Snippet) {
	s.nesting_level *= 10

	Merge :: struct {
		snippet: ^One_Snippet,
		others:  ^[]^One_Snippet,
	}
	merge := Merge{s, others}
	eb.code_editor_change_decorations(s.editor, &merge, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		merge := cast(^Merge)data
		s := merge.snippet

		// For each active placeholder take one snippet and merge it in that the placeholder (can be many for `$1foo$1foo`). Because
		// everything is sorted by editor selection we can simply remove elements from the beginning of the array
		for placeholder in active_group(s) {
			nested := merge.others[0]
			merge.others^ = merge.others[1:]
			assert(nested.offset != -1)
			assert(!nested.has_decorations)

			// Massage placeholder-indicies of the nested snippet to be sorted right after the insertion point. This ensures we move
			// through the placeholders in the correct order
			all, last := snippet_placeholder_info(nested.snippet)
			index_last_placeholder := last.index
			for nested_placeholder in all {
				if snippet_placeholder_is_final_tabstop(nested_placeholder) {
					nested_placeholder.index = placeholder.index + ((index_last_placeholder + 1) / s.nesting_level)
				} else {
					nested_placeholder.index = placeholder.index + (nested_placeholder.index / s.nesting_level)
				}
			}
			snippet_replace(s.snippet, placeholder, nested.snippet.children[:])

			// Remove the placeholder at which position are inserting the snippet and also remove its decoration.
			if id, ok := base.js_map_delete(&s.decorations, placeholder); ok do accessor.remove_decoration(accessor.data, id)

			// For each *new* placeholder we create decoration to monitor how and if it grows/shrinks.
			for new_placeholder in all do add_decoration(s, nested, new_placeholder, decoration_options[.Inactive], accessor)
		}

		// Renormalize fractional placeholder indicies back to small integers. Without this, deeply nested merges (~16+ levels) lose
		// floating-point precision so distinct placeholders collapse onto the same index and produce phantom cursors. #279349
		renormalize_placeholder_indices(s)

		// Last, re-create the placeholder groups by sorting placeholders by their index.
		s.groups = group_placeholders(s.snippet, s.allocator)
	})
}

@(private = "file")
renormalize_placeholder_indices :: proc(s: ^One_Snippet) {
	placeholders := snippet_placeholders(s.snippet)
	sorted := make([dynamic]f64, context.temp_allocator)
	for placeholder in placeholders {
		if !snippet_placeholder_is_final_tabstop(placeholder) && !slice.contains(sorted[:], placeholder.index) do append(&sorted, placeholder.index)
	}
	slice.sort(sorted[:])
	for placeholder in placeholders do if !snippet_placeholder_is_final_tabstop(placeholder) {
		i, _ := slice.linear_search(sorted[:], placeholder.index)
		placeholder.index = f64(i + 1)
	}
	s.nesting_level = 1
}

@(private = "file")
plus_range :: proc(result: ^Maybe(ec.Range), range: ec.Range) {
	result^ = ec.range_plus_range(result.?, range) if result^ != nil else range
}

// ---------------------------------------------------------------------------------------------------------------------

Snippet_Session_Insert_Options :: struct {
	overwrite_before:    int,
	overwrite_after:     int,
	adjust_whitespace:   bool,
	clipboard_text:      Maybe(string16),
	overtyping_capturer: ^Overtyping_Capturer,
}

SNIPPET_SESSION_DEFAULT_OPTIONS :: Snippet_Session_Insert_Options{adjust_whitespace = true}

Snippet_Edit :: struct {
	range:           ec.Range,
	template:        string16,
	keep_whitespace: Maybe(bool),
}

Snippet_Template :: union {
	string16,
	[]Snippet_Edit,
}

// Goes through the placeholders of the snippets that were inserted at once, one per cursor.
Snippet_Session :: struct {
	refs:     int, // moving can fire events that end the session
	editor:   ^eb.Code_Editor,
	snippets: []^One_Snippet,
	arena:    virtual.Arena,
}

snippet_session_create :: proc(editor: ^eb.Code_Editor) -> ^Snippet_Session {
	s := new(Snippet_Session, runtime.heap_allocator())
	s.refs = 1
	s.editor = editor
	return s
}

snippet_session_destroy :: proc(s: ^Snippet_Session) {
	for snippet in s.snippets do one_snippet_dispose(snippet)
	release(s)
}

@(private = "file")
release :: proc(s: ^Snippet_Session) {
	s.refs -= 1
	if s.refs > 0 do return
	virtual.arena_destroy(&s.arena)
	free(s, runtime.heap_allocator())
}

// Indents the lines of a snippet like the line it goes to. `filter`: only these texts. Returns the indentation of that line, borrowed from
// the model.
snippet_session_adjust_whitespace :: proc(model: ^ec.Text_Model, position: ec.Position, adjust_indentation: bool, snippet: ^Textmate_Snippet, filter: Maybe([]^Snippet_Marker) = nil) -> string16 {
	temp := context.temp_allocator
	line := ec.text_model_get_line_content(model, position.line_number)
	line_leading_whitespace := base.get_leading_whitespace(line, 0, position.column - 1)

	// the snippet as inserted
	snippet_text: Maybe(string16)

	w := snippet_walk(snippet)
	for marker in snippet_walk_next(&w) {
		// all text elements that are not inside choice
		if marker.kind != .Text || marker.parent.kind == .Choice do continue

		// check with filter (iff provided)
		if nodes, ok := filter.?; ok && !slice.contains(nodes, marker) do continue

		lines := base.split_lines(marker.value, temp)

		if adjust_indentation {
			// adjust indentation of snippet test
			// -the snippet-start doesn't get extra-indented (lineLeadingWhitespace), only normalized
			// -all N+1 lines get extra-indented and normalized
			// -the text start get extra-indented and normalized when following a linebreak
			offset := snippet_offset(snippet, marker)
			if offset == 0 {
				// snippet start
				lines[0] = ec.text_model_normalize_indentation(model, lines[0], temp)
			} else {
				// check if text start is after a linebreak
				if snippet_text == nil do snippet_text = snippet_marker_to_string(snippet, temp)
				prev_char := base.text_char_code_at(snippet_text.?, offset - 1)
				if prev_char == '\n' || prev_char == '\r' {
					lines[0] = ec.text_model_normalize_indentation(model, base.text_concat_utf16(temp, line_leading_whitespace, lines[0]), temp)
				}
			}
			for &l, i in lines do if i > 0 {
				l = ec.text_model_normalize_indentation(model, base.text_concat_utf16(temp, line_leading_whitespace, l), temp)
			}
		}

		new_value := base.text_join(lines, ec.text_model_get_eol(model), snippet.allocator)
		if new_value != marker.value {
			snippet_replace(snippet, marker, {snippet_text_create(new_value, snippet.allocator)})
			snippet_text = nil
		}
	}
	return line_leading_whitespace
}

snippet_session_adjust_selection :: proc(model: ^ec.Text_Model, selection: ec.Selection, overwrite_before, overwrite_after: int) -> ec.Selection {
	if overwrite_before == 0 && overwrite_after == 0 do return selection
	// overwrite[Before|After] is compute using the position, not the whole selection. therefore we adjust the selection around that position
	range := ec.text_model_validate_range(model, {
		selection.position_line_number, selection.position_column - overwrite_before,
		selection.position_line_number, selection.position_column + overwrite_after,
	})
	return ec.selection_from_range(range, ec.selection_get_direction(selection))
}

@(private = "file")
variables_for :: proc(editor: ^eb.Code_Editor, options: Snippet_Session_Insert_Options) -> Snippet_Variables {
	return {
		model               = eb.code_editor_get_model(editor),
		labels              = editor.services.labels,
		workspace           = editor.services.workspace,
		clipboard_text      = options.clipboard_text,
		clipboard_spread    = eb.code_editor_get_options(editor).multi_cursor_paste == .Spread,
		overtyping_capturer = options.overtyping_capturer,
		now                 = time.now(),
	}
}

// One edit and one snippet per selection, in the order of the selections.
@(private = "file")
create_edits_and_snippets_from_selections :: proc(
	editor: ^eb.Code_Editor,
	template: string16,
	options: Snippet_Session_Insert_Options,
	enforce_final_tabstop: bool,
	allocator: runtime.Allocator,
) -> (
	edits: []ec.Identified_Single_Edit_Operation,
	snippets: []^One_Snippet,
) {
	temp := context.temp_allocator
	model := eb.code_editor_get_model(editor)
	variables := variables_for(editor, options)
	primary := eb.code_editor_get_selection(editor).?

	// know what text the overwrite[Before|After] extensions of the primary cursor have selected because only when secondary selections
	// extend to the same text we can grow them
	first_before_text := ec.text_model_get_value_in_range(model, snippet_session_adjust_selection(model, primary, options.overwrite_before, 0).range, allocator = temp)
	first_after_text := ec.text_model_get_value_in_range(model, snippet_session_adjust_selection(model, primary, 0, options.overwrite_after).range, allocator = temp)

	// remember the first non-whitespace column to decide if `keepWhitespace` should be overruled for secondary selections
	first_line_first_non_whitespace := ec.text_model_get_line_first_non_whitespace_column(model, primary.position_line_number)

	// sort selections by their start position but remeber the original index. that allows you to create correct offset-based selection logic
	// without changing the primary selection
	Indexed_Selection :: struct {
		selection: ec.Selection,
		idx:       int,
	}
	selections := eb.code_editor_get_selections(editor, temp)
	indexed := make([]Indexed_Selection, len(selections), temp)
	for selection, i in selections do indexed[i] = {selection, i}
	slice.stable_sort_by(indexed, proc(a, b: Indexed_Selection) -> bool {return ec.range_compare_ranges_using_starts(a.selection.range, b.selection.range) < 0})

	edits = make([]ec.Identified_Single_Edit_Operation, len(selections), temp)
	snippets = make([]^One_Snippet, len(selections), allocator)

	for it in indexed {
		selection, idx := it.selection, it.idx

		// extend selection with the `overwriteBefore` and `overwriteAfter` and then compare if this matches the extensions of the primary
		// selection
		extension_before := snippet_session_adjust_selection(model, selection, options.overwrite_before, 0)
		extension_after := snippet_session_adjust_selection(model, selection, 0, options.overwrite_after)
		if first_before_text != ec.text_model_get_value_in_range(model, extension_before.range, allocator = temp) do extension_before = selection
		if first_after_text != ec.text_model_get_value_in_range(model, extension_after.range, allocator = temp) do extension_after = selection

		// merge the before and after selection into one
		snippet_selection := ec.selection_set_start_position(selection, extension_before.start_line_number, extension_before.start_column)
		snippet_selection = ec.selection_set_end_position(snippet_selection, extension_after.end_line_number, extension_after.end_column)

		snippet := snippet_parser_parse(template, true, enforce_final_tabstop, allocator)

		// adjust the template string to match the indentation and whitespace rules of this insert location (can be different for each cursor)
		// happens when being asked for (default) or when this is a secondary cursor and the leading whitespace is different
		line_leading_whitespace := snippet_session_adjust_whitespace(
			model,
			ec.range_get_start_position(snippet_selection.range),
			options.adjust_whitespace || (idx > 0 && first_line_first_non_whitespace != ec.text_model_get_line_first_non_whitespace_column(model, selection.position_line_number)),
			snippet,
		)

		variables.selection = selection
		variables.selection_idx = idx
		variables.selection_count = len(indexed)
		snippet_resolve_variables(snippet, snippet_variables_resolver(&variables))

		// store snippets with the index of their originating selection. that ensures the primary cursor stays primary despite not being the
		// one with lowest start position
		edits[idx] = {
			operation  = {range = snippet_selection.range, text = snippet_marker_to_string(snippet, temp)},
			identifier = ec.Single_Edit_Operation_Identifier{idx, 0}, // mark the edit so only our undo edits will be used to generate end cursors
			is_tracked = true,
		}
		snippets[idx] = one_snippet_create(editor, snippet, base.text_clone(line_leading_whitespace, allocator), allocator)
	}
	return
}

// One edit per snippet edit, and one snippet that spans them all.
@(private = "file")
create_edits_and_snippets_from_edits :: proc(
	editor: ^eb.Code_Editor,
	snippet_edits: []Snippet_Edit,
	options: Snippet_Session_Insert_Options,
	enforce_final_tabstop: bool,
	allocator: runtime.Allocator,
) -> (
	edits: []ec.Identified_Single_Edit_Operation,
	snippets: []^One_Snippet,
) {
	temp := context.temp_allocator
	if len(snippet_edits) == 0 do return
	model := eb.code_editor_get_model(editor)
	variables := variables_for(editor, options)
	snippet := snippet_marker_create(.Snippet, allocator)

	// keep caller's original index so $CURSOR_INDEX/$CURSOR_NUMBER reflect input order, not range-sorted order
	Indexed_Edit :: struct {
		using edit: Snippet_Edit,
		idx:        int,
	}
	indexed := make([]Indexed_Edit, len(snippet_edits), temp)
	for edit, i in snippet_edits do indexed[i] = {edit, i}
	slice.stable_sort_by(indexed, proc(a, b: Indexed_Edit) -> bool {return ec.range_compare_ranges_using_starts(a.range, b.range) < 0})

	edits = make([]ec.Identified_Single_Edit_Operation, len(snippet_edits), temp)
	offset := 0
	for it, i in indexed {
		// gaps between snippet edits are appended as text nodes. this ensures placeholder-offsets are later correct
		if i > 0 {
			text_range := ec.range_from_positions(ec.range_get_end_position(indexed[i - 1].range), ec.range_get_start_position(it.range))
			text := ec.text_model_get_value_in_range(model, text_range, allocator = allocator)
			snippet_marker_append_child(snippet, snippet_text_create(text, allocator))
			offset += len(text)
		}

		// snapshot already-resolved variables so this edit's resolver only touches
		// (a) variables in the newly parsed fragment and (b) clones backfilled by
		// parseFragment into earlier placeholders sharing the same index (#206121)
		pre_existing_variables := make([dynamic]^Snippet_Marker, temp)
		before := snippet_walk(snippet)
		for marker in snippet_walk_next(&before) do if marker.kind == .Variable do append(&pre_existing_variables, marker)

		new_nodes := snippet_parser_parse_fragment(it.template, snippet)
		keep_whitespace, has_keep_whitespace := it.keep_whitespace.?
		snippet_session_adjust_whitespace(model, ec.range_get_start_position(it.range), !keep_whitespace if has_keep_whitespace else options.adjust_whitespace, snippet, new_nodes)

		variables.selection = ec.selection_from_range(it.range, .LTR)
		variables.selection_idx = it.idx
		variables.selection_count = len(indexed)
		after := snippet_walk(snippet)
		for marker in snippet_walk_next(&after) {
			if marker.kind == .Variable && !slice.contains(pre_existing_variables[:], marker) do snippet_variable_resolve(marker, snippet_variables_resolver(&variables))
		}

		snippet_text := snippet_marker_to_string(snippet, temp)
		fragment := snippet_text[min(offset, len(snippet_text)):]
		offset = len(snippet_text)

		// make edit
		edits[i] = {
			operation  = {range = it.range, text = fragment},
			identifier = ec.Single_Edit_Operation_Identifier{i, 0}, // mark the edit so only our undo edits will be used to generate end cursors
			is_tracked = true,
		}
	}

	snippet_parser_ensure_final_tabstop(snippet, enforce_final_tabstop, true)
	snippets = make([]^One_Snippet, 1, allocator)
	snippets[0] = one_snippet_create(editor, snippet, "", allocator)
	return
}

@(private = "file")
Computer_State :: struct {
	session:  ^Snippet_Session,
	snippets: []^One_Snippet,
	is_merge: bool,
	failed:   bool,
}

// The selections after the edits were made.
@(private = "file")
compute_cursor_state :: proc(data: rawptr, all_undo_edits: []ec.Valid_Edit_Operation) -> []ec.Selection {
	state := cast(^Computer_State)data
	s := state.session
	owner := context.allocator

	// Sometimes, the text buffer will remove automatic whitespace when doing any edits, so we need to look only at the undo edits relevant
	// for us. Our edits have an identifier set so that's how we can distinguish them
	undo_edits := make([dynamic]ec.Valid_Edit_Operation, 0, len(all_undo_edits), context.temp_allocator)
	for edit in all_undo_edits do if edit.identifier != nil do append(&undo_edits, edit)
	if len(undo_edits) < len(state.snippets) {
		state.failed = true
		return nil
	}
	for snippet, i in state.snippets do snippet.offset = undo_edits[i].text_change.new_position

	result := make([dynamic]ec.Selection, owner)
	if state.is_merge {
		// Trivial snippets have no placeholder or are just the final placeholder. That means they are just text insertions and we don't need
		// to merge the nested snippet into the existing snippet
		//
		// Only merge when each active placeholder occurrence has a matching nested snippet. Cursor normalization or external selection
		// changes can collapse selections, leaving fewer nested snippets than placeholder occurrences and previously crashing the merge.
		active_count := 0
		for snippet in s.snippets do active_count += len(active_group(snippet))
		if !is_trivial_snippet(state.snippets[0]) && len(state.snippets) == active_count {
			rest := state.snippets
			for snippet in s.snippets do one_snippet_merge(snippet, &rest)
			assert(len(rest) == 0)
			if snippet_session_has_placeholder(s) do move_all(s, nil, &result)
		}
	} else if snippet_session_has_placeholder(s) {
		move_all(s, true, &result)
	}

	if len(result) == 0 do for edit in undo_edits {
		end := ec.range_get_end_position(edit.range)
		append(&result, ec.selection_from_positions(end, end))
	}
	return result[:]
}

// false when the snippet could not be inserted; the session is of no use then. The template is borrowed for the call.
snippet_session_insert :: proc(s: ^Snippet_Session, template: Snippet_Template, options := SNIPPET_SESSION_DEFAULT_OPTIONS, edit_reason: ^ec.Text_Model_Edit_Source = nil) -> bool {
	if !eb.code_editor_has_model(s.editor) do return false
	allocator := virtual.arena_allocator(&s.arena)

	// make insert edit and start with first selections
	edits: []ec.Identified_Single_Edit_Operation
	switch t in template {
	case string16: edits, s.snippets = create_edits_and_snippets_from_selections(s.editor, t, options, false, allocator)
	case []Snippet_Edit: edits, s.snippets = create_edits_and_snippets_from_edits(s.editor, t, options, false, allocator)
	}
	if len(s.snippets) == 0 do return false

	state := Computer_State{session = s, snippets = s.snippets}
	ok := eb.code_editor_execute_edits(s.editor, edit_reason if edit_reason != nil else ec.edit_sources_snippet(), edits, ec.Cursor_State_Computer{&state, compute_cursor_state})
	if !ok || state.failed || s.snippets[0].offset == -1 do return false
	reveal_first_selection(s)
	return true
}

@(private = "file")
reveal_first_selection :: proc(s: ^Snippet_Session) {
	if selection, ok := eb.code_editor_get_selection(s.editor).?; ok do eb.code_editor_reveal_range(s.editor, selection.range)
}

// Inserts a snippet at the active placeholders of this one. false: see snippet_session_insert.
snippet_session_merge :: proc(s: ^Snippet_Session, template: string16, options := SNIPPET_SESSION_DEFAULT_OPTIONS) -> bool {
	if !eb.code_editor_has_model(s.editor) do return false
	edits, snippets := create_edits_and_snippets_from_selections(s.editor, template, options, true, virtual.arena_allocator(&s.arena))
	state := Computer_State{session = s, snippets = snippets, is_merge = true}
	ok := eb.code_editor_execute_edits(s.editor, "snippet", edits, ec.Cursor_State_Computer{&state, compute_cursor_state})
	return ok && !state.failed
}

snippet_session_next :: proc(s: ^Snippet_Session) {move_and_select(s, true)}

snippet_session_prev :: proc(s: ^Snippet_Session) {move_and_select(s, false)}

@(private = "file")
move_and_select :: proc(s: ^Snippet_Session, forward: bool) {
	s.refs += 1
	defer release(s)
	new_selections := make([dynamic]ec.Selection, context.temp_allocator)
	move_all(s, forward, &new_selections)
	if len(new_selections) == 0 do return
	position := ec.selection_get_position(new_selections[0])
	eb.code_editor_set_selections(s.editor, new_selections[:])
	eb.code_editor_reveal_position_in_center_if_outside_viewport(s.editor, position)
}

@(private = "file")
move_all :: proc(s: ^Snippet_Session, forward: Maybe(bool), out: ^[dynamic]ec.Selection) {
	for snippet in s.snippets do one_snippet_move(snippet, forward, out)
}

snippet_session_is_at_first_placeholder :: proc(s: ^Snippet_Session) -> bool {
	return s.snippets[0].groups_idx <= 0 || len(s.snippets[0].groups) == 0
}

snippet_session_is_at_last_placeholder :: proc(s: ^Snippet_Session) -> bool {
	return s.snippets[0].groups_idx == len(s.snippets[0].groups) - 1
}

snippet_session_has_placeholder :: proc(s: ^Snippet_Session) -> bool {
	return len(snippet_placeholders(s.snippets[0].snippet)) > 0
}

snippet_session_has_choice :: proc(s: ^Snippet_Session) -> bool {
	w := snippet_walk(s.snippets[0].snippet)
	for marker in snippet_walk_next(&w) do if marker.kind == .Choice do return true
	return false
}

// The choice at the active placeholder of the first cursor.
snippet_session_active_choice :: proc(s: ^Snippet_Session) -> (choice: ^Snippet_Marker, range: ec.Range, ok: bool) {
	return one_snippet_active_choice(s.snippets[0])
}

snippet_session_is_selection_within_placeholders :: proc(s: ^Snippet_Session) -> bool {
	if !snippet_session_has_placeholder(s) do return false

	// this means we started snippet mode with N selections and have M (N > M) selections. So one snippet is without selection -> cancel
	selections := eb.code_editor_get_selections(s.editor, context.temp_allocator)
	if len(selections) < len(s.snippets) do return false

	by_start :: proc(a, b: ec.Range) -> bool {return ec.range_compare_ranges_using_starts(a, b) < 0}

	all_possible := make([dynamic]Possible_Selections, context.temp_allocator)
	for snippet in s.snippets {
		possible := compute_possible_selections(snippet)

		// for the first snippet find the placeholder (and its ranges) that contain at least one selection. for all remaining snippets the same
		// placeholder (and their ranges) must be used.
		if len(all_possible) == 0 do for p in possible {
			slice.stable_sort_by(p.ranges[:], by_start)
			for selection in selections do if ec.range_contains_range(p.ranges[0], selection.range) {
				append(&all_possible, Possible_Selections{p.index, make([dynamic]ec.Range, context.temp_allocator)})
				break
			}
		}

		// return false if we couldn't associate a selection to this (the first) snippet
		if len(all_possible) == 0 do return false

		// add selections from 'this' snippet so that we know all selections for this placeholder
		for &all in all_possible do for p in possible do if p.index == all.index do append(&all.ranges, ..p.ranges[:])
	}

	// sort selections (and later placeholder-ranges). then walk both arrays and make sure the placeholder-ranges contain the corresponding
	// selection
	slice.stable_sort_by(selections, proc(a, b: ec.Selection) -> bool {return ec.range_compare_ranges_using_starts(a.range, b.range) < 0})

	candidates: for all in all_possible {
		if len(all.ranges) != len(selections) do continue
		slice.stable_sort_by(all.ranges[:], by_start)
		for range, i in all.ranges do if !ec.range_contains_range(range, selections[i].range) do continue candidates
		return true
	}
	return false
}

snippet_session_get_enclosing_range :: proc(s: ^Snippet_Session) -> Maybe(ec.Range) {
	result: Maybe(ec.Range)
	for snippet in s.snippets {
		cursor: base.Js_Map_Cursor
		for placeholder in base.js_map_next(&snippet.decorations, &cursor) {
			if range, ok := decoration_range(snippet, placeholder); ok do plus_range(&result, range)
		}
	}
	return result
}
