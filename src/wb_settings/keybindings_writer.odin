// Changes of keybindings.json. Behaviour follows
// vscode/src/vs/workbench/services/keybinding/common/keybindingEditing.ts (MIT).
package wb_settings

import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

Keybinding_Edit_Kind :: enum u8 {
	Change, // the entry gets other keys or another condition
	Add, // the command gets one more keybinding
	Remove,
	Reset, // the command only has its default keybindings
}

// The strings of `entry` and the texts are borrowed for the call.
Keybinding_Edit :: struct {
	kind:       Keybinding_Edit_Kind,
	command:    string,
	args:       base.Js_Value,
	old_key:    string, // as in the file; "" = the entry had no keys
	old_when:   string,
	is_default: bool,
	key, when_: string, // new; for Change and Add
}

// The file is changed with its comments kept; problems are shown to the user.
keybinding_edit :: proc(w: ^wb.Workbench, edit: Keybinding_Edit) -> ^base.Promise(struct{}) {
	Change :: struct {
		window: int,
		edit:   Keybinding_Edit,
	}
	c := new_clone(Change{w.id, edit}, heap())
	for s in ([?]^string{&c.edit.command, &c.edit.old_key, &c.edit.old_when, &c.edit.key, &c.edit.when_}) do s^ = strings.clone(s^, heap())
	c.edit.args = base.js_value_clone(edit.args, heap())
	return json_file_edit(w, base.uri_file(wb.application().paths.keybindings, context.temp_allocator), {c, proc(data: rawptr, root: base.Js_Value, steps: ^[dynamic]Json_Step) {
		c := (^Change)(data)
		w := wb.application_get_window(c.window)
		if w == nil do return
		list, _ := root.(^base.Js_Array)
		compute(w, &c.edit, list, steps)
	}, proc(data: rawptr) {
		c := (^Change)(data)
		for s in ([?]string{c.edit.command, c.edit.old_key, c.edit.old_when, c.edit.key, c.edit.when_}) do delete(s, heap())
		base.js_value_destroy(c.edit.args, heap())
		free(c, heap())
	}}, is_list = true)
}

@(private = "file")
step :: proc(steps: ^[dynamic]Json_Step, value: base.Js_Value, path: ..base.Json_Segment) {
	copied := make([]base.Json_Segment, len(path), context.temp_allocator)
	copy(copied, path)
	append(steps, Json_Step{copied, value})
}

@(private = "file")
text_of :: proc(item: base.Js_Value, key: string) -> string {
	o, ok := item.(^base.Js_Object)
	return wb.sh_text(base.js_object_get(o, key)) if ok else ""
}

// The same keys, however they are written.
@(private = "file")
same_keys :: proc(w: ^wb.Workbench, a, b: string) -> bool {
	if a == b do return true
	normal :: proc(w: ^wb.Workbench, text: string) -> string {
		for k in platform.keybinding_service_resolve_user_binding(w.services.keybindings, text) do return k.get_user_settings_label(k.data, context.temp_allocator).? or_else text
		return text
	}
	return a != "" && b != "" && normal(w, a) == normal(w, b)
}

@(private = "file")
same_when :: proc(a, b: string) -> bool {
	if a == b do return true
	return platform.context_key_expression_equals(platform.context_key_expr_deserialize(a), platform.context_key_expr_deserialize(b))
}

@(private = "file")
new_item :: proc(key, command, when_: string, args: base.Js_Value) -> base.Js_Value {
	o := base.js_object_create(context.temp_allocator)
	base.js_object_set(o, "key", key)
	base.js_object_set(o, "command", command)
	if when_ != "" do base.js_object_set(o, "when", when_)
	if args != nil do base.js_object_set(o, "args", base.js_value_clone(args, context.temp_allocator))
	return o
}

@(private = "file")
compute :: proc(w: ^wb.Workbench, e: ^Keybinding_Edit, list: ^base.Js_Array, steps: ^[dynamic]Json_Step) {
	items := list.items[:] if list != nil else nil
	count := len(items)
	removal := joined("-", e.command)
	add :: proc(steps: ^[dynamic]Json_Step, count: ^int, value: base.Js_Value) {
		step(steps, value, count^)
		count^ += 1
	}
	find :: proc(w: ^wb.Workbench, items: []base.Js_Value, command, key, when_: string) -> int {
		for item, i in items do if text_of(item, "command") == command && same_keys(w, text_of(item, "key"), key) && same_when(text_of(item, "when"), when_) do return i
		return -1
	}
	add_removal :: proc(w: ^wb.Workbench, e: ^Keybinding_Edit, items: []base.Js_Value, steps: ^[dynamic]Json_Step, count: ^int, removal: string) {
		if e.old_key == "" || find(w, items, removal, e.old_key, e.old_when) >= 0 do return
		add(steps, count, new_item(e.old_key, removal, e.old_when, nil))
	}
	switch e.kind {
	case .Add:
		if find(w, items, e.command, e.key, e.when_) < 0 do add(steps, &count, new_item(e.key, e.command, e.when_, e.args))
	case .Change:
		index := find(w, items, e.command, e.old_key, e.old_when) if !e.is_default && e.old_key != "" else -1
		if index >= 0 {
			step(steps, base.Js_Value(e.key), index, "key")
			old, _ := items[index].(^base.Js_Object)
			if e.when_ != "" do step(steps, base.Js_Value(e.when_), index, "when")
			else if old != nil && base.js_object_has(old, "when") do step(steps, nil, index, "when")
			return
		}
		add(steps, &count, new_item(e.key, e.command, e.when_, e.args))
		if e.is_default do add_removal(w, e, items, steps, &count, removal)
	case .Remove:
		if e.is_default {
			add_removal(w, e, items, steps, &count, removal)
			return
		}
		if index := find(w, items, e.command, e.old_key, e.old_when); index >= 0 do step(steps, nil, index)
	case .Reset:
		#reverse for item, i in items {
			command := text_of(item, "command")
			if command == e.command || command == removal do step(steps, nil, i)
		}
	}
}
