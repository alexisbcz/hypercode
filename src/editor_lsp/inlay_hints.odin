// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspInlayHintsFeature.ts (MIT)
package editor_lsp

import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private = "file")
Inlay_Hint_Data :: struct {
	query: ^Query,
	hint:  ^lsp.Inlay_Hint,
}

@(private)
register_inlay_hints :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_INLAY_HINT, true, f, proc(data: rawptr, options: ^lsp.Inlay_Hint_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector, options.resolve_provider.? or_else false)
		context.allocator = heap()
		base.store_add(&r.owned, base.subscribe(&self.on_refresh_inlay_hints, r, proc(data: rawptr, _: struct{}) {
			base.fire(&(cast(^Registration)data).on_did_change, struct{}{})
		}))
		enroll(r, &self.features.inlay_hints_provider, ec.Inlay_Hints_Provider {
			data = r,
			display_name = strings.clone(self.client.options.name, registration_allocator(r)),
			on_did_change_inlay_hints = base.emitter_event(&r.on_did_change),
			provide_inlay_hints = provide_inlay_hints,
			resolve_inlay_hint = resolve_inlay_hint if r.resolves else nil,
		})
		return registration_disposable(r)
	}))
}

@(private = "file")
provide_inlay_hints :: proc(data: rawptr, model: ^ec.Text_Model, range: ec.Range, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Inlay_Hint_List)) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	params := lsp.Inlay_Hint_Params{text_document = {q.uri}, range = lsp.document_translate_range(query_document(q), range_to_text(range))}
	return query_send(q, lsp.TEXT_DOCUMENT_INLAY_HINT, params, Maybe(ec.Inlay_Hint_List), proc(q: ^Query, answer: Maybe([]lsp.Inlay_Hint)) -> Maybe(ec.Inlay_Hint_List) {
		list, ok := answer.?
		if !ok do return nil
		hints := make([]ec.Inlay_Hint, len(list), q.allocator)
		for &item, i in list {
			hint := &hints[i]
			hint.position = query_position(q, item.position)
			switch item.kind.? or_else .Type {
			case .Type: hint.kind = .Type
			case .Parameter: hint.kind = .Parameter
			}
			hint.padding_left = item.padding_left.? or_else false
			hint.padding_right = item.padding_right.? or_else false
			set_label(q, hint, &item)
			hint.tooltip = documentation_from_lsp(item.tooltip)
			hint.text_edits = text_edits_from_lsp(q, item.text_edits)
			hint.data = new_clone(Inlay_Hint_Data{q, &item}, q.allocator)
		}
		return ec.Inlay_Hint_List{hints = hints}
	}, .Cancel_If_Modified, true)
}

@(private = "file")
set_label :: proc(q: ^Query, hint: ^ec.Inlay_Hint, item: ^lsp.Inlay_Hint) {
	switch label in item.label {
	case string: hint.label = base.string_to_utf16(label, q.allocator)
	case []lsp.Inlay_Hint_Label_Part:
		parts := make([]ec.Inlay_Hint_Label_Part, len(label), q.allocator)
		for part, i in label {
			parts[i] = {
				label = base.string_to_utf16(part.value, q.allocator),
				tooltip = documentation_from_lsp(part.tooltip),
				command = resolve_command(q.registration.features, part.command, q.allocator),
			}
			if location, has := part.location.?; has do if l, ok := location_from_lsp(q, location); ok do parts[i].location = l
		}
		hint.label = parts
	}
}

@(private = "file")
resolve_inlay_hint :: proc(data: rawptr, hint: ^ec.Inlay_Hint, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Inlay_Hint)) {
	original := cast(^Inlay_Hint_Data)hint.data
	if original == nil do return nil
	q := query_begin_resolve(original.query, token)
	if q == nil do return nil
	q.state = new_clone(hint^, q.allocator)
	return query_send(q, lsp.INLAY_HINT_RESOLVE, original.hint^, Maybe(ec.Inlay_Hint), proc(q: ^Query, answer: lsp.Inlay_Hint) -> Maybe(ec.Inlay_Hint) {
		resolved := answer
		// The position stays: the hint may have moved with the text since.
		out := (cast(^ec.Inlay_Hint)q.state)^
		set_label(q, &out, &resolved)
		if tooltip := documentation_from_lsp(resolved.tooltip); tooltip != nil do out.tooltip = tooltip
		if resolved.text_edits != nil do out.text_edits = text_edits_from_lsp(q, resolved.text_edits)
		return out
	}, .Cancel_If_Modified)
}
