// Ported from vscode/src/vs/editor/contrib/codeAction/browser/codeAction.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

CODE_ACTION_COMMAND_ID :: "editor.action.codeAction"
QUICK_FIX_COMMAND_ID :: "editor.action.quickFix"
AUTO_FIX_COMMAND_ID :: "editor.action.autoFix"
REFACTOR_COMMAND_ID :: "editor.action.refactor"
REFACTOR_PREVIEW_COMMAND_ID :: "editor.action.refactor.preview"
SOURCE_ACTION_COMMAND_ID :: "editor.action.sourceAction"
ORGANIZE_IMPORTS_COMMAND_ID :: "editor.action.organizeImports"
FIX_ALL_COMMAND_ID :: "editor.action.fixAll"

// ---- sets ----

// Takes over `items`, `lists` and `sets`; `documentation` is copied. The result has one reference.
@(private)
code_action_set_create :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Code_Action_Provider), items: []^Code_Action_Item, documentation: []ec.Command,
	lists: [dynamic]^base.Promise(Maybe(ec.Code_Action_List)),
) -> ^Code_Action_Set {
	s := code_action_set_create_empty(registry)
	s.items = items
	s.lists = lists
	for item in items do item.set = s
	all := slice.clone(items, p2_heap())
	slice.stable_sort_by(all, proc(a, b: ^Code_Action_Item) -> bool {return compare(&a.action, &b.action) < 0})
	valid := make([dynamic]^Code_Action_Item, 0, len(all), p2_heap())
	for item in all do if item.action.disabled == "" do append(&valid, item)
	s.all_actions = all
	s.valid_actions = shrink_to_slice(&valid)
	s.documentation = make([]ec.Command, len(documentation), p2_heap())
	for command, i in documentation do s.documentation[i] = ec.command_clone(command, p2_heap())

	s.all_ai_fixes = true
	for item in s.valid_actions {
		if code_action_kind_is_quick_fix(&item.action) && item.action.is_preferred do s.has_auto_fix = true
		if item.action.is_ai do s.has_ai_fix = true
		else do s.all_ai_fixes = false
	}
	return s
}

@(private)
code_action_set_create_empty :: proc(registry: ^ec.Language_Feature_Registry(ec.Code_Action_Provider)) -> ^Code_Action_Set {
	s := p2_new(Code_Action_Set)
	s.refs = 1
	s.registry = registry
	s.lists.allocator, s.sets.allocator, s.diagnostics.allocator = p2_heap(), p2_heap(), p2_heap()
	return s
}

@(private = "file")
shrink_to_slice :: proc(a: ^[dynamic]$T) -> []T {
	shrink(a)
	if len(a) == 0 {
		delete(a^)
		return nil
	}
	return a[:]
}

@(private = "file")
compare_preferred :: proc(a, b: ^ec.Code_Action) -> int {
	if a.is_preferred == b.is_preferred do return 0
	return -1 if a.is_preferred else 1
}

@(private = "file")
compare :: proc(a, b: ^ec.Code_Action) -> int {
	if a.is_ai != b.is_ai do return 1 if a.is_ai else -1
	if (len(a.diagnostics) > 0) != (len(b.diagnostics) > 0) do return -1 if len(a.diagnostics) > 0 else 1
	return compare_preferred(a, b)
}

// ---- requests ----

// Is told which provider takes long. `report` is optional.
Code_Action_Progress :: struct {
	data:   rawptr,
	report: proc(data: rawptr, provider: ^ec.Code_Action_Provider),
}

@(private = "file")
Code_Actions_Request :: struct {
	registry:          ^ec.Language_Feature_Registry(ec.Code_Action_Provider),
	model:             ^ec.Text_Model, // nil once it is disposed
	trigger:           Code_Action_Trigger, // owned
	cts:               ^Text_Model_Cancellation_Token_Source,
	registry_listener: base.Disposable,
	model_listener:    base.Disposable,
	providers:         []^ec.Code_Action_Provider,
	progress:          Code_Action_Progress,
	answers:           []Code_Actions_Answer, // one per provider
	pending:           int,
	out:               ^base.Promise(^Code_Action_Set),
}

@(private = "file")
Code_Actions_Answer :: struct {
	request:       ^Code_Actions_Request,
	provider:      ^ec.Code_Action_Provider,
	promise:       ^base.Promise(Maybe(ec.Code_Action_List)), // retained
	timer:         base.Timer,
	items:         []^Code_Action_Item,
	documentation: Maybe(ec.Command), // borrowed from the provider, so copied
}

// The caller releases the promise; a set that is kept has to be retained. The request ends early, with fewer actions, when the document
// or the providers change.
get_code_actions :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Code_Action_Provider), model: ^ec.Text_Model, selection: ec.Selection, trigger: Code_Action_Trigger,
	token: base.Cancellation_Token, progress := Code_Action_Progress{},
) -> ^base.Promise(^Code_Action_Set) {
	r := p2_new(Code_Actions_Request)
	r.registry, r.model, r.progress = registry, model, progress
	r.trigger = code_action_trigger_clone(trigger)
	r.out = base.promise_create(^Code_Action_Set, code_action_set_release)
	out := base.promise_retain(r.out)
	r.cts = text_model_cancellation_token_source_create(model, token)

	// If the trigger is auto (save, light bulb), notebook code actions are excluded
	filter := r.trigger.filter
	if trigger.type == .Auto {
		excludes := make([]base.Hierarchical_Kind, len(filter.excludes) + 1, context.temp_allocator)
		copy(excludes, filter.excludes)
		excludes[len(excludes) - 1] = CODE_ACTION_KIND_NOTEBOOK
		filter.excludes = excludes
	}
	r.providers = get_providers(registry, model, filter, p2_heap())
	r.registry_listener = base.subscribe(&registry.on_did_change, r, proc(data: rawptr, _: int) {
		self := cast(^Code_Actions_Request)data
		if self.model == nil do return
		if !slice.equal(ec.language_feature_registry_all(self.registry, self.model, context.temp_allocator), self.providers) {
			text_model_cancellation_token_source_cancel(self.cts)
		}
	})
	r.model_listener = base.subscribe(&model.on_will_dispose, r, proc(data: rawptr, _: struct{}) {
		self := cast(^Code_Actions_Request)data
		text_model_cancellation_token_source_cancel(self.cts)
		self.model = nil
	})

	code_action_context := ec.Code_Action_Context{trigger = trigger.type}
	if include, ok := r.trigger.filter.include.?; ok do code_action_context.only = include.value
	r.answers = make([]Code_Actions_Answer, len(r.providers), p2_heap())
	r.pending = 1
	for provider, i in r.providers {
		a := &r.answers[i]
		a.request, a.provider = r, provider
		a.promise = provider.provide_code_actions(provider.data, model, selection, code_action_context, text_model_cancellation_token_source_token(r.cts))
		if a.promise == nil do continue
		r.pending += 1
		if progress.report != nil do a.timer = base.set_timeout(1250, a, proc(data: rawptr) {
			answer := cast(^Code_Actions_Answer)data
			answer.request.progress.report(answer.request.progress.data, answer.provider)
		})
		base.promise_then(a.promise, a, on_answer, proc(data: rawptr) {
			answer := cast(^Code_Actions_Answer)data
			base.promise_release(answer.promise)
			answer.promise = nil
			answer_done(answer)
		})
	}
	finish_one(r)
	return out
}

@(private = "file")
answer_done :: proc(a: ^Code_Actions_Answer) {
	base.clear_timeout(a.timer)
	finish_one(a.request)
}

@(private = "file")
on_answer :: proc(data: rawptr, value: Maybe(ec.Code_Action_List), err: base.Error) {
	a := cast(^Code_Actions_Answer)data
	r := a.request
	list, ok := value.?
	cancelled := base.cancellation_token_is_cancellation_requested(text_model_cancellation_token_source_token(r.cts))
	if err != nil || !ok || cancelled {
		if err != nil {
			if base.is_cancellation_error(err) do base.promise_reject(r.out, err)
			else do base.on_unexpected_external_error(err)
		} else if ok do ec.result_dispose(list.disposer)
		base.promise_release(a.promise)
		a.promise = nil
		answer_done(a)
		return
	}
	items := make([dynamic]^Code_Action_Item, p2_heap())
	for &action in list.actions do if code_action_filter_accepts(r.trigger.filter, &action) {
		item := p2_new(Code_Action_Item)
		item.action, item.provider = action, a.provider
		append(&items, item)
	}
	a.items = shrink_to_slice(&items)
	if command, found := get_documentation(a.provider, a.items, r.trigger.filter.include).?; found do a.documentation = ec.command_clone(command, p2_heap())
	answer_done(a)
}

@(private = "file")
finish_one :: proc(r: ^Code_Actions_Request) {
	r.pending -= 1
	if r.pending > 0 do return

	items := make([dynamic]^Code_Action_Item, p2_heap())
	documentation := make([dynamic]ec.Command, context.temp_allocator)
	lists := make([dynamic]^base.Promise(Maybe(ec.Code_Action_List)), p2_heap())
	for a in r.answers {
		if a.promise != nil do append(&lists, a.promise)
		append(&items, ..a.items)
		if command, ok := a.documentation.?; ok do append(&documentation, command)
	}
	if r.model != nil && len(items) > 0 {
		code_action_context := ec.Code_Action_Context{trigger = r.trigger.type}
		if include, ok := r.trigger.filter.include.?; ok do code_action_context.only = include.value
		actions := make([]ec.Code_Action, len(items), context.temp_allocator)
		for item, i in items do actions[i] = item.action
		for provider in ec.language_feature_registry_all(r.registry, r.model, context.temp_allocator) do if provider.get_additional_menu_items != nil {
			append(&documentation, ..provider.get_additional_menu_items(provider.data, code_action_context, actions, context.temp_allocator))
		}
	}
	base.promise_resolve(r.out, code_action_set_create(r.registry, shrink_to_slice(&items), documentation[:], lists))
	base.promise_release(r.out)

	for a in r.answers {
		delete(a.items, p2_heap())
		if command, ok := a.documentation.?; ok do ec.command_destroy(command, p2_heap())
	}
	delete(r.answers, p2_heap())
	delete(r.providers, p2_heap())
	base.dispose(&r.registry_listener)
	base.dispose(&r.model_listener)
	text_model_cancellation_token_source_destroy(r.cts)
	code_action_trigger_destroy(r.trigger)
	p2_free_later(r)
}

@(private = "file")
get_providers :: proc(registry: ^ec.Language_Feature_Registry(ec.Code_Action_Provider), model: ^ec.Text_Model, filter: Code_Action_Filter, allocator: runtime.Allocator) -> []^ec.Code_Action_Provider {
	result := make([dynamic]^ec.Code_Action_Provider, allocator)
	providers: for provider in ec.language_feature_registry_all(registry, model, context.temp_allocator) {
		if len(provider.provided_code_action_kinds) == 0 {
			// We don't know what type of actions this provider will return
			append(&result, provider)
			continue
		}
		for kind in provider.provided_code_action_kinds do if code_action_filter_may_include_actions_of_kind(filter, {kind}) {
			append(&result, provider)
			continue providers
		}
	}
	return shrink_to_slice(&result)
}

@(private = "file")
get_documentation :: proc(provider: ^ec.Code_Action_Provider, actions: []^Code_Action_Item, maybe_only: Maybe(base.Hierarchical_Kind)) -> Maybe(ec.Command) {
	if only, ok := maybe_only.?; ok {
		best: ^ec.Code_Action_Documentation
		for &entry in provider.documentation do if base.hierarchical_kind_contains({entry.kind}, only) {
			if best == nil || base.hierarchical_kind_contains({best.kind}, {entry.kind}) do best = &entry
		}
		if best != nil do return best.command
	}
	// Otherwise, check to see if any of the provided actions match
	for item in actions do if item.action.kind != "" {
		for entry in provider.documentation do if base.hierarchical_kind_contains({entry.kind}, {item.action.kind}) do return entry.command
	}
	return nil
}

// ---- applying ----

Apply_Code_Action_Reason :: enum u8 {
	On_Save,
	From_Problems_View,
	From_Code_Actions,
	From_AI_Lightbulb,
	From_Problems_Hover,
}

@(private = "file")
Apply_Code_Action :: struct {
	services: ^platform.Services,
	item:     ^Code_Action_Item, // its set is retained
	reason:   Apply_Code_Action_Reason,
	preview:  bool,
	editor:   ^eb.Code_Editor,
	cts:      ^base.Cancellation_Token_Source,
	out:      ^base.Promise(struct{}),
}

// Resolves the action, applies its edit and then runs its command. Failures of the command are shown to the user. `editor` is optional.
apply_code_action :: proc(
	services: ^platform.Services, item: ^Code_Action_Item, reason: Apply_Code_Action_Reason, preview := false, editor: ^eb.Code_Editor = nil,
	token: base.Cancellation_Token = nil,
) -> ^base.Promise(struct{}) {
	a := p2_new(Apply_Code_Action)
	a^ = {services, item, reason, preview, editor, base.cancellation_token_source_create(token), base.promise_create(struct{})}
	code_action_set_retain(item.set)
	out := base.promise_retain(a.out)
	resolving := code_action_item_resolve(item, base.cancellation_token_source_token(a.cts))
	base.promise_then(resolving, a, proc(data: rawptr, _: struct{}, _: base.Error) {apply_edit(cast(^Apply_Code_Action)data)}, proc(data: rawptr) {
		finish_apply(cast(^Apply_Code_Action)data, nil)
	})
	base.promise_release(resolving)
	return out
}

@(private = "file")
finish_apply :: proc(a: ^Apply_Code_Action, err: base.Error) {
	if err != nil do base.promise_reject(a.out, err)
	else do base.promise_resolve(a.out, struct{}{})
	base.promise_release(a.out)
	base.cancellation_token_source_destroy(a.cts)
	code_action_set_release(a.item.set)
	p2_free_later(a)
}

@(private = "file")
apply_edit :: proc(a: ^Apply_Code_Action) {
	if base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(a.cts)) {
		finish_apply(a, nil)
		return
	}
	action := &a.item.action
	if action.edit == nil || len(action.edit.edits) == 0 {
		run_command(a)
		return
	}
	if a.editor != nil && !p2_editor_is_alive(a.services, a.editor) do a.editor = nil
	bulk_edits := platform.services_get(a.services, eb.Bulk_Edit_Service)
	if bulk_edits == nil {
		err := base.error_create("There is no service that applies workspace edits")
		finish_apply(a, err)
		base.error_destroy(err)
		return
	}
	provider_id: ec.Provider_Id
	if a.item.provider != nil do provider_id.extension_id = a.item.provider.extension_id
	applying := bulk_edits.apply(bulk_edits.data, action.edit.edits, {
		editor                   = a.editor,
		label                    = action.title,
		quotable_label           = action.title,
		code                     = "undoredo.codeAction",
		respect_auto_save_config = a.reason != .On_Save,
		show_preview             = a.preview,
		reason                   = ec.edit_sources_code_action(action.kind, provider_id),
	})
	base.promise_then(applying, a, proc(data: rawptr, result: eb.Bulk_Edit_Result, err: base.Error) {
		self := cast(^Apply_Code_Action)data
		if err != nil || !result.is_applied do finish_apply(self, err)
		else do run_command(self)
	}, proc(data: rawptr) {finish_apply(cast(^Apply_Code_Action)data, nil)})
	base.promise_release(applying)
}

@(private = "file")
run_command :: proc(a: ^Apply_Code_Action) {
	command, ok := a.item.action.command.?
	if !ok {
		finish_apply(a, nil)
		return
	}
	running := p2_execute_command(a.services, command)
	base.promise_then(running, a, proc(data: rawptr, _: base.Js_Value, err: base.Error) {
		self := cast(^Apply_Code_Action)data
		if err != nil {
			message := base.get_error_message(err)
			if message == "" do message = "An unknown error occurred while applying the code action"
			if self.services.notification != nil do platform.notification_service_error(self.services.notification, message)
		}
		finish_apply(self, nil)
	}, proc(data: rawptr) {finish_apply(cast(^Apply_Code_Action)data, nil)})
	base.promise_release(running)
}

// ---- command ----

@(private = "file")
Execute_Provider :: struct {
	out:           ^base.Promise(base.Js_Value),
	actions:       ^base.Promise(^Code_Action_Set),
	resolve_count: int,
	pending:       int,
}

@(private = "file")
code_action_to_js :: proc(action: ^ec.Code_Action, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "title", base.js_string(action.title, allocator))
	if action.kind != "" do base.js_object_set(o, "kind", base.js_string(action.kind, allocator))
	if command, ok := action.command.?; ok do base.js_object_set(o, "command", p2_command_to_js(command, allocator))
	if action.is_preferred do base.js_object_set(o, "isPreferred", true)
	if action.is_ai do base.js_object_set(o, "isAI", true)
	if action.disabled != "" do base.js_object_set(o, "disabled", base.js_string(action.disabled, allocator))
	if len(action.ranges) > 0 {
		ranges := base.js_array_create(allocator)
		for range in action.ranges do append(&ranges.items, p2_range_to_js(range, allocator))
		base.js_object_set(o, "ranges", ranges)
	}
	if action.edit != nil do base.js_object_set(o, "hasEdit", true)
	return o
}

@(private = "file")
execute_done :: proc(e: ^Execute_Provider) {
	e.pending -= 1
	if e.pending > 0 do return
	allocator := platform.command_result_allocator()
	result := base.js_array_create(allocator)
	for item in e.actions.value.valid_actions do append(&result.items, code_action_to_js(&item.action, allocator))
	base.promise_resolve(e.out, result)
	base.promise_release(e.out)
	base.promise_release(e.actions)
	p2_free_later(e)
}

@(private)
register_code_action_provider_command :: proc() {
	// Arguments: resource, range or selection, kind?, how many actions to resolve?
	_ = platform.commands_registry_register_command("_executeCodeActionProvider", nil, proc(data: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		illegal :: proc() -> ^base.Promise(base.Js_Value) {return base.promise_rejected(base.Js_Value, base.error_create("Illegal argument"))}
		features, models := p2_features(services), platform.services_get(services, ec.Model_Service)
		if len(args) < 2 || features == nil || models == nil do return illegal()
		resource, is_resource := p2_uri_from_arg(args[0])
		if !is_resource do return illegal()
		model := ec.model_service_get_model(models, resource)
		if model == nil do return illegal()

		selection: ec.Selection
		switch v in args[1] {
		case ec.Selection: selection = v
		case ec.Range: selection = ec.selection_from_range(ec.text_model_validate_range(model, v), .LTR)
		case:
			value := platform.command_arg_js(args, 1)
			if o, is_object := value.(^base.Js_Object); is_object && o != nil {
				if s, is_selection := p2_selection_from_js(o); is_selection do selection = s
				else if range, is_range := p2_range_from_js(value); is_range do selection = ec.selection_from_range(ec.text_model_validate_range(model, range), .LTR)
				else do return illegal()
			} else do return illegal()
		}
		trigger := Code_Action_Trigger{type = .Invoke, trigger_action = .Default, filter = {include_source_actions = true}}
		if kind, ok := platform.command_arg_js(args, 2).(string); ok do trigger.filter.include = base.Hierarchical_Kind{kind}

		e := p2_new(Execute_Provider)
		e.out = platform.command_result_create()
		if count, ok := platform.command_arg_js(args, 3).(f64); ok do e.resolve_count = int(count)
		e.actions = get_code_actions(&features.code_action_provider, model, selection, trigger, nil)
		out := base.promise_retain(e.out)
		drop :: proc(self: ^Execute_Provider, err: base.Error) {
			if err != nil do base.promise_reject(self.out, err)
			base.promise_release(self.out)
			base.promise_release(self.actions)
			p2_free_later(self)
		}
		base.promise_then(e.actions, e, proc(data: rawptr, set: ^Code_Action_Set, err: base.Error) {
			self := cast(^Execute_Provider)data
			if err != nil {
				drop(self, err)
				return
			}
			self.pending = 1
			for item in set.valid_actions[:clamp(self.resolve_count, 0, len(set.valid_actions))] {
				resolving := code_action_item_resolve(item, nil)
				self.pending += 1
				base.promise_finally(resolving, self, proc(data: rawptr) {execute_done(cast(^Execute_Provider)data)}, proc(data: rawptr) {
					execute_done(cast(^Execute_Provider)data)
				})
				base.promise_release(resolving)
			}
			execute_done(self)
		}, proc(data: rawptr) {drop(cast(^Execute_Provider)data, nil)})
		return out
	})
}
