// Ported from vscode/src/vs/platform/keybinding/common/keybindingsRegistry.ts (MIT)
package platform

import "core:slice"
import "core:strings"
import "hc:base"

Keybinding_Weight :: enum int {
	Editor_Core       = 0,
	Editor_Contrib    = 100,
	Workbench_Contrib = 200,
	Sessions_Contrib  = 250,
	Builtin_Extension = 300,
	External_Extension = 400,
}

// Key combinations made of base.KEY_MOD_* | u32(base.Key_Code), or base.key_chord. 0: none.
Platform_Keys :: struct {
	primary:   u32,
	secondary: []u32,
}

// `win`, `linux` and `mac` replace the general keys on their platform.
Keybindings :: struct {
	primary:   u32,
	secondary: []u32,
	win:       Maybe(Platform_Keys),
	linux:     Maybe(Platform_Keys),
	mac:       Maybe(Platform_Keys),
}

// Copied on registration, with everything it points to (expressions live until shutdown anyway).
Keybinding_Rule :: struct {
	using keys:  Keybindings,
	id:          string, // the command; "^id" lets the key event bubble
	weight:      int, // Keybinding_Weight plus something
	args:        base.Js_Value,
	when_:       ^Context_Key_Expression,
	system_wide: bool,
	repeat:      ^Context_Key_Expression, // while true, the last chord alone runs the command again for a second
}

Extension_Keybinding_Rule :: struct {
	keybinding:           base.Keybinding, // nothing without chords
	id:                   string,
	args:                 base.Js_Value,
	weight:               int,
	when_:                ^Context_Key_Expression,
	extension_id:         string,
	is_builtin_extension: bool,
}

Command_And_Keybinding_Rule :: struct {
	using rule: Keybinding_Rule,
	data:       rawptr,
	handler:    Command_Handler,
	metadata:   ^Command_Metadata,
}

// Lets a command have the keybindings of another one while `when_` holds.
Keybinding_Alias :: struct {
	command: string,
	source:  string,
	when_:   ^Context_Key_Expression,
}

// Borrowed from the registry.
Keybinding_Item :: struct {
	keybinding:           base.Keybinding,
	command:              string,
	command_args:         base.Js_Value,
	when_:                ^Context_Key_Expression,
	weight1:              int,
	weight2:              int,
	extension_id:         string,
	is_builtin_extension: bool,
	system_wide:          bool,
	repeat:               ^Context_Key_Expression,
}

// One global instance, see get_keybindings_registry. Main thread only.
Keybindings_Registry :: struct {
	core:       [dynamic]^Keybinding_Item,
	rules:      [dynamic]^Keybinding_Rule,
	extensions: [dynamic]^Keybinding_Item,
	aliases:    [dynamic]^Keybinding_Alias,
	merged:     [dynamic]^Keybinding_Item, // sorted; valid when merged_ok
	merged_ok:  bool,
	version:    int, // changes with every registration: the keybinding service rebuilds its resolver lazily
}

@(private = "file")
keybindings_registry: Keybindings_Registry

get_keybindings_registry :: proc() -> ^Keybindings_Registry {
	r := &keybindings_registry
	if r.core.allocator.procedure == nil {
		r.core.allocator = heap()
		r.rules.allocator = heap()
		r.extensions.allocator = heap()
		r.aliases.allocator = heap()
		r.merged.allocator = heap()
	}
	return r
}

@(private)
keybindings_registry_shutdown :: proc() {
	r := &keybindings_registry
	for item in r.core do item_free(item)
	for item in r.extensions do item_free(item)
	for rule in r.rules do rule_free(rule)
	for alias in r.aliases do free(alias, heap())
	delete(r.core)
	delete(r.rules)
	delete(r.extensions)
	delete(r.aliases)
	delete(r.merged)
	r^ = {}
}

@(private = "file")
changed :: proc() {
	keybindings_registry.merged_ok = false
	keybindings_registry.version += 1
}

@(private = "file")
item_free :: proc(item: ^Keybinding_Item) {
	base.keybinding_destroy(item.keybinding, heap())
	base.js_value_destroy(item.command_args, heap())
	free(item, heap())
}

@(private = "file")
keys_clone :: proc(keys: Maybe(Platform_Keys)) -> Maybe(Platform_Keys) {
	k, ok := keys.?
	if !ok do return nil
	return Platform_Keys{k.primary, slice.clone(k.secondary, heap())}
}

@(private = "file")
rule_free :: proc(rule: ^Keybinding_Rule) {
	delete(rule.secondary, heap())
	if k, ok := rule.win.?; ok do delete(k.secondary, heap())
	if k, ok := rule.linux.?; ok do delete(k.secondary, heap())
	if k, ok := rule.mac.?; ok do delete(k.secondary, heap())
	base.js_value_destroy(rule.args, heap())
	free(rule, heap())
}

@(private = "file")
bind_to_platform :: proc(keys: Keybindings, os: base.Operating_System) -> Platform_Keys {
	chosen: Maybe(Platform_Keys)
	switch os {
	case .Windows: chosen = keys.win
	case .Macintosh: chosen = keys.mac
	case .Linux: chosen = keys.linux
	}
	return chosen.? or_else Platform_Keys{keys.primary, keys.secondary}
}

@(private = "file")
add_items :: proc(out: ^[dynamic]^Keybinding_Item, rule: ^Keybinding_Rule, os: base.Operating_System) {
	keys := bind_to_platform(rule.keys, os)
	add :: proc(list: ^[dynamic]^Keybinding_Item, from: ^Keybinding_Rule, key: u32, weight2: int, target: base.Operating_System) {
		keybinding, ok := base.decode_keybinding(key, target, heap()).?
		if !ok do return
		append(list, new_clone(Keybinding_Item {
			keybinding   = keybinding,
			command      = from.id,
			command_args = base.js_value_clone(from.args, heap()),
			when_        = from.when_,
			weight1      = from.weight,
			weight2      = weight2,
			system_wide  = from.system_wide,
			repeat       = from.repeat,
		}, heap()))
	}
	add(out, rule, keys.primary, 0, os)
	for key, i in keys.secondary do add(out, rule, key, -i - 1, os)
}

@(private = "file")
Rule_Registration :: struct {
	rule:  ^Keybinding_Rule,
	items: [dynamic]^Keybinding_Item,
}

// Dispose the result before shutdown. For a rule that stays, call register_keybinding_rule_forever instead.
register_keybinding_rule :: proc(rule: Keybinding_Rule) -> base.Disposable {
	registration := new(Rule_Registration, heap())
	registration.items.allocator = heap()
	registration.rule = rule_add(rule, &registration.items)
	return base.to_disposable(registration, proc(data: rawptr) {
		self := cast(^Rule_Registration)data
		r := get_keybindings_registry()
		for item in self.items {
			if i, ok := slice.linear_search(r.core[:], item); ok do ordered_remove(&r.core, i)
			item_free(item)
		}
		if i, ok := slice.linear_search(r.rules[:], self.rule); ok do ordered_remove(&r.rules, i)
		rule_free(self.rule)
		delete(self.items)
		free(self, heap())
		changed()
	})
}

register_keybinding_rule_forever :: proc(rule: Keybinding_Rule) {
	items: [dynamic]^Keybinding_Item
	items.allocator = heap()
	defer delete(items)
	rule_add(rule, &items)
}

@(private = "file")
rule_add :: proc(rule: Keybinding_Rule, items: ^[dynamic]^Keybinding_Item) -> ^Keybinding_Rule {
	r := get_keybindings_registry()
	copy := new_clone(rule, heap())
	copy.id = intern(rule.id)
	copy.args = base.js_value_clone(rule.args, heap())
	copy.secondary = slice.clone(rule.secondary, heap())
	copy.win = keys_clone(rule.win)
	copy.linux = keys_clone(rule.linux)
	copy.mac = keys_clone(rule.mac)
	add_items(items, copy, base.OS)
	append(&r.core, ..items[:])
	append(&r.rules, copy)
	changed()
	return copy
}

// Replaces all rules of extensions. Everything is copied.
set_extension_keybindings :: proc(rules: []Extension_Keybinding_Rule) {
	r := get_keybindings_registry()
	for item in r.extensions do item_free(item)
	clear(&r.extensions)
	for rule in rules {
		if len(rule.keybinding.chords) == 0 do continue
		append(&r.extensions, new_clone(Keybinding_Item {
			keybinding           = {slice.clone(rule.keybinding.chords, heap())},
			command              = intern(rule.id),
			command_args         = base.js_value_clone(rule.args, heap()),
			when_                = rule.when_,
			weight1              = rule.weight,
			extension_id         = intern(rule.extension_id) if rule.extension_id != "" else "",
			is_builtin_extension = rule.is_builtin_extension,
		}, heap()))
	}
	changed()
}

register_command_and_keybinding_rule :: proc(desc: Command_And_Keybinding_Rule) -> base.Disposable {
	return base.combined_disposable(
		register_keybinding_rule(desc.rule),
		commands_registry_register_command({id = desc.id, data = desc.data, handler = desc.handler, metadata = desc.metadata}),
	)
}

register_keybinding_alias :: proc(alias: Keybinding_Alias) -> base.Disposable {
	r := get_keybindings_registry()
	copy := new_clone(Keybinding_Alias{intern(alias.command), intern(alias.source), alias.when_}, heap())
	append(&r.aliases, copy)
	changed()
	return base.to_disposable(copy, proc(data: rawptr) {
		reg := get_keybindings_registry()
		if i, ok := slice.linear_search(reg.aliases[:], cast(^Keybinding_Alias)data); ok do ordered_remove(&reg.aliases, i)
		free(data, heap())
		changed()
	})
}

// Borrowed until the next registration.
get_keybinding_aliases :: proc() -> []^Keybinding_Alias {
	return get_keybindings_registry().aliases[:]
}

@(private = "file")
sort_items :: proc(items: []^Keybinding_Item) {
	slice.stable_sort_by_cmp(items, proc(a, b: ^Keybinding_Item) -> slice.Ordering {
		if a.weight1 != b.weight1 do return slice.cmp(a.weight1, b.weight1)
		if a.command != "" && b.command != "" {
			if order := strings.compare(a.command, b.command); order != 0 do return .Less if order < 0 else .Greater
		}
		return slice.cmp(a.weight2, b.weight2)
	})
}

// For the current system, from the lowest to the highest priority. Borrowed until the next registration.
get_default_keybindings :: proc() -> []^Keybinding_Item {
	r := get_keybindings_registry()
	if !r.merged_ok {
		clear(&r.merged)
		append(&r.merged, ..r.core[:])
		append(&r.merged, ..r.extensions[:])
		sort_items(r.merged[:])
		r.merged_ok = true
	}
	return r.merged[:]
}

// Without those of extensions. Owned by the caller, see keybinding_items_destroy; commands and expressions are shared.
get_default_keybindings_for_os :: proc(os: base.Operating_System) -> []^Keybinding_Item {
	out := make([dynamic]^Keybinding_Item, heap())
	for rule in get_keybindings_registry().rules do add_items(&out, rule, os)
	for item in out do item.system_wide = false
	sort_items(out[:])
	return out[:]
}

keybinding_items_destroy :: proc(items: []^Keybinding_Item) {
	for item in items do item_free(item)
	delete(items, heap())
}
