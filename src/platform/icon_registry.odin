// Ported from vscode/src/vs/platform/theme/common/iconRegistry.ts (MIT)
package platform

import "core:fmt"
import "core:strings"
import "hc:base"

// `font` nil: the default font (codicon). `font_character` is the text to draw, e.g. "\ue030".
Icon_Definition :: struct {
	font:           ^Icon_Font_Contribution,
	font_character: string,
}

Icon_Defaults :: union {
	base.Theme_Icon, // the same as another icon
	Icon_Definition,
}

Icon_Contribution :: struct {
	id:                  string,
	description:         string, // "" when absent
	deprecation_message: string,
	defaults:            Icon_Defaults,
}

Icon_Font_Contribution :: struct {
	id:         string,
	definition: Icon_Font_Definition,
}

Icon_Font_Definition :: struct {
	weight: string, // "" when absent
	style:  string,
	src:    []Icon_Font_Source,
}

Icon_Font_Source :: struct {
	location: base.Uri,
	format:   string,
}

ICONS_SCHEMA_ID :: "vscode://schemas/icons"

FONT_ID_ERROR_MESSAGE :: "The font ID must only contain letters, numbers, underscores and dashes."

// Patterns for the validation of font properties, as JS regular expressions.
FONT_ID_REGEX :: `^([\w_-]+)$`
FONT_STYLE_REGEX :: `^(normal|italic|(oblique[ \w\s-]+))$`
FONT_WEIGHT_REGEX :: `^(normal|bold|lighter|bolder|(\d{0-1000}))$`
FONT_SIZE_REGEX :: `^([\w_.%+-]+)$`
FONT_FORMAT_REGEX :: `^woff|woff2|truetype|opentype|embedded-opentype|svg$`
FONT_COLOR_REGEX :: `^#[0-9a-fA-F]{0,6}$`

// One global instance, see get_icon_registry. Fill it with register_default_icons. Main thread only.
Icon_Registry :: struct {
	on_did_change:          base.Emitter(struct{}),
	icons_by_id:            base.Js_Map(string, ^Icon_Contribution),
	icon_fonts_by_id:       base.Js_Map(string, ^Icon_Font_Contribution),
	icon_schema:            base.Json_Schema,
	icon_reference_schema:  base.Json_Schema,
	reference_enum:         [dynamic]base.Js_Value,
	reference_descriptions: [dynamic]string,
	definition_schema:      base.Json_Schema,
	font_id_schema:         base.Json_Schema,
	font_character_schema:  base.Json_Schema,
	snippets:               [1]base.Json_Schema_Snippet,
	schema_delayer:         base.Run_Once_Scheduler,
	defaults_registered:    bool,
}

@(private = "file")
icon_registry: Icon_Registry

get_icon_registry :: proc() -> ^Icon_Registry {
	r := &icon_registry
	if r.icons_by_id.entries.allocator.procedure != nil do return r
	base.js_map_init(&r.icons_by_id, heap())
	base.js_map_init(&r.icon_fonts_by_id, heap())
	r.reference_enum.allocator = heap()
	r.reference_descriptions.allocator = heap()
	r.font_id_schema = {
		type                  = {.String},
		description           = "The id of the font to use. If not set, the font that is defined first is used.",
		pattern               = FONT_ID_REGEX,
		pattern_error_message = FONT_ID_ERROR_MESSAGE,
	}
	r.font_character_schema = {
		type        = {.String},
		description = "The font character associated with the icon definition.",
	}
	body := base.js_object_create(heap())
	base.js_object_set(body, "fontCharacter", base.js_string("\\\\e030", heap()))
	r.snippets[0].body = body
	r.definition_schema = {
		type                  = {.Object},
		additional_properties = false,
		default_snippets      = r.snippets[:],
	}
	base.js_map_init(&r.definition_schema.properties, heap())
	base.js_map_set(&r.definition_schema.properties, "fontId", &r.font_id_schema)
	base.js_map_set(&r.definition_schema.properties, "fontCharacter", &r.font_character_schema)
	r.icon_schema.type = {.Object}
	base.js_map_init(&r.icon_schema.definitions, heap())
	base.js_map_set(&r.icon_schema.definitions, "icons", &r.definition_schema)
	base.js_map_init(&r.icon_schema.properties, heap())
	r.icon_reference_schema.type = {.String}
	r.icon_reference_schema.pattern = "^[A-Za-z0-9-]+(?:~[A-Za-z]+)?$"
	return r
}

// Common icons of the platform. Registered by register_default_icons.
WIDGET_CLOSE :: base.Theme_Icon{id = "widget-close"}
GOTO_PREVIOUS_LOCATION :: base.Theme_Icon{id = "goto-previous-location"}
GOTO_NEXT_LOCATION :: base.Theme_Icon{id = "goto-next-location"}
SYNCING :: base.Theme_Icon{id = "sync~spin"}
SPINNING_LOADING :: base.Theme_Icon{id = "loading~spin"}

// Registers the Codicon font, the common icons and the icons schema. Call once at startup.
register_default_icons :: proc() {
	r := get_icon_registry()
	if r.defaults_registered do return
	r.defaults_registered = true
	for entry in base.CODICON_FONT_CHARACTERS {
		character := fmt.aprintf("%r", rune(entry.character), allocator = heap())
		_ = icon_registry_register_icon(r, entry.id, Icon_Definition{font_character = character})
		delete(character, heap())
	}
	schemas := get_json_contribution_registry()
	_ = json_contribution_registry_register_schema(schemas, ICONS_SCHEMA_ID, &r.icon_schema)
	base.run_once_scheduler_init(&r.schema_delayer, nil, proc(_: rawptr) {
		json_contribution_registry_notify_schema_changed(get_json_contribution_registry(), ICONS_SCHEMA_ID)
	}, 200)
	base.subscribe(&r.on_did_change, r, proc(data: rawptr, _: struct{}) {
		r := cast(^Icon_Registry)data
		if !base.run_once_scheduler_is_scheduled(&r.schema_delayer) do base.run_once_scheduler_schedule(&r.schema_delayer)
	})
	register_icon(WIDGET_CLOSE.id, base.CODICON_CLOSE, "Icon for the close action in widgets.")
	register_icon(GOTO_PREVIOUS_LOCATION.id, base.CODICON_ARROW_UP, "Icon for goto previous editor location.")
	register_icon(GOTO_NEXT_LOCATION.id, base.CODICON_ARROW_DOWN, "Icon for goto next editor location.")
}

// Follows references until a font character. False for a missing icon or a cycle.
icon_contribution_get_definition :: proc(contribution: ^Icon_Contribution, r: ^Icon_Registry) -> (definition: Icon_Definition, ok: bool) {
	defaults := contribution.defaults
	// A chain longer than the number of icons repeats itself.
	for _ in 0 ..= base.js_map_len(&r.icons_by_id) + 1 do switch d in defaults {
	case Icon_Definition:
		return d, true
	case base.Theme_Icon:
		next := icon_registry_get_icon(r, d.id)
		if next == nil do return
		defaults = next.defaults
	case:
		return
	}
	return
}

@(private = "file")
defaults_clone :: proc(defaults: Icon_Defaults) -> Icon_Defaults {
	switch d in defaults {
	case Icon_Definition:
		return Icon_Definition{d.font, strings.clone(d.font_character, heap())}
	case base.Theme_Icon:
		icon := d
		icon.id = strings.clone(d.id, heap())
		if color, ok := d.color.?; ok do icon.color = base.Theme_Color{strings.clone(color.id, heap())}
		return icon
	}
	return nil
}

@(private = "file")
contribution_free :: proc(c: ^Icon_Contribution) {
	switch d in c.defaults {
	case Icon_Definition:
		delete(d.font_character, heap())
	case base.Theme_Icon:
		delete(d.id, heap())
		if color, ok := d.color.?; ok do delete(color.id, heap())
	}
	delete(c.id, heap())
	delete(c.description, heap())
	delete(c.deprecation_message, heap())
	free(c, heap())
}

@(private = "file")
property_schema_free :: proc(s: ^base.Json_Schema) {
	if text, ok := s.markdown_description.?; ok do delete(text, heap())
	free(s, heap())
}

@(private = "file")
update_reference_schema :: proc(r: ^Icon_Registry) {
	r.icon_reference_schema.enum_ = r.reference_enum[:]
	r.icon_reference_schema.enum_descriptions = r.reference_descriptions[:]
}

// All strings are copied; a font contribution is borrowed. The first registration of an id wins; a later one can only add a
// missing description. The returned icon borrows from the registry.
icon_registry_register_icon :: proc(
	r: ^Icon_Registry,
	id: string,
	defaults: Icon_Defaults,
	description := "",
	deprecation_message := "",
) -> base.Theme_Icon {
	if existing := base.js_map_get(&r.icons_by_id, id) or_else nil; existing != nil {
		if description != "" && existing.description == "" {
			delete(existing.description, heap())
			existing.description = strings.clone(description, heap())
			schema := base.js_map_get(&r.icon_schema.properties, id) or_else nil
			if schema != nil {
				if text, ok := schema.markdown_description.?; ok do delete(text, heap())
				schema.markdown_description = fmt.aprintf("%s $(%s)", description, id, allocator = heap())
			}
			for value, i in r.reference_enum do if value.(string) == id {
				r.reference_descriptions[i] = existing.description
				break
			}
			base.fire(&r.on_did_change, struct{}{})
		}
		return {id = existing.id}
	}
	c := new(Icon_Contribution, heap())
	c^ = {
		id                  = strings.clone(id, heap()),
		description         = strings.clone(description, heap()),
		deprecation_message = strings.clone(deprecation_message, heap()),
		defaults            = defaults_clone(defaults),
	}
	base.js_map_set(&r.icons_by_id, c.id, c)
	schema := new(base.Json_Schema, heap())
	schema.ref = "#/definitions/icons"
	if deprecation_message != "" do schema.deprecation_message = c.deprecation_message
	if description != "" do schema.markdown_description = fmt.aprintf("%s: $(%s)", description, id, allocator = heap())
	base.js_map_set(&r.icon_schema.properties, c.id, schema)
	append(&r.reference_enum, base.Js_Value(c.id))
	append(&r.reference_descriptions, c.description)
	update_reference_schema(r)
	base.fire(&r.on_did_change, struct{}{})
	return {id = c.id}
}

icon_registry_deregister_icon :: proc(r: ^Icon_Registry, id: string) {
	for value, i in r.reference_enum do if value.(string) == id {
		ordered_remove(&r.reference_enum, i)
		ordered_remove(&r.reference_descriptions, i)
		break
	}
	update_reference_schema(r)
	if schema, ok := base.js_map_delete(&r.icon_schema.properties, id); ok do property_schema_free(schema)
	c := base.js_map_delete(&r.icons_by_id, id) or_else nil
	base.fire(&r.on_did_change, struct{}{})
	if c != nil do contribution_free(c)
}

// The slice is owned by the caller, the contributions are borrowed from the registry.
icon_registry_get_icons :: proc(r: ^Icon_Registry, allocator := context.allocator) -> []^Icon_Contribution {
	return base.js_map_values(&r.icons_by_id, allocator)
}

// nil when unknown.
icon_registry_get_icon :: proc(r: ^Icon_Registry, id: string) -> ^Icon_Contribution {
	return base.js_map_get(&r.icons_by_id, id) or_else nil
}

icon_registry_get_icon_schema :: proc(r: ^Icon_Registry) -> ^base.Json_Schema {
	return &r.icon_schema
}

icon_registry_get_icon_reference_schema :: proc(r: ^Icon_Registry) -> ^base.Json_Schema {
	return &r.icon_reference_schema
}

// Copies the definition. The first registration of an id wins. Borrowed until the font is deregistered.
icon_registry_register_icon_font :: proc(r: ^Icon_Registry, id: string, definition: Icon_Font_Definition) -> ^Icon_Font_Contribution {
	if existing := base.js_map_get(&r.icon_fonts_by_id, id) or_else nil; existing != nil do return existing
	c := new(Icon_Font_Contribution, heap())
	c.id = strings.clone(id, heap())
	c.definition = {
		weight = strings.clone(definition.weight, heap()),
		style  = strings.clone(definition.style, heap()),
		src    = make([]Icon_Font_Source, len(definition.src), heap()),
	}
	for s, i in definition.src do c.definition.src[i] = {base.uri_clone(s.location, heap()), strings.clone(s.format, heap())}
	base.js_map_set(&r.icon_fonts_by_id, c.id, c)
	base.fire(&r.on_did_change, struct{}{})
	return c
}

icon_font_definition_destroy :: proc(d: Icon_Font_Definition, allocator := context.allocator) {
	delete(d.weight, allocator)
	delete(d.style, allocator)
	for s in d.src {
		base.uri_destroy(s.location, allocator)
		delete(s.format, allocator)
	}
	delete(d.src, allocator)
}

// No icon may use the font any more.
icon_registry_deregister_icon_font :: proc(r: ^Icon_Registry, id: string) {
	c := base.js_map_delete(&r.icon_fonts_by_id, id) or_else nil
	if c == nil do return
	icon_font_definition_destroy(c.definition, heap())
	delete(c.id, heap())
	free(c, heap())
}

// nil when unknown.
icon_registry_get_icon_font :: proc(r: ^Icon_Registry, id: string) -> ^Icon_Font_Contribution {
	return base.js_map_get(&r.icon_fonts_by_id, id) or_else nil
}

// Owned by the caller.
icon_font_definition_to_js_value :: proc(d: Icon_Font_Definition, allocator := context.allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	if d.weight != "" do base.js_object_set(o, "weight", base.js_string(d.weight, allocator))
	if d.style != "" do base.js_object_set(o, "style", base.js_string(d.style, allocator))
	src := base.js_array_create(allocator)
	for s in d.src {
		item := base.js_object_create(allocator)
		base.js_object_set(item, "format", base.js_string(s.format, allocator))
		base.js_object_set(item, "location", base.uri_to_string(s.location, allocator = allocator))
		append(&src.items, base.Js_Value(item))
	}
	base.js_object_set(o, "src", src)
	return o
}

// Owned by the caller; free with icon_font_definition_destroy.
icon_font_definition_from_js_value :: proc(value: base.Js_Value, allocator := context.allocator) -> (d: Icon_Font_Definition, ok: bool) {
	o := value.(^base.Js_Object) or_return
	src := base.js_object_get(o, "src").(^base.Js_Array) or_return
	for item in src.items {
		source := item.(^base.Js_Object) or_return
		_ = base.js_object_get(source, "format").(string) or_return
		_ = base.js_object_get(source, "location").(string) or_return
	}
	d.weight = strings.clone(base.js_object_get(o, "weight").(string) or_else "", allocator)
	d.style = strings.clone(base.js_object_get(o, "style").(string) or_else "", allocator)
	d.src = make([]Icon_Font_Source, len(src.items), allocator)
	for item, i in src.items {
		source := item.(^base.Js_Object)
		location, _ := base.uri_parse(base.js_object_get(source, "location").(string), allocator = allocator)
		d.src[i] = {location, strings.clone(base.js_object_get(source, "format").(string), allocator)}
	}
	return d, true
}

// Registers with the global registry. See icon_registry_register_icon.
register_icon :: proc(id: string, defaults: Icon_Defaults, description: string, deprecation_message := "") -> base.Theme_Icon {
	return icon_registry_register_icon(get_icon_registry(), id, defaults, description, deprecation_message)
}

// The "-compact" variant of an icon if it exists. The id is borrowed from the registry or, with a modifier, allocated.
get_compact_codicon :: proc(icon: base.Theme_Icon, allocator := context.allocator) -> base.Theme_Icon {
	modifier, has_modifier := base.theme_icon_get_modifier(icon).?
	id := icon.id[:len(icon.id) - len(modifier) - 1] if has_modifier else icon.id
	compact := icon_registry_get_icon(get_icon_registry(), strings.concatenate({id, "-compact"}, context.temp_allocator))
	if compact == nil do return icon
	if !has_modifier do return {compact.id, icon.color}
	return {strings.concatenate({compact.id, "~", modifier}, allocator), icon.color}
}

@(private)
icon_registry_shutdown :: proc() {
	r := &icon_registry
	base.run_once_scheduler_destroy(&r.schema_delayer)
	cursor: base.Js_Map_Cursor
	for _, schema in base.js_map_next(&r.icon_schema.properties, &cursor) do property_schema_free(schema)
	cursor = {}
	for _, c in base.js_map_next(&r.icons_by_id, &cursor) do contribution_free(c)
	cursor = {}
	for id in base.js_map_next(&r.icon_fonts_by_id, &cursor) do icon_registry_deregister_icon_font(r, id)
	base.js_map_destroy(&r.icon_schema.properties)
	base.js_map_destroy(&r.icon_schema.definitions)
	base.js_map_destroy(&r.definition_schema.properties)
	base.js_map_destroy(&r.icons_by_id)
	base.js_map_destroy(&r.icon_fonts_by_id)
	base.js_value_destroy(r.snippets[0].body, heap())
	delete(r.reference_enum)
	delete(r.reference_descriptions)
	base.emitter_destroy(&r.on_did_change)
	r^ = {}
}
