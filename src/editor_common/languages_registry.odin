// Ported from vscode/src/vs/editor/common/services/languagesRegistry.ts (MIT)
//
// `LanguageIdCodec` is not here: tokens carry the language numbers of package `highlights`, see encoded_token_attributes.odin.
package editor_common

import "base:runtime"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

import "hc:base"
import "hc:highlights"
import "hc:platform"

@(private = "file")
Resolved_Language :: struct {
	identifier:      string,
	name:            string, // "" = none
	mimetypes:       [dynamic]string,
	aliases:         [dynamic]string,
	extensions:      [dynamic]string,
	filenames:       [dynamic]string,
	highlights_name: string,
	icon:            Maybe(Language_Icon),
}

@(private = "file")
Definition :: struct {
	id:       u64,
	language: Language_Extension_Point, // borrowed strings
}

Languages_Registry :: struct {
	definitions:         [dynamic]Definition,
	last_definition_id:  u64,
	languages:           base.Js_Map(string, ^Resolved_Language),
	mime_types_map:      map[string]string,
	name_map:            base.Js_Map(string, string),
	lowercase_name_map:  map[string]string,
	highlights_map:      map[string]string, // name in `highlights` -> language id
	associations:        Language_Associations,
	arena:               virtual.Arena, // the resolved languages; restarted when definitions change
	ids:                 map[string]string, // interned: ids that were given out stay valid
	warn_on_overwrite:   bool,
	on_did_change:       base.Emitter(struct{}),
	allocator:           runtime.Allocator,
}

// Knows plain text and the languages of the bundled data (language_data.odin). Must not move afterwards.
languages_registry_init :: proc(r: ^Languages_Registry, warn_on_overwrite := false, allocator := context.allocator) {
	r^ = {allocator = allocator, warn_on_overwrite = warn_on_overwrite}
	r.definitions.allocator = allocator
	r.ids.allocator = allocator
	r.associations.platform_items.allocator = allocator
	r.associations.user_items.allocator = allocator
	add_definitions(r, {PLAINTEXT_LANGUAGE})
	add_definitions(r, language_data_get_languages())
	rebuild(r)
}

languages_registry_destroy :: proc(r: ^Languages_Registry) {
	language_associations_destroy(&r.associations)
	virtual.arena_destroy(&r.arena)
	delete(r.definitions)
	for _, id in r.ids do delete(id, r.allocator)
	delete(r.ids)
	base.emitter_destroy(&r.on_did_change)
	r^ = {}
}

@(private = "file")
add_definitions :: proc(r: ^Languages_Registry, languages: []Language_Extension_Point) -> (id: u64) {
	r.last_definition_id += 1
	for language in languages {
		append(&r.definitions, Definition{r.last_definition_id, language})
		if language.id not_in r.ids {
			interned := strings.clone(language.id, r.allocator)
			r.ids[interned] = interned
		}
	}
	return r.last_definition_id
}

// The definitions are borrowed until the result is disposed.
languages_registry_register_languages :: proc(r: ^Languages_Registry, languages: []Language_Extension_Point) -> base.Disposable {
	id := add_definitions(r, languages)
	rebuild(r)
	base.fire(&r.on_did_change, struct{}{})
	return {data = r, id = id, dispose = proc(data: rawptr, id: u64) {
		r := cast(^Languages_Registry)data
		#reverse for d, i in r.definitions do if d.id == id do ordered_remove(&r.definitions, i)
		rebuild(r)
		base.fire(&r.on_did_change, struct{}{})
	}}
}

@(private = "file")
rebuild :: proc(r: ^Languages_Registry) {
	language_associations_clear_platform(&r.associations)
	virtual.arena_free_all(&r.arena)
	arena := virtual.arena_allocator(&r.arena)
	r.languages, r.name_map = {}, {} // their memory was in the arena: js_map_init keeps what is there
	base.js_map_init(&r.languages, arena)
	base.js_map_init(&r.name_map, arena)
	r.mime_types_map = make(map[string]string, arena)
	r.lowercase_name_map = make(map[string]string, arena)
	r.highlights_map = make(map[string]string, arena)

	for d in r.definitions do register_language(r, d.language, arena)

	cursor: base.Js_Map_Cursor
	for id, language in base.js_map_next(&r.languages, &cursor) {
		if language.name != "" do base.js_map_set(&r.name_map, language.name, id)
		for alias in language.aliases do r.lowercase_name_map[base.text_to_lower_case(alias, arena)] = id
		for mime in language.mimetypes do r.mime_types_map[mime] = id
		if number, ok := highlights.language_by_name(language.highlights_name if language.highlights_name != "" else id); ok {
			// Several languages may share a lexer: the one with its name is the best answer, else the first.
			name := highlights.language_name(number)
			if name not_in r.highlights_map || name == id do r.highlights_map[name] = id
		}
	}

	ids := make([dynamic]string, 0, base.js_map_len(&r.languages), context.temp_allocator)
	cursor = {}
	for id in base.js_map_next(&r.languages, &cursor) do append(&ids, id)
	platform.configuration_registry_register_override_identifiers(platform.get_configuration_registry(), ids[:])
}

@(private = "file")
register_language :: proc(r: ^Languages_Registry, lang: Language_Extension_Point, arena: runtime.Allocator) {
	id := r.ids[lang.id]
	resolved := base.js_map_get(&r.languages, id) or_else nil
	if resolved == nil {
		resolved = new(Resolved_Language, arena)
		resolved.identifier = id
		resolved.mimetypes.allocator = arena
		resolved.aliases.allocator = arena
		resolved.extensions.allocator = arena
		resolved.filenames.allocator = arena
		base.js_map_set(&r.languages, id, resolved)
	}

	primary_mime: string
	if len(lang.mimetypes) > 0 {
		append(&resolved.mimetypes, ..lang.mimetypes)
		primary_mime = lang.mimetypes[0]
	}
	if primary_mime == "" {
		primary_mime = strings.concatenate({"text/x-", id}, arena)
		append(&resolved.mimetypes, primary_mime)
	}

	// The extensions of the primary definition come first
	if lang.is_primary do inject_at(&resolved.extensions, 0, ..lang.extensions)
	else do append(&resolved.extensions, ..lang.extensions)
	for extension in lang.extensions {
		language_associations_register_platform(&r.associations, {id = id, mime = primary_mime, extension = extension}, r.warn_on_overwrite)
	}
	append(&resolved.filenames, ..lang.filenames)
	for filename in lang.filenames {
		language_associations_register_platform(&r.associations, {id = id, mime = primary_mime, filename = filename}, r.warn_on_overwrite)
	}
	for pattern in lang.filename_patterns {
		language_associations_register_platform(&r.associations, {id = id, mime = primary_mime, file_pattern = pattern}, r.warn_on_overwrite)
	}
	if lang.first_line != "" {
		source := base.string_to_utf16(lang.first_line, context.temp_allocator)
		if source[0] != '^' do source = base.text_join([]string16{"^", source}, "", context.temp_allocator)
		pattern := lazy_reg_exp_create(source, {}, arena)
		language_associations_register_platform(&r.associations, {id = id, mime = primary_mime, first_line = pattern}, r.warn_on_overwrite)
	}

	append(&resolved.aliases, id)
	aliases, has_aliases := lang.aliases.?
	for alias in aliases do if alias != "" do append(&resolved.aliases, alias)
	if has_aliases && len(aliases) == 0 {
		// signal that this language should not get a name
	} else if has_aliases {
		resolved.name = aliases[0] if aliases[0] != "" else id
	} else if resolved.name == "" {
		resolved.name = id
	}
	if lang.highlights_name != "" do resolved.highlights_name = lang.highlights_name
	if resolved.icon == nil do resolved.icon = lang.icon
}

languages_registry_is_registered_language_id :: proc(r: ^Languages_Registry, language_id: string) -> bool {
	return language_id != "" && base.js_map_has(&r.languages, language_id)
}

// The caller frees the slice only.
languages_registry_get_registered_language_ids :: proc(r: ^Languages_Registry, allocator := context.allocator) -> []string {
	return base.js_map_keys(&r.languages, allocator)
}

// All languages with a name, sorted by it. The caller frees the slice only.
languages_registry_get_sorted_registered_language_names :: proc(r: ^Languages_Registry, allocator := context.allocator) -> []Language_Name_Id_Pair {
	out := make([dynamic]Language_Name_Id_Pair, allocator)
	cursor: base.Js_Map_Cursor
	for name, id in base.js_map_next(&r.name_map, &cursor) do append(&out, Language_Name_Id_Pair{name, id})
	slice.stable_sort_by(out[:], proc(a, b: Language_Name_Id_Pair) -> bool {return base.compare_ignore_case(a.language_name, b.language_name) < 0})
	return out[:]
}

@(private = "file")
find :: proc(r: ^Languages_Registry, language_id: string) -> ^Resolved_Language {
	return base.js_map_get(&r.languages, language_id) or_else nil
}

// These borrow from the registry until its languages change. "" or nil if there is nothing.

languages_registry_get_language_name :: proc(r: ^Languages_Registry, language_id: string) -> string {
	language := find(r, language_id)
	return language.name if language != nil else ""
}

languages_registry_get_mime_type :: proc(r: ^Languages_Registry, language_id: string) -> string {
	language := find(r, language_id)
	return language.mimetypes[0] if language != nil else ""
}

languages_registry_get_extensions :: proc(r: ^Languages_Registry, language_id: string) -> []string {
	language := find(r, language_id)
	return language.extensions[:] if language != nil else nil
}

languages_registry_get_filenames :: proc(r: ^Languages_Registry, language_id: string) -> []string {
	language := find(r, language_id)
	return language.filenames[:] if language != nil else nil
}

languages_registry_get_icon :: proc(r: ^Languages_Registry, language_id: string) -> Maybe(Language_Icon) {
	language := find(r, language_id)
	return language.icon if language != nil else nil
}

// The language of package `highlights` that colours the language.
languages_registry_get_highlights_language :: proc(r: ^Languages_Registry, language_id: string) -> (highlights.Language_Id, bool) {
	language := find(r, language_id)
	name := language.highlights_name if language != nil && language.highlights_name != "" else language_id
	return highlights.language_by_name(name)
}

// Language ids stay valid as long as the registry.

// The inverse, by the name in `highlights`.
languages_registry_get_language_id_by_highlights_name :: proc(r: ^Languages_Registry, name: string) -> (string, bool) {
	id, ok := r.highlights_map[name]
	return id, ok
}

// Ignores case, accepts aliases and ids.
languages_registry_get_language_id_by_language_name :: proc(r: ^Languages_Registry, language_name: string) -> (string, bool) {
	id, ok := r.lowercase_name_map[base.text_to_lower_case(language_name, context.temp_allocator)]
	return id, ok
}

languages_registry_get_language_id_by_mime_type :: proc(r: ^Languages_Registry, mime_type: string) -> (string, bool) {
	id, ok := r.mime_types_map[mime_type]
	return id, ok
}

// "unknown" if nothing matches, "" without resource and first line.
languages_registry_guess_language_id_by_filepath_or_first_line :: proc(r: ^Languages_Registry, resource: Maybe(base.Uri), first_line: string16 = "") -> string {
	if resource == nil && len(first_line) == 0 do return ""
	return language_associations_get(&r.associations, resource, first_line).id
}
