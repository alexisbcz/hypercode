// Ported from monaco-editor/monaco-lsp-client/src/types.ts (MIT)
// Conversion between the protocol types of types.odin and base.Js_Value. The procedures for each type are in types_codec.odin:
// `<type>_from_js` and `<type>_to_js`.
//
// How TypeScript maps to Odin:
//	 field?: T, T | null   Maybe(T); a union, Js_Value or pointer is nil instead. A field that may be null is written as null when
//	                       it is nil, any other nil field is left out.
//	 A | B                 a union; the variant is chosen by the JSON kind, then by the required keys.
//	 { [key]: T }          []Map_Entry(T), in the order of the text
//	 LSPAny                base.Js_Value; nil = absent, Js_Null = null
//	 kind: 'create'        no field: the type tells it; the constant is written and used to choose the variant
//	 number enum           an enum that may hold values without a name, because newer servers may send them
//	 string enum           an enum if the set is closed, otherwise a distinct string with constants
//
// Reading is forgiving, like upstream, which never verifies messages. Unknown fields are ignored. A missing array is empty and
// a missing boolean false. An array drops a malformed element and an optional field a malformed value. A struct without another
// required field is malformed. Edits are the exception: any malformed part makes the whole edit malformed, because applying
// half of it would damage documents. Decoder.problems counts what was dropped.
//
// Memory: strings, arrays and Js_Values borrow from the decoded Js_Value or come from Decoder.allocator. The other way, the
// Js_Value borrows the strings of the struct. Both only suit an arena; never call js_value_destroy on the result.
package lsp

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "hc:base"

Map_Entry :: struct($T: typeid) {
	key:   string,
	value: T,
}

Decoder :: struct {
	allocator: runtime.Allocator, // an arena
	problems:  int,
	problem:   string, // the type that the first malformed value should have had
}

Request_Type :: struct($P, $R: typeid) {
	method:         string,
	params_to_js:   proc(v: ^P, allocator: runtime.Allocator) -> base.Js_Value,
	params_from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^P) -> bool,
	result_to_js:   proc(v: ^R, allocator: runtime.Allocator) -> base.Js_Value,
	result_from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^R) -> bool,
}

Notification_Type :: struct($P: typeid) {
	method:         string,
	params_to_js:   proc(v: ^P, allocator: runtime.Allocator) -> base.Js_Value,
	params_from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^P) -> bool,
}

// T holds the registration options.
Capability :: struct($T: typeid) {
	method:  string,
	from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool,
}

@(private)
Capability_Info :: struct {
	method: string,
	create: proc(d: ^Decoder, v: base.Js_Value) -> rawptr, // ^T, nil when malformed
}

@(private)
create_options :: proc(d: ^Decoder, v: base.Js_Value, $T: typeid, from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool) -> rawptr {
	out := new(T, d.allocator)
	return out if from_js(d, v, out) else nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Reading

@(private)
decode_mismatch :: proc(d: ^Decoder, expected: string) -> bool {
	if d.problem == "" do d.problem = expected
	return false
}

@(private)
decode_dropped :: proc(d: ^Decoder) {
	d.problems += 1
}

@(private)
is_null_or_absent :: proc(v: base.Js_Value) -> bool {
	_, is_null := v.(base.Js_Null)
	return v == nil || is_null
}

@(private)
decode_object :: proc(d: ^Decoder, v: base.Js_Value) -> (o: ^base.Js_Object, ok: bool) {
	o, ok = v.(^base.Js_Object)
	if !ok do decode_mismatch(d, "object")
	return
}

@(private)
decode_required :: proc(d: ^Decoder, o: ^base.Js_Object, key: string, out: ^$T, from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool) -> bool {
	return from_js(d, base.js_object_get(o, key), out)
}

// For arrays, maps and booleans: absent and null give the zero value.
@(private)
decode_lenient :: proc(d: ^Decoder, o: ^base.Js_Object, key: string, out: ^$T, from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool) -> bool {
	v := base.js_object_get(o, key)
	return is_null_or_absent(v) || from_js(d, v, out)
}

@(private)
decode_optional :: proc(d: ^Decoder, o: ^base.Js_Object, key: string, out: ^Maybe($T), from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool, strict := false) -> bool {
	v := base.js_object_get(o, key)
	if is_null_or_absent(v) do return true
	value: T
	if from_js(d, v, &value) {
		out^ = value
		return true
	}
	if strict do return false
	decode_dropped(d)
	return true
}

@(private)
decode_nilable :: proc(d: ^Decoder, o: ^base.Js_Object, key: string, out: ^$T, from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool, strict := false) -> bool {
	v := base.js_object_get(o, key)
	when T == base.Js_Value {
		out^ = v
	} else {
		if is_null_or_absent(v) || from_js(d, v, out) do return true
		out^ = nil
		if strict do return false
		decode_dropped(d)
	}
	return true
}

@(private)
decode_pointer :: proc(d: ^Decoder, o: ^base.Js_Object, key: string, out: ^^$T, from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool) {
	v := base.js_object_get(o, key)
	if is_null_or_absent(v) do return
	value := new(T, d.allocator)
	if from_js(d, v, value) do out^ = value
	else do decode_dropped(d)
}

@(private)
decode_nullable :: proc(d: ^Decoder, v: base.Js_Value, out: ^Maybe($T), from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool) -> bool {
	if is_null_or_absent(v) do return true
	value: T
	from_js(d, v, &value) or_return
	out^ = value
	return true
}

@(private)
decode_variant :: proc(d: ^Decoder, v: base.Js_Value, out: ^$U, $T: typeid, from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool) -> bool {
	value: T
	from_js(d, v, &value) or_return
	out^ = value
	return true
}

@(private)
decode_array :: proc(d: ^Decoder, v: base.Js_Value, out: ^[]$T, from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool, skip_malformed: bool) -> bool {
	array, is_array := v.(^base.Js_Array)
	if !is_array do return decode_mismatch(d, "array")
	items := make([]T, len(array.items), d.allocator)
	n := 0
	for item in array.items {
		items[n] = {}
		if from_js(d, item, &items[n]) {
			n += 1
		} else if skip_malformed {
			decode_dropped(d)
		} else {
			return false
		}
	}
	out^ = items[:n]
	return true
}

@(private)
decode_map :: proc(d: ^Decoder, v: base.Js_Value, out: ^[]Map_Entry($T), from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool, skip_malformed: bool) -> bool {
	o := decode_object(d, v) or_return
	items := make([]Map_Entry(T), base.js_map_len(&o.props), d.allocator)
	n := 0
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&o.props, &cursor) {
		items[n] = {key = key}
		if from_js(d, value, &items[n].value) {
			n += 1
		} else if skip_malformed {
			decode_dropped(d)
		} else {
			return false
		}
	}
	out^ = items[:n]
	return true
}

@(private)
decode_int_enum :: proc(d: ^Decoder, v: base.Js_Value, out: ^$E) -> bool where intrinsics.type_is_enum(E) {
	value: int
	int_from_js(d, v, &value) or_return
	out^ = E(value)
	return true
}

string_from_js :: proc(d: ^Decoder, v: base.Js_Value, out: ^string) -> bool {
	s, ok := v.(string)
	if !ok do return decode_mismatch(d, "string")
	out^ = s
	return true
}

bool_from_js :: proc(d: ^Decoder, v: base.Js_Value, out: ^bool) -> bool {
	b, ok := v.(bool)
	if !ok do return decode_mismatch(d, "boolean")
	out^ = b
	return true
}

number_from_js :: proc(d: ^Decoder, v: base.Js_Value, out: ^f64) -> bool {
	n, ok := v.(f64)
	if !ok do return decode_mismatch(d, "number")
	out^ = n
	return true
}

int_from_js :: proc(d: ^Decoder, v: base.Js_Value, out: ^int) -> bool {
	n, ok := v.(f64)
	if !ok || math.is_nan(n) do return decode_mismatch(d, "integer")
	LIMIT :: 1 << 53
	out^ = int(clamp(n, -LIMIT, LIMIT)) // some servers send max(u64) for "the end"
	return true
}

u32_array_from_js :: proc(d: ^Decoder, v: base.Js_Value, out: ^[]u32) -> bool {
	array, is_array := v.(^base.Js_Array)
	if !is_array do return decode_mismatch(d, "array")
	items := make([]u32, len(array.items), d.allocator)
	for item, i in array.items {
		value: int
		int_from_js(d, item, &value) or_return // dropping one number would shift all others
		items[i] = u32(clamp(value, 0, int(max(u32))))
	}
	out^ = items
	return true
}

int_pair_from_js :: proc(d: ^Decoder, v: base.Js_Value, out: ^[2]int) -> bool {
	array, is_array := v.(^base.Js_Array)
	if !is_array || len(array.items) < 2 do return decode_mismatch(d, "[number, number]")
	return int_from_js(d, array.items[0], &out[0]) && int_from_js(d, array.items[1], &out[1])
}

any_from_js :: proc(d: ^Decoder, v: base.Js_Value, out: ^base.Js_Value) -> bool {
	out^ = v
	return true
}

object_from_js :: proc(d: ^Decoder, v: base.Js_Value, out: ^^base.Js_Object) -> (ok: bool) {
	out^, ok = decode_object(d, v)
	return
}

void_from_js :: proc(d: ^Decoder, v: base.Js_Value, out: ^struct {}) -> bool {return true}

// ---------------------------------------------------------------------------------------------------------------------
// Choosing the variant of a union

@(private)
Json_Kind :: enum u8 {
	String,
	Number,
	Bool,
	Array,
	Object,
}

@(private)
match_kind :: proc(o: ^base.Js_Object, key: string, kind: Json_Kind) -> bool {
	switch _ in base.js_object_get(o, key) {
	case nil, base.Js_Null: return kind == .Array && base.js_object_has(o, key) // null for an empty list
	case string: return kind == .String
	case f64: return kind == .Number
	case bool: return kind == .Bool
	case ^base.Js_Array: return kind == .Array
	case ^base.Js_Object: return kind == .Object
	}
	return false
}

@(private)
match_literal :: proc(o: ^base.Js_Object, key, literal: string) -> bool {
	s, ok := base.js_object_get(o, key).(string)
	return ok && s == literal
}

@(private)
match_all :: proc(v: base.Js_Value, matches: proc(v: base.Js_Value) -> bool) -> bool {
	array, is_array := v.(^base.Js_Array)
	if !is_array do return false
	for item in array.items do if !matches(item) do return false
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// Writing

@(private)
encode_optional :: proc(o: ^base.Js_Object, key: string, v: ^Maybe($T), allocator: runtime.Allocator, to_js: proc(v: ^T, allocator: runtime.Allocator) -> base.Js_Value, null_if_absent := false) {
	if value, ok := &v.?; ok do base.js_object_set(o, key, to_js(value, allocator))
	else if null_if_absent do base.js_object_set(o, key, base.Js_Null{})
}

@(private)
encode_nilable :: proc(o: ^base.Js_Object, key: string, v: ^$T, allocator: runtime.Allocator, to_js: proc(v: ^T, allocator: runtime.Allocator) -> base.Js_Value, null_if_absent := false) {
	if v^ != nil do base.js_object_set(o, key, to_js(v, allocator))
	else if null_if_absent do base.js_object_set(o, key, base.Js_Null{})
}

@(private)
encode_nullable :: proc(v: ^Maybe($T), allocator: runtime.Allocator, to_js: proc(v: ^T, allocator: runtime.Allocator) -> base.Js_Value) -> base.Js_Value {
	if value, ok := &v.?; ok do return to_js(value, allocator)
	return base.Js_Null{}
}

@(private)
encode_array :: proc(items: []$T, allocator: runtime.Allocator, to_js: proc(v: ^T, allocator: runtime.Allocator) -> base.Js_Value) -> base.Js_Value {
	out := base.js_array_create(allocator)
	reserve(&out.items, len(items))
	for &item in items do append(&out.items, to_js(&item, allocator))
	return out
}

@(private)
encode_map :: proc(items: []Map_Entry($T), allocator: runtime.Allocator, to_js: proc(v: ^T, allocator: runtime.Allocator) -> base.Js_Value) -> base.Js_Value {
	out := base.js_object_create(allocator)
	for &item in items do base.js_object_set(out, item.key, to_js(&item.value, allocator))
	return out
}

string_to_js :: proc(v: ^string, allocator: runtime.Allocator) -> base.Js_Value {return v^}
bool_to_js :: proc(v: ^bool, allocator: runtime.Allocator) -> base.Js_Value {return v^}
number_to_js :: proc(v: ^f64, allocator: runtime.Allocator) -> base.Js_Value {return v^}
int_to_js :: proc(v: ^int, allocator: runtime.Allocator) -> base.Js_Value {return f64(v^)}
any_to_js :: proc(v: ^base.Js_Value, allocator: runtime.Allocator) -> base.Js_Value {return v^}
object_to_js :: proc(v: ^^base.Js_Object, allocator: runtime.Allocator) -> base.Js_Value {return v^}
void_to_js :: proc(v: ^struct {}, allocator: runtime.Allocator) -> base.Js_Value {return nil}

u32_array_to_js :: proc(v: ^[]u32, allocator: runtime.Allocator) -> base.Js_Value {
	out := base.js_array_create(allocator)
	reserve(&out.items, len(v))
	for item in v do append(&out.items, base.Js_Value(f64(item)))
	return out
}

int_pair_to_js :: proc(v: ^[2]int, allocator: runtime.Allocator) -> base.Js_Value {
	out := base.js_array_create(allocator)
	append(&out.items, base.Js_Value(f64(v[0])), base.Js_Value(f64(v[1])))
	return out
}
