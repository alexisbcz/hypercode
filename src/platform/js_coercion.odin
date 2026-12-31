// Written for Hypercode: the implicit conversions of JavaScript that context keys and settings rely on.
package platform

import "core:math"
import "core:strconv"
import "core:strings"
import "hc:base"

// `parseFloat(text)`: the longest numeric prefix, NaN when there is none.
js_parse_float :: proc(text: string) -> f64 {
	s := base.text_trim_start(text)
	i := 0
	if i < len(s) && (s[i] == '+' || s[i] == '-') do i += 1
	if strings.has_prefix(s[i:], "Infinity") do return math.inf_f64(-1 if s[0] == '-' else 1)
	digits := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		i += 1
		digits += 1
	}
	if i < len(s) && s[i] == '.' {
		j := i + 1
		for j < len(s) && s[j] >= '0' && s[j] <= '9' do j += 1
		if j > i + 1 || digits > 0 {
			digits += j - i - 1
			i = j
		}
	}
	if digits == 0 do return math.nan_f64()
	if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
		j := i + 1
		if j < len(s) && (s[j] == '+' || s[j] == '-') do j += 1
		k := j
		for k < len(s) && s[k] >= '0' && s[k] <= '9' do k += 1
		if k > j do i = k
	}
	return strconv.parse_f64(strings.trim_suffix(s[:i], ".")) or_else math.nan_f64()
}

// `Number(value)`
js_to_number :: proc(value: base.Js_Value) -> f64 {
	switch v in value {
	case nil: return math.nan_f64()
	case base.Js_Null: return 0
	case bool: return 1 if v else 0
	case f64: return v
	case string:
		s := base.text_trim(v)
		if s == "" do return 0
		if len(s) > 2 && s[0] == '0' do switch s[1] {
		case 'x', 'X', 'o', 'O', 'b', 'B':
			radix := 16 if s[1] | 0x20 == 'x' else 8 if s[1] | 0x20 == 'o' else 2
			if n, ok := strconv.parse_u64_of_base(s[2:], radix); ok do return f64(n)
			return math.nan_f64()
		}
		// Every character must belong to the number.
		for c in transmute([]u8)s do switch c {
		case '0' ..= '9', '+', '-', '.', 'e', 'E':
		case:
			if s == "Infinity" || s == "+Infinity" do return math.inf_f64(1)
			if s == "-Infinity" do return math.inf_f64(-1)
			return math.nan_f64()
		}
		return strconv.parse_f64(strings.trim_suffix(s, ".")) or_else math.nan_f64()
	case ^base.Js_Array, ^base.Js_Object:
		return js_to_number(js_to_string(value, context.temp_allocator))
	}
	return math.nan_f64()
}

// `String(value)`. Owned by the caller.
js_to_string :: proc(value: base.Js_Value, allocator := context.allocator) -> string {
	switch v in value {
	case nil: return strings.clone("undefined", allocator)
	case base.Js_Null: return strings.clone("null", allocator)
	case bool: return strings.clone("true" if v else "false", allocator)
	case f64: return base.js_number_to_string(v, allocator)
	case string: return strings.clone(v, allocator)
	case ^base.Js_Array:
		b := strings.builder_make(allocator)
		for item, i in v.items {
			if i > 0 do strings.write_byte(&b, ',')
			_, is_null := item.(base.Js_Null)
			if item != nil && !is_null do strings.write_string(&b, js_to_string(item, context.temp_allocator))
		}
		return strings.to_string(b)
	case ^base.Js_Object: return strings.clone("[object Object]", allocator)
	}
	return ""
}

// `a == b`
js_loose_equals :: proc(a, b: base.Js_Value) -> bool {
	nullish :: proc(v: base.Js_Value) -> bool {
		_, is_null := v.(base.Js_Null)
		return v == nil || is_null
	}
	if nullish(a) || nullish(b) do return nullish(a) && nullish(b)
	#partial switch x in a {
	case string:
		if y, ok := b.(string); ok do return x == y
	case ^base.Js_Array:
		if y, ok := b.(^base.Js_Array); ok do return x == y
		if _, ok := b.(^base.Js_Object); ok do return false
		return js_loose_equals(js_to_string(a, context.temp_allocator), b)
	case ^base.Js_Object:
		if y, ok := b.(^base.Js_Object); ok do return x == y
		if _, ok := b.(^base.Js_Array); ok do return false
		return js_loose_equals(js_to_string(a, context.temp_allocator), b)
	}
	#partial switch _ in b {
	case ^base.Js_Array, ^base.Js_Object:
		return js_loose_equals(a, js_to_string(b, context.temp_allocator))
	}
	return js_to_number(a) == js_to_number(b)
}

// `a === b`: arrays and objects compare by identity.
js_strict_equals :: proc(a, b: base.Js_Value) -> bool {
	#partial switch x in a {
	case ^base.Js_Array:
		y, ok := b.(^base.Js_Array)
		return ok && x == y
	case ^base.Js_Object:
		y, ok := b.(^base.Js_Object)
		return ok && x == y
	}
	return base.js_value_equals(a, b)
}

// `a < b ? -1 : a > b ? 1 : 0` for primitive values.
js_compare :: proc(a, b: base.Js_Value) -> int {
	x, x_ok := a.(string)
	y, y_ok := b.(string)
	if x_ok && y_ok do return -1 if x < y else 1 if x > y else 0
	m, n := js_to_number(a), js_to_number(b)
	return -1 if m < n else 1 if m > n else 0
}
