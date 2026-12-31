// Ported from vscode/src/vs/editor/contrib/dropOrPasteInto/browser/defaultProviders.ts (MIT)
package editor_contrib

import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

DEFAULT_TEXT_PASTE_OR_DROP_EDIT_PROVIDER_ID :: "text"

// Told apart by their address: is_default_text_paste_provider.
@(private = "file")
Provider_Kind :: enum u8 {
	Text,
	Absolute_Path,
	Relative_Path,
	Html, // only for pastes
}

@(private = "file")
KINDS := [Provider_Kind][1]base.Hierarchical_Kind {
	.Text          = {{"text.plain"}},
	.Absolute_Path = {{"uri.path.absolute"}},
	.Relative_Path = {{"uri.path.relative"}},
	.Html          = {{"html"}},
}

@(private = "file")
MIME_TYPES := [Provider_Kind][1]string {
	.Text          = {base.MIMES_TEXT},
	.Absolute_Path = {base.MIMES_URI_LIST},
	.Relative_Path = {base.MIMES_URI_LIST},
	.Html          = {base.MIMES_HTML},
}

@(private = "file")
html_yields_to := [1]ec.Drop_Yield_To{base.MIMES_TEXT}

@(private = "file")
Default_Provider :: struct {
	kind:     Provider_Kind,
	services: ^platform.Services,
	paste:    ec.Document_Paste_Edit_Provider,
	drop:     ec.Document_Drop_Edit_Provider,
}

is_default_text_paste_provider :: proc(p: ^ec.Document_Paste_Edit_Provider) -> bool {
	return p.id == DEFAULT_TEXT_PASTE_OR_DROP_EDIT_PROVIDER_ID && p.provide_document_paste_edits == provide_paste
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Uri_Entry :: struct {
	uri:           base.Uri,
	original_text: string,
}

@(private = "file")
extract_uri_list :: proc(text: string) -> []Uri_Entry {
	entries := make([dynamic]Uri_Entry, context.temp_allocator)
	for entry in base.uri_list_parse(text, context.temp_allocator) {
		if uri, ok := base.uri_parse(entry, allocator = context.temp_allocator); ok do append(&entries, Uri_Entry{uri, entry})
	}
	return entries[:]
}

@(private = "file")
Default_Edit :: struct {
	insert_text: string16, // owned
	title:       string, // static
}

// `text` is the one of the mime type of the provider.
@(private = "file")
compute_edit :: proc(kind: Provider_Kind, services: ^platform.Services, text: string) -> (edit: Default_Edit, ok: bool) {
	switch kind {
	case .Text: return {base.string_to_utf16(text, editing_heap()), "Insert Plain Text"}, true
	case .Html:
		if text == "" do return
		return {base.string_to_utf16(text, editing_heap()), "Insert HTML"}, true
	case .Absolute_Path:
		entries := extract_uri_list(text)
		if len(entries) == 0 do return
		uri_count := 0
		parts := make([]string, len(entries), context.temp_allocator)
		for entry, i in entries {
			if entry.uri.scheme == base.SCHEMAS_FILE {
				parts[i] = base.uri_fs_path(entry.uri, context.temp_allocator)
			} else {
				uri_count += 1
				parts[i] = entry.original_text
			}
		}
		edit.insert_text = base.string_to_utf16(strings.join(parts, " ", context.temp_allocator), editing_heap())
		// Dropping at least one generic uri (such as https) so use most generic label
		if uri_count > 0 do edit.title = "Insert Uris" if len(entries) > 1 else "Insert Uri"
		else do edit.title = "Insert Paths" if len(entries) > 1 else "Insert Path"
		return edit, true
	case .Relative_Path:
		entries := extract_uri_list(text)
		workspace := services.workspace
		if len(entries) == 0 || workspace == nil do return
		parts := make([dynamic]string, context.temp_allocator)
		for entry in entries {
			root := platform.workspace_context_service_get_workspace_folder(workspace, entry.uri)
			if root == nil do continue
			if path, is_relative := base.resources_relative_path(root.uri, entry.uri, context.temp_allocator).?; is_relative do append(&parts, path)
		}
		if len(parts) == 0 do return
		edit.insert_text = base.string_to_utf16(strings.join(parts[:], " ", context.temp_allocator), editing_heap())
		edit.title = "Insert Relative Paths" if len(entries) > 1 else "Insert Relative Path"
		return edit, true
	}
	return
}

// The text for a provider, which may have to be fetched. One of the promises is not nil.
@(private = "file")
Request :: struct {
	kind:     Provider_Kind, // the provider may go away first
	services: ^platform.Services,
	paste:    ^base.Promise(Maybe(ec.Document_Paste_Edits_Session)),
	drop:     ^base.Promise(Maybe(ec.Document_Drop_Edits_Session)),
}

// Takes over the request. nil: there is nothing to insert.
@(private = "file")
start_request :: proc(r: Request, data_transfer: ^base.VS_Data_Transfer) {
	kind := r.kind
	entry := base.vs_data_transfer_get(data_transfer, MIME_TYPES[kind][0])
	// Suppress the text if there's also a uriList entry.
	// Typically the uri-list contains the same text as the text entry so showing both is confusing.
	if entry == nil || kind == .Text && base.vs_data_transfer_has(data_transfer, base.MIMES_URI_LIST) {
		end_request(r, "", false)
		return
	}
	if text, ok := entry.value.?; ok {
		end_request(r, text, true)
		return
	}
	reading := base.data_transfer_item_as_string(entry)
	defer base.promise_release(reading)
	base.promise_then(reading, new_clone(r, editing_heap()), proc(data: rawptr, text: string, err: base.Error) {
		r := cast(^Request)data
		end_request(r^, text, err == nil)
		free(r, editing_heap())
	}, proc(data: rawptr) {
		r := cast(^Request)data
		end_request(r^, "", false)
		free(r, editing_heap())
	})
}

@(private = "file")
end_request :: proc(r: Request, text: string, has_text: bool) {
	edit: Default_Edit
	ok := has_text
	if ok do edit, ok = compute_edit(r.kind, r.services, text)
	if r.paste != nil {
		result: Maybe(ec.Document_Paste_Edits_Session)
		if ok {
			edits := make([]ec.Document_Paste_Edit, 1, editing_heap())
			edits[0] = {title = edit.title, kind = KINDS[r.kind][0], insert_text = {text = edit.insert_text}}
			if r.kind == .Html do edits[0].yield_to = html_yields_to[:]
			else do edits[0].handled_mime_type = MIME_TYPES[r.kind][0]
			result = ec.Document_Paste_Edits_Session{edits = edits}
		}
		base.promise_resolve(r.paste, result)
		base.promise_release(r.paste)
	}
	if r.drop != nil {
		result: Maybe(ec.Document_Drop_Edits_Session)
		if ok {
			edits := make([]ec.Document_Drop_Edit, 1, editing_heap())
			edits[0] = {title = edit.title, kind = KINDS[r.kind][0], insert_text = {text = edit.insert_text}, handled_mime_type = MIME_TYPES[r.kind][0]}
			result = ec.Document_Drop_Edits_Session{edits = edits}
		}
		base.promise_resolve(r.drop, result)
		base.promise_release(r.drop)
	}
}

@(private = "file")
provide_paste :: proc(
	data: rawptr,
	_: ^ec.Text_Model,
	_: []ec.Range,
	data_transfer: ^base.VS_Data_Transfer,
	paste_context: ec.Document_Paste_Context,
	_: base.Cancellation_Token,
) -> ^base.Promise(Maybe(ec.Document_Paste_Edits_Session)) {
	p := cast(^Default_Provider)data
	if p.kind == .Html && paste_context.trigger_kind != .Paste_As {
		only, ok := paste_context.only.?
		if !ok || !base.hierarchical_kind_contains(only, KINDS[.Html][0]) do return nil
	}
	promise := base.promise_create(Maybe(ec.Document_Paste_Edits_Session), proc(value: Maybe(ec.Document_Paste_Edits_Session)) {
		session, ok := value.?
		if !ok do return
		for edit in session.edits do delete(edit.insert_text.text, editing_heap())
		delete(session.edits, editing_heap())
	})
	start_request({kind = p.kind, services = p.services, paste = base.promise_retain(promise)}, data_transfer)
	return promise
}

@(private = "file")
provide_drop :: proc(
	data: rawptr,
	_: ^ec.Text_Model,
	_: ec.Position,
	data_transfer: ^base.VS_Data_Transfer,
	_: base.Cancellation_Token,
) -> ^base.Promise(Maybe(ec.Document_Drop_Edits_Session)) {
	promise := base.promise_create(Maybe(ec.Document_Drop_Edits_Session), proc(value: Maybe(ec.Document_Drop_Edits_Session)) {
		session, ok := value.?
		if !ok do return
		for edit in session.edits do delete(edit.insert_text.text, editing_heap())
		delete(session.edits, editing_heap())
	})
	p := cast(^Default_Provider)data
	start_request({kind = p.kind, services = p.services, drop = base.promise_retain(promise)}, data_transfer)
	return promise
}

@(private = "file")
default_provider_init :: proc(p: ^Default_Provider, kind: Provider_Kind, services: ^platform.Services) {
	p.kind, p.services = kind, services
	id := DEFAULT_TEXT_PASTE_OR_DROP_EDIT_PROVIDER_ID if kind == .Text else ""
	p.paste = {data = p, id = id, paste_mime_types = MIME_TYPES[kind][:], provided_paste_edit_kinds = KINDS[kind][:], provide_document_paste_edits = provide_paste}
	p.drop = {data = p, id = id, drop_mime_types = MIME_TYPES[kind][:], provided_drop_edit_kinds = KINDS[kind][:], provide_document_drop_edits = provide_drop}
}

@(private = "file")
Default_Providers :: struct {
	providers: [Provider_Kind]Default_Provider,
	store:     base.Disposable_Store, // the registrations
}

@(private = "file")
SELECTOR :: ec.Language_Filter{scheme = "*", has_access_to_all_models = true}

@(private = "file")
create_providers :: proc(services: ^platform.Services) -> ^Default_Providers {
	f := new(Default_Providers, editing_heap())
	f.store.items.allocator = editing_heap()
	for &p, kind in f.providers do default_provider_init(&p, kind, services)
	return f
}

@(private = "file")
providers_disposable :: proc(f: ^Default_Providers) -> base.Disposable {
	return base.to_disposable(f, proc(data: rawptr) {
		f := cast(^Default_Providers)data
		base.store_destroy(&f.store)
		free(f, editing_heap())
	})
}

register_default_drop_providers :: proc() {
	ec.register_editor_feature(proc(services: ^platform.Services) -> base.Disposable {
		features := platform.services_get(services, ec.Language_Features_Service)
		f := create_providers(services)
		for kind in Provider_Kind do if kind != .Html {
			base.store_add(&f.store, ec.language_feature_registry_register(&features.document_drop_edit_provider, SELECTOR, &f.providers[kind].drop))
		}
		return providers_disposable(f)
	})
}

register_default_paste_providers :: proc() {
	ec.register_editor_feature(proc(services: ^platform.Services) -> base.Disposable {
		features := platform.services_get(services, ec.Language_Features_Service)
		f := create_providers(services)
		for kind in Provider_Kind {
			base.store_add(&f.store, ec.language_feature_registry_register(&features.document_paste_edit_provider, SELECTOR, &f.providers[kind].paste))
		}
		return providers_disposable(f)
	})
}
