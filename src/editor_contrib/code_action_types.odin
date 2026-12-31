// Ported from vscode/src/vs/editor/contrib/codeAction/common/types.ts (MIT)
package editor_contrib

import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

CODE_ACTION_KIND_QUICK_FIX :: base.Hierarchical_Kind{"quickfix"}
CODE_ACTION_KIND_REFACTOR :: base.Hierarchical_Kind{"refactor"}
CODE_ACTION_KIND_REFACTOR_EXTRACT :: base.Hierarchical_Kind{"refactor.extract"}
CODE_ACTION_KIND_REFACTOR_INLINE :: base.Hierarchical_Kind{"refactor.inline"}
CODE_ACTION_KIND_REFACTOR_MOVE :: base.Hierarchical_Kind{"refactor.move"}
CODE_ACTION_KIND_REFACTOR_REWRITE :: base.Hierarchical_Kind{"refactor.rewrite"}
CODE_ACTION_KIND_NOTEBOOK :: base.Hierarchical_Kind{"notebook"}
CODE_ACTION_KIND_SOURCE :: base.Hierarchical_Kind{"source"}
CODE_ACTION_KIND_SOURCE_ORGANIZE_IMPORTS :: base.Hierarchical_Kind{"source.organizeImports"}
CODE_ACTION_KIND_SOURCE_FIX_ALL :: base.Hierarchical_Kind{"source.fixAll"}
CODE_ACTION_KIND_SURROUND_WITH :: base.Hierarchical_Kind{"refactor.surround"}

Code_Action_Auto_Apply :: enum u8 {
	Unspecified,
	If_Single,
	First,
	Never,
}

Code_Action_Trigger_Source :: enum u8 {
	Refactor,
	Refactor_Preview,
	Lightbulb,
	Default,
	Source_Action,
	Quick_Fix,
	Fix_All,
	Organize_Imports,
	Auto_Fix,
	Quick_Fix_Hover,
	On_Save,
	Problems_View,
}

CODE_ACTION_TRIGGER_SOURCE_NAMES := [Code_Action_Trigger_Source]string {
	.Refactor         = "refactor",
	.Refactor_Preview = "refactor preview",
	.Lightbulb        = "lightbulb",
	.Default          = "other (default)",
	.Source_Action    = "source action",
	.Quick_Fix        = "quick fix action",
	.Fix_All          = "fix all",
	.Organize_Imports = "organize imports",
	.Auto_Fix         = "auto fix",
	.Quick_Fix_Hover  = "quick fix hover window",
	.On_Save          = "save participants",
	.Problems_View    = "problems view",
}

Code_Action_Filter :: struct {
	include:                        Maybe(base.Hierarchical_Kind),
	excludes:                       []base.Hierarchical_Kind,
	include_source_actions:         bool,
	only_include_preferred_actions: bool,
}

code_action_filter_may_include_actions_of_kind :: proc(filter: Code_Action_Filter, provided_kind: base.Hierarchical_Kind) -> bool {
	// A provided kind may be a subset or superset of our filtered kind
	if include, ok := filter.include.?; ok && !base.hierarchical_kind_intersects(include, provided_kind) do return false
	for exclude in filter.excludes do if excludes_action(provided_kind, exclude, filter.include) do return false
	// Don't return source actions unless they are explicitly requested
	return filter.include_source_actions || !base.hierarchical_kind_contains(CODE_ACTION_KIND_SOURCE, provided_kind)
}

code_action_filter_accepts :: proc(filter: Code_Action_Filter, action: ^ec.Code_Action) -> bool {
	kind := base.Hierarchical_Kind{action.kind}
	has_kind := action.kind != ""
	if include, ok := filter.include.?; ok && (!has_kind || !base.hierarchical_kind_contains(include, kind)) do return false
	if has_kind {
		for exclude in filter.excludes do if excludes_action(kind, exclude, filter.include) do return false
		// Don't return source actions unless they are explicitly requested
		if !filter.include_source_actions && base.hierarchical_kind_contains(CODE_ACTION_KIND_SOURCE, kind) do return false
	}
	return !filter.only_include_preferred_actions || action.is_preferred
}

@(private = "file")
excludes_action :: proc(provided_kind, exclude: base.Hierarchical_Kind, maybe_include: Maybe(base.Hierarchical_Kind)) -> bool {
	if !base.hierarchical_kind_contains(exclude, provided_kind) do return false
	// If the include is more specific, don't filter out
	include, ok := maybe_include.?
	return !ok || !base.hierarchical_kind_contains(exclude, include)
}

Code_Action_Trigger_Context :: struct {
	not_available_message: string,
	position:              ec.Position,
}

Code_Action_Trigger :: struct {
	type:            ec.Code_Action_Trigger_Type,
	trigger_action:  Code_Action_Trigger_Source,
	filter:          Code_Action_Filter,
	auto_apply:      Code_Action_Auto_Apply,
	trigger_context: Maybe(Code_Action_Trigger_Context),
}

code_action_trigger_clone :: proc(t: Code_Action_Trigger) -> Code_Action_Trigger {
	out := t
	if include, ok := t.filter.include.?; ok do out.filter.include = base.Hierarchical_Kind{p2_clone(include.value)}
	out.filter.excludes = make([]base.Hierarchical_Kind, len(t.filter.excludes), p2_heap())
	for exclude, i in t.filter.excludes do out.filter.excludes[i] = {p2_clone(exclude.value)}
	if ctx, ok := t.trigger_context.?; ok do out.trigger_context = Code_Action_Trigger_Context{p2_clone(ctx.not_available_message), ctx.position}
	return out
}

code_action_trigger_destroy :: proc(t: Code_Action_Trigger) {
	if include, ok := t.filter.include.?; ok do p2_delete(include.value)
	for exclude in t.filter.excludes do p2_delete(exclude.value)
	delete(t.filter.excludes, p2_heap())
	if ctx, ok := t.trigger_context.?; ok do p2_delete(ctx.not_available_message)
}

// The arguments of the commands; `kind` is borrowed from them.
Code_Action_Command_Args :: struct {
	kind:      base.Hierarchical_Kind,
	apply:     Code_Action_Auto_Apply,
	preferred: bool,
}

code_action_command_args_from_user :: proc(arg: base.Js_Value, default_kind: base.Hierarchical_Kind, default_apply: Code_Action_Auto_Apply) -> Code_Action_Command_Args {
	result := Code_Action_Command_Args{default_kind, default_apply, false}
	o, ok := arg.(^base.Js_Object)
	if !ok || o == nil do return result
	if kind, is_string := base.js_object_get(o, "kind").(string); is_string do result.kind = {kind}
	if apply, is_string := base.js_object_get(o, "apply").(string); is_string {
		switch strings.to_lower(apply, context.temp_allocator) {
		case "first": result.apply = .First
		case "never": result.apply = .Never
		case "ifsingle": result.apply = .If_Single
		}
	}
	if preferred, is_bool := base.js_object_get(o, "preferred").(bool); is_bool do result.preferred = preferred
	return result
}

// One action in a Code_Action_Set. It lives as long as `set`, the set of the request that found it.
Code_Action_Item :: struct {
	action:   ec.Code_Action, // a shallow copy: `edit` and `diagnostics` are replaced here
	provider: ^ec.Code_Action_Provider,
	set:      ^Code_Action_Set,
	resolved: ^base.Promise(Maybe(ec.Code_Action)), // owns the resolved edit
}

// Reference counted, instead of upstream's `dispose` by one of the users: the menu, the light bulb and the hover may outlive each other.
Code_Action_Set :: struct {
	refs:          int,
	valid_actions: []^Code_Action_Item,
	all_actions:   []^Code_Action_Item,
	documentation: []ec.Command,
	has_auto_fix:  bool,
	has_ai_fix:    bool,
	all_ai_fixes:  bool,

	// The rest is private.
	registry:      ^ec.Language_Feature_Registry(ec.Code_Action_Provider),
	items:         []^Code_Action_Item, // owned
	lists:         [dynamic]^base.Promise(Maybe(ec.Code_Action_List)), // of the providers
	sets:          [dynamic]^Code_Action_Set, // where the actions of a combined set come from
	diagnostics:   [dynamic][]platform.Marker_Data,
}

code_action_set_retain :: proc(s: ^Code_Action_Set) -> ^Code_Action_Set {
	if s != nil do s.refs += 1
	return s
}

code_action_set_release :: proc(s: ^Code_Action_Set) {
	if s == nil do return
	s.refs -= 1
	if s.refs > 0 do return
	for item in s.items {
		base.promise_release(item.resolved)
		free(item, p2_heap())
	}
	delete(s.items, p2_heap())
	delete(s.valid_actions, p2_heap())
	delete(s.all_actions, p2_heap())
	for command in s.documentation do ec.command_destroy(command, p2_heap())
	delete(s.documentation, p2_heap())
	for promise in s.lists {
		if list, ok := promise.value.?; ok do ec.result_dispose(list.disposer)
		base.promise_release(promise)
	}
	delete(s.lists)
	for other in s.sets do code_action_set_release(other)
	delete(s.sets)
	for markers in s.diagnostics {
		for marker in markers do platform.marker_data_destroy(marker, p2_heap())
		delete(markers, p2_heap())
	}
	delete(s.diagnostics)
	free(s, p2_heap())
}

@(private = "file")
Resolve_Action :: struct {
	item:    ^Code_Action_Item,
	promise: ^base.Promise(Maybe(ec.Code_Action)),
	out:     ^base.Promise(struct{}),
}

// Asks the provider for the edit if the action has none yet. Failures are reported and leave the action as it is.
code_action_item_resolve :: proc(item: ^Code_Action_Item, token: base.Cancellation_Token) -> ^base.Promise(struct{}) {
	if item.action.edit != nil || item.provider == nil || !provider_is_registered(item) || item.provider.resolve_code_action == nil do return p2_done()
	promise := item.provider.resolve_code_action(item.provider.data, &item.action, token)
	if promise == nil do return p2_done()
	r := p2_new(Resolve_Action)
	r^ = {item, promise, base.promise_create(struct{})}
	code_action_set_retain(item.set)
	out := base.promise_retain(r.out)
	finish :: proc(r: ^Resolve_Action) {
		base.promise_resolve(r.out, struct{}{})
		base.promise_release(r.out)
		base.promise_release(r.promise)
		code_action_set_release(r.item.set)
		p2_free_later(r)
	}
	base.promise_then(promise, r, proc(data: rawptr, value: Maybe(ec.Code_Action), err: base.Error) {
		self := cast(^Resolve_Action)data
		if err != nil do base.on_unexpected_external_error(err)
		else if action, ok := value.?; ok {
			self.item.action.edit = action.edit
			base.promise_release(self.item.resolved)
			self.item.resolved = base.promise_retain(self.promise)
		}
		finish(self)
	}, proc(data: rawptr) {finish(cast(^Resolve_Action)data)})
	return out
}

// The menu may still show actions of a language server that is gone.
@(private = "file")
provider_is_registered :: proc(item: ^Code_Action_Item) -> bool {
	for entry in item.set.registry.entries do if entry.provider == item.provider do return true
	return false
}

@(private)
code_action_kind_is_quick_fix :: proc(action: ^ec.Code_Action) -> bool {
	return action.kind != "" && base.hierarchical_kind_contains(CODE_ACTION_KIND_QUICK_FIX, {action.kind})
}

@(private)
p2_editor_is_alive :: proc(services: ^platform.Services, editor: ^eb.Code_Editor) -> bool {
	editors := platform.services_get(services, eb.Code_Editor_Service)
	if editor == nil || editors == nil do return false
	for other in eb.code_editor_service_list_code_editors(editors) do if other == editor do return true
	return false
}
