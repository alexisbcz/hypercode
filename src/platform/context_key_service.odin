// Ported from vscode/src/vs/platform/contextkey/browser/contextKeyService.ts (MIT)
package platform

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"

KEYBINDING_CONTEXT_ATTR :: "data-keybinding-context"

// The values of one scope. Reference counted, since the contexts of children point to their parent.
@(private)
Context_Values :: struct {
	id:                   int,
	refs:                 int,
	parent:               ^Context_Values, // retained
	values:               ^base.Js_Object, // owned; an entry with the value nil is `undefined`
	// The root only: settings are visible as "config.<setting>" and cached here. The cache owns its values.
	configuration:        ^Configuration_Service,
	config_values:        base.Js_Map(string, base.Js_Value),
	config_listener:      base.Disposable,
	config_event_service: ^Context_Key_Service,
}

@(private = "file")
CONFIG_PREFIX :: "config."

@(private = "file")
values_create :: proc(id: int, parent: ^Context_Values) -> ^Context_Values {
	c := new(Context_Values, heap())
	c.id, c.refs, c.parent = id, 1, parent
	if parent != nil do parent.refs += 1
	c.values = base.js_object_create(heap())
	base.js_object_set(c.values, "_contextId", f64(id))
	return c
}

@(private = "file")
values_release :: proc(c: ^Context_Values) {
	if c == nil do return
	c.refs -= 1
	if c.refs > 0 do return
	values_release(c.parent)
	base.js_value_destroy(c.values, heap())
	base.dispose(&c.config_listener)
	config_cache_clear(c)
	base.js_map_destroy(&c.config_values)
	free(c, heap())
}

@(private = "file")
config_cache_clear :: proc(c: ^Context_Values) {
	cursor: base.Js_Map_Cursor
	for _, value in base.js_map_next(&c.config_values, &cursor) do base.js_value_destroy(value, heap())
	base.js_map_clear(&c.config_values)
}

@(private = "file")
values_set :: proc(c: ^Context_Values, key: string, value: base.Js_Value) -> bool {
	if base.js_value_equals(base.js_object_get(c.values, key), value) do return false
	base.js_object_set(c.values, key, base.js_value_clone(value, heap()))
	return true
}

@(private = "file")
values_get :: proc(c: ^Context_Values, key: string) -> base.Js_Value {
	for x := c; x != nil; x = x.parent {
		if x.configuration != nil && strings.has_prefix(key, CONFIG_PREFIX) do return config_value(x, key)
		if value := base.js_object_get(x.values, key); value != nil do return value
	}
	return nil
}

@(private = "file")
config_value :: proc(c: ^Context_Values, key: string) -> base.Js_Value {
	if p := base.js_map_get_ptr(&c.config_values, key); p != nil do return p^
	setting := configuration_service_get_value(c.configuration, key[len(CONFIG_PREFIX):])
	value: base.Js_Value
	if _, is_array := setting.(^base.Js_Array); is_array do value = base.js_value_stringify(setting, allocator = heap())
	else do value = base.js_value_clone(setting, heap())
	base.js_map_set(&c.config_values, context_key_intern(key)^, value)
	return value
}

// Like values_get, but only uses the settings that are cached already.
@(private = "file")
values_get_collected :: proc(c: ^Context_Values, key: string) -> base.Js_Value {
	for x := c; x != nil; x = x.parent {
		if base.js_object_has(x.values, key) do return base.js_object_get(x.values, key)
		if value, ok := base.js_map_get(&x.config_values, key); ok do return value
	}
	return nil
}

@(private = "file")
on_configuration_changed :: proc(data: rawptr, event: ^Configuration_Change_Event) {
	c := cast(^Context_Values)data
	changed := make([dynamic]string, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	if event.source == .Default {
		// new setting, reset everything
		for key, _ in base.js_map_next(&c.config_values, &cursor) do append(&changed, key)
		config_cache_clear(c)
	} else {
		for key, _ in base.js_map_next(&c.config_values, &cursor) {
			name := key[len(CONFIG_PREFIX):]
			affected := false
			for k in event.affected_keys {
				if strings.has_prefix(name, k) && (len(name) == len(k) || name[len(k)] == '.') {
					affected = true
					break
				}
			}
			if !affected do continue
			append(&changed, key)
			base.js_value_destroy(base.js_map_get(&c.config_values, key), heap())
			base.js_map_delete(&c.config_values, key)
		}
	}
	fire_changed(c.config_event_service, changed[:])
}

// The keys that changed. Borrowed for the call.
Context_Key_Change_Event :: struct {
	keys: []string,
}

context_key_change_event_affects_some :: proc(e: Context_Key_Change_Event, keys: ^base.Js_Set(string)) -> bool {
	for key in e.keys do if base.js_set_has(keys, key) do return true
	return false
}

context_key_change_event_all_keys_contained_in :: proc(e: Context_Key_Change_Event, keys: ^base.Js_Set(string)) -> bool {
	for key in e.keys do if !base.js_set_has(keys, key) do return false
	return true
}

// A key bound to a scope. A plain value: copy it freely while the service lives. The key must be static, or outlive it.
Context_Key :: struct {
	service:       ^Context_Key_Service,
	key:           string,
	default_value: base.Js_Value,
}

// The value is copied. nil is `undefined`.
context_key_set :: proc(k: Context_Key, value: base.Js_Value) {
	context_key_service_set_context(k.service, k.key, value)
}

context_key_reset :: proc(k: Context_Key) {
	if k.default_value == nil do context_key_service_remove_context(k.service, k.key)
	else do context_key_service_set_context(k.service, k.key, k.default_value)
}

// Borrowed until the key changes.
context_key_get :: proc(k: Context_Key) -> base.Js_Value {
	return context_key_service_get_context_key_value(k.service, k.key)
}

context_key_get_bool :: proc(k: Context_Key) -> bool {
	return !base.js_value_is_falsy(context_key_get(k))
}

// How scopes attach to the elements of the user interface. Upstream talks to DOM elements; this package does not import `dom`,
// so the application installs these once with set_context_key_target_hooks. A target is an element (^dom.Node).
Context_Key_Target_Hooks :: struct {
	parent_element:   proc(target: rawptr) -> rawptr,
	get_attribute:    proc(target: rawptr, name: string) -> (value: string, ok: bool),
	set_attribute:    proc(target: rawptr, name, value: string),
	remove_attribute: proc(target: rawptr, name: string),
}

@(private = "file")
target_hooks: Context_Key_Target_Hooks

set_context_key_target_hooks :: proc(hooks: Context_Key_Target_Hooks) {
	target_hooks = hooks
}

@(private = "file")
Service_Kind :: enum u8 {
	Root,
	Scoped,
	Overlay,
}

// The root is created by services_create, scoped and overlay services by the views that need them; the creator destroys them
// (upstream also disposes scopes explicitly). A parent must outlive its overlays.
Context_Key_Service :: struct {
	on_did_change_context: base.Emitter(Context_Key_Change_Event), // unused by overlays: see context_key_service_subscribe
	kind:                  Service_Kind,
	is_disposed:           bool,
	context_id:            int,
	parent:                ^Context_Key_Service, // Scoped and Overlay
	parent_listener:       base.Disposable,
	paused:                int,
	queued_events:         int,
	queued_keys:           [dynamic]string,
	// Root
	last_context_id:       int,
	contexts:              map[int]^Context_Values,
	input_focused_context: Context_Key,
	// Scoped
	target:                rawptr,
	// Overlay
	overlay:               ^base.Js_Object, // owned
}

context_key_service_create :: proc(configuration: ^Configuration_Service) -> ^Context_Key_Service {
	s := service_new(.Root, nil, 0)
	s.contexts.allocator = heap()
	root := values_create(0, nil)
	root.configuration = configuration
	base.js_map_init(&root.config_values, heap())
	root.config_event_service = s
	if configuration != nil {
		root.config_listener = base.subscribe(&configuration.on_did_change_configuration, root, on_configuration_changed)
	}
	s.contexts[0] = root
	s.input_focused_context = raw_context_key_bind_to(INPUT_FOCUSED_CONTEXT, s)
	return s
}

@(private = "file")
service_new :: proc(kind: Service_Kind, parent: ^Context_Key_Service, id: int) -> ^Context_Key_Service {
	s := new(Context_Key_Service, heap())
	s.kind, s.parent, s.context_id = kind, parent, id
	s.queued_keys.allocator = heap()
	return s
}

// Any kind. The children of a disposed scope stay usable and must still be destroyed before the root.
context_key_service_destroy :: proc(s: ^Context_Key_Service) {
	if s == nil do return
	switch s.kind {
	case .Root:
		for _, values in s.contexts do values_release(values)
		delete(s.contexts)
	case .Scoped:
		// Clear the parent change listener first to avoid forwarding parent events after this service has begun tearing down.
		base.dispose(&s.parent_listener)
		root := root_of(s)
		if values, ok := root.contexts[s.context_id]; ok {
			delete_key(&root.contexts, s.context_id)
			values_release(values)
		}
		if target_hooks.remove_attribute != nil && s.target != nil do target_hooks.remove_attribute(s.target, KEYBINDING_CONTEXT_ATTR)
	case .Overlay: base.js_value_destroy(s.overlay, heap())
	}
	s.is_disposed = true
	base.emitter_destroy(&s.on_did_change_context)
	delete(s.queued_keys)
	free(s, heap())
}

@(private = "file")
root_of :: proc(s: ^Context_Key_Service) -> ^Context_Key_Service {
	r := s
	for r.kind != .Root do r = r.parent
	return r
}

@(private = "file")
values_of :: proc(s: ^Context_Key_Service, id: int) -> ^Context_Values {
	return root_of(s).contexts[id]
}

@(private = "file")
fire_changed :: proc(s: ^Context_Key_Service, keys: []string) {
	if s.paused > 0 {
		s.queued_events += 1
		append(&s.queued_keys, ..keys)
		return
	}
	base.fire(&s.on_did_change_context, Context_Key_Change_Event{keys})
}

// Changes of this scope and of the parents it inherits from. Works for overlays too.
context_key_service_subscribe :: proc(s: ^Context_Key_Service, data: rawptr, call: proc(data: rawptr, event: Context_Key_Change_Event)) -> base.Disposable {
	source := s
	for source.kind == .Overlay do source = source.parent
	return base.subscribe(&source.on_did_change_context, data, call)
}

// Upstream's bufferChangeEvents: changes between begin and end arrive as one event.
context_key_service_begin_buffer_change_events :: proc(s: ^Context_Key_Service) {
	source := s
	for source.kind == .Overlay do source = source.parent
	source.paused += 1
}

context_key_service_end_buffer_change_events :: proc(s: ^Context_Key_Service) {
	source := s
	for source.kind == .Overlay do source = source.parent
	source.paused -= 1
	if source.paused > 0 || source.queued_events == 0 do return
	keys := source.queued_keys // firing may pause this service again
	source.queued_keys = make([dynamic]string, heap())
	source.queued_events = 0
	defer delete(keys)
	base.fire(&source.on_did_change_context, Context_Key_Change_Event{keys[:]})
}

context_key_service_buffer_change_events :: proc(s: ^Context_Key_Service, data: rawptr, callback: proc(data: rawptr)) {
	context_key_service_begin_buffer_change_events(s)
	defer context_key_service_end_buffer_change_events(s)
	callback(data)
}

// Sets the default value (nil removes the key). Not supported by overlays.
context_key_service_create_key :: proc(s: ^Context_Key_Service, key: string, default_value: base.Js_Value = nil) -> Context_Key {
	assert(s.kind != .Overlay, "Not supported.")
	k := Context_Key{s, key, default_value}
	context_key_reset(k)
	return k
}

// A nil rule matches.
context_key_service_context_matches_rules :: proc(s: ^Context_Key_Service, rules: ^Context_Key_Expression) -> bool {
	return context_key_expression_evaluate(rules, context_key_service_own_context(s))
}

// Borrowed until the key changes. nil is `undefined`.
context_key_service_get_context_key_value :: proc(s: ^Context_Key_Service, key: string) -> base.Js_Value {
	x := s
	for x.kind == .Overlay {
		if p := base.js_map_get_ptr(&x.overlay.props, key); p != nil do return p^
		x = x.parent
	}
	return values_get(values_of(x, x.context_id), key)
}

@(private)
context_key_service_set_context :: proc(s: ^Context_Key_Service, key: string, value: base.Js_Value) {
	assert(s.kind != .Overlay, "Not supported.")
	values := values_of(s, s.context_id)
	if values == nil do return
	if values_set(values, key, value) do fire_changed(s, slice.from_ptr(context_key_intern(key), 1))
}

@(private)
context_key_service_remove_context :: proc(s: ^Context_Key_Service, key: string) {
	assert(s.kind != .Overlay, "Not supported.")
	values := values_of(s, s.context_id)
	if values == nil || !base.js_object_has(values.values, key) do return
	base.js_object_delete(values.values, key)
	fire_changed(s, slice.from_ptr(context_key_intern(key), 1))
}

// A child scope for an element. `target` may be nil for a scope that no element carries. See Context_Key_Target_Hooks.
context_key_service_create_scoped :: proc(s: ^Context_Key_Service, target: rawptr = nil) -> ^Context_Key_Service {
	assert(s.kind != .Overlay, "Not supported.")
	root := root_of(s)
	root.last_context_id += 1
	id := root.last_context_id
	root.contexts[id] = values_create(id, values_of(s, s.context_id))
	child := service_new(.Scoped, s, id)
	child.target = target
	child.parent_listener = base.subscribe(&s.on_did_change_context, child, on_parent_changed)
	if target != nil && target_hooks.set_attribute != nil {
		if _, exists := target_hooks.get_attribute(target, KEYBINDING_CONTEXT_ATTR); exists {
			fmt.eprintln("Element already has context attribute")
		}
		buf: [32]u8
		target_hooks.set_attribute(target, KEYBINDING_CONTEXT_ATTR, strconv.write_int(buf[:], i64(id), 10))
	}
	return child
}

@(private = "file")
on_parent_changed :: proc(data: rawptr, event: Context_Key_Change_Event) {
	s := cast(^Context_Key_Service)data
	values := values_of(s, s.context_id)
	for key in event.keys do if values == nil || !base.js_object_has(values.values, key) {
		fire_changed(s, event.keys)
		return
	}
}

// Values that win over those of `s` without changing it. The object is copied; nil is an empty overlay.
context_key_service_create_overlay :: proc(s: ^Context_Key_Service, overlay: ^base.Js_Object = nil) -> ^Context_Key_Service {
	o := service_new(.Overlay, s, s.context_id)
	if overlay == nil do o.overlay = base.js_object_create(heap())
	else do o.overlay = base.js_value_clone(overlay, heap()).(^base.Js_Object)
	return o
}

@(private = "file")
values_context :: proc(values: ^Context_Values) -> Context_Key_Context {
	if values == nil do return {}
	return {values, proc(data: rawptr, key: string) -> base.Js_Value {return values_get(cast(^Context_Values)data, key)}}
}

// Borrowed until the service is destroyed.
context_key_service_own_context :: proc(s: ^Context_Key_Service) -> Context_Key_Context {
	if s.kind != .Overlay do return values_context(values_of(s, s.context_id))
	return {s, proc(data: rawptr, key: string) -> base.Js_Value {
		return context_key_service_get_context_key_value(cast(^Context_Key_Service)data, key)
	}}
}

@(private = "file")
Overlay_Context :: struct {
	overlay: ^Context_Key_Service,
	parent:  Context_Key_Context,
}

// The values that apply to an element: those of the closest ancestor that carries a scope; nil is the root scope. Borrowed
// until the scope is destroyed; the context of an overlay also uses the allocator.
context_key_service_get_context :: proc(s: ^Context_Key_Service, target: rawptr, allocator := context.temp_allocator) -> Context_Key_Context {
	if s.kind != .Overlay do return values_context(values_of(s, find_context_attr(target)))
	o := new(Overlay_Context, allocator)
	o^ = {s, context_key_service_get_context(s.parent, target, allocator)}
	return {o, proc(data: rawptr, key: string) -> base.Js_Value {
		c := cast(^Overlay_Context)data
		if p := base.js_map_get_ptr(&c.overlay.overlay.props, key); p != nil do return p^
		return context_key_context_get_value(c.parent, key)
	}}
}

@(private = "file")
find_context_attr :: proc(target: rawptr) -> int {
	if target_hooks.get_attribute == nil do return 0
	for node := target; node != nil; node = target_hooks.parent_element(node) {
		text := target_hooks.get_attribute(node, KEYBINDING_CONTEXT_ATTR) or_continue
		return strconv.parse_int(text, 10) or_else -1
	}
	return 0
}

// Moves a scope below another parent of the same root.
context_key_service_update_parent :: proc(s: ^Context_Key_Service, parent: ^Context_Key_Service) {
	assert(s.kind == .Scoped, "Cannot update parent of this ContextKeyService")
	if s.parent == parent do return
	values := values_of(s, s.context_id)
	s.parent = parent
	base.dispose(&s.parent_listener)
	s.parent_listener = base.subscribe(&parent.on_did_change_context, s, on_parent_changed)

	old := values.parent
	new_parent := values_of(parent, parent.context_id)
	if new_parent != nil do new_parent.refs += 1
	values.parent = new_parent

	candidates: base.Js_Set(string)
	base.js_set_init(&candidates, context.temp_allocator)
	add :: proc(candidates: ^base.Js_Set(string), from, until: ^Context_Values) {
		for x := from; x != until; x = x.parent {
			cursor: base.Js_Map_Cursor
			for key, _ in base.js_map_next(&x.values.props, &cursor) do base.js_set_add(candidates, key)
			if until != nil do continue // the settings cache belongs to the root, which is shared
			cursor = {}
			for key, _ in base.js_map_next(&x.config_values, &cursor) do base.js_set_add(candidates, key)
		}
	}
	shared := old
	find: for ; shared != nil; shared = shared.parent {
		for x := new_parent; x != nil; x = x.parent do if x == shared do break find
	}
	add(&candidates, old, shared)
	add(&candidates, new_parent, shared)

	changed := make([dynamic]string, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for key in base.js_set_next(&candidates, &cursor) {
		if key == "_contextId" || base.js_object_has(values.values, key) do continue
		if !base.js_value_equals(values_get_collected(old, key), values_get_collected(new_parent, key)) do append(&changed, context_key_intern(key)^)
	}
	values_release(old)
	fire_changed(s, changed[:])
}

// Upstream follows the focus of each window itself. Here the user interface calls this when focus moves, with whether the
// focused element is editable (upstream: focusin, and the blur of an editable element).
context_key_service_set_input_focused :: proc(s: ^Context_Key_Service, is_input_focused: bool) {
	context_key_set(root_of(s).input_focused_context, is_input_focused)
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands

// _setContext(key, value). URIs reach commands as strings already, so upstream's stringifyURIs has nothing to do.
@(private = "file")
set_context_command :: proc(_: rawptr, services: ^Services, args: []any) -> ^base.Promise(base.Js_Value) {
	key := js_to_string(command_arg_js(args, 0), context.temp_allocator)
	context_key_service_create_key(services.context_keys, context_key_intern(key)^, command_arg_js(args, 1))
	return nil
}

@(private = "file")
sorted_infos :: proc() -> []Context_Key_Info {
	infos := slice.clone(raw_context_key_all(), context.temp_allocator)
	slice.stable_sort_by(infos, proc(a, b: Context_Key_Info) -> bool {return base.compare_ignore_case(a.key, b.key) < 0})
	return infos
}

@(private = "file")
info_to_js :: proc(info: Context_Key_Info) -> base.Js_Value {
	o := base.js_object_create(heap())
	base.js_object_set(o, "key", base.js_string(info.key, heap()))
	if info.type != "" do base.js_object_set(o, "type", base.js_string(info.type, heap()))
	if info.description != "" do base.js_object_set(o, "description", base.js_string(info.description, heap()))
	return o
}

@(private = "file")
get_context_key_info_command :: proc(_: rawptr, _: ^Services, _: []any) -> ^base.Promise(base.Js_Value) {
	result := base.js_array_create(heap())
	for info in sorted_infos() do append(&result.items, info_to_js(info))
	return command_result(result)
}

// Prints the keys without duplicates.
@(private = "file")
generate_context_key_info_command :: proc(_: rawptr, _: ^Services, _: []any) -> ^base.Promise(base.Js_Value) {
	result := base.js_array_create(heap())
	defer base.js_value_destroy(result, heap())
	seen := make(map[string]bool, context.temp_allocator)
	for info in sorted_infos() {
		if seen[info.key] do continue
		seen[info.key] = true
		append(&result.items, info_to_js(info))
	}
	fmt.println(base.js_value_stringify(result, allocator = context.temp_allocator))
	return nil
}

// Call once at startup.
register_context_key_commands :: proc() {
	_ = commands_registry_register_command("_setContext", nil, set_context_command)
	_ = commands_registry_register_command(Command{
		id       = "getContextKeyInfo",
		handler  = get_context_key_info_command,
		metadata = &GET_CONTEXT_KEY_INFO_METADATA,
	})
	_ = commands_registry_register_command("_generateContextKeyInfo", nil, generate_context_key_info_command)
}

@(private = "file")
GET_CONTEXT_KEY_INFO_METADATA := Command_Metadata {
	description = "A command that returns information about context keys",
}
