// Ported from vscode/src/vs/editor/contrib/codelens/browser/{codelens,codeLensCache}.ts (MIT)
package editor_contrib

import "core:math"
import "core:slice"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

Code_Lens_Item :: struct {
	symbol:   ec.Code_Lens, // owns its command; everything else is borrowed from the answer of the provider
	provider: ^ec.Code_Lens_Provider, // nil: from the cache, or no longer registered
	rank:     int, // of the provider
}

// Reference counted, instead of upstream's dispose: the answers of the providers live until the last reference goes away.
Code_Lens_Model :: struct {
	refs:   int,
	lenses: []^Code_Lens_Item,
	lists:  []^base.Promise(Maybe(ec.Code_Lens_List)),
}

code_lens_model_retain :: proc(m: ^Code_Lens_Model) -> ^Code_Lens_Model {
	m.refs += 1
	return m
}

code_lens_model_release :: proc(m: ^Code_Lens_Model) {
	if m == nil do return
	m.refs -= 1
	if m.refs > 0 do return
	for item in m.lenses {
		if command, ok := item.symbol.command.?; ok do ec.command_destroy(command, p2_heap())
		free(item, p2_heap())
	}
	delete(m.lenses, p2_heap())
	for list in m.lists {
		if answer, ok := list.value.?; ok do ec.result_dispose(answer.disposer)
		base.promise_release(list)
	}
	delete(m.lists, p2_heap())
	free(m, p2_heap())
}

// Copies the command.
code_lens_item_set_command :: proc(item: ^Code_Lens_Item, command: Maybe(ec.Command)) {
	old := item.symbol.command
	item.symbol.command = nil
	if new_command, ok := command.?; ok do item.symbol.command = ec.command_clone(new_command, p2_heap())
	if old_command, ok := old.?; ok do ec.command_destroy(old_command, p2_heap())
}

@(private = "file")
Request :: struct {
	features: ^ec.Language_Features_Service,
	answers:  []Answer, // one per provider, best first
	pending:  int,
	cts:      ^base.Cancellation_Token_Source,
	out:      ^base.Promise(^Code_Lens_Model),
}

@(private = "file")
Answer :: struct {
	request:  ^Request,
	provider: ^ec.Code_Lens_Provider,
	promise:  ^base.Promise(Maybe(ec.Code_Lens_List)), // retained; nil without an answer
}

// The caller releases the promise; a model that is kept has to be retained.
get_code_lens_model :: proc(registry: ^ec.Language_Feature_Registry(ec.Code_Lens_Provider), model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise(^Code_Lens_Model) {
	r := p2_new(Request)
	r.out = base.promise_create(^Code_Lens_Model, code_lens_model_release)
	r.cts = base.cancellation_token_source_create(token)
	out := base.promise_retain(r.out)
	providers := ec.language_feature_registry_ordered(registry, model, allocator = context.temp_allocator)
	r.answers = make([]Answer, len(providers), p2_heap())
	r.pending = 1
	for provider, i in providers {
		a := &r.answers[i]
		a.request, a.provider = r, provider
		a.promise = provider.provide_code_lenses(provider.data, model, base.cancellation_token_source_token(r.cts))
		if a.promise == nil do continue
		r.pending += 1
		no_answer :: proc(a: ^Answer) {
			base.promise_release(a.promise)
			a.promise = nil
			finish_one(a.request)
		}
		base.promise_then(a.promise, a, proc(data: rawptr, list: Maybe(ec.Code_Lens_List), err: base.Error) {
			self := cast(^Answer)data
			if err != nil && !base.is_cancellation_error(err) do base.on_unexpected_external_error(err)
			if err != nil || list == nil do no_answer(self)
			else do finish_one(self.request)
		}, proc(data: rawptr) {no_answer(cast(^Answer)data)})
	}
	finish_one(r)
	return out
}

@(private = "file")
finish_one :: proc(r: ^Request) {
	r.pending -= 1
	if r.pending > 0 do return
	lists := make([dynamic]^base.Promise(Maybe(ec.Code_Lens_List)), p2_heap())
	items := make([dynamic]^Code_Lens_Item, p2_heap())
	cancelled := base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(r.cts))
	for a, rank in r.answers {
		if a.promise == nil do continue
		append(&lists, a.promise)
		if cancelled do continue
		list := a.promise.value.? or_else {}
		for symbol in list.lenses {
			item := p2_new(Code_Lens_Item)
			item.symbol, item.provider, item.rank = symbol, a.provider, rank
			if command, ok := symbol.command.?; ok do item.symbol.command = ec.command_clone(command, p2_heap())
			append(&items, item)
		}
	}
	// By line, provider and column
	slice.stable_sort_by(items[:], proc(a, b: ^Code_Lens_Item) -> bool {
		if a.symbol.range.start_line_number != b.symbol.range.start_line_number do return a.symbol.range.start_line_number < b.symbol.range.start_line_number
		if a.rank != b.rank do return a.rank < b.rank
		return a.symbol.range.start_column < b.symbol.range.start_column
	})
	m := p2_new(Code_Lens_Model)
	m.refs = 1
	shrink(&lists)
	shrink(&items)
	m.lists, m.lenses = lists[:], items[:]
	base.promise_resolve(r.out, m)
	base.promise_release(r.out)
	base.cancellation_token_source_destroy(r.cts)
	delete(r.answers, p2_heap())
	p2_free_later(r)
}

// ---- cache ----

// Remembers where the lenses of the last documents were, so that the text does not jump when they are opened again. Lives with the
// services: one is made for the first editor.
Code_Lens_Cache :: struct {
	storage:  ^platform.Storage_Service,
	items:    base.Lru_Cache(string, Code_Lens_Cache_Item), // by uri; owns the keys
	listener: base.Disposable,
}

Code_Lens_Cache_Item :: struct {
	line_count: int,
	model:      ^Code_Lens_Model, // retained
}

@(private = "file")
CACHE_KEY :: "codelens/cache2"

code_lens_cache_get_service :: proc(services: ^platform.Services) -> ^Code_Lens_Cache {
	if c := platform.services_get(services, Code_Lens_Cache); c != nil do return c
	c := p2_new(Code_Lens_Cache)
	c.storage = services.storage
	base.lru_cache_init(&c.items, 20, 0.75, p2_heap())
	c.items.on_drop = proc(_: rawptr, key: string, item: Code_Lens_Cache_Item) {
		p2_delete(key)
		code_lens_model_release(item.model)
	}
	if c.storage != nil {
		load_cache(c)
		c.listener = base.subscribe(&c.storage.on_will_save_state, c, proc(data: rawptr, reason: platform.Will_Save_State_Reason) {
			if reason == .Shutdown do save_cache(cast(^Code_Lens_Cache)data)
		})
	}
	platform.services_set(services, c)
	return c
}

// Call when the editors are gone, before the services are destroyed. Safe to call when no editor was made.
code_lens_cache_destroy :: proc(services: ^platform.Services) {
	c := platform.services_get(services, Code_Lens_Cache)
	if c == nil do return
	platform.services_set(services, (^Code_Lens_Cache)(nil))
	if c.storage != nil do save_cache(c)
	base.dispose(&c.listener)
	base.lru_cache_destroy(&c.items)
	p2_free_later(c)
}

// Keeps a copy without the ids of the commands, but with their labels.
code_lens_cache_put :: proc(c: ^Code_Lens_Cache, model: ^ec.Text_Model, data: ^Code_Lens_Model) {
	copy_ := p2_new(Code_Lens_Model)
	copy_.refs = 1
	copy_.lenses = make([]^Code_Lens_Item, len(data.lenses), p2_heap())
	for item, i in data.lenses {
		copied := p2_new(Code_Lens_Item)
		copied.symbol.range = item.symbol.range
		if command, ok := item.symbol.command.?; ok do copied.symbol.command = ec.command_clone({title = command.title}, p2_heap())
		copy_.lenses[i] = copied
	}
	base.lru_cache_set(&c.items, base.uri_to_string(model.uri, allocator = p2_heap()), Code_Lens_Cache_Item{ec.text_model_get_line_count(model), copy_})
}

// Borrowed; nil if there is none for this number of lines.
code_lens_cache_get :: proc(c: ^Code_Lens_Cache, model: ^ec.Text_Model) -> ^Code_Lens_Model {
	item, ok := base.lru_cache_get(&c.items, base.uri_to_string(model.uri, allocator = context.temp_allocator))
	return item.model if ok && item.line_count == ec.text_model_get_line_count(model) else nil
}

code_lens_cache_remove :: proc(c: ^Code_Lens_Cache, model: ^ec.Text_Model) {
	key, item, ok := base.lru_cache_remove(&c.items, base.uri_to_string(model.uri, allocator = context.temp_allocator))
	if !ok do return
	p2_delete(key)
	code_lens_model_release(item.model)
}

@(private = "file")
save_cache :: proc(c: ^Code_Lens_Cache) {
	data := base.js_object_create(context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for uri, item in base.lru_cache_next(&c.items, &cursor) {
		lines := base.js_array_create(context.temp_allocator)
		last := 0
		for lens in item.model.lenses do if lens.symbol.range.start_line_number != last {
			last = lens.symbol.range.start_line_number
			append(&lines.items, f64(last))
		}
		element := base.js_object_create(context.temp_allocator)
		base.js_object_set(element, "lineCount", f64(item.line_count))
		base.js_object_set(element, "lines", lines)
		base.js_object_set(data, uri, element)
	}
	platform.storage_service_store(c.storage, CACHE_KEY, data, .Workspace, .Machine)
}

@(private = "file")
load_cache :: proc(c: ^Code_Lens_Cache) {
	data, ok := platform.storage_service_get_object(c.storage, CACHE_KEY, .Workspace, context.temp_allocator).(^base.Js_Object)
	if !ok do return
	is_line :: proc(n: f64) -> bool {return n >= 1 && n <= f64(max(i32)) && math.trunc(n) == n}
	cursor: base.Js_Map_Cursor
	for uri, value in base.js_map_next(&data.props, &cursor) {
		element, is_object := value.(^base.Js_Object)
		if !is_object do continue
		line_count, has_count := base.js_object_get(element, "lineCount").(f64)
		lines, has_lines := base.js_object_get(element, "lines").(^base.Js_Array)
		if !has_count || !has_lines || !is_line(line_count) do continue
		items := make([dynamic]^Code_Lens_Item, p2_heap())
		for entry in lines.items {
			line, is_number := entry.(f64)
			if !is_number || !is_line(line) do continue
			item := p2_new(Code_Lens_Item)
			item.symbol.range = {int(line), 1, int(line), 11}
			append(&items, item)
		}
		shrink(&items)
		m := p2_new(Code_Lens_Model)
		m.refs, m.lenses = 1, items[:]
		base.lru_cache_set(&c.items, p2_clone(uri), Code_Lens_Cache_Item{int(line_count), m})
	}
}

// ---- command ----

@(private = "file")
Execute :: struct {
	out:     ^base.Promise(base.Js_Value),
	lenses:  ^base.Promise(^Code_Lens_Model),
	model:   ^ec.Text_Model, // nil once it is disposed
	gone:    base.Disposable,
	count:   Maybe(int), // how many to resolve; nil: none, but give back all
	results: [dynamic]Execute_Item,
	pending: int,
}

@(private = "file")
Execute_Item :: struct {
	item:    ^Code_Lens_Item,
	promise: ^base.Promise(Maybe(ec.Code_Lens)), // nil: not resolved
}

@(private = "file")
execute_done :: proc(e: ^Execute) {
	e.pending -= 1
	if e.pending > 0 do return
	allocator := platform.command_result_allocator()
	result := base.js_array_create(allocator)
	for entry in e.results {
		symbol := entry.item.symbol
		if entry.promise != nil {
			if entry.promise.error != nil {
				base.promise_reject(e.out, base.error_create(base.get_error_message(entry.promise.error)))
				break
			}
			if resolved, ok := entry.promise.value.?; ok do symbol = resolved
		}
		o := base.js_object_create(allocator)
		base.js_object_set(o, "range", p2_range_to_js(symbol.range, allocator))
		if symbol.id != "" do base.js_object_set(o, "id", base.js_string(symbol.id, allocator))
		if command, ok := symbol.command.?; ok do base.js_object_set(o, "command", p2_command_to_js(command, allocator))
		append(&result.items, o)
	}
	if base.promise_is_settled(e.out) do base.js_value_destroy(result, allocator)
	else do base.promise_resolve(e.out, result)
	execute_destroy(e)
}

@(private = "file")
execute_destroy :: proc(e: ^Execute) {
	base.dispose(&e.gone)
	for entry in e.results do if entry.promise != nil do base.promise_release(entry.promise)
	delete(e.results)
	base.promise_release(e.out)
	base.promise_release(e.lenses)
	p2_free_later(e)
}

@(private)
register_execute_code_lens_provider :: proc() {
	// Arguments: resource, how many lenses to resolve?
	_ = platform.commands_registry_register_command("_executeCodeLensProvider", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		illegal :: proc() -> ^base.Promise(base.Js_Value) {return base.promise_rejected(base.Js_Value, base.error_create("Illegal argument"))}
		features, models := p2_features(services), platform.services_get(services, ec.Model_Service)
		if len(args) < 1 || features == nil || models == nil do return illegal()
		uri, is_uri := p2_uri_from_arg(args[0])
		if !is_uri do return illegal()
		model := ec.model_service_get_model(models, uri)
		if model == nil do return illegal()

		e := p2_new(Execute)
		e.results.allocator = p2_heap()
		if count, ok := platform.command_arg_js(args, 1).(f64); ok do e.count = int(count)
		e.model = model
		e.gone = base.subscribe(&model.on_will_dispose, e, proc(data: rawptr, _: struct{}) {(^Execute)(data).model = nil})
		e.out = platform.command_result_create()
		out := base.promise_retain(e.out)
		e.lenses = get_code_lens_model(&features.code_lens_provider, model, nil)
		base.promise_then(e.lenses, e, proc(data: rawptr, lenses: ^Code_Lens_Model, err: base.Error) {
			self := cast(^Execute)data
			if err != nil {
				base.promise_reject(self.out, err)
				execute_destroy(self)
				return
			}
			self.pending = 1
			for item in lenses.lenses {
				count, has_count := self.count.?
				if !has_count || item.symbol.command != nil {
					append(&self.results, Execute_Item{item, nil})
					continue
				}
				self.count = count - 1
				if count <= 0 || item.provider == nil || item.provider.resolve_code_lens == nil || self.model == nil do continue
				promise := item.provider.resolve_code_lens(item.provider.data, self.model, &item.symbol, nil)
				append(&self.results, Execute_Item{item, promise})
				if promise == nil do continue
				self.pending += 1
				base.promise_finally(promise, self, proc(data: rawptr) {execute_done(cast(^Execute)data)}, proc(data: rawptr) {execute_done(cast(^Execute)data)})
			}
			execute_done(self)
		}, proc(data: rawptr) {execute_destroy(cast(^Execute)data)})
		return out
	})
}
