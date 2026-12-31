// Ported from vscode/src/vs/workbench/contrib/search/common/search.ts (MIT)
// The providers of workspace symbols, which the editor core has no registry for. Main thread only.
package editor_lsp

import "base:runtime"
import "core:slice"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"

// IWorkspaceSymbol. Borrowed from the promise that delivers it.
Workspace_Symbol :: struct {
	name:           string,
	container_name: string,
	kind:           ec.Symbol_Kind,
	tags:           ec.Symbol_Tags,
	uri:            base.Uri,
	range:          Maybe(ec.Range), // nil: resolve the symbol before opening it
	data:           rawptr, // for the provider
}

// A nil promise means "nothing". Arguments are borrowed until the promise settles.
Workspace_Symbol_Provider :: struct {
	data:                      rawptr,
	provide_workspace_symbols: proc(data: rawptr, search: string, token: base.Cancellation_Token) -> ^base.Promise([]Workspace_Symbol),
	resolve_workspace_symbol:  proc(data: rawptr, symbol: ^Workspace_Symbol, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Workspace_Symbol)), // optional
}

// WorkspaceSymbolProviderRegistry. The zero value is ready to use.
Workspace_Symbol_Registry :: struct {
	providers: [dynamic]^Workspace_Symbol_Provider,
}

workspace_symbol_registry_destroy :: proc(r: ^Workspace_Symbol_Registry) {
	delete(r.providers)
	r^ = {}
}

// The provider must live until the result is disposed of, and that must happen before the registry is destroyed.
workspace_symbol_registry_register :: proc(r: ^Workspace_Symbol_Registry, provider: ^Workspace_Symbol_Provider) -> base.Disposable {
	Entry :: struct {
		registry: ^Workspace_Symbol_Registry,
		provider: ^Workspace_Symbol_Provider,
	}
	if r.providers.allocator.procedure == nil do r.providers.allocator = heap()
	append(&r.providers, provider)
	context.allocator = heap()
	return base.to_disposable(new_clone(Entry{r, provider}, heap()), proc(data: rawptr) {
		entry := cast(^Entry)data
		for other, i in entry.registry.providers do if other == entry.provider {
			ordered_remove(&entry.registry.providers, i)
			break
		}
		free(entry, heap())
	})
}

Workspace_Symbol_Item :: struct {
	symbol:   Workspace_Symbol,
	provider: ^Workspace_Symbol_Provider, // for `resolve_workspace_symbol`, as long as the promise is kept
}

@(private = "file")
Symbol_Search :: struct {
	providers: []^Workspace_Symbol_Provider,
	answers:   []^base.Promise([]Workspace_Symbol),
	search:    string,
	token:     base.Cancellation_Token,
	pending:   int,
	out:       ^base.Promise([]Workspace_Symbol_Item),
}

@(private = "file")
Symbol_Search_Answer :: struct {
	search: ^Symbol_Search,
	index:  int,
}

// getWorkspaceSymbols: asks all providers. Sorted, without duplicates; errors of a provider are reported and count as no
// result. Empty when cancelled. Resolves with memory of the promise.
get_workspace_symbols :: proc(r: ^Workspace_Symbol_Registry, search: string, token: base.Cancellation_Token = nil) -> ^base.Promise([]Workspace_Symbol_Item) {
	s := new(Symbol_Search, heap())
	s.providers = slice.clone(r.providers[:], heap())
	s.answers = make([]^base.Promise([]Workspace_Symbol), len(s.providers), heap())
	s.search = strings.clone(search, heap())
	s.token = base.cancellation_token_retain(token)
	s.pending = 1
	s.out = base.promise_create([]Workspace_Symbol_Item)
	out := base.promise_retain(s.out)
	for provider, i in s.providers {
		answer := provider.provide_workspace_symbols(provider.data, s.search, token)
		if answer == nil do continue
		s.answers[i] = answer
		s.pending += 1
		item := new_clone(Symbol_Search_Answer{s, i}, heap())
		_ = base.promise_then(answer, item, proc(data: rawptr, _: []Workspace_Symbol, err: base.Error) {
			self := cast(^Symbol_Search_Answer)data
			if err != nil && !base.is_cancellation_error(err) do base.on_unexpected_external_error(err)
			search_answered(self.search)
			free(self, heap())
		}, proc(data: rawptr) {
			self := cast(^Symbol_Search_Answer)data
			search_answered(self.search)
			free(self, heap())
		})
	}
	search_answered(s)
	return out
}

@(private = "file")
search_answered :: proc(s: ^Symbol_Search) {
	s.pending -= 1
	if s.pending > 0 do return
	cancelled := base.cancellation_token_is_cancellation_requested(s.token)

	all := make([dynamic]Workspace_Symbol_Item, heap())
	for answer, i in s.answers {
		if answer == nil do continue
		if !cancelled && answer.status == .Resolved {
			for symbol in answer.value do append(&all, Workspace_Symbol_Item{symbol, s.providers[i]})
			append(&s.out.sources, cast(^base.Promise_Header)answer) // keeps the symbols
		} else {
			base.promise_release(answer)
		}
	}
	slice.stable_sort_by_cmp(all[:], proc(a, b: Workspace_Symbol_Item) -> slice.Ordering {return slice.Ordering(clamp(compare_symbols(a, b), -1, 1))})
	// Of equal symbols the first one stays.
	unique := make([dynamic]Workspace_Symbol_Item, 0, len(all), heap())
	for item, i in all do if i == 0 || compare_symbols(all[i - 1], item) != 0 do append(&unique, item)
	delete(all)

	// promise_release does not free a value that has sources: let one of them own it.
	owner := base.promise_create([]Workspace_Symbol_Item, proc(value: []Workspace_Symbol_Item) {delete(value, heap())})
	base.promise_resolve(owner, slice.clone(unique[:], heap()))
	delete(unique)
	append(&s.out.sources, cast(^base.Promise_Header)owner)
	base.promise_resolve(s.out, owner.value)

	base.promise_release(s.out)
	base.cancellation_token_release(s.token)
	delete(s.providers, heap())
	delete(s.answers, heap())
	delete(s.search, heap())
	free(s, heap())
}

@(private = "file")
compare_symbols :: proc(a, b: Workspace_Symbol_Item) -> int {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	res := strings.compare(a.symbol.name, b.symbol.name)
	if res == 0 do res = int(a.symbol.kind) - int(b.symbol.kind)
	if res == 0 do res = strings.compare(base.uri_to_string(a.symbol.uri, allocator = context.temp_allocator), base.uri_to_string(b.symbol.uri, allocator = context.temp_allocator))
	if res == 0 {
		ra, has_a := a.symbol.range.?
		rb, has_b := b.symbol.range.?
		if has_a && has_b {
			if !ec.range_are_intersecting(ra, rb) do res = ec.range_compare_ranges_using_starts(ra, rb)
		} else if has_a {
			res = -1 // a symbol with a position goes first
		} else if has_b {
			res = 1
		}
	}
	if res == 0 do res = strings.compare(a.symbol.container_name, b.symbol.container_name)
	return res
}
