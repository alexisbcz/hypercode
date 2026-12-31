// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspLanguageFeatures.ts (MIT)
// The features of one language server, registered with the editor: providers appear when the server registers a capability,
// and go away when it takes it back, crashes or is replaced. Main thread only.
//
// A provider struct stays valid as long as something that it answered is still in use, because the editor calls it again to
// resolve parts of the answer. After its registration has ended it answers nothing.
package editor_lsp

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"
import "hc:platform"

// What the features use of the editor. Borrowed; everything must outlive the features.
Feature_Services :: struct {
	features:          ^ec.Language_Features_Service,
	models:            ^ec.Model_Service,
	services:          ^platform.Services, // commands, files, markers
	workspace_symbols: ^Workspace_Symbol_Registry, // nil = no workspace symbols
	semantic_styling:  ^ec.Semantic_Tokens_Styling_Service, // optional: is told when a provider is freed
}

// LspClient.registerFeatures. One per client.
Features :: struct {
	using to:                  Feature_Services,
	client:                    ^lsp.Client,
	command_id:                string, // of the editor command that runs commands of this server; owned
	marker_owner:              string, // owned
	diagnostics:               ^Client_Diagnostics,
	registrations:             [dynamic]^Registration,
	own:                       ^Registration, // without a provider, for conversions outside of one
	store:                     base.Disposable_Store,
	selector_update:           base.Timer,
	// The server wants to be asked again.
	on_refresh_semantic_tokens: base.Emitter(struct{}),
	on_refresh_inlay_hints:    base.Emitter(struct{}),
	on_refresh_code_lenses:    base.Emitter(struct{}),
	on_refresh_folding_ranges: base.Emitter(struct{}),
}

@(private = "file")
last_features_id: int

// Owned by the caller; destroy it before the client. Works in every state of the client.
features_create :: proc(client: ^lsp.Client, services: Feature_Services) -> ^Features {
	f := new(Features, heap())
	f.to = services
	f.client = client
	f.registrations.allocator = heap()
	last_features_id += 1
	f.command_id = fmt.aprintf("_lsp.%d.executeCommand", last_features_id, allocator = heap())
	f.marker_owner = fmt.aprintf("lsp.%d.%s", last_features_id, client.options.name, allocator = heap())
	context.allocator = heap()

	base.store_add(&f.store, platform.commands_registry_register_command(f.command_id, f, execute_server_command))
	base.store_add(&f.store, base.subscribe(&client.on_did_refresh, f, on_did_refresh))
	base.store_add(&f.store, base.subscribe(&client.synchronizer.on_did_open, f, on_documents_changed))
	base.store_add(&f.store, base.subscribe(&client.synchronizer.on_did_close, f, on_documents_changed))
	f.own = registration_create(f, nil)
	f.diagnostics = client_diagnostics_create(f)

	register_completion(f)
	register_hover(f)
	register_signature_help(f)
	register_navigation(f)
	register_symbols(f)
	register_code_actions(f)
	register_code_lens(f)
	register_links_and_colors(f)
	register_formatting(f)
	register_rename(f)
	register_folding_and_selection(f)
	register_semantic_tokens(f)
	register_inlay_hints(f)
	return f
}

features_destroy :: proc(f: ^Features) {
	if f == nil do return
	base.clear_timeout(f.selector_update)
	client_diagnostics_destroy(f.diagnostics)
	base.store_destroy(&f.store) // ends all registrations
	own := registration_disposable(f.own)
	base.dispose(&own)
	delete(f.registrations)
	base.emitter_destroy(&f.on_refresh_semantic_tokens)
	base.emitter_destroy(&f.on_refresh_inlay_hints)
	base.emitter_destroy(&f.on_refresh_code_lenses)
	base.emitter_destroy(&f.on_refresh_folding_ranges)
	delete(f.command_id, heap())
	delete(f.marker_owner, heap())
	free(f, heap())
}

@(private = "file")
on_did_refresh :: proc(data: rawptr, kind: lsp.Refresh_Kind) {
	f := cast(^Features)data
	switch kind {
	case .Semantic_Tokens: base.fire(&f.on_refresh_semantic_tokens, struct{}{})
	case .Inlay_Hints: base.fire(&f.on_refresh_inlay_hints, struct{}{})
	case .Code_Lenses: base.fire(&f.on_refresh_code_lenses, struct{}{})
	case .Folding_Ranges: base.fire(&f.on_refresh_folding_ranges, struct{}{})
	case .Inline_Values, .Diagnostics:
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands

// Arguments: the command of the server, then its own arguments. client_execute_command checks the command again, because
// anyone can call an editor command.
@(private = "file")
execute_server_command :: proc(data: rawptr, _: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
	f := cast(^Features)data
	command, ok := platform.command_arg_js(args, 0).(string)
	if !ok do return base.promise_rejected(base.Js_Value, base.error_create("The command of the language server is missing"))
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	arguments := make([]base.Js_Value, max(len(args) - 1, 0), context.temp_allocator)
	for &argument, i in arguments do argument = platform.command_arg_js(args, i + 1)
	return lsp.client_execute_command(f.client, command, arguments if len(arguments) > 0 else nil)
}

// The only way from a command of a server to a command of the editor. nil: the policy forbids it. From `allocator`, an
// arena, and borrowed from `command`.
resolve_command :: proc(f: ^Features, command: Maybe(lsp.Command), allocator: runtime.Allocator) -> Maybe(ec.Command) {
	resolved := lsp.command_policy_resolve(&f.client.commands, command)
	arguments := resolved.arguments.? or_else nil
	switch resolved.kind {
	case .None:
	case .Local:
		return ec.Command{id = strings.clone(resolved.command, allocator), title = resolved.title, arguments = arguments}
	case .Server:
		all := make([]base.Js_Value, len(arguments) + 1, allocator)
		all[0] = resolved.command
		copy(all[1:], arguments)
		return ec.Command{id = strings.clone(f.command_id, allocator), title = resolved.title, arguments = all}
	}
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Registrations

// One capability that the server registered. The `data` of its providers.
@(private)
Registration :: struct {
	refs:       int, // 1 while the server offers the capability, 1 for each request and each answer in use
	features:   ^Features, // nil once the capability is gone
	arena:      runtime.Arena, // holds the providers and what they point to
	selector:   Maybe([]lsp.Document_Filter), // borrowed from the options, which live as long as `features` is set
	resolves:   bool, // the server has a request that completes the items
	extra:      rawptr, // for the feature
	enrolments: [dynamic]Enrolment,
	owned:      base.Disposable_Store, // ends with the registration
	styling:    ^ec.Semantic_Tokens_Styling_Service,
	// The events of the providers.
	on_did_change:         base.Emitter(struct{}),
	on_did_change_lenses:  base.Emitter(^ec.Code_Lens_Provider),
	on_did_change_folding: base.Emitter(^ec.Folding_Range_Provider),
}

@(private = "file")
Enrolment :: struct {
	registry:     rawptr,
	provider:     rawptr,
	add:          proc(registry, provider: rawptr, selector: ec.Language_Selector) -> base.Disposable,
	registration: base.Disposable,
}

@(private)
registration_create :: proc(f: ^Features, selector: Maybe([]lsp.Document_Filter), resolves := false) -> ^Registration {
	r := new(Registration, heap())
	r.refs = 1
	r.features = f
	r.arena.backing_allocator = heap()
	r.selector = selector
	r.resolves = resolves
	r.styling = f.semantic_styling
	r.enrolments.allocator = heap()
	append(&f.registrations, r)
	return r
}

@(private)
registration_allocator :: proc(r: ^Registration) -> runtime.Allocator {
	return runtime.arena_allocator(&r.arena)
}

@(private)
registration_retain :: proc(r: ^Registration) -> ^Registration {
	r.refs += 1
	return r
}

@(private)
registration_release :: proc(r: ^Registration) {
	r.refs -= 1
	if r.refs > 0 do return
	if r.styling != nil do for e in r.enrolments do ec.semantic_tokens_styling_service_forget(r.styling, e.provider)
	delete(r.enrolments)
	base.emitter_destroy(&r.on_did_change)
	base.emitter_destroy(&r.on_did_change_lenses)
	base.emitter_destroy(&r.on_did_change_folding)
	runtime.arena_destroy(&r.arena)
	free(r, heap())
}

// The Disposable for the handler of the capability.
@(private)
registration_disposable :: proc(r: ^Registration) -> base.Disposable {
	context.allocator = heap()
	return base.to_disposable(r, proc(data: rawptr) {
		self := cast(^Registration)data
		f := self.features
		for other, i in f.registrations do if other == self {
			ordered_remove(&f.registrations, i)
			break
		}
		self.features = nil
		self.selector = nil
		for &e in self.enrolments do base.dispose(&e.registration)
		base.store_destroy(&self.owned)
		registration_release(self)
	})
}

// Registers a copy of the provider, whose `data` must be the registration.
@(private)
enroll :: proc(r: ^Registration, registry: ^ec.Language_Feature_Registry($T), provider: T) -> ^T {
	copied := new_clone(provider, registration_allocator(r))
	e := Enrolment{registry, copied, proc(registry, provider: rawptr, selector: ec.Language_Selector) -> base.Disposable {
		return ec.language_feature_registry_register(cast(^ec.Language_Feature_Registry(T))registry, selector, cast(^T)provider)
	}, {}}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	e.registration = e.add(e.registry, e.provider, registration_selector(r, context.temp_allocator))
	append(&r.enrolments, e)
	return copied
}

// A selector of the server says which languages, but not that only files of the project of this server are meant. Without that,
// two servers of the same kind for two projects would both be asked, and the editor could take the wrong one as formatter.
@(private = "file")
registration_selector :: proc(r: ^Registration, allocator: runtime.Allocator) -> ec.Language_Selector {
	f := r.features
	client := f.client
	items := make([dynamic]ec.Language_Selector_Item, allocator)
	filters: []ec.Language_Selector_Item
	if r.selector == nil {
		languages := make([]ec.Language_Selector_Item, max(len(client.options.language_ids), 1), allocator)
		languages[0] = ec.Language_Filter{language = "*"}
		for id, i in client.options.language_ids do languages[i] = ec.Language_Filter{language = id}
		filters = languages
	} else {
		filters, _ = language_selector_from_lsp(r.selector, allocator).([]ec.Language_Selector_Item)
	}
	root := base.uri_fs_path(client.options.root, allocator) if client.options.root.scheme == "file" else ""
	for item in filters {
		filter := item.(ec.Language_Filter)
		if root == "" || filter.pattern != nil || filter.scheme != "" && filter.scheme != "file" {
			append(&items, filter)
			continue
		}
		inside := filter
		inside.scheme = "file"
		inside.pattern = base.Relative_Pattern{root, "**"}
		append(&items, inside)
		for document in client.synchronizer.documents {
			uri := document.source.uri
			if !document.is_open || !is_outside_root(client, uri) || filter.scheme != "" && filter.scheme != uri.scheme do continue
			single := filter
			single.scheme = uri.scheme
			single.pattern = base.uri_fs_path(uri, allocator)
			append(&items, single)
		}
	}
	return items[:]
}

@(private = "file")
is_outside_root :: proc(client: ^lsp.Client, uri: base.Uri) -> bool {
	root := client.options.root
	if root.scheme == "" do return false
	return !base.ext_uri_is_equal_or_parent(base.EXT_URI_BIASED_IGNORE_PATH_CASE, uri, root)
}

// The selectors name the documents outside of the root one by one.
@(private = "file")
on_documents_changed :: proc(data: rawptr, document: ^lsp.Document) {
	f := cast(^Features)data
	if !is_outside_root(f.client, document.source.uri) || f.selector_update != 0 do return
	f.selector_update = base.set_timeout(0, f, proc(data: rawptr) {
		self := cast(^Features)data
		self.selector_update = 0
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		for r in self.registrations {
			if len(r.enrolments) == 0 do continue
			selector := registration_selector(r, context.temp_allocator)
			for &e in r.enrolments {
				previous := e.registration
				e.registration = e.add(e.registry, e.provider, selector)
				base.dispose(&previous)
			}
		}
	})
}
