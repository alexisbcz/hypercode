// Written for Hypercode after src/lsp/codec.odin; the types come from vscode/src/vs/workbench/contrib/debug/common/debugProtocol.d.ts (MIT)
// Conversion between the protocol types of types.odin and base.Js_Value. The procedures for each type are in types_codec.odin:
// `<type>_from_js` and `<type>_to_js`.
//
// How TypeScript maps to Odin:
//	 field?: string        string; "" = absent
//	 field?: T             Maybe(T); a slice, Js_Value or Js_Object is nil instead. Optional booleans of Capabilities are plain ones.
//	 'a' | 'b'             an enum
//	 'a' | 'b' | string    string
//	 number | string, any  base.Js_Value
//	 { [key]: T }          ^base.Js_Object. So are the arguments of launch and attach, which each adapter defines for itself.
//
// Reading is forgiving, because adapters are: unknown fields are ignored, a malformed optional value counts as absent, an array drops
// malformed elements (except breakpoints). Only a missing required string, number, enum or object makes a struct malformed. Decoder.problems counts
// what was dropped.
//
// Memory: strings, arrays and Js_Values borrow from the decoded Js_Value or come from Decoder.allocator. The other way, the
// Js_Value borrows the strings of the struct. Both only suit an arena; never call js_value_destroy on the result.
package dap

import "base:runtime"
import "core:math"
import "hc:base"

Decoder :: struct {
	allocator: runtime.Allocator, // an arena
	problems:  int,
	problem:   string, // the type that the first malformed value should have had
}

Request_Type :: struct($A, $R: typeid) {
	command:           string,
	arguments_to_js:   proc(v: ^A, allocator: runtime.Allocator) -> base.Js_Value,
	arguments_from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^A) -> bool,
	body_to_js:        proc(v: ^R, allocator: runtime.Allocator) -> base.Js_Value,
	body_from_js:      proc(d: ^Decoder, v: base.Js_Value, out: ^R) -> bool,
}

Event_Type :: struct($B: typeid) {
	event:        string,
	body_from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^B) -> bool,
}

// A deep copy in `allocator`, which must be an arena.
clone :: proc(value: $T, to_js: proc(v: ^T, allocator: runtime.Allocator) -> base.Js_Value, from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool, allocator: runtime.Allocator) -> (out: T) {
	value := value
	d := Decoder{allocator = allocator}
	from_js(&d, base.js_value_clone(to_js(&value, allocator), allocator), &out)
	return
}

clone_source :: proc(source: Source, allocator: runtime.Allocator) -> Source {return clone(source, source_to_js, source_from_js, allocator)}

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

// For values whose zero value stands for an absent one.
@(private)
decode_lenient :: proc(d: ^Decoder, o: ^base.Js_Object, key: string, out: ^$T, from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool) {
	v := base.js_object_get(o, key)
	if is_null_or_absent(v) || from_js(d, v, out) do return
	out^ = {}
	decode_dropped(d)
}

@(private)
decode_optional :: proc(d: ^Decoder, o: ^base.Js_Object, key: string, out: ^Maybe($T), from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool) {
	v := base.js_object_get(o, key)
	if is_null_or_absent(v) do return
	value: T
	if from_js(d, v, &value) do out^ = value
	else do decode_dropped(d)
}

@(private)
decode_array :: proc(d: ^Decoder, v: base.Js_Value, out: ^[]$T, from_js: proc(d: ^Decoder, v: base.Js_Value, out: ^T) -> bool) -> bool {
	array, is_array := v.(^base.Js_Array)
	if !is_array do return decode_mismatch(d, "array")
	items := make([]T, len(array.items), d.allocator)
	n := 0
	for item in array.items {
		items[n] = {}
		if from_js(d, item, &items[n]) {
			n += 1
			continue
		}
		decode_dropped(d)
		when T == Breakpoint {
			items[n] = {} // counts as not verified: answers match the breakpoints of the request by their position
			n += 1
		}
	}
	out^ = items[:n]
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
	out^ = int(clamp(n, -LIMIT, LIMIT))
	return true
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
// Writing

@(private)
encode_optional :: proc(o: ^base.Js_Object, key: string, v: ^Maybe($T), allocator: runtime.Allocator, to_js: proc(v: ^T, allocator: runtime.Allocator) -> base.Js_Value) {
	if value, ok := &v.?; ok do base.js_object_set(o, key, to_js(value, allocator))
}

@(private)
encode_array :: proc(items: []$T, allocator: runtime.Allocator, to_js: proc(v: ^T, allocator: runtime.Allocator) -> base.Js_Value) -> base.Js_Value {
	out := base.js_array_create(allocator)
	reserve(&out.items, len(items))
	for &item in items do append(&out.items, to_js(&item, allocator))
	return out
}

string_to_js :: proc(v: ^string, allocator: runtime.Allocator) -> base.Js_Value {return v^}

bool_to_js :: proc(v: ^bool, allocator: runtime.Allocator) -> base.Js_Value {return v^}

number_to_js :: proc(v: ^f64, allocator: runtime.Allocator) -> base.Js_Value {return v^}

int_to_js :: proc(v: ^int, allocator: runtime.Allocator) -> base.Js_Value {return f64(v^)}

any_to_js :: proc(v: ^base.Js_Value, allocator: runtime.Allocator) -> base.Js_Value {return v^}

object_to_js :: proc(v: ^^base.Js_Object, allocator: runtime.Allocator) -> base.Js_Value {return v^}

void_to_js :: proc(v: ^struct {}, allocator: runtime.Allocator) -> base.Js_Value {return nil}
