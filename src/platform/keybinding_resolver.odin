// Ported from vscode/src/vs/platform/keybinding/common/keybindingResolver.ts (MIT)
package platform

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "hc:base"

Keybinding_Result_Kind :: enum u8 {
	No_Matching_Kb,
	More_Chords_Needed,
	Kb_Found,
}

Resolution_Result :: struct {
	kind:         Keybinding_Result_Kind,
	command_id:   string,
	command_args: base.Js_Value,
	is_bubble:    bool,
	item:         ^Resolved_Keybinding_Item, // borrowed until the keybindings change
}

// Immutable once created. Everything is in its arena, except the resolved keybindings, commands and arguments.
Keybinding_Resolver :: struct {
	arena:                  virtual.Arena,
	defaults:               []^Resolved_Keybinding_Item,
	keybindings:            []^Resolved_Keybinding_Item,
	default_bound_commands: base.Js_Set(string),
	by_first_chord:         base.Js_Map(string, ^[dynamic]^Resolved_Keybinding_Item),
	by_command:             base.Js_Map(string, ^[dynamic]^Resolved_Keybinding_Item),
	log_data:               rawptr,
	log:                    proc(data: rawptr, text: string), // optional
}

@(private = "file")
Items :: [dynamic]^Resolved_Keybinding_Item

// `fill` adds the items, with commands like "-command" for removals, from the lowest to the highest priority. It must allocate
// them with resolved_keybinding_item_create and the given allocator.
@(private)
keybinding_resolver_create :: proc(
	data: rawptr, fill: proc(data: rawptr, defaults, overrides: ^[dynamic]^Resolved_Keybinding_Item, allocator: runtime.Allocator), aliases: []^Keybinding_Alias,
	log_data: rawptr = nil, log: proc(data: rawptr, text: string) = nil,
) -> ^Keybinding_Resolver {
	r := new(Keybinding_Resolver, heap())
	err := virtual.arena_init_growing(&r.arena)
	assert(err == nil, "out of memory")
	allocator := virtual.arena_allocator(&r.arena)
	r.log_data, r.log = log_data, log
	defaults, overrides: Items
	defaults.allocator = allocator
	overrides.allocator = allocator
	fill(data, &defaults, &overrides, allocator)
	apply_aliases(&defaults, &overrides, aliases, allocator)

	base.js_set_init(&r.default_bound_commands, allocator)
	base.js_map_init(&r.by_first_chord, allocator)
	base.js_map_init(&r.by_command, allocator)
	r.defaults = defaults[:]
	for item in defaults do if item.command != "" && item.command[0] != '-' do base.js_set_add(&r.default_bound_commands, item.command)
	all := make(Items, 0, len(defaults) + len(overrides), allocator)
	append(&all, ..defaults[:])
	append(&all, ..overrides[:])
	r.keybindings = handle_removals(all[:], allocator)
	for k in r.keybindings {
		if len(k.chords) == 0 do continue // unbound
		// Substitute with constants that are registered after startup -
		// https://github.com/microsoft/vscode/issues/174218#issuecomment-1437972127
		if k.when_ != nil {
			when_ := context_key_expression_substitute_constants(k.when_)
			if when_ != nil && when_.type == .False do continue // the condition is false
		}
		add_key_press(r, k.chords[0], k, allocator)
	}
	return r
}

@(private)
keybinding_resolver_destroy :: proc(r: ^Keybinding_Resolver) {
	virtual.arena_destroy(&r.arena)
	free(r, heap())
}

// Whether `a` can only be true when `b` is.
when_is_entirely_included :: proc(a, b: ^Context_Key_Expression) -> bool {
	if b == nil || b.type == .True do return true
	if a == nil || a.type == .True do return false
	return context_key_expression_implies(a, b)
}

@(private = "file")
is_targeted_for_removal :: proc(default: ^Resolved_Keybinding_Item, keypress: []string, when_: ^Context_Key_Expression) -> bool {
	for key, i in keypress do if i >= len(default.chords) || key != default.chords[i] do return false
	// `true` means always, as does nil.
	if when_ != nil && when_.type != .True {
		if default.when_ == nil do return false
		// Implication instead of equality, so that a removal still matches when the condition of the default keybinding becomes
		// more specific across updates. See https://github.com/microsoft/vscode/issues/293802
		if !when_is_entirely_included(context_key_expression_substitute_constants(default.when_), context_key_expression_substitute_constants(when_)) do return false
	}
	return true
}

@(private = "file")
handle_removals :: proc(rules: []^Resolved_Keybinding_Item, allocator: runtime.Allocator) -> []^Resolved_Keybinding_Item {
	// A first pass collects the removals.
	removals: base.Js_Map(string, ^Items)
	base.js_map_init(&removals, context.temp_allocator)
	for rule in rules do if strings.has_prefix(rule.command, "-") {
		list := base.js_map_get(&removals, rule.command[1:]) or_else nil
		if list == nil {
			list = new(Items, context.temp_allocator)
			list.allocator = context.temp_allocator
			base.js_map_set(&removals, rule.command[1:], list)
		}
		append(list, rule)
	}
	if base.js_map_len(&removals) == 0 do return rules
	// A second pass keeps only the keybindings that are not removed.
	result := make(Items, allocator)
	outer: for rule in rules {
		if strings.has_prefix(rule.command, "-") do continue
		if rule.command != "" && rule.is_default {
			if list := base.js_map_get(&removals, rule.command) or_else nil; list != nil {
				for removal in list do if is_targeted_for_removal(rule, removal.chords, removal.when_) do continue outer
			}
		}
		append(&result, rule)
	}
	return result[:]
}

@(private = "file")
apply_aliases :: proc(defaults, overrides: ^Items, aliases: []^Keybinding_Alias, allocator: runtime.Allocator) {
	if len(aliases) == 0 do return
	is_removal_of :: proc(rule: ^Resolved_Keybinding_Item, source: string) -> bool {
		return strings.has_prefix(rule.command, "-") && rule.command[1:] == source
	}
	inherit :: proc(rules: ^Items, from: []^Keybinding_Alias, alloc: runtime.Allocator) -> Items {
		result := make(Items, alloc)
		for rule in rules {
			append(&result, rule)
			for alias in from do if rule.command == alias.source {
				item := new_clone(rule^, alloc)
				item.command = alias.command
				item.command_args = nil
				item.bubble = false
				item.when_ = alias.when_
				item.is_default = true
				item.system_wide = false
				item.repeat = nil
				append(&result, item)
			}
		}
		return result
	}
	// The condition of a removal describes where the source applies, so it removes the keybindings of the alias wherever the alias
	// applies.
	source_removals := make(Items, context.temp_allocator)
	for list in ([2]^Items{defaults, overrides}) do for rule in list {
		for alias in aliases do if is_removal_of(rule, alias.source) {
			append(&source_removals, rule)
			break
		}
	}
	inherited := inherit(defaults, aliases, allocator)
	kept := make(Items, allocator)
	outer: for rule in inherited {
		for alias in aliases do if rule.command == alias.command {
			for removal in source_removals do if is_removal_of(removal, alias.source) && is_targeted_for_removal(rule, removal.chords, nil) do continue outer
		}
		append(&kept, rule)
	}
	defaults^ = kept
	overrides^ = inherit(overrides, aliases, allocator)
}

@(private = "file")
add_key_press :: proc(r: ^Keybinding_Resolver, keypress: string, item: ^Resolved_Keybinding_Item, allocator: runtime.Allocator) {
	conflicts := base.js_map_get(&r.by_first_chord, keypress) or_else nil
	if conflicts == nil {
		conflicts = new(Items, allocator)
		conflicts.allocator = allocator
		base.js_map_set(&r.by_first_chord, keypress, conflicts)
	}
	#reverse for conflict in conflicts {
		if conflict.command == item.command do continue
		// Test if the shorter keybinding is a prefix of the longer one. If it is, it effectively will shadow the longer one and is
		// considered a conflict.
		is_prefix := true
		for i in 1 ..< min(len(conflict.chords), len(item.chords)) do if conflict.chords[i] != item.chords[i] {
			is_prefix = false
			break
		}
		// `item` completely overwrites `conflict`
		if is_prefix && when_is_entirely_included(conflict.when_, item.when_) do remove_from_lookup(r, conflict)
	}
	append(conflicts, item)
	if item.command == "" do return
	list := base.js_map_get(&r.by_command, item.command) or_else nil
	if list == nil {
		list = new(Items, allocator)
		list.allocator = allocator
		base.js_map_set(&r.by_command, item.command, list)
	}
	append(list, item)
}

@(private = "file")
remove_from_lookup :: proc(r: ^Keybinding_Resolver, item: ^Resolved_Keybinding_Item) {
	list := base.js_map_get(&r.by_command, item.command) or_else nil
	if list == nil do return
	for other, i in list do if other == item {
		ordered_remove(list, i)
		return
	}
}

// The most specific first. The slice is owned by the caller.
keybinding_resolver_lookup_keybindings :: proc(r: ^Keybinding_Resolver, command_id: string, allocator := context.allocator) -> []^Resolved_Keybinding_Item {
	list := base.js_map_get(&r.by_command, command_id) or_else nil
	if list == nil do return nil
	out := make([]^Resolved_Keybinding_Item, len(list), allocator)
	for item, i in list do out[len(list) - 1 - i] = item
	return out
}

// nil when there is none.
keybinding_resolver_lookup_primary_keybinding :: proc(r: ^Keybinding_Resolver, command_id: string, ctx: ^Context_Key_Service, enforce_context_check := false) -> ^Resolved_Keybinding_Item {
	list := base.js_map_get(&r.by_command, command_id) or_else nil
	if list == nil || len(list) == 0 do return nil
	if len(list) == 1 && !enforce_context_check do return list[0]
	#reverse for item in list do if context_key_service_context_matches_rules(ctx, item.when_) do return item
	return nil if enforce_context_check else list[len(list) - 1]
}

@(private = "file")
when_explanation :: proc(when_: ^Context_Key_Expression) -> string {
	return context_key_expression_serialize(when_, context.temp_allocator) if when_ != nil else "no when condition"
}

@(private = "file")
source_explanation :: proc(kb: ^Resolved_Keybinding_Item) -> string {
	if kb.extension_id != "" do return fmt.tprintf("%s extension %s", "built-in" if kb.is_builtin_extension else "user", kb.extension_id)
	return "built-in" if kb.is_default else "user"
}

// Looks up the pressed chords; `current_chords` are those before `keypress`.
keybinding_resolver_resolve :: proc(r: ^Keybinding_Resolver, ctx: Context_Key_Context, current_chords: []string, keypress: string) -> Resolution_Result {
	pressed := make([]string, len(current_chords) + 1, context.temp_allocator)
	copy(pressed, current_chords)
	pressed[len(current_chords)] = keypress
	if r.log != nil do r.log(r.log_data, fmt.tprintf("| Resolving %s", strings.join(pressed, ",", context.temp_allocator)))
	candidates := base.js_map_get(&r.by_first_chord, pressed[0]) or_else nil
	if candidates == nil {
		// No bindings with such a first chord
		if r.log != nil do r.log(r.log_data, "\\ No keybinding entries.")
		return {}
	}
	count := 0
	result: ^Resolved_Keybinding_Item
	outer: #reverse for candidate in candidates {
		// The number of pressed chords can't be more than the number of chords in a keybinding to invoke.
		if len(pressed) > len(candidate.chords) && len(pressed) > 1 do continue
		for i in 1 ..< len(pressed) do if candidate.chords[i] != pressed[i] do continue outer
		count += 1
		if result == nil && (candidate.when_ == nil || context_key_expression_evaluate(candidate.when_, ctx)) do result = candidate
	}
	if result == nil {
		if r.log != nil do r.log(r.log_data, fmt.tprintf("\\ From %d keybinding entries, no when clauses matched the context.", count))
		return {}
	}
	// Check we got all chords necessary to be sure a particular keybinding needs to be invoked.
	if len(pressed) < len(result.chords) {
		if r.log != nil do r.log(r.log_data, fmt.tprintf("\\ From %d keybinding entries, awaiting %d more chord(s), when: %s, source: %s.", count, len(result.chords) - len(pressed), when_explanation(result.when_), source_explanation(result)))
		return {kind = .More_Chords_Needed, item = result}
	}
	if r.log != nil do r.log(r.log_data, fmt.tprintf("\\ From %d keybinding entries, matched %s, when: %s, source: %s.", count, result.command, when_explanation(result.when_), source_explanation(result)))
	return {.Kb_Found, result.command, result.command_args, result.bubble, result}
}
