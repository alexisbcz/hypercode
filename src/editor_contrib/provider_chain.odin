// Ported from vscode/src/vs/editor/contrib/{parameterHints,linkedEditing,wordHighlighter} (MIT)
//
// Asks the providers of a language feature one after the other until one has a good answer; `first` of async.ts with the providers in
// order of their score. It ends early when the document closes, and leaves out providers that are unregistered in the meantime.
package editor_contrib

import "base:runtime"
import "core:slice"
import "hc:base"
import ec "hc:editor_common"

@(private)
Provider_Chain :: struct($P, $T: typeid) {
	registry:         ^ec.Language_Feature_Registry(P),
	model:            ^ec.Text_Model,
	providers:        []^P,
	index:            int,
	token:            base.Cancellation_Token,
	data:             rawptr,
	ask:              proc(data: rawptr, provider: ^P, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise(T),
	is_good:          proc(value: T) -> bool,
	drop:             proc(data: rawptr),
	discard:          proc(value: T),
	out, current:     ^base.Promise(T),
	model_listener:   base.Disposable,
	token_listener:   base.Disposable,
}

// `data` is taken over: `drop` runs exactly once. `discard`, which may be nil, gets an answer that comes too late to be returned.
// The promise resolves to the empty value without a good answer, after cancellation, and when the document closes.
@(private)
ask_providers_in_order :: proc(
	registry: ^ec.Language_Feature_Registry($P),
	model: ^ec.Text_Model,
	token: base.Cancellation_Token,
	data: rawptr,
	ask: proc(data: rawptr, provider: ^P, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise($T),
	is_good: proc(value: T) -> bool,
	drop: proc(data: rawptr),
	discard: proc(value: T) = nil,
) -> ^base.Promise(T) {
	Chain :: Provider_Chain(P, T)
	c := new(Chain, runtime.heap_allocator())
	c^ = {
		registry  = registry,
		model     = model,
		providers = ec.language_feature_registry_ordered(registry, model, allocator = runtime.heap_allocator()),
		token     = base.cancellation_token_retain(token),
		data      = data,
		ask       = ask,
		is_good   = is_good,
		drop      = drop,
		discard   = discard,
		out       = base.promise_create(T),
	}
	c.model_listener = base.subscribe(&model.on_will_dispose, c, proc(data: rawptr, _: struct{}) {provider_chain_abort(cast(^Chain)data)})
	c.token_listener = base.cancellation_token_on_cancellation_requested(token, c, proc(data: rawptr, _: struct{}) {provider_chain_abort(cast(^Chain)data)})
	out := base.promise_retain(c.out)
	provider_chain_next(c)
	return out
}

@(private = "file")
provider_chain_free :: proc(c: ^Provider_Chain($P, $T)) {
	base.dispose(&c.model_listener)
	base.dispose(&c.token_listener)
	base.cancellation_token_release(c.token)
	base.promise_release(c.current)
	base.promise_release(c.out)
	if c.drop != nil do c.drop(c.data)
	delete(c.providers, runtime.heap_allocator())
	free(c, runtime.heap_allocator())
}

// Gives the empty answer; the chain itself waits for the provider that is working.
@(private = "file")
provider_chain_abort :: proc(c: ^Provider_Chain($P, $T)) {
	base.dispose(&c.model_listener)
	base.dispose(&c.token_listener)
	if c.out == nil do return
	out := c.out
	c.out = nil
	base.promise_resolve(out, T{})
	base.promise_release(out)
	if c.current == nil do c.index = len(c.providers) // aborted by a provider that has not returned yet
}

@(private = "file")
provider_chain_next :: proc(c: ^Provider_Chain($P, $T)) {
	Chain :: Provider_Chain(P, T)
	for c.out != nil && c.index < len(c.providers) {
		provider := c.providers[c.index]
		c.index += 1
		if !slice.contains(ec.language_feature_registry_ordered(c.registry, c.model, allocator = context.temp_allocator), provider) do continue
		c.current = c.ask(c.data, provider, c.model, c.token)
		if c.current == nil do continue
		base.promise_then(c.current, c, proc(data: rawptr, value: T, err: base.Error) {
			c := cast(^Chain)data
			good := err == nil && c.is_good(value)
			if c.out == nil {
				if good && c.discard != nil do c.discard(value)
				provider_chain_free(c)
				return
			}
			if good {
				base.promise_follow(c.out, c.current)
				provider_chain_free(c)
				return
			}
			if err != nil do base.on_unexpected_external_error(err)
			base.promise_release(c.current)
			c.current = nil
			provider_chain_next(c)
		}, proc(data: rawptr) {
			c := cast(^Chain)data
			c.current = nil // it is going away
			provider_chain_abort(c)
			provider_chain_free(c)
		})
		return
	}
	provider_chain_abort(c)
	provider_chain_free(c)
}
