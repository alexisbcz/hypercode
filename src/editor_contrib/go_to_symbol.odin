// Ported from vscode/src/vs/editor/contrib/gotoSymbol/browser/goToSymbol.ts (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

Location_Kind :: enum u8 {
	Definition,
	Declaration,
	Implementation,
	Type_Definition,
	References,
}

@(private = "file")
should_include_location_link :: proc(source_scheme: string, uri: base.Uri) -> bool {
	// Always allow the location if the request comes from a document with the same scheme.
	if uri.scheme == source_scheme do return true
	// Otherwise filter out locations from internal schemes
	return !base.matches_some_scheme(uri, base.SCHEMAS_WALK_THROUGH_SNIPPET, base.SCHEMAS_VSCODE_CHAT_CODE_BLOCK, base.SCHEMAS_VSCODE_CHAT_CODE_COMPARE_BLOCK)
}

// Asks all providers.
@(private = "file")
Locations_Request :: struct {
	kind:       Location_Kind,
	compact:    bool,
	model:      ^ec.Text_Model, // nil once it is disposed
	on_dispose: base.Disposable,
	scheme:     string, // owned
	position:   ec.Position,
	token:      base.Cancellation_Token, // retained
	parts:      [][dynamic]ec.Location_Link, // by provider; owned uris
	pending:    int,
	out:        ^base.Promise([]ec.Location_Link),
}

@(private = "file")
Provider_Request :: struct {
	request: ^Locations_Request,
	index:   int,
	first:   bool, // the references with their declaration
	data:    ^ec.Reference_Provider,
}

@(private = "file")
destroy_links :: proc(links: []ec.Location_Link) {
	for l in links do base.uri_destroy(l.uri, lf_heap())
	delete(links, lf_heap())
}

@(private = "file")
request_settle :: proc(r: ^Locations_Request) {
	r.pending -= 1
	if r.pending > 0 do return
	count := 0
	for part in r.parts do count += len(part)
	links := make([dynamic]ec.Location_Link, 0, count, lf_heap())
	for part in r.parts {
		append(&links, ..part[:])
		delete(part)
	}
	base.promise_resolve(r.out, links[:])
	base.promise_release(r.out)
	base.dispose(&r.on_dispose)
	base.cancellation_token_release(r.token)
	delete(r.parts, lf_heap())
	lf_delete(r.scheme)
	free(r, lf_heap())
}

@(private = "file")
add_link :: proc(r: ^Locations_Request, part: ^[dynamic]ec.Location_Link, link: ec.Location_Link) {
	if !should_include_location_link(r.scheme, link.uri) do return
	copy := link
	copy.uri = base.uri_clone(link.uri, lf_heap())
	append(part, copy)
}

@(private = "file")
task_done :: proc(data: rawptr) {
	task := cast(^Provider_Request)data
	r := task.request
	free(task, lf_heap())
	request_settle(r)
}

@(private = "file")
listen_to_links :: proc(r: ^Locations_Request, index: int, p: ^base.Promise(ec.Definition)) {
	if p == nil do return
	r.pending += 1
	task := new(Provider_Request, lf_heap())
	task^ = {request = r, index = index}
	base.promise_then(p, task, proc(data: rawptr, links: ec.Definition, err: base.Error) {
		task := cast(^Provider_Request)data
		if err != nil do base.on_unexpected_external_error(err)
		else do for link in links do add_link(task.request, &task.request.parts[task.index], link)
		task_done(task)
	}, task_done)
	base.promise_release(p)
}

@(private = "file")
listen_to_references :: proc(task: ^Provider_Request) {
	r := task.request
	p := task.data.provide_references(task.data.data, r.model, r.position, {include_declaration = task.first}, r.token)
	if p == nil {
		task_done(task)
		return
	}
	base.promise_then(p, task, proc(data: rawptr, locations: []ec.Location, err: base.Error) {
		task := cast(^Provider_Request)data
		r := task.request
		part := &r.parts[task.index]
		if err != nil {
			base.on_unexpected_external_error(err)
			for l in part do base.uri_destroy(l.uri, lf_heap())
			clear(part)
		} else if task.first {
			for l in locations do add_link(r, part, {uri = l.uri, range = l.range})
			if r.compact && len(part) == 2 && r.model != nil {
				task.first = false
				listen_to_references(task)
				return
			}
		} else {
			without: [dynamic]ec.Location_Link
			without.allocator = lf_heap()
			for l in locations do add_link(r, &without, {uri = l.uri, range = l.range})
			// A single result without the declaration is all that is worth showing
			if len(without) == 1 do part^, without = without, part^
			destroy_links(without[:])
		}
		task_done(task)
	}, task_done)
	base.promise_release(p)
}

// Asks all providers of `kind`; those that fail are left out. The value belongs to the promise, the promise to the caller. `compact`
// only matters for references: two results of which one is the declaration become one.
get_locations_at_position :: proc(
	kind: Location_Kind,
	features: ^ec.Language_Features_Service,
	model: ^ec.Text_Model,
	position: ec.Position,
	recursive: bool,
	token: base.Cancellation_Token,
	compact := false,
) -> ^base.Promise([]ec.Location_Link) {
	r := new(Locations_Request, lf_heap())
	r.kind, r.compact, r.model, r.position = kind, compact, model, position
	r.scheme = lf_clone(model.uri.scheme)
	r.token = base.cancellation_token_retain(token)
	r.pending = 1
	r.out = base.promise_create([]ec.Location_Link, destroy_links)
	r.on_dispose = base.subscribe(&model.on_will_dispose, r, proc(data: rawptr, _: struct{}) {(cast(^Locations_Request)data).model = nil})
	out := base.promise_retain(r.out)
	prepare :: proc(r: ^Locations_Request, count: int) {
		r.parts = make([][dynamic]ec.Location_Link, count, lf_heap())
		for &part in r.parts do part.allocator = lf_heap()
	}
	temp := context.temp_allocator

	switch kind {
	case .Definition:
		providers := ec.language_feature_registry_ordered(&features.definition_provider, model, recursive, temp)
		prepare(r, len(providers))
		for p, i in providers do listen_to_links(r, i, p.provide_definition(p.data, model, position, token))
	case .Declaration:
		providers := ec.language_feature_registry_ordered(&features.declaration_provider, model, recursive, temp)
		prepare(r, len(providers))
		for p, i in providers do listen_to_links(r, i, p.provide_declaration(p.data, model, position, token))
	case .Implementation:
		providers := ec.language_feature_registry_ordered(&features.implementation_provider, model, recursive, temp)
		prepare(r, len(providers))
		for p, i in providers do listen_to_links(r, i, p.provide_implementation(p.data, model, position, token))
	case .Type_Definition:
		providers := ec.language_feature_registry_ordered(&features.type_definition_provider, model, recursive, temp)
		prepare(r, len(providers))
		for p, i in providers do listen_to_links(r, i, p.provide_type_definition(p.data, model, position, token))
	case .References:
		providers := ec.language_feature_registry_ordered(&features.reference_provider, model, recursive, temp)
		prepare(r, len(providers))
		for p, i in providers {
			r.pending += 1
			task := new(Provider_Request, lf_heap())
			task^ = {r, i, true, p}
			listen_to_references(task)
		}
	}
	request_settle(r)
	return out
}

get_definitions_at_position :: proc(f: ^ec.Language_Features_Service, model: ^ec.Text_Model, position: ec.Position, recursive: bool, token: base.Cancellation_Token) -> ^base.Promise([]ec.Location_Link) {
	return get_locations_at_position(.Definition, f, model, position, recursive, token)
}

get_declarations_at_position :: proc(f: ^ec.Language_Features_Service, model: ^ec.Text_Model, position: ec.Position, recursive: bool, token: base.Cancellation_Token) -> ^base.Promise([]ec.Location_Link) {
	return get_locations_at_position(.Declaration, f, model, position, recursive, token)
}

get_implementations_at_position :: proc(f: ^ec.Language_Features_Service, model: ^ec.Text_Model, position: ec.Position, recursive: bool, token: base.Cancellation_Token) -> ^base.Promise([]ec.Location_Link) {
	return get_locations_at_position(.Implementation, f, model, position, recursive, token)
}

get_type_definitions_at_position :: proc(f: ^ec.Language_Features_Service, model: ^ec.Text_Model, position: ec.Position, recursive: bool, token: base.Cancellation_Token) -> ^base.Promise([]ec.Location_Link) {
	return get_locations_at_position(.Type_Definition, f, model, position, recursive, token)
}

get_references_at_position :: proc(f: ^ec.Language_Features_Service, model: ^ec.Text_Model, position: ec.Position, compact, recursive: bool, token: base.Cancellation_Token) -> ^base.Promise([]ec.Location_Link) {
	return get_locations_at_position(.References, f, model, position, recursive, token, compact)
}

// -- API commands ----

@(private)
register_go_to_symbol_commands :: proc() {
	// Sorted and deduplicated
	run :: proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, kind: Location_Kind, recursive: bool) -> ^base.Promise(base.Js_Value) {
		return lf_command_map(get_locations_at_position(kind, lf_features(services), model, position, recursive, nil), proc(links: []ec.Location_Link) -> base.Js_Value {
			references := references_model_create(links, "")
			defer references_model_release(references)
			result := base.js_array_create()
			for r in references.references do append(&result.items, base.Js_Value(lf_js_location(r.link)))
			return result
		})
	}
	register :: proc(id: string, $kind: Location_Kind, $recursive: bool) {
		eb.register_model_and_position_command(id, proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, _: []base.Js_Value) -> ^base.Promise(base.Js_Value) {
			return run(services, model, position, kind, recursive)
		})
	}
	register("_executeDefinitionProvider", .Definition, false)
	register("_executeDefinitionProvider_recursive", .Definition, true)
	register("_executeTypeDefinitionProvider", .Type_Definition, false)
	register("_executeTypeDefinitionProvider_recursive", .Type_Definition, true)
	register("_executeDeclarationProvider", .Declaration, false)
	register("_executeDeclarationProvider_recursive", .Declaration, true)
	register("_executeReferenceProvider", .References, false)
	register("_executeReferenceProvider_recursive", .References, true)
	register("_executeImplementationProvider", .Implementation, false)
	register("_executeImplementationProvider_recursive", .Implementation, true)
}
