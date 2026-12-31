// Written for Hypercode: upstream opens files through its text model resolver service (not ported)
// Files as documents for the time of an edit, for files that no editor shows.
package editor_lsp

import "base:runtime"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

// How the edits of a workspace edit reach documents. The application may put its own document management here; the default is
// Closed_Documents.
Document_Access :: struct {
	data: rawptr,
	// The promise is a reference to the document: it must stay open until the promise is released.
	open: proc(data: rawptr, resource: base.Uri) -> ^base.Promise(^ec.Resolved_Text_Editor_Model),
	// Writes an open document to its file. `resource` is one that `open` gave, or a document of an editor.
	save: proc(data: rawptr, model: ^ec.Text_Model) -> ^base.Promise(struct{}),
}

// Larger files are not opened for an edit.
@(private = "file")
MAX_DOCUMENT_SIZE :: 256 * 1024 * 1024
@(private = "file")
ATOMIC_POSTFIX :: ".hypercode-tmp"

@(private = "file")
Closed_Document :: struct {
	using resolved: ec.Resolved_Text_Editor_Model,
	owner:          ^Closed_Documents, // nil after closed_documents_destroy
	uri:            base.Uri, // owned
	refs:           int, // 1 for each promise of `open`, 1 while it is loading or saving
	is_foreign:     bool, // the model was open already and belongs to someone else
	encoding:       ec.Text_File_Encoding,
	mtime:          i64,
	etag:           string, // owned
	on_will_dispose_model: base.Disposable,
}

// Opens files that no editor shows, and writes them back as they were encoded. Documents that are open already are used as they
// are. A file that cannot be written back exactly (a binary one, or one with bytes that are no text) is refused.
//
// The files get models without a language, so that opening them starts no language server.
Closed_Documents :: struct {
	models:    ^ec.Model_Service,
	files:     ^platform.File_Service,
	documents: [dynamic]^Closed_Document,
	// Optional: saves a document that is not from here, because the application knows its encoding and state.
	save_open: Document_Access,
}

closed_documents_create :: proc(models: ^ec.Model_Service, files: ^platform.File_Service) -> ^Closed_Documents {
	c := new(Closed_Documents, heap())
	c.models = models
	c.files = files
	c.documents.allocator = heap()
	return c
}

// References that are still held stay valid.
closed_documents_destroy :: proc(c: ^Closed_Documents) {
	if c == nil do return
	for d in c.documents do d.owner = nil
	delete(c.documents)
	free(c, heap())
}

closed_documents_access :: proc(c: ^Closed_Documents) -> Document_Access {
	return {c, closed_documents_open, closed_documents_save}
}

@(private = "file")
document_release :: proc(d: ^Closed_Document) {
	d.refs -= 1
	if d.refs > 0 do return
	base.dispose(&d.on_will_dispose_model)
	if d.owner != nil {
		for other, i in d.owner.documents do if other == d {
			ordered_remove(&d.owner.documents, i)
			break
		}
		// An editor that has attached itself in the meantime keeps the model.
		if model := d.text_editor_model; model != nil && !d.is_foreign && !ec.text_model_is_attached_to_editor(model) {
			ec.model_service_destroy_model(d.owner.models, d.uri)
		}
	}
	base.emitter_destroy(&d.on_will_dispose)
	base.uri_destroy(d.uri, heap())
	delete(d.etag, heap())
	free(d, heap())
}

@(private = "file")
document_attach_model :: proc(d: ^Closed_Document, model: ^ec.Text_Model) {
	d.text_editor_model = model
	d.on_will_dispose_model = base.subscribe(&model.on_will_dispose, d, proc(data: rawptr, _: struct{}) {
		self := cast(^Closed_Document)data
		self.text_editor_model = nil
		base.fire(&self.on_will_dispose, struct{}{})
	})
}

@(private = "file")
document_reference :: proc(d: ^Closed_Document) -> ^base.Promise(^ec.Resolved_Text_Editor_Model) {
	d.refs += 1
	p := base.promise_create(^ec.Resolved_Text_Editor_Model, proc(value: ^ec.Resolved_Text_Editor_Model) {document_release(cast(^Closed_Document)value)})
	base.promise_resolve(p, &d.resolved)
	return p
}

closed_documents_open :: proc(data: rawptr, resource: base.Uri) -> ^base.Promise(^ec.Resolved_Text_Editor_Model) {
	c := cast(^Closed_Documents)data
	Result :: ^ec.Resolved_Text_Editor_Model
	context.allocator = heap()
	if model := ec.model_service_get_model(c.models, resource); model != nil {
		for d in c.documents do if d.text_editor_model == model do return document_reference(d)
		d := new(Closed_Document, heap())
		d.owner = c
		d.uri = base.uri_clone(resource, heap())
		d.is_foreign = true
		document_attach_model(d, model)
		append(&c.documents, d)
		return document_reference(d)
	}

	d := new(Closed_Document, heap())
	d.owner = c
	d.uri = base.uri_clone(resource, heap())
	d.refs = 1
	append(&c.documents, d)
	Loading :: struct {
		document: ^Closed_Document,
		out:      ^base.Promise(Result),
	}
	finish :: proc(l: ^Loading) {
		document_release(l.document)
		base.promise_release(l.out)
		free(l, heap())
	}
	refuse :: proc(l: ^Loading, reason: string) {
		text := base.uri_to_string(l.document.uri, true, context.temp_allocator)
		err := base.error_format(.Error, "%s: %s", reason, text, allocator = heap())
		base.promise_reject(l.out, err)
		base.error_destroy(err)
	}
	l := new_clone(Loading{d, base.promise_create(Result, proc(value: Result) {document_release(cast(^Closed_Document)value)})}, heap())
	out := base.promise_retain(l.out)
	reading := platform.file_service_read_file(c.files, resource, {size_limit = MAX_DOCUMENT_SIZE, atomic = true})
	_ = base.promise_then(reading, l, proc(data: rawptr, content: platform.File_Content, err: base.Error) {
		self := cast(^Loading)data
		defer finish(self)
		context.allocator = heap()
		document := self.document
		if err != nil {
			base.promise_reject(self.out, err)
			return
		}
		if document.owner == nil {
			base.promise_reject(self.out, base.cancellation_error())
			return
		}
		// Somebody may have opened it while it was read.
		model := ec.model_service_get_model(document.owner.models, document.uri)
		if model != nil {
			document.is_foreign = true
		} else {
			decoder: ec.Text_File_Decoder
			ec.text_file_decoder_init(&decoder, allocator = heap())
			ec.text_file_decoder_write(&decoder, content.value)
			factory := ec.text_file_decoder_finish(&decoder)
			if decoder.seems_binary || decoder.has_invalid_bytes {
				ec.piece_tree_text_buffer_destroy(ec.piece_tree_text_buffer_factory_create_buffer(&factory, .LF))
				refuse(self, "The file is not a text file that can be changed without loss")
				return
			}
			document.encoding = decoder.encoding
			document.mtime = content.mtime
			delete(document.etag, heap())
			document.etag = clone_text(content.etag)
			document.readonly = content.readonly
			model = ec.model_service_create_model(document.owner.models, &factory, nil, document.uri)
		}
		document_attach_model(document, model)
		document.refs += 1
		base.promise_resolve(self.out, &document.resolved)
	}, proc(data: rawptr) {finish(cast(^Loading)data)})
	base.promise_release(reading)
	return out
}

@(private)
clone_text :: proc(s: string) -> string {
	bytes := make([]byte, len(s), heap())
	copy(bytes, s)
	return string(bytes)
}

closed_documents_save :: proc(data: rawptr, model: ^ec.Text_Model) -> ^base.Promise(struct{}) {
	c := cast(^Closed_Documents)data
	context.allocator = heap()
	document: ^Closed_Document
	for d in c.documents do if d.text_editor_model == model && !d.is_foreign do document = d
	if document == nil {
		if c.save_open.save != nil do return c.save_open.save(c.save_open.data, model)
		return base.promise_rejected(struct{}, base.error_create("The document is open in an editor, which has to save it"))
	}
	snapshot := ec.text_model_create_snapshot(model, false, heap()) // the encoder writes the byte order mark
	encoder := ec.text_file_encoder_create(snapshot, document.encoding, heap())
	bytes := make([dynamic]byte, heap())
	for chunk := ec.text_file_encoder_read(encoder); chunk != nil; chunk = ec.text_file_encoder_read(encoder) do append(&bytes, ..chunk)
	ec.text_file_encoder_destroy(encoder)
	defer delete(bytes)

	options := platform.Write_File_Options{mtime = document.mtime, etag = document.etag}
	if platform.file_service_has_capability(c.files, document.uri, .File_Atomic_Write) do options.atomic_postfix = ATOMIC_POSTFIX
	writing := platform.file_service_write_file(c.files, document.uri, bytes[:], options)
	document.refs += 1
	Saving :: struct {
		document: ^Closed_Document,
		out:      ^base.Promise(struct{}),
	}
	finish :: proc(s: ^Saving) {
		document_release(s.document)
		base.promise_release(s.out)
		free(s, heap())
	}
	s := new_clone(Saving{document, base.promise_create(struct{})}, heap())
	out := base.promise_retain(s.out)
	_ = base.promise_then(writing, s, proc(data: rawptr, stat: platform.File_Stat, err: base.Error) {
		self := cast(^Saving)data
		if err != nil {
			base.promise_reject(self.out, err)
		} else {
			self.document.mtime = stat.mtime
			delete(self.document.etag, heap())
			self.document.etag = clone_text(stat.etag)
			base.promise_resolve(self.out, struct{}{})
		}
		finish(self)
	}, proc(data: rawptr) {finish(cast(^Saving)data)})
	base.promise_release(writing)
	return out
}
