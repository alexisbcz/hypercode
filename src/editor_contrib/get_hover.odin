// Ported from vscode/src/vs/editor/contrib/hover/browser/getHover.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

// What one provider answered. `hover` lives as long as the reference to `promise`, which belongs to whoever gets the result.
Hover_Provider_Result :: struct {
	provider: ^ec.Hover_Provider,
	hover:    ec.Hover,
	ordinal:  int,
	promise:  ^base.Promise(Maybe(ec.Hover)),
}

@(private = "file")
Hover_Request :: struct {
	pending:   int,
	data:      rawptr,
	on_result: proc(data: rawptr, result: Hover_Provider_Result),
	on_done:   proc(data: rawptr),
}

@(private = "file")
Hover_Request_Item :: struct {
	request:  ^Hover_Request,
	provider: ^ec.Hover_Provider,
	ordinal:  int,
	promise:  ^base.Promise(Maybe(ec.Hover)),
}

// `getHoverProviderResultsAsAsyncIterable`: asks all providers and hands out the answers in the order in which they arrive. The receiver
// releases result.promise. on_done is called exactly once, at the end, also when the token is canceled.
get_hover_provider_results :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Hover_Provider), model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token,
	recursive: bool, data: rawptr, on_result: proc(data: rawptr, result: Hover_Provider_Result), on_done: proc(data: rawptr),
) {
	providers := ec.language_feature_registry_ordered(registry, model, recursive, context.temp_allocator)
	request := p2_new(Hover_Request)
	request^ = {1, data, on_result, on_done}
	finish :: proc(r: ^Hover_Request) {
		r.pending -= 1
		if r.pending > 0 do return
		r.on_done(r.data)
		p2_free_later(r)
	}
	for provider, i in providers {
		promise := provider.provide_hover(provider.data, model, position, token, {})
		if promise == nil do continue
		item := p2_new(Hover_Request_Item)
		item^ = {request, provider, i, promise}
		request.pending += 1
		base.promise_then(promise, item, proc(data: rawptr, value: Maybe(ec.Hover), err: base.Error) {
			it := cast(^Hover_Request_Item)data
			hover, ok := value.?
			switch {
			case err != nil:
				base.on_unexpected_external_error(err)
				base.promise_release(it.promise)
			case !ok || len(hover.contents) == 0: // a hover without a range is for the word at the position
				base.promise_release(it.promise)
			case:
				it.request.on_result(it.request.data, {it.provider, hover, it.ordinal, it.promise})
			}
			finish(it.request)
			p2_free_later(it)
		}, proc(data: rawptr) {
			it := cast(^Hover_Request_Item)data
			base.promise_release(it.promise)
			finish(it.request)
			p2_free_later(it)
		})
	}
	finish(request)
}

// `getHoversPromise`: all hovers at a position, as JSON for commands.
@(private = "file")
Hovers_Command :: struct {
	result: ^base.Promise(base.Js_Value),
	hovers: ^base.Js_Array,
}

@(private = "file")
hover_to_js :: proc(hover: ec.Hover, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	contents := base.js_array_create(allocator)
	for content in hover.contents do append(&contents.items, p2_markdown_to_js(content, allocator))
	base.js_object_set(o, "contents", contents)
	if range, ok := hover.range.?; ok do base.js_object_set(o, "range", p2_range_to_js(range, allocator))
	if hover.can_increase_verbosity do base.js_object_set(o, "canIncreaseVerbosity", true)
	if hover.can_decrease_verbosity do base.js_object_set(o, "canDecreaseVerbosity", true)
	return o
}

@(private = "file")
execute_hover_provider :: proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, recursive: bool) -> ^base.Promise(base.Js_Value) {
	features := p2_features(services)
	if features == nil do return nil
	allocator := platform.command_result_allocator()
	c := p2_new(Hovers_Command)
	c.result = platform.command_result_create()
	c.hovers = base.js_array_create(allocator)
	out := base.promise_retain(c.result)
	get_hover_provider_results(&features.hover_provider, model, position, nil, recursive, c, proc(data: rawptr, result: Hover_Provider_Result) {
		self := cast(^Hovers_Command)data
		append(&self.hovers.items, hover_to_js(result.hover, platform.command_result_allocator()))
		base.promise_release(result.promise)
	}, proc(data: rawptr) {
		self := cast(^Hovers_Command)data
		base.promise_resolve(self.result, self.hovers)
		base.promise_release(self.result)
		free(self, p2_heap())
	})
	return out
}

@(private)
register_get_hover :: proc() {
	_ = eb.register_model_and_position_command("_executeHoverProvider", proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, args: []base.Js_Value) -> ^base.Promise(base.Js_Value) {
		return execute_hover_provider(services, model, position, false)
	})
	_ = eb.register_model_and_position_command("_executeHoverProvider_recursive", proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, args: []base.Js_Value) -> ^base.Promise(base.Js_Value) {
		return execute_hover_provider(services, model, position, true)
	})
}
