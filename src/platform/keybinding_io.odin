// Ported from vscode/src/vs/workbench/services/keybinding/common/keybindingIO.ts (MIT)
package platform

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"

// An entry of keybindings.json.
User_Keybinding_Item :: struct {
	keybinding:   base.Keybinding, // no chords: none
	command:      string, // interned; "" when absent
	command_args: base.Js_Value, // borrowed from the parsed file
	when_:        ^Context_Key_Expression,
	system_wide:  bool,
	source_key:   string, // the `key` field; borrowed from the parsed file
}

@(private)
read_user_keybinding_item :: proc(input: ^base.Js_Object, allocator: runtime.Allocator) -> (item: User_Keybinding_Item) {
	if key, ok := base.js_object_get(input, "key").(string); ok {
		item.source_key = key
		item.keybinding = base.keybinding_parser_parse_keybinding(key, allocator).? or_else {}
	}
	if when_, ok := base.js_object_get(input, "when").(string); ok do item.when_ = context_key_expr_deserialize(when_)
	if command, ok := base.js_object_get(input, "command").(string); ok && command != "" do item.command = intern(command)
	item.command_args = base.js_object_get(input, "args")
	item.system_wide, _ = base.js_object_get(input, "systemWide").(bool)
	return
}

@(private = "file")
json_text :: proc(text: string) -> string {
	return base.js_value_stringify(text, allocator = context.temp_allocator)
}

// Like an entry of keybindings.json. Nothing for an item without keys.
write_keybinding_item :: proc(b: ^strings.Builder, item: ^Resolved_Keybinding_Item) {
	INDENT :: "                                     "
	keybinding, ok := item.resolved_keybinding.?
	if !ok do return
	key := json_text(keybinding.get_user_settings_label(keybinding.data, context.temp_allocator).? or_else "")
	fmt.sbprintf(b, "{{ \"key\": %s,", key)
	for _ in len(key) + 1 ..< 24 do strings.write_byte(b, ' ')
	fmt.sbprintf(b, " \"command\": %s", json_text(item.command) if item.command != "" else "null")
	if item.when_ != nil do fmt.sbprintf(b, ",\n%s\"when\": %s", INDENT, json_text(context_key_expression_serialize(item.when_, context.temp_allocator)))
	if !base.js_value_is_falsy(item.command_args) do fmt.sbprintf(b, ",\n%s\"args\": %s", INDENT, base.js_value_stringify(item.command_args, allocator = context.temp_allocator))
	// Copied into the user's keybindings, a default system-wide keybinding would register always, regardless of `when`.
	if item.system_wide && !item.is_default do fmt.sbprintf(b, ",\n%s\"systemWide\": true", INDENT)
	strings.write_string(b, " }")
}
