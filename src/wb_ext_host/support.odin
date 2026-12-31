// What the actors share. Written for Hypercode.
package wb_ext_host

import "base:runtime"
import "hc:base"
import ec "hc:editor_common"
import x "hc:ext_host"
import wb "hc:workbench"

@(private)
Value_Promise :: ^base.Promise(base.Js_Value)

@(private)
heap :: proc() -> runtime.Allocator {return wb.sh_heap()}

@(private)
temp :: proc() -> runtime.Allocator {return context.temp_allocator}

@(private)
NULL :: base.Js_Null{}

// A number for JSON.
@(private)
num :: proc(value: int) -> base.Js_Value {return f64(value)}

@(private)
uri_key :: proc(uri: base.Uri, allocator := context.temp_allocator) -> string {return base.uri_to_string(uri, allocator = allocator)}

@(private)
utf8 :: proc(text: string16) -> string {return base.utf16_to_string(text, context.temp_allocator)}

@(private)
utf16 :: proc(text: string) -> string16 {return base.string_to_utf16(text, context.temp_allocator)}

// Listens as long as the host is connected.
@(private)
listen :: proc(s: ^Service, emitter: ^base.Emitter($T), call: proc(data: rawptr, event: T)) {
	base.store_add(&s.connection, base.subscribe(emitter, s, call))
}

@(private)
notify :: proc(s: ^Service, actor: x.Actor, method: string, args: ..base.Js_Value) {
	if s.rpc == nil do return
	values := make([]x.Rpc_Value, len(args), context.temp_allocator)
	for a, i in args do values[i] = x.rpc_json(a)
	x.rpc_notify(s.rpc, actor, method, ..values)
}

// Answers with what the promise brings, and releases it. nil = done. `convert` makes temporary JSON; without it the answer is `undefined`.
@(private)
answer :: proc(call: ^x.Call, p: ^base.Promise($T), convert: proc(value: T) -> x.Rpc_Value = nil) {
	if p == nil do return
	Waiting :: struct {
		reply:   x.Reply,
		convert: proc(value: T) -> x.Rpc_Value,
	}
	w := wb.sh_new(Waiting)
	w^ = {x.call_defer(call), convert}
	_ = wb.sh_then(p, w, proc(data: rawptr, value: T, err: base.Error) {
		w := (^Waiting)(data)
		if err != nil do x.reply_failure(w.reply, err)
		else do x.reply_value(w.reply, w.convert(value) if w.convert != nil else {})
	}, proc(data: rawptr) {
		// Harmless when it is answered
		x.reply_failure((^Waiting)(data).reply, base.cancellation_error())
		free(data, heap())
	})
	base.promise_release(p)
}

@(private)
from_bool :: proc(value: bool) -> x.Rpc_Value {return x.rpc_json(value)}

@(private)
error_message :: proc(err: base.Error) -> string {return (err.? or_else {}).message}

// ---- Positions

@(private)
range_to_js :: proc(r: ec.Range) -> base.Js_Value {
	return x.js_object({"startLineNumber", num(r.start_line_number)}, {"startColumn", num(r.start_column)}, {"endLineNumber", num(r.end_line_number)}, {"endColumn", num(r.end_column)})
}

@(private)
range_from_js :: proc(v: base.Js_Value) -> ec.Range {
	return {x.js_int(v, "startLineNumber"), x.js_int(v, "startColumn"), x.js_int(v, "endLineNumber"), x.js_int(v, "endColumn")}
}

@(private)
selection_to_js :: proc(s: ec.Selection) -> base.Js_Value {
	return x.js_object(
		{"startLineNumber", num(s.start_line_number)}, {"startColumn", num(s.start_column)}, {"endLineNumber", num(s.end_line_number)}, {"endColumn", num(s.end_column)},
		{"selectionStartLineNumber", num(s.selection_start_line_number)}, {"selectionStartColumn", num(s.selection_start_column)},
		{"positionLineNumber", num(s.position_line_number)}, {"positionColumn", num(s.position_column)},
	)
}
