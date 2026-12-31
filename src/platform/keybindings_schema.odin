// Ported from the KeybindingsJsonSchema class of vscode/src/vs/workbench/services/keybinding/browser/keybindingService.ts (MIT)
package platform

import "base:runtime"
import "core:mem/virtual"
import "core:strings"
import "hc:base"

@(private = "file")
SCHEMA_ID :: "vscode://schemas/keybindings"

// The schema of keybindings.json, which knows all commands. Built anew on every update.
@(private)
Keybindings_Json_Schema :: struct {
	root:         base.Json_Schema, // registered; its parts are in the arena
	arena:        virtual.Arena,
	registration: base.Disposable,
}

@(private)
keybindings_json_schema_create :: proc() -> ^Keybindings_Json_Schema {
	s := new(Keybindings_Json_Schema, heap())
	s.registration = json_contribution_registry_register_schema(get_json_contribution_registry(), SCHEMA_ID, &s.root)
	return s
}

@(private)
keybindings_json_schema_destroy :: proc(s: ^Keybindings_Json_Schema) {
	base.dispose(&s.registration)
	virtual.arena_destroy(&s.arena)
	free(s, heap())
}

@(private = "file")
schema :: proc(value: base.Json_Schema, allocator: runtime.Allocator) -> ^base.Json_Schema {
	return new_clone(value, allocator)
}

@(private = "file")
schemas :: proc(allocator: runtime.Allocator, values: ..^base.Json_Schema) -> []^base.Json_Schema {
	out := make([]^base.Json_Schema, len(values), allocator)
	copy(out, values)
	return out
}

@(private = "file")
strings_of :: proc(allocator: runtime.Allocator, values: ..string) -> []string {
	out := make([]string, len(values), allocator)
	copy(out, values)
	return out
}

@(private = "file")
Names :: struct {
	known:                           base.Js_Set(string),
	commands, removals:              [dynamic]base.Js_Value,
	descriptions:                    [dynamic]string,
}

@(private = "file")
add_known_command :: proc(n: ^Names, id, description: string, allocator: runtime.Allocator) {
	if id == "" || id[0] == '_' || !base.js_set_add(&n.known, id) do return
	name := strings.clone(id, allocator)
	append(&n.commands, name)
	append(&n.descriptions, strings.clone(description, allocator))
	// Also add the negative form for keybinding removal
	append(&n.removals, strings.concatenate({"-", name}, allocator))
}

// The additions stay borrowed until the next update.
@(private)
keybindings_json_schema_update :: proc(s: ^Keybindings_Json_Schema, additional: []^base.Json_Schema) {
	old := s.arena
	s.arena = {}
	err := virtual.arena_init_growing(&s.arena)
	assert(err == nil, "out of memory")
	a := virtual.arena_allocator(&s.arena)

	names: Names
	base.js_set_init(&names.known, context.temp_allocator)
	names.commands.allocator = a
	names.removals.allocator = a
	names.descriptions.allocator = a
	command_schemas := make([dynamic]^base.Json_Schema, a)
	for command in commands_registry_get_commands(context.temp_allocator) {
		description := command.metadata.description if command.metadata != nil else ""
		if description == "" do if action, ok := menu_registry_get_command(command.id); ok do description = action.title.value
		add_known_command(&names, command.id, description, a)
		if command.metadata == nil || len(command.metadata.args) != 1 || command.metadata.args[0].schema == nil do continue
		arg := command.metadata.args[0]
		condition := schema({required = strings_of(a, "command")}, a)
		base.js_map_init(&condition.properties, a)
		base.js_map_set(&condition.properties, "command", schema({const_ = strings.clone(command.id, a)}, a))
		consequence := schema({}, a)
		if !arg.is_optional && len(arg.schema.required) > 0 do consequence.required = strings_of(a, "args")
		base.js_map_init(&consequence.properties, a)
		base.js_map_set(&consequence.properties, "args", arg.schema)
		append(&command_schemas, schema({if_ = condition, then_ = consequence}, a))
	}
	for id in menu_registry_get_command_ids(context.temp_allocator) do add_known_command(&names, id, "", a)
	append(&command_schemas, ..additional)

	ref :: proc(to: string, alloc: runtime.Allocator) -> ^base.Json_Schema {return schema({ref = to}, alloc)}
	root := base.Json_Schema {
		id                    = SCHEMA_ID,
		type                  = {.Array},
		title                 = "Keybindings configuration",
		allow_trailing_commas = true,
		allow_comments        = true,
	}
	base.js_map_init(&root.definitions, a)

	sizes := base.js_array_create(a)
	append(&sizes.items, base.js_object_create(a), base.js_object_create(a))
	group := schema({type = {.Object}}, a)
	base.js_map_init(&group.properties, a)
	base.js_map_set(&group.properties, "groups", schema({ref = "#/definitions/editorGroupsSchema", default = sizes}, a))
	base.js_map_set(&group.properties, "size", schema({type = {.Number}, default = 0.5}, a))
	base.js_map_set(&root.definitions, "editorGroupsSchema", schema({type = {.Array}, items = group}, a))
	base.js_map_set(&root.definitions, "commandNames", schema({
		type = {.String}, enum_ = names.commands[:], enum_descriptions = names.descriptions[:], description = "Name of the command to execute",
	}, a))
	// The repetition of this clause here and below is intentional: one is for nice diagnostics & one is for code completion.
	base.js_map_set(&root.definitions, "commandType", schema({any_of = schemas(a,
		ref("#/definitions/commandNames", a),
		schema({
			type = {.String}, enum_ = names.removals[:], enum_descriptions = names.descriptions[:],
			description = "Name of the command to remove keyboard shortcut for",
		}, a),
		schema({type = {.String}}, a),
	)}, a))
	base.js_map_set(&root.definitions, "commandsSchemas", schema({all_of = command_schemas[:]}, a))

	body := base.js_object_create(a)
	base.js_object_set(body, "key", "$1")
	base.js_object_set(body, "command", "$2")
	base.js_object_set(body, "when", "$3")
	snippets := make([]base.Json_Schema_Snippet, 1, a)
	snippets[0] = {body = body}
	item := schema({required = strings_of(a, "key"), type = {.Object}, default_snippets = snippets, ref = "#/definitions/commandsSchemas"}, a)
	base.js_map_init(&item.properties, a)
	base.js_map_set(&item.properties, "key", schema({type = {.String}, description = "Key or key sequence (separated by space)"}, a))
	base.js_map_set(&item.properties, "command", schema({any_of = schemas(a,
		schema({
			if_   = schema({type = {.Array}}, a),
			then_ = schema({
				not           = schema({type = {.Array}}, a),
				error_message = "Incorrect type. Expected \"string\". The field 'command' does not support running multiple commands. Use command 'runCommands' to pass it multiple commands to run.",
			}, a),
			else_ = ref("#/definitions/commandType", a),
		}, a),
		ref("#/definitions/commandType", a),
	)}, a))
	base.js_map_set(&item.properties, "when", schema({type = {.String}, description = "Condition when the key is active."}, a))
	base.js_map_set(&item.properties, "args", schema({description = "Arguments to pass to the command to execute."}, a))
	base.js_map_set(&item.properties, "systemWide", schema({
		type = {.Boolean}, default = false,
		markdown_description = "When `true`, registers this keybinding as a system-wide (OS global) shortcut that fires even when the application is not focused. Desktop only. Only single key combinations are supported (no chords), and any `when` clause is ignored for the global trigger.",
	}, a))
	root.items = item

	s.root = root
	virtual.arena_destroy(&old)
	json_contribution_registry_notify_schema_changed(get_json_contribution_registry(), SCHEMA_ID)
}
