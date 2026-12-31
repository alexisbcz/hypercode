// Ported from vscode/src/vs/platform/theme/common/colorUtils.ts (MIT)
package platform

import "core:fmt"
import "core:strings"
import "hc:base"

Color_Identifier :: string

Color_Transform_Type :: enum u8 {
	Darken,
	Lighten,
	Transparent,
	Opaque,
	One_Of,
	Less_Prominent,
	If_Defined_Then_Else,
	Mix,
	Opacity,
	Theme_Color,
}

// nil is `null`: no colour. A string is a hex colour ("#...") or a colour identifier.
Color_Value :: union {
	string,
	base.Color,
	^Color_Transform,
}

// The fields used depend on `op`. Created by the color_value_* procedures and never freed: defaults live as long as the
// registry.
Color_Transform :: struct {
	op:           Color_Transform_Type,
	value:        Color_Value, // Mix: the first colour
	background:   Color_Value, // Opaque, Less_Prominent; Mix: the colour to mix with
	factor:       f64, // Opacity: the opacity; Mix: the ratio
	transparency: f64, // Less_Prominent
	values:       []Color_Value, // One_Of
	condition:    Color_Identifier, // If_Defined_Then_Else; Theme_Color: the colour
	then, else_:  Color_Value, // If_Defined_Then_Else
}

Color_Defaults :: [Color_Scheme]Color_Value

// nil: no default. A single value applies to every scheme.
Color_Default :: union {
	Color_Defaults,
	string,
	base.Color,
	^Color_Transform,
}

// Strings are borrowed for the life of the registration.
Color_Contribution :: struct {
	id:                  Color_Identifier,
	description:         string,
	defaults:            Color_Default,
	needs_transparency:  bool,
	deprecation_message: string,
}

// `--vscode-editor-background`
as_css_variable_name :: proc(color: Color_Identifier, allocator := context.allocator) -> string {
	out := strings.concatenate({"--vscode-", color}, allocator)
	for &c in transmute([]u8)out do if c == '.' do c = '-'
	return out
}

as_css_variable :: proc(color: Color_Identifier, allocator := context.allocator) -> string {
	return fmt.aprintf("var(%s)", as_css_variable_name(color, context.temp_allocator), allocator = allocator)
}

as_css_variable_with_default :: proc(color: Color_Identifier, default_css_value: string, allocator := context.allocator) -> string {
	return fmt.aprintf("var(%s, %s)", as_css_variable_name(color, context.temp_allocator), default_css_value, allocator = allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Color registry

DEFAULT_COLOR_CONFIG_VALUE :: "default"
WORKBENCH_COLORS_SCHEMA_ID :: "vscode://schemas/workbench-colors"

// One global instance, see get_color_registry. Fill it with register_default_colors. Main thread only.
Color_Registry :: struct {
	on_did_change_schema:    base.Emitter(struct{}),
	colors_by_id:            base.Js_Map(string, Color_Contribution),
	default_color_schema:    base.Json_Schema,
	color_schema:            base.Json_Schema,
	color_reference_schema:  base.Json_Schema,
	reference_enum:          [dynamic]base.Js_Value,
	reference_descriptions:  [dynamic]string,
	schema_delayer:          base.Run_Once_Scheduler,
	schema_registered:       bool,
}

@(private = "file")
color_registry: Color_Registry

get_color_registry :: proc() -> ^Color_Registry {
	r := &color_registry
	if r.colors_by_id.entries.allocator.procedure == nil {
		base.js_map_init(&r.colors_by_id, heap())
		base.js_map_init(&r.color_schema.properties, heap())
		r.default_color_schema = {
			type        = {.String},
			const_      = DEFAULT_COLOR_CONFIG_VALUE,
			description = "Use the default color.",
		}
		r.color_schema.type = {.Object}
		r.color_reference_schema.type = {.String}
		r.reference_enum.allocator = heap()
		r.reference_descriptions.allocator = heap()
	}
	return r
}

// Registers every colour of theme/common/colors and the workbench colours schema. Call once at startup.
register_default_colors :: proc() {
	r := get_color_registry()
	if r.schema_registered do return
	r.schema_registered = true
	register_all_default_colors()
	schemas := get_json_contribution_registry()
	_ = json_contribution_registry_register_schema(schemas, WORKBENCH_COLORS_SCHEMA_ID, &r.color_schema)
	base.run_once_scheduler_init(&r.schema_delayer, nil, proc(_: rawptr) {
		json_contribution_registry_notify_schema_changed(get_json_contribution_registry(), WORKBENCH_COLORS_SCHEMA_ID)
	}, 200)
	base.subscribe(&r.on_did_change_schema, r, proc(data: rawptr, _: struct{}) {
		r := cast(^Color_Registry)data
		if !base.run_once_scheduler_is_scheduled(&r.schema_delayer) do base.run_once_scheduler_schedule(&r.schema_delayer)
	})
}

@(private = "file")
SNIPPET_BODY :: "${1:#ff0000}"

@(private = "file")
free_property_schema :: proc(s: ^base.Json_Schema) {
	color := s.one_of[0]
	body := color.default_snippets[0].body.(string)
	if raw_data(body) != raw_data(string(SNIPPET_BODY)) do delete(body, heap())
	delete(color.default_snippets, heap())
	free(color, heap())
	delete(s.one_of, heap())
	free(s, heap())
}

// Updates the snippets of the colour schema to the colours of the current theme.
color_registry_notify_theme_update :: proc(r: ^Color_Registry, theme: ^Color_Theme) {
	cursor: base.Js_Map_Cursor
	for key in base.js_map_next(&r.colors_by_id, &cursor) {
		color := color_theme_get_color(theme, key).? or_continue
		schema := base.js_map_get(&r.color_schema.properties, key) or_continue
		snippet := &schema.one_of[0].default_snippets[0]
		old := snippet.body.(string)
		if raw_data(old) != raw_data(string(SNIPPET_BODY)) do delete(old, heap())
		hex := base.color_css_format_hex_a(color, true, context.temp_allocator)
		snippet.body = strings.concatenate({"${1:", hex, "}"}, heap())
	}
	base.fire(&r.on_did_change_schema, struct{}{})
}

color_registry_register_color :: proc(
	r: ^Color_Registry,
	id: string,
	defaults: Color_Default,
	description: string,
	needs_transparency := false,
	deprecation_message := "",
) -> Color_Identifier {
	is_new := base.js_map_set(&r.colors_by_id, id, Color_Contribution{id, description, defaults, needs_transparency, deprecation_message})
	color := new(base.Json_Schema, heap())
	color.type = {.String}
	color.format = "color-hex"
	color.default_snippets = make([]base.Json_Schema_Snippet, 1, heap())
	color.default_snippets[0].body = SNIPPET_BODY
	if deprecation_message != "" do color.deprecation_message = deprecation_message
	if needs_transparency {
		color.pattern = "^#(?:(?<rgba>[0-9a-fA-f]{3}[0-9a-eA-E])|(?:[0-9a-fA-F]{6}(?:(?![fF]{2})(?:[0-9a-fA-F]{2}))))?$"
		color.pattern_error_message = "This color must be transparent or it will obscure content"
	}
	property := new(base.Json_Schema, heap())
	property.description = description
	property.one_of = make([]^base.Json_Schema, 2, heap())
	property.one_of[0] = color
	property.one_of[1] = &r.default_color_schema
	if old, ok := base.js_map_get(&r.color_schema.properties, id); ok do free_property_schema(old)
	base.js_map_set(&r.color_schema.properties, id, property)
	if is_new {
		append(&r.reference_enum, base.Js_Value(id))
		append(&r.reference_descriptions, description)
	}
	update_reference_schema(r)
	base.fire(&r.on_did_change_schema, struct{}{})
	return id
}

@(private = "file")
update_reference_schema :: proc(r: ^Color_Registry) {
	r.color_reference_schema.enum_ = r.reference_enum[:]
	r.color_reference_schema.enum_descriptions = r.reference_descriptions[:]
}

color_registry_update_default_color :: proc(r: ^Color_Registry, id: string, defaults: Color_Default) {
	if p := base.js_map_get_ptr(&r.colors_by_id, id); p != nil do p.defaults = defaults
}

color_registry_deregister_color :: proc(r: ^Color_Registry, id: string) {
	base.js_map_delete(&r.colors_by_id, id)
	if schema, ok := base.js_map_delete(&r.color_schema.properties, id); ok do free_property_schema(schema)
	for value, i in r.reference_enum do if value.(string) == id {
		ordered_remove(&r.reference_enum, i)
		ordered_remove(&r.reference_descriptions, i)
		break
	}
	update_reference_schema(r)
	base.fire(&r.on_did_change_schema, struct{}{})
}

// The slice is owned by the caller.
color_registry_get_colors :: proc(r: ^Color_Registry, allocator := context.allocator) -> []Color_Contribution {
	return base.js_map_values(&r.colors_by_id, allocator)
}

color_registry_resolve_default_color :: proc(r: ^Color_Registry, id: Color_Identifier, theme: ^Color_Theme) -> Maybe(base.Color) {
	contribution := base.js_map_get(&r.colors_by_id, id) or_else {}
	switch d in contribution.defaults {
	case Color_Defaults: return resolve_color_value(d[theme.type], theme)
	case string: return resolve_color_value(d, theme)
	case base.Color: return d
	case ^Color_Transform: return execute_transform(d, theme)
	}
	return nil
}

color_registry_get_color_schema :: proc(r: ^Color_Registry) -> ^base.Json_Schema {
	return &r.color_schema
}

color_registry_get_color_reference_schema :: proc(r: ^Color_Registry) -> ^base.Json_Schema {
	return &r.color_reference_schema
}

// Registers with the global registry. `id`, the description and transforms must live as long as the registration.
register_color :: proc(id: string, defaults: Color_Default, description: string, needs_transparency := false, deprecation_message := "") {
	_ = color_registry_register_color(get_color_registry(), id, defaults, description, needs_transparency, deprecation_message)
}

@(private)
color_registry_shutdown :: proc() {
	r := &color_registry
	base.run_once_scheduler_destroy(&r.schema_delayer)
	cursor: base.Js_Map_Cursor
	for _, schema in base.js_map_next(&r.color_schema.properties, &cursor) do free_property_schema(schema)
	base.js_map_destroy(&r.color_schema.properties)
	base.js_map_destroy(&r.colors_by_id)
	delete(r.reference_enum)
	delete(r.reference_descriptions)
	base.emitter_destroy(&r.on_did_change_schema)
	r^ = {}
}

// ---------------------------------------------------------------------------------------------------------------------
// Color functions

execute_transform :: proc(t: ^Color_Transform, theme: ^Color_Theme) -> Maybe(base.Color) {
	color, ok := evaluate_transform(t, theme)
	return color if ok else nil
}

@(private = "file")
evaluate_transform :: proc(t: ^Color_Transform, theme: ^Color_Theme) -> (result: base.Color, ok: bool) {
	switch t.op {
	case .Darken: return base.color_darken(resolve_color_value(t.value, theme).? or_return, t.factor), true
	case .Lighten: return base.color_lighten(resolve_color_value(t.value, theme).? or_return, t.factor), true
	case .Transparent: return base.color_transparent(resolve_color_value(t.value, theme).? or_return, t.factor), true
	case .Opacity:
		c := resolve_color_value(t.value, theme).? or_return
		return base.color_from_rgba(base.rgba_create(f64(c.rgba.r), f64(c.rgba.g), f64(c.rgba.b), t.factor)), true
	case .Mix:
		primary := resolve_color_value(t.value, theme).? or_else base.COLOR_TRANSPARENT
		other := resolve_color_value(t.background, theme).? or_else base.COLOR_TRANSPARENT
		return base.color_mix(primary, other, t.factor), true
	case .Opaque:
		value := resolve_color_value(t.value, theme).? or_return
		background, has_background := resolve_color_value(t.background, theme).?
		return base.color_make_opaque(value, background) if has_background else value, true
	case .One_Of:
		for candidate in t.values do if color, found := resolve_color_value(candidate, theme).?; found do return color, true
	case .If_Defined_Then_Else:
		result, ok = resolve_color_value(t.then if color_theme_defines(theme, t.condition) else t.else_, theme).?
	case .Theme_Color:
		result, ok = color_theme_get_color(theme, t.condition, true, true).?
	case .Less_Prominent:
		from := resolve_color_value(t.value, theme).? or_return
		background, has_background := resolve_color_value(t.background, theme).?
		if !has_background do return base.color_transparent(from, t.factor * t.transparency), true
		if base.color_is_darker_than(from, background) {
			return base.color_transparent(base.color_get_lighter_color(from, background, t.factor), t.transparency), true
		}
		return base.color_transparent(base.color_get_darker_color(from, background, t.factor), t.transparency), true
	}
	return
}

@(private = "file")
transform :: proc(t: Color_Transform) -> ^Color_Transform {
	return new_clone(t, heap())
}

// Upstream: darken, lighten, transparent, ... The prefix keeps them apart from the operations on base.Color.
color_value_darken :: proc(value: Color_Value, factor: f64) -> ^Color_Transform {
	return transform({op = .Darken, value = value, factor = factor})
}

color_value_lighten :: proc(value: Color_Value, factor: f64) -> ^Color_Transform {
	return transform({op = .Lighten, value = value, factor = factor})
}

color_value_transparent :: proc(value: Color_Value, factor: f64) -> ^Color_Transform {
	return transform({op = .Transparent, value = value, factor = factor})
}

color_value_with_opacity :: proc(value: Color_Value, opacity: f64) -> ^Color_Transform {
	return transform({op = .Opacity, value = value, factor = opacity})
}

color_value_opaque :: proc(value, background: Color_Value) -> ^Color_Transform {
	return transform({op = .Opaque, value = value, background = background})
}

color_value_one_of :: proc(values: ..Color_Value) -> ^Color_Transform {
	copy_ := make([]Color_Value, len(values), heap())
	copy(copy_, values)
	return transform({op = .One_Of, values = copy_})
}

color_value_mix :: proc(value, with: Color_Value, ratio: f64 = 0.5) -> ^Color_Transform {
	return transform({op = .Mix, value = value, background = with, factor = ratio})
}

color_value_theme_color :: proc(color: Color_Identifier) -> ^Color_Transform {
	return transform({op = .Theme_Color, condition = color})
}

color_value_if_defined_then_else :: proc(condition: Color_Identifier, then, else_: Color_Value) -> ^Color_Transform {
	return transform({op = .If_Defined_Then_Else, condition = condition, then = then, else_ = else_})
}

color_value_less_prominent :: proc(value, background: Color_Value, factor, transparency: f64) -> ^Color_Transform {
	return transform({op = .Less_Prominent, value = value, background = background, factor = factor, transparency = transparency})
}

resolve_color_value :: proc(value: Color_Value, theme: ^Color_Theme) -> Maybe(base.Color) {
	switch v in value {
	case string:
		if strings.has_prefix(v, "#") do return base.color_from_hex(v)
		return color_theme_get_color(theme, v)
	case base.Color:
		return v
	case ^Color_Transform:
		return execute_transform(v, theme)
	}
	return nil
}
