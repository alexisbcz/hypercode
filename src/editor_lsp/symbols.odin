// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspDocumentSymbolFeature.ts (MIT)
// Symbols of a document and of the workspace.
package editor_lsp

import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private)
register_symbols :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_DOCUMENT_SYMBOL, true, f, proc(data: rawptr, options: ^lsp.Document_Symbol_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.document_symbol_provider, ec.Document_Symbol_Provider {
			data = r,
			display_name = strings.clone(options.label.? or_else self.client.options.name, registration_allocator(r)),
			provide_document_symbols = provide_document_symbols,
		})
		return registration_disposable(r)
	}))
	if f.workspace_symbols == nil do return
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_WORKSPACE_SYMBOL, true, f, proc(data: rawptr, options: ^lsp.Workspace_Symbol_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, nil, options.resolve_provider.? or_else false)
		provider := new_clone(Workspace_Symbol_Provider {
			data = r,
			provide_workspace_symbols = provide_workspace_symbols,
			resolve_workspace_symbol = resolve_workspace_symbol if r.resolves else nil,
		}, registration_allocator(r))
		base.store_add(&r.owned, workspace_symbol_registry_register(self.workspace_symbols, provider))
		return registration_disposable(r)
	}))
}

@(private = "file")
provide_document_symbols :: proc(data: rawptr, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise([]ec.Document_Symbol) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	return query_send(q, lsp.TEXT_DOCUMENT_DOCUMENT_SYMBOL, lsp.Document_Symbol_Params{text_document = {q.uri}}, []ec.Document_Symbol, proc(q: ^Query, answer: lsp.Document_Symbol_Result) -> []ec.Document_Symbol {
		switch v in answer {
		case []lsp.Document_Symbol: return document_symbols_from_lsp(q, v)
		case []lsp.Symbol_Information:
			result := make([]ec.Document_Symbol, len(v), q.allocator)
			for item, i in v {
				range := query_range(q, item.location.range)
				result[i] = {
					name = symbol_name(item.name),
					kind = symbol_kind_from_lsp(item.kind),
					tags = symbol_tags_from_lsp(item.tags, item.deprecated),
					container_name = item.container_name.? or_else "",
					range = range,
					selection_range = range,
				}
			}
			return result
		}
		return nil
	})
}

@(private = "file")
symbol_name :: proc(name: string) -> string {
	return name if name != "" else "!!MISSING: name!!"
}

@(private = "file")
document_symbols_from_lsp :: proc(q: ^Query, symbols: []lsp.Document_Symbol) -> []ec.Document_Symbol {
	if len(symbols) == 0 do return nil
	result := make([]ec.Document_Symbol, len(symbols), q.allocator)
	for item, i in symbols {
		range, selection := query_range(q, item.range), query_range(q, item.selection_range)
		// The editor wants the name inside of the symbol; vscode refuses such symbols.
		if !ec.range_contains_range(range, selection) do range = ec.range_plus_range(range, selection)
		result[i] = {
			name = symbol_name(item.name),
			detail = item.detail.? or_else "",
			kind = symbol_kind_from_lsp(item.kind),
			tags = symbol_tags_from_lsp(item.tags, item.deprecated),
			range = range,
			selection_range = selection,
			children = document_symbols_from_lsp(q, item.children.? or_else nil),
		}
	}
	return result
}

// ---------------------------------------------------------------------------------------------------------------------
// Workspace symbols

@(private = "file")
Workspace_Symbol_Data :: struct {
	query:  ^Query,
	symbol: ^lsp.Workspace_Symbol,
}

@(private = "file")
provide_workspace_symbols :: proc(data: rawptr, search: string, token: base.Cancellation_Token) -> ^base.Promise([]Workspace_Symbol) {
	r := cast(^Registration)data
	if r.features == nil || r.features.client.state != .Running do return nil
	q := query_create(r, nil, token)
	return query_send(q, lsp.WORKSPACE_SYMBOL, lsp.Workspace_Symbol_Params{query = search}, []Workspace_Symbol, proc(q: ^Query, answer: lsp.Workspace_Symbol_Result) -> []Workspace_Symbol {
		result := make([dynamic]Workspace_Symbol, q.allocator)
		switch v in answer {
		case []lsp.Symbol_Information:
			for item in v {
				location := location_from_lsp(q, item.location) or_continue
				append(&result, Workspace_Symbol {
					name = item.name,
					container_name = item.container_name.? or_else "",
					kind = symbol_kind_from_lsp(item.kind),
					tags = symbol_tags_from_lsp(item.tags, item.deprecated),
					uri = location.uri,
					range = location.range,
				})
			}
		case []lsp.Workspace_Symbol:
			for &item in v {
				symbol := workspace_symbol_from_lsp(q, item) or_continue
				symbol.data = new_clone(Workspace_Symbol_Data{q, &item}, q.allocator)
				append(&result, symbol)
			}
		}
		return result[:]
	})
}

@(private = "file")
workspace_symbol_from_lsp :: proc(q: ^Query, item: lsp.Workspace_Symbol) -> (symbol: Workspace_Symbol, ok: bool) {
	symbol = {
		name           = item.name,
		container_name = item.container_name.? or_else "",
		kind           = symbol_kind_from_lsp(item.kind),
		tags           = symbol_tags_from_lsp(item.tags),
	}
	switch location in item.location {
	case lsp.Location:
		found := location_from_lsp(q, location) or_return
		symbol.uri, symbol.range = found.uri, found.range
	case lsp.Workspace_Symbol_Location_Options:
		symbol.uri = parse_uri(location.uri, q.allocator) or_return
	case nil:
		return
	}
	return symbol, true
}

@(private = "file")
resolve_workspace_symbol :: proc(data: rawptr, symbol: ^Workspace_Symbol, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Workspace_Symbol)) {
	original := cast(^Workspace_Symbol_Data)symbol.data
	if original == nil do return nil
	q := query_begin_resolve(original.query, token)
	if q == nil do return nil
	q.state = original
	return query_send(q, lsp.WORKSPACE_SYMBOL_RESOLVE, original.symbol^, Maybe(Workspace_Symbol), proc(q: ^Query, answer: lsp.Workspace_Symbol) -> Maybe(Workspace_Symbol) {
		out, ok := workspace_symbol_from_lsp(q, answer)
		if !ok do return nil
		out.data = q.state
		return out
	})
}
