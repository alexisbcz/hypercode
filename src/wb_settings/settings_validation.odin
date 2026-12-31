// Checks of values in the settings editor. Behaviour follows
// vscode/src/vs/workbench/services/preferences/common/preferencesValidation.ts (MIT).
package wb_settings

import "core:fmt"
import "core:strings"
import "hc:base"

@(private = "file")
Problems :: struct {
	texts: [dynamic]string,
}

@(private = "file")
say :: proc(p: ^Problems, text: string) {append(&p.texts, text)}

@(private = "file")
is_nothing :: proc(v: base.Js_Value) -> bool {
	#partial switch x in v {
	case nil, base.Js_Null: return true
	case string: return x == ""
	}
	return false
}

@(private = "file")
is_only :: proc(s: ^base.Json_Schema, type: base.Json_Schema_Type) -> bool {return s.type == {type}}

// "" when the setting accepts the value; else a sentence for the user (temp).
validate_setting_value :: proc(s: ^base.Json_Schema, value: base.Js_Value) -> string {
	if .Null in s.type && is_nothing(value) do return ""
	p: Problems
	p.texts.allocator = context.temp_allocator
	numeric := (.Number in s.type || .Integer in s.type) && s.type - {.Null, .Number, .Integer} == {}
	if is_only(s, .Array) do validate_array(&p, s, value)
	if is_only(s, .Object) do validate_object(&p, s, value)
	if is_only(s, .Boolean) do if _, ok := value.(bool); !ok do say(&p, "Incorrect type. Expected \"boolean\".")
	if numeric {
		if number, ok := value.(f64); !ok do say(&p, "Value must be a number.")
		else do validate_number(&p, s, number)
	}
	if is_only(s, .String) {
		if text, ok := value.(string); !ok do say(&p, "Incorrect type. Expected \"string\".")
		else do validate_string(&p, s, text)
	}
	if len(p.texts) == 0 do return ""
	all := strings.join(p.texts[:], " ", context.temp_allocator)
	if message, ok := s.error_message.?; ok do return joined(message, " ", all)
	return all
}

@(private = "file")
validate_number :: proc(p: ^Problems, s: ^base.Json_Schema, v: f64) {
	high, has_high := s.maximum.?
	low, has_low := s.minimum.?
	above, has_above := s.exclusive_maximum.(f64)
	below, has_below := s.exclusive_minimum.(f64)
	if s.exclusive_maximum.(bool) or_else false do above, has_above = high, has_high
	if s.exclusive_minimum.(bool) or_else false do below, has_below = low, has_low
	if has_above && v >= above do say(p, fmt.tprintf("Value must be strictly less than %s.", number_text(above)))
	else if has_high && v > high do say(p, fmt.tprintf("Value must be less than or equal to %s.", number_text(high)))
	if has_below && v <= below do say(p, fmt.tprintf("Value must be strictly greater than %s.", number_text(below)))
	else if has_low && v < low do say(p, fmt.tprintf("Value must be greater than or equal to %s.", number_text(low)))
	if m, ok := s.multiple_of.?; ok && m != 0 {
		probe := base.Json_Schema{multiple_of = m}
		if number_problem(v, &probe) != "" do say(p, fmt.tprintf("Value must be a multiple of %s.", number_text(m)))
	}
	if .Integer in s.type && .Number not_in s.type && v != f64(i64(v)) do say(p, "Value must be an integer.")
}

@(private = "file")
validate_string :: proc(p: ^Problems, s: ^base.Json_Schema, text: string) {
	length := base.utf16_length(text)
	if n, ok := s.max_length.?; ok && length > n do say(p, fmt.tprintf("Value must be %d or fewer characters long.", n))
	if n, ok := s.min_length.?; ok && length < n do say(p, fmt.tprintf("Value must be %d or more characters long.", n))
	if pattern, ok := s.pattern.?; ok && !pattern_matches(pattern, text) do say(p, s.pattern_error_message.? or_else fmt.tprintf("Value must match regex `%s`.", pattern))
	switch s.format.? or_else "" {
	case "color-hex": if !is_hex_color(text) do say(p, "Invalid color format. Use #RGB, #RGBA, #RRGGBB or #RRGGBBAA.")
	case "uri":
		if text == "" do say(p, "URI expected.")
		else if uri, ok := base.uri_parse(text, allocator = context.temp_allocator); !ok || uri.scheme == "" || !strings.contains(text, ":") do say(p, "URI with a scheme is expected.")
	case "uri-reference": if text == "" do say(p, "URI expected.")
	}
	if s.enum_ != nil {
		names := make([dynamic]string, context.temp_allocator)
		for v in s.enum_ {
			if option, ok := v.(string); ok && option == text do return
			append(&names, json_value_text(v))
		}
		say(p, fmt.tprintf("Value is not accepted. Valid values: %s.", strings.join(names[:], ", ", context.temp_allocator)))
	}
}

@(private = "file")
validate_array :: proc(p: ^Problems, s: ^base.Json_Schema, value: base.Js_Value) {
	items, has_items := s.items.(^base.Json_Schema)
	if value == nil do return
	list, ok := value.(^base.Js_Array)
	if !ok {
		say(p, "Incorrect type. Expected an array.")
		return
	}
	if s.unique_items.? or_else false {
		search: for a, i in list.items do for b in list.items[:i] do if base.js_value_equals(a, b) {
			say(p, "Array has duplicate items.")
			break search
		}
	}
	if n, has_limit := s.min_items.?; has_limit && len(list.items) < n do say(p, fmt.tprintf("Array must have at least %s.", plural(n, "item", "items")))
	if n, has_limit := s.max_items.?; has_limit && len(list.items) > n do say(p, fmt.tprintf("Array must have at most %s.", plural(n, "item", "items")))
	if !has_items do return
	for v in list.items {
		if is_only(items, .String) {
			if _, is_text := v.(string); !is_text {
				say(p, "Incorrect type. Expected a string array.")
				return
			}
		}
		if message := validate_setting_value(items, v); message != "" do say(p, fmt.tprintf("%s: %s", json_value_text(v), message))
	}
}

@(private = "file")
validate_object :: proc(p: ^Problems, s: ^base.Json_Schema, value: base.Js_Value) {
	if value == nil do return
	object, ok := value.(^base.Js_Object)
	if !ok {
		say(p, "Incorrect type. Expected an object.")
		return
	}
	name_error_shown := false
	cursor: base.Js_Map_Cursor
	for key, child in base.js_map_next(&object.props, &cursor) {
		if message := validate_property_name(s, key); message != "" && !name_error_shown {
			say(p, message)
			name_error_shown = true
		}
		schema, allowed := object_value_schema(s, key)
		if !allowed do say(p, fmt.tprintf("Property %s is not allowed.", key))
		else if schema != nil do if message := validate_setting_value(schema, child); message != "" do say(p, fmt.tprintf("%s: %s", key, message))
	}
}

// "" when the key is allowed as a name.
validate_property_name :: proc(s: ^base.Json_Schema, key: string) -> string {
	if s.property_names == nil do return ""
	pattern, ok := s.property_names.pattern.?
	if ok && !pattern_matches(pattern, key) do return s.property_names.pattern_error_message.? or_else fmt.tprintf("Property name must match pattern `%s`.", pattern)
	if s.property_names.enum_ != nil {
		for v in s.property_names.enum_ do if name, is_text := v.(string); is_text && name == key do return ""
		return fmt.tprintf("Property %s is not allowed.", key)
	}
	return ""
}

// The schema of the value of a key; nil when anything is fine.
object_value_schema :: proc(s: ^base.Json_Schema, key: string) -> (schema: ^base.Json_Schema, allowed: bool) {
	if child, ok := base.js_map_get(&s.properties, key); ok do return child, true
	cursor: base.Js_Map_Cursor
	for pattern, child in base.js_map_next(&s.pattern_properties, &cursor) do if pattern_matches(pattern, key) do return child, true
	switch extra in s.additional_properties {
	case bool: return nil, extra
	case ^base.Json_Schema: return extra, true
	}
	return nil, true
}

// "" when the settings editor can show the value; else it must be corrected in the file.
invalid_type_message :: proc(s: ^base.Json_Schema, value: base.Js_Value) -> string {
	if s.type == {} || value == nil do return ""
	fits: bool
	switch _ in value {
	case bool: fits = .Boolean in s.type
	case f64: fits = .Number in s.type || .Integer in s.type
	case string: fits = .String in s.type
	case ^base.Js_Array: fits = .Array in s.type
	case ^base.Js_Object: fits = .Object in s.type
	case base.Js_Null: fits = .Null in s.type
	case: fits = true
	}
	if fits do return ""
	names := make([dynamic]string, context.temp_allocator)
	for t in base.Json_Schema_Type do if t in s.type do append(&names, type_name(t))
	return fmt.tprintf("Setting has an invalid type, expected %s. Fix in JSON.", strings.join(names[:], " or ", context.temp_allocator))
}

@(private)
type_name :: proc(t: base.Json_Schema_Type) -> string {
	switch t {
	case .String: return "string"
	case .Number: return "number"
	case .Integer: return "integer"
	case .Boolean: return "boolean"
	case .Null: return "null"
	case .Array: return "array"
	case .Object: return "object"
	}
	return ""
}
