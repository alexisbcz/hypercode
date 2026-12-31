// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspCodeLensFeature.ts (MIT)
package editor_lsp

import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private = "file")
Code_Lens_Data :: struct {
	query: ^Query,
	lens:  ^lsp.Code_Lens,
}

@(private)
register_code_lens :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_CODE_LENS, true, f, proc(data: rawptr, options: ^lsp.Code_Lens_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector, options.resolve_provider.? or_else false)
		context.allocator = heap()
		r.extra = enroll(r, &self.features.code_lens_provider, ec.Code_Lens_Provider {
			data = r,
			on_did_change = base.emitter_event(&r.on_did_change_lenses),
			provide_code_lenses = provide_code_lenses,
			resolve_code_lens = resolve_code_lens if r.resolves else nil,
		})
		base.store_add(&r.owned, base.subscribe(&self.on_refresh_code_lenses, r, proc(data: rawptr, _: struct{}) {
			registration := cast(^Registration)data
			base.fire(&registration.on_did_change_lenses, cast(^ec.Code_Lens_Provider)registration.extra)
		}))
		return registration_disposable(r)
	}))
}

@(private = "file")
provide_code_lenses :: proc(data: rawptr, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Code_Lens_List)) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	return query_send(q, lsp.TEXT_DOCUMENT_CODE_LENS, lsp.Code_Lens_Params{text_document = {q.uri}}, Maybe(ec.Code_Lens_List), proc(q: ^Query, answer: Maybe([]lsp.Code_Lens)) -> Maybe(ec.Code_Lens_List) {
		list, ok := answer.?
		if !ok do return nil
		lenses := make([]ec.Code_Lens, len(list), q.allocator)
		for &lens, i in list {
			lenses[i] = {range = query_range(q, lens.range), command = lens_command(q, lens.command), data = new_clone(Code_Lens_Data{q, &lens}, q.allocator)}
		}
		return ec.Code_Lens_List{lenses = lenses}
	})
}

// The title of a lens with a forbidden command still tells something, so it stays without its command.
@(private = "file")
lens_command :: proc(q: ^Query, command: Maybe(lsp.Command)) -> Maybe(ec.Command) {
	c, ok := command.?
	if !ok do return nil
	resolved := resolve_command(q.registration.features, command, q.allocator)
	return resolved if resolved != nil else ec.Command{title = c.title}
}

@(private = "file")
resolve_code_lens :: proc(data: rawptr, model: ^ec.Text_Model, code_lens: ^ec.Code_Lens, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Code_Lens)) {
	original := cast(^Code_Lens_Data)code_lens.data
	if original == nil do return nil
	q := query_begin_resolve(original.query, token)
	if q == nil do return nil
	q.state = new_clone(code_lens^, q.allocator)
	return query_send(q, lsp.CODE_LENS_RESOLVE, original.lens^, Maybe(ec.Code_Lens), proc(q: ^Query, answer: lsp.Code_Lens) -> Maybe(ec.Code_Lens) {
		out := (cast(^ec.Code_Lens)q.state)^
		if answer.command != nil do out.command = lens_command(q, answer.command)
		return out
	})
}
