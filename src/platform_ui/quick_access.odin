// Ported from vscode/src/vs/platform/quickinput/common/quickAccess.ts and quickinput/browser/quickAccess.ts (MIT)
// One quick pick whose prefix (">", "@", "?") says which provider fills it.
package platform_ui

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:platform"

// #region Registry

// What a provider gets for one showing. Everything must live until `drop`, or forever.
Quick_Access_Run_Options :: struct {
	from:           string, // who asks, for the command history
	placeholder:    string,
	data:           rawptr, // for the callbacks, which are optional
	handle_accept:  proc(data: rawptr, item: ^Quick_Pick_Item, in_background: bool), // instead of running the item, which may be nil
	drop:           proc(data: rawptr), // when the quick access has closed

	// For the provider of files
	include_help:   bool,
	filter:         proc(data: rawptr, item: ^Quick_Pick_Item) -> bool,
	addition_picks: []^Quick_Pick_Item,
}

Quick_Access_Default_Filter_Kind :: enum u8 {
	Preserve, // the value as it is given
	Last, // the value when something was accepted the last time
}

// The first filter when quick access opens with just the prefix. nil = none; a string stands for itself.
Quick_Access_Default_Filter :: union {
	string,
	Quick_Access_Default_Filter_Kind,
}

// Fills quick picks.
Quick_Access_Provider :: struct {
	data:           rawptr,
	default_filter: proc(data: rawptr) -> Quick_Access_Default_Filter, // optional
	// Called when the user typed the prefix. The caller shows the picker afterwards. The token is cancelled when the picker closes
	// without a pick; providers check it after everything that takes time. The result is disposed when the picker closes, before the
	// picker is destroyed.
	provide:        proc(data: rawptr, picker: ^Quick_Pick, token: base.Cancellation_Token, options: ^Quick_Access_Run_Options) -> base.Disposable,
	dispose:        proc(data: rawptr), // optional
}

Quick_Access_Help :: struct {
	prefix:               string, // default: that of the provider
	description:          string,
	command_id:           string, // brings up the provider
	command_center_order: Maybe(int), // nil = not in the command center
	command_center_label: string, // default: the description
}

// The strings and slices are static.
Quick_Access_Descriptor :: struct {
	prefix:       string, // "": the default provider
	placeholder:  string,
	help_entries: []Quick_Access_Help,
	context_key:  string, // true while the provider shows
	when_:        ^platform.Context_Key_Expression, // optional
	create:       proc(services: ^platform.Services) -> Quick_Access_Provider, // on first use
}

@(private = "file")
Registered_Provider :: struct {
	using descriptor: Quick_Access_Descriptor,
	refs:             int, // the registry and controllers with a provider
}

@(private = "file")
registry: struct {
	providers: [dynamic]^Registered_Provider, // by decreasing length of the prefix, so that "ext install" wins over "ext"
	default:   ^Registered_Provider,
}

@(private = "file")
release_registered :: proc(p: ^Registered_Provider) {
	p.refs -= 1
	if p.refs == 0 do free(p, heap())
}

quick_access_register_provider :: proc(descriptor: Quick_Access_Descriptor) -> base.Disposable {
	if registry.providers.allocator.procedure == nil do registry.providers.allocator = heap()
	p := make_new(Registered_Provider)
	p.descriptor, p.refs = descriptor, 1
	if descriptor.prefix == "" {
		if registry.default != nil do release_registered(registry.default)
		registry.default = p
	} else {
		append(&registry.providers, p)
		slice.stable_sort_by(registry.providers[:], proc(a, b: ^Registered_Provider) -> bool {return len(a.prefix) > len(b.prefix)})
	}
	return base.to_disposable(p, proc(data: rawptr) {
		p := (^Registered_Provider)(data)
		if registry.default == p {
			registry.default = nil
			release_registered(p)
		} else if i, ok := slice.linear_search(registry.providers[:], p); ok {
			ordered_remove(&registry.providers, i)
			release_registered(p)
		}
	})
}

@(private = "file")
is_active :: proc(p: ^Registered_Provider, keys: ^platform.Context_Key_Service) -> bool {
	return p.when_ == nil || platform.context_key_service_context_matches_rules(keys, p.when_)
}

// The default provider comes first.
quick_access_get_providers :: proc(keys: ^platform.Context_Key_Service, allocator := context.allocator) -> []Quick_Access_Descriptor {
	out := make([dynamic]Quick_Access_Descriptor, allocator)
	if registry.default != nil && is_active(registry.default, keys) do append(&out, registry.default.descriptor)
	for p in registry.providers do if is_active(p, keys) do append(&out, p.descriptor)
	return out[:]
}

@(private = "file")
find_provider :: proc(value: string, keys: ^platform.Context_Key_Service) -> ^Registered_Provider {
	if value != "" do for p in registry.providers do if strings.has_prefix(value, p.prefix) && is_active(p, keys) do return p
	return registry.default
}

// The provider for a text that starts with a prefix, or else the default one.
quick_access_get_provider :: proc(value: string, keys: ^platform.Context_Key_Service) -> (descriptor: Quick_Access_Descriptor, ok: bool) {
	p := find_provider(value, keys)
	if p == nil do return {}, false
	return p.descriptor, true
}

// #endregion

// #region Controller

// Borrowed for the call, except provider_options and quick_navigate, which must live until the quick access closes.
Quick_Access_Options :: struct {
	provider_prefix:           Maybe(string), // the provider, whatever the value is
	anchor:                    base_ui.View_Anchor,
	anchor_position:           Quick_Input_Anchor_Position,
	quick_navigate:            Maybe(Quick_Navigate_Configuration),
	item_activation:           Maybe(Item_Activation), // default: .First, or .Second with quick_navigate
	preserve_value:            bool, // takes the value as it is
	provider_options:          Quick_Access_Run_Options,
	enabled_provider_prefixes: Maybe([]string), // default: all
	placeholder:               Maybe(string),
}

@(private = "file")
Provider_Entry :: struct {
	registered: ^Registered_Provider,
	provider:   Quick_Access_Provider,
	last_value: Maybe(string), // owned; when something was accepted
}

// The options that a new picker for another provider takes over
@(private = "file")
Held_Options :: struct {
	refs:             int,
	provider_prefix:  Maybe(string), // owned, like the next one
	enabled_prefixes: Maybe([]string),
	run:              Quick_Access_Run_Options,
}

@(private = "file")
Quick_Access_Showing :: struct {
	controller: ^Quick_Access_Controller,
	picker:     ^Quick_Pick,
	entry:      ^Provider_Entry, // or nil
	value:      string, // owned
	held:       ^Held_Options,
	source:     ^base.Cancellation_Token_Source,
	provided:   base.Disposable,
	result:     ^base.Promise(Quick_Pick_Result), // or nil
}

Quick_Access_Controller :: struct {
	service: ^Quick_Input_Service,
	entries: [dynamic]^Provider_Entry,
	visible: ^Quick_Access_Showing,
}

@(private)
quick_access_controller_create :: proc(service: ^Quick_Input_Service) -> ^Quick_Access_Controller {
	c := make_new(Quick_Access_Controller)
	c.service = service
	c.entries.allocator = heap()
	return c
}

@(private)
quick_access_controller_destroy :: proc(c: ^Quick_Access_Controller) {
	if c.visible != nil do quick_input_hide(c.visible.picker)
	for e in c.entries {
		if e.provider.dispose != nil do e.provider.dispose(e.provider.data)
		drop(e.last_value.? or_else "")
		release_registered(e.registered)
		free(e, heap())
	}
	delete(c.entries)
	free_later(c)
}

quick_access_show :: proc(c: ^Quick_Access_Controller, value := "", options := Quick_Access_Options{}) {
	show_or_pick(c, value, options, hold_options(options), nil)
}

// Like quick_access_show, but the result is the item that the user picks, which does not run. Not accepted when the provider was
// already visible.
quick_access_pick :: proc(c: ^Quick_Access_Controller, value := "", options := Quick_Access_Options{}) -> ^base.Promise(Quick_Pick_Result) {
	result := base.promise_create(Quick_Pick_Result, quick_pick_result_destroy)
	show_or_pick(c, value, options, hold_options(options), base.promise_retain(result))
	return result
}

@(private = "file")
hold_options :: proc(o: Quick_Access_Options) -> ^Held_Options {
	h := make_new(Held_Options)
	h.refs, h.run = 1, o.provider_options
	if prefix, ok := o.provider_prefix.?; ok do h.provider_prefix = clone(prefix)
	if prefixes, ok := o.enabled_provider_prefixes.?; ok do h.enabled_prefixes = clone_strings(prefixes)
	return h
}

// In a later turn: the picker closes before it runs an item.
@(private = "file")
release_options :: proc(h: ^Held_Options) {
	base.set_timeout(0, h, proc(data: rawptr) {
		h := (^Held_Options)(data)
		h.refs -= 1
		if h.refs > 0 do return
		if h.run.drop != nil do h.run.drop(h.run.data)
		drop(h.provider_prefix.? or_else "")
		if prefixes, ok := h.enabled_prefixes.?; ok do drop_strings(prefixes)
		free(h, heap())
	})
}

@(private = "file")
get_entry :: proc(c: ^Quick_Access_Controller, value: string, held: ^Held_Options) -> ^Provider_Entry {
	registered := find_provider(held.provider_prefix.? or_else value, c.service.services.context_keys)
	if registered == nil do return nil
	if prefixes, ok := held.enabled_prefixes.?; ok && !slice.contains(prefixes, registered.prefix) do return nil
	for e in c.entries do if e.registered == registered do return e
	e := make_new(Provider_Entry)
	e.registered = registered
	registered.refs += 1
	e.provider = registered.create(c.service.services)
	append(&c.entries, e)
	return e
}

// Takes over the references `held` and `result`.
@(private = "file")
show_or_pick :: proc(c: ^Quick_Access_Controller, wanted: string, o: Quick_Access_Options, held: ^Held_Options, result: ^base.Promise(Quick_Pick_Result)) {
	value := strings.clone(wanted, context.temp_allocator) // it may belong to the picker that closes
	entry := get_entry(c, value, held)
	visible := c.visible

	// The same provider is already on the screen.
	if visible != nil && entry != nil && visible.entry == entry {
		// Apply the value only if it is more specific than the prefix.
		if value != entry.registered.prefix && !o.preserve_value do quick_pick_set_value(visible.picker, value)
		if c.visible == visible do adjust_selection(visible.picker, entry, o.preserve_value)
		release_options(held)
		if result != nil {
			base.promise_resolve(result, Quick_Pick_Result{})
			base.promise_release(result)
		}
		return
	}

	if entry != nil && !o.preserve_value {
		rewritten: Maybe(string)
		// Keep the filter of the visible provider, with the new prefix.
		if visible != nil && visible.entry != nil {
			filter := visible.value[min(len(visible.entry.registered.prefix), len(visible.value)):]
			if filter != "" do rewritten = strings.concatenate({entry.registered.prefix, filter}, context.temp_allocator)
		}
		if rewritten == nil && entry.provider.default_filter != nil {
			switch filter in entry.provider.default_filter(entry.provider.data) {
			case Quick_Access_Default_Filter_Kind: if filter == .Last do rewritten = entry.last_value
			case string: rewritten = strings.concatenate({entry.registered.prefix, filter}, context.temp_allocator)
			}
		}
		if v, ok := rewritten.?; ok do value = strings.clone(v, context.temp_allocator)
	}

	restored: Maybe(base_ui.Input_Range)
	if visible != nil && visible.picker.value == value do restored = quick_input_value_selection(visible.picker)

	p := quick_pick_create(c.service)
	s := make_new(Quick_Access_Showing)
	s^ = {controller = c, picker = p, entry = entry, value = clone(value), held = held, result = result}
	p.filter_data = s
	p.filter_value = proc(data: rawptr, value: string) -> string {
		s := (^Quick_Access_Showing)(data)
		return value[min(len(s.entry.registered.prefix), len(value)):] if s.entry != nil else value
	}
	quick_pick_set_value(p, value)
	adjust_selection(p, entry, o.preserve_value)
	p.placeholder = o.placeholder.? or_else (entry.registered.placeholder if entry != nil else "")
	p.anchor, p.anchor_position = o.anchor, o.anchor_position
	p.quick_navigate = o.quick_navigate
	p.hide_input = o.quick_navigate != nil && visible == nil // only hide the input if there was no picker open already
	if activation, ok := o.item_activation.?; ok do p.item_activation = activation
	else if o.quick_navigate != nil do p.item_activation = .Second
	if entry != nil do p.context_key = entry.registered.context_key

	if result != nil do base.subscribe(&p.on_will_accept, s, proc(data: rawptr, veto: ^bool) {
		veto^ = true
		quick_input_hide((^Quick_Access_Showing)(data).picker)
	})
	c.visible = s
	base.subscribe(&p.on_did_change_value, s, on_value)
	base.subscribe(&p.on_did_accept, s, proc(data: rawptr, _: Quick_Pick_Accept_Event) {
		s := (^Quick_Access_Showing)(data)
		if s.entry == nil do return
		old := s.entry.last_value.? or_else ""
		s.entry.last_value = clone(s.picker.value)
		drop(old)
	})
	s.source = base.cancellation_token_source_create()
	if entry != nil {
		s.provided = entry.provider.provide(entry.provider.data, p, base.cancellation_token_source_token(s.source), &held.run)
	}
	base.subscribe(&p.on_did_hide, s, on_hide)

	quick_input_show(p)
	if range, ok := restored.?; ok && c.visible == s do quick_pick_set_value_selection(p, range)
}

@(private = "file")
on_hide :: proc(data: rawptr, _: Quick_Input_Hide_Reason) {
	s := (^Quick_Access_Showing)(data)
	p := s.picker
	if len(p.selected_items) == 0 do base.cancellation_token_source_cancel(s.source)
	if s.controller.visible == s do s.controller.visible = nil
	base.dispose(&s.provided)
	if s.result != nil {
		base.promise_resolve(s.result, quick_pick_result_create(p, p.selected_items[:]) if len(p.selected_items) > 0 else Quick_Pick_Result{})
		base.promise_release(s.result)
	}
	base.cancellation_token_source_destroy(s.source)
	quick_input_destroy(p)
	release_options(s.held)
	drop(s.value)
	free_later(s)
}

// Another prefix brings up another provider.
@(private = "file")
on_value :: proc(data: rawptr, value: string) {
	s := (^Quick_Access_Showing)(data)
	c := s.controller
	if get_entry(c, value, s.held) == s.entry {
		assign(&s.value, value)
		return
	}
	s.held.refs += 1
	show_or_pick(c, value, {preserve_value = true}, s.held, nil)
}

// The cursor at the end, or all but the prefix selected.
@(private = "file")
adjust_selection :: proc(p: ^Quick_Pick, entry: ^Provider_Entry, at_end: bool) {
	end := len(utf16(p.value))
	start := end if at_end else len(utf16(entry.registered.prefix)) if entry != nil else 0
	quick_pick_set_value_selection(p, base_ui.Input_Range{start, end})
}

// #endregion
