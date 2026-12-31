// Ported from vscode/src/vs/editor/contrib/documentSymbols/browser/documentSymbols.ts (MIT)
package editor_contrib

import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
symbols_to_js :: proc(symbols: []ec.Document_Symbol, allocator := context.allocator) -> ^base.Js_Array {
	result := base.js_array_create(allocator)
	for s in symbols {
		o := base.js_object_create(allocator)
		base.js_object_set(o, "name", base.js_string(s.name, allocator))
		base.js_object_set(o, "detail", base.js_string(s.detail, allocator))
		base.js_object_set(o, "kind", f64(s.kind))
		tags := base.js_array_create(allocator)
		for tag in s.tags do append(&tags.items, base.Js_Value(f64(tag)))
		base.js_object_set(o, "tags", tags)
		if s.container_name != "" do base.js_object_set(o, "containerName", base.js_string(s.container_name, allocator))
		base.js_object_set(o, "range", lf_js_range(s.range, allocator))
		base.js_object_set(o, "selectionRange", lf_js_range(s.selection_range, allocator))
		if len(s.children) > 0 do base.js_object_set(o, "children", symbols_to_js(s.children, allocator))
		append(&result.items, base.Js_Value(o))
	}
	return result
}

register_document_symbols :: proc() {
	platform.commands_registry_register_command("_executeDocumentSymbolProvider", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		resource, ok := lf_arg_uri(args, 0)
		if !ok do return lf_command_error("Expected a resource")
		return lf_with_model(services, resource, nil, proc(_: rawptr, services: ^platform.Services, model: ^ec.Text_Model) -> ^base.Promise(base.Js_Value) {
			return lf_command_map(outline_model_service_get_or_create(outline_model_service_get(services), model, nil), proc(outline: ^Outline_Model) -> base.Js_Value {
				return symbols_to_js(outline_model_get_top_level_symbols(outline, context.temp_allocator))
			})
		})
	})
}
