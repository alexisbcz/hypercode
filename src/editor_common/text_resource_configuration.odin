// Ported from vscode/src/vs/editor/common/services/textResourceConfiguration.ts (MIT)
package editor_common

import "hc:base"
import "hc:platform"

// Settings of a document: those of its language win over the general ones. Upstream has only the interface in editor/common; this
// is the whole service. Borrows what it points to.
Text_Resource_Configuration_Service :: struct {
	configuration: ^platform.Configuration_Service, // subscribe to its on_did_change_configuration
	models:        ^Model_Service,
	languages:     ^Language_Service,
}

@(private = "file")
overrides_of :: proc(s: ^Text_Resource_Configuration_Service, resource: Maybe(base.Uri), position: Maybe(Position)) -> platform.Configuration_Overrides {
	uri, ok := resource.?
	if !ok do return {}
	if model := model_service_get_model(s.models, uri); model != nil {
		p, has_position := position.?
		language_id := text_model_get_language_id_at_position(model, p.line_number, p.column) if has_position else text_model_get_language_id(model)
		return {language_id, resource}
	}
	return {language_service_guess_language_id_by_filepath_or_first_line(s.languages, uri), resource}
}

// `section` "" is everything. Borrowed until the settings change; nil when undefined.
text_resource_configuration_service_get_value :: proc(
	s: ^Text_Resource_Configuration_Service,
	resource: Maybe(base.Uri),
	section := "",
	position: Maybe(Position) = nil,
) -> base.Js_Value {
	return platform.configuration_service_get_value(s.configuration, section, overrides_of(s, resource, position))
}

// Use the temp allocator, see platform.configuration_service_inspect.
text_resource_configuration_service_inspect :: proc(
	s: ^Text_Resource_Configuration_Service,
	resource: Maybe(base.Uri),
	position: Maybe(Position),
	section: string,
	allocator := context.temp_allocator,
) -> platform.Configuration_Value {
	o := overrides_of(s, resource, position)
	return platform.configuration_service_inspect(s.configuration, section, {override_identifier = o.override_identifier, resource = o.resource}, allocator)
}

// Whether the value of the section changed for the document.
text_resource_configuration_service_is_affected :: proc(
	s: ^Text_Resource_Configuration_Service,
	e: ^platform.Configuration_Change_Event,
	resource: Maybe(base.Uri),
	section: string,
) -> bool {
	return platform.configuration_change_event_affects_configuration(e, section, overrides_of(s, resource, nil))
}

// `ITextResourcePropertiesService.getEOL`: the line ending for new files. Borrowed until the settings change.
get_eol_for_resource :: proc(configuration: ^platform.Configuration_Service, resource: Maybe(base.Uri), language := "") -> string {
	eol := platform.configuration_service_get_string(configuration, "files.eol", "", {language, resource})
	if eol != "" && eol != "auto" do return eol
	return "\r\n" if base.IS_WINDOWS else "\n"
}
