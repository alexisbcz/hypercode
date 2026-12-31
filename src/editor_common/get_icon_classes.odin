// Ported from vscode/src/vs/editor/common/services/getIconClasses.ts (MIT)
//
// Upstream returns CSS classes for icon themes. Here package `icons` has the only icon theme, so the results are icons.
package editor_common

import "core:strings"

import "hc:base"
import "hc:icons"

// The icon of a file, from its name or else its language. `models` may be nil. Never nil.
get_file_icon :: proc(models: ^Model_Service, languages: ^Language_Service, resource: base.Uri, set := icons.File_Icon_Set.Complete) -> ^icons.File_Icon {
	name := resource.path
	if resource.scheme == "data" {
		metadata := base.data_uri_parse_meta_data(resource, context.temp_allocator)
		name = base.js_map_get(&metadata, base.DATA_URI_META_DATA_LABEL) or_else ""
	} else if strings.trim_right(name, "/") == "" {
		name = resource.authority
	}
	return icons.file_icon_for_path(name, detect_language_id(models, languages, resource), set)
}

// The language of the open document, unless it is plain text, or else what the path suggests. "" if unknown.
detect_language_id :: proc(models: ^Model_Service, languages: ^Language_Service, resource: base.Uri) -> string {
	language_id := ""
	if resource.scheme == "data" {
		// Data URI: check for encoded metadata
		metadata := base.data_uri_parse_meta_data(resource, context.temp_allocator)
		if mime, ok := base.js_map_get(&metadata, base.DATA_URI_META_DATA_MIME); ok {
			language_id = language_service_get_language_id_by_mime_type(languages, mime) or_else ""
		}
	} else if models != nil {
		// Any other URI: check for model if existing
		if model := model_service_get_model(models, resource); model != nil do language_id = text_model_get_language_id(model)
	}
	// only take if the language id is specific (aka no just plain text)
	if language_id != "" && language_id != PLAINTEXT_LANGUAGE_ID do return language_id
	// otherwise fallback to path based detection
	return language_service_guess_language_id_by_filepath_or_first_line(languages, resource)
}
