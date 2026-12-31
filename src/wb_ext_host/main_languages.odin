// Ported from vscode/src/vs/workbench/api/browser/mainThreadLanguages.ts (MIT)
package wb_ext_host

import "hc:base"
import ec "hc:editor_common"
import x "hc:ext_host"
import wb "hc:workbench"

@(private, rodata)
languages_methods := [?]x.Method {
	{"$changeLanguage", change_language},
	{"$tokensAtPosition", tokens_at_position},
	// The language status item of the editor is missing; see docs/gaps/wb_ext_host.md
	{"$setLanguageStatus", proc(_: rawptr, _: ^x.Call) {}},
	{"$removeLanguageStatus", proc(_: rawptr, _: ^x.Call) {}},
}

@(private)
languages_connect :: proc(s: ^Service) {
	send :: proc(data: rawptr, _: struct{}) {
		s := (^Service)(data)
		notify(s, .Ext_Languages, "$acceptLanguageIds", x.js_strings(ec.language_service_get_registered_language_ids(s.w.editor_services.languages, context.temp_allocator)))
	}
	send(s, {})
	listen(s, &s.w.editor_services.languages.on_did_change, send)
}

@(private = "file")
model_of :: proc(s: ^Service, v: base.Js_Value) -> ^ec.Text_Model {
	uri, ok := x.uri_of(v)
	return ec.model_service_get_model(s.w.editor_services.models, uri) if ok else nil
}

@(private = "file")
change_language :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	id := x.call_text(call, 1)
	model := model_of(s, x.call_json(call, 0))
	if model == nil {
		x.call_error(call, "Invalid uri")
		return
	}
	if !ec.language_service_is_registered_language_id(s.w.editor_services.languages, id) {
		x.call_error(call, "Unknown language id")
		return
	}
	f := wb.text_files_get_by_model(wb.editors_of(s.w).files, model)
	if f == nil {
		x.call_error(call, "The language of this document cannot change.")
		return
	}
	wb.text_file_set_language(f, id)
}

@(private = "file")
tokens_at_position :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	model := model_of(s, x.call_json(call, 0))
	if model == nil do return
	line, column := x.js_int(x.call_json(call, 1), "lineNumber"), x.js_int(x.call_json(call, 1), "column")
	if line < 1 || line > ec.text_model_get_line_count(model) do return
	ec.tokenization_text_model_part_tokenize_if_cheap(model.tokenization, line)
	tokens := ec.tokenization_text_model_part_get_line_tokens(model.tokenization, line)
	index := ec.line_tokens_find_token_index_at_offset(tokens, column - 1)
	range := ec.Range{line, ec.line_tokens_get_start_offset(tokens, index) + 1, line, ec.line_tokens_get_end_offset(tokens, index) + 1}
	x.call_reply(call, x.rpc_json(x.js_object({"type", num(int(ec.line_tokens_get_standard_token_type(tokens, index)))}, {"range", range_to_js(range)})))
}
