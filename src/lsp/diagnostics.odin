// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspDiagnosticsFeature.ts (MIT)
// Diagnostics that the server pushes, and the ones it wants to be asked for. Main thread only.
package lsp

import "base:runtime"
import "core:strings"
import "hc:base"

// Replaces the diagnostics that the event before with the same `uri`, `is_pull` and `identifier` announced. Borrowed for the
// duration of the call.
Diagnostics_Event :: struct {
	uri:         string,
	version:     Maybe(int), // of the document, if the server tells it
	is_pull:     bool,
	identifier:  string, // of the pull registration, "" = none
	diagnostics: []Diagnostic, // empty = remove
}

@(private = "file")
UPDATE_DELAY_MS :: 500
// Documents that may depend on a changed one can wait longer.
@(private = "file")
DEPENDENT_UPDATE_DELAY_MS :: 2000

// What was announced and must be taken back when the server is gone.
@(private = "file")
Announced :: struct {
	uri, identifier: string, // owned
	is_pull:         bool,
}

// ModelDiagnosticProvider: pulls the diagnostics of one document for one registration.
@(private = "file")
Pull_Provider :: struct {
	diagnostics:        ^Diagnostics,
	document:           ^Document,
	registration:       ^Diagnostic_Registration_Options, // valid until the provider is destroyed
	previous_result_id: Maybe(string), // owned
	timer:              base.Timer,
	request:            int, // 0 = none is running
}

@(private = "file")
Pull_Registration :: struct {
	diagnostics: ^Diagnostics,
	options:     ^Diagnostic_Registration_Options,
}

Diagnostics :: struct {
	allocator:                 runtime.Allocator,
	synchronizer:              ^Text_Document_Synchronizer,
	registrations:             [dynamic]^Pull_Registration,
	providers:                 [dynamic]^Pull_Provider,
	announced:                 [dynamic]Announced,
	subscriptions:             base.Disposable_Store,
	on_did_change_diagnostics: base.Emitter(Diagnostics_Event),
}

// Owned by the caller; destroy it before the synchronizer.
diagnostics_create :: proc(synchronizer: ^Text_Document_Synchronizer, allocator := context.allocator) -> ^Diagnostics {
	d := new(Diagnostics, allocator)
	d.allocator = allocator
	d.synchronizer = synchronizer
	d.registrations.allocator = allocator
	d.providers.allocator = allocator
	d.announced.allocator = allocator

	base.store_add(&d.subscriptions, connection_on_notification(synchronizer.connection, TEXT_DOCUMENT_PUBLISH_DIAGNOSTICS, d, proc(data: rawptr, params: ^Publish_Diagnostics_Params) {
		announce(cast(^Diagnostics)data, {uri = params.uri, version = params.version, diagnostics = params.diagnostics})
	}))
	base.store_add(&d.subscriptions, capabilities_registry_register_handler(synchronizer.capabilities, CAPABILITY_TEXT_DOCUMENT_DIAGNOSTIC, true, d, proc(data: rawptr, options: ^Diagnostic_Registration_Options) -> base.Disposable {
		self := cast(^Diagnostics)data
		registration := new(Pull_Registration, self.allocator)
		registration^ = {self, options}
		append(&self.registrations, registration)
		for document in self.synchronizer.documents do if document.is_open do add_provider(self, document, options)
		return base.to_disposable(registration, proc(data: rawptr) {
			ended := cast(^Pull_Registration)data
			owner := ended.diagnostics
			for i := len(owner.providers) - 1; i >= 0; i -= 1 do if owner.providers[i].registration == ended.options do remove_provider(owner, i)
			for other, i in owner.registrations do if other == ended {
				ordered_remove(&owner.registrations, i)
				break
			}
			free(ended, owner.allocator)
		})
	}))
	base.store_add(&d.subscriptions, base.subscribe(&synchronizer.on_did_open, d, proc(data: rawptr, document: ^Document) {
		self := cast(^Diagnostics)data
		for registration in self.registrations do add_provider(self, document, registration.options)
	}))
	base.store_add(&d.subscriptions, base.subscribe(&synchronizer.on_did_change, d, proc(data: rawptr, document: ^Document) {
		self := cast(^Diagnostics)data
		for p in self.providers {
			if p.document == document do schedule(p, UPDATE_DELAY_MS)
			else if p.registration.inter_file_dependencies && p.timer == 0 do schedule(p, DEPENDENT_UPDATE_DELAY_MS)
		}
	}))
	base.store_add(&d.subscriptions, base.subscribe(&synchronizer.on_did_close, d, proc(data: rawptr, document: ^Document) {
		self := cast(^Diagnostics)data
		for i := len(self.providers) - 1; i >= 0; i -= 1 do if self.providers[i].document == document do remove_provider(self, i)
	}))
	return d
}

diagnostics_destroy :: proc(d: ^Diagnostics) {
	if d == nil do return
	base.store_destroy(&d.subscriptions) // also ends the registrations
	for len(d.providers) > 0 do remove_provider(d, len(d.providers) - 1)
	for a in d.announced do announced_destroy(d, a)
	delete(d.announced)
	delete(d.providers)
	delete(d.registrations)
	base.emitter_destroy(&d.on_did_change_diagnostics)
	free(d, d.allocator)
}

// The server is gone: takes all its diagnostics back.
diagnostics_reset :: proc(d: ^Diagnostics) {
	for len(d.announced) > 0 {
		a := pop(&d.announced)
		base.fire(&d.on_did_change_diagnostics, Diagnostics_Event{uri = a.uri, is_pull = a.is_pull, identifier = a.identifier})
		announced_destroy(d, a)
	}
}

// workspace/diagnostic/refresh: asks again for all documents.
diagnostics_refresh :: proc(d: ^Diagnostics) {
	for p in d.providers do schedule(p, UPDATE_DELAY_MS)
}

@(private = "file")
announced_destroy :: proc(d: ^Diagnostics, a: Announced) {
	delete(a.uri, d.allocator)
	delete(a.identifier, d.allocator)
}

@(private = "file")
announce :: proc(d: ^Diagnostics, event: Diagnostics_Event) {
	at := -1
	for a, i in d.announced do if a.uri == event.uri && a.is_pull == event.is_pull && a.identifier == event.identifier do at = i
	if at < 0 && len(event.diagnostics) > 0 {
		append(&d.announced, Announced{strings.clone(event.uri, d.allocator), strings.clone(event.identifier, d.allocator), event.is_pull})
	} else if at >= 0 && len(event.diagnostics) == 0 {
		announced_destroy(d, d.announced[at])
		unordered_remove(&d.announced, at)
	}
	base.fire(&d.on_did_change_diagnostics, event)
}

@(private = "file")
add_provider :: proc(d: ^Diagnostics, document: ^Document, options: ^Diagnostic_Registration_Options) {
	if !matches_document_selector(options.document_selector, document.language_id, document.source.uri) do return
	for p in d.providers do if p.document == document && p.registration == options do return
	p := new(Pull_Provider, d.allocator)
	p^ = {diagnostics = d, document = document, registration = options}
	append(&d.providers, p)
	schedule(p, UPDATE_DELAY_MS)
}

@(private = "file")
remove_provider :: proc(d: ^Diagnostics, index: int) {
	p := d.providers[index]
	ordered_remove(&d.providers, index)
	base.clear_timeout(p.timer)
	if p.request != 0 {
		id := p.request
		p.request = 0
		connection_cancel_request(d.synchronizer.connection, id) // calls on_report, which sees that nobody waits
	}
	if id, ok := p.previous_result_id.?; ok do delete(id, d.allocator)
	free(p, d.allocator)
}

@(private = "file")
schedule :: proc(p: ^Pull_Provider, delay_ms: f64) {
	base.clear_timeout(p.timer)
	p.timer = base.set_timeout(delay_ms, p, proc(data: rawptr) {
		provider := cast(^Pull_Provider)data
		provider.timer = 0
		request_diagnostics(provider)
	})
}

@(private = "file")
request_diagnostics :: proc(p: ^Pull_Provider) {
	c := p.diagnostics.synchronizer.connection
	if p.request != 0 { // its answer would be about an old version
		id := p.request
		p.request = 0
		connection_cancel_request(c, id)
	}
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	params := Document_Diagnostic_Params {
		text_document      = {p.document.uri},
		identifier         = p.registration.identifier,
		previous_result_id = p.previous_result_id,
	}
	p.request = connection_request_raw(c, TEXT_DOCUMENT_DIAGNOSTIC.method, TEXT_DOCUMENT_DIAGNOSTIC.params_to_js(&params, allocator), allocator, {}, p, on_report)
}

@(private = "file")
on_report :: proc(data: rawptr, result: base.Js_Value, message: ^base.Promise(^Message), err: ^Response_Error) {
	p := cast(^Pull_Provider)data
	if p.request == 0 do return // cancelled
	p.request = 0
	d := p.diagnostics
	c := d.synchronizer.connection
	if err != nil {
		if err.code == int(Lsp_Error_Codes.Server_Cancelled) {
			// Asking again is the default if the server does not say anything.
			decoder: Decoder
			cancellation := Diagnostic_Server_Cancellation_Data{retrigger_request = true}
			if o, ok := err.data.(^base.Js_Object); ok do diagnostic_server_cancellation_data_from_js(&decoder, o, &cancellation)
			if cancellation.retrigger_request && p.timer == 0 do schedule(p, UPDATE_DELAY_MS)
		} else if err.code != ERROR_CONNECTION_CLOSED && err.code != int(Lsp_Error_Codes.Content_Modified) {
			connection_report(c, err.message)
		}
		return
	}
	decoder := Decoder{allocator = message_allocator(message.value)}
	report: Document_Diagnostic_Report
	if !TEXT_DOCUMENT_DIAGNOSTIC.result_from_js(&decoder, result, &report) {
		connection_report(c, "The language server sent a malformed diagnostic report")
		return
	}

	set_result_id :: proc(p: ^Pull_Provider, id: Maybe(string)) {
		allocator := p.diagnostics.allocator
		if old, ok := p.previous_result_id.?; ok do delete(old, allocator)
		p.previous_result_id = nil
		if text, ok := id.?; ok do p.previous_result_id = strings.clone(text, allocator)
	}
	identifier := p.registration.identifier.? or_else ""
	related: Maybe([]Map_Entry(Any_Document_Diagnostic_Report))
	switch r in report {
	case Related_Full_Document_Diagnostic_Report:
		set_result_id(p, r.result_id)
		related = r.related_documents
		announce(d, {uri = p.document.uri, version = p.document.version, is_pull = true, identifier = identifier, diagnostics = r.items})
	case Related_Unchanged_Document_Diagnostic_Report:
		set_result_id(p, r.result_id) // the diagnostics are still valid
		related = r.related_documents
	}
	for entry in related.? or_else nil {
		full := entry.value.(Full_Document_Diagnostic_Report) or_continue
		announce(d, {uri = entry.key, is_pull = true, identifier = identifier, diagnostics = full.items})
	}
}
