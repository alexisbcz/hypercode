// Ported from monaco-editor/monaco-lsp-client/src/adapters/TextDocumentSynchronizer.ts (MIT)
// Keeps the server informed about the documents of the editor. Main thread only.
package lsp

import "base:runtime"
import "core:strings"
import "hc:base"

// A line as the server knows it, for positions in UTF-8 or UTF-32: a change event comes after the change, when the old text
// that its columns refer to is gone. ASCII lines need no copy, because their columns are the same in every encoding.
@(private = "file")
Shadow_Line :: struct {
	text:     string16, // owned; "" for ASCII lines
	is_dirty: bool,
}

// ManagedModel of upstream.
Document :: struct {
	synchronizer:  ^Text_Document_Synchronizer,
	source:        Text_Source,
	uri:           string, // as sent to the server; owned
	key:           string, // owned
	language_id:   string, // of the protocol; owned
	is_open:       bool, // on the server
	version:       int, // last version the server got
	shadow:        [dynamic]Shadow_Line, // only for an open document with another encoding than UTF-16
	subscriptions: base.Disposable_Store,
}

Text_Document_Synchronizer :: struct {
	allocator:       runtime.Allocator,
	connection:      ^Connection,
	capabilities:    ^Capabilities_Registry,
	language_ids:    []string, // of the editor; borrowed. Empty = all documents
	encoding:        Position_Encoding,
	is_started:      bool, // the server is initialised
	documents:       [dynamic]^Document,
	by_uri:          map[string]^Document, // the keys belong to the documents
	subscriptions:   base.Disposable_Store,

	// The document is open on the server; fired after the notification was sent.
	on_did_open:     base.Emitter(^Document),
	on_did_change:   base.Emitter(^Document),
	// The document is not open any more: closed, disposed, or the server is gone.
	on_did_close:    base.Emitter(^Document),
}

// Owned by the caller; destroy it before the registry and the connection.
text_document_synchronizer_create :: proc(connection: ^Connection, capabilities: ^Capabilities_Registry, language_ids: []string, allocator := context.allocator) -> ^Text_Document_Synchronizer {
	s := new(Text_Document_Synchronizer, allocator)
	s.allocator = allocator
	s.connection = connection
	s.capabilities = capabilities
	s.language_ids = language_ids
	s.documents.allocator = allocator
	s.by_uri.allocator = allocator
	base.store_add(&s.subscriptions, base.subscribe(&capabilities.on_did_change, s, proc(data: rawptr, _: struct {}) {
		open_missing(cast(^Text_Document_Synchronizer)data)
	}))
	return s
}

// Does not tell the server anything.
text_document_synchronizer_destroy :: proc(s: ^Text_Document_Synchronizer) {
	if s == nil do return
	text_document_synchronizer_stop(s)
	base.store_destroy(&s.subscriptions)
	for len(s.documents) > 0 do document_destroy(pop(&s.documents))
	delete(s.documents)
	delete(s.by_uri)
	base.emitter_destroy(&s.on_did_open)
	base.emitter_destroy(&s.on_did_change)
	base.emitter_destroy(&s.on_did_close)
	free(s, s.allocator)
}

// Call it before the capabilities of the server are set: documents open as soon as the server registers for them.
text_document_synchronizer_start :: proc(s: ^Text_Document_Synchronizer, encoding: Position_Encoding) {
	s.encoding = encoding
	s.is_started = true
}

// The server is gone. The documents stay known and open again with the next server.
text_document_synchronizer_stop :: proc(s: ^Text_Document_Synchronizer) {
	s.is_started = false
	for i := 0; i < len(s.documents); i += 1 do mark_closed(s.documents[i])
}

// The language ids of the protocol name the JSX variants, which the editor treats as the plain language.
@(private)
protocol_language_id :: proc(language_id: string, uri: base.Uri) -> string {
	extension :: proc(path, suffix: string) -> bool {return base.ends_with_ignore_case(path, suffix)}
	switch language_id {
	case "typescript": if extension(uri.path, ".tsx") do return "typescriptreact"
	case "javascript": if extension(uri.path, ".jsx") do return "javascriptreact"
	case "shell": return "shellscript"
	}
	return language_id
}

// Servers may encode a URI differently from what they were sent, and may change the case where the file system ignores it. The
// result is owned by the caller.
@(private)
uri_key :: proc(uri: base.Uri, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(allocator.data == context.temp_allocator.data)
	text := base.uri_to_string(uri, true, context.temp_allocator)
	when ODIN_OS == .Linux do return strings.clone(text, allocator)
	else do return base.text_to_lower_case(text, allocator)
}

// `source` is copied; see Text_Source. Adding a document whose URI is known returns the known one.
text_document_synchronizer_add :: proc(s: ^Text_Document_Synchronizer, source: Text_Source) -> ^Document {
	key := uri_key(source.uri, s.allocator)
	if known, ok := s.by_uri[key]; ok {
		delete(key, s.allocator)
		return known
	}
	d := new(Document, s.allocator)
	d.synchronizer = s
	d.source = source
	d.key = key
	d.uri = base.uri_to_string(source.uri, false, s.allocator)
	d.language_id = strings.clone(protocol_language_id(source.get_language_id(source.data), source.uri), s.allocator)
	d.shadow.allocator = s.allocator
	append(&s.documents, d)
	s.by_uri[key] = d

	base.store_add(&d.subscriptions, base.event_subscribe(source.on_did_change_content, d, on_did_change_content))
	base.store_add(&d.subscriptions, base.event_subscribe(source.on_did_change_language, d, proc(data: rawptr, _: struct {}) {
		// The protocol has no other way to change the language of a document.
		self := cast(^Document)data
		close(self)
		delete(self.language_id, self.synchronizer.allocator)
		self.language_id = strings.clone(protocol_language_id(self.source.get_language_id(self.source.data), self.source.uri), self.synchronizer.allocator)
		if should_be_open(self) do open(self)
	}))
	base.store_add(&d.subscriptions, base.event_subscribe(source.on_will_dispose, d, proc(data: rawptr, _: struct {}) {
		self := cast(^Document)data
		text_document_synchronizer_remove(self.synchronizer, self)
	}))
	if should_be_open(d) do open(d)
	return d
}

// Closes and forgets the document.
text_document_synchronizer_remove :: proc(s: ^Text_Document_Synchronizer, document: ^Document) {
	for other, i in s.documents do if other == document {
		close(document)
		ordered_remove(&s.documents, i)
		document_destroy(document)
		return
	}
}

// nil if the document is unknown. `uri` is in the form of the protocol.
text_document_synchronizer_find :: proc(s: ^Text_Document_Synchronizer, uri: string) -> ^Document {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	parsed, ok := base.uri_parse(uri, false, context.temp_allocator)
	if !ok do return nil
	return s.by_uri[uri_key(parsed, context.temp_allocator)]
}

@(private = "file")
document_destroy :: proc(d: ^Document) {
	allocator := d.synchronizer.allocator
	base.store_destroy(&d.subscriptions)
	delete_key(&d.synchronizer.by_uri, d.key)
	shadow_clear(d)
	delete(d.shadow)
	delete(d.uri, allocator)
	delete(d.key, allocator)
	delete(d.language_id, allocator)
	free(d, allocator)
}

@(private = "file")
open_missing :: proc(s: ^Text_Document_Synchronizer) {
	for i := 0; i < len(s.documents); i += 1 do if !s.documents[i].is_open && should_be_open(s.documents[i]) do open(s.documents[i])
}

@(private = "file")
sync_kind :: proc(d: ^Document) -> Text_Document_Sync_Kind {
	options := capabilities_registry_get_options_for_document(d.synchronizer.capabilities, CAPABILITY_TEXT_DOCUMENT_DID_CHANGE, d.language_id, d.source.uri)
	return options.sync_kind if options != nil else .None
}

@(private = "file")
should_be_open :: proc(d: ^Document) -> bool {
	s := d.synchronizer
	if !s.is_started do return false
	if len(s.language_ids) > 0 {
		language, handled := d.source.get_language_id(d.source.data), false
		for id in s.language_ids do handled ||= id == language || id == d.language_id
		if !handled do return false
	}
	return capabilities_registry_get_options_for_document(s.capabilities, CAPABILITY_TEXT_DOCUMENT_DID_OPEN, d.language_id, d.source.uri) != nil || sync_kind(d) != .None
}

@(private = "file")
open :: proc(d: ^Document) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	d.is_open = true
	d.version = d.source.get_version_id(d.source.data)
	connection_notify(d.synchronizer.connection, TEXT_DOCUMENT_DID_OPEN, Did_Open_Text_Document_Params{
		text_document = {
			uri = d.uri,
			language_id = d.language_id,
			version = d.version,
			text = base.utf16_to_string(d.source.get_value(d.source.data, allocator), allocator),
		},
	})
	shadow_rebuild(d)
	base.fire(&d.synchronizer.on_did_open, d)
}

@(private = "file")
close :: proc(d: ^Document) {
	if !d.is_open do return
	connection_notify(d.synchronizer.connection, TEXT_DOCUMENT_DID_CLOSE, Did_Close_Text_Document_Params{{d.uri}})
	mark_closed(d)
}

@(private = "file")
mark_closed :: proc(d: ^Document) {
	if !d.is_open do return
	d.is_open = false
	shadow_clear(d)
	base.fire(&d.synchronizer.on_did_close, d)
}

@(private = "file")
on_did_change_content :: proc(data: rawptr, event: Text_Change_Event) {
	d := cast(^Document)data
	s := d.synchronizer
	if !d.is_open || event.version_id <= d.version do return // sent with the full text below
	kind := sync_kind(d)
	if kind == .None {
		d.version = event.version_id
		base.fire(&s.on_did_change, d)
		return
	}

	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	changes: []Text_Document_Content_Change_Event
	current := d.source.get_version_id(d.source.data)
	d.version = event.version_id
	if kind == .Full || s.encoding != .Utf16 && current != event.version_id {
		// The second case: another listener has already changed the text again, so the columns cannot be converted.
		changes = make([]Text_Document_Content_Change_Event, 1, allocator)
		changes[0] = Text_Document_Content_Full_Change{base.utf16_to_string(d.source.get_value(d.source.data, allocator), allocator)}
		d.version = current
		shadow_rebuild(d)
	} else {
		changes = make([]Text_Document_Content_Change_Event, len(event.changes), allocator)
		for change, i in event.changes {
			r := change.range
			changes[i] = Text_Document_Content_Partial_Change {
				range = {shadow_position(d, r.start_line_number, r.start_column), shadow_position(d, r.end_line_number, r.end_column)},
				range_length = change.range_length if s.encoding == .Utf16 else nil, // deprecated, and its unit is the encoding's
				text = base.utf16_to_string(change.text, allocator),
			}
		}
		shadow_update(d, event.changes)
	}
	connection_notify(s.connection, TEXT_DOCUMENT_DID_CHANGE, Did_Change_Text_Document_Params{text_document = {uri = d.uri, version = d.version}, content_changes = changes})
	base.fire(&s.on_did_change, d)
}

// ---------------------------------------------------------------------------------------------------------------------
// Shadow lines

@(private = "file")
shadow_clear :: proc(d: ^Document) {
	for line in d.shadow do base.text_delete_utf16(line.text, d.synchronizer.allocator)
	clear(&d.shadow)
}

@(private = "file")
shadow_rebuild :: proc(d: ^Document) {
	shadow_clear(d)
	if d.synchronizer.encoding == .Utf16 do return
	count := d.source.get_line_count(d.source.data)
	resize(&d.shadow, count)
	for &line in d.shadow do line.is_dirty = true
	shadow_read(d)
}

@(private = "file")
shadow_read :: proc(d: ^Document) {
	for &line, i in d.shadow do if line.is_dirty {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		line.is_dirty = false
		text := source_line(d.source, i + 1, context.temp_allocator)
		is_ascii := true
		for unit in base.text_units(text) do if unit >= 0x80 {
			is_ascii = false
			break
		}
		if !is_ascii do line.text = base.text_clone(text, d.synchronizer.allocator)
	}
}

@(private = "file")
shadow_position :: proc(d: ^Document, line_number, column: int) -> Position {
	position := Position{line_number - 1, column - 1}
	if position.line < 0 || position.line >= len(d.shadow) do return position
	if text := d.shadow[position.line].text; len(text) > 0 {
		position.character = utf16_offset_to_character(text, position.character, d.synchronizer.encoding)
	}
	return position
}

@(private = "file")
shadow_update :: proc(d: ^Document, changes: []Text_Change) {
	if d.synchronizer.encoding == .Utf16 do return
	for change in changes {
		first := clamp(change.range.start_line_number - 1, 0, len(d.shadow))
		last := clamp(change.range.end_line_number, first, len(d.shadow)) // exclusive
		added := 1
		for i in 0 ..< len(change.text) {
			unit := change.text[i]
			if unit == '\n' || unit == '\r' && (i + 1 == len(change.text) || change.text[i + 1] != '\n') do added += 1
		}
		for line in d.shadow[first:last] do base.text_delete_utf16(line.text, d.synchronizer.allocator)
		tail := len(d.shadow) - last
		if added > last - first {
			resize(&d.shadow, first + added + tail)
			copy(d.shadow[first + added:], d.shadow[last:last + tail])
		} else {
			copy(d.shadow[first + added:], d.shadow[last:])
			resize(&d.shadow, first + added + tail)
		}
		for &line in d.shadow[first:][:added] do line = {is_dirty = true}
	}
	if len(d.shadow) == d.source.get_line_count(d.source.data) do shadow_read(d)
	else do shadow_rebuild(d)
}

// ---------------------------------------------------------------------------------------------------------------------
// Saving

// Call it before the document is written to disk.
document_will_save :: proc(d: ^Document, reason: Text_Document_Save_Reason) {
	s := d.synchronizer
	if !d.is_open || capabilities_registry_get_options_for_document(s.capabilities, CAPABILITY_TEXT_DOCUMENT_WILL_SAVE, d.language_id, d.source.uri) == nil do return
	connection_notify(s.connection, TEXT_DOCUMENT_WILL_SAVE, Will_Save_Text_Document_Params{{d.uri}, reason})
}

// Edits that the server wants to have applied before the document is saved. nil if the server has no interest; otherwise like
// connection_request. Give it a short timeout: the user is waiting.
document_will_save_wait_until :: proc(d: ^Document, reason: Text_Document_Save_Reason, options := Request_Options{}) -> ^base.Promise(Maybe([]Text_Edit)) {
	s := d.synchronizer
	if !d.is_open || capabilities_registry_get_options_for_document(s.capabilities, CAPABILITY_TEXT_DOCUMENT_WILL_SAVE_WAIT_UNTIL, d.language_id, d.source.uri) == nil do return nil
	return connection_request(s.connection, TEXT_DOCUMENT_WILL_SAVE_WAIT_UNTIL, Will_Save_Text_Document_Params{{d.uri}, reason}, options)
}

document_did_save :: proc(d: ^Document) {
	s := d.synchronizer
	if !d.is_open do return
	registration := capabilities_registry_get_options_for_document(s.capabilities, CAPABILITY_TEXT_DOCUMENT_DID_SAVE, d.language_id, d.source.uri)
	if registration == nil do return
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	params := Did_Save_Text_Document_Params{text_document = {d.uri}}
	if registration.include_text.? or_else false do params.text = base.utf16_to_string(d.source.get_value(d.source.data, allocator), allocator)
	connection_notify(s.connection, TEXT_DOCUMENT_DID_SAVE, params)
}

// ---------------------------------------------------------------------------------------------------------------------
// ITextModelBridge

document_translate :: proc(d: ^Document, position: Text_Position) -> (text_document: Text_Document_Identifier, result: Position) {
	return {d.uri}, text_position_to_lsp(d.source, position, d.synchronizer.encoding)
}

document_translate_range :: proc(d: ^Document, range: Text_Range) -> Range {
	return text_range_to_lsp(d.source, range, d.synchronizer.encoding)
}

document_translate_back :: proc(d: ^Document, position: Position) -> Text_Position {
	return text_position_from_lsp(d.source, position, d.synchronizer.encoding)
}

document_translate_back_range :: proc(d: ^Document, range: Range) -> Text_Range {
	return text_range_from_lsp(d.source, range, d.synchronizer.encoding)
}

// For any URI. When the document is unknown, `document` is nil, and the columns are only right in UTF-16: load the text and use
// text_range_from_lsp for other encodings. (Upstream throws for an unknown document.)
text_document_synchronizer_translate_back_range :: proc(s: ^Text_Document_Synchronizer, text_document: Text_Document_Identifier, range: Range) -> (document: ^Document, result: Text_Range) {
	document = text_document_synchronizer_find(s, text_document.uri)
	if document != nil do return document, document_translate_back_range(document, range)
	return nil, {range.start.line + 1, range.start.character + 1, range.end.line + 1, range.end.character + 1}
}
