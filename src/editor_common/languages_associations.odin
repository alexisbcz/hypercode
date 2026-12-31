// Ported from vscode/src/vs/editor/common/services/languagesAssociations.ts (MIT)
package editor_common

import "core:log"
import "core:strings"

import "hc:base"

// Exactly one of the last four is given.
Language_Association :: struct {
	id:           string,
	mime:         string,
	filename:     string,
	extension:    string,
	file_pattern: string,
	first_line:   ^Lazy_Reg_Exp,
}

@(private = "file")
Association_Item :: struct {
	using association:    Language_Association,
	user_configured:      bool,
	file_pattern_parsed:  base.Parsed_Pattern,
	file_pattern_on_path: bool,
}

// Which language belongs to which file. The strings are borrowed. The zero value is empty.
Language_Associations :: struct {
	platform_items: [dynamic]Association_Item, // from the languages
	user_items:     [dynamic]Association_Item, // from the settings; these win
}

Id_And_Mime :: struct {
	id:   string,
	mime: string,
}

language_associations_destroy :: proc(a: ^Language_Associations) {
	language_associations_clear_platform(a)
	language_associations_clear_configured(a)
	delete(a.platform_items)
	delete(a.user_items)
	a^ = {}
}

// Loses against associations of language_associations_register_configured.
language_associations_register_platform :: proc(a: ^Language_Associations, association: Language_Association, warn_on_overwrite := false) {
	item := to_item(association, false)
	if warn_on_overwrite do for other in a.platform_items {
		if other.mime == item.mime do continue
		if item.extension != "" && other.extension == item.extension do log.warnf("Overwriting extension <<%s>> to now point to mime <<%s>>", item.extension, item.mime)
		if item.filename != "" && other.filename == item.filename do log.warnf("Overwriting filename <<%s>> to now point to mime <<%s>>", item.filename, item.mime)
		if item.file_pattern != "" && other.file_pattern == item.file_pattern do log.warnf("Overwriting filepattern <<%s>> to now point to mime <<%s>>", item.file_pattern, item.mime)
	}
	append(&a.platform_items, item)
}

// The user's `files.associations`: wins over the associations of the languages.
language_associations_register_configured :: proc(a: ^Language_Associations, association: Language_Association) {
	append(&a.user_items, to_item(association, true))
}

@(private = "file")
to_item :: proc(association: Language_Association, user_configured: bool) -> (item: Association_Item) {
	item.association = association
	item.user_configured = user_configured
	if association.file_pattern != "" {
		item.file_pattern_parsed = base.glob_parse_pattern(association.file_pattern, {ignore_case = true})
		item.file_pattern_on_path = strings.contains_rune(association.file_pattern, '/')
	}
	return
}

language_associations_clear_platform :: proc(a: ^Language_Associations) {
	clear_items(&a.platform_items)
}

language_associations_clear_configured :: proc(a: ^Language_Associations) {
	clear_items(&a.user_items)
}

@(private = "file")
clear_items :: proc(items: ^[dynamic]Association_Item) {
	for &item in items do base.parsed_pattern_destroy(&item.file_pattern_parsed)
	clear(items)
}

@(private = "file")
UNKNOWN :: Id_And_Mime{"unknown", base.MIMES_UNKNOWN}

// The best matching language of a file: by the settings, by name, or by its first line. {"unknown", MIMES_UNKNOWN} if there is
// none. Upstream returns a list whose second entry is always plain text.
language_associations_get :: proc(a: ^Language_Associations, resource: Maybe(base.Uri), first_line: string16 = "") -> Id_And_Mime {
	path: string
	if uri, ok := resource.?; ok {
		switch uri.scheme {
		case base.SCHEMAS_FILE:
			path = base.uri_fs_path(uri, context.temp_allocator)
		case base.SCHEMAS_DATA:
			metadata := base.data_uri_parse_meta_data(uri, context.temp_allocator)
			path = base.js_map_get(&metadata, base.DATA_URI_META_DATA_LABEL) or_else ""
		case base.SCHEMAS_VSCODE_NOTEBOOK_CELL: // the path of a cell says nothing about its language
		case:
			path = uri.path
		}
	}
	if path == "" do return UNKNOWN
	path = base.text_to_lower_case(path, context.temp_allocator)
	filename := base.path_basename(path)

	// 1.) User configured mappings have highest priority
	if item := association_by_path(path, filename, a.user_items[:]); item != nil do return {item.id, item.mime}
	// 2.) Registered mappings have middle priority
	if item := association_by_path(path, filename, a.platform_items[:]); item != nil do return {item.id, item.mime}
	// 3.) First line has lowest priority
	if item := association_by_first_line(a, first_line); item != nil do return {item.id, item.mime}
	return UNKNOWN
}

@(private = "file")
association_by_path :: proc(path, filename: string, items: []Association_Item) -> ^Association_Item {
	pattern_match, extension_match: ^Association_Item
	// The last registered association wins, see https://github.com/microsoft/vscode/issues/20074
	#reverse for &item in items {
		// Exact name match: take it
		if item.filename != "" && base.equals_ignore_case(filename, item.filename) do return &item
		// Longest pattern match; on the full path if the pattern contains a separator
		if item.file_pattern != "" && (pattern_match == nil || len(item.file_pattern) > len(pattern_match.file_pattern)) {
			if base.parsed_pattern_matches(item.file_pattern_parsed, path if item.file_pattern_on_path else filename) do pattern_match = &item
		}
		// Longest extension match
		if item.extension != "" && (extension_match == nil || len(item.extension) > len(extension_match.extension)) {
			if base.ends_with_ignore_case(filename, item.extension) do extension_match = &item
		}
	}
	return pattern_match if pattern_match != nil else extension_match
}

@(private = "file")
association_by_first_line :: proc(a: ^Language_Associations, first_line: string16) -> ^Association_Item {
	line := first_line[1:] if base.starts_with_utf8_bom(first_line) else first_line
	if len(line) == 0 do return nil
	#reverse for &item in a.platform_items {
		if item.first_line != nil && lazy_reg_exp_test(item.first_line, line) do return &item
	}
	return nil
}
