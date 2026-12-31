// Ported from vscode/src/vs/workbench/services/extensions/common/rpcProtocol.ts (MIT)
// What travels as an argument or a result: `undefined`, JSON, bytes, or JSON that refers to bytes.
package ext_host

import "base:runtime"
import "core:encoding/endian"
import "core:strings"
import "hc:base"

// The zero value is `undefined`. In `json` with `buffers`, {"$$ref$$": n} stands for buffers[n]; a VSBuffer inside of plain JSON does
// not exist. See rpc_buffer_ref and rpc_resolve_buffer.
Rpc_Value :: struct {
	kind:    Rpc_Kind,
	json:    base.Js_Value,
	bytes:   []u8,
	buffers: [][]u8,
}

Rpc_Kind :: enum u8 {
	Undefined,
	Json,
	Bytes,
	Json_With_Buffers,
}

// The value is borrowed. nil becomes `undefined`.
rpc_json :: proc(value: base.Js_Value) -> Rpc_Value {
	if value == nil do return {}
	return {kind = .Json, json = value}
}

rpc_bytes :: proc(bytes: []u8) -> Rpc_Value {
	return {kind = .Bytes, bytes = bytes}
}

rpc_json_with_buffers :: proc(value: base.Js_Value, buffers: [][]u8) -> Rpc_Value {
	return {kind = .Json_With_Buffers, json = value, buffers = buffers}
}

@(private)
REF_NAME :: "$$ref$$"

rpc_buffer_ref :: proc(index: int, allocator := context.allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	base.js_object_set(o, REF_NAME, f64(index))
	return o
}

// The bytes that `value`, a part of `whole.json`, stands for. Borrowed.
rpc_resolve_buffer :: proc(whole: Rpc_Value, value: base.Js_Value) -> (bytes: []u8, ok: bool) {
	o := value.(^base.Js_Object) or_return
	index := base.js_object_get(o, REF_NAME).(f64) or_return
	if index < 0 || int(index) >= len(whole.buffers) do return
	return whole.buffers[int(index)], true
}

@(private)
rpc_value_clone :: proc(v: Rpc_Value, allocator: runtime.Allocator) -> Rpc_Value {
	out := Rpc_Value{kind = v.kind, json = base.js_value_clone(v.json, allocator)}
	if v.kind == .Bytes do out.bytes = clone_bytes(v.bytes, allocator)
	if len(v.buffers) > 0 {
		out.buffers = make([][]u8, len(v.buffers), allocator)
		for b, i in v.buffers do out.buffers[i] = clone_bytes(b, allocator)
	}
	return out
}

@(private)
clone_bytes :: proc(b: []u8, allocator: runtime.Allocator) -> []u8 {
	out := make([]u8, len(b), allocator)
	copy(out, b)
	return out
}

// For values from rpc_value_clone or a reader, which are on the heap.
@(private)
rpc_value_destroy :: proc(v: Rpc_Value) {
	base.js_value_destroy(v.json, heap())
	delete(v.bytes, heap())
	for b in v.buffers do delete(b, heap())
	delete(v.buffers, heap())
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
Message_Type :: enum u8 {
	Request_Json_Args = 1,
	Request_Json_Args_With_Cancellation = 2,
	Request_Mixed_Args = 3,
	Request_Mixed_Args_With_Cancellation = 4,
	Acknowledged = 5,
	Cancel = 6,
	Reply_Ok_Empty = 7,
	Reply_Ok_Bytes = 8,
	Reply_Ok_Json = 9,
	Reply_Ok_Json_With_Buffers = 10,
	Reply_Err_Error = 11,
	Reply_Err_Empty = 12,
}

@(private)
Arg_Type :: enum u8 {
	String = 1,
	Bytes = 2,
	Object_With_Buffers = 3,
	Undefined = 4,
}

@(private)
Writer :: struct {
	out: [dynamic]u8,
}

@(private)
writer_start :: proc(type: Message_Type, request: u32) -> (w: Writer) {
	w.out = make([dynamic]u8, 0, 256, heap())
	write_u8(&w, u8(type))
	write_u32(&w, request)
	return
}

@(private)
write_u8 :: proc(w: ^Writer, n: u8) {
	append(&w.out, n)
}

@(private)
write_u32 :: proc(w: ^Writer, n: u32) {
	bytes: [4]u8
	endian.put_u32(bytes[:], .Big, n)
	append(&w.out, ..bytes[:])
}

@(private)
write_bytes :: proc(w: ^Writer, bytes: []u8) {
	write_u32(w, u32(len(bytes)))
	append(&w.out, ..bytes)
}

// The length comes first, so it is filled in at the end.
@(private)
write_json :: proc(w: ^Writer, v: base.Js_Value) {
	at := len(w.out)
	write_u32(w, 0)
	b := strings.Builder{buf = w.out}
	json_write(&b, v)
	w.out = b.buf
	endian.put_u32(w.out[at:], .Big, u32(len(w.out) - at - 4))
}

@(private)
write_args :: proc(w: ^Writer, args: []Rpc_Value) {
	write_u8(w, u8(len(args)))
	for arg in args do switch arg.kind {
	case .Undefined:
		write_u8(w, u8(Arg_Type.Undefined))
	case .Json:
		write_u8(w, u8(Arg_Type.String))
		write_json(w, arg.json)
	case .Bytes:
		write_u8(w, u8(Arg_Type.Bytes))
		write_bytes(w, arg.bytes)
	case .Json_With_Buffers:
		write_u8(w, u8(Arg_Type.Object_With_Buffers))
		write_u32(w, u32(len(arg.buffers)))
		write_json(w, arg.json)
		for b in arg.buffers do write_bytes(w, b)
	}
}

// Reads a message that may be damaged: after an error everything is empty and `failed` stays true.
@(private)
Reader :: struct {
	bytes:  []u8,
	failed: bool,
}

@(private)
read_u8 :: proc(r: ^Reader) -> u8 {
	if len(r.bytes) < 1 {
		r.failed = true
		return 0
	}
	n := r.bytes[0]
	r.bytes = r.bytes[1:]
	return n
}

@(private)
read_u32 :: proc(r: ^Reader) -> u32 {
	n, ok := endian.get_u32(r.bytes, .Big)
	if !ok {
		r.failed, r.bytes = true, nil
		return 0
	}
	r.bytes = r.bytes[4:]
	return n
}

// Borrowed from the message.
@(private)
read_slice :: proc(r: ^Reader, length: int) -> []u8 {
	if length > len(r.bytes) {
		r.failed, r.bytes = true, nil
		return nil
	}
	out := r.bytes[:length]
	r.bytes = r.bytes[length:]
	return out
}

@(private)
read_json :: proc(r: ^Reader) -> base.Js_Value {
	text := string(read_slice(r, int(read_u32(r))))
	if r.failed do return nil
	value, ok := json_read(text, heap())
	if !ok do r.failed = true
	return value
}

@(private)
read_buffers :: proc(r: ^Reader, count: int) -> [][]u8 {
	if count > len(r.bytes) / 4 {
		r.failed = true
		return nil
	}
	out := make([][]u8, count, heap())
	for &b in out do b = clone_bytes(read_slice(r, int(read_u32(r))), heap())
	return out
}

@(private)
read_arg :: proc(r: ^Reader) -> (v: Rpc_Value) {
	switch Arg_Type(read_u8(r)) {
	case .String:
		return rpc_json(read_json(r))
	case .Bytes:
		return rpc_bytes(clone_bytes(read_slice(r, int(read_u32(r))), heap()))
	case .Object_With_Buffers:
		count := int(read_u32(r))
		v = {kind = .Json_With_Buffers, json = read_json(r)}
		v.buffers = read_buffers(r, count)
	case .Undefined:
	case:
		r.failed = true
	}
	return
}

@(private)
json_write :: proc(out: ^strings.Builder, v: base.Js_Value) {
	text := base.js_value_stringify(v, allocator = heap())
	defer delete(text, heap())
	strings.write_string(out, text if v != nil else "null")
}

// Strict, unlike the parser for settings. The value belongs to `allocator`.
@(private)
json_read :: proc(text: string, allocator: runtime.Allocator) -> (value: base.Js_Value, ok: bool) {
	errors: [dynamic]base.Json_Parse_Error
	errors.allocator = heap()
	defer delete(errors)
	value = base.json_parse(text, &errors, base.Json_Parse_Options{}, allocator)
	if len(errors) > 0 {
		base.js_value_destroy(value, allocator)
		return nil, false
	}
	return value, true
}

// Builds JSON for a call: strings are borrowed, so make it in the temp allocator and never destroy it.
Property :: struct {
	key:   string,
	value: base.Js_Value,
}

js_object :: proc(properties: ..Property, allocator := context.temp_allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	for p in properties do if p.value != nil do base.js_object_set(o, p.key, p.value)
	return o
}

js_array :: proc(items: ..base.Js_Value, allocator := context.temp_allocator) -> base.Js_Value {
	a := base.js_array_create(allocator)
	append(&a.items, ..items)
	return a
}

js_strings :: proc(items: []string, allocator := context.temp_allocator) -> base.Js_Value {
	a := base.js_array_create(allocator)
	for item in items do append(&a.items, item)
	return a
}

// UriComponents
js_uri :: proc(u: base.Uri, allocator := context.temp_allocator) -> base.Js_Value {
	return js_object({"$mid", 1.0}, {"scheme", u.scheme}, {"authority", u.authority}, {"path", u.path}, {"query", u.query}, {"fragment", u.fragment}, allocator = allocator)
}

// The strings are borrowed from `v`.
uri_of :: proc(v: base.Js_Value) -> (u: base.Uri, ok: bool) {
	o := v.(^base.Js_Object) or_return
	text :: proc(o: ^base.Js_Object, key: string) -> string {
		return base.js_object_get(o, key).(string) or_else ""
	}
	u = {text(o, "scheme"), text(o, "authority"), text(o, "path"), text(o, "query"), text(o, "fragment")}
	return u, u.scheme != ""
}

// Readers for JSON of any shape: a missing or different value gives the zero value.
js_get :: proc(v: base.Js_Value, path: ..string) -> base.Js_Value {
	at := v
	for key in path {
		o, ok := at.(^base.Js_Object)
		if !ok do return nil
		at = base.js_object_get(o, key)
	}
	return at
}

js_text :: proc(v: base.Js_Value, path: ..string) -> string {
	return js_get(v, ..path).(string) or_else ""
}

js_int :: proc(v: base.Js_Value, path: ..string) -> int {
	n := js_get(v, ..path).(f64) or_else 0
	return int(clamp(n, -(1 << 53), 1 << 53)) if n == n else 0
}

js_bool :: proc(v: base.Js_Value, path: ..string) -> bool {
	return js_get(v, ..path).(bool) or_else false
}

js_items :: proc(v: base.Js_Value, path: ..string) -> []base.Js_Value {
	a, ok := js_get(v, ..path).(^base.Js_Array)
	return a.items[:] if ok else nil
}
