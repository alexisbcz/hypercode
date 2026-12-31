// Ported from vscode/src/vs/platform/keybinding/common/{keybinding,abstractKeybindingService}.ts,
// vscode/src/vs/platform/keyboardLayout/common/keyboardConfig.ts and
// vscode/src/vs/workbench/services/keybinding/browser/{keybindingService,unboundCommands}.ts (MIT)
package platform

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:time"
import "hc:base"

// A key press. `code` is the DOM KeyboardEvent.code, e.g. "KeyA"; borrowed.
Keyboard_Event :: struct {
	using modifiers: base.Modifiers,
	alt_graph_key:   bool,
	key_code:        base.Key_Code, // .KEY_IN_COMPOSITION while an input method handles the key
	code:            string,
}

// Adds to the JSON schema of keybindings.json, e.g. the arguments of commands.
Keybindings_Schema_Contribution :: struct {
	data:                 rawptr,
	on_did_change:        ^base.Emitter(struct{}), // optional
	get_schema_additions: proc(data: rawptr, allocator: runtime.Allocator) -> []^base.Json_Schema, // borrowed schemas
}

@(private = "file")
Current_Chord :: struct {
	keypress: string, // owned
	label:    string, // owned
}

@(private = "file")
Keybinding_Repeat :: struct {
	chords:    []string, // owned; none: no repeat
	modifiers: base.Modifiers,
	start:     time.Tick,
}

// The keybindings of the user, of the registry, and their dispatch. Owned by Services. A window's view tree sends it key events
// with the keybinding_service_handle_* procedures. Resolved keybindings that it returns live as long as the service.
Keybinding_Service :: struct {
	services:                 ^Services,
	on_did_update_keybindings: base.Emitter(struct{}),
	// Whether a window of the application has the focus; optional, set by the application.
	has_focus_data:           rawptr,
	has_focus:                proc(data: rawptr) -> bool,

	mappers:                  [dynamic]^Keyboard_Mapper, // one per layout that was active
	mapper:                   ^Keyboard_Mapper,
	resolver:                 ^Keybinding_Resolver, // nil: create it at the next use
	resolver_version:         int,
	user:                     User_Keybindings,

	current_chords:           [dynamic]Current_Chord,
	chord_checker:            base.Interval_Timer,
	chord_last_interaction:   time.Tick,
	chord_status:             Status_Handle,
	ignore_single_modifiers:  base.Modifiers,
	current_single_modifier:  Maybe(base.Single_Modifier_Chord),
	single_modifier_timeout:  base.Timeout_Timer,
	repeat:                   Keybinding_Repeat,
	key_unseen:               bool,
	dispatching_command:      string,
	hold_mode:                ^base.Promise(struct{}),
	is_composing:             Context_Key,
	logging:                  bool,
	schema:                   ^Keybindings_Json_Schema,
	contributions:            [dynamic]^Schema_Contribution,
	store:                    base.Disposable_Store,
	life:                     ^Life,
}

@(private = "file")
Schema_Contribution :: struct {
	service:      ^Keybinding_Service,
	contribution: Keybindings_Schema_Contribution,
	listener:     base.Disposable,
}

@(private = "file")
User_Keybindings :: struct {
	resource:         base.Uri, // owned
	raw:              base.Js_Value, // the parsed file
	arena:            virtual.Arena, // the items
	has_arena:        bool,
	items:            []User_Keybinding_Item,
	reload_scheduler: base.Run_Once_Scheduler,
}

@(private = "file")
dispatch_choices := [?]base.Js_Value{"code", "keyCode"}

// The settings of the keyboard. Call once at startup.
register_keyboard_configuration :: proc() {
	n := configuration_node_create("keyboard", "Keyboard", 15)
	configuration_node_add_property(n, "keyboard.dispatch", {
		scope    = .Application,
		type     = {.String},
		enum_    = dispatch_choices[:],
		default  = "code",
		markdown_description = "Controls the dispatching logic for key presses to use either `code` (recommended) or `keyCode`.",
		included = base.OS == .Macintosh || base.OS == .Linux,
	})
	configuration_node_add_property(n, "keyboard.mapAltGrToCtrlAlt", {
		scope    = .Application,
		type     = {.Boolean},
		default  = false,
		markdown_description = "Controls if the AltGraph+ modifier should be treated as Ctrl+Alt+.",
		included = base.OS == .Windows,
	})
	configuration_registry_register_configuration(get_configuration_registry(), n)
}

// `user_keybindings` is keybindings.json; without a scheme there are only the keybindings of the registry. Needs the services
// commands, context_keys, configuration and files.
keybinding_service_create :: proc(services: ^Services, user_keybindings := base.Uri{}) -> ^Keybinding_Service {
	s := new(Keybinding_Service, heap())
	s.services = services
	s.life = life_create()
	s.mappers.allocator = heap()
	s.current_chords.allocator = heap()
	s.contributions.allocator = heap()
	s.is_composing = context_key_service_create_key(services.context_keys, "isComposing", false)
	s.schema = keybindings_json_schema_create()
	keybinding_service_update_json_schema(s)

	s.mapper = current_mapper(s)
	base.store_add(&s.store, keyboard_layout_watch(s, on_layout_change))
	base.store_add(&s.store, base.subscribe(&services.configuration.on_did_change_configuration, s, proc(data: rawptr, e: ^Configuration_Change_Event) {
		if configuration_change_event_affects_configuration(e, "keyboard") do on_layout_change(data)
	}))
	base.run_once_scheduler_init(&s.user.reload_scheduler, s, proc(data: rawptr) {reload_user_keybindings(cast(^Keybinding_Service)data)}, 50)
	if user_keybindings.scheme != "" && services.files != nil {
		files := services.files
		s.user.resource = base.uri_clone(user_keybindings, heap())
		base.store_add(&s.store, file_service_watch(files, base.resources_dirname(user_keybindings, context.temp_allocator)))
		// Also listen to the resource in case the resource is a symlink - https://github.com/microsoft/vscode/issues/118134
		base.store_add(&s.store, file_service_watch(files, user_keybindings))
		base.store_add(&s.store, base.subscribe(&files.on_did_files_change, s, proc(data: rawptr, e: ^File_Changes_Event) {
			service := cast(^Keybinding_Service)data
			if file_changes_event_contains(e, service.user.resource) do base.run_once_scheduler_schedule(&service.user.reload_scheduler)
		}))
		base.store_add(&s.store, base.subscribe(&files.on_did_run_operation, s, proc(data: rawptr, e: File_Operation_Event) {
			service := cast(^Keybinding_Service)data
			if e.operation == .Write && base.ext_uri_is_equal(base.EXT_URI, e.resource, service.user.resource) {
				base.run_once_scheduler_schedule(&service.user.reload_scheduler)
			}
		}))
		reload_user_keybindings(s)
	}
	return s
}

keybinding_service_destroy :: proc(s: ^Keybinding_Service) {
	life_end(s.life)
	base.store_destroy(&s.store)
	for c in s.contributions {
		base.dispose(&c.listener)
		free(c, heap())
	}
	delete(s.contributions)
	keybindings_json_schema_destroy(s.schema)
	reset_hold_mode(s)
	leave_chord_mode(s)
	keybinding_service_cancel_repeat(s)
	base.interval_timer_destroy(&s.chord_checker)
	base.timeout_timer_destroy(&s.single_modifier_timeout)
	base.run_once_scheduler_destroy(&s.user.reload_scheduler)
	if s.resolver != nil do keybinding_resolver_destroy(s.resolver)
	base.js_value_destroy(s.user.raw, heap())
	if s.user.has_arena do virtual.arena_destroy(&s.user.arena)
	base.uri_destroy(s.user.resource, heap())
	for m in s.mappers do keyboard_mapper_destroy(m)
	delete(s.mappers)
	delete(s.current_chords)
	base.emitter_destroy(&s.on_did_update_keybindings)
	free(s, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Keyboard layout

@(private = "file")
current_mapper :: proc(s: ^Keybinding_Service) -> ^Keyboard_Mapper {
	layout, known := keyboard_layout_read()
	configuration := s.services.configuration
	fallback := !known || configuration_service_get_string(configuration, "keyboard.dispatch") == "keyCode"
	map_alt_gr := configuration_service_get_bool(configuration, "keyboard.mapAltGrToCtrlAlt")
	for m in s.mappers {
		if m.fallback == fallback && m.map_alt_gr_to_ctrl_alt == map_alt_gr && m.layout.id == layout.id && m.layout.mapping == layout.mapping {
			keyboard_layout_destroy(&layout)
			return m
		}
	}
	m := keyboard_mapper_create(layout, fallback, map_alt_gr)
	append(&s.mappers, m)
	return m
}

@(private = "file")
on_layout_change :: proc(data: rawptr) {
	s := cast(^Keybinding_Service)data
	mapper := current_mapper(s)
	if mapper == s.mapper do return
	s.mapper = mapper
	update_resolver(s)
}

// ---------------------------------------------------------------------------------------------------------------------
// The user's keybindings

@(private = "file")
Reload :: struct {
	life:    ^Life,
	service: ^Keybinding_Service,
}

@(private = "file")
reload_user_keybindings :: proc(s: ^Keybinding_Service) {
	if s.user.resource.scheme == "" do return
	reload := new_clone(Reload{life_retain(s.life), s}, heap())
	release :: proc(data: rawptr) {
		r := cast(^Reload)data
		life_release(r.life)
		free(r, heap())
	}
	read := file_service_read_file(s.services.files, s.user.resource)
	defer base.promise_release(read)
	_ = base.promise_then(read, reload, proc(data: rawptr, content: File_Content, err: base.Error) {
		r := cast(^Reload)data
		defer release(r)
		if r.life.dead do return
		value: base.Js_Value
		if err == nil do value = base.json_parse(strip_bom(string(content.value)), allocator = heap())
		if set_user_keybindings(r.service, value) do update_resolver(r.service)
	}, release)
}

// Takes over the value. false when nothing changed.
@(private = "file")
set_user_keybindings :: proc(s: ^Keybinding_Service, value: base.Js_Value) -> bool {
	list, is_array := value.(^base.Js_Array)
	raw: base.Js_Value
	if is_array do raw = value
	else do base.js_value_destroy(value, heap())
	if base.js_value_equals(s.user.raw, raw) {
		base.js_value_destroy(raw, heap())
		return false
	}
	if s.resolver != nil {
		// Its items point to the old arguments.
		keybinding_resolver_destroy(s.resolver)
		s.resolver = nil
	}
	base.js_value_destroy(s.user.raw, heap())
	if s.user.has_arena do virtual.arena_destroy(&s.user.arena)
	s.user.arena = {}
	s.user.raw = raw
	s.user.items = nil
	s.user.has_arena = virtual.arena_init_growing(&s.user.arena) == nil
	assert(s.user.has_arena, "out of memory")
	allocator := virtual.arena_allocator(&s.user.arena)
	items := make([dynamic]User_Keybinding_Item, allocator)
	if is_array do for entry in list.items do if o, ok := entry.(^base.Js_Object); ok do append(&items, read_user_keybinding_item(o, allocator))
	s.user.items = items[:]
	return true
}

keybinding_service_custom_keybindings_count :: proc(s: ^Keybinding_Service) -> int {
	return len(s.user.items)
}

// ---------------------------------------------------------------------------------------------------------------------
// Resolver

@(private = "file")
log :: proc(data: rawptr, text: string) {
	if (cast(^Keybinding_Service)data).logging do fmt.eprintfln("[KeybindingService]: %s", text)
}

keybinding_service_toggle_logging :: proc(s: ^Keybinding_Service) -> bool {
	s.logging = !s.logging
	if s.resolver != nil do s.resolver.log = log if s.logging else nil
	return s.logging
}

@(private = "file")
update_resolver :: proc(s: ^Keybinding_Service) {
	if s.resolver != nil do keybinding_resolver_destroy(s.resolver)
	s.resolver = nil
	base.fire(&s.on_did_update_keybindings, struct{}{})
}

// Call after rules were added to the registry at run time, to let labels update. Dispatch notices new rules by itself.
keybinding_service_refresh :: proc(s: ^Keybinding_Service) {
	update_resolver(s)
}

@(private = "file")
get_resolver :: proc(s: ^Keybinding_Service) -> ^Keybinding_Resolver {
	version := get_keybindings_registry().version
	if s.resolver != nil && s.resolver_version == version do return s.resolver
	if s.resolver != nil do keybinding_resolver_destroy(s.resolver)
	s.resolver_version = version
	s.resolver = keybinding_resolver_create(s, proc(data: rawptr, defaults, overrides: ^[dynamic]^Resolved_Keybinding_Item, allocator: runtime.Allocator) {
		service := cast(^Keybinding_Service)data
		for item in get_default_keybindings() {
			resolved := keyboard_mapper_resolve_keybinding(service.mapper, item.keybinding)
			#reverse for keybinding in resolved {
				append(defaults, resolved_keybinding_item_create({
					resolved_keybinding  = keybinding,
					command              = item.command,
					command_args         = item.command_args,
					when_                = item.when_,
					is_default           = true,
					extension_id         = item.extension_id,
					is_builtin_extension = item.is_builtin_extension,
					system_wide          = item.system_wide,
					repeat               = item.repeat,
				}, allocator))
			}
		}
		for item in service.user.items {
			from := Resolved_Keybinding_Item{command = item.command, command_args = item.command_args, when_ = item.when_, system_wide = item.system_wide}
			if len(item.keybinding.chords) == 0 {
				// This might be a removal in the user's keybindings => accept it
				append(overrides, resolved_keybinding_item_create(from, allocator))
				continue
			}
			for keybinding in keyboard_mapper_resolve_keybinding(service.mapper, item.keybinding) {
				from.resolved_keybinding = keybinding
				append(overrides, resolved_keybinding_item_create(from, allocator))
			}
		}
	}, get_keybinding_aliases(), s, log if s.logging else nil)
	return s.resolver
}

// The slice is borrowed until the next call; the keybindings live as long as the service.
keybinding_service_resolve_keybinding :: proc(s: ^Keybinding_Service, keybinding: base.Keybinding) -> []base.Resolved_Keybinding {
	return keyboard_mapper_resolve_keybinding(s.mapper, keybinding)
}

keybinding_service_resolve_keyboard_event :: proc(s: ^Keybinding_Service, e: Keyboard_Event) -> base.Resolved_Keybinding {
	return keyboard_mapper_resolve_keyboard_event(s.mapper, e)
}

// `user_binding` is written like in keybindings.json.
keybinding_service_resolve_user_binding :: proc(s: ^Keybinding_Service, user_binding: string) -> []base.Resolved_Keybinding {
	keybinding, ok := base.keybinding_parser_parse_keybinding(user_binding, context.temp_allocator).?
	return keyboard_mapper_resolve_keybinding(s.mapper, keybinding) if ok else nil
}

// Borrowed until the keybindings change.
keybinding_service_get_default_keybindings :: proc(s: ^Keybinding_Service) -> []^Resolved_Keybinding_Item {
	return get_resolver(s).defaults
}

// Borrowed until the keybindings change.
keybinding_service_get_keybindings :: proc(s: ^Keybinding_Service) -> []^Resolved_Keybinding_Item {
	return get_resolver(s).keybindings
}

// All keybindings of a command, the most specific first. The slice is owned by the caller.
keybinding_service_lookup_keybindings :: proc(s: ^Keybinding_Service, command_id: string, allocator := context.allocator) -> []base.Resolved_Keybinding {
	out := make([dynamic]base.Resolved_Keybinding, allocator)
	for item in keybinding_resolver_lookup_keybindings(get_resolver(s), command_id, context.temp_allocator) {
		if keybinding, ok := item.resolved_keybinding.?; ok do append(&out, keybinding)
	}
	return out[:]
}

// The keybinding to show for a command. `ctx` is the root by default.
keybinding_service_lookup_keybinding :: proc(s: ^Keybinding_Service, command_id: string, ctx: ^Context_Key_Service = nil, enforce_context_check := false) -> Maybe(base.Resolved_Keybinding) {
	item := keybinding_resolver_lookup_primary_keybinding(get_resolver(s), command_id, ctx if ctx != nil else s.services.context_keys, enforce_context_check)
	return item.resolved_keybinding if item != nil else nil
}

// "label (keybinding)", or a copy of the label. Owned by the caller.
keybinding_service_append_keybinding :: proc(
	s: ^Keybinding_Service, label, command_id: string, ctx: ^Context_Key_Service = nil, enforce_context_check := false, allocator := context.allocator,
) -> string {
	if command_id != "" do if keybinding, ok := keybinding_service_lookup_keybinding(s, command_id, ctx, enforce_context_check).?; ok {
		text := keybinding.get_label(keybinding.data, context.temp_allocator).? or_else ""
		if text != "" do return fmt.aprintf("%s (%s)", label, text, allocator = allocator)
	}
	return strings.clone(label, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Chords

keybinding_service_in_chord_mode :: proc(s: ^Keybinding_Service) -> bool {
	return len(s.current_chords) > 0
}

// Scratch memory.
@(private = "file")
current_keypresses :: proc(s: ^Keybinding_Service) -> []string {
	out := make([]string, len(s.current_chords), context.temp_allocator)
	for c, i in s.current_chords do out[i] = c.keypress
	return out
}

// Scratch memory.
@(private = "file")
current_labels :: proc(s: ^Keybinding_Service) -> string {
	out := make([]string, len(s.current_chords), context.temp_allocator)
	for c, i in s.current_chords do out[i] = c.label
	return strings.join(out, ", ", context.temp_allocator)
}

@(private = "file")
show_status :: proc(s: ^Keybinding_Service, message: string, options := Status_Message_Options{}) -> Status_Handle {
	n := s.services.notification
	return n.status(n.data, message, options) if n != nil else {}
}

@(private = "file")
expect_another_chord :: proc(s: ^Keybinding_Service, first_chord, label: string) {
	append(&s.current_chords, Current_Chord{clone(first_chord), clone(label)})
	status_handle_close(&s.chord_status)
	if len(s.current_chords) == 1 do s.chord_status = show_status(s, fmt.tprintf("(%s) was pressed. Waiting for second key of chord...", label))
	else do s.chord_status = show_status(s, fmt.tprintf("(%s) was pressed. Waiting for next key of chord...", current_labels(s)))

	s.chord_last_interaction = time.tick_now()
	base.interval_timer_cancel_and_set(&s.chord_checker, s, proc(data: rawptr) {
		service := cast(^Keybinding_Service)data
		// Leave chord mode when the focus has been lost, or after 5 seconds.
		if service.has_focus != nil && !service.has_focus(service.has_focus_data) || time.tick_since(service.chord_last_interaction) > 5 * time.Second {
			leave_chord_mode(service)
		}
	}, 500)
	if base.ime_is_enabled() do base.ime_disable()
}

@(private = "file")
leave_chord_mode :: proc(s: ^Keybinding_Service) {
	status_handle_close(&s.chord_status)
	base.interval_timer_cancel(&s.chord_checker)
	for c in s.current_chords {
		delete(c.keypress, heap())
		delete(c.label, heap())
	}
	clear(&s.current_chords)
	base.ime_enable()
}

// Ends the time in which the last chord of a keybinding may repeat its command. Call on pointer down and when a window loses the
// focus.
keybinding_service_cancel_repeat :: proc(s: ^Keybinding_Service) {
	for chord in s.repeat.chords do delete(chord, heap())
	delete(s.repeat.chords, heap())
	s.repeat = {}
}

// ---------------------------------------------------------------------------------------------------------------------
// Dispatch

@(private = "file")
modifiers_of :: proc(keybinding: base.Resolved_Keybinding) -> base.Modifiers {
	chords := keybinding.get_chords(keybinding.data, context.temp_allocator)
	return chords[0].modifiers if len(chords) > 0 else {}
}

@(private = "file")
resolve :: proc(s: ^Keybinding_Service, ctx: Context_Key_Context, current_chords: []string, keypress: string, user_keypress: base.Resolved_Keybinding, can_repeat := true) -> Resolution_Result {
	result := keybinding_resolver_resolve(get_resolver(s), ctx, current_chords, keypress)
	r := &s.repeat
	if !can_repeat || len(r.chords) == 0 || time.tick_since(r.start) >= time.Second do return result
	if result.item != nil && (result.item.is_user_defined || result.item.extension_id != "") do return result
	if modifiers_of(user_keypress) != r.modifiers do return result
	repeated := keybinding_resolver_resolve(get_resolver(s), ctx, r.chords, keypress)
	if repeated.kind == .Kb_Found && repeated.item.repeat != nil && context_key_expression_evaluate(repeated.item.repeat, ctx) do return repeated
	return result
}

// `target` is the focused element, as for context_key_service_get_context. True when the key was used: stop its default action.
keybinding_service_dispatch_event :: proc(s: ^Keybinding_Service, e: Keyboard_Event, target: rawptr, can_repeat := true) -> bool {
	if e.key_code == .KEY_IN_COMPOSITION {
		// The keystroke belongs to the IME, which owns Enter (commit), Space and the arrows (candidate selection) and Escape
		// (cancel) for the duration of the composition.
		log(s, "+ Ignoring keybinding dispatch because an IME composition is in progress.")
		keybinding_service_cancel_repeat(s)
		return false
	}
	return do_dispatch(s, keybinding_service_resolve_keyboard_event(s, e), target, false, can_repeat)
}

// What dispatching would do, without doing it.
keybinding_service_soft_dispatch :: proc(s: ^Keybinding_Service, e: Keyboard_Event, target: rawptr) -> Resolution_Result {
	log(s, "/ Soft dispatching keyboard event")
	if e.key_code == .KEY_IN_COMPOSITION {
		// Must agree with dispatch: callers use this to decide whether the workbench will claim the key.
		log(s, "\\ Keyboard event is part of an IME composition")
		return {}
	}
	keybinding := keybinding_service_resolve_keyboard_event(s, e)
	first, ok := keybinding.get_dispatch_chords(keybinding.data, context.temp_allocator)[0].?
	if !ok {
		// Cannot be dispatched, probably only modifier keys
		log(s, "\\ Keyboard event cannot be dispatched")
		return {}
	}
	return resolve(s, context_key_service_get_context(s.services.context_keys, target), current_keypresses(s), first, keybinding)
}

// For a native menu item that shows a keybinding.
keybinding_service_dispatch_by_user_settings_label :: proc(s: ^Keybinding_Service, user_settings_label: string, target: rawptr) {
	if s.logging do log(s, fmt.tprintf("/ Dispatching keybinding triggered via menu entry accelerator - %s", user_settings_label))
	keybindings := keybinding_service_resolve_user_binding(s, user_settings_label)
	if len(keybindings) == 0 {
		if s.logging do log(s, fmt.tprintf("\\ Could not resolve - %s", user_settings_label))
		return
	}
	// A menu's key, which comes without the keydown that ends a repeat after a key that a widget stopped, neither runs nor starts
	// one.
	do_dispatch(s, keybindings[0], target, false, false)
}

// On key up: "shift shift" and the like.
@(private = "file")
single_modifier_dispatch :: proc(s: ^Keybinding_Service, e: Keyboard_Event, target: rawptr) -> bool {
	if e.key_code == .KEY_IN_COMPOSITION do return false
	keybinding := keybinding_service_resolve_keyboard_event(s, e)
	modifier, is_single := keybinding.get_single_modifier_dispatch_chords(keybinding.data, context.temp_allocator)[0].?
	if !is_single {
		// When pressing a modifier and holding it pressed with any other modifier or key combination, the pressed modifiers should
		// no longer be considered for single modifier dispatch.
		s.ignore_single_modifiers = modifiers_of(keybinding)
		if s.current_single_modifier != nil do log(s, "+ Clearing single modifier due to other key up.")
		base.timeout_timer_cancel(&s.single_modifier_timeout)
		s.current_single_modifier = nil
		return false
	}
	ignored: bool
	switch modifier {
	case .Ctrl: ignored = s.ignore_single_modifiers.ctrl_key
	case .Shift: ignored = s.ignore_single_modifiers.shift_key
	case .Alt: ignored = s.ignore_single_modifiers.alt_key
	case .Meta: ignored = s.ignore_single_modifiers.meta_key
	}
	s.ignore_single_modifiers = {}
	if ignored {
		log(s, "+ Ignoring single modifier due to it being pressed together with other keys.")
		base.timeout_timer_cancel(&s.single_modifier_timeout)
		s.current_single_modifier = nil
		return false
	}
	stored, has_stored := s.current_single_modifier.?
	if !has_stored {
		// We have a valid modifier, store it for the next key up, but clear it in 300ms.
		log(s, "+ Storing single modifier for possible chord.")
		s.current_single_modifier = modifier
		base.timeout_timer_cancel_and_set(&s.single_modifier_timeout, s, proc(data: rawptr) {
			log(data, "+ Clearing single modifier due to 300ms elapsed.")
			(cast(^Keybinding_Service)data).current_single_modifier = nil
		}, 300)
		return false
	}
	base.timeout_timer_cancel(&s.single_modifier_timeout)
	s.current_single_modifier = nil
	if modifier == stored {
		// bingo!
		if s.logging do log(s, fmt.tprintf("/ Dispatching single modifier chord %s %s", SINGLE_MODIFIER_NAMES[modifier], SINGLE_MODIFIER_NAMES[modifier]))
		return do_dispatch(s, keybinding, target, true)
	}
	log(s, "+ Clearing single modifier due to modifier mismatch.")
	return false
}

@(private = "file")
missing_chord :: proc(s: ^Keybinding_Service, label: string) {
	labels := current_labels(s)
	if s.logging do log(s, fmt.tprintf("+ Leaving multi-chord mode: Nothing bound to \"%s, %s\".", labels, label))
	show_status(s, fmt.tprintf("The key combination (%s, %s) is not a command.", labels, label), {hide_after = 10 * 1000})
	leave_chord_mode(s)
}

@(private = "file")
do_dispatch :: proc(s: ^Keybinding_Service, user_keypress: base.Resolved_Keybinding, target: rawptr, is_single_modifier_chord := false, can_repeat := true) -> bool {
	scratch := context.temp_allocator
	// The user can press a single chord at a time.
	if user_keypress.has_multiple_chords(user_keypress.data) do return false

	pressed: Maybe(string)
	current_chords: []string
	if is_single_modifier_chord {
		// The second key press of a single modifier chord, e.g. "shift shift". It can only occur when the same modifier is pressed in
		// short sequence, hence we disregard the current chords and use the same modifier instead.
		if modifier, ok := user_keypress.get_single_modifier_dispatch_chords(user_keypress.data, scratch)[0].?; ok {
			pressed = SINGLE_MODIFIER_NAMES[modifier]
			current_chords = make([]string, 1, scratch)
			current_chords[0] = SINGLE_MODIFIER_NAMES[modifier]
		}
	} else {
		pressed = user_keypress.get_dispatch_chords(user_keypress.data, scratch)[0]
		current_chords = current_keypresses(s)
	}
	chord, dispatchable := pressed.?
	if !dispatchable {
		log(s, "\\ Keyboard event cannot be dispatched in keydown phase.")
		// A modifier that a widget handled, or that the keys of a repeat do not hold, ends it.
		if !can_repeat || len(s.repeat.chords) > 0 && modifiers_of(user_keypress) != s.repeat.modifiers do keybinding_service_cancel_repeat(s)
		// Cannot be dispatched, probably only modifier keys
		return false
	}

	ctx := context_key_service_get_context(s.services.context_keys, target)
	label := user_keypress.get_label(user_keypress.data, scratch).? or_else ""
	result := resolve(s, ctx, current_chords, chord, user_keypress, can_repeat)
	// Any key, such as `shift shift`, ends a repeat, which a keybinding that repeats starts again.
	keybinding_service_cancel_repeat(s)

	switch result.kind {
	case .No_Matching_Kb:
		if !keybinding_service_in_chord_mode(s) do return false
		missing_chord(s, label)
		return true
	case .More_Chords_Needed:
		expect_another_chord(s, chord, label)
		log(s, "+ Entering multi-chord mode..." if len(s.current_chords) == 1 else "+ Continuing multi-chord mode...")
		return true
	case .Kb_Found:
		if result.command_id == "" {
			if !keybinding_service_in_chord_mode(s) do return false
			missing_chord(s, label)
			return true
		}
		if keybinding_service_in_chord_mode(s) do leave_chord_mode(s)
		// Before its command runs, so that a click meanwhile ends it.
		if can_repeat && result.item.repeat != nil && len(result.item.chords) > 1 {
			prefix := result.item.chords[:len(result.item.chords) - 1]
			s.repeat = {make([]string, len(prefix), heap()), modifiers_of(user_keypress), time.tick_now()}
			for c, i in prefix do s.repeat.chords[i] = clone(c)
		}
		if s.logging do log(s, fmt.tprintf("+ Invoking command %s.", result.command_id))
		s.dispatching_command = result.command_id
		run: ^base.Promise(base.Js_Value)
		if result.command_args == nil {
			run = command_service_execute_command(s.services.commands, result.command_id)
		} else {
			// The user's keybindings may be reloaded while the command runs a nested event loop.
			args := base.js_value_clone(result.command_args, heap())
			run = command_service_execute_command(s.services.commands, result.command_id, args)
			base.js_value_destroy(args, heap())
		}
		s.dispatching_command = ""
		_ = base.promise_then(run, s.services, proc(data: rawptr, _: base.Js_Value, err: base.Error) {
			services := cast(^Services)data
			if err == nil || base.is_cancellation_error(err) do return
			if services.notification != nil do notification_service_warn(services.notification, base.get_error_message(err))
			else do fmt.eprintln(base.get_error_message(err))
		})
		base.promise_release(run)
		return !result.is_bubble
	}
	return false
}

// For a command that acts while its keys are held, such as push to talk: keydown events are ignored until the next key up. nil
// when the command does not run from a keybinding; otherwise a reference that the caller owns.
keybinding_service_enable_keybinding_hold_mode :: proc(s: ^Keybinding_Service, command_id: string) -> ^base.Promise(struct{}) {
	if s.dispatching_command != command_id do return nil
	reset_hold_mode(s)
	s.hold_mode = base.promise_create(struct{})
	if s.logging do log(s, fmt.tprintf("+ Enabled hold-mode for %s.", command_id))
	return base.promise_retain(s.hold_mode)
}

@(private = "file")
reset_hold_mode :: proc(s: ^Keybinding_Service) {
	p := s.hold_mode
	if p == nil do return
	s.hold_mode = nil
	base.promise_resolve(p, struct{}{})
	base.promise_release(p)
}

// Before any widget sees a key down. `ends_repeat` is for AltGr and for fields that are not text inputs.
keybinding_service_handle_key_down_capture :: proc(s: ^Keybinding_Service, ends_repeat := false) {
	// The last key did not reach handle_key_down when a widget stopped it.
	if s.key_unseen || ends_repeat do keybinding_service_cancel_repeat(s)
	s.key_unseen = true
}

// After the widgets saw a key down and did not stop it. `default_prevented`: a widget handled it. True when the key was used.
keybinding_service_handle_key_down :: proc(s: ^Keybinding_Service, e: Keyboard_Event, target: rawptr, is_composing := false, default_prevented := false) -> bool {
	s.key_unseen = false
	if s.hold_mode != nil do return false
	context_key_set(s.is_composing, is_composing)
	if s.logging do log(s, fmt.tprintf("/ Received keydown event - %v", e))
	used := keybinding_service_dispatch_event(s, e, target, !default_prevented)
	context_key_set(s.is_composing, false)
	return used
}

// True when the key was used.
keybinding_service_handle_key_up :: proc(s: ^Keybinding_Service, e: Keyboard_Event, target: rawptr, is_composing := false) -> bool {
	reset_hold_mode(s)
	context_key_set(s.is_composing, is_composing)
	used := single_modifier_dispatch(s, e, target)
	context_key_set(s.is_composing, false)
	return used
}

// When the window loses the focus.
keybinding_service_handle_blur :: proc(s: ^Keybinding_Service) {
	keybinding_service_cancel_repeat(s)
	reset_hold_mode(s)
}

// Whether the key types a character, so that a list, for example, can start its type navigation.
keybinding_service_might_produce_printable_character :: proc(s: ^Keybinding_Service, e: Keyboard_Event) -> bool {
	// Ignore ctrl/cmd/alt-combinations but not shift-combinations.
	if e.ctrl_key || e.meta_key || e.alt_key do return false
	code := base.scan_code_utils_to_enum(e.code)
	#partial switch code {
	case .Numpad_Divide, .Numpad_Multiply, .Numpad_Subtract, .Numpad_Add, .Numpad1 ..= .Numpad0, .Numpad_Decimal:
		// Without NumLock, Numpad4 produces .Left_Arrow. Numpad_Add always produces .Numpad_Add.
		if e.key_code == base.IMMUTABLE_CODE_TO_KEY_CODE[code] do return true
		// On macOS, the numpad keys can also map to the keys 1 - 0.
		if base.IS_MACINTOSH {
			if code == .Numpad0 do return e.key_code == .Digit0
			if code >= .Numpad1 && code <= .Numpad9 do return int(e.key_code) - int(base.Key_Code.Digit1) == int(code) - int(base.Scan_Code.Numpad1)
		}
		return false
	}
	// https://github.com/microsoft/vscode/issues/74934
	if base.IMMUTABLE_CODE_TO_KEY_CODE[code] != .Depends_On_Kb_Layout do return false
	value := s.mapper.layout.mapping[code].value
	return value != 0 && !strings.is_space(rune(value))
}

// ---------------------------------------------------------------------------------------------------------------------
// Default keybindings as text, schema and debugging

// The commands of the registries that the interface may offer and that have no default keybinding. Sorted; the slice is owned by
// the caller, the strings are borrowed.
get_all_unbound_commands :: proc(bound: ^base.Js_Set(string), allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	seen: base.Js_Set(string)
	base.js_set_init(&seen, context.temp_allocator)
	add :: proc(list: ^[dynamic]string, known, already_bound: ^base.Js_Set(string), id: string, include_with_args: bool) {
		if !base.js_set_add(known, id) || base.js_set_has(already_bound, id) do return
		if id == "" || id[0] == '_' || strings.has_prefix(id, "vscode.") do return // private or API command
		if !include_with_args {
			command, ok := commands_registry_get_command(id)
			if ok && command.metadata != nil && len(command.metadata.args) > 0 do return // command with args
		}
		append(list, id)
	}
	// Add all commands from the command palette
	for item in menu_registry_get_menu_items(MENU_COMMAND_PALETTE, context.temp_allocator) {
		if m, is_item := item.(^Menu_Item); is_item do add(&out, &seen, bound, m.command.id, true)
	}
	// Add all editor actions and the other commands
	for command in commands_registry_get_commands(context.temp_allocator) do add(&out, &seen, bound, command.id, false)
	slice.sort(out[:])
	return out[:]
}

// What "Open Default Keyboard Shortcuts (JSON)" shows. Owned by the caller.
keybinding_service_get_default_keybindings_content :: proc(s: ^Keybinding_Service, allocator := context.allocator) -> string {
	resolver := get_resolver(s)
	b := strings.builder_make(allocator)
	strings.write_string(&b, "[\n")
	for item, i in resolver.defaults {
		write_keybinding_item(&b, item)
		strings.write_string(&b, ",\n" if i < len(resolver.defaults) - 1 else "\n")
	}
	strings.write_string(&b, "]\n\n\n// Here are other available commands: ")
	for command in get_all_unbound_commands(&resolver.default_bound_commands, context.temp_allocator) do fmt.sbprintf(&b, "\n// - %s", command)
	return strings.to_string(b)
}

keybinding_service_register_schema_contribution :: proc(s: ^Keybinding_Service, contribution: Keybindings_Schema_Contribution) -> base.Disposable {
	c := new_clone(Schema_Contribution{service = s, contribution = contribution}, heap())
	if contribution.on_did_change != nil {
		c.listener = base.subscribe(contribution.on_did_change, s, proc(data: rawptr, _: struct{}) {
			keybinding_service_update_json_schema(cast(^Keybinding_Service)data)
		})
	}
	append(&s.contributions, c)
	keybinding_service_update_json_schema(s)
	return base.to_disposable(c, proc(data: rawptr) {
		self := cast(^Schema_Contribution)data
		service := self.service
		base.dispose(&self.listener)
		if i, ok := slice.linear_search(service.contributions[:], self); ok do ordered_remove(&service.contributions, i)
		free(self, heap())
		keybinding_service_update_json_schema(service)
	})
}

// Call after commands were registered at run time, so that the schema of keybindings.json knows them.
keybinding_service_update_json_schema :: proc(s: ^Keybinding_Service) {
	additions := make([dynamic]^base.Json_Schema, context.temp_allocator)
	for c in s.contributions do append(&additions, ..c.contribution.get_schema_additions(c.contribution.data, context.temp_allocator))
	keybindings_json_schema_update(s.schema, additions[:])
}

@(private = "file")
print_keybinding :: proc(keybinding: base.Keybinding) -> string {
	labels := make([]string, len(keybinding.chords), context.temp_allocator)
	for chord, i in keybinding.chords do switch c in chord {
	case base.Key_Code_Chord:
		labels[i] = base.modifier_label_provider_to_label(&base.user_settings_label_provider, base.OS, []base.Key_Code_Chord{c}, nil, proc(_: rawptr, k: base.Key_Code_Chord) -> Maybe(string) {
			return base.key_code_utils_to_string(k.key_code)
		}, context.temp_allocator).? or_else ""
	case base.Scan_Code_Chord:
		labels[i] = base.modifier_label_provider_to_label(&base.user_settings_label_provider, base.OS, []base.Scan_Code_Chord{c}, nil, proc(_: rawptr, k: base.Scan_Code_Chord) -> Maybe(string) {
			return base.scan_code_utils_to_string(k.scan_code)
		}, context.temp_allocator).? or_else ""
	}
	label := strings.join(labels, " ", context.temp_allocator)
	return label if label != "" else "[null]"
}

@(private = "file")
print_resolved_keybindings :: proc(b: ^strings.Builder, input: string, resolved: []base.Resolved_Keybinding) {
	if len(resolved) == 0 {
		fmt.sbprintfln(b, "%35s => %35s", input, "[NO BINDING]")
		return
	}
	for keybinding in resolved {
		chords := keybinding.get_dispatch_chords(keybinding.data, context.temp_allocator)
		names := make([]string, len(chords), context.temp_allocator)
		for chord, i in chords do names[i] = chord.? or_else "[null]"
		fmt.sbprintfln(b, "%35s => %35s", input, strings.join(names, " ", context.temp_allocator))
	}
}

@(private = "file")
write_layout :: proc(b: ^strings.Builder, m: ^Keyboard_Mapper) {
	fmt.sbprintfln(b, "{{\n\t\"id\": %q,\n\t\"localizedName\": %q\n}}", m.layout.id, m.layout.localized_name)
}

@(private = "file")
write_raw_mapping :: proc(b: ^strings.Builder, m: ^Keyboard_Mapper) {
	strings.write_byte(b, '{')
	first := true
	text :: proc(c: u16) -> string {
		return base.js_value_stringify(fmt.tprintf("%c", rune(c)) if c != 0 else "", allocator = context.temp_allocator)
	}
	for key, i in m.layout.mapping do if key.present {
		fmt.sbprintf(b, "%s\n\t\"%s\": {{ \"value\": %s, \"withShift\": %s, \"withAltGr\": %s, \"withShiftAltGr\": %s }}",
			"" if first else ",", base.scan_code_utils_to_string(base.Scan_Code(i)), text(key.value), text(key.with_shift), text(key.with_alt_gr), text(key.with_shift_alt_gr))
		first = false
	}
	strings.write_string(b, "\n}")
}

// Owned by the caller.
keybinding_service_dump_debug_info :: proc(s: ^Keybinding_Service, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "Layout info:\n")
	write_layout(&b, s.mapper)
	seen: base.Js_Set(string)
	base.js_set_init(&seen, context.temp_allocator)
	strings.write_string(&b, "\nDefault Resolved Keybindings (unique only):\n")
	for item in get_default_keybindings() {
		input := print_keybinding(item.keybinding)
		if base.js_set_add(&seen, input) do print_resolved_keybindings(&b, input, keyboard_mapper_resolve_keybinding(s.mapper, item.keybinding))
	}
	strings.write_string(&b, "User Resolved Keybindings (unique only):\n")
	for item in s.user.items {
		if len(item.keybinding.chords) == 0 || !base.js_set_add(&seen, item.source_key) do continue
		print_resolved_keybindings(&b, item.source_key, keyboard_mapper_resolve_keybinding(s.mapper, item.keybinding))
	}
	fmt.sbprintf(&b, "\n%s\n\nRaw mapping:\n", keyboard_mapper_dump_debug_info(s.mapper, context.temp_allocator))
	write_raw_mapping(&b, s.mapper)
	return strings.to_string(b)
}

// Owned by the caller.
keybinding_service_dump_debug_info_json :: proc(s: ^Keybinding_Service, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\n\"layout\": ")
	write_layout(&b, s.mapper)
	strings.write_string(&b, ",\n\"rawMapping\": ")
	write_raw_mapping(&b, s.mapper)
	strings.write_string(&b, "\n}")
	return strings.to_string(b)
}
