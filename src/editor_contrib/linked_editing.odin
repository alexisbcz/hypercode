// Ported from vscode/src/vs/editor/contrib/linkedEditing/browser/linkedEditing.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:regex"

LINKED_EDITING_CONTRIBUTION_ID :: "editor.contrib.linkedEditing"

LINKED_EDITING_INPUT_VISIBLE := platform.Raw_Context_Key{key = "LinkedEditingInputVisible", default_value = false}

@(private = "file")
Result :: Maybe(ec.Linked_Editing_Ranges)

@(private = "file")
Request :: struct {
	owner:    ^Linked_Editing_Contribution,
	source:   ^base.Cancellation_Token_Source,
	promise:  ^base.Promise(Result),
	waiting:  base.Disposable,
	done:     ^base.Promise(struct{}),
	watch:    base.Stop_Watch,
	position: ec.Position,
	version:  int,
}

Linked_Editing_Contribution :: struct {
	editor:                ^eb.Code_Editor,
	providers:             ^ec.Language_Feature_Registry(ec.Linked_Editing_Range_Provider),
	debounce:              ^ec.Feature_Debounce_Information,
	enabled:               bool,
	visible_context_key:   platform.Context_Key,
	request:               ^Request,
	request_position:      Maybe(ec.Position),
	request_model_version: Maybe(int),
	decorations:           eb.Editor_Decorations_Collection, // The one at index 0 is the reference one
	sync_ranges_token:     int,
	scheduled_sync_token:  int,
	answer:                ^base.Promise(Result), // owns the word pattern, which may be nil
	ignore_change_event:   bool,
	update_scheduler:      base.Delayer(struct{}),
	sync_scheduler:        base.Delayer(struct{}),
	local_to_dispose:      base.Disposable_Store,
	disposables:           base.Disposable_Store,
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private = "file")
decoration: ^ec.Model_Decoration_Options

linked_editing_contribution_get :: proc(editor: ^eb.Code_Editor) -> ^Linked_Editing_Contribution {
	return cast(^Linked_Editing_Contribution)eb.code_editor_get_contribution(editor, LINKED_EDITING_CONTRIBUTION_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Linked_Editing_Contribution, heap())
	c.editor = editor
	c.providers = &platform.services_get(editor.services, ec.Language_Features_Service).linked_editing_range_provider
	c.debounce = ec.language_feature_debounce_service_for(platform.services_get(editor.services, ec.Language_Feature_Debounce_Service), c.providers, "Linked Editing", max = 200)
	c.visible_context_key = platform.raw_context_key_bind_to(LINKED_EDITING_INPUT_VISIBLE, editor.context_key_service)
	c.decorations = {editor = editor}
	c.disposables.items.allocator = heap()
	c.local_to_dispose.items.allocator = heap()
	base.delayer_init(&c.update_scheduler, 0)
	base.delayer_init(&c.sync_scheduler, 0)
	add :: proc(c: ^Linked_Editing_Contribution, d: base.Disposable) {base.store_add(&c.disposables, d)}

	add(c, base.subscribe(&editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {reinitialize(cast(^Linked_Editing_Contribution)data, true)}))
	add(c, base.subscribe(&editor.on_did_change_configuration, c, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Linked_Editing] || e.values[.Rename_On_Type] do reinitialize(cast(^Linked_Editing_Contribution)data, false)
	}))
	add(c, base.subscribe(&c.providers.on_did_change, c, proc(data: rawptr, _: int) {reinitialize(cast(^Linked_Editing_Contribution)data, false)}))
	add(c, base.subscribe(&editor.on_did_change_model_language, c, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {
		reinitialize(cast(^Linked_Editing_Contribution)data, true)
	}))
	reinitialize(c, true)
	return {data = c, dispose = destroy}
}

@(private = "file")
destroy :: proc(data: rawptr) {
	c := cast(^Linked_Editing_Contribution)data
	linked_editing_contribution_clear_ranges(c)
	base.store_destroy(&c.local_to_dispose)
	base.store_destroy(&c.disposables)
	base.delayer_destroy(&c.update_scheduler)
	base.delayer_destroy(&c.sync_scheduler)
	eb.code_editor_decorations_collection_destroy(&c.decorations)
	base.promise_release(c.answer)
	free(c, heap())
}

@(private = "file")
trigger_range_update :: proc(c: ^Linked_Editing_Contribution) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil do return
	base.delayer_run(&c.update_scheduler, c, proc(data: rawptr) {
		base.promise_release(linked_editing_contribution_update_ranges(cast(^Linked_Editing_Contribution)data))
	}, f64(ec.feature_debounce_information_get(c.debounce, model)))
}

@(private = "file")
reinitialize :: proc(c: ^Linked_Editing_Contribution, force_refresh: bool) {
	model := eb.code_editor_get_model(c.editor)
	options := eb.code_editor_get_options(c.editor)
	is_enabled := model != nil && (options.linked_editing || options.rename_on_type) && ec.language_feature_registry_has(c.providers, model)
	if is_enabled == c.enabled && !force_refresh do return
	c.enabled = is_enabled

	linked_editing_contribution_clear_ranges(c)
	base.store_clear(&c.local_to_dispose)
	base.delayer_cancel(&c.update_scheduler)
	base.delayer_cancel(&c.sync_scheduler)
	if !is_enabled do return

	base.store_add(&c.local_to_dispose, base.subscribe(&c.editor.on_did_change_cursor_position, c, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		trigger_range_update(cast(^Linked_Editing_Contribution)data)
	}))
	base.store_add(&c.local_to_dispose, base.subscribe(&c.editor.on_did_change_model_content, c, on_content))
	base.promise_release(linked_editing_contribution_update_ranges(c))
}

@(private = "file")
on_content :: proc(data: rawptr, e: ec.Model_Content_Changed_Event) {
	c := cast(^Linked_Editing_Contribution)data
	if !c.ignore_change_event do if reference, ok := eb.editor_decorations_collection_get_range(&c.decorations, 0).?; ok {
		all_inside := true
		for change in e.changes do if _, intersects := ec.range_intersect_ranges(reference, change.range); !intersects do all_inside = false
		if all_inside {
			c.request_model_version = ec.text_model_get_version_id(eb.code_editor_get_model(c.editor))
			c.scheduled_sync_token = c.sync_ranges_token
			base.delayer_run(&c.sync_scheduler, c, proc(data: rawptr) {sync_ranges(cast(^Linked_Editing_Contribution)data)})
			return
		}
	}
	trigger_range_update(c)
}

// The pattern from the provider, or else the word definition of the language.
@(private = "file")
word_pattern :: proc(c: ^Linked_Editing_Contribution, model: ^ec.Text_Model) -> ^regex.Regex {
	if c.answer != nil do if ranges, ok := c.answer.value.?; ok && ranges.word_pattern != nil do return ranges.word_pattern
	configuration := ec.language_configuration_service_get_language_configuration(model.services.language_configuration, ec.text_model_get_language_id(model))
	return ec.resolved_language_configuration_get_word_definition(configuration)
}

@(private = "file")
sync_ranges :: proc(c: ^Linked_Editing_Contribution) {
	model := eb.code_editor_get_model(c.editor)
	count := eb.editor_decorations_collection_length(&c.decorations)
	// delayed invocation, make sure we're still on
	if model == nil || c.scheduled_sync_token != c.sync_ranges_token || count == 0 do return

	reference, has_reference := eb.editor_decorations_collection_get_range(&c.decorations, 0).?
	if !has_reference || reference.start_line_number != reference.end_line_number {
		linked_editing_contribution_clear_ranges(c)
		return
	}
	temp := context.temp_allocator
	reference_value := ec.text_model_get_value_in_range(model, reference, allocator = temp)
	if pattern := word_pattern(c, model); pattern != nil {
		last_index := pattern.last_index
		pattern.last_index = 0
		match, status := regex.regex_exec(pattern, regex.input(reference_value))
		pattern.last_index = last_index
		match_length := match.captures[0].end - match.captures[0].start if status == .Match else 0
		if match_length != len(reference_value) {
			linked_editing_contribution_clear_ranges(c)
			return
		}
	}

	edits := make([dynamic]ec.Identified_Single_Edit_Operation, temp)
	for i in 1 ..< count {
		mirror := eb.editor_decorations_collection_get_range(&c.decorations, i).? or_continue
		if mirror.start_line_number != mirror.end_line_number {
			append(&edits, ec.Identified_Single_Edit_Operation{operation = {range = mirror, text = reference_value}})
			continue
		}
		old_value := ec.text_model_get_value_in_range(model, mirror, allocator = temp)
		new_value := reference_value
		prefix := base.common_prefix_length(old_value, new_value)
		old_value, new_value = old_value[prefix:], new_value[prefix:]
		suffix := base.common_suffix_length(old_value, new_value)
		new_value = new_value[:len(new_value) - suffix]
		range := mirror
		range.start_column += prefix
		range.end_column -= suffix
		if range.start_column != range.end_column || len(new_value) != 0 do append(&edits, ec.Identified_Single_Edit_Operation{operation = {range = range, text = new_value}})
	}
	if len(edits) == 0 do return

	eb.code_editor_pop_undo_stop(c.editor)
	c.ignore_change_event = true
	defer c.ignore_change_event = false
	type := ec.view_model_get_prev_edit_operation_type(eb.code_editor_get_view_model(c.editor))
	eb.code_editor_execute_edits(c.editor, "linkedEditing", edits[:])
	if view_model := eb.code_editor_get_view_model(c.editor); view_model != nil do ec.view_model_set_prev_edit_operation_type(view_model, type)
}

@(private = "file")
free_request :: proc(r: ^Request) {
	base.cancellation_token_source_destroy(r.source)
	base.promise_release(r.promise)
	base.promise_resolve(r.done, struct{}{})
	base.promise_release(r.done)
	free(r, heap())
}

@(private = "file")
cancel_request :: proc(c: ^Linked_Editing_Contribution) {
	r := c.request
	if r == nil do return
	c.request = nil
	base.dispose(&r.waiting)
	base.cancellation_token_source_cancel(r.source)
	free_request(r)
}

linked_editing_contribution_clear_ranges :: proc(c: ^Linked_Editing_Contribution) {
	platform.context_key_set(c.visible_context_key, false)
	eb.editor_decorations_collection_clear(&c.decorations)
	if c.request != nil {
		cancel_request(c)
		c.request_position = nil
	}
}

// The caller releases the promise. nil = done already.
linked_editing_contribution_update_ranges :: proc(c: ^Linked_Editing_Contribution, force := false) -> ^base.Promise(struct{}) {
	model := eb.code_editor_get_model(c.editor)
	position, has_position := eb.code_editor_get_position(c.editor).?
	// no document, disabled or multicursor
	if model == nil || !has_position || !c.enabled && !force || len(eb.code_editor_get_selections(c.editor, context.temp_allocator)) > 1 {
		linked_editing_contribution_clear_ranges(c)
		return nil
	}

	version := ec.text_model_get_version_id(model)
	reference, has_reference := eb.editor_decorations_collection_get_range(&c.decorations, 0).?
	is_inside := has_reference && ec.range_contains_position(reference, position)
	if c.request_position != nil && c.request_model_version == version {
		// same position, or just moving inside the existing primary range
		if c.request_position == position || is_inside do return nil
	}
	// Clear existing decorations while we compute new ones, unless the position is still in the reference range
	if c.request_position != position && !is_inside do linked_editing_contribution_clear_ranges(c)
	cancel_request(c)

	c.request_position = position
	c.request_model_version = version
	r := new(Request, heap())
	r.owner = c
	r.source = base.cancellation_token_source_create()
	r.done = base.promise_create(struct{})
	r.watch = base.stop_watch_create()
	r.position = position
	r.version = version
	c.request = r
	done := base.promise_retain(r.done)
	r.promise = get_linked_editing_ranges(c.providers, model, position, base.cancellation_token_source_token(r.source))
	r.waiting = base.promise_then(r.promise, r, on_ranges)
	return done
}

@(private = "file")
on_ranges :: proc(data: rawptr, value: Result, err: base.Error) {
	r := cast(^Request)data
	c := r.owner
	r.waiting = {}
	c.request = nil
	defer free_request(r)
	if err != nil {
		base.on_unexpected_error(err)
		linked_editing_contribution_clear_ranges(c)
		return
	}
	model := eb.code_editor_get_model(c.editor)
	if model == nil do return
	ec.feature_debounce_information_update(c.debounce, model, base.stop_watch_elapsed(r.watch))
	if r.version != ec.text_model_get_version_id(model) do return

	base.promise_release(c.answer)
	c.answer = base.promise_retain(r.promise)

	ranges := (value.? or_else {}).ranges
	index := -1
	for range, i in ranges do if ec.range_contains_position(range, r.position) {
		index = i
		break
	}
	if index < 0 {
		// Cannot do linked editing if the ranges are not where the cursor is...
		linked_editing_contribution_clear_ranges(c)
		return
	}
	decorations := make([dynamic]ec.Model_Delta_Decoration, 0, len(ranges), context.temp_allocator)
	append(&decorations, ec.Model_Delta_Decoration{range = ranges[index], options = decoration})
	for range, i in ranges do if i != index do append(&decorations, ec.Model_Delta_Decoration{range = range, options = decoration})
	platform.context_key_set(c.visible_context_key, true)
	eb.editor_decorations_collection_set(&c.decorations, decorations[:])
	c.sync_ranges_token += 1 // cancel any pending sync_ranges call
}

// In order of score asks the providers until one has ranges.
@(private = "file")
get_linked_editing_ranges :: proc(
	providers: ^ec.Language_Feature_Registry(ec.Linked_Editing_Range_Provider),
	model: ^ec.Text_Model,
	position: ec.Position,
	token: base.Cancellation_Token,
) -> ^base.Promise(Result) {
	return ask_providers_in_order(providers, model, token, new_clone(position, heap()), proc(data: rawptr, provider: ^ec.Linked_Editing_Range_Provider, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Linked_Editing_Ranges)) {
		return provider.provide_linked_editing_ranges(provider.data, model, (cast(^ec.Position)data)^, token)
	}, proc(value: Maybe(ec.Linked_Editing_Ranges)) -> bool {return len((value.? or_else {}).ranges) > 0}, proc(data: rawptr) {free(data, heap())})
}

// ---------------------------------------------------------------------------------------------------------------------

// The arguments [uri, position] open that document first.
@(private = "file")
run_linked_editing :: proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
	start :: proc(editor: ^eb.Code_Editor) -> ^base.Promise(struct{}) {
		c := linked_editing_contribution_get(editor)
		return linked_editing_contribution_update_ranges(c, true) if c != nil else nil
	}
	list, is_list := args.(^base.Js_Array)
	if !is_list || len(list.items) < 2 do return start(editor)

	uri: base.Uri
	#partial switch v in list.items[0] {
	case string: uri = base.uri_parse(v, allocator = context.temp_allocator)
	case ^base.Js_Object:
		text :: proc(o: ^base.Js_Object, key: string) -> string {return base.js_object_get(o, key).(string) or_else ""}
		uri = {scheme = text(v, "scheme"), authority = text(v, "authority"), path = text(v, "path"), query = text(v, "query"), fragment = text(v, "fragment")}
	}
	position, has_position := eb.position_from_js_value(list.items[1])
	editors := platform.services_get(services, eb.Code_Editor_Service)
	if uri.scheme == "" || !has_position || editors == nil do return start(editor)

	Open :: struct {
		uri:      base.Uri,
		position: ec.Position,
		opened:   ^base.Promise(^eb.Code_Editor),
		done:     ^base.Promise(struct{}),
	}
	finish :: proc(o: ^Open) {
		base.promise_release(o.opened)
		base.promise_resolve(o.done, struct{}{})
		base.promise_release(o.done)
		base.uri_destroy(o.uri, heap())
		free(o, heap())
	}
	o := new(Open, heap())
	o.uri = base.uri_clone(uri, heap())
	o.position = position
	o.done = base.promise_create(struct{})
	done := base.promise_retain(o.done)
	o.opened = eb.code_editor_service_open_code_editor(editors, {resource = o.uri}, eb.code_editor_service_get_active_code_editor(editors))
	base.promise_then(o.opened, o, proc(data: rawptr, editor: ^eb.Code_Editor, err: base.Error) {
		o := cast(^Open)data
		defer finish(o)
		if err != nil do base.on_unexpected_error(err)
		if err != nil || editor == nil do return
		eb.code_editor_set_position(editor, o.position)
		if updated := start(editor); updated != nil {
			base.promise_follow(o.done, updated)
			base.promise_release(o.done)
			o.done = base.promise_resolved(struct{}{}) // finish has nothing to settle any more
			base.promise_release(updated)
		}
	}, proc(data: rawptr) {finish(cast(^Open)data)})
	return done
}

@(private = "file")
execute_linked_editing_provider :: proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, _: []base.Js_Value) -> ^base.Promise(base.Js_Value) {
	features := platform.services_get(services, ec.Language_Features_Service)
	if features == nil do return base.promise_rejected(base.Js_Value, base.error_create("There are no language features"))
	source := get_linked_editing_ranges(&features.linked_editing_range_provider, model, position, nil)
	defer base.promise_release(source)
	out := platform.command_result_create()
	base.promise_then(source, base.promise_retain(out), proc(data: rawptr, value: Result, err: base.Error) {
		out := cast(^base.Promise(base.Js_Value))data
		defer base.promise_release(out)
		if err != nil {
			base.promise_reject(out, err)
			return
		}
		answer, ok := value.?
		if !ok {
			base.promise_resolve(out, nil)
			return
		}
		allocator := platform.command_result_allocator()
		ranges := base.js_array_create(allocator)
		for range in answer.ranges {
			r := base.js_object_create(allocator)
			base.js_object_set(r, "startLineNumber", f64(range.start_line_number))
			base.js_object_set(r, "startColumn", f64(range.start_column))
			base.js_object_set(r, "endLineNumber", f64(range.end_line_number))
			base.js_object_set(r, "endColumn", f64(range.end_column))
			append(&ranges.items, r)
		}
		o := base.js_object_create(allocator)
		base.js_object_set(o, "ranges", ranges)
		base.promise_resolve(out, o)
	}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(base.Js_Value))data)})
	return out
}

register_linked_editing :: proc() {
	platform.register_raw_context_keys(&LINKED_EDITING_INPUT_VISIBLE)
	decoration = ec.model_decoration_options_register({description = "linked-editing", stickiness = .Always_Grows_When_Typing_At_Edges, class_name = "linked-editing-decoration"})
	red := base.color_transparent(base.color_from_hex("#f00"), 0.3)
	platform.register_color("editor.linkedEditingBackground", platform.Color_Defaults{
		.Dark = red, .Light = red, .High_Contrast_Dark = red, .High_Contrast_Light = base.COLOR_WHITE,
	}, "Background color when the editor auto renames on type.")
	_ = eb.register_model_and_position_command("_executeLinkedEditingProvider", execute_linked_editing_provider)
	eb.register_editor_contribution(LINKED_EDITING_CONTRIBUTION_ID, create, .After_First_Render)

	WEIGHT :: int(platform.Keybinding_Weight.Editor_Contrib)
	text_focus := platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS)
	eb.register_editor_action({
		id           = "editor.action.linkedEditing",
		label        = "Start Linked Editing",
		precondition = platform.context_key_expr_and(ec.editor_context_writable(), platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HAS_RENAME_PROVIDER)),
		kb_opts      = {{kb_expr = text_focus, primary = base.KEY_MOD_CTRL_CMD | base.KEY_MOD_SHIFT | u32(base.Key_Code.F2), weight = WEIGHT}},
	}, nil, run_linked_editing)
	eb.register_editor_command({
		id           = "cancelLinkedEditingInput",
		precondition = platform.raw_context_key_expr(LINKED_EDITING_INPUT_VISIBLE),
		kb_opts      = {{kb_expr = text_focus, primary = u32(base.Key_Code.Escape), secondary = {base.KEY_MOD_SHIFT | u32(base.Key_Code.Escape)}, weight = WEIGHT + 99}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := linked_editing_contribution_get(editor); c != nil do linked_editing_contribution_clear_ranges(c)
		return nil
	})
}
