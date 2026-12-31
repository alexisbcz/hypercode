// Ported from vscode/src/vs/editor/contrib/bracketMatching/browser/{bracketMatching.ts,bracketMatching.css} (MIT)
package editor_contrib

import "core:slice"
import "core:strings"
import "core:time"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

BRACKET_MATCHING_CONTROLLER_ID :: "editor.contrib.bracketMatchingController"

@(private = "file")
CSS :: `
.monaco-editor .bracket-match {
	box-sizing: border-box;
	background-color: var(--vscode-editorBracketMatch-background);
	border: 1px solid var(--vscode-editorBracketMatch-border);
}
`
@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("editor-contrib-bracket-matching", CSS)}

@(private = "file")
OVERVIEW_RULER_BRACKET_MATCH_FOREGROUND :: "editorOverviewRuler.bracketMatchForeground"

@(private = "file")
MAX_DURATION :: 20 * time.Millisecond

@(private = "file")
Brackets_Data :: struct {
	position:     ec.Position,
	brackets:     ec.Bracket_Range_Pair,
	has_brackets: bool,
	options:      ^ec.Model_Decoration_Options,
}

@(private = "file")
Bracket_Matching_Controller :: struct {
	editor:               ^eb.Code_Editor,
	last_brackets_data:   [dynamic]Brackets_Data, // sorted by position
	last_version_id:      int,
	decorations:          eb.Editor_Decorations_Collection,
	update_brackets_soon: base.Run_Once_Scheduler,
	store:                base.Disposable_Store,
}

@(private = "file")
options_with_overview_ruler, options_without_overview_ruler: ^ec.Model_Decoration_Options

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Bracket_Matching_Controller, editing_heap())
	c.editor = editor
	c.decorations.editor = editor
	c.last_brackets_data.allocator = editing_heap()
	c.store.items.allocator = editing_heap()
	base.run_once_scheduler_init(&c.update_brackets_soon, c, proc(data: rawptr) {update_brackets(cast(^Bracket_Matching_Controller)data)}, 50)
	schedule :: proc(c: ^Bracket_Matching_Controller) {base.run_once_scheduler_schedule(&c.update_brackets_soon)}
	schedule(c)
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_cursor_position, c, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		c := cast(^Bracket_Matching_Controller)data
		if eb.code_editor_get_options(c.editor).match_brackets != .Never do schedule(c)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_model_content, c, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		schedule(cast(^Bracket_Matching_Controller)data)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		c := cast(^Bracket_Matching_Controller)data
		clear(&c.last_brackets_data)
		schedule(c)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_model_language_configuration, c, proc(data: rawptr, _: ec.Model_Language_Configuration_Changed_Event) {
		c := cast(^Bracket_Matching_Controller)data
		clear(&c.last_brackets_data)
		schedule(c)
	}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_configuration, c, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		c := cast(^Bracket_Matching_Controller)data
		if !e.values[.Match_Brackets] do return
		eb.editor_decorations_collection_clear(&c.decorations)
		forget(c)
		schedule(c)
	}))
	base.store_add(&c.store, base.subscribe(eb.code_editor_on_did_blur_editor_widget(editor), c, proc(data: rawptr, _: struct{}) {
		schedule(cast(^Bracket_Matching_Controller)data)
	}))
	base.store_add(&c.store, base.subscribe(eb.code_editor_on_did_focus_editor_widget(editor), c, proc(data: rawptr, _: struct{}) {
		schedule(cast(^Bracket_Matching_Controller)data)
	}))
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Bracket_Matching_Controller)data
		base.store_destroy(&c.store)
		base.run_once_scheduler_destroy(&c.update_brackets_soon)
		eb.code_editor_decorations_collection_destroy(&c.decorations)
		delete(c.last_brackets_data)
		free(c, editing_heap())
	}}
}

@(private = "file")
forget :: proc(c: ^Bracket_Matching_Controller) {
	clear(&c.last_brackets_data)
	c.last_version_id = 0
}

@(private = "file")
update_brackets :: proc(c: ^Bracket_Matching_Controller) {
	if eb.code_editor_get_options(c.editor).match_brackets == .Never do return
	recompute_brackets(c)
	decorations := make([dynamic]ec.Model_Delta_Decoration, context.temp_allocator)
	for data in c.last_brackets_data do if data.has_brackets {
		append(&decorations, ec.Model_Delta_Decoration{data.brackets[0], data.options}, ec.Model_Delta_Decoration{data.brackets[1], data.options})
	}
	eb.editor_decorations_collection_set(&c.decorations, decorations[:])
}

@(private = "file")
recompute_brackets :: proc(c: ^Bracket_Matching_Controller) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil || !eb.code_editor_has_widget_focus(c.editor) {
		forget(c) // no model or no focus => no brackets!
		return
	}
	selections := eb.code_editor_get_selections(c.editor, context.temp_allocator)
	if len(selections) > 100 {
		forget(c) // no bracket matching for high numbers of selections
		return
	}
	version_id := ec.text_model_get_version_id(model)
	// use the previous data only if the model is at the same version id
	previous := slice.clone(c.last_brackets_data[:], context.temp_allocator) if c.last_version_id == version_id else nil

	positions := make([dynamic]ec.Position, context.temp_allocator)
	for selection in selections {
		// will bracket match a cursor only if the selection is collapsed
		if ec.range_is_empty(selection.range) do append(&positions, ec.range_get_start_position(selection.range))
	}
	// sort positions for `previous` cache hits
	slice.stable_sort_by(positions[:], proc(a, b: ec.Position) -> bool {return ec.position_compare(a, b) < 0})

	clear(&c.last_brackets_data)
	i := 0
	for position in positions {
		for i < len(previous) && ec.position_is_before(previous[i].position, position) do i += 1
		if i < len(previous) && previous[i].position == position {
			append(&c.last_brackets_data, previous[i])
			continue
		}
		data := Brackets_Data{position = position, options = options_with_overview_ruler}
		data.brackets, data.has_brackets = ec.bracket_pairs_text_model_part_match_bracket(model.bracket_pairs, position, MAX_DURATION)
		if !data.has_brackets && eb.code_editor_get_options(c.editor).match_brackets == .Always {
			data.brackets, data.has_brackets = ec.bracket_pairs_text_model_part_find_enclosing_brackets(model.bracket_pairs, position, MAX_DURATION)
			data.options = options_without_overview_ruler
		}
		append(&c.last_brackets_data, data)
	}
	c.last_version_id = version_id
}

@(private = "file")
jump_to_bracket :: proc(editor: ^eb.Code_Editor) {
	model := eb.code_editor_get_model(editor)
	if model == nil do return
	selections := eb.code_editor_get_selections(editor, context.temp_allocator)
	for &selection in selections {
		position := ec.range_get_start_position(selection.range)
		target := position
		// find matching brackets if position is on a bracket
		if brackets, ok := ec.bracket_pairs_text_model_part_match_bracket(model.bracket_pairs, position); ok {
			if ec.range_contains_position(brackets[1], position) do target = ec.range_get_start_position(brackets[0])
			else if ec.range_contains_position(brackets[0], position) do target = ec.range_get_start_position(brackets[1])
		} else if enclosing, is_enclosed := ec.bracket_pairs_text_model_part_find_enclosing_brackets(model.bracket_pairs, position); is_enclosed {
			// find the enclosing brackets if the position isn't on a matching bracket
			target = ec.range_get_start_position(enclosing[1])
		} else if next, has_next := ec.bracket_pairs_text_model_part_find_next_bracket(model.bracket_pairs, position); has_next {
			// no enclosing brackets, try the very first next bracket
			target = ec.range_get_start_position(next.range)
		}
		selection = ec.selection_create(target.line_number, target.column, target.line_number, target.column)
	}
	eb.code_editor_set_selections(editor, selections)
	eb.code_editor_reveal_range(editor, selections[0].range)
}

@(private = "file")
select_to_bracket :: proc(editor: ^eb.Code_Editor, select_brackets: bool) {
	model := eb.code_editor_get_model(editor)
	if model == nil do return
	result := make([dynamic]ec.Selection, context.temp_allocator)
	for selection in eb.code_editor_get_selections(editor, context.temp_allocator) {
		position := ec.range_get_start_position(selection.range)
		brackets, ok := ec.bracket_pairs_text_model_part_match_bracket(model.bracket_pairs, position)
		if !ok do brackets, ok = ec.bracket_pairs_text_model_part_find_enclosing_brackets(model.bracket_pairs, position)
		if !ok {
			next, has_next := ec.bracket_pairs_text_model_part_find_next_bracket(model.bracket_pairs, position)
			if has_next do brackets, ok = ec.bracket_pairs_text_model_part_match_bracket(model.bracket_pairs, ec.range_get_start_position(next.range))
		}
		if !ok do continue
		open, close := brackets[0], brackets[1]
		if ec.range_compare_ranges_using_starts(open, close) > 0 do open, close = close, open
		from := ec.range_get_start_position(open) if select_brackets else ec.range_get_end_position(open)
		to := ec.range_get_end_position(close) if select_brackets else ec.range_get_start_position(close)
		// select backwards if the cursor was on the closing bracket
		if ec.range_contains_position(close, position) do from, to = to, from
		append(&result, ec.selection_create(from.line_number, from.column, to.line_number, to.column))
	}
	if len(result) == 0 do return
	eb.code_editor_set_selections(editor, result[:])
	eb.code_editor_reveal_range(editor, result[0].range)
}

@(private = "file")
remove_brackets :: proc(editor: ^eb.Code_Editor, edit_source: string) {
	model := eb.code_editor_get_model(editor)
	if model == nil do return
	for selection in eb.code_editor_get_selections(editor, context.temp_allocator) {
		position := ec.selection_get_position(selection)
		brackets, ok := ec.bracket_pairs_text_model_part_match_bracket(model.bracket_pairs, position)
		if !ok do brackets, ok = ec.bracket_pairs_text_model_part_find_enclosing_brackets(model.bracket_pairs, position)
		if !ok do continue
		eb.code_editor_push_undo_stop(editor)
		eb.code_editor_execute_edits(editor, edit_source, {{range = brackets[0], text = ""}, {range = brackets[1], text = ""}})
		eb.code_editor_push_undo_stop(editor)
	}
}

@(private = "file")
select_args := [?]platform.Command_Argument{{name = "args"}}
@(private = "file")
select_metadata := platform.Command_Metadata {
	description = "Select the text inside and including the brackets or curly braces",
	args        = select_args[:],
}

register_bracket_matching :: proc() {
	platform.register_color(OVERVIEW_RULER_BRACKET_MATCH_FOREGROUND, "#A0A0A0", "Overview ruler marker color for matching brackets.")
	options_with_overview_ruler = ec.model_decoration_options_register({
		description       = "bracket-match-overview",
		stickiness        = .Never_Grows_When_Typing_At_Edges,
		class_name        = "bracket-match",
		inline_class_name = "bracket-match-inline",
		overview_ruler    = &ec.Model_Decoration_Overview_Ruler_Options {
			color    = platform.theme_color_from_id(OVERVIEW_RULER_BRACKET_MATCH_FOREGROUND),
			position = .Center,
		},
	})
	options_without_overview_ruler = ec.model_decoration_options_register({
		description       = "bracket-match-no-overview",
		stickiness        = .Never_Grows_When_Typing_At_Edges,
		class_name        = "bracket-match",
		inline_class_name = "bracket-match-inline",
	})
	eb.register_editor_contribution(BRACKET_MATCHING_CONTROLLER_ID, create, .After_First_Render)

	select_args[0].schema = eb.command_argument_schema_create(`{"type": "object", "properties": {"selectBrackets": {"type": "boolean", "default": true}}}`)
	eb.register_editor_action({
		id       = "editor.action.selectToBracket",
		label    = "Select to Bracket",
		metadata = &select_metadata,
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
		select_to_bracket(editor, editing_args_bool(args, "selectBrackets").? or_else true)
		return nil
	})
	eb.register_editor_action({
		id      = "editor.action.jumpToBracket",
		label   = "Go to Bracket",
		kb_opts = {{kb_expr = editing_editor_text_focus(), primary = editing_key({.Ctrl_Cmd, .Shift}, .Backslash), weight = EDITING_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		jump_to_bracket(editor)
		return nil
	})
	eb.register_editor_action({
		id      = "editor.action.removeBrackets",
		label   = "Remove Brackets",
		kb_opts = {{kb_expr = editing_editor_text_focus(), primary = editing_key({.Ctrl_Cmd, .Alt}, .Backspace), weight = EDITING_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		remove_brackets(editor, "editor.action.removeBrackets")
		return nil
	})
	// Go to menu
	platform.menu_registry_append_menu_command_item(platform.MENU_MENUBAR_GO_MENU, {
		group   = "5_infile_nav",
		command = {id = "editor.action.jumpToBracket", title = {text = {value = "Go to Bracket"}, mnemonic_title = "Go to &&Bracket"}},
		order   = 2,
	})
	// Theming participant to ensure bracket-match color overrides bracket pair colorization
	platform.register_theming_participant(nil, proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
		color, ok := platform.color_theme_get_color(theme, ec.EDITOR_BRACKET_MATCH_FOREGROUND).?
		if !ok do return
		// Use higher specificity to override bracket pair colorization
		// Apply color to inline class to avoid layout jumps
		rule := strings.concatenate({".monaco-editor .bracket-match-inline { color: ", base.color_to_string(color, context.temp_allocator), " !important; }"}, context.temp_allocator)
		collector.add_rule(collector.data, rule)
	})
}
