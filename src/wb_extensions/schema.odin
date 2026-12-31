// The JSON of a "configuration" of an extension as the schemas that the settings know. Written for Hypercode; what counts follows
// vscode/src/vs/workbench/api/common/configurationExtensionPoint.ts (MIT).
package wb_extensions

import "base:runtime"
import "hc:base"
import "hc:platform"

@(private = "file")
MAX_DEPTH :: 24 // a schema inside a schema

// The result borrows texts and values from `o`.
@(private)
property_schema :: proc(o: ^base.Js_Object, a: runtime.Allocator) -> (p: platform.Configuration_Property_Schema) {
	fill(&p.json, o, a, 0)
	if scope := text_of(o, "scope"); scope != "" do p.scope = platform.parse_configuration_scope(scope)
	p.tags, p.keywords, p.enum_item_labels = texts_of(o, "tags", a), texts_of(o, "keywords", a), texts_of(o, "enumItemLabels", a)
	if v, ok := base.js_object_get(o, "included").(bool); ok do p.included = v
	if v, ok := base.js_object_get(o, "order").(f64); ok do p.order = whole(v)
	switch text_of(o, "editPresentation") {
	case "multilineText": p.edit_presentation = .Multiline
	case "singlelineText": p.edit_presentation = .Singleline
	}
	p.deprecation_message_show_in_settings = p.deprecation_message != nil || p.markdown_deprecation_message != nil
	return
}

@(private = "file")
whole :: proc(v: f64) -> int {return int(clamp(v, -1e9, 1e9)) if v == v else 0}

@(private = "file")
schema :: proc(v: base.Js_Value, a: runtime.Allocator, depth: int) -> ^base.Json_Schema {
	o, ok := v.(^base.Js_Object)
	if !ok || depth > MAX_DEPTH do return nil
	s := new(base.Json_Schema, a)
	fill(s, o, a, depth)
	return s
}

@(private = "file")
schemas :: proc(o: ^base.Js_Object, key: string, a: runtime.Allocator, depth: int) -> []^base.Json_Schema {
	out := make([dynamic]^base.Json_Schema, a)
	for v in list_of(o, key) do if s := schema(v, a, depth + 1); s != nil do append(&out, s)
	return out[:]
}

@(private = "file")
named :: proc(m: ^base.Js_Map(string, ^base.Json_Schema), o: ^base.Js_Object, key: string, a: runtime.Allocator, depth: int) {
	inner := object_of(o, key)
	if inner == nil do return
	base.js_map_init(m, a)
	cursor: base.Js_Map_Cursor
	for name, value in base.js_map_next(&inner.props, &cursor) do if s := schema(value, a, depth + 1); s != nil do base.js_map_set(m, name, s)
}

@(private = "file")
schema_or_bool :: proc(v: base.Js_Value, a: runtime.Allocator, depth: int) -> base.Json_Schema_Or_Bool {
	if b, ok := v.(bool); ok do return b
	if s := schema(v, a, depth + 1); s != nil do return s
	return nil
}

@(private = "file")
fill :: proc(s: ^base.Json_Schema, o: ^base.Js_Object, a: runtime.Allocator, depth: int) {
	text :: proc(o: ^base.Js_Object, key: string) -> Maybe(string) {
		v, ok := base.js_object_get(o, key).(string)
		return v if ok else nil
	}
	number :: proc(o: ^base.Js_Object, key: string) -> Maybe(f64) {
		v, ok := base.js_object_get(o, key).(f64)
		return v if ok else nil
	}
	count :: proc(o: ^base.Js_Object, key: string) -> Maybe(int) {
		v, ok := base.js_object_get(o, key).(f64)
		return whole(v) if ok else nil
	}
	flag :: proc(o: ^base.Js_Object, key: string) -> Maybe(bool) {
		v, ok := base.js_object_get(o, key).(bool)
		return v if ok else nil
	}
	bound :: proc(o: ^base.Js_Object, key: string) -> base.Json_Schema_Bound {
		#partial switch v in base.js_object_get(o, key) {
		case f64: return v
		case bool: return v
		}
		return nil
	}
	type_of_name :: proc(name: string) -> (t: base.Json_Schema_Type, ok: bool) {
		switch name {
		case "string": return .String, true
		case "number": return .Number, true
		case "integer": return .Integer, true
		case "boolean": return .Boolean, true
		case "null": return .Null, true
		case "array": return .Array, true
		case "object": return .Object, true
		}
		return
	}
	if name := text_of(o, "type"); name != "" {
		if t, ok := type_of_name(name); ok do s.type = {t}
	} else do for v in list_of(o, "type") do if t, ok := type_of_name(v.(string) or_else ""); ok do s.type += {t}
	s.title, s.description, s.markdown_description = text(o, "title"), text(o, "description"), text(o, "markdownDescription")
	s.default = base.js_object_get(o, "default")
	s.enum_, s.examples = list_of(o, "enum"), list_of(o, "examples")
	s.const_ = base.js_object_get(o, "const")
	s.enum_descriptions, s.markdown_enum_descriptions = all_texts_of(o, "enumDescriptions", a), all_texts_of(o, "markdownEnumDescriptions", a)
	s.pattern, s.format, s.pattern_error_message, s.error_message = text(o, "pattern"), text(o, "format"), text(o, "patternErrorMessage"), text(o, "errorMessage")
	s.min_length, s.max_length = count(o, "minLength"), count(o, "maxLength")
	s.minimum, s.maximum, s.multiple_of = number(o, "minimum"), number(o, "maximum"), number(o, "multipleOf")
	s.exclusive_minimum, s.exclusive_maximum = bound(o, "exclusiveMinimum"), bound(o, "exclusiveMaximum")
	s.min_items, s.max_items, s.unique_items = count(o, "minItems"), count(o, "maxItems"), flag(o, "uniqueItems")
	s.min_properties, s.max_properties = count(o, "minProperties"), count(o, "maxProperties")
	s.deprecation_message, s.markdown_deprecation_message = text(o, "deprecationMessage"), text(o, "markdownDeprecationMessage")
	s.required = texts_of(o, "required", a)
	named(&s.properties, o, "properties", a, depth)
	named(&s.pattern_properties, o, "patternProperties", a, depth)
	s.additional_properties = schema_or_bool(base.js_object_get(o, "additionalProperties"), a, depth)
	s.additional_items = schema_or_bool(base.js_object_get(o, "additionalItems"), a, depth)
	if _, is_list := base.js_object_get(o, "items").(^base.Js_Array); is_list do s.items = schemas(o, "items", a, depth)
	else if one := schema(base.js_object_get(o, "items"), a, depth + 1); one != nil do s.items = one
	s.any_of, s.all_of, s.one_of = schemas(o, "anyOf", a, depth), schemas(o, "allOf", a, depth), schemas(o, "oneOf", a, depth)
	s.not = schema(base.js_object_get(o, "not"), a, depth + 1)
}
