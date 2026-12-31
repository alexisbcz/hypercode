// Ported from monaco-editor/monaco-lsp-client/src/adapters/LspCapabilitiesRegistry.ts (MIT)
// What the client can do, and what the server offers: statically in the answer to `initialize`, or dynamically with
// client/registerCapability. Both arrive at the same handlers. Main thread only.
//
// Unlike upstream, a registry outlives its server: capabilities_registry_reset removes what the server registered, so that the
// same handlers work with the next process.
package lsp

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "hc:base"

@(private = "file")
Static_Capability :: struct {
	id:  u64,
	cap: ^base.Js_Object, // owned
}

@(private = "file")
Capability_Handler :: struct {
	id:                       u64,
	method:                   string, // static
	handle_static_capability: bool,
	data:                     rawptr,
	call:                     rawptr,
	invoke:                   proc(h: ^Capability_Handler, options: rawptr) -> base.Disposable,
}

@(private = "file")
Handler_Disposable :: struct {
	handler:    u64,
	disposable: base.Disposable,
}

@(private = "file")
Capability_Registration :: struct {
	id:                  string, // in `message`
	method:              string, // in `message` or static
	options:             rawptr, // ^T of the capability, in `message`; nil if this client does not know the method
	is_from_static:      bool,
	message:             ^Message, // owned; only its arena is used
	handler_disposables: [dynamic]Handler_Disposable,
}

Capabilities_Registry :: struct {
	allocator:               runtime.Allocator,
	last_id:                 u64,
	static_capabilities:     [dynamic]Static_Capability,
	handlers:                [dynamic]^Capability_Handler,
	registrations:           [dynamic]^Capability_Registration, // in the order of arrival
	has_server_capabilities: bool,
	subscriptions:           base.Disposable_Store,
	// After registrations changed. Not fired by reset.
	on_did_change:           base.Emitter(struct {}),
}

// Owned by the caller; destroy it before the connection.
capabilities_registry_create :: proc(connection: ^Connection, allocator := context.allocator) -> ^Capabilities_Registry {
	r := new(Capabilities_Registry, allocator)
	r.allocator = allocator
	r.static_capabilities.allocator = allocator
	r.handlers.allocator = allocator
	r.registrations.allocator = allocator

	Answer :: ^base.Promise(struct {})
	answer :: proc(err: base.Error) -> Answer {
		if err == nil do return base.promise_resolved(struct {}{})
		defer base.error_destroy(err)
		return base.promise_rejected(struct {}, err)
	}
	base.store_add(&r.subscriptions, connection_on_request(connection, CLIENT_REGISTER_CAPABILITY, r, proc(data: rawptr, params: ^Registration_Params, _: base.Cancellation_Token) -> Answer {
		self := cast(^Capabilities_Registry)data
		err: base.Error
		for registration in params.registrations {
			err = register(self, registration.id, registration.method, registration.register_options, false)
			if err != nil do break
		}
		base.fire(&self.on_did_change, struct {}{})
		return answer(err)
	}))
	base.store_add(&r.subscriptions, connection_on_request(connection, CLIENT_UNREGISTER_CAPABILITY, r, proc(data: rawptr, params: ^Unregistration_Params, _: base.Cancellation_Token) -> Answer {
		self := cast(^Capabilities_Registry)data
		err: base.Error
		for unregistration in params.unregisterations {
			found := -1
			for registration, i in self.registrations {
				if !registration.is_from_static && registration.id == unregistration.id && registration.method == known_method(unregistration.method) do found = i
			}
			if found < 0 {
				err = base.error_format(.Error, "No registration for method %s with id %s", unregistration.method, unregistration.id)
				break
			}
			registration := self.registrations[found]
			ordered_remove(&self.registrations, found)
			registration_destroy(registration, self.allocator)
		}
		base.fire(&self.on_did_change, struct {}{})
		return answer(err)
	}))
	return r
}

capabilities_registry_destroy :: proc(r: ^Capabilities_Registry) {
	if r == nil do return
	capabilities_registry_reset(r)
	base.store_destroy(&r.subscriptions)
	base.emitter_destroy(&r.on_did_change)
	for s in r.static_capabilities do base.js_value_destroy(s.cap, r.allocator)
	delete(r.static_capabilities)
	for h in r.handlers do free(h, r.allocator)
	delete(r.handlers)
	delete(r.registrations)
	free(r, r.allocator)
}

// Forgets everything the server registered; the handlers get their disposables disposed.
capabilities_registry_reset :: proc(r: ^Capabilities_Registry) {
	for len(r.registrations) > 0 do registration_destroy(pop(&r.registrations), r.allocator)
	r.has_server_capabilities = false
}

@(private = "file")
registration_destroy :: proc(registration: ^Capability_Registration, allocator: runtime.Allocator) {
	for &h in registration.handler_disposables do base.dispose(&h.disposable)
	delete(registration.handler_disposables)
	message_destroy(registration.message)
	free(registration, allocator)
}

// The specification registers semantic tokens with one method for all three requests.
@(private = "file")
known_method :: proc(method: string) -> string {
	return CAPABILITY_TEXT_DOCUMENT_SEMANTIC_TOKENS_FULL.method if method == "textDocument/semanticTokens" else method
}

// `options` is copied.
@(private = "file")
register :: proc(r: ^Capabilities_Registry, id, method_name: string, options: base.Js_Value, is_from_static: bool) -> base.Error {
	method := known_method(method_name)
	for other in r.registrations do if other.method == method && other.id == id {
		return base.error_format(.Error, "Handler for method %s with id %s already registered", method, id)
	}

	message := new(Message, runtime.heap_allocator())
	message.arena.backing_allocator = runtime.heap_allocator()
	allocator := message_allocator(message)
	registration := new(Capability_Registration, r.allocator)
	registration.message = message
	registration.id = strings.clone(id, allocator)
	registration.method = strings.clone(method, allocator)
	registration.is_from_static = is_from_static
	registration.handler_disposables.allocator = r.allocator
	for info in CAPABILITIES do if info.method == method {
		value := base.js_value_clone(options, allocator)
		if _, is_object := value.(^base.Js_Object); !is_object do value = base.js_object_create(allocator) // `true` or absent
		decoder := Decoder{allocator = allocator}
		registration.options = info.create(&decoder, value)
		if registration.options == nil {
			registration_destroy(registration, r.allocator)
			return base.error_format(.Error, "Malformed options for method %s (expected %s)", method, decoder.problem)
		}
		break
	}
	append(&r.registrations, registration)
	for i := 0; i < len(r.handlers); i += 1 do connect(registration, r.handlers[i])
	return nil
}

@(private = "file")
connect :: proc(registration: ^Capability_Registration, h: ^Capability_Handler) {
	if h.method != registration.method || registration.options == nil do return
	if !h.handle_static_capability && registration.is_from_static do return
	append(&registration.handler_disposables, Handler_Disposable{h.id, h.invoke(h, registration.options)})
}

// `handler` is called with the options of each registration of the capability, now and later; what it returns is disposed when
// the registration ends. The options stay valid until then. `handle_static_capability` includes the capabilities from the answer to
// `initialize`, whose selector is nil unless the server names one.
capabilities_registry_register_handler :: proc(
	r: ^Capabilities_Registry,
	capability: Capability($T),
	handle_static_capability: bool,
	data: rawptr,
	handler: proc(data: rawptr, options: ^T) -> base.Disposable,
) -> base.Disposable {
	r.last_id += 1
	h := new(Capability_Handler, r.allocator)
	h^ = {
		id = r.last_id,
		method = capability.method,
		handle_static_capability = handle_static_capability,
		data = data,
		call = rawptr(handler),
		invoke = proc(h: ^Capability_Handler, options: rawptr) -> base.Disposable {
			callback := cast(proc(data: rawptr, options: ^T) -> base.Disposable)h.call
			return callback(h.data, cast(^T)options)
		},
	}
	append(&r.handlers, h)
	for i := 0; i < len(r.registrations); i += 1 do connect(r.registrations[i], h)

	return base.Disposable{r, h.id, proc(data: rawptr, id: u64) {
		self := cast(^Capabilities_Registry)data
		for other, i in self.handlers do if other.id == id {
			ordered_remove(&self.handlers, i)
			free(other, self.allocator)
			break
		}
		for registration in self.registrations {
			for h, i in registration.handler_disposables do if h.handler == id {
				disposable := h.disposable
				ordered_remove(&registration.handler_disposables, i)
				base.dispose(&disposable)
				break
			}
		}
	}}
}

// `capability` is copied. Dispose the result before the registry is destroyed.
capabilities_registry_add_static_client_capabilities :: proc(r: ^Capabilities_Registry, capability: Client_Capabilities) -> base.Disposable {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	capability := capability
	value := client_capabilities_to_js(&capability, runtime.arena_allocator(&arena))
	r.last_id += 1
	append(&r.static_capabilities, Static_Capability{r.last_id, base.js_value_clone(value, r.allocator).(^base.Js_Object)})
	return base.Disposable{r, r.last_id, proc(data: rawptr, id: u64) {
		self := cast(^Capabilities_Registry)data
		for s, i in self.static_capabilities do if s.id == id {
			base.js_value_destroy(s.cap, self.allocator)
			ordered_remove(&self.static_capabilities, i)
			return
		}
	}}
}

// All static capabilities merged. Everything comes from `allocator`, an arena.
capabilities_registry_get_client_capabilities :: proc(r: ^Capabilities_Registry, allocator: runtime.Allocator) -> (result: Client_Capabilities) {
	merged := base.js_object_create(allocator)
	for s in r.static_capabilities do base.js_object_mixin(merged, s.cap)
	decoder := Decoder{allocator = allocator}
	client_capabilities_from_js(&decoder, merged, &result)
	return
}

// `capabilities` is the JSON form, so that nothing the server says gets lost.
capabilities_registry_set_server_capabilities :: proc(r: ^Capabilities_Registry, capabilities: ^base.Js_Object) {
	assert(!r.has_server_capabilities, "Server capabilities already set")
	r.has_server_capabilities = true
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	add :: proc(r: ^Capabilities_Registry, method: string, options: base.Js_Value) {
		if base.js_value_is_falsy(options) do return
		err := register(r, method, method, options, true)
		base.on_unexpected_external_error(err)
		base.error_destroy(err)
	}
	get :: proc(o: ^base.Js_Object, keys: ..string) -> base.Js_Value {
		at := o
		for key, i in keys {
			value := base.js_object_get(at, key)
			if i == len(keys) - 1 do return value
			next, ok := value.(^base.Js_Object)
			if !ok do return nil
			at = next
		}
		return nil
	}

	add_sync(r, get(capabilities, "textDocumentSync"))
	for p in STATIC_PROVIDERS do add(r, p.method, get(capabilities, p.key))
	for p in STATIC_FILE_OPERATIONS do add(r, p.method, get(capabilities, "workspace", "fileOperations", p.key))
	add(r, WORKSPACE_DID_CHANGE_WORKSPACE_FOLDERS.method, get(capabilities, "workspace", "workspaceFolders", "changeNotifications"))
	base.fire(&r.on_did_change, struct {}{})

	add_sync :: proc(r: ^Capabilities_Registry, value: base.Js_Value) {
		allocator := context.temp_allocator
		open_close, will_save, will_save_wait_until, save: base.Js_Value
		kind := base.Js_Value(f64(Text_Document_Sync_Kind.None))
		#partial switch sync in value {
		case f64:
			kind = sync
			open_close = sync != f64(Text_Document_Sync_Kind.None)
			save = open_close
		case ^base.Js_Object:
			open_close = base.js_object_get(sync, "openClose")
			if change := base.js_object_get(sync, "change"); change != nil do kind = change
			will_save = base.js_object_get(sync, "willSave")
			will_save_wait_until = base.js_object_get(sync, "willSaveWaitUntil")
			save = base.js_object_get(sync, "save")
		case:
			return
		}
		change := base.js_object_create(allocator)
		base.js_object_set(change, "syncKind", kind)
		add(r, TEXT_DOCUMENT_DID_OPEN.method, open_close)
		add(r, TEXT_DOCUMENT_DID_CLOSE.method, open_close)
		add(r, TEXT_DOCUMENT_DID_CHANGE.method, change)
		add(r, TEXT_DOCUMENT_WILL_SAVE.method, will_save)
		add(r, TEXT_DOCUMENT_WILL_SAVE_WAIT_UNTIL.method, will_save_wait_until)
		add(r, TEXT_DOCUMENT_DID_SAVE.method, save)
	}
}

@(private = "file")
Static_Provider :: struct {
	method, key: string,
}

@(private = "file", rodata)
STATIC_PROVIDERS := [?]Static_Provider {
	{"textDocument/completion", "completionProvider"},
	{"textDocument/hover", "hoverProvider"},
	{"textDocument/signatureHelp", "signatureHelpProvider"},
	{"textDocument/definition", "definitionProvider"},
	{"textDocument/references", "referencesProvider"},
	{"textDocument/documentHighlight", "documentHighlightProvider"},
	{"textDocument/documentSymbol", "documentSymbolProvider"},
	{"textDocument/codeAction", "codeActionProvider"},
	{"textDocument/codeLens", "codeLensProvider"},
	{"textDocument/documentLink", "documentLinkProvider"},
	{"textDocument/formatting", "documentFormattingProvider"},
	{"textDocument/rangeFormatting", "documentRangeFormattingProvider"},
	{"textDocument/onTypeFormatting", "documentOnTypeFormattingProvider"},
	{"textDocument/rename", "renameProvider"},
	{"textDocument/foldingRange", "foldingRangeProvider"},
	{"textDocument/declaration", "declarationProvider"},
	{"textDocument/typeDefinition", "typeDefinitionProvider"},
	{"textDocument/implementation", "implementationProvider"},
	{"textDocument/documentColor", "colorProvider"},
	{"textDocument/selectionRange", "selectionRangeProvider"},
	{"textDocument/linkedEditingRange", "linkedEditingRangeProvider"},
	{"textDocument/prepareCallHierarchy", "callHierarchyProvider"},
	{"textDocument/semanticTokens/full", "semanticTokensProvider"},
	{"textDocument/inlayHint", "inlayHintProvider"},
	{"textDocument/inlineValue", "inlineValueProvider"},
	{"textDocument/inlineCompletion", "inlineCompletionProvider"},
	{"textDocument/diagnostic", "diagnosticProvider"},
	{"textDocument/moniker", "monikerProvider"},
	{"textDocument/prepareTypeHierarchy", "typeHierarchyProvider"},
	{"workspace/symbol", "workspaceSymbolProvider"},
	{"workspace/executeCommand", "executeCommandProvider"},
}

@(private = "file", rodata)
STATIC_FILE_OPERATIONS := [?]Static_Provider {
	{"workspace/didCreateFiles", "didCreate"},
	{"workspace/willCreateFiles", "willCreate"},
	{"workspace/didRenameFiles", "didRename"},
	{"workspace/willRenameFiles", "willRename"},
	{"workspace/didDeleteFiles", "didDelete"},
	{"workspace/willDeleteFiles", "willDelete"},
}

// Whether the server registered a method in any way, also one without options that this client knows.
capabilities_registry_has :: proc(r: ^Capabilities_Registry, method: string) -> bool {
	for registration in r.registrations do if registration.method == known_method(method) do return true
	return false
}

// The options of all registrations of a capability. The array comes from `allocator`; the options are borrowed until the
// registration ends.
capabilities_registry_get_options :: proc(r: ^Capabilities_Registry, capability: Capability($T), allocator := context.temp_allocator) -> []^T {
	out := make([dynamic]^T, allocator)
	for registration in r.registrations do if registration.options != nil && registration.method == capability.method {
		append(&out, cast(^T)registration.options)
	}
	return out[:]
}

// The options of the first registration that applies to a document; nil if the server does not offer the feature for it.
capabilities_registry_get_options_for_document :: proc(r: ^Capabilities_Registry, capability: Capability($T), language_id: string, uri: base.Uri) -> ^T where intrinsics.type_has_field(T, "document_selector") {
	for registration in r.registrations do if registration.options != nil && registration.method == capability.method {
		options := cast(^T)registration.options
		if matches_document_selector(options.document_selector, language_id, uri) do return options
	}
	return nil
}

// Upstream's matchesDocumentSelector only looks at the language; this also checks the scheme and the pattern. No selector, or an
// empty one, matches everything. Filters for notebook cells never match, because there are no notebooks.
matches_document_selector :: proc(selector: Maybe([]Document_Filter), language_id: string, uri: base.Uri) -> bool {
	filters := selector.? or_else nil
	if len(filters) == 0 do return true
	for filter in filters {
		f := filter.(Text_Document_Filter) or_continue
		if language, ok := f.language.?; ok && language != "" && language != "*" && language != language_id do continue
		if scheme, ok := f.scheme.?; ok && scheme != "" && scheme != "*" && scheme != uri.scheme do continue
		if pattern, ok := f.pattern.?; ok && pattern != "" {
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			if !base.glob_match(pattern, base.uri_fs_path(uri, context.temp_allocator)) do continue
		}
		return true
	}
	return false
}
