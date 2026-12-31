// Ported from vscode/src/vs/platform/configuration/common/configurationRegistry.ts (MIT)
package platform

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"

Edit_Presentation_Type :: enum u8 {
	None,
	Multiline,
	Singleline,
}

Configuration_Scope :: enum u8 {
	Application = 1, // only in user settings of the default profile
	Machine, // only in user settings of the machine
	Application_Machine,
	Window, // user or workspace settings
	Resource, // user, workspace and folder settings
	Language_Overridable, // resource, and per language
	Machine_Overridable, // machine, and overridable by a workspace
}

// Where a setting or a default comes from. The zero value is the application itself.
Configuration_Source :: struct {
	id:           string,
	display_name: string,
}

// The source of a default value: one for the whole value, or one per "<setting>.<object key>".
Configuration_Default_Value_Source :: struct {
	source: Configuration_Source,
	by_key: base.Js_Map(string, Configuration_Source),
	is_map: bool,
}

Configuration_Section :: struct {
	id:    string,
	title: string,
	order: Maybe(int),
}

// The description of a setting. Everything it points to must live as long as it is registered.
Configuration_Property_Schema :: struct {
	using json:                           base.Json_Schema,
	scope:                                Maybe(Configuration_Scope), // default: the scope of the node
	restricted:                           Maybe(bool), // ignored in untrusted workspaces
	included:                             Maybe(bool), // false: hidden from the settings UI and the schemas
	deprecation_message_show_in_settings: bool,
	tags:                                 []string,
	disallow_configuration_default:       bool, // other sources cannot change the default
	enum_item_labels:                     []string,
	keywords:                             []string,
	edit_presentation:                    Edit_Presentation_Type,
	order:                                Maybe(int),
	layout_overridable:                   bool, // the layout layer can change the value

	// Filled by the registry
	section:                              Configuration_Section,
	default_default_value:                base.Js_Value, // the default as it was declared
	source:                               Configuration_Source,
	default_value_source:                 ^Configuration_Default_Value_Source, // borrowed; nil for the declared default
	owned_default:                        base.Js_Value, // owned by the registry when `default` points to it
}

// A group of settings, a page section of the settings UI. Owned by its creator.
Configuration_Node :: struct {
	id:                    string,
	order:                 Maybe(int),
	type:                  string,
	title:                 string,
	description:           string,
	properties:            base.Js_Map(string, ^Configuration_Property_Schema), // keys borrowed
	all_of:                []^Configuration_Node,
	scope:                 Maybe(Configuration_Scope),
	source:                Configuration_Source,
	restricted_properties: []string,
	owned:                 [dynamic]^Configuration_Property_Schema, // see configuration_node_add_property
}

// An empty node on the heap.
configuration_node_create :: proc(id: string, title := "", order: Maybe(int) = nil, scope: Maybe(Configuration_Scope) = nil) -> ^Configuration_Node {
	n := new(Configuration_Node, heap())
	n^ = {id = id, title = title, order = order, scope = scope, type = "object"}
	base.js_map_init(&n.properties, heap())
	n.owned.allocator = heap()
	return n
}

// Must be deregistered.
configuration_node_destroy :: proc(n: ^Configuration_Node) {
	for p in n.owned do free(p, heap())
	delete(n.owned)
	base.js_map_destroy(&n.properties)
	free(n, heap())
}

// Copies the schema (not what it points to) into memory that the node owns.
configuration_node_add_property :: proc(n: ^Configuration_Node, key: string, schema: Configuration_Property_Schema) -> ^Configuration_Property_Schema {
	p := new_clone(schema, heap())
	append(&n.owned, p)
	base.js_map_set(&n.properties, intern(key), p)
	return p
}

// Changed defaults. Registrations are identified by pointer: keep it alive and unchanged until it is deregistered.
Configuration_Defaults :: struct {
	overrides: ^base.Js_Object, // setting id, or "[language]" with an object of settings
	source:    Configuration_Source,
}

Configuration_Delta :: struct {
	removed_defaults:       []^Configuration_Defaults,
	removed_configurations: []^Configuration_Node,
	added_defaults:         []^Configuration_Defaults,
	added_configurations:   []^Configuration_Node,
}

@(private = "file")
Default_Override :: struct {
	value:  base.Js_Value, // borrowed from the registration
	source: Configuration_Source,
}

Configuration_Default_Override_Value :: struct {
	value:  base.Js_Value,
	source: ^Configuration_Default_Value_Source,
}

@(private = "file")
Default_Overrides :: struct {
	overrides: [dynamic]Default_Override,
	value:     base.Js_Value, // merged, owned
	source:    ^Configuration_Default_Value_Source, // owned; nil: no value
}

Settings_Schema_Kind :: enum u8 {
	All,
	Application,
	Application_Machine,
	Machine,
	Machine_Overridable,
	Window,
	Resource,
}

RESOURCE_LANGUAGE_SETTINGS_SCHEMA_ID :: "vscode://schemas/settings/resourceLanguage"
CONFIGURATION_DEFAULTS_SCHEMA_ID :: "vscode://schemas/settings/configurationDefaults"
OVERRIDE_PROPERTY_PATTERN :: `^(\[([^\]]+)\])+$`

// Borrowed for the call.
Configuration_Registry_Update :: struct {
	properties:         []string,
	defaults_overrides: bool,
}

// One global instance, see get_configuration_registry. Main thread only.
Configuration_Registry :: struct {
	on_did_schema_change:              base.Emitter(struct{}),
	on_did_update_configuration:       base.Emitter(Configuration_Registry_Update),
	registered_defaults:               [dynamic]^Configuration_Defaults,
	defaults_overrides:                base.Js_Map(string, ^Default_Overrides),
	default_language_overrides_node:   ^Configuration_Node,
	contributors:                      [dynamic]^Configuration_Node,
	properties:                        base.Js_Map(string, ^Configuration_Property_Schema),
	excluded_properties:               base.Js_Map(string, ^Configuration_Property_Schema),
	resource_language_settings_schema: base.Json_Schema,
	override_identifiers:              base.Js_Set(string),
	override_identifier_schemas:       base.Js_Map(string, ^Configuration_Property_Schema), // by "[identifier]", owned
	override_pattern_schema:           base.Json_Schema,
	settings_schemas:                  [Settings_Schema_Kind]base.Json_Schema, // upstream's allSettings, applicationSettings, ...
	initialized:                       bool,
}

@(private = "file")
configuration_registry: Configuration_Registry

get_configuration_registry :: proc() -> ^Configuration_Registry {
	r := &configuration_registry
	if r.initialized do return r
	r.initialized = true
	r.registered_defaults.allocator = heap()
	r.contributors.allocator = heap()
	base.js_map_init(&r.defaults_overrides, heap())
	base.js_map_init(&r.properties, heap())
	base.js_map_init(&r.excluded_properties, heap())
	base.js_set_init(&r.override_identifiers, heap())
	base.js_map_init(&r.override_identifier_schemas, heap())
	r.default_language_overrides_node = configuration_node_create("defaultOverrides", "Default Language Configuration Overrides")
	append(&r.contributors, r.default_language_overrides_node)
	r.resource_language_settings_schema.additional_properties = true
	r.resource_language_settings_schema.allow_trailing_commas = true
	r.resource_language_settings_schema.allow_comments = true
	base.js_map_init(&r.resource_language_settings_schema.properties, heap())
	r.override_pattern_schema = {
		type          = {.Object},
		description   = "Configure editor settings to be overridden for a language.",
		error_message = "This setting does not support per-language configuration.",
		ref           = RESOURCE_LANGUAGE_SETTINGS_SCHEMA_ID,
	}
	for &s in r.settings_schemas {
		base.js_map_init(&s.properties, heap())
		base.js_map_init(&s.pattern_properties, heap())
		base.js_map_set(&s.pattern_properties, OVERRIDE_PROPERTY_PATTERN, &r.override_pattern_schema)
	}
	publish_schema(r)
	return r
}

@(private)
configuration_registry_shutdown :: proc() {
	r := &configuration_registry
	if !r.initialized do return
	cursor: base.Js_Map_Cursor
	for _, p in base.js_map_next(&r.properties, &cursor) do release_default(p)
	cursor = {}
	for _, p in base.js_map_next(&r.excluded_properties, &cursor) do release_default(p)
	cursor = {}
	for _, o in base.js_map_next(&r.defaults_overrides, &cursor) do default_overrides_free(o)
	cursor = {}
	for _, s in base.js_map_next(&r.override_identifier_schemas, &cursor) {
		release_default(s)
		free(s, heap())
	}
	for p in r.default_language_overrides_node.owned do delete(p.description.? or_else "", heap())
	configuration_node_destroy(r.default_language_overrides_node)
	delete(r.registered_defaults)
	delete(r.contributors)
	base.js_map_destroy(&r.defaults_overrides)
	base.js_map_destroy(&r.properties)
	base.js_map_destroy(&r.excluded_properties)
	base.js_set_destroy(&r.override_identifiers)
	base.js_map_destroy(&r.override_identifier_schemas)
	base.js_map_destroy(&r.resource_language_settings_schema.properties)
	for &s in r.settings_schemas {
		base.js_map_destroy(&s.properties)
		base.js_map_destroy(&s.pattern_properties)
	}
	base.emitter_destroy(&r.on_did_schema_change)
	base.emitter_destroy(&r.on_did_update_configuration)
	r^ = {}
}

@(private = "file")
publish_schema :: proc(r: ^Configuration_Registry) {
	s := &r.resource_language_settings_schema
	registration := json_contribution_registry_register_schema(get_json_contribution_registry(), RESOURCE_LANGUAGE_SETTINGS_SCHEMA_ID, s)
	_ = registration // stays for the life of the process
}

@(private = "file")
notify :: proc(r: ^Configuration_Registry, bucket: ^base.Js_Set(string), defaults_overrides := false) {
	base.fire(&r.on_did_schema_change, struct{}{})
	properties := base.js_set_items(bucket, context.temp_allocator)
	base.fire(&r.on_did_update_configuration, Configuration_Registry_Update{properties, defaults_overrides})
}

@(private = "file")
bucket_create :: proc() -> (bucket: base.Js_Set(string)) {
	base.js_set_init(&bucket, heap())
	return
}

// The settings schema that applies to a kind of settings file. Borrowed.
configuration_registry_get_settings_schema :: proc(r: ^Configuration_Registry, kind: Settings_Schema_Kind) -> ^base.Json_Schema {
	return &r.settings_schemas[kind]
}

// Properties that validate_property refuses are removed from the node.
configuration_registry_register_configuration :: proc(r: ^Configuration_Registry, configuration: ^Configuration_Node, validate := true) -> ^Configuration_Node {
	configuration_registry_register_configurations(r, {configuration}, validate)
	return configuration
}

configuration_registry_register_configurations :: proc(r: ^Configuration_Registry, configurations: []^Configuration_Node, validate := true) {
	bucket := bucket_create()
	defer base.js_set_destroy(&bucket)
	register_nodes(r, configurations, validate, &bucket)
	publish_schema(r)
	notify(r, &bucket)
}

configuration_registry_deregister_configurations :: proc(r: ^Configuration_Registry, configurations: []^Configuration_Node) {
	bucket := bucket_create()
	defer base.js_set_destroy(&bucket)
	deregister_nodes(r, configurations, &bucket)
	publish_schema(r)
	notify(r, &bucket)
}

configuration_registry_update_configurations :: proc(r: ^Configuration_Registry, add, remove: []^Configuration_Node) {
	bucket := bucket_create()
	defer base.js_set_destroy(&bucket)
	deregister_nodes(r, remove, &bucket)
	register_nodes(r, add, false, &bucket)
	publish_schema(r)
	notify(r, &bucket)
}

configuration_registry_register_default_configurations :: proc(r: ^Configuration_Registry, defaults: []^Configuration_Defaults) {
	bucket := bucket_create()
	defer base.js_set_destroy(&bucket)
	register_defaults(r, defaults, &bucket)
	notify(r, &bucket, true)
}

configuration_registry_deregister_default_configurations :: proc(r: ^Configuration_Registry, defaults: []^Configuration_Defaults) {
	bucket := bucket_create()
	defer base.js_set_destroy(&bucket)
	deregister_defaults(r, defaults, &bucket)
	notify(r, &bucket, true)
}

configuration_registry_delta_configuration :: proc(r: ^Configuration_Registry, delta: Configuration_Delta) {
	bucket := bucket_create()
	defer base.js_set_destroy(&bucket)
	if len(delta.removed_defaults) > 0 do deregister_defaults(r, delta.removed_defaults, &bucket)
	if len(delta.added_defaults) > 0 do register_defaults(r, delta.added_defaults, &bucket)
	if len(delta.removed_configurations) > 0 do deregister_nodes(r, delta.removed_configurations, &bucket)
	if len(delta.added_configurations) > 0 do register_nodes(r, delta.added_configurations, false, &bucket)
	notify(r, &bucket, len(delta.removed_defaults) > 0 || len(delta.added_defaults) > 0)
}

// Call after changing a registered schema, e.g. its enum.
configuration_registry_notify_configuration_schema_updated :: proc(r: ^Configuration_Registry) {
	base.fire(&r.on_did_schema_change, struct{}{})
}

// Declares language ids that can have settings of their own.
configuration_registry_register_override_identifiers :: proc(r: ^Configuration_Registry, identifiers: []string) {
	register_override_identifiers(r, identifiers)
	base.fire(&r.on_did_schema_change, struct{}{})
}

// Borrowed until the next registration.
configuration_registry_get_configurations :: proc(r: ^Configuration_Registry) -> []^Configuration_Node {
	return r.contributors[:]
}

configuration_registry_get_configuration_properties :: proc(r: ^Configuration_Registry) -> ^base.Js_Map(string, ^Configuration_Property_Schema) {
	return &r.properties
}

configuration_registry_get_excluded_configuration_properties :: proc(r: ^Configuration_Registry) -> ^base.Js_Map(string, ^Configuration_Property_Schema) {
	return &r.excluded_properties
}

configuration_registry_get_registered_default_configurations :: proc(r: ^Configuration_Registry) -> []^Configuration_Defaults {
	return r.registered_defaults[:]
}

// The merged defaults by setting. The map is owned by the caller, its content borrowed.
configuration_registry_get_configuration_defaults_overrides :: proc(
	r: ^Configuration_Registry,
	allocator := context.allocator,
) -> (
	result: base.Js_Map(string, Configuration_Default_Override_Value),
) {
	base.js_map_init(&result, allocator)
	cursor: base.Js_Map_Cursor
	for key, o in base.js_map_next(&r.defaults_overrides, &cursor) {
		if o.source != nil do base.js_map_set(&result, key, Configuration_Default_Override_Value{o.value, o.source})
	}
	return
}

@(private = "file")
default_value_free :: proc(o: ^Default_Overrides) {
	base.js_value_destroy(o.value, heap())
	o.value = nil
	if o.source == nil do return
	base.js_map_destroy(&o.source.by_key)
	free(o.source, heap())
	o.source = nil
}

@(private = "file")
default_overrides_free :: proc(o: ^Default_Overrides) {
	default_value_free(o)
	delete(o.overrides)
	free(o, heap())
}

@(private = "file")
register_defaults :: proc(r: ^Configuration_Registry, defaults: []^Configuration_Defaults, bucket: ^base.Js_Set(string)) {
	append(&r.registered_defaults, ..defaults)
	identifiers := make([dynamic]string, context.temp_allocator)
	for d in defaults {
		cursor: base.Js_Map_Cursor
		for name, value in base.js_map_next(&d.overrides.props, &cursor) {
			key := intern(name)
			base.js_set_add(bucket, key)
			o := base.js_map_get(&r.defaults_overrides, key) or_else nil
			if o == nil {
				o = new(Default_Overrides, heap())
				o.overrides.allocator = heap()
				base.js_map_set(&r.defaults_overrides, key, o)
			}
			append(&o.overrides, Default_Override{value, d.source})
			if is_override_property(key) {
				merge_for_override_identifier(o, value, d.source) or_continue
				update_default_override_property(r, key, o, d.source)
				append(&identifiers, ..override_identifiers_from_key(key, context.temp_allocator))
			} else {
				merge_for_property(r, o, key, value, d.source) or_continue
				if property := base.js_map_get(&r.properties, key) or_else nil; property != nil {
					update_property_default_value(r, key, property)
					update_schema(r, key, property)
				}
			}
		}
	}
	register_override_identifiers(r, identifiers[:])
}

@(private = "file")
deregister_defaults :: proc(r: ^Configuration_Registry, defaults: []^Configuration_Defaults, bucket: ^base.Js_Set(string)) {
	for d in defaults do if i, found := slice.linear_search(r.registered_defaults[:], d); found do ordered_remove(&r.registered_defaults, i)
	for d in defaults {
		cursor: base.Js_Map_Cursor
		for name, value in base.js_map_next(&d.overrides.props, &cursor) {
			key := intern(name)
			o := base.js_map_get(&r.defaults_overrides, key) or_else nil
			if o == nil do continue
			index := -1
			for x, i in o.overrides {
				if x.source.id == d.source.id if d.source.id != "" else js_strict_equals(x.value, value) {
					index = i
					break
				}
			}
			if index < 0 do continue
			ordered_remove(&o.overrides, index)
			default_value_free(o)
			if is_override_property(key) {
				for x in o.overrides do merge_for_override_identifier(o, x.value, x.source)
				merged, _ := o.value.(^base.Js_Object)
				if merged != nil && base.js_map_len(&merged.props) > 0 {
					update_default_override_property(r, key, o, d.source)
				} else {
					base.js_map_delete(&r.defaults_overrides, key)
					remove_default_override_property(r, key)
					default_overrides_free(o)
				}
			} else {
				for x in o.overrides do merge_for_property(r, o, key, x.value, x.source)
				if len(o.overrides) == 0 {
					base.js_map_delete(&r.defaults_overrides, key)
				}
				if property := base.js_map_get(&r.properties, key) or_else nil; property != nil {
					update_property_default_value(r, key, property)
					update_schema(r, key, property)
				}
				if len(o.overrides) == 0 do default_overrides_free(o)
			}
			base.js_set_add(bucket, key)
		}
	}
	update_override_property_pattern_key(r)
}

@(private = "file")
remove_default_override_property :: proc(r: ^Configuration_Registry, key: string) {
	node := r.default_language_overrides_node
	p := base.js_map_delete(&node.properties, key) or_else nil
	base.js_map_delete(&r.properties, key)
	if p == nil do return
	if i, found := slice.linear_search(node.owned[:], p); found do ordered_remove(&node.owned, i)
	delete(p.description.? or_else "", heap())
	release_default(p)
	free(p, heap())
}

@(private = "file")
update_default_override_property :: proc(r: ^Configuration_Registry, key: string, o: ^Default_Overrides, source: Configuration_Source) {
	node := r.default_language_overrides_node
	property := base.js_map_get(&node.properties, key) or_else nil
	if property == nil {
		property = configuration_node_add_property(node, key, {
			type        = {.Object},
			description = fmt.aprintf("Configure settings to be overridden for %s.", get_language_tag_setting_plain_key(key, context.temp_allocator), allocator = heap()),
			ref         = RESOURCE_LANGUAGE_SETTINGS_SCHEMA_ID,
			section     = {node.id, node.title, node.order},
		})
	}
	property.default = o.value
	property.default_default_value = o.value
	property.source = source
	property.default_value_source = o.source
	base.js_map_set(&r.properties, key, property)
}

@(private = "file")
ensure_source :: proc(o: ^Default_Overrides) -> ^Configuration_Default_Value_Source {
	if o.source == nil {
		o.source = new(Configuration_Default_Value_Source, heap())
		base.js_map_init(&o.source.by_key, heap())
	}
	return o.source
}

@(private = "file")
merge_for_override_identifier :: proc(o: ^Default_Overrides, configuration_value: base.Js_Value, value_source: Configuration_Source) -> bool {
	object := configuration_value.(^base.Js_Object) or_return
	source := ensure_source(o)
	source.is_map = true
	if o.value == nil do o.value = base.js_object_create(heap())
	merged := o.value.(^base.Js_Object)
	cursor: base.Js_Map_Cursor
	for property_key, property_value in base.js_map_next(&object.props, &cursor) {
		new_object, is_new_object := property_value.(^base.Js_Object)
		existing := base.js_object_get(merged, property_key)
		existing_object, is_existing_object := existing.(^base.Js_Object)
		if is_new_object && (existing == nil || is_existing_object) {
			// If the default value is an object, merge the objects and store the source of each keys
			if existing == nil {
				existing_object = base.js_object_create(heap())
				base.js_object_set(merged, property_key, existing_object)
			}
			inner: base.Js_Map_Cursor
			for object_key, v in base.js_map_next(&new_object.props, &inner) {
				base.js_object_set(existing_object, object_key, base.js_value_clone(v, heap()))
				if value_source.id != "" do base.js_map_set(&source.by_key, intern(fmt.tprintf("%s.%s", property_key, object_key)), value_source)
			}
		} else {
			// Primitive values are overridden
			base.js_object_set(merged, property_key, base.js_value_clone(property_value, heap()))
			if value_source.id != "" do base.js_map_set(&source.by_key, intern(property_key), value_source)
			else do base.js_map_delete(&source.by_key, property_key)
		}
	}
	return true
}

@(private = "file")
merge_for_property :: proc(r: ^Configuration_Registry, o: ^Default_Overrides, property_key: string, value: base.Js_Value, value_source: Configuration_Source) -> bool {
	property := base.js_map_get(&r.properties, property_key) or_else nil
	existing := o.value
	if existing == nil && property != nil do existing = property.default_default_value
	new_object, is_new_object := value.(^base.Js_Object)
	existing_object, is_existing_object := existing.(^base.Js_Object)
	is_object_setting := is_new_object && (property != nil && property.type == {.Object} || property == nil && (existing == nil || is_existing_object))
	if !is_object_setting {
		merged := base.js_value_clone(value, heap())
		default_value_free(o)
		o.value = merged
		ensure_source(o).source = value_source
		return true
	}
	// If the default value is an object, merge the objects and store the source of each keys
	if o.source != nil && !o.source.is_map {
		fmt.eprintln("defaultValueSource is not a Map")
		return false
	}
	merged := base.js_value_clone(existing, heap()).(^base.Js_Object) if is_existing_object else base.js_object_create(heap())
	_ = existing_object
	source := ensure_source(o)
	source.is_map = true
	cursor: base.Js_Map_Cursor
	for object_key, v in base.js_map_next(&new_object.props, &cursor) {
		base.js_object_set(merged, object_key, base.js_value_clone(v, heap()))
		if value_source.id != "" do base.js_map_set(&source.by_key, intern(fmt.tprintf("%s.%s", property_key, object_key)), value_source)
	}
	base.js_value_destroy(o.value, heap())
	o.value = merged
	return true
}

@(private = "file")
register_override_identifiers :: proc(r: ^Configuration_Registry, identifiers: []string) {
	for identifier in identifiers do base.js_set_add(&r.override_identifiers, intern(identifier))
	update_override_property_pattern_key(r)
}

@(private = "file")
register_nodes :: proc(r: ^Configuration_Registry, configurations: []^Configuration_Node, validate: bool, bucket: ^base.Js_Set(string)) {
	register_json :: proc(r: ^Configuration_Registry, node: ^Configuration_Node) {
		cursor: base.Js_Map_Cursor
		for key, property in base.js_map_next(&node.properties, &cursor) do update_schema(r, key, property)
		for child in node.all_of do register_json(r, child)
	}
	for node in configurations {
		validate_and_register_properties(r, node, validate, node.source, node.restricted_properties, .Window, bucket)
		append(&r.contributors, node)
		register_json(r, node)
	}
}

@(private = "file")
deregister_nodes :: proc(r: ^Configuration_Registry, configurations: []^Configuration_Node, bucket: ^base.Js_Set(string)) {
	deregister :: proc(r: ^Configuration_Registry, node: ^Configuration_Node, bucket: ^base.Js_Set(string)) {
		cursor: base.Js_Map_Cursor
		for key, property in base.js_map_next(&node.properties, &cursor) {
			base.js_set_add(bucket, intern(key))
			base.js_map_delete(&r.properties, key)
			remove_from_schema(r, key, property)
			release_default(property)
		}
		for child in node.all_of do deregister(r, child, bucket)
	}
	for node in configurations {
		deregister(r, node, bucket)
		if i, found := slice.linear_search(r.contributors[:], node); found do ordered_remove(&r.contributors, i)
	}
}

@(private = "file")
validate_and_register_properties :: proc(
	r: ^Configuration_Registry,
	node: ^Configuration_Node,
	validate: bool,
	source: Configuration_Source,
	restricted_properties: []string,
	parent_scope: Configuration_Scope,
	bucket: ^base.Js_Set(string),
) {
	scope := node.scope.? or_else parent_scope
	cursor: base.Js_Map_Cursor
	for name, property in base.js_map_next(&node.properties, &cursor) {
		key := intern(name)
		property.section = {node.id, node.title, node.order}
		if validate {
			if message, bad := validate_property(key, context.temp_allocator); bad {
				_ = message
				base.js_map_delete(&node.properties, key)
				continue
			}
		}
		property.source = source
		// update default value
		property.default_default_value = property.default
		update_property_default_value(r, key, property)
		// update scope
		if is_override_property(key) {
			property.scope = nil // No scope for overridable properties `[${identifier}]`
		} else {
			if property.scope == nil do property.scope = scope
			if property.restricted == nil do property.restricted = slice.contains(restricted_properties, key)
		}
		if included, set := property.included.?; set && !included {
			base.js_map_set(&r.excluded_properties, key, property)
			base.js_map_delete(&node.properties, key)
		} else {
			base.js_set_add(bucket, key)
			base.js_map_set(&r.properties, key, property)
			// If not set, default deprecation_message to the markdown source
			if (property.deprecation_message.? or_else "") == "" && property.markdown_deprecation_message != nil {
				property.deprecation_message = property.markdown_deprecation_message
			}
		}
	}
	for child in node.all_of do validate_and_register_properties(r, child, validate, source, restricted_properties, scope, bucket)
}

@(private = "file")
schema_kind :: proc(scope: Configuration_Scope) -> Settings_Schema_Kind {
	switch scope {
	case .Application: return .Application
	case .Machine: return .Machine
	case .Application_Machine: return .Application_Machine
	case .Machine_Overridable: return .Machine_Overridable
	case .Window: return .Window
	case .Resource, .Language_Overridable: return .Resource
	}
	return .Window
}

@(private = "file")
update_schema :: proc(r: ^Configuration_Registry, key: string, property: ^Configuration_Property_Schema) {
	stable := intern(key)
	base.js_map_set(&r.settings_schemas[.All].properties, stable, &property.json)
	scope, ok := property.scope.?
	if !ok do return
	base.js_map_set(&r.settings_schemas[schema_kind(scope)].properties, stable, &property.json)
	if scope == .Language_Overridable do base.js_map_set(&r.resource_language_settings_schema.properties, stable, &property.json)
}

@(private = "file")
remove_from_schema :: proc(r: ^Configuration_Registry, key: string, property: ^Configuration_Property_Schema) {
	base.js_map_delete(&r.settings_schemas[.All].properties, key)
	scope, ok := property.scope.?
	if !ok do return
	base.js_map_delete(&r.settings_schemas[schema_kind(scope)].properties, key)
	if scope == .Resource || scope == .Language_Overridable do base.js_map_delete(&r.resource_language_settings_schema.properties, key)
}

@(private = "file")
update_override_property_pattern_key :: proc(r: ^Configuration_Registry) {
	cursor: base.Js_Map_Cursor
	for identifier in base.js_set_next(&r.override_identifiers, &cursor) {
		key := intern(fmt.tprintf("[%s]", identifier))
		property := base.js_map_get(&r.override_identifier_schemas, key) or_else nil
		if property == nil {
			property = new(Configuration_Property_Schema, heap())
			property.json = r.override_pattern_schema
			base.js_map_set(&r.override_identifier_schemas, key, property)
		}
		update_property_default_value(r, key, property)
		for &s in r.settings_schemas do base.js_map_set(&s.properties, key, &property.json)
	}
}

@(private = "file")
release_default :: proc(property: ^Configuration_Property_Schema) {
	base.js_value_destroy(property.owned_default, heap())
	property.owned_default = nil
	property.default = property.default_default_value
	property.default_value_source = nil
}

@(private = "file")
update_property_default_value :: proc(r: ^Configuration_Registry, key: string, property: ^Configuration_Property_Schema) {
	release_default(property)
	o := base.js_map_get(&r.defaults_overrides, key) or_else nil
	// Other sources cannot change the default of a property that disallows it.
	if o != nil && o.value != nil {
		has_source := o.source != nil && (o.source.is_map || o.source.source.id != "")
		if !property.disallow_configuration_default || !has_source || o.source.source.id == "experiments" {
			property.owned_default = base.js_value_clone(o.value, heap())
			property.default = property.owned_default
			property.default_value_source = o.source
			return
		}
	}
	if property.default == nil {
		property.owned_default = get_default_value(property.type, heap())
		property.default = property.owned_default
	}
}

// Whether the key is "[a]", "[a][b]", ...
is_override_property :: proc(key: string) -> bool {
	if key == "" do return false
	i := 0
	for i < len(key) {
		if key[i] != '[' do return false
		end := strings.index_byte(key[i:], ']')
		if end < 2 do return false
		i += end + 1
	}
	return true
}

// The slice is allocated, the identifiers are slices of the key. Without duplicates.
override_identifiers_from_key :: proc(key: string, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	if !is_override_property(key) do return out[:]
	rest := key
	for rest != "" {
		end := strings.index_byte(rest, ']')
		identifier := base.text_trim(rest[1:end])
		rest = rest[end + 1:]
		if identifier != "" && !slice.contains(out[:], identifier) do append(&out, identifier)
	}
	return out[:]
}

// "[a][b]", owned by the caller.
key_from_override_identifiers :: proc(identifiers: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for identifier in identifiers do fmt.sbprintf(&b, "[%s]", identifier)
	return strings.to_string(b)
}

// The default of a setting that declares none. A schema with several types has no first one here: boolean, number, string,
// array and object are tried in this order (upstream takes the first type that is written down).
get_default_value :: proc(type: bit_set[base.Json_Schema_Type;u8], allocator := context.allocator) -> base.Js_Value {
	switch {
	case .Boolean in type: return false
	case .Integer in type || .Number in type: return f64(0)
	case .String in type: return base.js_string("", allocator)
	case .Array in type: return base.js_array_create(allocator)
	case .Object in type: return base.js_object_create(allocator)
	}
	return base.Js_Null{}
}

// Why a setting cannot be registered.
validate_property :: proc(property: string, allocator := context.allocator) -> (message: string, invalid: bool) {
	if base.text_trim(property) == "" do return strings.clone("Cannot register an empty property", allocator), true
	if is_override_property(property) {
		return fmt.aprintf("Cannot register '%s'. This matches property pattern '\\\\[.*\\\\]$' for describing language specific editor settings. Use 'configurationDefaults' contribution.", property, allocator = allocator), true
	}
	if base.js_map_has(&get_configuration_registry().properties, property) {
		return fmt.aprintf("Cannot register '%s'. This property is already registered.", property, allocator = allocator), true
	}
	return "", false
}

Configuration_Scope_Entry :: struct {
	key:   string,
	scope: Maybe(Configuration_Scope),
}

// Owned by the caller; the keys are borrowed.
get_scopes :: proc(allocator := context.allocator) -> []Configuration_Scope_Entry {
	out := make([dynamic]Configuration_Scope_Entry, allocator)
	cursor: base.Js_Map_Cursor
	for key, property in base.js_map_next(&get_configuration_registry().properties, &cursor) do append(&out, Configuration_Scope_Entry{key, property.scope})
	append(&out, Configuration_Scope_Entry{"launch", .Resource}, Configuration_Scope_Entry{"task", .Resource})
	return out[:]
}

// Every property of the nodes and their children. The map is owned by the caller.
get_all_configuration_properties :: proc(nodes: []^Configuration_Node, allocator := context.allocator) -> (result: base.Js_Map(string, ^Configuration_Property_Schema)) {
	add :: proc(nodes: []^Configuration_Node, result: ^base.Js_Map(string, ^Configuration_Property_Schema)) {
		for node in nodes {
			cursor: base.Js_Map_Cursor
			for key, property in base.js_map_next(&node.properties, &cursor) do base.js_map_set(result, key, property)
			add(node.all_of, result)
		}
	}
	base.js_map_init(&result, allocator)
	add(nodes, &result)
	return
}

parse_configuration_scope :: proc(scope: string) -> Configuration_Scope {
	switch scope {
	case "application": return .Application
	case "machine": return .Machine
	case "resource": return .Resource
	case "machine-overridable": return .Machine_Overridable
	case "language-overridable": return .Language_Overridable
	}
	return .Window
}
