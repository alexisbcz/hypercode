// Ported from vscode/src/vs/editor/common/services/languageService.ts (MIT)
package editor_common

import "base:runtime"
import "core:strings"

import "hc:base"
import "hc:highlights"

Language_Service :: struct {
	registry:                               Languages_Registry,
	on_did_request_basic_language_features: base.Emitter(string),
	// Fires once per language, when a text model uses it. Whoever starts language servers listens to this.
	on_did_request_rich_language_features:  base.Emitter(string),
	on_did_change:                          base.Emitter(struct{}), // languages were added or removed
	requested_basic_languages:              map[string]bool,
	requested_rich_languages:               map[string]bool,
	on_registry_change:                     base.Disposable,
	allocator:                              runtime.Allocator,
}

// Free with language_service_destroy.
language_service_create :: proc(warn_on_overwrite := false, allocator := context.allocator) -> ^Language_Service {
	s := new(Language_Service, allocator)
	s.allocator = allocator
	s.requested_basic_languages.allocator = allocator
	s.requested_rich_languages.allocator = allocator
	languages_registry_init(&s.registry, warn_on_overwrite, allocator)
	s.on_registry_change = base.subscribe(&s.registry.on_did_change, s, proc(data: rawptr, _: struct{}) {
		s := cast(^Language_Service)data
		base.fire(&s.on_did_change, struct{}{})
	})
	return s
}

language_service_destroy :: proc(s: ^Language_Service) {
	if s == nil do return
	base.dispose(&s.on_registry_change)
	base.emitter_destroy(&s.on_did_request_basic_language_features)
	base.emitter_destroy(&s.on_did_request_rich_language_features)
	base.emitter_destroy(&s.on_did_change)
	for id in s.requested_basic_languages do delete(id, s.allocator)
	for id in s.requested_rich_languages do delete(id, s.allocator)
	delete(s.requested_basic_languages)
	delete(s.requested_rich_languages)
	languages_registry_destroy(&s.registry)
	free(s, s.allocator)
}

// The definition is borrowed until the result is disposed.
language_service_register_language :: proc(s: ^Language_Service, definition: Language_Extension_Point) -> base.Disposable {
	return languages_registry_register_languages(&s.registry, {definition})
}

// Cheaper than one by one.
language_service_register_languages :: proc(s: ^Language_Service, definitions: []Language_Extension_Point) -> base.Disposable {
	return languages_registry_register_languages(&s.registry, definitions)
}

// `files.associations`: a glob pattern per language id. Call it with the whole setting; it replaces the previous one. The
// patterns and ids are borrowed.
Configured_Language_Association :: struct {
	file_pattern: string,
	language_id:  string,
}

language_service_set_configured_associations :: proc(s: ^Language_Service, associations: []Configured_Language_Association) {
	language_associations_clear_configured(&s.registry.associations)
	for a in associations {
		id := a.language_id
		if !language_service_is_registered_language_id(s, id) {
			id = languages_registry_get_language_id_by_language_name(&s.registry, id) or_else id
		}
		mime := languages_registry_get_mime_type(&s.registry, id)
		language_associations_register_configured(&s.registry.associations, {id = id, mime = mime if mime != "" else base.MIMES_UNKNOWN, file_pattern = a.file_pattern})
	}
	base.fire(&s.on_did_change, struct{}{})
}

language_service_is_registered_language_id :: proc(s: ^Language_Service, language_id: string) -> bool {
	return languages_registry_is_registered_language_id(&s.registry, language_id)
}

// The caller frees the slice only.
language_service_get_registered_language_ids :: proc(s: ^Language_Service, allocator := context.allocator) -> []string {
	return languages_registry_get_registered_language_ids(&s.registry, allocator)
}

// The caller frees the slice only.
language_service_get_sorted_registered_language_names :: proc(s: ^Language_Service, allocator := context.allocator) -> []Language_Name_Id_Pair {
	return languages_registry_get_sorted_registered_language_names(&s.registry, allocator)
}

language_service_get_language_name :: proc(s: ^Language_Service, language_id: string) -> string {
	return languages_registry_get_language_name(&s.registry, language_id)
}

language_service_get_mime_type :: proc(s: ^Language_Service, language_id: string) -> string {
	return languages_registry_get_mime_type(&s.registry, language_id)
}

language_service_get_icon :: proc(s: ^Language_Service, language_id: string) -> Maybe(Language_Icon) {
	return languages_registry_get_icon(&s.registry, language_id)
}

language_service_get_extensions :: proc(s: ^Language_Service, language_id: string) -> []string {
	return languages_registry_get_extensions(&s.registry, language_id)
}

language_service_get_filenames :: proc(s: ^Language_Service, language_id: string) -> []string {
	return languages_registry_get_filenames(&s.registry, language_id)
}

language_service_get_language_id_by_language_name :: proc(s: ^Language_Service, language_name: string) -> (string, bool) {
	return languages_registry_get_language_id_by_language_name(&s.registry, language_name)
}

language_service_get_language_id_by_mime_type :: proc(s: ^Language_Service, mime_type: string) -> (string, bool) {
	return languages_registry_get_language_id_by_mime_type(&s.registry, mime_type)
}

// The language to give to `highlights`. ok is false if it has none: the text stays plain.
language_service_get_highlights_language :: proc(s: ^Language_Service, language_id: string) -> (highlights.Language_Id, bool) {
	return languages_registry_get_highlights_language(&s.registry, language_id)
}

// The editor's language for a language of `highlights`, such as "shellscript" for "bash".
language_service_get_language_id_by_highlights_name :: proc(s: ^Language_Service, name: string) -> (string, bool) {
	return languages_registry_get_language_id_by_highlights_name(&s.registry, name)
}

// "unknown" if nothing matches, "" without resource and first line.
language_service_guess_language_id_by_filepath_or_first_line :: proc(s: ^Language_Service, resource: Maybe(base.Uri), first_line: string16 = "") -> string {
	return languages_registry_guess_language_id_by_filepath_or_first_line(&s.registry, resource, first_line)
}

language_service_request_basic_language_features :: proc(s: ^Language_Service, language_id: string) {
	if language_id in s.requested_basic_languages do return
	s.requested_basic_languages[strings.clone(language_id, s.allocator)] = true
	base.fire(&s.on_did_request_basic_language_features, language_id)
}

language_service_request_rich_language_features :: proc(s: ^Language_Service, language_id: string) {
	if language_id in s.requested_rich_languages do return
	s.requested_rich_languages[strings.clone(language_id, s.allocator)] = true
	language_service_request_basic_language_features(s, language_id)
	base.fire(&s.on_did_request_rich_language_features, language_id)
}

// ---- selections

@(private = "file")
Selection_Kind :: enum u8 {
	By_Id,
	By_Mime_Type,
	By_Filepath_Or_First_Line,
}

// `ILanguageSelection`: the language of a document, evaluated again when languages are added. Plain text if it is unknown.
Language_Selection :: struct {
	service:       ^Language_Service,
	kind:          Selection_Kind,
	key:           string, // id or MIME type
	resource:      Maybe(base.Uri),
	first_line:    string16,
	language_id:   string, // lives as long as the service
	on_did_change: base.Emitter(string),
	on_languages:  base.Disposable,
	allocator:     runtime.Allocator,
}

// The arguments are copied. The caller owns the result, also when it is given to a model; free it with language_selection_destroy.
language_service_create_by_id :: proc(s: ^Language_Service, language_id: string, allocator := context.allocator) -> ^Language_Selection {
	return create_selection(s, .By_Id, language_id, nil, "", allocator)
}

language_service_create_by_mime_type :: proc(s: ^Language_Service, mime_type: string, allocator := context.allocator) -> ^Language_Selection {
	return create_selection(s, .By_Mime_Type, mime_type, nil, "", allocator)
}

language_service_create_by_filepath_or_first_line :: proc(
	s: ^Language_Service,
	resource: Maybe(base.Uri),
	first_line: string16 = "",
	allocator := context.allocator,
) -> ^Language_Selection {
	return create_selection(s, .By_Filepath_Or_First_Line, "", resource, first_line, allocator)
}

language_selection_destroy :: proc(l: ^Language_Selection) {
	if l == nil do return
	base.dispose(&l.on_languages)
	base.emitter_destroy(&l.on_did_change)
	delete(l.key, l.allocator)
	if uri, ok := l.resource.?; ok do base.uri_destroy(uri, l.allocator)
	base.text_delete_utf16(l.first_line, l.allocator)
	free(l, l.allocator)
}

@(private = "file")
create_selection :: proc(
	s: ^Language_Service,
	kind: Selection_Kind,
	key: string,
	resource: Maybe(base.Uri),
	first_line: string16,
	allocator := context.allocator,
) -> ^Language_Selection {
	l := new(Language_Selection, allocator)
	l^ = {
		service    = s,
		kind       = kind,
		key        = strings.clone(key, allocator),
		first_line = base.text_clone(first_line, allocator),
		allocator  = allocator,
	}
	if uri, ok := resource.?; ok do l.resource = base.uri_clone(uri, allocator)
	l.language_id = evaluate(l)
	l.on_languages = base.subscribe(&s.on_did_change, l, proc(data: rawptr, _: struct{}) {
		l := cast(^Language_Selection)data
		id := evaluate(l)
		if id == l.language_id do return
		l.language_id = id
		base.fire(&l.on_did_change, id)
	})
	return l
}

@(private = "file")
evaluate :: proc(l: ^Language_Selection) -> string {
	id: string
	switch l.kind {
	case .By_Id: id = l.key
	case .By_Mime_Type: id, _ = language_service_get_language_id_by_mime_type(l.service, l.key)
	case .By_Filepath_Or_First_Line: id = language_service_guess_language_id_by_filepath_or_first_line(l.service, l.resource, l.first_line)
	}
	if !language_service_is_registered_language_id(l.service, id) do return PLAINTEXT_LANGUAGE_ID
	return l.service.registry.ids[id]
}
