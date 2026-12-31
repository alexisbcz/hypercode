// Ported from vscode/src/vs/base/common/objects.ts (MIT)
// The dynamic value behind upstream's `unknown`/`any`: settings, context key values, command arguments and parsed JSON.
package base

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

Js_Null :: struct {}

// nil is `undefined`. A value is a tree that owns its strings, arrays and objects, all from one allocator; it has no
// shared nodes and no cycles. Free it with js_value_destroy.
Js_Value :: union {
	Js_Null,
	bool,
	f64,
	string,
	^Js_Array,
	^Js_Object,
}

Js_Array :: struct {
	items: [dynamic]Js_Value,
}

// Keys keep their insertion order; js_object_set owns a copy of each key.
Js_Object :: struct {
	props:     Js_Map(string, Js_Value),
	allocator: runtime.Allocator,
}

js_array_create :: proc(allocator := context.allocator) -> ^Js_Array {
	a := new(Js_Array, allocator)
	a.items.allocator = allocator
	return a
}

js_object_create :: proc(allocator := context.allocator) -> ^Js_Object {
	o := new(Js_Object, allocator)
	js_map_init(&o.props, allocator)
	o.allocator = allocator
	return o
}

js_string :: proc(s: string, allocator := context.allocator) -> Js_Value {
	return strings.clone(s, allocator)
}

// Borrowed from the object; nil if the key is missing or `undefined`.
js_object_get :: proc(o: ^Js_Object, key: string) -> Js_Value {
	return js_map_get(&o.props, key) or_else nil
}

js_object_has :: proc(o: ^Js_Object, key: string) -> bool {
	return js_map_has(&o.props, key)
}

// Takes ownership of `value` and destroys the value it replaces.
js_object_set :: proc(o: ^Js_Object, key: string, value: Js_Value) {
	if p := js_map_get_ptr(&o.props, key); p != nil {
		js_value_destroy(p^, o.allocator)
		p^ = value
		return
	}
	js_map_set(&o.props, strings.clone(key, o.allocator), value)
}

js_object_delete :: proc(o: ^Js_Object, key: string) -> bool {
	for &e in o.props.entries do if e.live && e.key == key {
		owned := e.key
		value := js_map_delete(&o.props, key) or_else nil
		js_value_destroy(value, o.allocator)
		delete(owned, o.allocator)
		return true
	}
	return false
}

js_value_destroy :: proc(v: Js_Value, allocator := context.allocator) {
	#partial switch x in v {
	case string:
		delete(x, allocator)
	case ^Js_Array:
		for item in x.items do js_value_destroy(item, allocator)
		delete(x.items)
		free(x, allocator)
	case ^Js_Object:
		cursor: Js_Map_Cursor
		for key, value in js_map_next(&x.props, &cursor) {
			js_value_destroy(value, allocator)
			delete(key, allocator)
		}
		js_map_destroy(&x.props)
		free(x, allocator)
	}
}

// `!value` of JavaScript.
js_value_is_falsy :: proc(v: Js_Value) -> bool {
	switch x in v {
	case Js_Null: return true
	case bool: return !x
	case f64: return x == 0 || math.is_nan(x)
	case string: return len(x) == 0
	case ^Js_Array, ^Js_Object: return false
	}
	return true
}

// `deepClone`
js_value_clone :: proc(v: Js_Value, allocator := context.allocator) -> Js_Value {
	#partial switch x in v {
	case string:
		return strings.clone(x, allocator)
	case ^Js_Array:
		out := js_array_create(allocator)
		reserve(&out.items, len(x.items))
		for item in x.items do append(&out.items, js_value_clone(item, allocator))
		return out
	case ^Js_Object:
		out := js_object_create(allocator)
		cursor: Js_Map_Cursor
		for key, value in js_map_next(&x.props, &cursor) do js_object_set(out, key, js_value_clone(value, allocator))
		return out
	}
	return v
}

// `cloneAndChange`. If `changer` returns true, its value (owned, from `allocator`) replaces the subtree. It is not called
// for null and undefined.
js_value_clone_and_change :: proc(
	v: Js_Value,
	data: rawptr,
	changer: proc(data: rawptr, orig: Js_Value, allocator: runtime.Allocator) -> (Js_Value, bool),
	allocator := context.allocator,
) -> Js_Value {
	if v == nil do return nil
	if _, is_null := v.(Js_Null); is_null do return v
	if changed, ok := changer(data, v, allocator); ok do return changed
	#partial switch x in v {
	case ^Js_Array:
		out := js_array_create(allocator)
		reserve(&out.items, len(x.items))
		for item in x.items do append(&out.items, js_value_clone_and_change(item, data, changer, allocator))
		return out
	case ^Js_Object:
		out := js_object_create(allocator)
		cursor: Js_Map_Cursor
		for key, value in js_map_next(&x.props, &cursor) {
			js_object_set(out, key, js_value_clone_and_change(value, data, changer, allocator))
		}
		return out
	}
	return js_value_clone(v, allocator)
}

// `mixin`: copies all properties of `source` into `destination`, merging nested objects. Unlike upstream it copies the
// values, so the two trees stay independent.
js_object_mixin :: proc(destination, source: ^Js_Object, overwrite := true) {
	cursor: Js_Map_Cursor
	for key, value in js_map_next(&source.props, &cursor) {
		if js_object_has(destination, key) {
			if !overwrite do continue
			into, into_ok := js_object_get(destination, key).(^Js_Object)
			from, from_ok := value.(^Js_Object)
			if into_ok && from_ok {
				js_object_mixin(into, from, overwrite)
				continue
			}
		}
		js_object_set(destination, key, js_value_clone(value, destination.allocator))
	}
}

// `equals` of objects.ts and `structuralEquals` of equals.ts: arrays are ordered, object keys are not.
js_value_equals :: proc(one, other: Js_Value) -> bool {
	switch a in one {
	case nil:
		return other == nil
	case Js_Null:
		_, ok := other.(Js_Null)
		return ok
	case bool:
		b, ok := other.(bool)
		return ok && a == b
	case f64:
		b, ok := other.(f64)
		return ok && a == b
	case string:
		b, ok := other.(string)
		return ok && a == b
	case ^Js_Array:
		b, ok := other.(^Js_Array)
		if !ok || len(a.items) != len(b.items) do return false
		if a == b do return true
		for item, i in a.items do if !js_value_equals(item, b.items[i]) do return false
		return true
	case ^Js_Object:
		b, ok := other.(^Js_Object)
		if !ok || js_map_len(&a.props) != js_map_len(&b.props) do return false
		if a == b do return true
		cursor: Js_Map_Cursor
		for key, value in js_map_next(&a.props, &cursor) {
			p := js_map_get_ptr(&b.props, key)
			if p == nil || !js_value_equals(value, p^) do return false
		}
		return true
	}
	return false
}

// `String(number)`
js_number_to_string :: proc(value: f64, allocator := context.allocator) -> string {
	switch {
	case math.is_nan(value): return strings.clone("NaN", allocator)
	case math.is_inf(value, 1): return strings.clone("Infinity", allocator)
	case math.is_inf(value, -1): return strings.clone("-Infinity", allocator)
	case value == 0: return strings.clone("0", allocator)
	}
	out := strings.builder_make(allocator)
	if value < 0 do strings.write_byte(&out, '-')

	// Shortest digits that round-trip, as d.ddde±xx.
	buf: [64]byte
	text := strings.trim_left(strconv.write_float(buf[:], abs(value), 'e', -1, 64), "+")
	e := strings.index_byte(text, 'e')
	exponent := strconv.parse_int(strings.trim_left(text[e + 1:], "+"), 10) or_else 0
	digits_buf: [32]byte
	k := 0
	for c in transmute([]byte)text[:e] do if c != '.' {
		digits_buf[k] = c
		k += 1
	}
	for k > 1 && digits_buf[k - 1] == '0' do k -= 1
	digits := string(digits_buf[:k])

	n := exponent + 1
	switch {
	case k <= n && n <= 21:
		strings.write_string(&out, digits)
		for _ in k ..< n do strings.write_byte(&out, '0')
	case 0 < n && n <= 21:
		strings.write_string(&out, digits[:n])
		strings.write_byte(&out, '.')
		strings.write_string(&out, digits[n:])
	case -6 < n && n <= 0:
		strings.write_string(&out, "0.")
		for _ in n ..< 0 do strings.write_byte(&out, '0')
		strings.write_string(&out, digits)
	case:
		strings.write_string(&out, digits[:1])
		if k > 1 {
			strings.write_byte(&out, '.')
			strings.write_string(&out, digits[1:])
		}
		strings.write_string(&out, "e+" if n > 0 else "e-")
		strings.write_int(&out, abs(n - 1))
	}
	return strings.to_string(out)
}

@(private = "file")
write_json_string :: proc(out: ^strings.Builder, s: string) {
	HEX := "0123456789abcdef"
	strings.write_byte(out, '"')
	for c in transmute([]byte)s {
		switch c {
		case '"': strings.write_string(out, `\"`)
		case '\\': strings.write_string(out, `\\`)
		case '\b': strings.write_string(out, `\b`)
		case '\t': strings.write_string(out, `\t`)
		case '\n': strings.write_string(out, `\n`)
		case '\f': strings.write_string(out, `\f`)
		case '\r': strings.write_string(out, `\r`)
		case 0 ..< 0x20:
			strings.write_string(out, `\u00`)
			strings.write_byte(out, HEX[c >> 4])
			strings.write_byte(out, HEX[c & 15])
		case: strings.write_byte(out, c)
		}
	}
	strings.write_byte(out, '"')
}

@(private = "file")
write_json :: proc(out: ^strings.Builder, v: Js_Value, sort_keys: bool) {
	switch x in v {
	case nil, Js_Null:
		strings.write_string(out, "null")
	case bool:
		strings.write_string(out, "true" if x else "false")
	case f64:
		if math.is_nan(x) || math.is_inf(x) do strings.write_string(out, "null")
		else do strings.write_string(out, js_number_to_string(x, context.temp_allocator))
	case string:
		write_json_string(out, x)
	case ^Js_Array:
		strings.write_byte(out, '[')
		for item, i in x.items {
			if i > 0 do strings.write_byte(out, ',')
			write_json(out, item, sort_keys)
		}
		strings.write_byte(out, ']')
	case ^Js_Object:
		keys := js_map_keys(&x.props, context.temp_allocator)
		if sort_keys do slice.sort_by(keys, proc(a, b: string) -> bool {return text_less(a, b)})
		strings.write_byte(out, '{')
		first := true
		for key in keys {
			value := js_object_get(x, key)
			if value == nil do continue
			if !first do strings.write_byte(out, ',')
			first = false
			write_json_string(out, key)
			strings.write_byte(out, ':')
			write_json(out, value, sort_keys)
		}
		strings.write_byte(out, '}')
	}
}

// `JSON.stringify(v)` without indentation. `undefined` gives "" at the top level, null in arrays, and is omitted in objects.
// With `sort_keys`, equal trees give equal strings (`stableStringify`).
js_value_stringify :: proc(v: Js_Value, sort_keys := false, allocator := context.allocator) -> string {
	out := strings.builder_make(allocator)
	if v != nil do write_json(&out, v, sort_keys)
	return strings.to_string(out)
}
