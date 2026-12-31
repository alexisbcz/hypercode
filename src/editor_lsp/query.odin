// Written for Hypercode: upstream (monaco-editor/monaco-lsp-client, MIT) uses async functions
// One request of a provider: sends it, keeps everything alive that the answer needs, and converts the answer.
package editor_lsp

import "base:runtime"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"
import "hc:platform"

// Larger files are not read to convert a position.
@(private = "file")
MAX_POSITION_FILE_SIZE :: 20 * 1024 * 1024

// The text of a document that is not open, for converting positions.
@(private = "file")
Closed_Text :: struct {
	key:    string,
	uri:    base.Uri,
	buffer: ^ec.Piece_Tree_Text_Buffer, // nil: could not be read
	read:   bool,
}

// Lives as long as the request or its result, whichever is longer.
@(private)
Query :: struct {
	registration: ^Registration,
	client:       ^lsp.Client, // only while registration.features is set
	arena:        runtime.Arena,
	allocator:    runtime.Allocator, // of `arena`: results and what the conversion needs to remember
	uri:          string, // of the document that the request is about, as the server knows it
	resource:     base.Uri, // the same; the zero value without a document
	version:      int, // of the document when the request was made
	token:        base.Cancellation_Token,
	encoding:     lsp.Position_Encoding,
	state:        rawptr, // of the feature, in `arena`
	texts:        [dynamic]^Closed_Text,
	source:       ^base.Promise_Header, // the answer of the server
	origin:       ^Query, // for resolving: the query whose item it is
	holder:       ^base.Promise(^Query), // sits in the sources of the result
}

// nil if the server cannot be asked about the model: then the provider has nothing to say. Give it to query_send, or to
// query_drop.
@(private)
query_begin :: proc(data: rawptr, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^Query {
	r := cast(^Registration)data
	if r.features == nil do return nil
	document := find_document(r.features.client, model)
	if document == nil do return nil
	return query_create(r, document, token)
}

// For the item of an answer: about the document of that answer, if it is still open.
@(private)
query_begin_resolve :: proc(origin: ^Query, token: base.Cancellation_Token) -> ^Query {
	r := origin.registration
	if r.features == nil || !r.resolves || r.features.client.state != .Running do return nil
	document := lsp.text_document_synchronizer_find(r.features.client.synchronizer, origin.uri) if origin.uri != "" else nil
	q := query_create(r, document, token)
	q.origin = origin
	base.promise_retain(origin.holder)
	return q
}

// For requests about the workspace; `document` can be nil.
@(private)
query_create :: proc(r: ^Registration, document: ^lsp.Document, token: base.Cancellation_Token) -> ^Query {
	q := new(Query, heap())
	q.registration = registration_retain(r)
	q.client = r.features.client
	q.arena.backing_allocator = heap()
	q.allocator = runtime.arena_allocator(&q.arena)
	q.encoding = q.client.synchronizer.encoding
	q.token = base.cancellation_token_retain(token)
	q.texts.allocator = heap()
	if document != nil {
		q.uri = clone_string(document.uri, q.allocator)
		q.resource = base.uri_clone(document.source.uri, q.allocator)
		q.version = document.source.get_version_id(document.source.data)
	}
	q.holder = base.promise_create(^Query, query_destroy)
	base.promise_resolve(q.holder, q)
	return q
}

@(private = "file")
clone_string :: proc(s: string, allocator: runtime.Allocator) -> string {
	bytes := make([]byte, len(s), allocator)
	copy(bytes, s)
	return string(bytes)
}

@(private = "file")
query_destroy :: proc(q: ^Query) {
	for t in q.texts {
		if t.buffer != nil do ec.piece_tree_text_buffer_destroy(t.buffer)
		delete(t.key, heap())
		base.uri_destroy(t.uri, heap())
		free(t, heap())
	}
	delete(q.texts)
	base.promise_release(q.source)
	if q.origin != nil do base.promise_release(q.origin.holder)
	base.cancellation_token_release(q.token)
	registration_release(q.registration)
	runtime.arena_destroy(&q.arena)
	free(q, heap())
}

@(private)
query_drop :: proc(q: ^Query) {
	base.promise_release(q.holder)
}

@(private)
query_features :: proc(q: ^Query) -> ^Features {
	return q.registration.features
}

// The document of the request; nil if it was closed since.
@(private)
query_document :: proc(q: ^Query) -> ^lsp.Document {
	f := q.registration.features
	if f == nil || q.uri == "" do return nil
	document := lsp.text_document_synchronizer_find(f.client.synchronizer, q.uri)
	return document if document != nil && document.is_open else nil
}

@(private)
query_model :: proc(q: ^Query) -> ^ec.Text_Model {
	return document_model(query_document(q))
}

@(private)
Query_Error_Policy :: enum u8 {
	// "Content modified" gives an empty result, as in vscode-languageclient: something newer asks anyway.
	Empty_If_Modified,
	// ... gives a cancellation, for features that keep what they show then.
	Cancel_If_Modified,
}

// Sends the request; takes over the query. `convert` runs once the answer is there: its result may borrow from the answer and from
// q.allocator. When it asks for a range in a document whose text is needed but not loaded, it runs again with the text. It
// does not run for an answer that nobody waits for any more. The promise has a zero T for "nothing".
@(private)
query_send :: proc(
	q: ^Query,
	type: lsp.Request_Type($P, $R),
	params: P,
	$T: typeid,
	convert: proc(q: ^Query, answer: R) -> T,
	policy := Query_Error_Policy.Empty_If_Modified,
	retry := false,
) -> ^base.Promise(T) {
	options := lsp.Request_Options{token = q.token}
	source := lsp.client_request_retrying(q.client, type, params, options) if retry else lsp.client_request(q.client, type, params, options)
	return query_convert(q, source, T, convert, policy)
}

@(private = "file")
Sent :: struct($R, $T: typeid) {
	q:       ^Query, // holds a reference of its holder
	source:  ^base.Promise(R), // the same as q.source
	out:     ^base.Promise(T),
	convert: proc(q: ^Query, answer: R) -> T,
	policy:  Query_Error_Policy,
}

// The second half of query_send. Takes over both the query and the promise.
@(private)
query_convert :: proc(q: ^Query, source: ^base.Promise($R), $T: typeid, convert: proc(q: ^Query, answer: R) -> T, policy: Query_Error_Policy) -> ^base.Promise(T) {
	finish :: proc(s: ^Sent(R, T)) {
		s.out.cancel = nil
		query_drop(s.q)
		base.promise_release(s.out)
		free(s, heap())
	}
	run :: proc(s: ^Sent(R, T)) {
		if s.q.registration.features == nil { // the server or the capability is gone
			base.promise_resolve(s.out, T{})
			finish(s)
			return
		}
		value := s.convert(s.q, s.source.value)
		if loading := load_texts(s.q); loading != nil {
			_ = base.promise_then(loading, s, proc(data: rawptr, _: struct{}, _: base.Error) {
				run(cast(^Sent(R, T))data)
			}, proc(data: rawptr) {finish(cast(^Sent(R, T))data)})
			base.promise_release(loading)
			return
		}
		append(&s.out.sources, cast(^base.Promise_Header)base.promise_retain(s.q.holder))
		base.promise_resolve(s.out, value)
		finish(s)
	}

	s := new(Sent(R, T), heap())
	s^ = {q, source, base.promise_create(T), convert, policy}
	q.source = source
	s.out.cancel_data = source
	s.out.cancel = proc(data: rawptr) {base.promise_cancel(cast(^base.Promise(R))data)}
	out := base.promise_retain(s.out)
	_ = base.promise_then(source, s, proc(data: rawptr, _: R, err: base.Error) {
		self := cast(^Sent(R, T))data
		switch {
		case err == nil:
			run(self)
			return
		case base.cancellation_token_is_cancellation_requested(self.q.token) || base.is_cancellation_error(err):
			base.promise_reject(self.out, base.cancellation_error())
		case lsp.is_content_modified(err) || lsp.error_code(err) == int(lsp.Lsp_Error_Codes.Server_Cancelled):
			if self.policy == .Cancel_If_Modified do base.promise_reject(self.out, base.cancellation_error())
			else do base.promise_resolve(self.out, T{})
		case lsp.error_code(err) == NOT_RUNNING:
			base.promise_resolve(self.out, T{})
		case:
			base.promise_reject(self.out, err)
		}
		finish(self)
	}, proc(data: rawptr) {finish(cast(^Sent(R, T))data)})
	return out
}

@(private)
NOT_RUNNING :: -32002

// ---------------------------------------------------------------------------------------------------------------------
// Positions

// In the document of the request.
@(private)
query_range :: proc(q: ^Query, range: lsp.Range) -> ec.Range {
	if document := query_document(q); document != nil do return range_from_text(lsp.document_translate_back_range(document, range))
	return raw_range(range)
}

@(private)
query_position :: proc(q: ^Query, position: lsp.Position) -> ec.Position {
	if document := query_document(q); document != nil do return position_from_text(lsp.document_translate_back(document, position))
	return {position.line + 1, position.character + 1}
}

@(private)
raw_range :: proc(range: lsp.Range) -> ec.Range {
	return {range.start.line + 1, range.start.character + 1, range.end.line + 1, range.end.character + 1}
}

// In any document. `uri` is owned by the query or outlives it.
@(private)
query_range_in :: proc(q: ^Query, uri: base.Uri, range: lsp.Range) -> ec.Range {
	if q.encoding == .Utf16 do return raw_range(range)
	if f := query_features(q); f != nil {
		if model := ec.model_service_get_model(f.models, uri); model != nil {
			return range_from_text(lsp.text_range_from_lsp(text_source_of_model(model), range, q.encoding))
		}
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	key := uri_key(uri, context.temp_allocator)
	for t in q.texts do if t.key == key {
		if t.buffer == nil do return raw_range(range)
		source := lsp.Text_Source {
			data = t.buffer,
			get_line_count = proc(data: rawptr) -> int {return ec.piece_tree_text_buffer_get_line_count(cast(^ec.Piece_Tree_Text_Buffer)data)},
			get_line_content = proc(data: rawptr, line_number: int, _: runtime.Allocator) -> string16 {
				return ec.piece_tree_text_buffer_get_line_content(cast(^ec.Piece_Tree_Text_Buffer)data, line_number)
			},
		}
		return range_from_text(lsp.text_range_from_lsp(source, range, q.encoding))
	}
	t := new(Closed_Text, heap())
	t.key = clone_string(key, heap())
	t.uri = base.uri_clone(uri, heap())
	append(&q.texts, t)
	return raw_range(range)
}

@(private = "file")
Text_Loading :: struct {
	pending: int,
	out:     ^base.Promise(struct{}),
}

@(private = "file")
Text_Loading_Item :: struct {
	loading: ^Text_Loading,
	text:    ^Closed_Text,
}

@(private = "file")
text_loading_done :: proc(item: ^Text_Loading_Item) {
	l := item.loading
	free(item, heap())
	l.pending -= 1
	if l.pending > 0 do return
	base.promise_resolve(l.out, struct{}{})
	base.promise_release(l.out)
	free(l, heap())
}

// nil when nothing is missing. The query must live until the promise settles.
@(private = "file")
load_texts :: proc(q: ^Query) -> ^base.Promise(struct{}) {
	f := query_features(q)
	loading: ^Text_Loading
	for t in q.texts {
		if t.read do continue
		t.read = true
		if f == nil || !platform.file_service_has_provider(f.services.files, t.uri) do continue
		if loading == nil {
			loading = new(Text_Loading, heap())
			loading.out = base.promise_create(struct{})
		}
		loading.pending += 1
		item := new_clone(Text_Loading_Item{loading, t}, heap())
		reading := platform.file_service_read_file(f.services.files, t.uri, {size_limit = MAX_POSITION_FILE_SIZE}, q.token)
		_ = base.promise_then(reading, item, proc(data: rawptr, content: platform.File_Content, err: base.Error) {
			self := cast(^Text_Loading_Item)data
			if err == nil {
				context.allocator = heap()
				decoder: ec.Text_File_Decoder
				ec.text_file_decoder_init(&decoder, allocator = heap())
				ec.text_file_decoder_write(&decoder, content.value)
				factory := ec.text_file_decoder_finish(&decoder)
				self.text.buffer = ec.piece_tree_text_buffer_factory_create_buffer(&factory, .LF)
			}
			text_loading_done(self)
		}, proc(data: rawptr) {text_loading_done(cast(^Text_Loading_Item)data)})
		base.promise_release(reading)
	}
	return base.promise_retain(loading.out) if loading != nil else nil
}
