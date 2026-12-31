// Ported from vscode/src/vs/editor/common/languageFeatureRegistry.ts (MIT)
package editor_common

import "core:slice"
import "hc:base"

Notebook_Info :: struct {
	uri:  base.Uri,
	type: string,
}

// The result may be borrowed from the resolver for the duration of a registry call.
Notebook_Info_Resolver :: struct {
	data: rawptr,
	call: proc(data: rawptr, uri: base.Uri) -> Maybe(Notebook_Info),
}

@(private)
Language_Feature_Entry :: struct($T: typeid) {
	id:       u64,
	selector: Language_Selector, // owned
	provider: ^T,
	score:    int,
	time:     int,
}

// What the scores were last computed for. Owns its strings.
@(private)
Match_Candidate :: struct {
	valid:         bool,
	uri:           string,
	language_id:   string,
	notebook_uri:  string,
	notebook_type: string,
	recursive:     bool,
}

// The providers of one feature. T is a provider struct such as Hover_Provider; providers stay owned by who registers them.
Language_Feature_Registry :: struct($T: typeid) {
	on_did_change:          base.Emitter(int), // the number of providers
	clock:                  int,
	entries:                [dynamic]Language_Feature_Entry(T), // sorted by the last scores
	last_candidate:         Match_Candidate,
	notebook_info_resolver: Notebook_Info_Resolver,
}

// Allocates from `allocator` for its whole life.
language_feature_registry_init :: proc(r: ^Language_Feature_Registry($T), notebook_info_resolver := Notebook_Info_Resolver{}, allocator := context.allocator) {
	r^ = {notebook_info_resolver = notebook_info_resolver}
	r.entries.allocator = allocator
}

// The disposables of register must not be used afterwards.
language_feature_registry_destroy :: proc(r: ^Language_Feature_Registry($T)) {
	for e in r.entries do language_selector_destroy(e.selector, r.entries.allocator)
	match_candidate_clear(&r.last_candidate, r.entries.allocator)
	delete(r.entries)
	base.emitter_destroy(&r.on_did_change)
	r^ = {}
}

// Copies the selector. The provider must live until the result is disposed of.
language_feature_registry_register :: proc(r: ^Language_Feature_Registry($T), selector: Language_Selector, provider: ^T) -> base.Disposable {
	entry := Language_Feature_Entry(T) {
		id       = u64(r.clock) + 1,
		selector = language_selector_clone(selector, r.entries.allocator),
		provider = provider,
		score    = -1,
		time     = r.clock,
	}
	r.clock += 1
	append(&r.entries, entry)
	match_candidate_clear(&r.last_candidate, r.entries.allocator)
	base.fire(&r.on_did_change, len(r.entries))

	return {data = r, id = entry.id, dispose = proc(data: rawptr, id: u64) {
			registry := cast(^Language_Feature_Registry(T))data
			for e, i in registry.entries do if e.id == id {
				language_selector_destroy(e.selector, registry.entries.allocator)
				ordered_remove(&registry.entries, i)
				match_candidate_clear(&registry.last_candidate, registry.entries.allocator)
				base.fire(&registry.on_did_change, len(registry.entries))
				return
			}
		}}
}

language_feature_registry_has :: proc(r: ^Language_Feature_Registry($T), model: ^Text_Model) -> bool {
	if model == nil do return false
	update_scores(r, model, false)
	for e in r.entries do if e.score > 0 do return true
	return false
}

// Like _has, for a resource without a model.
language_feature_registry_has_for_resource :: proc(r: ^Language_Feature_Registry($T), uri: base.Uri, language_id: string) -> bool {
	notebook_uri, notebook_type := resolve_notebook(r.notebook_info_resolver, uri)
	for e in r.entries do if language_selector_score(e.selector, uri, language_id, true, notebook_uri, notebook_type) > 0 do return true
	return false
}

// The slice is owned by the caller. Same order as _ordered.
language_feature_registry_all :: proc(r: ^Language_Feature_Registry($T), model: ^Text_Model, allocator := context.allocator) -> []^T {
	if model == nil do return nil
	return language_feature_registry_ordered(r, model, false, allocator)
}

language_feature_registry_all_no_model :: proc(r: ^Language_Feature_Registry($T), allocator := context.allocator) -> []^T {
	result := make([]^T, len(r.entries), allocator)
	for e, i in r.entries do result[i] = e.provider
	return result
}

// Every language that a selector names, without duplicates. The slice is owned by the caller, the names live as long as the
// registrations.
language_feature_registry_registered_language_ids :: proc(r: ^Language_Feature_Registry($T), allocator := context.allocator) -> []string {
	ids: base.Js_Set(string)
	base.js_set_init(&ids, context.temp_allocator)
	for e in r.entries do language_selector_select_language_ids(e.selector, &ids)
	return base.js_set_items(&ids, allocator)
}

// Best match first. `recursive` leaves out exclusive providers, for providers that ask the registry themselves.
language_feature_registry_ordered :: proc(r: ^Language_Feature_Registry($T), model: ^Text_Model, recursive := false, allocator := context.allocator) -> []^T {
	update_scores(r, model, recursive)
	result := make([dynamic]^T, 0, len(r.entries), allocator)
	for e in r.entries do if e.score > 0 do append(&result, e.provider)
	return result[:]
}

// Providers with the same score are in one group. Free with language_feature_registry_groups_destroy.
language_feature_registry_ordered_groups :: proc(r: ^Language_Feature_Registry($T), model: ^Text_Model, allocator := context.allocator) -> [][]^T {
	update_scores(r, model, false)
	result := make([dynamic][]^T, allocator)
	for i := 0; i < len(r.entries); {
		score := r.entries[i].score
		j := i + 1
		for j < len(r.entries) && r.entries[j].score == score do j += 1
		if score > 0 {
			group := make([]^T, j - i, allocator)
			for e, k in r.entries[i:j] do group[k] = e.provider
			append(&result, group)
		}
		i = j
	}
	return result[:]
}

language_feature_registry_groups_destroy :: proc(groups: [][]^$T, allocator := context.allocator) {
	for g in groups do delete(g, allocator)
	delete(groups, allocator)
}

@(private = "file")
resolve_notebook :: proc(resolver: Notebook_Info_Resolver, uri: base.Uri) -> (notebook_uri: Maybe(base.Uri), notebook_type: string) {
	if resolver.call == nil do return
	info, ok := resolver.call(resolver.data, uri).?
	if !ok do return
	return info.uri, info.type
}

@(private = "file")
update_scores :: proc(r: ^Language_Feature_Registry($T), model: ^Text_Model, recursive: bool) {
	allocator := r.entries.allocator
	uri := model.uri
	language_id := text_model_get_language_id(model)
	notebook_uri, notebook_type := resolve_notebook(r.notebook_info_resolver, uri)

	uri_string := base.uri_to_string(uri, false, context.temp_allocator)
	notebook_string := ""
	if n, ok := notebook_uri.?; ok do notebook_string = base.uri_to_string(n, false, context.temp_allocator)
	last := &r.last_candidate
	if last.valid && last.notebook_type == notebook_type && last.language_id == language_id && last.uri == uri_string && last.notebook_uri == notebook_string && last.recursive == recursive {
		return
	}
	match_candidate_clear(last, allocator)
	last^ = {
		valid         = true,
		uri           = base.text_clone(uri_string, allocator),
		language_id   = base.text_clone(language_id, allocator),
		notebook_uri  = base.text_clone(notebook_string, allocator),
		notebook_type = base.text_clone(notebook_type, allocator),
		recursive     = recursive,
	}

	synchronized := should_synchronize_model(model)
	for &entry in r.entries {
		entry.score = language_selector_score(entry.selector, uri, language_id, synchronized, notebook_uri, notebook_type)
		if entry.score > 0 && is_exclusive(entry.selector) {
			if recursive {
				entry.score = 0
			} else {
				// Only this one counts.
				for &other in r.entries do other.score = 0
				entry.score = 1000
				break
			}
		}
	}
	slice.stable_sort_by(r.entries[:], proc(a, b: Language_Feature_Entry(T)) -> bool {
		if a.score != b.score do return a.score > b.score
		// Builtin selectors come after others with the same score.
		builtin_a, builtin_b := is_builtin_selector(a.selector), is_builtin_selector(b.selector)
		if builtin_a != builtin_b do return builtin_b
		return a.time > b.time // the later registration wins
	})
}

@(private = "file")
match_candidate_clear :: proc(c: ^Match_Candidate, allocator := context.allocator) {
	delete(c.uri, allocator)
	delete(c.language_id, allocator)
	delete(c.notebook_uri, allocator)
	delete(c.notebook_type, allocator)
	c^ = {}
}

@(private = "file")
is_exclusive :: proc(selector: Language_Selector) -> bool {
	switch s in selector {
	case string: return false
	case Language_Filter: return s.exclusive
	case []Language_Selector_Item:
		for item in s {
			f, ok := item.(Language_Filter)
			if !ok || !f.exclusive do return false
		}
		return true
	}
	return false
}

@(private = "file")
is_builtin_selector :: proc(selector: Language_Selector) -> bool {
	#partial switch s in selector {
	case Language_Filter: return s.is_builtin
	case []Language_Selector_Item:
		for item in s do if f, ok := item.(Language_Filter); ok && f.is_builtin do return true
	}
	return false
}
