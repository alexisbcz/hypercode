// Ported from vscode/src/vs/platform/jsonschemas/common/jsonContributionRegistry.ts (MIT)
package platform

import "base:runtime"
import "core:strings"
import "hc:base"

// One global instance, see get_json_contribution_registry. Main thread only.
Json_Contribution_Registry :: struct {
	schemas_by_id:                     base.Js_Map(string, ^base.Json_Schema), // keys owned, schemas borrowed
	schema_associations:               base.Js_Map(string, ^[dynamic]string), // uri -> globs, all owned
	on_did_change_schema:              base.Emitter(string),
	on_did_change_schema_associations: base.Emitter(struct{}),
}

@(private = "file")
json_registry: Json_Contribution_Registry

get_json_contribution_registry :: proc() -> ^Json_Contribution_Registry {
	r := &json_registry
	if r.schemas_by_id.entries.allocator.procedure == nil {
		base.js_map_init(&r.schemas_by_id, heap())
		base.js_map_init(&r.schema_associations, heap())
	}
	return r
}

@(private = "file")
normalize_id :: proc(id: string) -> string {
	return id[:len(id) - 1] if strings.has_suffix(id, "#") else id
}

@(private = "file")
remove_schema :: proc(r: ^Json_Contribution_Registry, uri: string) {
	normalized := normalize_id(uri)
	for &e in r.schemas_by_id.entries do if e.live && e.key == normalized {
		key := e.key
		base.js_map_delete(&r.schemas_by_id, key)
		delete(key, heap())
		break
	}
}

// The schema stays owned by the caller and must live until it is replaced or removed. The returned Disposable is upstream's
// optional `store` argument; ignore it to keep the schema.
json_contribution_registry_register_schema :: proc(r: ^Json_Contribution_Registry, uri: string, schema: ^base.Json_Schema) -> base.Disposable {
	normalized := normalize_id(uri)
	if p := base.js_map_get_ptr(&r.schemas_by_id, normalized); p != nil do p^ = schema
	else do base.js_map_set(&r.schemas_by_id, strings.clone(normalized, heap()), schema)
	base.fire(&r.on_did_change_schema, uri)
	owned := new(string, heap())
	owned^ = strings.clone(uri, heap())
	return base.to_disposable(owned, proc(data: rawptr) {
		uri := cast(^string)data
		remove_schema(&json_registry, uri^)
		base.fire(&json_registry.on_did_change_schema, uri^)
		delete(uri^, heap())
		free(uri, heap())
	})
}

@(private = "file")
Association :: struct {
	uri, glob: string,
}

json_contribution_registry_register_schema_association :: proc(r: ^Json_Contribution_Registry, uri, glob: string) -> base.Disposable {
	normalized := normalize_id(uri)
	globs := base.js_map_get(&r.schema_associations, normalized) or_else nil
	if globs == nil {
		globs = new([dynamic]string, heap())
		globs.allocator = heap()
		base.js_map_set(&r.schema_associations, strings.clone(normalized, heap()), globs)
	}
	found := false
	for g in globs do found |= g == glob
	if !found {
		append(globs, strings.clone(glob, heap()))
		base.fire(&r.on_did_change_schema_associations, struct{}{})
	}
	a := new(Association, heap())
	a^ = {strings.clone(normalized, heap()), strings.clone(glob, heap())}
	return base.to_disposable(a, proc(data: rawptr) {
		a := cast(^Association)data
		remove_association(&json_registry, a^)
		delete(a.uri, heap())
		delete(a.glob, heap())
		free(a, heap())
	})
}

@(private = "file")
remove_association :: proc(r: ^Json_Contribution_Registry, a: Association) {
	globs := base.js_map_get(&r.schema_associations, a.uri) or_else nil
	if globs == nil do return
	for g, i in globs do if g == a.glob {
		delete(g, heap())
		ordered_remove(globs, i)
		if len(globs) == 0 {
			for &e in r.schema_associations.entries do if e.live && e.key == a.uri {
				key := e.key
				base.js_map_delete(&r.schema_associations, key)
				delete(key, heap())
				break
			}
			delete(globs^)
			free(globs, heap())
		}
		base.fire(&r.on_did_change_schema_associations, struct{}{})
		return
	}
}

json_contribution_registry_notify_schema_changed :: proc(r: ^Json_Contribution_Registry, uri: string) {
	base.fire(&r.on_did_change_schema, uri)
}

// Borrowed until the next registration.
json_contribution_registry_get_schema_contributions :: proc(r: ^Json_Contribution_Registry) -> ^base.Js_Map(string, ^base.Json_Schema) {
	return &r.schemas_by_id
}

// Borrowed until the next registration.
json_contribution_registry_get_schema_associations :: proc(r: ^Json_Contribution_Registry) -> ^base.Js_Map(string, ^[dynamic]string) {
	return &r.schema_associations
}

// The schema as JSON text, owned by the caller.
json_contribution_registry_get_schema_content :: proc(r: ^Json_Contribution_Registry, uri: string, allocator := context.allocator) -> (content: string, ok: bool) {
	schema := base.js_map_get(&r.schemas_by_id, uri) or_return
	value := json_schema_to_js_value(schema, heap())
	defer base.js_value_destroy(value, heap())
	return base.js_value_stringify(value, allocator = allocator), true
}

json_contribution_registry_has_schema_content :: proc(r: ^Json_Contribution_Registry, uri: string) -> bool {
	return base.js_map_has(&r.schemas_by_id, uri)
}

// Frees the registry's own memory at application exit.
json_contribution_registry_shutdown :: proc() {
	r := &json_registry
	cursor: base.Js_Map_Cursor
	for key in base.js_map_next(&r.schemas_by_id, &cursor) do delete(key, heap())
	cursor = {}
	for key, globs in base.js_map_next(&r.schema_associations, &cursor) {
		delete(key, heap())
		for g in globs do delete(g, heap())
		delete(globs^)
		free(globs, heap())
	}
	base.js_map_destroy(&r.schemas_by_id)
	base.js_map_destroy(&r.schema_associations)
	base.emitter_destroy(&r.on_did_change_schema)
	base.emitter_destroy(&r.on_did_change_schema_associations)
	r^ = {}
}

// ---------------------------------------------------------------------------------------------------------------------
// JSON form of a schema (upstream schemas are JSON objects already)

@(private = "file")
Schema_Writer :: struct {
	o:         ^base.Js_Object,
	allocator: runtime.Allocator,
}

@(private = "file")
put_string :: proc(w: Schema_Writer, key: string, value: Maybe(string)) {
	if v, ok := value.?; ok do base.js_object_set(w.o, key, base.js_string(v, w.allocator))
}

@(private = "file")
put_int :: proc(w: Schema_Writer, key: string, value: Maybe(int)) {
	if v, ok := value.?; ok do base.js_object_set(w.o, key, f64(v))
}

@(private = "file")
put_number :: proc(w: Schema_Writer, key: string, value: Maybe(f64)) {
	if v, ok := value.?; ok do base.js_object_set(w.o, key, v)
}

@(private = "file")
put_bool :: proc(w: Schema_Writer, key: string, value: Maybe(bool)) {
	if v, ok := value.?; ok do base.js_object_set(w.o, key, v)
}

@(private = "file")
put_value :: proc(w: Schema_Writer, key: string, value: base.Js_Value) {
	if value != nil do base.js_object_set(w.o, key, base.js_value_clone(value, w.allocator))
}

@(private = "file")
put_schema :: proc(w: Schema_Writer, key: string, value: ^base.Json_Schema) {
	if value != nil do base.js_object_set(w.o, key, json_schema_to_js_value(value, w.allocator))
}

@(private = "file")
put_schema_or_bool :: proc(w: Schema_Writer, key: string, value: base.Json_Schema_Or_Bool) {
	switch v in value {
	case bool: base.js_object_set(w.o, key, v)
	case ^base.Json_Schema: put_schema(w, key, v)
	}
}

@(private = "file")
put_bound :: proc(w: Schema_Writer, key: string, value: base.Json_Schema_Bound) {
	switch v in value {
	case bool: base.js_object_set(w.o, key, v)
	case f64: base.js_object_set(w.o, key, v)
	}
}

@(private = "file")
put_schemas :: proc(w: Schema_Writer, key: string, value: []^base.Json_Schema) {
	if value == nil do return
	a := base.js_array_create(w.allocator)
	for s in value do append(&a.items, json_schema_to_js_value(s, w.allocator))
	base.js_object_set(w.o, key, a)
}

@(private = "file")
strings_to_js :: proc(value: []string, allocator := context.allocator) -> base.Js_Value {
	a := base.js_array_create(allocator)
	for s in value do append(&a.items, base.js_string(s, allocator))
	return a
}

@(private = "file")
put_strings :: proc(w: Schema_Writer, key: string, value: []string) {
	if value != nil do base.js_object_set(w.o, key, strings_to_js(value, w.allocator))
}

@(private = "file")
put_values :: proc(w: Schema_Writer, key: string, value: []base.Js_Value) {
	if value == nil do return
	a := base.js_array_create(w.allocator)
	for v in value do append(&a.items, base.js_value_clone(v, w.allocator))
	base.js_object_set(w.o, key, a)
}

@(private = "file")
put_schema_map :: proc(w: Schema_Writer, key: string, value: ^base.Js_Map(string, ^base.Json_Schema)) {
	if base.js_map_len(value) == 0 do return
	o := base.js_object_create(w.allocator)
	cursor: base.Js_Map_Cursor
	for name, s in base.js_map_next(value, &cursor) do base.js_object_set(o, name, json_schema_to_js_value(s, w.allocator))
	base.js_object_set(w.o, key, o)
}

// Owned by the caller. The schema must not contain itself.
json_schema_to_js_value :: proc(s: ^base.Json_Schema, allocator := context.allocator) -> base.Js_Value {
	w := Schema_Writer{base.js_object_create(allocator), allocator}
	put_string(w, "id", s.id)
	put_string(w, "$schema", s.schema)
	names := [base.Json_Schema_Type]string {
		.String  = "string",
		.Number  = "number",
		.Integer = "integer",
		.Boolean = "boolean",
		.Null    = "null",
		.Array   = "array",
		.Object  = "object",
	}
	if card(s.type) == 1 {
		for t in s.type do base.js_object_set(w.o, "type", base.js_string(names[t], allocator))
	} else if s.type != {} {
		types := base.js_array_create(allocator)
		for t in s.type do append(&types.items, base.js_string(names[t], allocator))
		base.js_object_set(w.o, "type", types)
	}
	put_string(w, "title", s.title)
	put_value(w, "default", s.default)
	put_schema_map(w, "definitions", &s.definitions)
	put_string(w, "description", s.description)
	put_schema_map(w, "properties", &s.properties)
	put_schema_map(w, "patternProperties", &s.pattern_properties)
	put_schema_or_bool(w, "additionalProperties", s.additional_properties)
	put_int(w, "minProperties", s.min_properties)
	put_int(w, "maxProperties", s.max_properties)
	if base.js_map_len(&s.dependencies) > 0 {
		o := base.js_object_create(allocator)
		cursor: base.Js_Map_Cursor
		for name, d in base.js_map_next(&s.dependencies, &cursor) do switch v in d {
		case ^base.Json_Schema: base.js_object_set(o, name, json_schema_to_js_value(v, allocator))
		case []string: base.js_object_set(o, name, strings_to_js(v, allocator))
		}
		base.js_object_set(w.o, "dependencies", o)
	}
	switch v in s.items {
	case ^base.Json_Schema: put_schema(w, "items", v)
	case []^base.Json_Schema: put_schemas(w, "items", v)
	}
	put_int(w, "minItems", s.min_items)
	put_int(w, "maxItems", s.max_items)
	put_bool(w, "uniqueItems", s.unique_items)
	put_schema_or_bool(w, "additionalItems", s.additional_items)
	put_string(w, "pattern", s.pattern)
	put_int(w, "minLength", s.min_length)
	put_int(w, "maxLength", s.max_length)
	put_number(w, "minimum", s.minimum)
	put_number(w, "maximum", s.maximum)
	put_bound(w, "exclusiveMinimum", s.exclusive_minimum)
	put_bound(w, "exclusiveMaximum", s.exclusive_maximum)
	put_number(w, "multipleOf", s.multiple_of)
	put_strings(w, "required", s.required)
	put_string(w, "$ref", s.ref)
	put_schemas(w, "anyOf", s.any_of)
	put_schemas(w, "allOf", s.all_of)
	put_schemas(w, "oneOf", s.one_of)
	put_schema(w, "not", s.not)
	put_values(w, "enum", s.enum_)
	put_string(w, "format", s.format)
	put_value(w, "const", s.const_)
	put_schema(w, "contains", s.contains)
	put_schema(w, "propertyNames", s.property_names)
	put_values(w, "examples", s.examples)
	put_string(w, "$comment", s.comment)
	put_schema(w, "if", s.if_)
	put_schema(w, "then", s.then_)
	put_schema(w, "else", s.else_)
	put_schema_or_bool(w, "unevaluatedProperties", s.unevaluated_properties)
	put_schema_or_bool(w, "unevaluatedItems", s.unevaluated_items)
	put_int(w, "minContains", s.min_contains)
	put_int(w, "maxContains", s.max_contains)
	put_bool(w, "deprecated", s.deprecated)
	if base.js_map_len(&s.dependent_required) > 0 {
		o := base.js_object_create(allocator)
		cursor: base.Js_Map_Cursor
		for name, required in base.js_map_next(&s.dependent_required, &cursor) do base.js_object_set(o, name, strings_to_js(required, allocator))
		base.js_object_set(w.o, "dependentRequired", o)
	}
	put_schema_map(w, "dependentSchemas", &s.dependent_schemas)
	put_schema_map(w, "$defs", &s.defs)
	put_string(w, "$anchor", s.anchor)
	put_string(w, "$recursiveRef", s.recursive_ref)
	put_string(w, "$recursiveAnchor", s.recursive_anchor)
	put_value(w, "$vocabulary", s.vocabulary)
	put_schemas(w, "prefixItems", s.prefix_items)
	put_string(w, "$dynamicRef", s.dynamic_ref)
	put_string(w, "$dynamicAnchor", s.dynamic_anchor)
	if s.default_snippets != nil {
		a := base.js_array_create(allocator)
		for snippet in s.default_snippets {
			sw := Schema_Writer{base.js_object_create(allocator), allocator}
			put_string(sw, "label", snippet.label)
			put_string(sw, "description", snippet.description)
			put_value(sw, "body", snippet.body)
			put_string(sw, "bodyText", snippet.body_text)
			append(&a.items, base.Js_Value(sw.o))
		}
		base.js_object_set(w.o, "defaultSnippets", a)
	}
	put_string(w, "errorMessage", s.error_message)
	put_string(w, "patternErrorMessage", s.pattern_error_message)
	put_string(w, "deprecationMessage", s.deprecation_message)
	put_string(w, "markdownDeprecationMessage", s.markdown_deprecation_message)
	if severity, ok := s.deprecation_message_severity.?; ok {
		put_string(w, "deprecationMessageSeverity", "warning" if severity == .Warning else "info")
	}
	put_strings(w, "enumDescriptions", s.enum_descriptions)
	put_strings(w, "markdownEnumDescriptions", s.markdown_enum_descriptions)
	put_string(w, "markdownDescription", s.markdown_description)
	put_bool(w, "doNotSuggest", s.do_not_suggest)
	put_string(w, "suggestSortText", s.suggest_sort_text)
	put_bool(w, "allowComments", s.allow_comments)
	put_bool(w, "allowTrailingCommas", s.allow_trailing_commas)
	put_bool(w, "secret", s.secret)
	return w.o
}
