// Ported from vscode/src/vs/platform/configuration/common/configurationModels.ts (MIT)
package platform

import "core:slice"
import "core:strings"
import "hc:base"

// The settings of a "[language]" block. Owns everything.
Configuration_Model_Overrides :: struct {
	identifiers: []string,
	keys:        base.Js_Set(string),
	contents:    ^base.Js_Object, // value tree
}

// One layer of settings. Reference counted. Treat a model as immutable once it is shared: the update procedures are for the
// memory layer and for models under construction. All memory comes from the platform heap.
Configuration_Model :: struct {
	refs:           int,
	contents:       ^base.Js_Object, // value tree
	keys:           base.Js_Set(string), // owned
	overrides:      [dynamic]Configuration_Model_Overrides,
	// Upstream's `_raw`: what the model was before filtering. Both nil: the same as this model.
	raw:            ^base.Js_Object, // owned, not a tree
	raw_parts:      [dynamic]^Configuration_Model, // retained: the merged models, when one of them was filtered
	raw_model:      ^Configuration_Model, // cache, retained
	override_cache: base.Js_Map(string, ^Configuration_Model), // by identifier, keys interned, values retained; nil: this model
}

// Copies the contents of `contents` (a value tree) when given.
configuration_model_create :: proc(contents: ^base.Js_Object = nil) -> ^Configuration_Model {
	m := new(Configuration_Model, heap())
	m.refs = 1
	m.contents = base.js_value_clone(contents, heap()).(^base.Js_Object) if contents != nil else base.js_object_create(heap())
	base.js_set_init(&m.keys, heap())
	m.overrides.allocator = heap()
	m.raw_parts.allocator = heap()
	base.js_map_init(&m.override_cache, heap())
	return m
}

// `raw` is what a settings file contains: {"a.b": 1, "[markdown]": {...}}. It is copied.
configuration_model_from_raw :: proc(raw: ^base.Js_Object) -> ^Configuration_Model {
	p: Configuration_Model_Parser
	configuration_model_parser_init(&p, "")
	defer configuration_model_parser_destroy(&p)
	configuration_model_parser_parse_raw(&p, base.js_value_clone(raw, heap()).(^base.Js_Object))
	return configuration_model_retain(p.model)
}

configuration_model_retain :: proc(m: ^Configuration_Model) -> ^Configuration_Model {
	m.refs += 1
	return m
}

// Accepts nil.
configuration_model_release :: proc(m: ^Configuration_Model) {
	if m == nil do return
	m.refs -= 1
	if m.refs > 0 do return
	base.js_value_destroy(m.contents, heap())
	owned_set_destroy(&m.keys)
	for &o in m.overrides do model_overrides_destroy(&o)
	delete(m.overrides)
	if m.raw != nil do base.js_value_destroy(m.raw, heap())
	for part in m.raw_parts do configuration_model_release(part)
	delete(m.raw_parts)
	configuration_model_release(m.raw_model)
	override_cache_clear(m)
	base.js_map_destroy(&m.override_cache)
	free(m, heap())
}

@(private = "file")
override_cache_clear :: proc(m: ^Configuration_Model) {
	cursor: base.Js_Map_Cursor
	for _, o in base.js_map_next(&m.override_cache, &cursor) do configuration_model_release(o)
	base.js_map_clear(&m.override_cache)
}

@(private = "file")
owned_set_destroy :: proc(s: ^base.Js_Set(string)) {
	cursor: base.Js_Map_Cursor
	for key in base.js_set_next(s, &cursor) do delete(key, heap())
	base.js_set_destroy(s)
}

@(private = "file")
owned_set_add :: proc(s: ^base.Js_Set(string), key: string) {
	if !base.js_set_has(s, key) do base.js_set_add(s, strings.clone(key, heap()))
}

@(private = "file")
owned_set_delete :: proc(s: ^base.Js_Set(string), key: string) {
	for &e in s.m.entries do if e.live && e.key == key {
		owned := e.key
		base.js_set_delete(s, owned)
		delete(owned, heap())
		return
	}
}

@(private = "file")
model_overrides_destroy :: proc(o: ^Configuration_Model_Overrides) {
	for i in o.identifiers do delete(i, heap())
	delete(o.identifiers, heap())
	owned_set_destroy(&o.keys)
	base.js_value_destroy(o.contents, heap())
	o^ = {}
}

@(private = "file")
model_overrides_clone :: proc(o: ^Configuration_Model_Overrides) -> (out: Configuration_Model_Overrides) {
	out.identifiers = make([]string, len(o.identifiers), heap())
	for identifier, i in o.identifiers do out.identifiers[i] = strings.clone(identifier, heap())
	base.js_set_init(&out.keys, heap())
	cursor: base.Js_Map_Cursor
	for key in base.js_set_next(&o.keys, &cursor) do owned_set_add(&out.keys, key)
	out.contents = base.js_value_clone(o.contents, heap()).(^base.Js_Object)
	return
}

// From the raw value of a "[a][b]" setting.
@(private = "file")
model_overrides_create :: proc(key: string, raw: ^base.Js_Object, source := "") -> (out: Configuration_Model_Overrides) {
	identifiers := override_identifiers_from_key(key, context.temp_allocator)
	out.identifiers = make([]string, len(identifiers), heap())
	for identifier, i in identifiers do out.identifiers[i] = strings.clone(identifier, heap())
	base.js_set_init(&out.keys, heap())
	if raw == nil {
		out.contents = base.js_object_create(heap())
		return
	}
	cursor: base.Js_Map_Cursor
	for name, _ in base.js_map_next(&raw.props, &cursor) do owned_set_add(&out.keys, name)
	out.contents = to_values_tree(raw, source, heap())
	return
}

configuration_model_is_empty :: proc(m: ^Configuration_Model) -> bool {
	return base.js_set_len(&m.keys) == 0 && base.js_map_len(&m.contents.props) == 0 && len(m.overrides) == 0
}

// The model without filtering. Borrowed.
configuration_model_get_raw_configuration :: proc(m: ^Configuration_Model) -> ^Configuration_Model {
	if m.raw == nil && len(m.raw_parts) == 0 do return m // raw is same as current
	if m.raw_model != nil do return m.raw_model
	if m.raw != nil {
		m.raw_model = configuration_model_from_raw(m.raw)
	} else {
		raws := make([]^Configuration_Model, len(m.raw_parts), context.temp_allocator)
		for part, i in m.raw_parts do raws[i] = configuration_model_get_raw_configuration(part)
		m.raw_model = configuration_model_merge(raws[0], ..raws[1:])
	}
	return m.raw_model
}

// Borrowed from the model; nil is `undefined`. "" returns all contents.
configuration_model_get_value :: proc(m: ^Configuration_Model, section: string) -> base.Js_Value {
	return get_configuration_value(m.contents, section)
}

// The value for the identifier only. Allocated, since several blocks may contribute.
configuration_model_get_override_value :: proc(m: ^Configuration_Model, section, identifier: string, allocator := context.allocator) -> base.Js_Value {
	contents := contents_for_override_identifier(m, identifier)
	if contents == nil do return nil
	defer base.js_value_destroy(contents, heap())
	return base.js_value_clone(get_configuration_value(contents, section), allocator)
}

configuration_model_inspect :: proc(m: ^Configuration_Model, section: string, override_identifier := "", include_filtered := true, allocator := context.allocator) -> (v: Inspect_Value) {
	model := configuration_model_get_raw_configuration(m) if include_filtered else m
	v.value = configuration_model_get_value(model, section)
	v.merged = v.value
	if override_identifier != "" {
		v.override = configuration_model_get_override_value(model, section, override_identifier, allocator)
		v.merged = configuration_model_get_value(configuration_model_override(model, override_identifier), section)
	}
	overrides := make([dynamic]Inspect_Value_Override, allocator)
	for o in model.overrides {
		if value := get_configuration_value(o.contents, section); value != nil do append(&overrides, Inspect_Value_Override{o.identifiers, value})
	}
	v.overrides = overrides[:]
	return
}

// The slice is allocated, the strings are borrowed. Without duplicates.
configuration_model_get_keys_for_override_identifier :: proc(m: ^Configuration_Model, identifier: string, allocator := context.allocator) -> []string {
	set: base.Js_Set(string)
	base.js_set_init(&set, context.temp_allocator)
	for &o in m.overrides do if slice.contains(o.identifiers, identifier) {
		cursor: base.Js_Map_Cursor
		for key in base.js_set_next(&o.keys, &cursor) do base.js_set_add(&set, key)
	}
	return base.js_set_items(&set, allocator)
}

configuration_model_get_all_override_identifiers :: proc(m: ^Configuration_Model, allocator := context.allocator) -> []string {
	set: base.Js_Set(string)
	base.js_set_init(&set, context.temp_allocator)
	for o in m.overrides do for identifier in o.identifiers do base.js_set_add(&set, identifier)
	return base.js_set_items(&set, allocator)
}

// The model as a language sees it. Borrowed until `m` changes or is released.
configuration_model_override :: proc(m: ^Configuration_Model, identifier: string) -> ^Configuration_Model {
	if o, ok := base.js_map_get(&m.override_cache, identifier); ok do return o if o != nil else m
	contents := contents_for_override_identifier(m, identifier)
	result: ^Configuration_Model // nil: there are no valid overrides, the model itself
	if contents != nil {
		if base.js_map_len(&contents.props) > 0 {
			result = configuration_model_create(m.contents)
			// Clone and merge only if base contents and override contents are objects, otherwise just override. Upstream ignores
			// falsy top level values here; they can only come from settings without a dot.
			cursor: base.Js_Map_Cursor
			for key, value in base.js_map_next(&contents.props, &cursor) {
				if base.js_value_is_falsy(value) && base.js_object_has(result.contents, key) do continue
				merge_content(result.contents, key, value)
			}
			copy_keys_and_overrides(result, m)
		}
		base.js_value_destroy(contents, heap())
	}
	base.js_map_set(&m.override_cache, intern(identifier), result)
	return result if result != nil else m
}

@(private = "file")
copy_keys_and_overrides :: proc(to, from: ^Configuration_Model) {
	cursor: base.Js_Map_Cursor
	for key in base.js_set_next(&from.keys, &cursor) do owned_set_add(&to.keys, key)
	for &o in from.overrides do append(&to.overrides, model_overrides_clone(&o))
}

// A new model: later ones win. The caller owns a reference.
configuration_model_merge :: proc(m: ^Configuration_Model, others: ..^Configuration_Model) -> ^Configuration_Model {
	result := configuration_model_create(m.contents)
	copy_keys_and_overrides(result, m)
	is_filtered := m.raw != nil || len(m.raw_parts) > 0
	for other in others {
		if other.raw != nil || len(other.raw_parts) > 0 do is_filtered = true
		if configuration_model_is_empty(other) do continue
		merge_contents(result.contents, other.contents)
		for &o in other.overrides {
			found := false
			for &existing in result.overrides do if slice.equal(existing.identifiers, o.identifiers) {
				merge_contents(existing.contents, o.contents)
				cursor: base.Js_Map_Cursor
				for key in base.js_set_next(&o.keys, &cursor) do owned_set_add(&existing.keys, key)
				found = true
				break
			}
			if !found do append(&result.overrides, model_overrides_clone(&o))
		}
		cursor: base.Js_Map_Cursor
		for key in base.js_set_next(&other.keys, &cursor) do owned_set_add(&result.keys, key)
	}
	if is_filtered {
		append(&result.raw_parts, configuration_model_retain(m))
		for other in others do append(&result.raw_parts, configuration_model_retain(other))
	}
	return result
}

@(private = "file")
merge_content :: proc(source: ^base.Js_Object, key: string, value: base.Js_Value) {
	source_object, source_ok := base.js_object_get(source, key).(^base.Js_Object)
	value_object, value_ok := value.(^base.Js_Object)
	if source_ok && value_ok do merge_contents(source_object, value_object)
	else do base.js_object_set(source, key, base.js_value_clone(value, source.allocator))
}

@(private = "file")
merge_contents :: proc(source, target: ^base.Js_Object) {
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&target.props, &cursor) do merge_content(source, key, value)
}

// nil when no block names the identifier. Owned by the caller.
@(private = "file")
contents_for_override_identifier :: proc(m: ^Configuration_Model, identifier: string) -> ^base.Js_Object {
	contents, identifier_only: ^base.Js_Object
	merge :: proc(contents: ^^base.Js_Object, add: ^base.Js_Object) {
		if add == nil do return
		if contents^ != nil do merge_contents(contents^, add)
		else do contents^ = base.js_value_clone(add, heap()).(^base.Js_Object)
	}
	for o in m.overrides {
		if len(o.identifiers) == 1 && o.identifiers[0] == identifier do identifier_only = o.contents
		else if slice.contains(o.identifiers, identifier) do merge(&contents, o.contents)
	}
	// Merge contents of the identifier only at the end to take precedence.
	merge(&contents, identifier_only)
	return contents
}

@(private = "file")
find_override :: proc(m: ^Configuration_Model, key: string) -> int {
	identifiers := override_identifiers_from_key(key, context.temp_allocator)
	for o, i in m.overrides do if slice.equal(o.identifiers, identifiers) do return i
	return -1
}

configuration_model_remove_value :: proc(m: ^Configuration_Model, key: string) {
	if !base.js_set_has(&m.keys, key) do return
	owned_set_delete(&m.keys, key)
	remove_from_value_tree(m.contents, key)
	if is_override_property(key) do if i := find_override(m, key); i >= 0 {
		model_overrides_destroy(&m.overrides[i])
		ordered_remove(&m.overrides, i)
	}
	override_cache_clear(m)
}

// Copies the value.
configuration_model_set_value :: proc(m: ^Configuration_Model, key: string, value: base.Js_Value) {
	add_to_value_tree(m.contents, key, value)
	owned_set_add(&m.keys, key)
	if is_override_property(key) {
		raw, _ := base.js_object_get(m.contents, key).(^base.Js_Object)
		o := model_overrides_create(key, raw)
		if i := find_override(m, key); i >= 0 {
			model_overrides_destroy(&m.overrides[i])
			m.overrides[i] = o
		} else {
			append(&m.overrides, o)
		}
	}
	override_cache_clear(m)
}

// ---------------------------------------------------------------------------------------------------------------------
// Parser

Configuration_Parse_Options :: struct {
	skip_unregistered: bool,
	scopes:            Maybe(bit_set[Configuration_Scope;u8]), // nil: every scope
	skip_restricted:   bool,
	include:           []string,
	exclude:           []string,
}

Configuration_Model_Parser :: struct {
	name:                      string, // of the settings file, for messages; borrowed
	raw:                       ^base.Js_Object, // owned
	model:                     ^Configuration_Model, // retained; never nil
	restricted_configurations: [dynamic]string, // interned
	errors:                    [dynamic]base.Json_Parse_Error, // of the last parse
}

configuration_model_parser_init :: proc(p: ^Configuration_Model_Parser, name: string) {
	p^ = {name = name, model = configuration_model_create()}
	p.restricted_configurations.allocator = heap()
	p.errors.allocator = heap()
}

configuration_model_parser_destroy :: proc(p: ^Configuration_Model_Parser) {
	if p.raw != nil do base.js_value_destroy(p.raw, heap())
	configuration_model_release(p.model)
	delete(p.restricted_configurations)
	delete(p.errors)
	p^ = {}
}

// Tolerates syntax errors, comments and trailing commas like upstream.
configuration_model_parser_parse :: proc(p: ^Configuration_Model_Parser, content: string, options := Configuration_Parse_Options{}) {
	clear(&p.errors)
	value := base.json_parse(content, &p.errors, base.JSON_PARSE_OPTIONS_DEFAULT, heap())
	raw, ok := value.(^base.Js_Object)
	if !ok {
		base.js_value_destroy(value, heap())
		raw = base.js_object_create(heap())
	}
	configuration_model_parser_parse_raw(p, raw, options)
}

// Applies other options to the text that was parsed last.
configuration_model_parser_reparse :: proc(p: ^Configuration_Model_Parser, options: Configuration_Parse_Options) {
	if p.raw != nil do apply_raw(p, options)
}

// Takes over `raw`, which must come from the platform heap (command_result_allocator).
configuration_model_parser_parse_raw :: proc(p: ^Configuration_Model_Parser, raw: ^base.Js_Object, options := Configuration_Parse_Options{}) {
	if p.raw != nil do base.js_value_destroy(p.raw, heap())
	p.raw = raw
	apply_raw(p, options)
}

@(private = "file")
apply_raw :: proc(p: ^Configuration_Model_Parser, options: Configuration_Parse_Options) {
	clear(&p.restricted_configurations)
	raw := p.raw
	has_excluded := false
	if options.scopes != nil || options.skip_restricted || options.skip_unregistered || len(options.exclude) > 0 {
		raw, has_excluded = filter(p, p.raw, true, options)
	}
	model := configuration_model_create()
	base.js_value_destroy(model.contents, heap())
	model.contents = to_values_tree(raw, p.name, heap())
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&raw.props, &cursor) {
		owned_set_add(&model.keys, key)
		if !is_override_property(key) do continue
		block, _ := value.(^base.Js_Object)
		append(&model.overrides, model_overrides_create(key, block, p.name))
	}
	if has_excluded do model.raw = base.js_value_clone(p.raw, heap()).(^base.Js_Object)
	if raw != p.raw do base.js_value_destroy(raw, heap())
	configuration_model_release(p.model)
	p.model = model
}

@(private = "file")
Filter_Result :: struct {
	included:                bool,
	value:                   base.Js_Value, // owned when included
	has_excluded_properties: bool,
}

@(private = "file")
filter :: proc(p: ^Configuration_Model_Parser, properties: ^base.Js_Object, filter_overridden: bool, options: Configuration_Parse_Options) -> (raw: ^base.Js_Object, has_excluded: bool) {
	raw = base.js_object_create(heap())
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&properties.props, &cursor) {
		if filter_overridden && is_override_property(key) {
			block, ok := value.(^base.Js_Object)
			if !ok {
				base.js_object_set(raw, key, base.js_object_create(heap()))
				continue
			}
			inner, excluded := filter(p, block, false, options)
			base.js_object_set(raw, key, inner)
			has_excluded |= excluded
			continue
		}
		result := filter_property(p, key, value, options)
		has_excluded |= result.has_excluded_properties || !result.included
		if result.included do base.js_object_set(raw, key, result.value)
	}
	return
}

@(private = "file")
property_schema :: proc(path: string) -> (schema, excluded: ^Configuration_Property_Schema) {
	r := get_configuration_registry()
	return base.js_map_get(&r.properties, path) or_else nil, base.js_map_get(&r.excluded_properties, path) or_else nil
}

@(private = "file")
add_restricted :: proc(p: ^Configuration_Model_Parser, path: string, schema: ^Configuration_Property_Schema) {
	if schema != nil && (schema.restricted.? or_else false) do append(&p.restricted_configurations, intern(path))
}

@(private = "file")
filter_property :: proc(p: ^Configuration_Model_Parser, path: string, value: base.Js_Value, options: Configuration_Parse_Options) -> Filter_Result {
	leaf :: proc(p: ^Configuration_Model_Parser, path: string, value: base.Js_Value, schema, excluded: ^Configuration_Property_Schema, options: Configuration_Parse_Options) -> Filter_Result {
		add_restricted(p, path, schema)
		included := should_include(path, schema, excluded, options)
		return {included = included, value = base.js_value_clone(value, heap()) if included else nil}
	}
	unregistered_leaf :: proc(p: ^Configuration_Model_Parser, path: string, value: base.Js_Value, excluded: ^Configuration_Property_Schema, options: Configuration_Parse_Options) -> Filter_Result {
		if excluded == nil {
			// the closest registered ancestor decides
			ancestor := path
			for {
				dot := strings.last_index_byte(ancestor, '.')
				if dot <= 0 do break
				ancestor = ancestor[:dot]
				schema, ancestor_excluded := property_schema(ancestor)
				if schema != nil || ancestor_excluded != nil do return leaf(p, ancestor, value, schema, ancestor_excluded, options)
			}
		}
		return leaf(p, path, value, nil, excluded, options)
	}

	schema, excluded := property_schema(path)
	if schema != nil do return leaf(p, path, value, schema, excluded, options)
	object, is_object := value.(^base.Js_Object)
	if !is_object do return unregistered_leaf(p, path, value, excluded, options)
	// Excluded properties can themselves be object-typed, so treat them as a leaf too.
	if excluded != nil do return leaf(p, path, value, nil, excluded, options)
	// If the whole object is explicitly excluded, do not recurse into its children.
	if slice.contains(options.exclude, path) do return {}
	if base.js_map_len(&object.props) == 0 do return unregistered_leaf(p, path, value, excluded, options)

	nested := base.js_object_create(heap())
	out: Filter_Result
	cursor: base.Js_Map_Cursor
	for key, child in base.js_map_next(&object.props, &cursor) {
		result := filter_property(p, strings.concatenate({path, ".", key}, context.temp_allocator), child, options)
		out.has_excluded_properties |= result.has_excluded_properties || !result.included
		if result.included {
			base.js_object_set(nested, key, result.value)
			out.included = true
		}
	}
	if out.included do out.value = nested
	else do base.js_value_destroy(nested, heap())
	return out
}

@(private = "file")
should_include :: proc(key: string, schema, excluded: ^Configuration_Property_Schema, options: Configuration_Parse_Options) -> bool {
	if slice.contains(options.exclude, key) do return false
	if slice.contains(options.include, key) do return true
	if options.skip_restricted && schema != nil && (schema.restricted.? or_else false) do return false
	if options.skip_unregistered && schema == nil do return false
	any_schema := schema if schema != nil else excluded
	scopes, has_scopes := options.scopes.?
	if any_schema == nil || !has_scopes do return true
	return (any_schema.scope.? or_else .Window) in scopes
}

// ---------------------------------------------------------------------------------------------------------------------
// Layers

// A snapshot of the layers, for comparisons after a change. Holds references.
Configuration_Data :: struct {
	defaults, application, user_local, user_remote, workspace, layout: ^Configuration_Model,
	folders: base.Resource_Map(^Configuration_Model),
}

configuration_data_destroy :: proc(d: ^Configuration_Data) {
	for m in ([?]^Configuration_Model{d.defaults, d.application, d.user_local, d.user_remote, d.workspace, d.layout}) do configuration_model_release(m)
	folders_destroy(&d.folders)
	d^ = {}
}

@(private = "file")
folders_destroy :: proc(folders: ^base.Resource_Map(^Configuration_Model)) {
	cursor: base.Js_Map_Cursor
	for _, m in base.resource_map_next(folders, &cursor) do configuration_model_release(m)
	base.resource_map_destroy(folders)
}

@(private = "file")
folders_clear :: proc(folders: ^base.Resource_Map(^Configuration_Model)) {
	cursor: base.Js_Map_Cursor
	for _, m in base.resource_map_next(folders, &cursor) do configuration_model_release(m)
	base.resource_map_clear(folders)
}

// Every layer of settings, later ones win: defaults, application, user (local, remote), workspace, folder, layout, memory.
Configuration :: struct {
	using layers:                Configuration_Data, // references
	memory:                      ^Configuration_Model,
	memory_by_resource:          base.Resource_Map(^Configuration_Model),
	// caches
	user:                        ^Configuration_Model, // local and remote merged
	workspace_consolidated:      ^Configuration_Model,
	folders_consolidated:        base.Resource_Map(^Configuration_Model),
	resources_consolidated:      base.Resource_Map(^Configuration_Model), // resources with a memory layer of their own
	retired:                     [dynamic]^Configuration_Model, // consolidated models that callers may still borrow from
}

// Retains the models of `data` and nil ones become empty.
configuration_init :: proc(c: ^Configuration, data: ^Configuration_Data = nil) {
	retain_or_empty :: proc(m: ^Configuration_Model) -> ^Configuration_Model {
		return configuration_model_retain(m) if m != nil else configuration_model_create()
	}
	d := data^ if data != nil else Configuration_Data{}
	c^ = {
		layers = {
			defaults = retain_or_empty(d.defaults),
			application = retain_or_empty(d.application),
			user_local = retain_or_empty(d.user_local),
			user_remote = retain_or_empty(d.user_remote),
			workspace = retain_or_empty(d.workspace),
			layout = retain_or_empty(d.layout),
		},
		memory = configuration_model_create(),
	}
	base.resource_map_init(&c.folders, allocator = heap())
	if data != nil {
		cursor: base.Js_Map_Cursor
		for folder, m in base.resource_map_next(&data.folders, &cursor) do base.resource_map_set(&c.folders, folder, configuration_model_retain(m))
	}
	base.resource_map_init(&c.memory_by_resource, allocator = heap())
	base.resource_map_init(&c.folders_consolidated, allocator = heap())
	base.resource_map_init(&c.resources_consolidated, allocator = heap())
	c.retired.allocator = heap()
}

configuration_destroy :: proc(c: ^Configuration) {
	configuration_data_destroy(&c.layers)
	configuration_model_release(c.memory)
	configuration_model_release(c.user)
	configuration_model_release(c.workspace_consolidated)
	folders_destroy(&c.memory_by_resource)
	folders_destroy(&c.folders_consolidated)
	folders_destroy(&c.resources_consolidated)
	configuration_release_retired(c)
	delete(c.retired)
	c^ = {}
}

// Ends the life of the values that were borrowed before the last change.
configuration_release_retired :: proc(c: ^Configuration) {
	for m in c.retired do configuration_model_release(m)
	clear(&c.retired)
}

@(private = "file")
retire_all :: proc(c: ^Configuration, models: ^base.Resource_Map(^Configuration_Model)) {
	cursor: base.Js_Map_Cursor
	for _, m in base.resource_map_next(models, &cursor) do append(&c.retired, m)
	base.resource_map_clear(models)
}

@(private = "file")
invalidate :: proc(c: ^Configuration) {
	if c.workspace_consolidated != nil do append(&c.retired, c.workspace_consolidated)
	c.workspace_consolidated = nil
	retire_all(c, &c.folders_consolidated)
	retire_all(c, &c.resources_consolidated)
}

@(private = "file")
replace :: proc(c: ^Configuration, slot: ^^Configuration_Model, model: ^Configuration_Model) {
	append(&c.retired, slot^)
	slot^ = configuration_model_retain(model)
}

// Borrowed until configuration_release_retired after the next change. `workspace` may be nil.
configuration_get_value :: proc(c: ^Configuration, section: string, overrides: Configuration_Overrides, workspace: ^Workspace) -> base.Js_Value {
	return configuration_model_get_value(consolidated(c, overrides, workspace), section)
}

// Changes the memory layer. nil removes the value; other values are copied.
configuration_update_value :: proc(c: ^Configuration, key: string, value: base.Js_Value, resource: Maybe(base.Uri) = nil) {
	model := c.memory
	r, has_resource := resource.?
	if has_resource {
		model = base.resource_map_get(&c.memory_by_resource, r) or_else nil
		if model == nil {
			model = configuration_model_create()
			base.resource_map_set(&c.memory_by_resource, r, model)
		}
	}
	if value == nil do configuration_model_remove_value(model, key)
	else do configuration_model_set_value(model, key, value)
	// The configurations of folders contain the memory configuration too
	if has_resource do retire_all(c, &c.resources_consolidated)
	else do invalidate(c)
}

configuration_get_user :: proc(c: ^Configuration) -> ^Configuration_Model {
	if c.user == nil {
		if configuration_model_is_empty(c.user_remote) do c.user = configuration_model_retain(c.user_local)
		else {
			merged := configuration_model_merge(c.user_local, c.user_remote)
			// without raw contents
			c.user = configuration_model_create(merged.contents)
			copy_keys_and_overrides(c.user, merged)
			configuration_model_release(merged)
		}
	}
	return c.user
}

@(private = "file")
folder_model :: proc(c: ^Configuration, resource: Maybe(base.Uri), workspace: ^Workspace) -> ^Configuration_Model {
	r, ok := resource.?
	if !ok || workspace == nil do return nil
	root := workspace_get_folder(workspace, r)
	return nil if root == nil else base.resource_map_get(&c.folders, root.uri) or_else nil
}

configuration_inspect :: proc(c: ^Configuration, key: string, overrides: Configuration_Inspect_Overrides, workspace: ^Workspace, allocator := context.allocator) -> (v: Configuration_Value) {
	id := overrides.override_identifier
	model := consolidated(c, overrides.overrides, workspace)
	v.value = configuration_model_get_value(model, key)
	memory := c.memory
	if r, ok := overrides.resource.?; ok do memory = base.resource_map_get(&c.memory_by_resource, r) or_else c.memory
	v.targets[.Default] = configuration_model_inspect(c.defaults, key, id, true, allocator)
	if !configuration_model_is_empty(c.application) do v.targets[.Application] = configuration_model_inspect(c.application, key, "", true, allocator)
	v.targets[.User] = configuration_model_inspect(configuration_get_user(c), key, id, true, allocator)
	v.targets[.User_Local] = configuration_model_inspect(c.user_local, key, id, true, allocator)
	v.targets[.User_Remote] = configuration_model_inspect(c.user_remote, key, id, true, allocator)
	include_filtered := !overrides.exclude_filtered_workspace_settings
	if workspace != nil do v.targets[.Workspace] = configuration_model_inspect(c.workspace, key, id, include_filtered, allocator)
	if folder := folder_model(c, overrides.resource, workspace); folder != nil {
		v.targets[.Workspace_Folder] = configuration_model_inspect(folder, key, id, include_filtered, allocator)
	}
	v.targets[.Memory] = configuration_model_inspect(memory, key, id, true, allocator)
	v.targets[.Layout] = configuration_model_inspect(c.layout, key, id, true, allocator)
	identifiers: base.Js_Set(string)
	base.js_set_init(&identifiers, context.temp_allocator)
	for o in model.overrides do if get_configuration_value(o.contents, key) != nil {
		for identifier in o.identifiers do base.js_set_add(&identifiers, identifier)
	}
	v.override_identifiers = base.js_set_items(&identifiers, allocator)
	return
}

// The slices are allocated, the strings are borrowed.
configuration_keys :: proc(c: ^Configuration, allocator := context.allocator) -> Configuration_Keys {
	return {
		default = base.js_set_items(&c.defaults.keys, allocator),
		user = base.js_set_items(&configuration_get_user(c).keys, allocator),
		workspace = base.js_set_items(&c.workspace.keys, allocator),
	}
}

configuration_all_keys :: proc(c: ^Configuration, allocator := context.allocator) -> []string {
	set: base.Js_Set(string)
	base.js_set_init(&set, context.temp_allocator)
	add :: proc(set: ^base.Js_Set(string), m: ^Configuration_Model) {
		cursor: base.Js_Map_Cursor
		for key in base.js_set_next(&m.keys, &cursor) do base.js_set_add(set, key)
	}
	add(&set, c.defaults)
	add(&set, configuration_get_user(c))
	add(&set, c.workspace)
	cursor: base.Js_Map_Cursor
	for _, m in base.resource_map_next(&c.folders, &cursor) do add(&set, m)
	return base.js_set_items(&set, allocator)
}

@(private = "file")
consolidated :: proc(c: ^Configuration, overrides: Configuration_Overrides, workspace: ^Workspace) -> ^Configuration_Model {
	model := workspace_consolidated(c)
	resource, has_resource := overrides.resource.?
	if workspace != nil && has_resource {
		if cached := base.resource_map_get(&c.resources_consolidated, resource) or_else nil; cached != nil {
			model = cached
		} else {
			if root := workspace_get_folder(workspace, resource); root != nil do model = folder_consolidated(c, root.uri)
			if memory := base.resource_map_get(&c.memory_by_resource, resource) or_else nil; memory != nil {
				model = configuration_model_merge(model, memory)
				base.resource_map_set(&c.resources_consolidated, resource, model)
			}
		}
	}
	return configuration_model_override(model, overrides.override_identifier) if overrides.override_identifier != "" else model
}

@(private = "file")
workspace_consolidated :: proc(c: ^Configuration) -> ^Configuration_Model {
	if c.workspace_consolidated == nil {
		c.workspace_consolidated = configuration_model_merge(c.defaults, c.application, configuration_get_user(c), c.workspace, c.layout, c.memory)
	}
	return c.workspace_consolidated
}

@(private = "file")
folder_consolidated :: proc(c: ^Configuration, folder: base.Uri) -> ^Configuration_Model {
	if m := base.resource_map_get(&c.folders_consolidated, folder) or_else nil; m != nil do return m
	workspace_model := workspace_consolidated(c)
	folder_configuration := base.resource_map_get(&c.folders, folder) or_else nil
	if folder_configuration == nil do return workspace_model
	// The layout layer also wins over folder settings, which in a single folder workspace are the workspace settings.
	// The memory layer still wins over the layout layer
	layout := layout_below_memory(c)
	defer configuration_model_release(layout)
	m := configuration_model_merge(workspace_model, folder_configuration, layout)
	base.resource_map_set(&c.folders_consolidated, folder, m)
	return m
}

// A reference for the caller.
@(private = "file")
layout_below_memory :: proc(c: ^Configuration) -> ^Configuration_Model {
	result := configuration_model_retain(c.layout)
	cursor: base.Js_Map_Cursor
	for key in base.js_set_next(&c.layout.keys, &cursor) {
		value := configuration_model_get_value(c.memory, key)
		if value == nil do continue
		if result == c.layout {
			result = configuration_model_merge(c.layout) // clone by merging
			configuration_model_release(c.layout)
		}
		configuration_model_set_value(result, key, value)
	}
	return result
}

// References for the caller; the memory layer is not part of it.
configuration_to_data :: proc(c: ^Configuration) -> (d: Configuration_Data) {
	d.defaults = configuration_model_retain(c.defaults)
	d.application = configuration_model_retain(c.application)
	d.user_local = configuration_model_retain(c.user_local)
	d.user_remote = configuration_model_retain(c.user_remote)
	d.workspace = configuration_model_retain(c.workspace)
	d.layout = configuration_model_retain(c.layout)
	base.resource_map_init(&d.folders, allocator = heap())
	cursor: base.Js_Map_Cursor
	for folder, m in base.resource_map_next(&c.folders, &cursor) do base.resource_map_set(&d.folders, folder, configuration_model_retain(m))
	return
}

// The new model of a layer: retained. `keys`, when given, limits the comparison to these keys. The strings of the change are
// interned.
configuration_compare_and_update_default :: proc(c: ^Configuration, defaults: ^Configuration_Model, keys: []string = nil, allocator := context.allocator) -> Configuration_Change {
	changed := make([dynamic]string, allocator)
	if keys == nil {
		result := compare(c.defaults, defaults, allocator)
		append(&changed, ..result.keys)
		configuration_change_destroy(result, allocator)
	} else {
		for key in keys do append(&changed, intern(key))
	}
	overrides := make([dynamic]Configuration_Override_Change, allocator)
	for key in changed do for identifier in override_identifiers_from_key(key, context.temp_allocator) {
		from := configuration_model_get_keys_for_override_identifier(c.defaults, identifier, context.temp_allocator)
		to := configuration_model_get_keys_for_override_identifier(defaults, identifier, context.temp_allocator)
		out := make([dynamic]string, allocator)
		for k in to do if !slice.contains(from, k) do append(&out, intern(k))
		for k in from do if !slice.contains(to, k) do append(&out, intern(k))
		for k in from {
			a := configuration_model_get_value(configuration_model_override(c.defaults, identifier), k)
			b := configuration_model_get_value(configuration_model_override(defaults, identifier), k)
			if !base.js_value_equals(a, b) && !slice.contains(out[:], k) do append(&out, intern(k))
		}
		append(&overrides, Configuration_Override_Change{intern(identifier), out[:]})
	}
	replace(c, &c.defaults, defaults)
	invalidate(c)
	return {changed[:], overrides[:]}
}

@(private = "file")
compare_and_update :: proc(c: ^Configuration, slot: ^^Configuration_Model, model: ^Configuration_Model, allocator := context.allocator) -> Configuration_Change {
	change := compare(slot^, model, allocator)
	if len(change.keys) > 0 {
		replace(c, slot, model)
		if c.user != nil && (slot == &c.user_local || slot == &c.user_remote) {
			append(&c.retired, c.user)
			c.user = nil
		}
		invalidate(c)
	}
	return change
}

configuration_compare_and_update_application :: proc(c: ^Configuration, model: ^Configuration_Model, allocator := context.allocator) -> Configuration_Change {
	return compare_and_update(c, &c.application, model, allocator)
}

configuration_compare_and_update_local_user :: proc(c: ^Configuration, model: ^Configuration_Model, allocator := context.allocator) -> Configuration_Change {
	return compare_and_update(c, &c.user_local, model, allocator)
}

configuration_compare_and_update_remote_user :: proc(c: ^Configuration, model: ^Configuration_Model, allocator := context.allocator) -> Configuration_Change {
	return compare_and_update(c, &c.user_remote, model, allocator)
}

configuration_compare_and_update_workspace :: proc(c: ^Configuration, model: ^Configuration_Model, allocator := context.allocator) -> Configuration_Change {
	return compare_and_update(c, &c.workspace, model, allocator)
}

configuration_compare_and_update_layout :: proc(c: ^Configuration, model: ^Configuration_Model, allocator := context.allocator) -> Configuration_Change {
	return compare_and_update(c, &c.layout, model, allocator)
}

@(private = "file")
retire_folder :: proc(c: ^Configuration, folder: base.Uri) {
	if old, ok := base.resource_map_delete(&c.folders, folder); ok do append(&c.retired, old)
	if old, ok := base.resource_map_delete(&c.folders_consolidated, folder); ok do append(&c.retired, old)
	retire_all(c, &c.resources_consolidated)
}

configuration_compare_and_update_folder :: proc(c: ^Configuration, folder: base.Uri, model: ^Configuration_Model, allocator := context.allocator) -> Configuration_Change {
	current := base.resource_map_get(&c.folders, folder) or_else nil
	change := compare(current, model, allocator)
	if len(change.keys) > 0 || current == nil {
		retire_folder(c, folder)
		base.resource_map_set(&c.folders, folder, configuration_model_retain(model))
	}
	return change
}

configuration_compare_and_delete_folder :: proc(c: ^Configuration, folder: base.Uri, allocator := context.allocator) -> Configuration_Change {
	current := base.resource_map_get(&c.folders, folder) or_else nil
	assert(current != nil, "Unknown folder")
	change := compare(current, nil, allocator)
	retire_folder(c, folder)
	return change
}

// Either model can be nil. Keys: added, then updated, then removed ones.
@(private = "file")
compare :: proc(from, to: ^Configuration_Model, allocator := context.allocator) -> Configuration_Change {
	Side :: struct {
		keys:     []string,
		contents: ^base.Js_Object,
	}
	// `removed_first` is the order of the changes of one language
	compare_contents :: proc(to, from: ^Side, removed_first: bool, allocator := context.allocator) -> []string {
		out := make([dynamic]string, allocator)
		from_keys, to_keys: map[string]bool
		from_keys.allocator, to_keys.allocator = context.temp_allocator, context.temp_allocator
		if from != nil do for key in from.keys do from_keys[key] = true
		if to != nil do for key in to.keys do to_keys[key] = true
		if to != nil do for key in to.keys do if key not_in from_keys do append(&out, intern(key))
		for pass in 0 ..< 2 {
			if from == nil do break
			want_removed := (pass == 0) == removed_first
			for key in from.keys {
				if want_removed {
					if key not_in to_keys do append(&out, intern(key))
				} else if key in to_keys && !base.js_value_equals(get_configuration_value(from.contents, key), get_configuration_value(to.contents, key)) {
					append(&out, intern(key))
				}
			}
		}
		return out[:]
	}
	side_of :: proc(m: ^Configuration_Model) -> Side {
		raw := configuration_model_get_raw_configuration(m)
		return {base.js_set_items(&raw.keys, context.temp_allocator), raw.contents}
	}

	change: Configuration_Change
	from_side, to_side: Side
	from_p, to_p: ^Side
	from_ids, to_ids: []string
	if from != nil {
		from_side = side_of(from)
		from_p = &from_side
		from_ids = configuration_model_get_all_override_identifiers(from, context.temp_allocator)
	}
	if to != nil {
		to_side = side_of(to)
		to_p = &to_side
		to_ids = configuration_model_get_all_override_identifiers(to, context.temp_allocator)
	}
	change.keys = compare_contents(to_p, from_p, false, allocator)

	keys_of :: proc(m: ^Configuration_Model, identifier: string, allocator := context.allocator) -> []string {
		keys := configuration_model_get_keys_for_override_identifier(m, identifier, allocator)
		for &key in keys do key = intern(key)
		return keys
	}
	overrides := make([dynamic]Configuration_Override_Change, allocator)
	for id in to_ids do if !slice.contains(from_ids, id) do append(&overrides, Configuration_Override_Change{intern(id), keys_of(to, id, allocator)})
	for id in from_ids do if !slice.contains(to_ids, id) do append(&overrides, Configuration_Override_Change{intern(id), keys_of(from, id, allocator)})
	for id in from_ids do if slice.contains(to_ids, id) {
		a := Side{configuration_model_get_keys_for_override_identifier(from, id, context.temp_allocator), contents_for_override_identifier(from, id)}
		b := Side{configuration_model_get_keys_for_override_identifier(to, id, context.temp_allocator), contents_for_override_identifier(to, id)}
		append(&overrides, Configuration_Override_Change{intern(id), compare_contents(&a, &b, true, allocator)})
		if a.contents != nil do base.js_value_destroy(a.contents, heap())
		if b.contents != nil do base.js_value_destroy(b.contents, heap())
	}
	change.overrides = overrides[:]
	return change
}

// Owned by the caller; the strings are borrowed.
merge_configuration_changes :: proc(changes: []Configuration_Change, allocator := context.allocator) -> Configuration_Change {
	keys: base.Js_Set(string)
	base.js_set_init(&keys, context.temp_allocator)
	by_identifier: base.Js_Map(string, ^base.Js_Set(string))
	base.js_map_init(&by_identifier, context.temp_allocator)
	for change in changes {
		for key in change.keys do base.js_set_add(&keys, key)
		for o in change.overrides {
			set := base.js_map_get(&by_identifier, o.identifier) or_else nil
			if set == nil {
				set = new(base.Js_Set(string), context.temp_allocator)
				base.js_set_init(set, context.temp_allocator)
				base.js_map_set(&by_identifier, o.identifier, set)
			}
			for key in o.keys do base.js_set_add(set, key)
		}
	}
	overrides := make([dynamic]Configuration_Override_Change, allocator)
	cursor: base.Js_Map_Cursor
	for identifier, set in base.js_map_next(&by_identifier, &cursor) {
		append(&overrides, Configuration_Override_Change{identifier, base.js_set_items(set, allocator)})
	}
	return {base.js_set_items(&keys, allocator), overrides[:]}
}

// ---------------------------------------------------------------------------------------------------------------------
// Event

// Borrowed for the call: listeners must not keep it.
Configuration_Change_Event :: struct {
	source:                 Configuration_Target,
	change:                 Configuration_Change,
	affected_keys:          []string, // without duplicates, includes the keys of languages
	previous_data:          ^Configuration_Data,
	previous_workspace:     ^Workspace,
	previous_configuration: ^Configuration, // created by the first question with overrides
	current_configuration:  ^Configuration,
	current_workspace:      ^Workspace,
}

@(private)
configuration_change_event_init :: proc(e: ^Configuration_Change_Event, allocator := context.allocator) {
	set: base.Js_Set(string)
	base.js_set_init(&set, context.temp_allocator)
	for key in e.change.keys do base.js_set_add(&set, key)
	for o in e.change.overrides do for key in o.keys do base.js_set_add(&set, key)
	e.affected_keys = base.js_set_items(&set, allocator)
}

@(private)
configuration_change_event_destroy :: proc(e: ^Configuration_Change_Event, allocator := context.allocator) {
	delete(e.affected_keys, allocator)
	if e.previous_configuration == nil do return
	configuration_destroy(e.previous_configuration)
	free(e.previous_configuration, heap())
}

// Whether a setting of the section changed. With overrides: whether its value for that language or resource changed.
configuration_change_event_affects_configuration :: proc(e: ^Configuration_Change_Event, section: string, overrides: Maybe(Configuration_Overrides) = nil) -> bool {
	found := false
	for key in e.affected_keys {
		if strings.has_prefix(key, section) && (len(key) == len(section) || key[len(section)] == '.') {
			found = true
			break
		}
	}
	o, has_overrides := overrides.?
	if !found || !has_overrides do return found
	if e.previous_configuration == nil && e.previous_data != nil {
		e.previous_configuration = new(Configuration, heap())
		configuration_init(e.previous_configuration, e.previous_data)
	}
	value1: base.Js_Value
	if e.previous_configuration != nil do value1 = configuration_get_value(e.previous_configuration, section, o, e.previous_workspace)
	value2 := configuration_get_value(e.current_configuration, section, o, e.current_workspace)
	return !base.js_value_equals(value1, value2)
}
