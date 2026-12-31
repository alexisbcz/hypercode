// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspDocumentLinkFeature.ts and LspColorProviderFeature.ts (MIT)
package editor_lsp

import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private = "file")
Link_Data :: struct {
	query: ^Query,
	link:  ^lsp.Document_Link,
}

@(private)
register_links_and_colors :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_DOCUMENT_LINK, true, f, proc(data: rawptr, options: ^lsp.Document_Link_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector, options.resolve_provider.? or_else false)
		enroll(r, &self.features.link_provider, ec.Link_Provider{r, provide_links, resolve_link if r.resolves else nil})
		return registration_disposable(r)
	}))
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_DOCUMENT_COLOR, true, f, proc(data: rawptr, options: ^lsp.Document_Color_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector)
		enroll(r, &self.features.color_provider, ec.Document_Color_Provider{r, provide_document_colors, provide_color_presentations})
		return registration_disposable(r)
	}))
}

// nil for a link that would run a command of the editor.
@(private = "file")
link_target :: proc(target: Maybe(string)) -> ec.Link_Target {
	text := target.? or_else ""
	return nil if text == "" || lsp.is_command_uri(text) else text
}

@(private = "file")
provide_links :: proc(data: rawptr, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Links_List)) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	return query_send(q, lsp.TEXT_DOCUMENT_DOCUMENT_LINK, lsp.Document_Link_Params{text_document = {q.uri}}, Maybe(ec.Links_List), proc(q: ^Query, answer: Maybe([]lsp.Document_Link)) -> Maybe(ec.Links_List) {
		list, ok := answer.?
		if !ok do return nil
		links := make([dynamic]ec.Link, q.allocator)
		for &link in list {
			target := link_target(link.target)
			if target == nil && ((link.target.? or_else "") != "" || !q.registration.resolves) do continue // forbidden, or leads nowhere
			append(&links, ec.Link {
				range = query_range(q, link.range),
				url = target,
				tooltip = link.tooltip.? or_else "",
				data = new_clone(Link_Data{q, &link}, q.allocator),
			})
		}
		return ec.Links_List{links = links[:]}
	})
}

@(private = "file")
resolve_link :: proc(data: rawptr, link: ^ec.Link, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Link)) {
	original := cast(^Link_Data)link.data
	if original == nil do return nil
	q := query_begin_resolve(original.query, token)
	if q == nil do return nil
	q.state = new_clone(link^, q.allocator)
	return query_send(q, lsp.DOCUMENT_LINK_RESOLVE, original.link^, Maybe(ec.Link), proc(q: ^Query, answer: lsp.Document_Link) -> Maybe(ec.Link) {
		out := (cast(^ec.Link)q.state)^
		target := link_target(answer.target)
		if target == nil do return nil
		out.url = target
		if tooltip := answer.tooltip.? or_else ""; tooltip != "" do out.tooltip = tooltip
		return out
	})
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
provide_document_colors :: proc(data: rawptr, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise([]ec.Color_Information) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	return query_send(q, lsp.TEXT_DOCUMENT_DOCUMENT_COLOR, lsp.Document_Color_Params{text_document = {q.uri}}, []ec.Color_Information, proc(q: ^Query, answer: []lsp.Color_Information) -> []ec.Color_Information {
		result := make([]ec.Color_Information, len(answer), q.allocator)
		for item, i in answer {
			result[i] = {query_range(q, item.range), {f64(item.color.red), f64(item.color.green), f64(item.color.blue), f64(item.color.alpha)}}
		}
		return result
	})
}

@(private = "file")
provide_color_presentations :: proc(data: rawptr, model: ^ec.Text_Model, color_info: ec.Color_Information, token: base.Cancellation_Token) -> ^base.Promise([]ec.Color_Presentation) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	params := lsp.Color_Presentation_Params{text_document = {q.uri}, range = lsp.document_translate_range(query_document(q), range_to_text(color_info.range))}
	params.color = {red = color_info.color.red, green = color_info.color.green, blue = color_info.color.blue, alpha = color_info.color.alpha}
	return query_send(q, lsp.TEXT_DOCUMENT_COLOR_PRESENTATION, params, []ec.Color_Presentation, proc(q: ^Query, answer: []lsp.Color_Presentation) -> []ec.Color_Presentation {
		result := make([]ec.Color_Presentation, len(answer), q.allocator)
		for item, i in answer {
			result[i].label = base.string_to_utf16(item.label, q.allocator)
			if edit, ok := item.text_edit.?; ok {
				result[i].text_edit = ec.Languages_Text_Edit{range = query_range(q, edit.range), text = base.string_to_utf16(edit.new_text, q.allocator)}
			}
			result[i].additional_text_edits = text_edits_from_lsp(q, item.additional_text_edits)
		}
		return result
	})
}
