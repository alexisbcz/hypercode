// Ported from vscode/src/vs/editor/contrib/folding/browser/folding.ts (MIT)
package editor_contrib

import "core:slice"
import "hc:base"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:regex"

FOLDING_CONTROLLER_ID :: "editor.contrib.folding"

@(private = "file")
CONTEXT_FOLDING_ENABLED := platform.Raw_Context_Key{key = "foldingEnabled", default_value = false}

// Chooses among the providers for a model. A nil result keeps them all; the slice is borrowed.
Folding_Range_Provider_Selector :: struct {
	data:   rawptr,
	select: proc(data: rawptr, providers: []^ec.Folding_Range_Provider, model: ^ec.Text_Model) -> []^ec.Folding_Range_Provider,
}

@(private = "file")
provider_selector: Folding_Range_Provider_Selector

folding_set_range_provider_selector :: proc(selector: Folding_Range_Provider_Selector) -> base.Disposable {
	provider_selector = selector
	return base.to_disposable(nil, proc(_: rawptr) {provider_selector = {}})
}

// Best match first, in temporary memory.
folding_get_range_providers :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model) -> []^ec.Folding_Range_Provider {
	if features == nil do return nil
	providers := ec.language_feature_registry_ordered(&features.folding_range_provider, model, allocator = context.temp_allocator)
	if provider_selector.select != nil do if selected := provider_selector.select(provider_selector.data, providers, model); selected != nil do return selected
	return providers
}

@(private = "file")
Compute :: struct {
	controller: ^Folding_Controller, // nil: cancelled
	watch:      base.Stop_Watch,
}

@(private = "file")
Waiter :: struct {
	data: rawptr,
	call: proc(data: rawptr, model: ^Folding_Model),
}

@(private = "file")
Mouse_Down_Info :: struct {
	line_number:  int,
	icon_clicked: bool,
}

Folding_Controller :: struct {
	editor:                          ^eb.Code_Editor,
	features:                        ^ec.Language_Features_Service, // may be nil
	language_configuration:          ^ec.Language_Configuration_Service,
	debounce_info:                   ^ec.Feature_Debounce_Information, // may be nil
	folding_enabled:                 platform.Context_Key,
	is_enabled:                      bool,
	use_folding_providers:           bool,
	unfold_on_click_after_end:       bool,
	restoring_view_state:            bool,
	folding_imports_by_default:      bool,
	current_model_has_folded_import: bool,
	decoration_provider:             Folding_Decoration_Provider,
	limit_reporter:                  Ranges_Limit_Reporter,
	folding_model:                   ^Folding_Model, // nil: folding is off for this model
	hidden_range_model:              ^Hidden_Range_Model,
	range_source:                    ^Folding_Range_Source,
	compute:                         ^Compute, // the one that runs
	compute_token:                   ^base.Cancellation_Token_Source,
	update_timer:                    base.Timeout_Timer,
	update_delay:                    int,
	is_update_pending:               bool,
	waiters:                         [dynamic]Waiter,
	cursor_changed_scheduler:        base.Run_Once_Scheduler,
	mouse_down_info:                 Maybe(Mouse_Down_Info),
	store:                           base.Disposable_Store,
	model_store:                     base.Disposable_Store,
}

// nil: the editor has none.
folding_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Folding_Controller {
	return cast(^Folding_Controller)eb.code_editor_get_contribution(editor, FOLDING_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Folding_Controller, editing_heap())
	c.editor = editor
	c.store.items.allocator, c.model_store.items.allocator, c.waiters.allocator = editing_heap(), editing_heap(), editing_heap()
	c.features = platform.services_get(editor.services, ec.Language_Features_Service)
	c.language_configuration = editing_language_configuration_service(editor.services)
	c.decoration_provider.editor = editor
	base.run_once_scheduler_init(&c.cursor_changed_scheduler, c, proc(data: rawptr) {reveal_cursor(cast(^Folding_Controller)data)}, 200)

	if debounces := platform.services_get(editor.services, ec.Language_Feature_Debounce_Service); debounces != nil && c.features != nil {
		c.debounce_info = ec.language_feature_debounce_service_for(debounces, &c.features.folding_range_provider, "Folding", min = 200)
	}
	read_options(c)
	c.folding_enabled = platform.raw_context_key_bind_to(CONTEXT_FOLDING_ENABLED, editor.context_key_service)
	platform.context_key_set(c.folding_enabled, c.is_enabled)

	base.store_add(&c.store, base.subscribe(&editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {on_model_changed(cast(^Folding_Controller)data)}))
	base.store_add(&c.store, base.subscribe(&editor.on_did_change_configuration, c, on_configuration_changed))
	on_model_changed(c)
	return {
		data = c,
		dispose = proc(data: rawptr) {
			c := cast(^Folding_Controller)data
			base.store_destroy(&c.store)
			leave_model(c)
			base.store_destroy(&c.model_store)
			base.timeout_timer_destroy(&c.update_timer)
			base.run_once_scheduler_destroy(&c.cursor_changed_scheduler)
			base.emitter_destroy(&c.limit_reporter.on_did_change)
			delete(c.waiters)
			free(c, editing_heap())
		},
		save_view_state = save_view_state,
		restore_view_state = restore_view_state,
	}
}

@(private = "file")
read_options :: proc(c: ^Folding_Controller) {
	o := eb.code_editor_get_options(c.editor)
	c.is_enabled = o.folding
	c.use_folding_providers = o.folding_strategy != .Indentation
	c.unfold_on_click_after_end = o.unfold_on_click_after_end_of_line
	c.folding_imports_by_default = o.folding_imports_by_default
	c.decoration_provider.show_folding_controls = o.show_folding_controls
	c.decoration_provider.show_folding_highlights = o.folding_highlight
	c.limit_reporter.limit = o.folding_maximum_regions
}

@(private = "file")
on_configuration_changed :: proc(data: rawptr, e: ec.Configuration_Changed_Event) {
	c := cast(^Folding_Controller)data
	read_options(c)
	if e.values[.Folding] do platform.context_key_set(c.folding_enabled, c.is_enabled)
	if e.values[.Folding] || e.values[.Folding_Maximum_Regions] do on_model_changed(c)
	if e.values[.Show_Folding_Controls] || e.values[.Folding_Highlight] do folding_controller_trigger_model_changed(c)
	if e.values[.Folding_Strategy] do on_folding_strategy_changed(c)
}

@(private = "file")
save_view_state :: proc(data: rawptr, allocator := context.allocator) -> base.Js_Value {
	c := cast(^Folding_Controller)data
	model := eb.code_editor_get_model(c.editor)
	if model == nil || !c.is_enabled || ec.text_model_is_too_large_for_tokenization(model) do return base.js_object_create(allocator)
	if c.folding_model == nil || c.folding_model.text_model != model do return nil // disposed ?
	state := base.js_object_create(allocator)
	if collapsed := folding_model_get_memento(c.folding_model, allocator); collapsed != nil do base.js_object_set(state, "collapsedRegions", collapsed)
	base.js_object_set(state, "lineCount", f64(ec.text_model_get_line_count(model)))
	if c.range_source != nil do base.js_object_set(state, "provider", base.js_value_clone(folding_range_source_id(c.range_source), allocator))
	base.js_object_set(state, "foldedImports", c.current_model_has_folded_import)
	return state
}

@(private = "file")
restore_view_state :: proc(data: rawptr, state: base.Js_Value) {
	c := cast(^Folding_Controller)data
	model := eb.code_editor_get_model(c.editor)
	if model == nil || !c.is_enabled || ec.text_model_is_too_large_for_tokenization(model) || c.hidden_range_model == nil do return
	object, is_object := state.(^base.Js_Object)
	if !is_object do return
	c.current_model_has_folded_import = editing_args_bool(state, "foldedImports").? or_else false
	collapsed, is_array := base.js_object_get(object, "collapsedRegions").(^base.Js_Array)
	if !is_array || len(collapsed.items) == 0 || c.folding_model == nil || c.folding_model.text_model != model do return
	c.restoring_view_state = true
	defer c.restoring_view_state = false
	folding_model_apply_memento(c.folding_model, collapsed)
}

@(private = "file")
leave_model :: proc(c: ^Folding_Controller) {
	base.store_clear(&c.model_store)
	cancel_compute(c)
	base.timeout_timer_cancel(&c.update_timer)
	base.run_once_scheduler_cancel(&c.cursor_changed_scheduler)
	c.is_update_pending = false
	c.mouse_down_info = nil
	hidden_ranges, folding_model := c.hidden_range_model, c.folding_model
	c.hidden_range_model, c.folding_model = nil, nil
	hidden_range_model_destroy(hidden_ranges) // shows its lines again
	folding_model_destroy(folding_model)
	folding_range_source_destroy(c.range_source)
	c.range_source = nil
	call_waiters(c)
}

@(private = "file")
on_model_changed :: proc(c: ^Folding_Controller) {
	leave_model(c)
	model := eb.code_editor_get_model(c.editor)
	// huge files get no view model, so they cannot support hidden areas
	if !c.is_enabled || model == nil || ec.text_model_is_too_large_for_tokenization(model) do return

	c.current_model_has_folded_import = false
	c.folding_model = folding_model_create(model, &c.decoration_provider)
	c.hidden_range_model = hidden_range_model_create(c.folding_model)
	base.store_add(&c.model_store, base.subscribe(&c.hidden_range_model.on_did_change, c, on_hidden_ranges_changes))
	c.update_delay = ec.feature_debounce_information_get(c.debounce_info, model) if c.debounce_info != nil else 200

	if c.features != nil do base.store_add(&c.model_store, base.subscribe(&c.features.folding_range_provider.on_did_change, c, proc(data: rawptr, _: int) {on_folding_strategy_changed(cast(^Folding_Controller)data)}))
	// covers model language changes as well
	base.store_add(&c.model_store, base.subscribe(&c.editor.on_did_change_model_language_configuration, c, proc(data: rawptr, _: ec.Model_Language_Configuration_Changed_Event) {on_folding_strategy_changed(cast(^Folding_Controller)data)}))
	base.store_add(&c.model_store, base.subscribe(&c.editor.on_did_change_model_content, c, proc(data: rawptr, e: ec.Model_Content_Changed_Event) {
		c := cast(^Folding_Controller)data
		e := e
		if c.hidden_range_model != nil do hidden_range_model_notify_change_model_content(c.hidden_range_model, &e)
		folding_controller_trigger_model_changed(c)
	}))
	base.store_add(&c.model_store, base.subscribe(&c.editor.on_did_change_cursor_position, c, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		c := cast(^Folding_Controller)data
		if c.hidden_range_model != nil && hidden_range_model_has_ranges(c.hidden_range_model) do base.run_once_scheduler_schedule(&c.cursor_changed_scheduler)
	}))
	base.store_add(&c.model_store, base.subscribe(&c.editor.on_mouse_down, c, on_editor_mouse_down))
	base.store_add(&c.model_store, base.subscribe(&c.editor.on_mouse_up, c, on_editor_mouse_up))
	folding_controller_trigger_model_changed(c)
}

@(private = "file")
on_folding_strategy_changed :: proc(c: ^Folding_Controller) {
	cancel_compute(c)
	folding_range_source_destroy(c.range_source)
	c.range_source = nil
	folding_controller_trigger_model_changed(c)
}

@(private = "file")
get_range_source :: proc(c: ^Folding_Controller, model: ^ec.Text_Model) -> ^Folding_Range_Source {
	if c.range_source == nil {
		providers := folding_get_range_providers(c.features, model) if c.use_folding_providers else nil
		c.range_source = folding_range_source_create(model, c.language_configuration, providers, ranges_limit_reporter(&c.limit_reporter), c, proc(data: rawptr) {folding_controller_trigger_model_changed(cast(^Folding_Controller)data)})
	}
	return c.range_source
}

// `getFoldingModel().then(call)`. `call` runs once: now if the ranges are up to date, else after the update; with nil when there
// is no folding, or it goes away. The model is valid during the call.
folding_controller_when_model :: proc(c: ^Folding_Controller, data: rawptr, call: proc(data: rawptr, model: ^Folding_Model)) {
	if c.folding_model != nil && c.is_update_pending do append(&c.waiters, Waiter{data, call})
	else do call(data, c.folding_model)
}

@(private = "file")
call_waiters :: proc(c: ^Folding_Controller) {
	if len(c.waiters) == 0 do return
	waiters := slice.clone(c.waiters[:], context.temp_allocator)
	clear(&c.waiters)
	for w in waiters do w.call(w.data, c.folding_model)
}

@(private = "file")
cancel_compute :: proc(c: ^Folding_Controller) {
	if c.compute != nil {
		c.compute.controller = nil
		c.compute = nil
	}
	token := c.compute_token
	c.compute_token = nil
	base.cancellation_token_source_destroy(token, true)
}

folding_controller_trigger_model_changed :: proc(c: ^Folding_Controller) {
	if c.folding_model == nil do return
	cancel_compute(c)
	c.is_update_pending = true
	base.timeout_timer_cancel_and_set(&c.update_timer, c, proc(data: rawptr) {
		c := cast(^Folding_Controller)data
		// null if editor has been disposed, or folding turned off
		if c.folding_model == nil || !folding_model_is_attached(c.folding_model) do return
		compute := new(Compute, editing_heap())
		compute^ = {c, base.stop_watch_create()}
		c.compute = compute
		c.compute_token = base.cancellation_token_source_create(nil)
		folding_range_source_compute(get_range_source(c, c.folding_model.text_model), base.cancellation_token_source_token(c.compute_token), compute, on_computed)
	}, f64(c.update_delay))
}

@(private = "file")
on_computed :: proc(data: rawptr, regions: ^Folding_Regions) {
	compute := cast(^Compute)data
	c, watch := compute.controller, compute.watch
	free(compute, editing_heap())
	if c == nil { // new request or cancelled in the meantime?
		folding_regions_destroy(regions)
		return
	}
	c.compute = nil
	base.cancellation_token_source_destroy(c.compute_token)
	c.compute_token = nil
	c.is_update_pending = false
	if regions != nil && c.folding_model != nil && folding_model_is_attached(c.folding_model) {
		scroll_state: Maybe(eb.Stable_Editor_Scroll_State)
		if c.folding_imports_by_default && !c.current_model_has_folded_import {
			if folding_regions_set_collapsed_all_of_type(regions, ec.FOLDING_RANGE_KIND_IMPORTS.value, true) {
				scroll_state = eb.stable_editor_scroll_state_capture(c.editor)
				c.current_model_has_folded_import = true
			}
		}
		// some cursors might have moved into hidden regions, make sure they are in expanded regions
		selections := eb.code_editor_get_selections(c.editor, context.temp_allocator)
		folding_model_update(c.folding_model, regions, folding_selected_lines(selections))
		if state, ok := scroll_state.?; ok do eb.stable_editor_scroll_state_restore(state, c.editor)
		// update debounce info
		if c.debounce_info != nil && c.folding_model != nil do c.update_delay = ec.feature_debounce_information_update(c.debounce_info, c.folding_model.text_model, base.stop_watch_elapsed(watch))
	} else do folding_regions_destroy(regions)
	if !c.is_update_pending do call_waiters(c)
}

@(private = "file")
on_hidden_ranges_changes :: proc(data: rawptr, hidden_ranges: []ec.Range) {
	c := cast(^Folding_Controller)data
	ranges := slice.clone(hidden_ranges, context.temp_allocator)
	if c.hidden_range_model != nil && len(ranges) > 0 && !c.restoring_view_state {
		selections := eb.code_editor_get_selections(c.editor, context.temp_allocator)
		if len(selections) > 0 && hidden_range_model_adjust_selections(c.hidden_range_model, selections) do eb.code_editor_set_selections(c.editor, selections)
	}
	eb.code_editor_set_hidden_areas(c.editor, ranges, c)
}

@(private = "file")
reveal_cursor :: proc(c: ^Folding_Controller) {
	folding_controller_when_model(c, c, proc(data: rawptr, model: ^Folding_Model) {
		c := cast(^Folding_Controller)data
		if model == nil || c.hidden_range_model == nil do return // folding got disabled in the meantime
		selections := eb.code_editor_get_selections(c.editor, context.temp_allocator)
		to_toggle := make([dynamic]Folding_Region, context.temp_allocator)
		for selection in selections {
			line_number := selection.selection_start_line_number
			if !hidden_range_model_is_hidden(c.hidden_range_model, line_number) do continue
			append(&to_toggle, ..folding_model_get_all_regions_at_line(model, line_number, &line_number, proc(data: rawptr, r: Folding_Region, _: int) -> bool {
				return r.is_collapsed && (cast(^int)data)^ > r.start_line_number
			}))
		}
		if len(to_toggle) == 0 do return
		folding_model_toggle_collapse_state(model, to_toggle[:])
		folding_controller_reveal(c, ec.selection_get_position(selections[0]))
	})
}

@(private = "file")
on_editor_mouse_down :: proc(data: rawptr, e: eb.Editor_Mouse_Event) {
	c := cast(^Folding_Controller)data
	c.mouse_down_info = nil
	range, has_range := e.target.range.?
	if c.hidden_range_model == nil || !has_range do return
	if !e.event.left_button && !e.event.middle_button do return

	icon_clicked := false
	#partial switch e.target.type {
	case .Gutter_Line_Decorations:
		detail, is_margin := e.target.detail.(eb.Mouse_Target_Margin_Data)
		if !is_margin || e.target.element == nil do return
		// the whitespace between the border and the real folding icon border is 4px
		if detail.offset_x - dom.offset_left(e.target.element) < 4 do return
		icon_clicked = true
	case .Content_Empty:
		detail, is_empty := e.target.detail.(eb.Mouse_Target_Content_Empty_Data)
		if !c.unfold_on_click_after_end || !hidden_range_model_has_ranges(c.hidden_range_model) || !is_empty || detail.is_after_lines do return
	case .Content_Text:
		model := eb.code_editor_get_model(c.editor)
		if !hidden_range_model_has_ranges(c.hidden_range_model) || model == nil || range.start_column != ec.text_model_get_line_max_column(model, range.start_line_number) do return
	case: return
	}
	c.mouse_down_info = Mouse_Down_Info{range.start_line_number, icon_clicked}
}

@(private = "file")
on_editor_mouse_up :: proc(data: rawptr, e: eb.Editor_Mouse_Event) {
	c := cast(^Folding_Controller)data
	info, was_down := c.mouse_down_info.?
	c.mouse_down_info = nil
	if c.folding_model == nil || !was_down do return
	range, has_range := e.target.range.?
	if !has_range || range.start_line_number != info.line_number do return
	if info.icon_clicked {
		if e.target.type != .Gutter_Line_Decorations do return
	} else {
		model := eb.code_editor_get_model(c.editor)
		if model == nil || range.start_column != ec.text_model_get_line_max_column(model, info.line_number) do return
	}

	region, found := folding_model_get_region_at_line(c.folding_model, info.line_number)
	if !found || region.start_line_number != info.line_number || !info.icon_clicked && !region.is_collapsed do return
	to_toggle := make([dynamic]Folding_Region, context.temp_allocator)
	if e.event.alt_key {
		// if any surrounding regions are folded, unfold those. Otherwise, fold all surrounding
		surrounding := folding_model_get_regions_inside(c.folding_model, nil, &region, proc(data: rawptr, other: Folding_Region, _: int) -> bool {
			region := cast(^Folding_Region)data
			return !folding_region_contained_by(other, region^) && !folding_region_contained_by(region^, other)
		})
		for r in surrounding do if r.is_collapsed do append(&to_toggle, r)
		if len(to_toggle) == 0 do append(&to_toggle, ..surrounding)
	} else {
		recursive := e.event.middle_button || e.event.shift_key
		if recursive do for r in folding_model_get_regions_inside(c.folding_model, region) do if r.is_collapsed == region.is_collapsed do append(&to_toggle, r)
		// when recursive, first only collapse all children. If all are already folded or there are no children, also fold parent.
		if region.is_collapsed || !recursive || len(to_toggle) == 0 do append(&to_toggle, region)
	}
	folding_model_toggle_collapse_state(c.folding_model, to_toggle[:])
	folding_controller_reveal(c, {info.line_number, 1})
}

folding_controller_reveal :: proc(c: ^Folding_Controller, position: ec.Position) {
	eb.code_editor_reveal_position_in_center_if_outside_viewport(c.editor, position, .Smooth)
}

// ---------------------------------------------------------------------------------------------------------------------
// Actions

@(private = "file")
Invocation :: struct {
	controller: ^Folding_Controller,
	model:      ^Folding_Model,
	editor:     ^eb.Code_Editor,
	args:       base.Js_Value,
	level:      int,
}

@(private = "file")
Action :: struct {
	id:      string,
	label:   string,
	primary: u32,
	mac:     Maybe(platform.Platform_Keys),
	level:   int,
	invoke:  proc(i: Invocation),
	meta:    ^platform.Command_Metadata,
}

@(private = "file")
Pending_Action :: struct {
	action: ^Action,
	editor: ^eb.Code_Editor,
	args:   base.Js_Value,
	done:   ^base.Promise(struct{}),
}

@(private = "file")
run_action :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
	action := cast(^Action)data
	c := folding_controller_get(editor)
	if c == nil || c.folding_model == nil do return nil
	if !c.is_update_pending {
		invoke(c, c.folding_model, editor, action, args)
		return nil
	}
	pending := new(Pending_Action, editing_heap())
	pending^ = {action, editor, base.js_value_clone(args, editing_heap()), base.promise_create(struct{})}
	out := base.promise_retain(pending.done)
	folding_controller_when_model(c, pending, proc(data: rawptr, model: ^Folding_Model) {
		pending := cast(^Pending_Action)data
		if model != nil do invoke(folding_controller_get(pending.editor), model, pending.editor, pending.action, pending.args)
		base.promise_resolve(pending.done, struct{}{})
		base.promise_release(pending.done)
		base.js_value_destroy(pending.args, editing_heap())
		free(pending, editing_heap())
	})
	return out
}

@(private = "file")
invoke :: proc(c: ^Folding_Controller, model: ^Folding_Model, editor: ^eb.Code_Editor, action: ^Action, args: base.Js_Value) {
	if c == nil || !folding_model_is_attached(model) do return
	action.invoke({c, model, editor, args, action.level})
	if selection, ok := eb.code_editor_get_selection(editor).?; ok do folding_controller_reveal(c, {selection.start_line_number, selection.start_column})
}

@(private = "file")
selected_lines :: proc(i: Invocation) -> []int {
	return folding_selected_lines(eb.code_editor_get_selections(i.editor, context.temp_allocator))
}

// The start lines of the arguments (0-based there), or of the selections.
@(private = "file")
line_numbers :: proc(i: Invocation) -> []int {
	if object := editing_args_object(i.args); object != nil {
		if lines, ok := base.js_object_get(object, "selectionLines").(^base.Js_Array); ok {
			result := make([dynamic]int, context.temp_allocator)
			for line in lines.items do if n, is_number := line.(f64); is_number do append(&result, int(n) + 1)
			return result[:]
		}
	}
	return selected_lines(i)
}

@(private = "file")
arguments_constraint :: proc(arg: any) -> bool {
	value := platform.command_arg_js({arg}, 0)
	if value == nil do return true
	object, is_object := value.(^base.Js_Object)
	if !is_object do return false
	#partial switch v in base.js_object_get(object, "levels") {
	case nil, f64:
	case: return false
	}
	#partial switch v in base.js_object_get(object, "direction") {
	case nil, string:
	case: return false
	}
	#partial switch v in base.js_object_get(object, "selectionLines") {
	case nil:
	case ^base.Js_Array: for line in v.items do if _, ok := line.(f64); !ok do return false
	case: return false
	}
	return true
}

@(private = "file")
set_collapsed_for_type :: proc(i: Invocation, type: string, do_collapse: bool) {
	if folding_regions_has_types(i.model.regions) {
		folding_set_collapse_state_for_type(i.model, type, do_collapse)
		return
	}
	configuration := ec.language_configuration_service_get_language_configuration(i.controller.language_configuration, ec.text_model_get_language_id(i.model.text_model))
	if type == ec.FOLDING_RANGE_KIND_COMMENT.value {
		comments, ok := configuration.comments.?
		if !ok || len(comments.block_comment_start_token) == 0 do return
		pattern := editing_concat("^\\s*", regex.escape_reg_exp_characters(comments.block_comment_start_token, context.temp_allocator))
		program, _ := regex.compile(pattern, {}, editing_heap())
		if program == nil do return
		defer regex.program_destroy(program)
		folding_set_collapse_state_for_matching_lines(i.model, program, do_collapse)
		return
	}
	if markers, ok := configuration.folding_rules.markers.?; ok && markers.start != nil {
		folding_set_collapse_state_for_matching_lines(i.model, ec.lazy_reg_exp_program(markers.start), do_collapse)
	}
}

@(private = "file")
go_to_line :: proc(i: Invocation, find: proc(line_number: int, m: ^Folding_Model) -> Maybe(int)) {
	lines := selected_lines(i)
	if len(lines) == 0 do return
	if line, ok := find(lines[0], i.model).?; ok do eb.code_editor_set_selection(i.editor, ec.Range{line, 1, line, 1})
}

@(private = "file")
create_range_from_selection :: proc(i: Invocation) {
	collapse_ranges := make([dynamic]Fold_Range, context.temp_allocator)
	for selection in eb.code_editor_get_selections(i.editor, context.temp_allocator) {
		end_line_number := selection.end_line_number
		if selection.end_column == 1 do end_line_number -= 1
		if end_line_number <= selection.start_line_number do continue
		append(&collapse_ranges, Fold_Range{selection.start_line_number, end_line_number, "", true, .User_Defined})
		eb.code_editor_set_selection(i.editor, ec.Range{selection.start_line_number, 1, selection.start_line_number, 1})
	}
	if len(collapse_ranges) == 0 do return
	slice.stable_sort_by(collapse_ranges[:], proc(a, b: Fold_Range) -> bool {return a.start_line_number < b.start_line_number})
	new_ranges := folding_regions_sanitize_and_merge(folding_regions_to_fold_ranges(i.model.regions), collapse_ranges[:], ec.text_model_get_line_count(i.model.text_model))
	folding_model_update_post(i.model, folding_regions_from_fold_ranges(new_ranges))
}

@(private = "file")
actions: [26]Action
@(private = "file")
unfold_args, fold_args: [1]platform.Command_Argument
@(private = "file")
unfold_metadata, fold_metadata: platform.Command_Metadata

register_folding :: proc() {
	folding_decorations_register()
	platform.register_raw_context_keys(&CONTEXT_FOLDING_ENABLED)
	// eager because it uses `save_view_state`/`restore_view_state`
	eb.register_editor_contribution(FOLDING_CONTROLLER_ID, create, .Eager)

	unfold_args[0] = {
		name = "Unfold editor argument",
		description = `Property-value pairs that can be passed through this argument:
* 'levels': Number of levels to unfold. If not set, defaults to 1.
* 'direction': If 'up', unfold given number of levels up otherwise unfolds down.
* 'selectionLines': Array of the start lines (0-based) of the editor selections to apply the unfold action to. If not set, the active selection(s) will be used.`,
		constraint = arguments_constraint,
		schema = eb.command_argument_schema_create(`{"type": "object", "properties": {
			"levels": {"type": "number", "default": 1},
			"direction": {"type": "string", "enum": ["up", "down"], "default": "down"},
			"selectionLines": {"type": "array", "items": {"type": "number"}}
		}}`),
	}
	unfold_metadata = {description = "Unfold the content in the editor", args = unfold_args[:]}
	fold_args[0] = {
		name = "Fold editor argument",
		description = `Property-value pairs that can be passed through this argument:
* 'levels': Number of levels to fold.
* 'direction': If 'up', folds given number of levels up otherwise folds down.
* 'selectionLines': Array of the start lines (0-based) of the editor selections to apply the fold action to. If not set, the active selection(s) will be used.
If no levels or direction is set, folds the region at the locations or if already collapsed, the first uncollapsed parent instead.`,
		constraint = arguments_constraint,
		schema = eb.command_argument_schema_create(`{"type": "object", "properties": {
			"levels": {"type": "number"},
			"direction": {"type": "string", "enum": ["up", "down"]},
			"selectionLines": {"type": "array", "items": {"type": "number"}}
		}}`),
	}
	fold_metadata = {description = "Fold the content in the editor", args = fold_args[:]}

	k :: proc(code: base.Key_Code) -> u32 {return editing_chord_k(editing_key({.Ctrl_Cmd}, code))}
	COMMENT, REGION :: "comment", "region"
	actions = {
		{id = "editor.unfold", label = "Unfold", primary = editing_key({.Ctrl_Cmd, .Shift}, .Bracket_Right), mac = platform.Platform_Keys{primary = editing_key({.Ctrl_Cmd, .Alt}, .Bracket_Right)}, meta = &unfold_metadata, invoke = proc(i: Invocation) {
			levels := editing_args_number(i.args, "levels").? or_else 1
			if levels == 0 do levels = 1
			if editing_args_string(i.args, "direction") == "up" do folding_set_collapse_state_levels_up(i.model, false, levels, line_numbers(i))
			else do folding_set_collapse_state_levels_down(i.model, false, levels, line_numbers(i))
		}},
		{id = "editor.unfoldRecursively", label = "Unfold Recursively", primary = k(.Bracket_Right), invoke = proc(i: Invocation) {
			folding_set_collapse_state_levels_down(i.model, false, FOLDING_ALL_LEVELS, selected_lines(i))
		}},
		{id = "editor.fold", label = "Fold", primary = editing_key({.Ctrl_Cmd, .Shift}, .Bracket_Left), mac = platform.Platform_Keys{primary = editing_key({.Ctrl_Cmd, .Alt}, .Bracket_Left)}, meta = &fold_metadata, invoke = proc(i: Invocation) {
			levels, has_levels := editing_args_number(i.args, "levels").?
			direction := editing_args_string(i.args, "direction")
			if !has_levels && direction == "" {
				// fold the region at the location or if already collapsed, the first uncollapsed parent instead.
				folding_set_collapse_state_up(i.model, true, line_numbers(i))
				return
			}
			if levels == 0 do levels = 1
			if direction == "up" do folding_set_collapse_state_levels_up(i.model, true, levels, line_numbers(i))
			else do folding_set_collapse_state_levels_down(i.model, true, levels, line_numbers(i))
		}},
		{id = "editor.foldRecursively", label = "Fold Recursively", primary = k(.Bracket_Left), invoke = proc(i: Invocation) {
			folding_set_collapse_state_levels_down(i.model, true, FOLDING_ALL_LEVELS, selected_lines(i))
		}},
		{id = "editor.toggleFoldRecursively", label = "Toggle Fold Recursively", primary = editing_chord_k(editing_key({.Ctrl_Cmd, .Shift}, .Key_L)), invoke = proc(i: Invocation) {
			folding_toggle_collapse_state(i.model, FOLDING_ALL_LEVELS, selected_lines(i))
		}},
		{id = "editor.foldAll", label = "Fold All", primary = k(.Digit0), invoke = proc(i: Invocation) {folding_set_collapse_state_levels_down(i.model, true)}},
		{id = "editor.unfoldAll", label = "Unfold All", primary = k(.Key_J), invoke = proc(i: Invocation) {folding_set_collapse_state_levels_down(i.model, false)}},
		{id = "editor.foldAllBlockComments", label = "Fold All Block Comments", primary = k(.Slash), invoke = proc(i: Invocation) {set_collapsed_for_type(i, COMMENT, true)}},
		{id = "editor.foldAllMarkerRegions", label = "Fold All Regions", primary = k(.Digit8), invoke = proc(i: Invocation) {set_collapsed_for_type(i, REGION, true)}},
		{id = "editor.unfoldAllMarkerRegions", label = "Unfold All Regions", primary = k(.Digit9), invoke = proc(i: Invocation) {set_collapsed_for_type(i, REGION, false)}},
		{id = "editor.foldAllExcept", label = "Fold All Except Selected", primary = k(.Minus), invoke = proc(i: Invocation) {folding_set_collapse_state_for_rest(i.model, true, selected_lines(i))}},
		{id = "editor.unfoldAllExcept", label = "Unfold All Except Selected", primary = k(.Equal), invoke = proc(i: Invocation) {folding_set_collapse_state_for_rest(i.model, false, selected_lines(i))}},
		{id = "editor.toggleFold", label = "Toggle Fold", primary = k(.Key_L), invoke = proc(i: Invocation) {folding_toggle_collapse_state(i.model, 1, selected_lines(i))}},
		{id = "editor.gotoParentFold", label = "Go to Parent Fold", invoke = proc(i: Invocation) {go_to_line(i, folding_get_parent_fold_line)}},
		{id = "editor.gotoPreviousFold", label = "Go to Previous Folding Range", invoke = proc(i: Invocation) {go_to_line(i, folding_get_previous_fold_line)}},
		{id = "editor.gotoNextFold", label = "Go to Next Folding Range", invoke = proc(i: Invocation) {go_to_line(i, folding_get_next_fold_line)}},
		{id = "editor.createFoldingRangeFromSelection", label = "Create Folding Range from Selection", primary = k(.Comma), invoke = create_range_from_selection},
		{id = "editor.removeManualFoldingRanges", label = "Remove Manual Folding Ranges", primary = k(.Period), invoke = proc(i: Invocation) {
			selections := eb.code_editor_get_selections(i.editor, context.temp_allocator)
			ranges := make([]ec.Range, len(selections), context.temp_allocator)
			for s, n in selections do ranges[n] = s.range
			folding_model_remove_manual_ranges(i.model, ranges)
			folding_controller_trigger_model_changed(i.controller)
		}},
		{id = "editor.toggleImportFold", label = "Toggle Import Fold", invoke = proc(i: Invocation) {
			regions := make([dynamic]Folding_Region, context.temp_allocator)
			r := i.model.regions
			for index := folding_regions_length(r) - 1; index >= 0; index -= 1 {
				if folding_regions_get_type(r, index) == ec.FOLDING_RANGE_KIND_IMPORTS.value do append(&regions, folding_regions_to_region(r, index))
			}
			folding_model_toggle_collapse_state(i.model, regions[:])
			folding_controller_trigger_model_changed(i.controller)
		}},
		{id = "editor.foldLevel1", label = "Fold Level 1", level = 1, primary = k(.Digit1), invoke = fold_level},
		{id = "editor.foldLevel2", label = "Fold Level 2", level = 2, primary = k(.Digit2), invoke = fold_level},
		{id = "editor.foldLevel3", label = "Fold Level 3", level = 3, primary = k(.Digit3), invoke = fold_level},
		{id = "editor.foldLevel4", label = "Fold Level 4", level = 4, primary = k(.Digit4), invoke = fold_level},
		{id = "editor.foldLevel5", label = "Fold Level 5", level = 5, primary = k(.Digit5), invoke = fold_level},
		{id = "editor.foldLevel6", label = "Fold Level 6", level = 6, primary = k(.Digit6), invoke = fold_level},
		{id = "editor.foldLevel7", label = "Fold Level 7", level = 7, primary = k(.Digit7), invoke = fold_level},
	}
	for &action in actions {
		eb.register_editor_action({
			id           = action.id,
			label        = action.label,
			precondition = platform.raw_context_key_expr(CONTEXT_FOLDING_ENABLED),
			metadata     = action.meta,
			kb_opts      = {{
				kb_expr = editing_editor_text_focus(),
				primary = action.primary,
				mac     = action.mac,
				weight  = EDITING_WEIGHT,
			}},
		}, &action, run_action)
	}
	register_execute_folding_range_provider()
}

@(private = "file")
fold_level :: proc(i: Invocation) {folding_set_collapse_state_at_level(i.model, i.level, true, selected_lines(i))}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Execute :: struct {
	limit:  int,
	source: ^Folding_Range_Source,
	token:  ^base.Cancellation_Token_Source,
	gone:   base.Disposable,
	out:    ^base.Promise(base.Js_Value),
}

// Argument: the resource. Result: [{start, end, kind?: {value}}], or null if the request was cancelled.
@(private = "file")
register_execute_folding_range_provider :: proc() {
	_ = platform.commands_registry_register_command("_executeFoldingRangeProvider", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		illegal :: proc() -> ^base.Promise(base.Js_Value) {return base.promise_rejected(base.Js_Value, base.error_create("Illegal argument"))}
		models := platform.services_get(services, ec.Model_Service)
		if len(args) < 1 || models == nil do return illegal()
		uri, is_uri := p2_uri_from_arg(args[0])
		if !is_uri do return illegal()
		model := ec.model_service_get_model(models, uri)
		if model == nil do return illegal()

		out := platform.command_result_create()
		configuration := platform.services_get(services, platform.Configuration_Service)
		overrides := platform.Configuration_Overrides{resource = uri}
		strategy, limit := "auto", 5000
		if configuration != nil {
			if base.js_value_is_falsy(platform.configuration_service_get_value(configuration, "editor.folding", overrides)) {
				base.promise_resolve(out, base.js_array_create(platform.command_result_allocator()))
				return out
			}
			if s, ok := platform.configuration_service_get_value(configuration, "editor.foldingStrategy", overrides).(string); ok do strategy = s
			if n, ok := platform.configuration_service_get_value(configuration, "editor.foldingMaximumRegions", overrides).(f64); ok do limit = int(n)
		}

		e := new(Execute, editing_heap())
		e.limit = limit
		e.out = base.promise_retain(out)
		e.token = base.cancellation_token_source_create(nil)
		e.gone = base.subscribe(&model.on_will_dispose, e, proc(data: rawptr, _: struct{}) {base.cancellation_token_source_cancel((cast(^Execute)data).token)})
		providers := folding_get_range_providers(platform.services_get(services, ec.Language_Features_Service), model) if strategy != "indentation" else nil
		e.source = folding_range_source_create(model, models.services.language_configuration, providers, {data = e, get_limit = proc(data: rawptr) -> int {return (cast(^Execute)data).limit}})
		folding_range_source_compute(e.source, base.cancellation_token_source_token(e.token), e, proc(data: rawptr, regions: ^Folding_Regions) {
			e := cast(^Execute)data
			allocator := platform.command_result_allocator()
			result := base.js_array_create(allocator)
			if regions != nil do for i in 0 ..< folding_regions_length(regions) {
				range := base.js_object_create(allocator)
				base.js_object_set(range, "start", f64(folding_regions_get_start_line_number(regions, i)))
				base.js_object_set(range, "end", f64(folding_regions_get_end_line_number(regions, i)))
				if type := folding_regions_get_type(regions, i); type != "" {
					kind := base.js_object_create(allocator)
					base.js_object_set(kind, "value", base.js_value_clone(type, allocator))
					base.js_object_set(range, "kind", kind)
				}
				append(&result.items, range)
			}
			folding_regions_destroy(regions)
			base.promise_resolve(e.out, result)
			base.promise_release(e.out)
			base.dispose(&e.gone)
			base.cancellation_token_source_destroy(e.token)
			folding_range_source_destroy(e.source)
			free(e, editing_heap())
		})
		return out
	})
}
