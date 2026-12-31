// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggest.ts (MIT)
//
// Items are borrowed from the Suggest_Container of their list. Whoever keeps an item holds a reference with suggest_item_retain; the list
// of the provider is disposed of when no item is left. Upstream has a list of disposables per session instead.
package editor_contrib

import "base:runtime"
import "core:mem/virtual"
import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

SUGGEST_CONTROLLER_ID :: "editor.contrib.suggestController"

// `Context.Visible` upstream is platform.suggest_widget_visible.
SUGGEST_HAS_FOCUSED_SUGGESTION := platform.Raw_Context_Key{key = "suggestWidgetHasFocusedSuggestion", default_value = false, description = "Whether any suggestion is focused"}
SUGGEST_DETAILS_VISIBLE := platform.Raw_Context_Key{key = "suggestWidgetDetailsVisible", default_value = false, description = "Whether suggestion details are visible"}
SUGGEST_DETAILS_FOCUSED := platform.Raw_Context_Key{key = "suggestWidgetDetailsFocused", default_value = false, description = "Whether the details pane of the suggest widget has focus"}
SUGGEST_MULTIPLE_SUGGESTIONS := platform.Raw_Context_Key{key = "suggestWidgetMultipleSuggestions", default_value = false, description = "Whether there are multiple suggestions to pick from"}
SUGGEST_MAKES_TEXT_EDIT := platform.Raw_Context_Key{key = "suggestionMakesTextEdit", default_value = true, description = "Whether inserting the current suggestion yields in a change or has everything already been typed"}
SUGGEST_ACCEPT_SUGGESTIONS_ON_ENTER := platform.Raw_Context_Key{key = "acceptSuggestionOnEnter", default_value = true, description = "Whether suggestions are inserted when pressing Enter"}
SUGGEST_HAS_INSERT_AND_REPLACE_RANGE := platform.Raw_Context_Key{key = "suggestionHasInsertAndReplaceRange", default_value = false, description = "Whether the current suggestion has insert and replace behaviour"}
SUGGEST_INSERT_MODE := platform.Raw_Context_Key{key = "suggestionInsertMode", type = "string", description = "Whether the default behaviour is to insert or replace"} // "insert" or "replace"
SUGGEST_CAN_RESOLVE := platform.Raw_Context_Key{key = "suggestionCanResolve", default_value = false, description = "Whether the current suggestion supports to resolve further details"}

SUGGEST_WIDGET_STATUSBAR_MENU :: platform.Menu_Id("suggestWidgetStatusBar")

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// ---------------------------------------------------------------------------------------------------------------------
// Items

// One list of a provider.
Suggest_Container :: struct {
	refs:       int,
	provider:   ^ec.Completion_Item_Provider,
	promise:    ^base.Promise(Maybe(ec.Completion_List)), // owns what the items point to
	incomplete: bool,
	items:      []Suggest_Item,
	arena:      virtual.Arena, // the items and their lower-case texts
}

// `CompletionItem` in suggest.ts
Suggest_Item :: struct {
	container:           ^Suggest_Container,
	provider:            ^ec.Completion_Item_Provider,
	position:            ec.Position,
	completion:          ec.Completion_Item, // ranges and sort text are filled in

	edit_start:          ec.Position,
	edit_insert_end:     ec.Position,
	edit_replace_end:    ec.Position,

	text_label:          string16,

	// perf
	label_low:           string16,
	sort_text_low:       string16,
	filter_text_low:     string16,

	is_invalid:          bool,

	// sorting, filtering
	score:               base.Fuzzy_Score, // the matches are owned
	distance:            f64,
	idx:                 int,
	word:                string16, // what the item was scored against; borrowed from the completion model

	// resolving
	resolve_duration:    f64, // ms, valid with `is_resolved`
	is_resolved:         bool,
	resolve_cache:       ^base.Promise(struct{}),
	resolved:            [dynamic]^base.Promise(Maybe(ec.Completion_Item)), // `completion` may point into them
}

suggest_item_retain :: proc(item: ^Suggest_Item) -> ^Suggest_Item {
	item.container.refs += 1
	return item
}

suggest_item_release :: proc(item: ^Suggest_Item) {
	if item != nil do container_release(item.container)
}

@(private = "file")
container_release :: proc(c: ^Suggest_Container) {
	c.refs -= 1
	assert(c.refs >= 0)
	if c.refs > 0 do return
	for &item in c.items {
		base.fuzzy_score_destroy(item.score, heap())
		if item.resolve_cache != nil do base.promise_release(item.resolve_cache)
		for p in item.resolved do base.promise_release(p)
		delete(item.resolved)
	}
	if list, ok := c.promise.value.?; ok do ec.result_dispose(list.disposer)
	base.promise_release(c.promise)
	virtual.arena_destroy(&c.arena)
	free(c, heap())
}

// Takes over the score.
suggest_item_set_score :: proc(item: ^Suggest_Item, score: base.Fuzzy_Score) {
	base.fuzzy_score_destroy(item.score, heap())
	item.score = score
}

@(private = "file")
item_init :: proc(item: ^Suggest_Item, container: ^Suggest_Container, position: ec.Position, completion: ec.Completion_Item) {
	arena := virtual.arena_allocator(&container.arena)
	insert, replace := completion.range.insert, completion.range.replace
	item^ = {
		container        = container,
		provider         = container.provider,
		position         = position,
		completion       = completion,
		// normalize ranges
		edit_start       = ec.range_get_start_position(insert),
		edit_insert_end  = ec.range_get_end_position(insert),
		edit_replace_end = ec.range_get_end_position(replace),
		text_label       = completion.label.label,
		// ensure lower-variants (perf)
		label_low        = base.text_to_lower_case(completion.label.label, arena),
		sort_text_low    = base.text_to_lower_case(completion.sort_text, arena),
		filter_text_low  = base.text_to_lower_case(completion.filter_text, arena),
		score            = base.FUZZY_SCORE_DEFAULT,
		resolve_duration = -1,
	}
	item.resolved.allocator = heap()

	// validate label and ranges
	item.is_invalid =
		len(item.text_label) == 0 ||
		ec.range_spans_multiple_lines(insert) || ec.range_spans_multiple_lines(replace) ||
		insert.start_line_number != position.line_number || replace.start_line_number != position.line_number ||
		insert.start_column != replace.start_column

	// create the suggestion resolver
	if container.provider.resolve_completion_item == nil {
		item.is_resolved = true
		item.resolve_duration = 0
	}
}

// Asks the provider for the missing details, once. The caller gets a reference to the promise; it never rejects.
suggest_item_resolve :: proc(item: ^Suggest_Item, token: base.Cancellation_Token) -> ^base.Promise(struct{}) {
	if item.resolve_cache != nil do return base.promise_retain(item.resolve_cache)
	if item.provider.resolve_completion_item == nil {
		item.resolve_cache = base.promise_resolved(struct{}{})
		return base.promise_retain(item.resolve_cache)
	}

	Resolve :: struct {
		item:    ^Suggest_Item,
		done:    ^base.Promise(struct{}),
		source:  ^base.Promise(Maybe(ec.Completion_Item)),
		sub:     base.Disposable,
		watch:   base.Stop_Watch,
	}
	reset :: proc(r: ^Resolve) {
		if r.item.resolve_cache != r.done do return
		base.promise_release(r.item.resolve_cache)
		r.item.resolve_cache = nil
		r.item.is_resolved = false
		r.item.resolve_duration = -1
	}
	finish :: proc(r: ^Resolve) {
		base.dispose(&r.sub)
		base.promise_resolve(r.done, struct{}{})
		base.promise_release(r.done)
		if r.source != nil do base.promise_release(r.source)
		suggest_item_release(r.item)
		free(r, heap())
	}

	r := new(Resolve, heap())
	r.item = suggest_item_retain(item)
	r.done = base.promise_create(struct{})
	r.watch = base.stop_watch_create()
	item.resolve_cache = base.promise_retain(r.done)
	result := base.promise_retain(r.done)
	if token != nil {
		r.sub = base.cancellation_token_on_cancellation_requested(token, r, proc(data: rawptr, _: struct{}) {reset(cast(^Resolve)data)})
	}
	r.source = item.provider.resolve_completion_item(item.provider.data, &item.completion, token)
	if r.source == nil {
		item.is_resolved = true
		item.resolve_duration = 0
		finish(r)
		return result
	}
	base.promise_then(r.source, r, proc(data: rawptr, value: Maybe(ec.Completion_Item), err: base.Error) {
		r := cast(^Resolve)data
		if err == nil {
			if details, ok := value.?; ok {
				assign_details(&r.item.completion, details)
				append(&r.item.resolved, base.promise_retain(r.source))
			}
			r.item.is_resolved = true
			r.item.resolve_duration = base.stop_watch_elapsed(r.watch)
		} else if base.is_cancellation_error(err) {
			// the request was rejected with the cancellation error -> reset cached
			reset(r)
		}
		finish(r)
	}, proc(data: rawptr) {
		reset(cast(^Resolve)data)
		finish(cast(^Resolve)data)
	})
	return result
}

// Takes over the fields that the provider gives.
@(private = "file")
assign_details :: proc(c: ^ec.Completion_Item, d: ec.Completion_Item) {
	if len(d.label.label) > 0 do c.label.label = d.label.label
	if len(d.label.detail) > 0 do c.label.detail = d.label.detail
	if len(d.label.description) > 0 do c.label.description = d.label.description
	if d.tags != {} do c.tags = d.tags
	if d.detail != "" do c.detail = d.detail
	if d.documentation != nil do c.documentation = d.documentation
	if len(d.insert_text) > 0 {
		c.insert_text = d.insert_text
		c.insert_text_rules = d.insert_text_rules
	}
	if len(d.commit_characters) > 0 do c.commit_characters = d.commit_characters
	if len(d.additional_text_edits) > 0 do c.additional_text_edits = d.additional_text_edits
	if d.command != nil do c.command = d.command
	if d.action != nil do c.action = d.action
}

// ---------------------------------------------------------------------------------------------------------------------
// Requests

Snippet_Sort_Order :: enum u8 {
	Top,
	Inline,
	Bottom,
}

Suggest_Kinds :: bit_set[ec.Completion_Item_Kind;u64]

// Items of a previous request that stand in for asking their provider.
Suggest_Reuse :: struct {
	provider: ^ec.Completion_Item_Provider,
	items:    []^Suggest_Item,
}

Completion_Options :: struct {
	snippet_sort_order:      Snippet_Sort_Order,
	kind_filter:             Suggest_Kinds, // not wanted
	provider_filter:         []^ec.Completion_Item_Provider, // empty = all
	provider_items_to_reuse: []Suggest_Reuse,
	hide_deprecated:         bool,
}

COMPLETION_OPTIONS_DEFAULT :: Completion_Options{snippet_sort_order = .Bottom}

@(private = "file")
snippet_suggest_support: ^ec.Completion_Item_Provider

get_snippet_suggest_support :: proc() -> ^ec.Completion_Item_Provider {return snippet_suggest_support}

// Returns the old one.
set_snippet_suggest_support :: proc(support: ^ec.Completion_Item_Provider) -> ^ec.Completion_Item_Provider {
	old := snippet_suggest_support
	snippet_suggest_support = support
	return old
}

// `CompletionItemModel`. Holds a reference to each item. Owned by its promise.
Suggest_Items :: struct {
	items:           []^Suggest_Item,
	needs_clipboard: bool,
}

@(private = "file")
suggest_items_destroy :: proc(result: ^Suggest_Items) {
	if result == nil do return
	for item in result.items do suggest_item_release(item)
	delete(result.items, heap())
	free(result, heap())
}

// What runs until every provider has answered.
@(private = "file")
Request :: struct {
	registry:        ^ec.Language_Feature_Registry(ec.Completion_Item_Provider),
	model:           ^ec.Text_Model, // only used while the token is not cancelled
	position:        ec.Position,
	default_range:   ec.Completion_Item_Ranges,
	options:         Completion_Options, // the slices are in the arena; each reused item is retained
	completion_ctx:  ec.Completion_Context,
	token:           base.Cancellation_Token,
	groups:          [][]^ec.Completion_Item_Provider,
	group_idx:       int, // the running group
	pending:         int, // providers of the running group without answer
	did_add_result:  bool, // by the running group
	is_starting:     bool,
	groups_done:     bool,
	snippets_done:   bool,
	items:           [dynamic]^Suggest_Item,
	needs_clipboard: bool,
	result:          ^base.Promise(^Suggest_Items),
	arena:           virtual.Arena,
}

@(private = "file")
Provider_Call :: struct {
	request:     ^Request,
	provider:    ^ec.Completion_Item_Provider,
	promise:     ^base.Promise(Maybe(ec.Completion_List)),
	is_snippets: bool,
}

// Asks the providers in groups of equal score, and stops after the first group with a result. Everything is borrowed for the call. Rejects
// with a cancellation error when `token` is cancelled; the model must live until then.
provide_suggestion_items :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Completion_Item_Provider),
	model: ^ec.Text_Model,
	position: ec.Position,
	options := COMPLETION_OPTIONS_DEFAULT,
	completion_context := ec.Completion_Context{},
	token: base.Cancellation_Token = nil,
) -> ^base.Promise(^Suggest_Items) {
	r := new(Request, heap())
	arena := virtual.arena_allocator(&r.arena)
	r.registry, r.model, r.position = registry, model, position
	r.token = base.cancellation_token_retain(token) if token != nil else nil
	r.items.allocator = heap()
	r.result = base.promise_create(^Suggest_Items, suggest_items_destroy)

	r.options = options
	r.options.provider_filter = slice.clone(options.provider_filter, arena)
	r.options.provider_items_to_reuse = make([]Suggest_Reuse, len(options.provider_items_to_reuse), arena)
	for reuse, i in options.provider_items_to_reuse {
		r.options.provider_items_to_reuse[i] = {reuse.provider, slice.clone(reuse.items, arena)}
		for item in reuse.items do suggest_item_retain(item)
	}
	r.completion_ctx = completion_context
	r.completion_ctx.trigger_character = base.text_clone(completion_context.trigger_character, arena)

	replace := ec.range_from_positions(position, position)
	if word, ok := ec.text_model_get_word_at_position(model, position); ok {
		replace = {position.line_number, word.start_column, position.line_number, word.end_column}
	}
	r.default_range = {insert = ec.range_set_end_position(replace, position.line_number, position.column), replace = replace}

	groups := ec.language_feature_registry_ordered_groups(registry, model, context.temp_allocator)
	r.groups = make([][]^ec.Completion_Item_Provider, len(groups), arena)
	for group, i in groups do r.groups[i] = slice.clone(group, arena)

	result := base.promise_retain(r.result)
	request_snippets(r)
	r.group_idx = -1
	next_group(r)
	return result
}

// Takes over the promise. Returns whether an item was added.
@(private = "file")
on_completion_list :: proc(r: ^Request, provider: ^ec.Completion_Item_Provider, promise: ^base.Promise(Maybe(ec.Completion_List))) -> bool {
	list, has_list := promise.value.?
	if promise.status != .Resolved || !has_list {
		base.promise_release(promise)
		return false
	}

	c := new(Suggest_Container, heap())
	c.refs = 1
	c.provider = provider
	c.promise = promise
	c.incomplete = list.incomplete
	c.items = make([]Suggest_Item, len(list.suggestions), virtual.arena_allocator(&c.arena))
	count := 0
	for suggestion in list.suggestions {
		suggestion := suggestion
		if suggestion.kind in r.options.kind_filter do continue
		// skip if not showing deprecated suggestions
		if r.options.hide_deprecated && .Deprecated in suggestion.tags do continue
		// fill in default range when missing
		if suggestion.range == {} do suggestion.range = r.default_range
		// fill in default sortText when missing
		if len(suggestion.sort_text) == 0 do suggestion.sort_text = suggestion.label.label
		if !r.needs_clipboard && .Insert_As_Snippet in suggestion.insert_text_rules {
			r.needs_clipboard = snippet_parser_guess_needs_clipboard(suggestion.insert_text)
		}
		item := &c.items[count]
		item_init(item, c, r.position, suggestion)
		append(&r.items, suggest_item_retain(item))
		count += 1
	}
	c.items = c.items[:count]
	container_release(c)
	return count > 0
}

// true when the provider does not need to be asked
@(private = "file")
reuse_items :: proc(r: ^Request, provider: ^ec.Completion_Item_Provider) -> (added: bool, ok: bool) {
	for reuse in r.options.provider_items_to_reuse do if reuse.provider == provider {
		for item in reuse.items do append(&r.items, suggest_item_retain(item))
		return len(reuse.items) > 0, true
	}
	return false, false
}

// false when there is nothing to wait for
@(private = "file")
request_items :: proc(r: ^Request, provider: ^ec.Completion_Item_Provider, is_snippets: bool) -> bool {
	promise := provider.provide_completion_items(provider.data, r.model, r.position, r.completion_ctx, r.token)
	if promise == nil do return false
	call := new(Provider_Call, heap())
	call^ = {r, provider, promise, is_snippets}

	settle :: proc(call: ^Provider_Call) {
		r, is_snippets := call.request, call.is_snippets
		added := on_completion_list(r, call.provider, call.promise)
		free(call, heap())
		if is_snippets {
			r.snippets_done = true
			finish_if_done(r)
			return
		}
		r.did_add_result ||= added
		r.pending -= 1
		if r.pending == 0 && !r.is_starting do next_group(r)
	}
	base.promise_then(promise, call, proc(data: rawptr, _: Maybe(ec.Completion_List), err: base.Error) {
		if err != nil do base.on_unexpected_external_error(err)
		settle(cast(^Provider_Call)data)
	}, proc(data: rawptr) {settle(cast(^Provider_Call)data)})
	return true
}

// ask for snippets in parallel to asking "real" providers. Only do something if configured to do so - no snippet filter, no
// special-providers-only request
@(private = "file")
request_snippets :: proc(r: ^Request) {
	r.snippets_done = true
	support := snippet_suggest_support
	if support == nil || .Snippet in r.options.kind_filter do return
	// we have items from a previous session that we can reuse
	if _, reused := reuse_items(r, support); reused do return
	if len(r.options.provider_filter) > 0 && !slice.contains(r.options.provider_filter, support) do return
	r.snippets_done = !request_items(r, support, true)
}

// providers are ordered in groups of equal score and once a group produces a result the process stops
@(private = "file")
next_group :: proc(r: ^Request) {
	for {
		if r.did_add_result || base.cancellation_token_is_cancellation_requested(r.token) do break
		r.group_idx += 1
		if r.group_idx >= len(r.groups) do break

		r.is_starting = true
		for provider in r.groups[r.group_idx] {
			// we have items from a previous session that we can reuse
			if added, reused := reuse_items(r, provider); reused {
				r.did_add_result ||= added
				continue
			}
			// check if this provider is filtered out
			if len(r.options.provider_filter) > 0 && !slice.contains(r.options.provider_filter, provider) do continue
			if request_items(r, provider, false) do r.pending += 1
		}
		r.is_starting = false
		if r.pending > 0 do return
	}
	r.groups_done = true
	finish_if_done(r)
}

@(private = "file")
finish_if_done :: proc(r: ^Request) {
	if !r.groups_done || !r.snippets_done do return

	result := new(Suggest_Items, heap())
	result.items = r.items[:]
	result.needs_clipboard = r.needs_clipboard
	if base.cancellation_token_is_cancellation_requested(r.token) {
		suggest_items_destroy(result)
		base.promise_reject(r.result, base.cancellation_error())
	} else {
		suggest_items_sort(result.items, r.options.snippet_sort_order)
		base.promise_resolve(r.result, result)
	}

	for reuse in r.options.provider_items_to_reuse do for item in reuse.items do suggest_item_release(item)
	if r.token != nil do base.cancellation_token_release(r.token)
	base.promise_release(r.result)
	virtual.arena_destroy(&r.arena)
	free(r, heap())
}

@(private = "file")
default_comparator :: proc(a, b: ^Suggest_Item) -> int {
	// check with 'sortText'
	if len(a.sort_text_low) > 0 && len(b.sort_text_low) > 0 {
		if order := base.compare(a.sort_text_low, b.sort_text_low); order != 0 do return order
	}
	// check with 'label'
	if order := base.compare(a.text_label, b.text_label); order != 0 do return order
	// check with 'type'
	return int(a.completion.kind) - int(b.completion.kind)
}

suggest_items_sort :: proc(items: []^Suggest_Item, snippets: Snippet_Sort_Order) {
	snippet_order :: proc(a, b: ^Suggest_Item) -> int {
		return int(b.completion.kind == .Snippet) - int(a.completion.kind == .Snippet)
	}
	switch snippets {
	case .Inline:
		slice.stable_sort_by(items, proc(a, b: ^Suggest_Item) -> bool {return default_comparator(a, b) < 0})
	case .Top:
		slice.stable_sort_by(items, proc(a, b: ^Suggest_Item) -> bool {
			order := snippet_order(a, b)
			return order < 0 || order == 0 && default_comparator(a, b) < 0
		})
	case .Bottom:
		slice.stable_sort_by(items, proc(a, b: ^Suggest_Item) -> bool {
			order := snippet_order(a, b)
			return order > 0 || order == 0 && default_comparator(a, b) < 0
		})
	}
}

show_simple_suggestions :: proc(editor: ^eb.Code_Editor, provider: ^ec.Completion_Item_Provider) {
	if c := suggest_controller_get(editor); c != nil do suggest_controller_trigger_suggest(c, {provider}, no_filter = true)
}

Suggest_Item_Preselector :: struct {
	data:     rawptr,
	// The preselector with highest priority is asked first.
	priority: int,
	// Is called to preselect a suggest item. When -1 is returned, item preselectors with lower priority are asked.
	select:   proc(data: rawptr, model: ^ec.Text_Model, pos: ec.Position, items: []^Suggest_Item) -> int,
}

quick_suggestions_options_is_all_off :: proc(config: ec.Internal_Quick_Suggestions_Options) -> bool {
	return config.other == .Off && config.comments == .Off && config.strings == .Off
}

quick_suggestions_options_is_all_on :: proc(config: ec.Internal_Quick_Suggestions_Options) -> bool {
	return config.other == .On && config.comments == .On && config.strings == .On
}

quick_suggestions_options_value_for :: proc(config: ec.Internal_Quick_Suggestions_Options, token_type: ec.Standard_Token_Type) -> ec.Quick_Suggestions_Value {
	#partial switch token_type {
	case .Comment: return config.comments
	case .String: return config.strings
	}
	return config.other
}

// ---------------------------------------------------------------------------------------------------------------------
// _executeCompletionItemProvider

@(private = "file")
range_to_js :: proc(r: ec.Range, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "startLineNumber", f64(r.start_line_number))
	base.js_object_set(o, "startColumn", f64(r.start_column))
	base.js_object_set(o, "endLineNumber", f64(r.end_line_number))
	base.js_object_set(o, "endColumn", f64(r.end_column))
	return o
}

@(private = "file")
command_to_js :: proc(command: ec.Command, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "id", base.js_string(command.id, allocator))
	base.js_object_set(o, "title", base.js_string(command.title, allocator))
	if command.tooltip != "" do base.js_object_set(o, "tooltip", base.js_string(command.tooltip, allocator))
	arguments := base.js_array_create(allocator)
	for argument in command.arguments do append(&arguments.items, base.js_value_clone(argument, allocator))
	base.js_object_set(o, "arguments", arguments)
	return o
}

// The markdown and the other texts of an item, for commands that return JS values.
@(private)
suggest_documentation_to_js :: proc(documentation: ec.Documentation, allocator: runtime.Allocator) -> base.Js_Value {
	switch d in documentation {
	case string: return base.js_string(d, allocator)
	case base.Markdown_String:
		o := base.js_object_create(allocator)
		base.js_object_set(o, "value", base.js_string(d.value, allocator))
		return o
	}
	return nil
}

@(private = "file")
completion_to_js :: proc(c: ec.Completion_Item, allocator: runtime.Allocator) -> base.Js_Value {
	text :: proc(s: string16, allocator: runtime.Allocator) -> base.Js_Value {return base.js_string(base.utf16_to_string(s, context.temp_allocator), allocator)}
	o := base.js_object_create(allocator)
	if len(c.label.detail) > 0 || len(c.label.description) > 0 {
		label := base.js_object_create(allocator)
		base.js_object_set(label, "label", text(c.label.label, allocator))
		if len(c.label.detail) > 0 do base.js_object_set(label, "detail", text(c.label.detail, allocator))
		if len(c.label.description) > 0 do base.js_object_set(label, "description", text(c.label.description, allocator))
		base.js_object_set(o, "label", label)
	} else {
		base.js_object_set(o, "label", text(c.label.label, allocator))
	}
	base.js_object_set(o, "kind", f64(c.kind))
	if .Deprecated in c.tags {
		tags := base.js_array_create(allocator)
		append(&tags.items, f64(ec.Completion_Item_Tag.Deprecated))
		base.js_object_set(o, "tags", tags)
	}
	if c.detail != "" do base.js_object_set(o, "detail", base.js_string(c.detail, allocator))
	if c.documentation != nil do base.js_object_set(o, "documentation", suggest_documentation_to_js(c.documentation, allocator))
	if len(c.sort_text) > 0 do base.js_object_set(o, "sortText", text(c.sort_text, allocator))
	if len(c.filter_text) > 0 do base.js_object_set(o, "filterText", text(c.filter_text, allocator))
	if c.preselect do base.js_object_set(o, "preselect", true)
	base.js_object_set(o, "insertText", text(c.insert_text, allocator))
	if c.insert_text_rules != {} {
		rules := (1 if .Keep_Whitespace in c.insert_text_rules else 0) | (4 if .Insert_As_Snippet in c.insert_text_rules else 0)
		base.js_object_set(o, "insertTextRules", f64(rules))
	}
	if c.range.insert == c.range.replace {
		base.js_object_set(o, "range", range_to_js(c.range.insert, allocator))
	} else {
		ranges := base.js_object_create(allocator)
		base.js_object_set(ranges, "insert", range_to_js(c.range.insert, allocator))
		base.js_object_set(ranges, "replace", range_to_js(c.range.replace, allocator))
		base.js_object_set(o, "range", ranges)
	}
	if len(c.commit_characters) > 0 {
		characters := base.js_array_create(allocator)
		for ch in c.commit_characters do append(&characters.items, text(ch, allocator))
		base.js_object_set(o, "commitCharacters", characters)
	}
	if len(c.additional_text_edits) > 0 {
		edits := base.js_array_create(allocator)
		for edit in c.additional_text_edits {
			e := base.js_object_create(allocator)
			base.js_object_set(e, "range", range_to_js(edit.range, allocator))
			base.js_object_set(e, "text", text(edit.text, allocator))
			append(&edits.items, e)
		}
		base.js_object_set(o, "additionalTextEdits", edits)
	}
	if command, ok := c.command.?; ok do base.js_object_set(o, "command", command_to_js(command, allocator))
	return o
}

// Arguments: an optional trigger character and the number of items to resolve.
@(private = "file")
execute_completion_item_provider :: proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, args: []base.Js_Value) -> ^base.Promise(base.Js_Value) {
	features := platform.services_get(services, ec.Language_Features_Service)
	if features == nil do return base.promise_rejected(base.Js_Value, base.error_create("There are no language features"))

	Execute :: struct {
		completions: ^base.Promise(^Suggest_Items),
		result:      ^base.Promise(base.Js_Value),
		max_resolve: int,
		pending:     int,
	}
	finish :: proc(x: ^Execute) {
		if x.completions.value != nil {
			allocator := platform.command_result_allocator()
			list := base.js_object_create(allocator)
			suggestions := base.js_array_create(allocator)
			incomplete := false
			for item in x.completions.value.items {
				incomplete ||= item.container.incomplete
				append(&suggestions.items, completion_to_js(item.completion, allocator))
			}
			base.js_object_set(list, "incomplete", incomplete)
			base.js_object_set(list, "suggestions", suggestions)
			base.promise_resolve(x.result, list)
		} else {
			base.promise_reject(x.result, base.cancellation_error())
		}
		base.promise_release(x.result)
		base.promise_release(x.completions)
		free(x, heap())
	}

	completion_context: ec.Completion_Context
	if len(args) > 0 do if character, ok := args[0].(string); ok && character != "" {
		completion_context = {.Trigger_Character, base.string_to_utf16(character, context.temp_allocator)}
	}
	x := new(Execute, heap())
	if len(args) > 1 do x.max_resolve = int(args[1].(f64) or_else 0)
	x.result = platform.command_result_create()
	result := base.promise_retain(x.result)
	x.completions = provide_suggestion_items(&features.completion_provider, model, ec.text_model_validate_position(model, position), completion_context = completion_context)
	base.promise_then(x.completions, x, proc(data: rawptr, completions: ^Suggest_Items, err: base.Error) {
		x := cast(^Execute)data
		x.pending = 1
		if completions != nil do for item in completions.items[:clamp(x.max_resolve, 0, len(completions.items))] {
			x.pending += 1
			promise := suggest_item_resolve(item, nil)
			base.promise_then(promise, x, proc(data: rawptr, _: struct{}, _: base.Error) {
				x := cast(^Execute)data
				x.pending -= 1
				if x.pending == 0 do finish(x)
			})
			base.promise_release(promise)
		}
		x.pending -= 1
		if x.pending == 0 do finish(x)
	})
	return result
}

// Part of `register_suggest`.
@(private)
suggest_register_context_keys_and_commands :: proc() {
	platform.register_raw_context_keys(
		&SUGGEST_HAS_FOCUSED_SUGGESTION, &SUGGEST_DETAILS_VISIBLE, &SUGGEST_DETAILS_FOCUSED, &SUGGEST_MULTIPLE_SUGGESTIONS, &SUGGEST_MAKES_TEXT_EDIT,
		&SUGGEST_ACCEPT_SUGGESTIONS_ON_ENTER, &SUGGEST_HAS_INSERT_AND_REPLACE_RANGE, &SUGGEST_INSERT_MODE, &SUGGEST_CAN_RESOLVE,
	)
	eb.register_model_and_position_command("_executeCompletionItemProvider", execute_completion_item_provider)
}
