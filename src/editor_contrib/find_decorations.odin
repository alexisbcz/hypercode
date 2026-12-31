// Ported from vscode/src/vs/editor/contrib/find/browser/findDecorations.ts (MIT)
package editor_contrib

import "core:math"
import "core:slice"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
Options :: struct {
	current_match, match, match_no_overview, match_only_overview, range_highlight, scope: ^ec.Model_Decoration_Options,
}
@(private = "file")
options: Options

@(private = "file")
options_init :: proc() {
	if options.match != nil do return
	ruler := new_clone(ec.Model_Decoration_Overview_Ruler_Options{
		color    = platform.theme_color_from_id(platform.OVERVIEW_RULER_FIND_MATCH_FOREGROUND),
		position = .Center,
	}, editing_heap())
	minimap := new_clone(ec.Model_Decoration_Minimap_Options{color = platform.theme_color_from_id(platform.MINIMAP_FIND_MATCH), position = .Inline}, editing_heap())
	options = {
		current_match = ec.model_decoration_options_register({
			description       = "current-find-match",
			stickiness        = .Never_Grows_When_Typing_At_Edges,
			z_index           = 13,
			class_name        = "currentFindMatch",
			inline_class_name = "currentFindMatchInline",
			show_if_collapsed = true,
			overview_ruler    = ruler,
			minimap           = minimap,
		}),
		match = ec.model_decoration_options_register({
			description       = "find-match",
			stickiness        = .Never_Grows_When_Typing_At_Edges,
			z_index           = 10,
			class_name        = "findMatch",
			inline_class_name = "findMatchInline",
			show_if_collapsed = true,
			overview_ruler    = ruler,
			minimap           = minimap,
		}),
		match_no_overview = ec.model_decoration_options_register({
			description       = "find-match-no-overview",
			stickiness        = .Never_Grows_When_Typing_At_Edges,
			class_name        = "findMatch",
			inline_class_name = "findMatchInline",
			show_if_collapsed = true,
		}),
		match_only_overview = ec.model_decoration_options_register({
			description    = "find-match-only-overview",
			stickiness     = .Never_Grows_When_Typing_At_Edges,
			overview_ruler = ruler,
		}),
		range_highlight = ec.model_decoration_options_register({
			description   = "find-range-highlight",
			stickiness    = .Never_Grows_When_Typing_At_Edges,
			class_name    = "rangeHighlight",
			is_whole_line = true,
		}),
		scope = ec.model_decoration_options_register({description = "find-scope", class_name = "findScope", is_whole_line = true}),
	}
}

// Needs an editor with a model. All ids are borrowed from the model; the slices are owned.
@(private)
Find_Decorations :: struct {
	editor:                                    ^eb.Code_Editor,
	decorations:                               []string,
	overview_ruler_approximate_decorations:    []string,
	find_scope_decoration_ids:                 []string,
	range_highlight_decoration_id:             string, // "" = none
	highlighted_decoration_id:                 string, // "" = none
	start_position:                            ec.Position,
}

@(private)
find_decorations_init :: proc(d: ^Find_Decorations, editor: ^eb.Code_Editor) {
	options_init()
	d^ = {editor = editor}
	d.start_position = eb.code_editor_get_position(editor).? or_else {1, 1}
}

@(private)
find_decorations_destroy :: proc(d: ^Find_Decorations) {
	all := make([dynamic]string, context.temp_allocator)
	append(&all, ..d.decorations)
	append(&all, ..d.overview_ruler_approximate_decorations)
	append(&all, ..d.find_scope_decoration_ids)
	if d.range_highlight_decoration_id != "" do append(&all, d.range_highlight_decoration_id)
	if len(all) > 0 && editing_has_model(d.editor) do eb.code_editor_remove_decorations(d.editor, all[:])
	find_decorations_reset(d)
}

// The model has dropped all its decorations.
@(private)
find_decorations_reset :: proc(d: ^Find_Decorations) {
	delete(d.decorations, editing_heap())
	delete(d.overview_ruler_approximate_decorations, editing_heap())
	delete(d.find_scope_decoration_ids, editing_heap())
	d.decorations, d.overview_ruler_approximate_decorations, d.find_scope_decoration_ids = nil, nil, nil
	d.range_highlight_decoration_id, d.highlighted_decoration_id = "", ""
}

@(private)
find_decorations_get_count :: proc(d: ^Find_Decorations) -> int {return len(d.decorations)}

@(private = "file")
range_of :: proc(d: ^Find_Decorations, id: string) -> Maybe(ec.Range) {
	model := eb.code_editor_get_model(d.editor)
	if model == nil do return nil
	range, ok := ec.text_model_get_decoration_range(model, id)
	return range if ok else nil
}

@(private)
find_decorations_get_find_scope :: proc(d: ^Find_Decorations) -> Maybe(ec.Range) {
	return range_of(d, d.find_scope_decoration_ids[0]) if len(d.find_scope_decoration_ids) > 0 else nil
}

// nil if there are none. In the temporary allocator.
@(private)
find_decorations_get_find_scopes :: proc(d: ^Find_Decorations) -> []ec.Range {
	scopes := make([dynamic]ec.Range, context.temp_allocator)
	for id in d.find_scope_decoration_ids do if range, ok := range_of(d, id).?; ok do append(&scopes, range)
	return scopes[:] if len(scopes) > 0 else nil
}

@(private)
find_decorations_set_start_position :: proc(d: ^Find_Decorations, position: ec.Position) {
	d.start_position = position
	find_decorations_set_current_find_match(d, nil)
}

@(private)
find_decorations_get_decoration_range_at :: proc(d: ^Find_Decorations, index: int) -> Maybe(ec.Range) {
	return range_of(d, d.decorations[index]) if index >= 0 && index < len(d.decorations) else nil
}

// 1-based; 0 = unknown, which the find widget shows as "?".
@(private)
find_decorations_get_current_matches_position :: proc(d: ^Find_Decorations, desired_range: ec.Range) -> int {
	model := eb.code_editor_get_model(d.editor)
	if model == nil do return 0
	for candidate in ec.text_model_get_decorations_in_range(model, desired_range, allocator = context.temp_allocator) {
		if candidate.options != options.match && candidate.options != options.match_no_overview && candidate.options != options.current_match do continue
		index, found := slice.linear_search(d.decorations, candidate.id)
		return index + 1 if found else 1
	}
	return 0
}

// The 1-based position of the match, 0 = none.
@(private)
find_decorations_set_current_find_match :: proc(d: ^Find_Decorations, next_match: Maybe(ec.Range)) -> int {
	Change :: struct {
		d:              ^Find_Decorations,
		new_current_id: string,
	}
	change := Change{d, ""}
	match_position := 0
	if match, ok := next_match.?; ok {
		for id, i in d.decorations {
			range, found := range_of(d, id).?
			if !found || range != match do continue
			change.new_current_id = id
			match_position = i + 1
			break
		}
	}
	if d.highlighted_decoration_id == "" && change.new_current_id == "" do return match_position
	eb.code_editor_change_decorations(d.editor, &change, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		change := cast(^Change)data
		d := change.d
		if d.highlighted_decoration_id != "" {
			accessor.change_decoration_options(accessor.data, d.highlighted_decoration_id, options.match)
			d.highlighted_decoration_id = ""
		}
		if change.new_current_id != "" {
			d.highlighted_decoration_id = change.new_current_id
			accessor.change_decoration_options(accessor.data, d.highlighted_decoration_id, options.current_match)
		}
		if d.range_highlight_decoration_id != "" {
			accessor.remove_decoration(accessor.data, d.range_highlight_decoration_id)
			d.range_highlight_decoration_id = ""
		}
		if change.new_current_id == "" do return
		range, ok := range_of(d, change.new_current_id).?
		if !ok do return
		if range.start_line_number != range.end_line_number && range.end_column == 1 {
			range.end_line_number -= 1
			range.end_column = ec.text_model_get_line_max_column(eb.code_editor_get_model(d.editor), range.end_line_number)
		}
		d.range_highlight_decoration_id = accessor.add_decoration(accessor.data, range, options.range_highlight)
	})
	return match_position
}

@(private)
find_decorations_set :: proc(d: ^Find_Decorations, find_matches: []ec.Find_Match, find_scopes: []ec.Range) {
	Change :: struct {
		d:       ^Find_Decorations,
		matches: []ec.Find_Match,
		scopes:  []ec.Range,
	}
	change := Change{d, find_matches, find_scopes}
	eb.code_editor_change_decorations(d.editor, &change, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		change := cast(^Change)data
		d := change.d
		match_options := options.match
		approximate := make([dynamic]ec.Model_Delta_Decoration, context.temp_allocator)
		if len(change.matches) > 1000 {
			// we go into a mode where the overview ruler gets "approximate" decorations
			// the reason is that the overview ruler paints all the decorations in the file and we don't want to cause freezes
			match_options = options.match_no_overview
			// approximate a distance in lines where matches should be merged
			line_count := ec.text_model_get_line_count(eb.code_editor_get_model(d.editor))
			height := max(1, f64(eb.code_editor_get_layout_info(d.editor).height))
			approximate_pixels_per_line := height / f64(line_count)
			merge_lines_delta := max(2, int(math.ceil(3 / approximate_pixels_per_line)))
			// merge decorations as much as possible
			start, end := change.matches[0].range.start_line_number, change.matches[0].range.end_line_number
			for match in change.matches[1:] {
				if end + merge_lines_delta >= match.range.start_line_number {
					end = max(end, match.range.end_line_number)
				} else {
					append(&approximate, ec.Model_Delta_Decoration{{start, 1, end, 1}, options.match_only_overview})
					start, end = match.range.start_line_number, match.range.end_line_number
				}
			}
			append(&approximate, ec.Model_Delta_Decoration{{start, 1, end, 1}, options.match_only_overview})
		}
		// Find matches
		new_matches := make([]ec.Model_Delta_Decoration, len(change.matches), context.temp_allocator)
		for match, i in change.matches do new_matches[i] = {match.range, match_options}
		replace_decorations(accessor, &d.decorations, new_matches)
		d.highlighted_decoration_id = "" // it was one of the matches
		// Overview ruler approximate decorations
		replace_decorations(accessor, &d.overview_ruler_approximate_decorations, approximate[:])
		// Range highlight
		if d.range_highlight_decoration_id != "" {
			accessor.remove_decoration(accessor.data, d.range_highlight_decoration_id)
			d.range_highlight_decoration_id = ""
		}
		// Find scope
		new_scopes := make([]ec.Model_Delta_Decoration, len(change.scopes), context.temp_allocator)
		for scope, i in change.scopes do new_scopes[i] = {scope, options.scope}
		replace_decorations(accessor, &d.find_scope_decoration_ids, new_scopes)
	})
}

@(private = "file")
replace_decorations :: proc(accessor: ^ec.Model_Decorations_Change_Accessor, ids: ^[]string, new_decorations: []ec.Model_Delta_Decoration) {
	context.allocator = editing_heap()
	old := ids^
	ids^ = accessor.delta_decorations(accessor.data, old, new_decorations)
	delete(old)
}

@(private)
find_decorations_match_before_position :: proc(d: ^Find_Decorations, position: ec.Position) -> Maybe(ec.Range) {
	if len(d.decorations) == 0 do return nil
	#reverse for id in d.decorations {
		r, ok := range_of(d, id).?
		if !ok || r.end_line_number > position.line_number do continue
		if r.end_line_number == position.line_number && r.end_column > position.column do continue
		return r
	}
	return range_of(d, d.decorations[len(d.decorations) - 1])
}

@(private)
find_decorations_match_after_position :: proc(d: ^Find_Decorations, position: ec.Position) -> Maybe(ec.Range) {
	if len(d.decorations) == 0 do return nil
	for id in d.decorations {
		r, ok := range_of(d, id).?
		if !ok || r.start_line_number < position.line_number do continue
		if r.start_line_number == position.line_number && r.start_column < position.column do continue
		return r
	}
	return range_of(d, d.decorations[0])
}
