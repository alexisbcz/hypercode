// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspFoldingRangeFeature.ts and LspSelectionRangeFeature.ts (MIT)
package editor_lsp

import "base:runtime"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private)
register_folding_and_selection :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_FOLDING_RANGE, true, f, proc(data: rawptr, options: ^lsp.Folding_Range_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		context.allocator = heap()
		r.extra = enroll(r, &self.features.folding_range_provider, ec.Folding_Range_Provider {
			data = r,
			id = strings.clone(self.marker_owner, registration_allocator(r)),
			on_did_change = base.emitter_event(&r.on_did_change_folding),
			provide_folding_ranges = provide_folding_ranges,
		})
		base.store_add(&r.owned, base.subscribe(&self.on_refresh_folding_ranges, r, proc(data: rawptr, _: struct{}) {
			registration := cast(^Registration)data
			base.fire(&registration.on_did_change_folding, cast(^ec.Folding_Range_Provider)registration.extra)
		}))
		return registration_disposable(r)
	}))
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_SELECTION_RANGE, true, f, proc(data: rawptr, options: ^lsp.Selection_Range_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.selection_range_provider, ec.Selection_Range_Provider{r, provide_selection_ranges})
		return registration_disposable(r)
	}))
}

@(private = "file")
provide_folding_ranges :: proc(data: rawptr, model: ^ec.Text_Model, _: ec.Folding_Context, token: base.Cancellation_Token) -> ^base.Promise([]ec.Folding_Range) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	return query_send(q, lsp.TEXT_DOCUMENT_FOLDING_RANGE, lsp.Folding_Range_Params{text_document = {q.uri}}, []ec.Folding_Range, proc(q: ^Query, answer: Maybe([]lsp.Folding_Range)) -> []ec.Folding_Range {
		list := answer.? or_else nil
		result := make([]ec.Folding_Range, len(list), q.allocator)
		for item, i in list {
			result[i] = {start = int(item.start_line) + 1, end = int(item.end_line) + 1}
			if kind := item.kind.? or_else ""; kind != "" do result[i].kind = ec.Folding_Range_Kind{string(kind)}
		}
		return result
	}, .Cancel_If_Modified)
}

@(private = "file")
provide_selection_ranges :: proc(data: rawptr, model: ^ec.Text_Model, positions: []ec.Position, token: base.Cancellation_Token) -> ^base.Promise([][]ec.Range) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	document := query_document(q)
	converted := make([]lsp.Position, len(positions), context.temp_allocator)
	for position, i in positions do _, converted[i] = lsp.document_translate(document, position_to_text(position))
	return query_send(q, lsp.TEXT_DOCUMENT_SELECTION_RANGE, lsp.Selection_Range_Params{text_document = {q.uri}, positions = converted}, [][]ec.Range, proc(q: ^Query, answer: Maybe([]lsp.Selection_Range)) -> [][]ec.Range {
		list := answer.? or_else nil
		result := make([][]ec.Range, len(list), q.allocator)
		for &item, i in list {
			ranges := make([dynamic]ec.Range, q.allocator)
			for current := &item; current != nil; current = current.parent do append(&ranges, query_range(q, current.range))
			result[i] = ranges[:]
		}
		return result
	})
}
