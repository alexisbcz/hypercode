// Ported from vscode/src/vs/workbench/api/browser/{mainThreadDocuments,mainThreadSaveParticipant}.ts (MIT)
package wb_ext_host

import "core:fmt"
import "core:time"
import "hc:base"
import ec "hc:editor_common"
import x "hc:ext_host"
import wb "hc:workbench"

@(private, rodata)
documents_methods := [?]x.Method{{"$tryCreateDocument", try_create_document}, {"$tryOpenDocument", try_open_document}, {"$trySaveDocument", try_save_document}}

// A document that an extension opened stays for a while, also without an editor.
@(private)
Held :: struct {
	file:  ^wb.Text_File, // a reference
	since: time.Tick,
	size:  int,
}

@(private = "file")
MAX_AGE :: 3 * time.Minute
@(private = "file")
MAX_SIZE :: 80 * 1024 * 1024
@(private = "file")
MAX_COUNT :: 50
@(private = "file")
SAVE_TIME :: 1750 // milliseconds that extensions have before a file is saved

@(private = "file")
text_file :: proc(s: ^Service, m: ^ec.Text_Model) -> ^wb.Text_File {return wb.text_files_get_by_model(wb.editors_of(s.w).files, m)}

@(private)
document_is_dirty :: proc(s: ^Service, m: ^ec.Text_Model) -> bool {
	f := text_file(s, m)
	return f != nil && f.dirty
}

@(private)
document_is_readonly :: proc(s: ^Service, m: ^ec.Text_Model) -> bool {
	f := text_file(s, m)
	return f == nil || wb.text_file_is_readonly(f)
}

@(private)
document_encoding :: proc(s: ^Service, m: ^ec.Text_Model) -> string {
	f := text_file(s, m)
	return ec.TEXT_FILE_ENCODING_IDS[f.encoding if f != nil else .Utf8]
}

@(private)
document_events_connect :: proc(s: ^Service) {
	files := wb.editors_of(s.w).files
	listen(s, &files.on_did_save, proc(data: rawptr, e: wb.Text_File_Save_Event) {
		s := (^Service)(data)
		if e.file.model in s.documents.list do notify(s, .Ext_Documents, "$acceptModelSaved", x.js_uri(e.file.resource))
	})
	listen(s, &files.on_did_change_dirty, proc(data: rawptr, f: ^wb.Text_File) {
		s := (^Service)(data)
		if f.model in s.documents.list do notify(s, .Ext_Documents, "$acceptDirtyStateChanged", x.js_uri(f.resource), f.dirty)
	})
	listen(s, &files.on_did_change_state, proc(data: rawptr, f: ^wb.Text_File) {
		s := (^Service)(data)
		doc, known := s.documents.list[f.model]
		if !known do return
		if readonly := wb.text_file_is_readonly(f); readonly != doc.readonly {
			doc.readonly = readonly
			notify(s, .Ext_Documents, "$acceptReadonlyStateChanged", x.js_uri(f.resource), readonly)
		}
		notify(s, .Ext_Documents, "$acceptEncodingChanged", x.js_uri(f.resource), ec.TEXT_FILE_ENCODING_IDS[f.encoding])
	})
	base.store_add(&s.connection, wb.text_files_register_save_participant(files, {id = "extHostSaveParticipant", order = 100, data = s, participate = participate}))
}

// `onWillSaveTextDocument`: the edits come back through the bulk edits before this answers. A listener that hangs costs SAVE_TIME.
@(private = "file")
participate :: proc(data: rawptr, _: ^wb.Workbench, file: ^wb.Text_File, reason: wb.Editor_Save_Reason) -> ^base.Promise(struct{}) {
	s := (^Service)(data)
	if s.rpc == nil || file.model not_in s.documents.list || !x.host_is_responsive(s.host) do return nil
	Waiting :: struct {
		refs:  int,
		out:   ^base.Promise(struct{}),
		timer: base.Timer,
	}
	release :: proc(data: rawptr) {
		w := (^Waiting)(data)
		w.refs -= 1
		if w.refs > 0 do return
		base.promise_release(w.out)
		free(w, heap())
	}
	w := wb.sh_new(Waiting)
	w^ = {refs = 2, out = base.promise_create(struct{})}
	out := base.promise_retain(w.out)
	w.timer = base.set_timeout(SAVE_TIME, w, proc(data: rawptr) {
		w := (^Waiting)(data)
		w.timer = 0
		if !base.promise_is_settled(w.out) do base.promise_resolve(w.out, struct{}{})
		release(w)
	})
	// Upstream's SaveReason: explicit 1, auto 2, focus change 3, window change 4
	p := x.rpc_call(s.rpc, .Ext_Document_Save_Participant, "$participateInSave", x.rpc_json(x.js_uri(file.resource)), x.rpc_json(num(int(reason) + 1)))
	defer base.promise_release(p)
	_ = wb.sh_then(p, w, proc(data: rawptr, _: x.Rpc_Value, _: base.Error) {
		w := (^Waiting)(data)
		if !base.promise_is_settled(w.out) do base.promise_resolve(w.out, struct{}{})
		if w.timer != 0 {
			wb.sh_clear_timer(&w.timer)
			release(w)
		}
	}, release)
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// From the host

@(private = "file")
Opening :: struct {
	window: int,
	file:   ^wb.Text_File, // a reference
	reply:  x.Reply,
	isnew:  bool,
}

// Takes the reference.
@(private = "file")
open :: proc(s: ^Service, call: ^x.Call, f: ^wb.Text_File, encoding: string, is_new := false) {
	options: wb.Text_File_Resolve_Options
	if encoding != "" && !is_new {
		wanted, known := ec.text_file_encoding_from_id(encoding)
		if !known || f.dirty && wanted != f.encoding {
			x.call_error(call, "Cannot re-open a dirty text document with different encoding. Save it first." if known else fmt.tprintf("cannot open %s. Detail: the encoding '%s' is not supported", uri_key(f.resource), encoding))
			wb.text_file_release(f)
			return
		}
		options.encoding = wanted
		options.force_reload = f.model != nil && wanted != f.encoding
	}
	o := wb.sh_new(Opening)
	o^ = {s.w.id, f, x.call_defer(call), is_new}
	p := wb.text_file_resolve(f, options)
	defer base.promise_release(p)
	_ = wb.sh_then(p, o, proc(data: rawptr, _: ^wb.Text_File, err: base.Error) {
		o := (^Opening)(data)
		s := service_in(o.window)
		uri := uri_key(o.file.resource)
		switch {
		case s == nil || s.rpc == nil: x.reply_failure(o.reply, base.cancellation_error())
		case err != nil: x.reply_error(o.reply, fmt.tprintf("cannot open %s. Detail: %s", uri, error_message(err)))
		case o.file.model not_in s.documents.list: x.reply_error(o.reply, fmt.tprintf("cannot open %s. Detail: Files above 50MB cannot be synchronized with extensions.", uri))
		case:
			held_add(s, wb.text_file_retain(o.file))
			if o.isnew do notify(s, .Ext_Documents, "$acceptDirtyStateChanged", x.js_uri(o.file.resource), o.file.dirty)
			x.reply_value(o.reply, x.rpc_json(x.js_uri(o.file.resource)))
		}
	}, proc(data: rawptr) {
		o := (^Opening)(data)
		x.reply_failure(o.reply, base.cancellation_error())
		wb.text_file_release(o.file)
		free(o, heap())
	})
}

@(private = "file")
try_create_document :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	o := x.call_json(call, 0)
	f := wb.text_file_create_untitled(wb.editors_of(s.w).files, x.js_text(o, "content"), x.js_text(o, "language"), x.js_text(o, "encoding"))
	open(s, call, f, "", true)
}

@(private = "file")
try_open_document :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := x.uri_of(x.call_json(call, 0))
	if !ok || uri.scheme == "" || (uri.path == "" && uri.authority == "") {
		x.call_error(call, "Invalid uri. Scheme and authority or path must be set.")
		return
	}
	files := wb.editors_of(s.w).files
	encoding := x.js_text(x.call_json(call, 1), "encoding")
	if uri.scheme == base.SCHEMAS_UNTITLED && wb.text_files_get(files, uri) == nil {
		open(s, call, wb.text_file_create_untitled(files, "", "", encoding, uri), "", true)
		return
	}
	if !wb.text_files_can_open(files, uri) {
		// A provider may come with an extension that is not active yet
		x.call_error(call, fmt.tprintf("cannot open %s. Detail: Unable to resolve resource %s", uri_key(uri), uri_key(uri)))
		return
	}
	open(s, call, wb.text_file_acquire(files, uri), encoding)
}

@(private = "file")
try_save_document :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := x.uri_of(x.call_json(call, 0))
	f := wb.text_files_get(wb.editors_of(s.w).files, uri) if ok else nil
	if f == nil {
		x.call_reply(call, x.rpc_json(false))
		return
	}
	answer(call, wb.text_file_save(f, {force = true}), from_bool)
}

// ---------------------------------------------------------------------------------------------------------------------
// Held documents

@(private = "file")
held_add :: proc(s: ^Service, f: ^wb.Text_File) {
	d := &s.documents
	append(&d.held, Held{f, time.tick_now(), ec.text_model_get_value_length(f.model)})
	total := 0
	for h in d.held do total += h.size
	for len(d.held) > 1 && (total > MAX_SIZE || len(d.held) > MAX_COUNT) {
		total -= d.held[0].size
		held_drop_first(s)
	}
	if d.hold_timer == 0 do d.hold_timer = base.set_timeout(time.duration_milliseconds(MAX_AGE), s, held_expire)
}

@(private = "file")
held_drop_first :: proc(s: ^Service) {
	f := s.documents.held[0].file
	ordered_remove(&s.documents.held, 0)
	wb.text_file_release(f)
}

@(private = "file")
held_expire :: proc(data: rawptr) {
	s := (^Service)(data)
	d := &s.documents
	d.hold_timer = 0
	for len(d.held) > 0 && time.tick_since(d.held[0].since) >= MAX_AGE - 100 * time.Millisecond do held_drop_first(s)
	if len(d.held) == 0 do return
	rest := MAX_AGE - time.tick_since(d.held[0].since)
	d.hold_timer = base.set_timeout(max(time.duration_milliseconds(rest), 1), s, held_expire)
}

@(private)
held_clear :: proc(s: ^Service) {
	wb.sh_clear_timer(&s.documents.hold_timer)
	for len(s.documents.held) > 0 do held_drop_first(s)
}
