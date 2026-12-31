// Ported from vscode/src/vs/platform/quickinput/browser/helpQuickAccess.ts (MIT)
package platform_ui

import "core:mem"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"

HELP_QUICK_ACCESS_PREFIX :: "?"

// `data` is the prefix that the item brings up, as a ^string.
@(private = "file")
Help_Session :: struct {
	service: ^Quick_Input_Service,
	picker:  ^Quick_Pick,
	store:   base.Disposable_Store,
}

// The provider that lists all others. Upstream's workbench registers it for "?".
help_quick_access_provider_create :: proc(services: ^platform.Services) -> Quick_Access_Provider {
	return {data = services, provide = provide_help}
}

@(private = "file")
provide_help :: proc(data: rawptr, picker: ^Quick_Pick, _: base.Cancellation_Token, _: ^Quick_Access_Run_Options) -> base.Disposable {
	services := (^platform.Services)(data)
	s := make_new(Help_Session)
	s.service, s.picker = platform.services_get(services, Quick_Input_Service), picker
	s.store.items.allocator = heap()
	base.store_add(&s.store, base.subscribe(&picker.on_did_accept, s, proc(data: rawptr, _: Quick_Pick_Accept_Event) {
		s := (^Help_Session)(data)
		if len(s.picker.selected_items) == 0 do return
		quick_access_show(quick_input_service_quick_access(s.service), (^string)(s.picker.selected_items[0].data)^, {preserve_value = true})
	}))
	// Typing the prefix of a provider brings it up as well (?term for terminals).
	base.store_add(&s.store, base.subscribe(&picker.on_did_change_value, s, proc(data: rawptr, value: string) {
		s := (^Help_Session)(data)
		d, ok := quick_access_get_provider(value[min(len(HELP_QUICK_ACCESS_PREFIX), len(value)):], s.service.services.context_keys)
		if !ok || d.prefix == "" || d.prefix == HELP_QUICK_ACCESS_PREFIX do return
		quick_access_show(quick_input_service_quick_access(s.service), d.prefix, {preserve_value = true})
	}))

	items := help_quick_access_items(services)
	shown := make([dynamic]^Quick_Pick_Item, context.temp_allocator)
	for item in items.items do if (^string)(item.data)^ != HELP_QUICK_ACCESS_PREFIX do append(&shown, item)
	quick_pick_set_items(picker, shown[:], items.data, items.drop)

	return base.to_disposable(s, proc(data: rawptr) {
		s := (^Help_Session)(data)
		base.store_destroy(&s.store)
		free_later(s)
	})
}

// One Quick_Access_Item for each help entry, with the prefix as a ^string in `data`. The caller must see that `drop` is called.
help_quick_access_items :: proc(services: ^platform.Services) -> Picks {
	arena := make_new(mem.Dynamic_Arena)
	mem.dynamic_arena_init(arena, heap(), heap())
	context.allocator = mem.dynamic_arena_allocator(arena)
	providers := quick_access_get_providers(services.context_keys, context.temp_allocator)
	slice.stable_sort_by(providers, proc(a, b: Quick_Access_Descriptor) -> bool {return base.compare_ignore_case(a.prefix, b.prefix) < 0})
	items := make([dynamic]^Quick_Pick_Item)
	for provider in providers do for help in provider.help_entries {
		item := new(Quick_Access_Item)
		prefix := new_clone(strings.clone(help.prefix if help.prefix != "" else provider.prefix))
		label := prefix^ if prefix^ != "" else "\u2026"
		item.data = prefix
		item.label = base.string_to_utf16(label)
		item.description = base.string_to_utf16(help.description)
		item.aria_label = strings.concatenate({label, ", ", help.description})
		if help.command_id != "" && services.keybindings != nil do item.keybinding = platform.keybinding_service_lookup_keybinding(services.keybindings, help.command_id)
		append(&items, item)
	}
	return {items = items[:], data = arena, drop = drop_item_arena}
}

@(private)
drop_item_arena :: proc(data: rawptr, _: []^Quick_Pick_Item) {
	mem.dynamic_arena_destroy((^mem.Dynamic_Arena)(data))
	free(data, heap())
}
