// Ported from vscode/src/vs/editor/contrib/smartSelect/browser/smartSelect.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

SMART_SELECT_CONTROLLER_ID :: "editor.contrib.smartSelectController"

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private = "file")
Selection_Ranges :: struct {
	index:  int,
	ranges: []ec.Range, // owned
}

@(private = "file")
selection_ranges_move :: proc(s: ^Selection_Ranges, forward: bool) {
	current := s.ranges[s.index]
	for index := s.index + (1 if forward else -1); index >= 0 && index < len(s.ranges); index += 1 if forward else -1 {
		s.index = index
		// if the next range equals this range, retry with next-next
		if s.ranges[index] != current do return
	}
}

@(private = "file")
Controller :: struct {
	editor:             ^eb.Code_Editor,
	state:              []Selection_Ranges, // nil: none
	selection_listener: base.Disposable,
	ignore_selection:   bool,
	runs:               [dynamic]^Run,
}

// Waits for the ranges.
@(private = "file")
Run :: struct {
	controller: ^Controller,
	forward:    bool,
	selections: []ec.Selection,
	ranges:     ^base.Promise([][]ec.Range),
	listener:   base.Disposable,
	done:       ^base.Promise(struct{}),
}

@(private = "file")
clear_state :: proc(c: ^Controller) {
	for s in c.state do delete(s.ranges, heap())
	delete(c.state, heap())
	c.state = nil
}

@(private = "file")
controller_run :: proc(c: ^Controller, forward: bool) -> ^base.Promise(struct{}) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil do return nil
	if c.state != nil {
		apply(c, forward)
		return nil
	}

	run := new(Run, heap())
	run.controller = c
	run.forward = forward
	run.selections = eb.code_editor_get_selections(c.editor, heap())
	run.done = base.promise_create(struct{})
	append(&c.runs, run)
	positions := make([]ec.Position, len(run.selections), context.temp_allocator)
	for s, i in run.selections do positions[i] = ec.selection_get_position(s)
	features := platform.services_get(c.editor.services, ec.Language_Features_Service)
	run.ranges = provide_selection_ranges(&features.selection_range_provider, model, positions, eb.code_editor_get_options(c.editor).smart_select, nil)

	finish :: proc(run: ^Run) {
		c := run.controller
		if i, ok := slice.linear_search(c.runs[:], run); ok do ordered_remove(&c.runs, i)
		base.promise_resolve(run.done, struct{}{})
		base.promise_release(run.done)
		base.promise_release(run.ranges)
		delete(run.selections, heap())
		free(run, heap())
	}
	done := base.promise_retain(run.done)
	run.listener = base.promise_then(run.ranges, run, proc(data: rawptr, ranges: [][]ec.Range, err: base.Error) {
		run := cast(^Run)data
		c, forward := run.controller, run.forward
		set_state(c, run, ranges)
		finish(run)
		apply(c, forward)
	}, proc(data: rawptr) {finish(cast(^Run)data)})
	return done
}

@(private = "file")
set_state :: proc(c: ^Controller, run: ^Run, all_ranges: [][]ec.Range) {
	// invalid result
	if len(all_ranges) == 0 || len(all_ranges) != len(run.selections) do return
	// invalid editor state
	if !eb.code_editor_has_model(c.editor) do return
	if !ec.selection_selections_arr_equal(eb.code_editor_get_selections(c.editor, context.temp_allocator), run.selections) do return

	clear_state(c)
	c.state = make([]Selection_Ranges, len(all_ranges), heap())
	for ranges, i in all_ranges {
		selection := run.selections[i].range
		kept := make([dynamic]ec.Range, 0, len(ranges) + 1, heap())
		// prepend current selection
		append(&kept, selection)
		// filter ranges inside the selection
		for range in ranges {
			if ec.range_contains_position(range, ec.range_get_start_position(selection)) && ec.range_contains_position(range, ec.range_get_end_position(selection)) do append(&kept, range)
		}
		c.state[i].ranges = kept[:]
	}

	// listen to caret move and forget about state
	base.dispose(&c.selection_listener)
	c.selection_listener = base.subscribe(&c.editor.on_did_change_cursor_position, c, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		c := cast(^Controller)data
		if c.ignore_selection do return
		base.dispose(&c.selection_listener)
		clear_state(c)
	})
}

@(private = "file")
apply :: proc(c: ^Controller, forward: bool) {
	if c.state == nil do return // no state
	new_selections := make([]ec.Selection, len(c.state), context.temp_allocator)
	for &s, i in c.state {
		selection_ranges_move(&s, forward)
		new_selections[i] = ec.selection_from_range(s.ranges[s.index], .LTR)
	}
	c.ignore_selection = true
	eb.code_editor_set_selections(c.editor, new_selections)
	c.ignore_selection = false
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Provide :: struct {
	model:            ^ec.Text_Model, // nil once it is gone
	on_model_dispose: base.Disposable,
	positions:        []ec.Position,
	options:          ec.Smart_Select_Options,
	raw_ranges:       [][dynamic]ec.Range, // per position
	pending:          int,
	result:           ^base.Promise([][]ec.Range),
}

// For each position the ranges around it, from the smallest to the biggest. Arguments are borrowed for the call.
provide_selection_ranges :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Selection_Range_Provider),
	model: ^ec.Text_Model,
	positions: []ec.Position,
	options: ec.Smart_Select_Options,
	token: base.Cancellation_Token,
) -> ^base.Promise([][]ec.Range) {
	p := new(Provide, heap())
	p.model = model
	p.positions = slice.clone(positions, heap())
	p.options = options
	p.raw_ranges = make([][dynamic]ec.Range, len(positions), heap())
	for &ranges in p.raw_ranges do ranges.allocator = heap()
	p.result = base.promise_create([][]ec.Range, selection_ranges_destroy)
	p.on_model_dispose = base.subscribe(&model.on_will_dispose, p, proc(data: rawptr, _: struct{}) {
		p := cast(^Provide)data
		p.model = nil
		base.dispose(&p.on_model_dispose)
	})
	result := base.promise_retain(p.result)

	// ALWAYS have word based selection range
	words := make([dynamic]ec.Range, context.temp_allocator)
	for position, i in positions {
		clear(&words)
		word_selection_ranges(model, position, options.select_subwords, &words)
		add_ranges(p, i, words[:])
	}

	wait_for :: proc(p: ^Provide, promise: ^base.Promise([][]ec.Range)) {
		if promise == nil do return
		p.pending += 1
		base.promise_then(promise, p, proc(data: rawptr, all: [][]ec.Range, err: base.Error) {
			p := cast(^Provide)data
			if err != nil do base.on_unexpected_external_error(err)
			if len(all) == len(p.positions) do for ranges, i in all do add_ranges(p, i, ranges)
			settled(p)
		}, proc(data: rawptr) {settled(cast(^Provide)data)})
		base.promise_release(promise)
	}
	p.pending = 1
	providers := ec.language_feature_registry_all(registry, model, context.temp_allocator)
	for provider in providers do wait_for(p, provider.provide_selection_ranges(provider.data, model, p.positions, token))
	// add word selection and bracket selection when no provider exists
	if len(providers) == 0 do wait_for(p, bracket_selection_ranges(model, positions))
	settled(p)
	return result
}

@(private = "file")
add_ranges :: proc(p: ^Provide, i: int, ranges: []ec.Range) {
	for range in ranges do if ec.range_contains_position(range, p.positions[i]) do append(&p.raw_ranges[i], range)
}

@(private = "file")
settled :: proc(p: ^Provide) {
	p.pending -= 1
	if p.pending > 0 do return

	result := make([][]ec.Range, len(p.positions), heap())
	if p.model != nil do for ranges, i in p.raw_ranges do result[i] = combine_ranges(p.model, ranges[:], p.options)
	base.promise_resolve(p.result, result)
	base.promise_release(p.result)
	base.dispose(&p.on_model_dispose)
	for ranges in p.raw_ranges do delete(ranges)
	delete(p.raw_ranges, heap())
	delete(p.positions, heap())
	free(p, heap())
}

@(private = "file")
combine_ranges :: proc(model: ^ec.Text_Model, raw_ranges: []ec.Range, options: ec.Smart_Select_Options) -> []ec.Range {
	if len(raw_ranges) == 0 do return nil

	// sort all by start/end position
	slice.stable_sort_by(raw_ranges, proc(a, b: ec.Range) -> bool {
		if order := ec.position_compare(ec.range_get_start_position(a), ec.range_get_start_position(b)); order != 0 do return order > 0
		return ec.position_is_before(ec.range_get_end_position(a), ec.range_get_end_position(b))
	})

	// remove ranges that don't contain the former range or that are equal to the former range
	one_ranges := make([dynamic]ec.Range, 0, len(raw_ranges), heap())
	for range in raw_ranges {
		if n := len(one_ranges); n == 0 || (ec.range_contains_range(range, one_ranges[n - 1]) && range != one_ranges[n - 1]) do append(&one_ranges, range)
	}
	if !options.select_leading_and_trailing_whitespace do return one_ranges[:]
	defer delete(one_ranges)

	// add ranges that expand trivia at line starts and ends whenever a range wraps onto the a new line
	result := make([dynamic]ec.Range, 0, len(one_ranges) * 2, heap())
	append(&result, one_ranges[0])
	for cur, i in one_ranges {
		if i == 0 do continue
		prev := one_ranges[i - 1]
		if cur.start_line_number != prev.start_line_number || cur.end_line_number != prev.end_line_number {
			// add line/block range without leading/failing whitespace
			no_whitespace := ec.range_create(
				prev.start_line_number, ec.text_model_get_line_first_non_whitespace_column(model, prev.start_line_number),
				prev.end_line_number, ec.text_model_get_line_last_non_whitespace_column(model, prev.end_line_number),
			)
			if ec.range_contains_range(no_whitespace, prev) && no_whitespace != prev && ec.range_contains_range(cur, no_whitespace) && cur != no_whitespace {
				append(&result, no_whitespace)
			}
			// add line/block range
			full := ec.range_create(prev.start_line_number, 1, prev.end_line_number, ec.text_model_get_line_max_column(model, prev.end_line_number))
			if ec.range_contains_range(full, prev) && full != no_whitespace && ec.range_contains_range(cur, full) && cur != full do append(&result, full)
		}
		append(&result, cur)
	}
	return result[:]
}

// ---------------------------------------------------------------------------------------------------------------------

// Arguments: a resource and an array of positions.
@(private = "file")
execute_selection_range_provider :: proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
	fail :: proc(message: string) -> ^base.Promise(base.Js_Value) {return base.promise_rejected(base.Js_Value, base.error_create(message))}
	if len(args) < 2 do return fail("Expected a resource and positions")
	resource: base.Uri
	switch v in args[0] {
	case base.Uri: resource = v
	case:
		text, ok := platform.command_arg_js(args, 0).(string)
		if !ok do return fail("Expected a resource")
		resource = base.uri_parse(text, allocator = context.temp_allocator)
	}
	list, is_list := platform.command_arg_js(args, 1).(^base.Js_Array)
	if !is_list do return fail("Expected positions")

	Execute :: struct {
		services:  ^platform.Services,
		positions: []ec.Position,
		reference: ^base.Promise(^ec.Resolved_Text_Editor_Model),
		ranges:    ^base.Promise([][]ec.Range),
		result:    ^base.Promise(base.Js_Value),
	}
	finish :: proc(x: ^Execute) {
		if x.ranges != nil do base.promise_release(x.ranges)
		if x.reference != nil do base.promise_release(x.reference)
		base.promise_release(x.result)
		delete(x.positions, heap())
		free(x, heap())
	}
	start :: proc(x: ^Execute, model: ^ec.Text_Model) {
		features := platform.services_get(x.services, ec.Language_Features_Service)
		x.ranges = provide_selection_ranges(&features.selection_range_provider, model, x.positions, {true, true}, nil)
		base.promise_then(x.ranges, x, proc(data: rawptr, all: [][]ec.Range, _: base.Error) {
			x := cast(^Execute)data
			allocator := platform.command_result_allocator()
			value := base.js_array_create(allocator)
			for ranges in all {
				one := base.js_array_create(allocator)
				for r in ranges {
					o := base.js_object_create(allocator)
					base.js_object_set(o, "startLineNumber", f64(r.start_line_number))
					base.js_object_set(o, "startColumn", f64(r.start_column))
					base.js_object_set(o, "endLineNumber", f64(r.end_line_number))
					base.js_object_set(o, "endColumn", f64(r.end_column))
					append(&one.items, o)
				}
				append(&value.items, one)
			}
			base.promise_resolve(x.result, value)
			finish(x)
		})
	}

	x := new(Execute, heap())
	x.services = services
	x.positions = make([]ec.Position, len(list.items), heap())
	for item, i in list.items {
		position, ok := eb.position_from_js_value(item)
		if !ok {
			delete(x.positions, heap())
			free(x, heap())
			return fail("Expected positions")
		}
		x.positions[i] = position
	}
	x.result = platform.command_result_create()
	result := base.promise_retain(x.result)

	if models := platform.services_get(services, ec.Model_Service); models != nil {
		if model := ec.model_service_get_model(models, resource); model != nil {
			start(x, model)
			return result
		}
	}
	documents := platform.services_get(services, ec.Text_Model_Service)
	if documents == nil {
		base.promise_reject(x.result, base.error_create("The document is not open"))
		finish(x)
		return result
	}
	x.reference = documents.create_model_reference(documents.data, resource)
	base.promise_then(x.reference, x, proc(data: rawptr, model: ^ec.Resolved_Text_Editor_Model, err: base.Error) {
		x := cast(^Execute)data
		if err != nil {
			base.promise_reject(x.result, err)
			finish(x)
		} else {
			start(x, model.text_editor_model)
		}
	}, proc(data: rawptr) {finish(cast(^Execute)data)})
	return result
}

register_smart_select :: proc() {
	eb.register_editor_contribution(SMART_SELECT_CONTROLLER_ID, proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
		c := new(Controller, heap())
		c.editor = editor
		c.runs.allocator = heap()
		return {data = c, dispose = proc(data: rawptr) {
			c := cast(^Controller)data
			for len(c.runs) > 0 do base.dispose(&c.runs[len(c.runs) - 1].listener)
			delete(c.runs)
			base.dispose(&c.selection_listener)
			clear_state(c)
			free(c, heap())
		}}
	}, .Lazy)

	register :: proc(id, label, mnemonic: string, order: f64, arrow: base.Key_Code, run: eb.Editor_Command_Runner) {
		eb.register_editor_action({
			id        = id,
			label     = label,
			kb_opts   = {{
				kb_expr = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS),
				primary = base.KEY_MOD_SHIFT | base.KEY_MOD_ALT | u32(arrow),
				mac     = platform.Platform_Keys {
					primary   = base.KEY_MOD_CTRL_CMD | base.KEY_MOD_WIN_CTRL | base.KEY_MOD_SHIFT | u32(arrow),
					secondary = {base.KEY_MOD_WIN_CTRL | base.KEY_MOD_SHIFT | u32(arrow)},
				},
				weight  = int(platform.Keybinding_Weight.Editor_Contrib),
			}},
			menu_opts = {{menu_id = platform.MENU_MENUBAR_SELECTION_MENU, group = "1_basic", title = label, mnemonic_title = mnemonic, order = order}},
		}, nil, run)
	}
	register("editor.action.smartSelect.expand", "Expand Selection", "&&Expand Selection", 2, .Right_Arrow, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		c := cast(^Controller)eb.code_editor_get_contribution(editor, SMART_SELECT_CONTROLLER_ID)
		return controller_run(c, true) if c != nil else nil
	})
	register("editor.action.smartSelect.shrink", "Shrink Selection", "&&Shrink Selection", 3, .Left_Arrow, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		c := cast(^Controller)eb.code_editor_get_contribution(editor, SMART_SELECT_CONTROLLER_ID)
		return controller_run(c, false) if c != nil else nil
	})
	// renamed command id
	_ = platform.commands_registry_register_command_alias("editor.action.smartSelect.grow", "editor.action.smartSelect.expand")
	_ = platform.commands_registry_register_command("_executeSelectionRangeProvider", nil, execute_selection_range_provider)
}
