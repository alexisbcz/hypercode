// Written for Hypercode: helpers shared by the features that ask language servers (peek view, go to symbol, rename, links, format,
// semantic tokens, quick access). No upstream counterpart.
package editor_contrib

import "base:runtime"
import "core:strings"
import "hc:base"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

// Everything that outlives the procedure that creates it, whatever the context there.
@(private)
lf_heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private)
lf_clone :: proc(s: string) -> string {return strings.clone(s, lf_heap())}

@(private)
lf_delete :: proc(s: string) {delete(s, lf_heap())}

// Replaces an owned string.
@(private)
lf_assign :: proc(dst: ^string, s: string) {
	old := dst^
	dst^ = lf_clone(s)
	lf_delete(old)
}

@(private)
lf_clone16 :: proc(s: string16, allocator := context.allocator) -> string16 {
	out := make([]u16, len(s), allocator)
	copy(out, base.text_units(s))
	return string16(out)
}

@(private)
lf_delete16 :: proc(s: string16, allocator := context.allocator) {base.text_delete_utf16(s, allocator)}

@(private)
lf_utf16 :: proc(s: string, allocator := context.temp_allocator) -> string16 {return base.string_to_utf16(s, allocator)}

@(private)
lf_utf8 :: proc(s: string16, allocator := context.temp_allocator) -> string {return base.utf16_to_string(s, allocator)}

// Frees after the running callbacks have returned.
@(private)
lf_free_later :: proc(p: rawptr) {
	base.set_timeout(0, p, proc(data: rawptr) {free(data, lf_heap())})
}

@(private)
lf_features :: proc(services: ^platform.Services) -> ^ec.Language_Features_Service {
	return platform.services_get(services, ec.Language_Features_Service)
}

@(private)
lf_uri_key :: proc(uri: base.Uri, allocator := context.temp_allocator) -> string {return base.uri_to_string(uri, false, allocator)}

// Reports to the user; cancellations are silent.
@(private)
lf_notify_error :: proc(services: ^platform.Services, err: base.Error) {
	info, ok := err.?
	if !ok || base.is_cancellation_error(err) do return
	if services.notification != nil do platform.notification_service_error(services.notification, info)
	else do base.on_unexpected_error(err)
}

@(private)
lf_done :: proc() -> ^base.Promise(struct{}) {return base.promise_resolved(struct{}{})}

@(private)
lf_position :: proc(editor: ^eb.Code_Editor) -> ec.Position {
	return eb.code_editor_get_position(editor).? or_else ec.Position{1, 1}
}

// Gives up a node taken with dom.node_retain: detaches it and frees it if nobody else holds it. Clears the pointer.
@(private)
lf_release_node :: proc(n: ^^dom.Node) {
	node := n^
	n^ = nil
	if node == nil do return
	if node.parent != nil do dom.remove(node)
	dom.node_release(node)
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands: arguments and results as JS values, allocated for command_result

@(private)
lf_js_object :: proc(allocator := context.allocator) -> ^base.Js_Object {return base.js_object_create(allocator)}

@(private)
lf_js_uri :: proc(uri: base.Uri, allocator := context.allocator) -> ^base.Js_Object {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "scheme", base.js_string(uri.scheme, allocator))
	if uri.authority != "" do base.js_object_set(o, "authority", base.js_string(uri.authority, allocator))
	base.js_object_set(o, "path", base.js_string(uri.path, allocator))
	if uri.query != "" do base.js_object_set(o, "query", base.js_string(uri.query, allocator))
	if uri.fragment != "" do base.js_object_set(o, "fragment", base.js_string(uri.fragment, allocator))
	return o
}

@(private)
lf_js_range :: proc(range: ec.Range, allocator := context.allocator) -> ^base.Js_Object {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "startLineNumber", f64(range.start_line_number))
	base.js_object_set(o, "startColumn", f64(range.start_column))
	base.js_object_set(o, "endLineNumber", f64(range.end_line_number))
	base.js_object_set(o, "endColumn", f64(range.end_column))
	return o
}

@(private)
lf_js_location :: proc(l: ec.Location_Link, allocator := context.allocator) -> ^base.Js_Object {
	o := base.js_object_create(allocator)
	if range, ok := l.origin_selection_range.?; ok do base.js_object_set(o, "originSelectionRange", lf_js_range(range, allocator))
	base.js_object_set(o, "uri", lf_js_uri(l.uri, allocator))
	base.js_object_set(o, "range", lf_js_range(l.range, allocator))
	if range, ok := l.target_selection_range.?; ok do base.js_object_set(o, "targetSelectionRange", lf_js_range(range, allocator))
	return o
}

@(private)
lf_js_text_edits :: proc(edits: []ec.Languages_Text_Edit, allocator := context.allocator) -> ^base.Js_Array {
	result := base.js_array_create(allocator)
	for edit in edits {
		o := base.js_object_create(allocator)
		base.js_object_set(o, "range", lf_js_range(edit.range, allocator))
		base.js_object_set(o, "text", base.js_string(lf_utf8(edit.text), allocator))
		append(&result.items, base.Js_Value(o))
	}
	return result
}

@(private)
lf_arg_number :: proc(value: base.Js_Value, key: string) -> (int, bool) {
	o, is_object := value.(^base.Js_Object)
	if !is_object do return 0, false
	n, is_number := base.js_object_get(o, key).(f64)
	return int(n), is_number
}

@(private)
lf_arg_range :: proc(args: []any, i: int) -> (range: ec.Range, ok: bool) {
	if i >= len(args) do return
	if r, is_range := args[i].(ec.Range); is_range do return r, true
	return lf_range_from_js(platform.command_arg_js(args, i))
}

@(private)
lf_arg_position :: proc(args: []any, i: int) -> (position: ec.Position, ok: bool) {
	if i >= len(args) do return
	if p, is_position := args[i].(ec.Position); is_position do return p, true
	value := platform.command_arg_js(args, i)
	position.line_number = lf_arg_number(value, "lineNumber") or_return
	position.column = lf_arg_number(value, "column") or_return
	return position, true
}

// A Uri, its text or its JS object. In the temporary allocator.
@(private)
lf_arg_uri :: proc(args: []any, i: int) -> (uri: base.Uri, ok: bool) {
	if i >= len(args) do return
	switch v in args[i] {
	case base.Uri: return v, true
	case ^base.Uri: return v^, true
	}
	return lf_uri_from_js(platform.command_arg_js(args, i))
}

// In the temporary allocator.
@(private)
lf_uri_from_js :: proc(value: base.Js_Value) -> (uri: base.Uri, ok: bool) {
	#partial switch v in value {
	case string: return base.uri_parse(v, allocator = context.temp_allocator), true
	case ^base.Js_Object:
		text :: proc(o: ^base.Js_Object, key: string) -> string {
			s, _ := base.js_object_get(o, key).(string)
			return s
		}
		scheme := text(v, "scheme")
		if scheme == "" do return {}, false
		return base.uri_clone({scheme, text(v, "authority"), text(v, "path"), text(v, "query"), text(v, "fragment")}, context.temp_allocator), true
	}
	return {}, false
}

@(private)
lf_command_error :: proc(message: string) -> ^base.Promise(base.Js_Value) {
	return base.promise_rejected(base.Js_Value, base.error_create(message))
}

// `modelService.createModelReference(resource)`, then `run` with the document, which stays open until its promise has settled.
// `data` is taken over: `drop` runs exactly once in the end.
@(private)
lf_with_model :: proc(
	services: ^platform.Services,
	resource: base.Uri,
	data: rawptr,
	run: proc(data: rawptr, services: ^platform.Services, model: ^ec.Text_Model) -> ^base.Promise(base.Js_Value),
	drop: proc(data: rawptr) = nil,
) -> ^base.Promise(base.Js_Value) {
	Pending :: struct {
		services:  ^platform.Services,
		data:      rawptr,
		run:       proc(data: rawptr, services: ^platform.Services, model: ^ec.Text_Model) -> ^base.Promise(base.Js_Value),
		drop:      proc(data: rawptr),
		reference: ^base.Promise(^ec.Resolved_Text_Editor_Model),
		result:    ^base.Promise(base.Js_Value),
	}
	documents := platform.services_get(services, ec.Text_Model_Service)
	if documents == nil {
		if drop != nil do drop(data)
		return lf_command_error("There is no text model service")
	}
	finish :: proc(data: rawptr) {
		p := cast(^Pending)data
		if p.drop != nil do p.drop(p.data)
		base.promise_release(p.reference)
		base.promise_release(p.result)
		free(p, lf_heap())
	}
	p := new(Pending, lf_heap())
	p^ = {services, data, run, drop, documents.create_model_reference(documents.data, resource), platform.command_result_create()}
	result := base.promise_retain(p.result)
	base.promise_then(p.reference, p, proc(data: rawptr, document: ^ec.Resolved_Text_Editor_Model, err: base.Error) {
		p := cast(^Pending)data
		if err != nil {
			base.promise_reject(p.result, err)
			finish(p)
			return
		}
		answer := p.run(p.data, p.services, document.text_editor_model)
		base.promise_follow(p.result, answer)
		base.promise_finally(answer, p, finish, finish)
		base.promise_release(answer)
	}, finish)
	return result
}

// The answer of a command, made from the value of `p` (taken over).
@(private)
lf_command_map :: proc(p: ^base.Promise($T), convert: proc(value: T) -> base.Js_Value) -> ^base.Promise(base.Js_Value) {
	Mapping :: struct {
		convert: proc(value: T) -> base.Js_Value,
		result:  ^base.Promise(base.Js_Value),
	}
	m := new(Mapping, lf_heap())
	m^ = {convert, platform.command_result_create()}
	result := base.promise_retain(m.result)
	drop :: proc(data: rawptr) {
		base.promise_release((cast(^Mapping)data).result)
		free(data, lf_heap())
	}
	base.promise_then(p, m, proc(data: rawptr, value: T, err: base.Error) {
		m := cast(^Mapping)data
		if err != nil {
			base.promise_reject(m.result, err)
		} else {
			context.allocator = platform.command_result_allocator()
			base.promise_resolve(m.result, m.convert(value))
		}
		drop(m)
	}, drop)
	base.promise_release(p)
	return result
}

// ---------------------------------------------------------------------------------------------------------------------
// Opening editors

// `codeEditorService.openCodeEditor`, with copies of everything until the promise settles. Resolves to nil if nobody opened the
// resource. The caller owns the promise.
@(private)
lf_open_code_editor :: proc(
	services: ^platform.Services,
	resource: base.Uri,
	options: Maybe(platform.Text_Editor_Options),
	source: ^eb.Code_Editor,
	side_by_side := false,
) -> ^base.Promise(^eb.Code_Editor) {
	Request :: struct {
		resource: base.Uri,
		options:  platform.Text_Editor_Options,
	}
	s := platform.services_get(services, eb.Code_Editor_Service)
	if s == nil do return base.promise_resolved((^eb.Code_Editor)(nil))
	r := new(Request, lf_heap())
	r.resource = base.uri_clone(resource, lf_heap())
	given, has_options := options.?
	r.options = given
	p := eb.code_editor_service_open_code_editor(s, {r.resource, &r.options if has_options else nil}, source, side_by_side)
	done :: proc(data: rawptr) {
		r := cast(^Request)data
		base.uri_destroy(r.resource, lf_heap())
		free(r, lf_heap())
	}
	base.promise_finally(p, r, done, done)
	return p
}

@(private)
lf_editor_selection :: proc(range: ec.Range) -> platform.Text_Editor_Selection {
	return {range.start_line_number, range.start_column, range.end_line_number, range.end_column}
}

// Takes over a promise that nobody waits for. An error is reported.
@(private)
lf_ignore :: proc(p: ^base.Promise($T)) {
	base.promise_then(p, nil, proc(_: rawptr, _: T, err: base.Error) {
		if err != nil do base.on_unexpected_error(err)
	})
	base.promise_release(p)
}

// An editor that may be destroyed while something waits; `editor` is nil then. Must not move.
@(private)
Lf_Editor_Ref :: struct {
	editor:   ^eb.Code_Editor,
	listener: base.Disposable,
}

@(private)
lf_editor_ref_init :: proc(r: ^Lf_Editor_Ref, editor: ^eb.Code_Editor) {
	r.editor = editor
	r.listener = base.subscribe(&editor.on_did_dispose, r, proc(data: rawptr, _: struct{}) {(cast(^Lf_Editor_Ref)data).editor = nil})
}

@(private)
lf_editor_ref_destroy :: proc(r: ^Lf_Editor_Ref) {
	base.dispose(&r.listener)
	r.editor = nil
}

// `{startLineNumber, startColumn, endLineNumber, endColumn}`
@(private)
lf_range_from_js :: proc(value: base.Js_Value) -> (range: ec.Range, ok: bool) {
	range.start_line_number = lf_arg_number(value, "startLineNumber") or_return
	range.start_column = lf_arg_number(value, "startColumn") or_return
	range.end_line_number = lf_arg_number(value, "endLineNumber") or_return
	range.end_column = lf_arg_number(value, "endColumn") or_return
	return range, true
}

// `IEditorProgressService.showWhile(p, 250)`
@(private)
lf_show_while :: proc(services: ^platform.Services, p: ^base.Promise_Header) {
	if services.editor_progress == nil do return
	shown := services.editor_progress.show_while(services.editor_progress.data, p, 250)
	if shown != nil do base.promise_release(shown)
}
