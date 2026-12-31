// Ported from vscode/src/vs/editor/contrib/documentSymbols/browser/outlineModel.ts (MIT)
//
// The symbols of a document as a tree. A model is reference counted and owns everything in it: retain it to keep it longer than
// the promise that delivered it.
package editor_contrib

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:time"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

Outline_Element_Kind :: enum u8 {
	Model,
	Group,
	Element,
}

// `TreeElement`: the start of an Outline_Model, Outline_Group or Outline_Element; cast by `kind`.
Outline_Tree_Element :: struct {
	kind:     Outline_Element_Kind,
	id:       string,
	parent:   ^Outline_Tree_Element,
	children: base.Js_Map(string, ^Outline_Tree_Element), // by id
}

Outline_Element_Marker :: struct {
	count:   int,
	top_sev: platform.Marker_Severity,
}

Outline_Element :: struct {
	using tree: Outline_Tree_Element,
	marker:     Maybe(Outline_Element_Marker),
	symbol:     ^ec.Document_Symbol,
}

Outline_Group :: struct {
	using tree: Outline_Tree_Element,
	label:      string,
	order:      int,
}

Outline_Model :: struct {
	using tree: Outline_Tree_Element,
	uri:        base.Uri,
	groups:     base.Js_Map(string, ^Outline_Tree_Element),
	// The rest is private.
	merged:     ^Outline_Model, // whose groups are used; retained
	arena:      virtual.Arena,
	refs:       int,
}

Outline_Marker :: struct {
	using range: ec.Range,
	severity:    platform.Marker_Severity,
}

// ---------------------------------------------------------------------------------------------------------------------
// Elements

outline_tree_element_remove :: proc(e: ^Outline_Tree_Element) {
	if e.parent != nil do base.js_map_delete(&e.parent.children, e.id)
}

@(private = "file")
find_id :: proc(name: string, range: Maybe(ec.Range), container: ^Outline_Tree_Element, allocator := context.allocator) -> string {
	// complex id-computation which contains the origin/extension,
	// the parent path, and some dedupe logic when names collide
	candidate_id := strings.concatenate({container.id, "/", name}, context.temp_allocator)
	if r, ok := range.?; ok && base.js_map_has(&container.children, candidate_id) {
		candidate_id = fmt.tprintf("%s/%s_%d_%d", container.id, name, r.start_line_number, r.start_column)
	}
	id := candidate_id
	for i := 0; base.js_map_has(&container.children, id); i += 1 do id = fmt.tprintf("%s_%d", candidate_id, i)
	return strings.clone(id, allocator)
}

outline_tree_element_get_by_id :: proc(id: string, element: ^Outline_Tree_Element) -> ^Outline_Tree_Element {
	if id == "" do return nil
	n := base.common_prefix_length(id, element.id)
	if n == len(id) do return element
	if n < len(element.id) do return nil
	cursor: base.Js_Map_Cursor
	for _, child in base.js_map_next(&element.children, &cursor) {
		if candidate := outline_tree_element_get_by_id(id, child); candidate != nil do return candidate
	}
	return nil
}

outline_tree_element_size :: proc(element: ^Outline_Tree_Element) -> int {
	result := 1
	cursor: base.Js_Map_Cursor
	for _, child in base.js_map_next(&element.children, &cursor) do result += outline_tree_element_size(child)
	return result
}

outline_tree_element_is_empty :: proc(element: ^Outline_Tree_Element) -> bool {return base.js_map_len(&element.children) == 0}

outline_group_get_item_enclosing_position :: proc(g: ^Outline_Group, position: ec.Position) -> ^Outline_Element {
	return item_enclosing_position(position, &g.children)
}

@(private = "file")
item_enclosing_position :: proc(position: ec.Position, children: ^base.Js_Map(string, ^Outline_Tree_Element)) -> ^Outline_Element {
	cursor: base.Js_Map_Cursor
	for _, child in base.js_map_next(children, &cursor) {
		item := cast(^Outline_Element)child
		if !ec.range_contains_position(item.symbol.range, position) do continue
		if inner := item_enclosing_position(position, &item.children); inner != nil do return inner
		return item
	}
	return nil
}

// `markers` is sorted by start; the ones that belong to elements are removed.
outline_group_update_marker :: proc(g: ^Outline_Group, markers: ^[dynamic]Outline_Marker) {
	cursor: base.Js_Map_Cursor
	for _, child in base.js_map_next(&g.children, &cursor) do update_marker(markers, cast(^Outline_Element)child)
}

@(private = "file")
update_marker :: proc(markers: ^[dynamic]Outline_Marker, item: ^Outline_Element) {
	item.marker = nil

	// find the proper start index to check for item/marker overlap.
	start := base.binary_search(markers[:], Outline_Marker{range = item.symbol.range}, base.Comparator(Outline_Marker){compare = proc(_: rawptr, a, b: Outline_Marker) -> int {
		return ec.range_compare_ranges_using_starts(a.range, b.range)
	}})
	if start < 0 {
		start = ~start
		if start > 0 && ec.range_are_intersecting(markers[start - 1].range, item.symbol.range) do start -= 1
	}

	first := start
	top_sev: platform.Marker_Severity
	for ; start < len(markers) && ec.range_are_intersecting(item.symbol.range, markers[start].range); start += 1 {
		// markers intersecting with this outline element are stored in a 'private' array.
		if markers[start].severity > top_sev do top_sev = markers[start].severity
	}
	count := start - first
	mine := make([dynamic]Outline_Marker, 0, count, context.temp_allocator)
	append(&mine, ..markers[first:start])

	// Remove them from the shared array, they are one contiguous run
	if count > 0 do remove_range(markers, first, start)

	// Recurse into children and let them match markers that have matched
	// this outline element. This might remove markers from this element and
	// therefore we remember that we have had markers. That allows us to render
	// the dot, saying 'this element has children with markers'
	cursor: base.Js_Map_Cursor
	for _, child in base.js_map_next(&item.children, &cursor) do update_marker(&mine, cast(^Outline_Element)child)

	if count > 0 do item.marker = Outline_Element_Marker{len(mine), top_sev}
}

// ---------------------------------------------------------------------------------------------------------------------
// The model

@(private = "file")
model_new :: proc(uri: base.Uri) -> ^Outline_Model {
	m := new(Outline_Model, lf_heap())
	m.refs = 1
	m.kind = .Model
	m.id = "root"
	allocator := virtual.arena_allocator(&m.arena)
	m.uri = base.uri_clone(uri, allocator)
	base.js_map_init(&m.children, allocator)
	base.js_map_init(&m.groups, allocator)
	return m
}

outline_model_retain :: proc(m: ^Outline_Model) -> ^Outline_Model {
	if m != nil do m.refs += 1
	return m
}

outline_model_release :: proc(m: ^Outline_Model) {
	if m == nil do return
	m.refs -= 1
	if m.refs > 0 do return
	outline_model_release(m.merged)
	virtual.arena_destroy(&m.arena)
	free(m, lf_heap())
}

@(private = "file")
Creation :: struct {
	registry:   ^ec.Language_Feature_Registry(ec.Document_Symbol_Provider),
	text_model: ^ec.Text_Model, // nil once it is disposed
	uri:        base.Uri,
	token:      base.Cancellation_Token, // retained
	out:        ^base.Promise(^Outline_Model),
	on_dispose: base.Disposable,

	// One attempt
	cts:        ^base.Cancellation_Token_Source,
	providers:  []^ec.Document_Symbol_Provider,
	result:     ^Outline_Model,
	pending:    int,
	listener:   base.Disposable,
}

@(private = "file")
Provider_Task :: struct {
	creation: ^Creation,
	group:    ^Outline_Group,
}

// Asks every provider of the document. The caller owns the promise.
outline_model_create :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Document_Symbol_Provider),
	text_model: ^ec.Text_Model,
	token: base.Cancellation_Token,
) -> ^base.Promise(^Outline_Model) {
	c := new(Creation, lf_heap())
	c.registry = registry
	c.text_model = text_model
	c.uri = base.uri_clone(text_model.uri, lf_heap())
	c.token = base.cancellation_token_retain(token)
	c.out = base.promise_create(^Outline_Model, outline_model_release)
	c.on_dispose = base.subscribe(&text_model.on_will_dispose, c, proc(data: rawptr, _: struct{}) {
		c := cast(^Creation)data
		c.text_model = nil
		if c.cts != nil do base.cancellation_token_source_cancel(c.cts)
	})
	out := base.promise_retain(c.out)
	creation_start(c)
	return out
}

@(private = "file")
creation_start :: proc(c: ^Creation) {
	c.cts = base.cancellation_token_source_create(c.token)
	c.result = model_new(c.uri)
	c.providers = ec.language_feature_registry_ordered(c.registry, c.text_model, false, lf_heap())
	c.pending = 1 // this procedure
	allocator := virtual.arena_allocator(&c.result.arena)
	c.listener = base.subscribe(&c.registry.on_did_change, c, proc(data: rawptr, _: int) {
		c := cast(^Creation)data
		if c.text_model == nil do return
		providers := ec.language_feature_registry_ordered(c.registry, c.text_model, false, context.temp_allocator)
		if !slice.equal(providers, c.providers) do base.cancellation_token_source_cancel(c.cts)
	})
	for provider, index in c.providers {
		if c.text_model == nil do break
		group := new(Outline_Group, allocator)
		group.kind = .Group
		group.id = find_id(fmt.tprintf("provider_%d", index), nil, c.result, allocator)
		group.parent = c.result
		group.label = strings.clone(provider.display_name if provider.display_name != "" else "Unknown Outline Provider", allocator)
		group.order = index
		base.js_map_init(&group.children, allocator)

		promise := provider.provide_document_symbols(provider.data, c.text_model, base.cancellation_token_source_token(c.cts))
		if promise == nil do continue
		c.pending += 1
		task := new(Provider_Task, lf_heap())
		task^ = {c, group}
		base.promise_then(promise, task, proc(data: rawptr, symbols: []ec.Document_Symbol, err: base.Error) {
			task := cast(^Provider_Task)data
			c := task.creation
			if err != nil {
				base.on_unexpected_external_error(err)
			} else if !base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(c.cts)) {
				// a reply can arrive after cancellation, nobody uses its tree
				allocator := virtual.arena_allocator(&c.result.arena)
				copies := clone_symbols(symbols, allocator)
				for &info in copies do make_outline_element(&info, task.group, allocator)
			}
			// The order of the groups is that of the answers, like upstream
			if !outline_tree_element_is_empty(task.group) do base.js_map_set(&c.result.groups, task.group.id, task.group)
			provider_done(task)
		}, proc(data: rawptr) {provider_done(cast(^Provider_Task)data)})
		base.promise_release(promise)
	}
	creation_settle(c)
}

@(private = "file")
provider_done :: proc(task: ^Provider_Task) {
	c := task.creation
	free(task, lf_heap())
	creation_settle(c)
}

@(private = "file")
creation_settle :: proc(c: ^Creation) {
	c.pending -= 1
	if c.pending > 0 do return
	again := base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(c.cts)) &&
	         !base.cancellation_token_is_cancellation_requested(c.token) && c.text_model != nil
	base.dispose(&c.listener)
	base.cancellation_token_source_destroy(c.cts)
	c.cts = nil
	delete(c.providers, lf_heap())
	result := c.result
	c.result = nil
	if again {
		outline_model_release(result)
		creation_start(c)
		return
	}
	compact(result)
	base.promise_resolve(c.out, result)
	base.dispose(&c.on_dispose)
	base.promise_release(c.out)
	base.cancellation_token_release(c.token)
	base.uri_destroy(c.uri, lf_heap())
	free(c, lf_heap())
}

@(private = "file")
clone_symbols :: proc(symbols: []ec.Document_Symbol, allocator := context.allocator) -> []ec.Document_Symbol {
	out := make([]ec.Document_Symbol, len(symbols), allocator)
	for s, i in symbols {
		out[i] = s
		out[i].name = strings.clone(s.name, allocator)
		out[i].detail = strings.clone(s.detail, allocator)
		out[i].container_name = strings.clone(s.container_name, allocator)
		out[i].children = clone_symbols(s.children, allocator)
	}
	return out
}

@(private = "file")
make_outline_element :: proc(info: ^ec.Document_Symbol, container: ^Outline_Tree_Element, allocator := context.allocator) {
	e := new(Outline_Element, allocator)
	e.kind = .Element
	e.id = find_id(info.name, info.range, container, allocator)
	e.parent = container
	e.symbol = info
	base.js_map_init(&e.children, allocator)
	for &child in info.children do make_outline_element(&child, e, allocator)
	base.js_map_set(&container.children, e.id, e)
}

// The model that an element is in.
outline_model_get :: proc(element: ^Outline_Tree_Element) -> ^Outline_Model {
	for e := element; e != nil; e = e.parent do if e.kind == .Model do return cast(^Outline_Model)e
	return nil
}

@(private = "file")
compact :: proc(m: ^Outline_Model) {
	// Empty groups were never added
	cursor: base.Js_Map_Cursor
	if base.js_map_len(&m.groups) != 1 {
		for id, group in base.js_map_next(&m.groups, &cursor) do base.js_map_set(&m.children, id, group)
		return
	}
	// adopt all elements of the first group
	_, group, _ := base.js_map_next(&m.groups, &cursor)
	children: base.Js_Map_Cursor
	for _, child in base.js_map_next(&group.children, &children) {
		child.parent = m
		base.js_map_set(&m.children, child.id, child)
	}
}

// Takes over the content of `other`, which is kept alive.
outline_model_merge :: proc(m, other: ^Outline_Model) -> bool {
	if m == other do return true
	if lf_uri_key(m.uri) != lf_uri_key(other.uri) do return false
	if base.js_map_len(&m.groups) != base.js_map_len(&other.groups) do return false
	allocator := virtual.arena_allocator(&m.arena)
	copy_map :: proc(into, from: ^base.Js_Map(string, ^Outline_Tree_Element), allocator := context.allocator) {
		into^ = {}
		base.js_map_init(into, allocator)
		cursor: base.Js_Map_Cursor
		for id, e in base.js_map_next(from, &cursor) do base.js_map_set(into, id, e)
	}
	copy_map(&m.groups, &other.groups, allocator)
	copy_map(&m.children, &other.children, allocator)
	old := m.merged
	m.merged = outline_model_retain(other)
	outline_model_release(old)
	return true
}

// `ctx`: an element whose provider is preferred.
outline_model_get_item_enclosing_position :: proc(m: ^Outline_Model, position: ec.Position, ctx: ^Outline_Element = nil) -> ^Outline_Element {
	preferred: ^Outline_Tree_Element
	if ctx != nil do for e := ctx.parent; e != nil && preferred == nil; e = e.parent do if e.kind == .Group do preferred = e
	result: ^Outline_Element
	cursor: base.Js_Map_Cursor
	for _, group in base.js_map_next(&m.groups, &cursor) {
		result = outline_group_get_item_enclosing_position(cast(^Outline_Group)group, position)
		if result != nil && (preferred == nil || preferred == group) do break
	}
	return result
}

outline_model_get_item_by_id :: proc(m: ^Outline_Model, id: string) -> ^Outline_Tree_Element {
	return outline_tree_element_get_by_id(id, m)
}

// Sorts `markers`.
outline_model_update_marker :: proc(m: ^Outline_Model, markers: []Outline_Marker) {
	// sort markers by start range so that we can use
	// outline element starts for quicker look up
	slice.stable_sort_by(markers, proc(a, b: Outline_Marker) -> bool {return ec.range_compare_ranges_using_starts(a.range, b.range) < 0})
	cursor: base.Js_Map_Cursor
	for _, group in base.js_map_next(&m.groups, &cursor) {
		rest := make([dynamic]Outline_Marker, 0, len(markers), context.temp_allocator)
		append(&rest, ..markers)
		outline_group_update_marker(cast(^Outline_Group)group, &rest)
	}
}

// The slice belongs to the caller, the symbols to the model.
outline_model_get_top_level_symbols :: proc(m: ^Outline_Model, allocator := context.allocator) -> []ec.Document_Symbol {
	roots := make([dynamic]ec.Document_Symbol, allocator)
	cursor: base.Js_Map_Cursor
	for _, child in base.js_map_next(&m.children, &cursor) {
		if child.kind == .Element {
			append(&roots, (cast(^Outline_Element)child).symbol^)
			continue
		}
		inner: base.Js_Map_Cursor
		for _, e in base.js_map_next(&child.children, &inner) do append(&roots, (cast(^Outline_Element)e).symbol^)
	}
	slice.stable_sort_by(roots[:], proc(a, b: ec.Document_Symbol) -> bool {return ec.range_compare_ranges_using_starts(a.range, b.range) < 0})
	return roots[:]
}

// Every symbol without its children, sorted by position. The slice belongs to the caller, the strings to the model.
outline_model_as_list_of_document_symbols :: proc(m: ^Outline_Model, allocator := context.allocator) -> []ec.Document_Symbol {
	flatten :: proc(bucket: ^[dynamic]ec.Document_Symbol, entries: []ec.Document_Symbol, override_container_label: string) {
		for entry in entries {
			flat := entry
			if flat.container_name == "" do flat.container_name = override_container_label
			flat.children = nil // we flatten it...
			append(bucket, flat)
			flatten(bucket, entry.children, entry.name)
		}
	}
	bucket := make([dynamic]ec.Document_Symbol, allocator)
	flatten(&bucket, outline_model_get_top_level_symbols(m, context.temp_allocator), "")
	slice.stable_sort_by(bucket[:], proc(a, b: ec.Document_Symbol) -> bool {
		c := ec.position_compare(ec.range_get_start_position(a.range), ec.range_get_start_position(b.range))
		if c == 0 do c = ec.position_compare(ec.range_get_end_position(b.range), ec.range_get_end_position(a.range))
		return c < 0
	})
	return bucket[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// The service

Outline_Model_Service :: struct {
	services:             ^platform.Services,
	features:             ^ec.Language_Features_Service,
	debounce_information: ^ec.Feature_Debounce_Information,
	cache:                base.Lru_Cache(string, ^Outline_Cache_Entry), // by the id of the text model
	on_model_removed:     base.Disposable,
}

@(private)
Outline_Cache_Entry :: struct {
	service:       ^Outline_Model_Service, // nil once it is gone
	key:           string, // owned
	text_model:    ^ec.Text_Model, // nil once it is removed
	version_id:    int,
	providers:     []^ec.Document_Symbol_Provider,
	promise_count: int,
	source:        ^base.Cancellation_Token_Source,
	promise:       ^base.Promise(^Outline_Model),
	model:         ^Outline_Model, // retained; nil while it is computed
	start:         time.Tick,
	refs:          int,
}

@(private = "file")
entry_release :: proc(e: ^Outline_Cache_Entry) {
	e.refs -= 1
	if e.refs > 0 do return
	base.cancellation_token_source_destroy(e.source)
	base.promise_release(e.promise)
	outline_model_release(e.model)
	delete(e.providers, lf_heap())
	lf_delete(e.key)
	free(e, lf_heap())
}

// Created with the first call; needs the services of editor_common.
outline_model_service_get :: proc(services: ^platform.Services) -> ^Outline_Model_Service {
	if s := platform.services_get(services, Outline_Model_Service); s != nil do return s
	s := new(Outline_Model_Service, lf_heap())
	s.services = services
	s.features = lf_features(services)
	base.lru_cache_init(&s.cache, 15, 0.7, lf_heap())
	s.cache.on_drop = proc(_: rawptr, _: string, e: ^Outline_Cache_Entry) {entry_release(e)}
	if debounces := platform.services_get(services, ec.Language_Feature_Debounce_Service); debounces != nil {
		s.debounce_information = ec.language_feature_debounce_service_for(debounces, &s.features.document_symbol_provider, "DocumentSymbols", min = 350)
	}
	// don't cache outline models longer than their text model
	if models := platform.services_get(services, ec.Model_Service); models != nil {
		s.on_model_removed = base.subscribe(&models.on_model_removed, s, proc(data: rawptr, model: ^ec.Text_Model) {
			s := cast(^Outline_Model_Service)data
			if _, e, ok := base.lru_cache_remove(&s.cache, model.id); ok {
				e.text_model = nil
				entry_release(e)
			}
		})
	}
	platform.services_set(services, s)
	return s
}

outline_model_service_destroy :: proc(services: ^platform.Services) {
	s := platform.services_get(services, Outline_Model_Service)
	if s == nil do return
	platform.services_set(services, (^Outline_Model_Service)(nil))
	base.dispose(&s.on_model_removed)
	cursor: base.Js_Map_Cursor
	for _, e in base.lru_cache_next(&s.cache, &cursor) do e.service = nil
	base.lru_cache_destroy(&s.cache)
	free(s, lf_heap())
}

// The caller owns the promise. The model is the same for every caller until the document changes.
outline_model_service_get_or_create :: proc(s: ^Outline_Model_Service, text_model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise(^Outline_Model) {
	registry := &s.features.document_symbol_provider
	providers := ec.language_feature_registry_ordered(registry, text_model, false, lf_heap())
	version_id := ec.text_model_get_version_id(text_model)

	e := base.lru_cache_get(&s.cache, text_model.id) or_else nil
	if e == nil || e.version_id != version_id || !slice.equal(e.providers, providers) {
		e = new(Outline_Cache_Entry, lf_heap())
		e.service = s
		e.key = lf_clone(text_model.id)
		e.text_model = text_model
		e.version_id = version_id
		e.providers = providers
		e.source = base.cancellation_token_source_create()
		e.start = time.tick_now()
		e.promise = outline_model_create(registry, text_model, base.cancellation_token_source_token(e.source))
		e.refs = 2 // the cache and the listener
		base.lru_cache_set(&s.cache, e.key, e)

		base.promise_then(e.promise, e, proc(data: rawptr, model: ^Outline_Model, err: base.Error) {
			e := cast(^Outline_Cache_Entry)data
			if err != nil {
				delete_cache_entry(e)
			} else {
				e.model = outline_model_retain(model)
				if e.service != nil && e.text_model != nil && e.service.debounce_information != nil && is_cached(e) {
					elapsed := time.duration_milliseconds(time.tick_since(e.start))
					ec.feature_debounce_information_update(e.service.debounce_information, e.text_model, elapsed)
				}
			}
			entry_release(e)
		}, proc(data: rawptr) {entry_release(cast(^Outline_Cache_Entry)data)})
	} else {
		delete(providers, lf_heap())
	}

	// resolved -> return data
	if e.model != nil do return base.promise_retain(e.promise)

	// increase usage counter
	e.promise_count += 1
	Waiter :: struct {
		entry:    ^Outline_Cache_Entry,
		listener: base.Disposable,
	}
	w := new(Waiter, lf_heap())
	w.entry = e
	e.refs += 1
	w.listener = base.cancellation_token_on_cancellation_requested(token, e, proc(data: rawptr, _: struct{}) {
		// last -> cancel provider request, remove cached promise
		e := cast(^Outline_Cache_Entry)data
		e.promise_count -= 1
		if e.promise_count != 0 do return
		e.refs += 1
		base.cancellation_token_source_cancel(e.source)
		delete_cache_entry(e)
		entry_release(e)
	})
	done :: proc(data: rawptr) {
		w := cast(^Waiter)data
		base.dispose(&w.listener)
		entry_release(w.entry)
		free(w, lf_heap())
	}
	result := base.promise_retain(e.promise)
	base.promise_finally(e.promise, w, done, done)
	return result
}

@(private = "file")
is_cached :: proc(e: ^Outline_Cache_Entry) -> bool {
	return e.service != nil && (base.lru_cache_peek(&e.service.cache, e.key) or_else nil) == e
}

@(private = "file")
delete_cache_entry :: proc(e: ^Outline_Cache_Entry) {
	// a newer version may have replaced the entry, keep that one
	if !is_cached(e) do return
	base.lru_cache_remove(&e.service.cache, e.key)
	entry_release(e)
}

outline_model_service_get_debounce_value :: proc(s: ^Outline_Model_Service, text_model: ^ec.Text_Model) -> int {
	if s.debounce_information == nil do return 350
	return ec.feature_debounce_information_get(s.debounce_information, text_model)
}

// The slice belongs to the caller, the models to the service.
outline_model_service_get_cached_models :: proc(s: ^Outline_Model_Service, allocator := context.allocator) -> []^Outline_Model {
	result := make([dynamic]^Outline_Model, allocator)
	cursor: base.Js_Map_Cursor
	for _, e in base.lru_cache_next(&s.cache, &cursor) do if e.model != nil do append(&result, e.model)
	return result[:]
}
