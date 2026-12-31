// Ported from vscode/src/vs/editor/common/config/editorConfigurationSchema.ts (MIT)
//
// The settings themselves are in assets/editor/settings.json, made by scripts/gen/editor_settings.py.
package editor_common

import "base:runtime"
import "core:mem/virtual"
import "core:strings"

import "hc:base"
import "hc:platform"

@(private = "file")
SETTINGS := #load("../../assets/editor/settings.json", string)

@(private = "file")
OS_NAME :: "darwin" when ODIN_OS == .Darwin else "windows" when ODIN_OS == .Windows else "linux"

// What a contribution to the settings page section "Editor" starts from.
EDITOR_CONFIGURATION_ID :: "editor"
EDITOR_CONFIGURATION_TITLE :: "Editor"
EDITOR_CONFIGURATION_ORDER :: 5
EDITOR_CONFIGURATION_SCOPE :: platform.Configuration_Scope.Language_Overridable

@(private = "file")
node: ^platform.Configuration_Node

@(private = "file")
schema_arena: virtual.Arena

// Registers every `editor.*` and `diffEditor.*` setting, for the whole process. Call it once at the start, before the settings
// are read. Main thread only.
register_editor_configuration :: proc() {
	if node != nil do return
	arena := virtual.arena_allocator(&schema_arena)
	node = platform.configuration_node_create(EDITOR_CONFIGURATION_ID, EDITOR_CONFIGURATION_TITLE, EDITOR_CONFIGURATION_ORDER, EDITOR_CONFIGURATION_SCOPE)
	root := base.json_parse_utf8(SETTINGS, nil, allocator = arena).(^base.Js_Object)
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&root.props, &cursor) {
		o := value.(^base.Js_Object)
		property := platform.Configuration_Property_Schema {
			json     = to_schema(o, arena),
			tags     = strings_of(o, "tags", arena),
			keywords = strings_of(o, "keywords", arena),
		}
		if included, ok := field(o, "included").(bool); ok do property.included = included
		if restricted, ok := field(o, "restricted").(bool); ok do property.restricted = restricted
		switch field(o, "scope").(string) or_else "" {
		case "":
		case "window": property.scope = .Window
		case "language-overridable": property.scope = .Language_Overridable
		case: panic("unknown scope in settings.json")
		}
		platform.configuration_node_add_property(node, key, property)
	}
	platform.configuration_registry_register_configuration(platform.get_configuration_registry(), node)
}

// `key` without `editor.`
is_editor_configuration_key :: proc(key: string) -> bool {
	return is_key("editor.", key)
}

// `key` without `diffEditor.`
is_diff_editor_configuration_key :: proc(key: string) -> bool {
	return is_key("diffEditor.", key)
}

@(private = "file")
is_key :: proc(prefix, key: string) -> bool {
	register_editor_configuration()
	return base.js_map_has(&node.properties, strings.concatenate({prefix, key}, context.temp_allocator))
}

// Offers the fonts of the system for `editor.fontFamily` in the settings file. The snippets must live as long as the process.
register_editor_font_configurations :: proc(font_snippets: []base.Json_Schema_Snippet) {
	register_editor_configuration()
	if property, ok := base.js_map_get(&node.properties, "editor.fontFamily"); ok do property.default_snippets = font_snippets
}

// ---- JSON to schemas

// A field of the object for this system.
@(private = "file")
field :: proc(o: ^base.Js_Object, key: string) -> base.Js_Value {
	return for_this_system(base.js_object_get(o, key))
}

@(private = "file")
for_this_system :: proc(value: base.Js_Value) -> base.Js_Value {
	if o, is_object := value.(^base.Js_Object); is_object {
		if by_os, ok := base.js_object_get(o, "$os").(^base.Js_Object); ok do return base.js_object_get(by_os, OS_NAME)
	}
	return value
}

@(private = "file")
strings_of :: proc(o: ^base.Js_Object, key: string, arena: runtime.Allocator) -> []string {
	list, ok := field(o, key).(^base.Js_Array)
	if !ok do return nil
	out := make([]string, len(list.items), arena)
	for item, i in list.items do out[i] = for_this_system(item).(string)
	return out
}

@(private = "file")
text_of :: proc(o: ^base.Js_Object, key: string) -> Maybe(string) {
	text, ok := field(o, key).(string)
	return text if ok else nil
}

@(private = "file")
number_of :: proc(o: ^base.Js_Object, key: string) -> Maybe(f64) {
	number, ok := field(o, key).(f64)
	return number if ok else nil
}

@(private = "file")
type_of_name :: proc(name: string) -> base.Json_Schema_Type {
	switch name {
	case "string": return .String
	case "number": return .Number
	case "integer": return .Integer
	case "boolean": return .Boolean
	case "null": return .Null
	case "array": return .Array
	case "object": return .Object
	}
	panic("unknown type in settings.json")
}

@(private = "file")
to_schemas :: proc(list: ^base.Js_Array, arena: runtime.Allocator) -> []^base.Json_Schema {
	out := make([]^base.Json_Schema, len(list.items), arena)
	for item, i in list.items do out[i] = new_clone(to_schema(item.(^base.Js_Object), arena), arena)
	return out
}

// The fields that settings.json uses.
@(private = "file")
to_schema :: proc(o: ^base.Js_Object, arena: runtime.Allocator) -> (s: base.Json_Schema) {
	#partial switch type in field(o, "type") {
	case string: s.type = {type_of_name(type)}
	case ^base.Js_Array: for item in type.items do s.type += {type_of_name(item.(string))}
	}
	s.default = field(o, "default")
	s.description = text_of(o, "description")
	s.markdown_description = text_of(o, "markdownDescription")
	s.enum_descriptions = strings_of(o, "enumDescriptions", arena)
	s.markdown_enum_descriptions = strings_of(o, "markdownEnumDescriptions", arena)
	s.deprecation_message = text_of(o, "deprecationMessage")
	s.markdown_deprecation_message = text_of(o, "markdownDeprecationMessage")
	s.error_message = text_of(o, "errorMessage")
	s.pattern = text_of(o, "pattern")
	s.format = text_of(o, "format")
	s.minimum = number_of(o, "minimum")
	s.maximum = number_of(o, "maximum")
	if list, ok := field(o, "enum").(^base.Js_Array); ok do s.enum_ = list.items[:]
	if list, ok := field(o, "anyOf").(^base.Js_Array); ok do s.any_of = to_schemas(list, arena)
	#partial switch items in field(o, "items") {
	case ^base.Js_Object: s.items = new_clone(to_schema(items, arena), arena)
	case ^base.Js_Array: s.items = to_schemas(items, arena)
	}
	#partial switch additional in field(o, "additionalProperties") {
	case bool: s.additional_properties = additional
	case ^base.Js_Object: s.additional_properties = new_clone(to_schema(additional, arena), arena)
	}
	if properties, ok := field(o, "properties").(^base.Js_Object); ok {
		base.js_map_init(&s.properties, arena)
		cursor: base.Js_Map_Cursor
		for key, value in base.js_map_next(&properties.props, &cursor) {
			base.js_map_set(&s.properties, key, new_clone(to_schema(value.(^base.Js_Object), arena), arena))
		}
	}
	return
}
