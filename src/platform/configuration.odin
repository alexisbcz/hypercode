// Ported from vscode/src/vs/platform/configuration/common/configuration.ts and configurationVariables.ts (MIT)
package platform

import "core:fmt"
import "core:strconv"
import "core:strings"
import "hc:base"

Configuration_Target :: enum u8 {
	Application = 1,
	User,
	User_Local,
	User_Remote,
	Workspace,
	Workspace_Folder,
	Default,
	Memory,
	Layout,
}

configuration_target_to_string :: proc(target: Configuration_Target) -> string {
	switch target {
	case .Application: return "APPLICATION"
	case .User: return "USER"
	case .User_Local: return "USER_LOCAL"
	case .User_Remote: return "USER_REMOTE"
	case .Workspace: return "WORKSPACE"
	case .Workspace_Folder: return "WORKSPACE_FOLDER"
	case .Default: return "DEFAULT"
	case .Memory: return "MEMORY"
	case .Layout: return "LAYOUT"
	}
	return ""
}

// The zero value asks for the plain value. `override_identifier` is a language id.
Configuration_Overrides :: struct {
	override_identifier: string, // "" when absent
	resource:            Maybe(base.Uri),
}

Configuration_Inspect_Overrides :: struct {
	using overrides:                     Configuration_Overrides,
	exclude_filtered_workspace_settings: bool, // upstream's includeFilteredWorkspaceSettings === false
}

Configuration_Update_Overrides :: struct {
	override_identifiers: []string,
	resource:             Maybe(base.Uri),
}

// The changed keys of one language.
Configuration_Override_Change :: struct {
	identifier: string,
	keys:       []string,
}

// The slices are allocated, the strings are borrowed from the models or interned.
Configuration_Change :: struct {
	keys:      []string,
	overrides: []Configuration_Override_Change,
}

configuration_change_destroy :: proc(c: Configuration_Change, allocator := context.allocator) {
	for o in c.overrides do delete(o.keys, allocator)
	delete(c.overrides, allocator)
	delete(c.keys, allocator)
}

Inspect_Value_Override :: struct {
	identifiers: []string,
	value:       base.Js_Value,
}

// nil values are `undefined`.
Inspect_Value :: struct {
	value:     base.Js_Value,
	override:  base.Js_Value, // the value for the override identifier only
	overrides: []Inspect_Value_Override, // for every identifier
	merged:    base.Js_Value, // upstream's defaultValue, userValue, ...
}

inspect_value_is_defined :: proc(v: Inspect_Value) -> bool {
	return v.value != nil || v.override != nil || len(v.overrides) > 0
}

// The value of a setting in every layer. Allocated by configuration_service_inspect; strings and trees borrow from the models
// until the next configuration change.
Configuration_Value :: struct {
	value:                base.Js_Value,
	targets:              [Configuration_Target]Inspect_Value,
	override_identifiers: []string, // the languages that have a value of their own
}

get_config_value_in_target :: proc(v: Configuration_Value, target: Configuration_Target) -> base.Js_Value {
	return v.targets[target].merged
}

// Whether the value comes from anything but the defaults or the memory layer.
configuration_value_is_configured :: proc(v: Configuration_Value) -> bool {
	for target in ([?]Configuration_Target{.Application, .User, .User_Local, .User_Remote, .Workspace, .Workspace_Folder, .Layout}) {
		if v.targets[target].merged != nil do return true
	}
	return false
}

Configuration_Keys :: struct {
	default, user, workspace, workspace_folder: []string,
}

// ---------------------------------------------------------------------------------------------------------------------
// Value trees: {"a.b": 1} <-> {"a": {"b": 1}}

@(private = "file")
is_object :: proc(v: base.Js_Value) -> bool {
	_, ok := v.(^base.Js_Object)
	return ok
}

@(private)
configuration_report_conflict :: proc(source, message: string) {
	if source != "" do fmt.eprintfln("Conflict in settings file %s: %s", source, message)
	else do fmt.eprintln(message)
}

// Copies the values. `source` names the settings file in messages.
to_values_tree :: proc(properties: ^base.Js_Object, source := "", allocator := context.allocator) -> ^base.Js_Object {
	root := base.js_object_create(allocator)
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&properties.props, &cursor) do add_to_value_tree(root, key, value, source)
	return root
}

// Copies the value.
add_to_value_tree :: proc(root: ^base.Js_Object, key: string, value: base.Js_Value, source := "") {
	curr := root
	start := 0
	for {
		dot := strings.index_byte(key[start:], '.')
		if dot < 0 do break
		segment := key[start:start + dot]
		path := key[:start + dot]
		start += dot + 1
		child := base.js_object_get(curr, segment)
		switch c in child {
		case nil:
			next := base.js_object_create(curr.allocator)
			base.js_object_set(curr, segment, next)
			curr = next
		case ^base.Js_Object: curr = c
		case base.Js_Null:
			configuration_report_conflict(source, fmt.tprintf("Ignoring %s as %s is null", key, path))
			return
		case bool, f64, string, ^base.Js_Array:
			configuration_report_conflict(source, fmt.tprintf("Ignoring %s as %s is %s", key, path, base.js_value_stringify(child, allocator = context.temp_allocator)))
			return
		}
	}
	base.js_object_set(curr, key[start:], base.js_value_clone(value, curr.allocator))
}

remove_from_value_tree :: proc(tree: ^base.Js_Object, key: string) {
	dot := strings.index_byte(key, '.')
	if dot < 0 {
		base.js_object_delete(tree, key)
		return
	}
	child, ok := base.js_object_get(tree, key[:dot]).(^base.Js_Object)
	if !ok do return
	remove_from_value_tree(child, key[dot + 1:])
	if base.js_map_len(&child.props) == 0 do base.js_object_delete(tree, key[:dot])
}

// Borrowed; nil is `undefined`. "" returns the whole tree.
get_configuration_value :: proc(config: ^base.Js_Object, setting_path: string) -> base.Js_Value {
	if config == nil do return nil
	current: base.Js_Value = config
	if setting_path == "" do return current
	rest := setting_path
	for component in strings.split_iterator(&rest, ".") {
		#partial switch c in current {
		case ^base.Js_Object: current = base.js_object_get(c, component)
		case ^base.Js_Array:
			index, ok := strconv.parse_int(component, 10)
			current = c.items[index] if ok && index >= 0 && index < len(c.items) else nil
		case: return nil
		}
	}
	return current
}

// Adds the entries of `add` to `target`; values are copied.
configuration_merge :: proc(target, add: ^base.Js_Object, overwrite: bool) {
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&add.props, &cursor) {
		if key == "__proto__" do continue
		if !base.js_object_has(target, key) {
			base.js_object_set(target, key, base.js_value_clone(value, target.allocator))
			continue
		}
		existing := base.js_object_get(target, key)
		if is_object(existing) && is_object(value) {
			configuration_merge(existing.(^base.Js_Object), value.(^base.Js_Object), overwrite)
		} else if overwrite {
			base.js_object_set(target, key, base.js_value_clone(value, target.allocator))
		}
	}
}

// "[a][b]" -> "a, b"
get_language_tag_setting_plain_key :: proc(setting_key: string, allocator := context.allocator) -> string {
	s := strings.trim_suffix(strings.trim_prefix(setting_key, "["), "]")
	out, was_allocated := strings.replace_all(s, "][", ", ", allocator)
	return out if was_allocated else strings.clone(out, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Variables such as ${workspaceFolder} and ${env:NAME}. Offsets are bytes.

// Slices of the parsed text.
Configuration_Variable :: struct {
	id:    string,
	inner: string,
	name:  string,
	arg:   Maybe(string),
}

// `end` is the offset of the closing brace.
parse_configuration_variable :: proc(value: string, start: int) -> (replacement: Configuration_Variable, end: int, ok: bool) {
	if !strings.has_prefix(value[min(start, len(value)):], "${") do return
	end = start + 2
	brace_count := 1
	for ; end < len(value); end += 1 {
		if value[end] == '{' {
			brace_count += 1
		} else if value[end] == '}' {
			brace_count -= 1
			if brace_count == 0 do break
		}
	}
	if brace_count != 0 do return {}, 0, false
	replacement.id = value[start:end + 1]
	replacement.inner = value[start + 2:end]
	replacement.name = replacement.inner
	// `${:}` is the shorthand for `${pathListSeparator}`, so its colon is the name, not a separator
	if colon := strings.index_byte(replacement.inner, ':'); replacement.inner != ":" && colon >= 0 {
		replacement.name = replacement.inner[:colon]
		replacement.arg = replacement.inner[colon + 1:]
	}
	return replacement, end, true
}

has_configuration_variable :: proc(value: string) -> bool {
	unmatched := 0
	#reverse for c, offset in transmute([]u8)value {
		if c == '}' {
			unmatched += 1
		} else if c == '{' && unmatched > 0 {
			unmatched -= 1
			if offset > 0 && value[offset - 1] == '$' do return true
		}
	}
	return false
}
