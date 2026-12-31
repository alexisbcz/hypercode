// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/common.ts (MIT)
// and vscode/src/vs/workbench/api/common/extHostTypeConverters.ts (MIT)
// Workspace edits of the protocol as edits of the editor.
package editor_lsp

import "base:runtime"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private)
text_edits_from_lsp :: proc(q: ^Query, edits: Maybe([]lsp.Text_Edit)) -> []ec.Languages_Text_Edit {
	list := edits.? or_else nil
	if list == nil do return nil
	result := make([]ec.Languages_Text_Edit, len(list), q.allocator)
	for edit, i in list do result[i] = {range = query_range(q, edit.range), text = base.string_to_utf16(edit.new_text, q.allocator)}
	return result
}

// The result borrows nothing from `edit`: everything comes from q.allocator. ok is false if a URI is malformed: half of an edit must
// not be applied.
//
// Every text edit of an open document carries the version that it was computed for, so that it is refused when the document
// has changed since. (Without a version from the server: the one of the request for its document, and the current one for
// others.) Files that the same edit creates or moves have none.
@(private)
workspace_edit_from_lsp :: proc(q: ^Query, edit: lsp.Workspace_Edit) -> (entries: []ec.Workspace_Edit_Entry, ok: bool) {
	allocator := q.allocator
	result := make([dynamic]ec.Workspace_Edit_Entry, allocator)
	annotations := edit.change_annotations.? or_else nil

	// A file that exists only after an earlier step of the edit.
	Made :: struct {
		uri:  base.Uri,
		from: Maybe(base.Uri), // where its text is now
	}
	metadata_of :: proc(annotations: []lsp.Map_Entry(lsp.Change_Annotation), id: Maybe(string), allocator: runtime.Allocator) -> Maybe(ec.Workspace_Edit_Metadata) {
		key, has := id.?
		if !has do return nil
		for annotation in annotations do if annotation.key == key {
			return ec.Workspace_Edit_Metadata {
				needs_confirmation = annotation.value.needs_confirmation.? or_else false,
				label = strings.clone(annotation.value.label, allocator),
				description = strings.clone(annotation.value.description.? or_else "", allocator),
			}
		}
		// The server named an annotation that it does not describe: rather ask.
		return ec.Workspace_Edit_Metadata{needs_confirmation = true, label = "Unknown change"}
	}
	version_of :: proc(q: ^Query, uri: base.Uri, server: Maybe(int), made: []Made) -> Maybe(int) {
		for other in made do if base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, other.uri, uri) do return nil
		f := query_features(q)
		model := ec.model_service_get_model(f.models, uri)
		if model == nil do return nil
		if version, has := server.?; has do return version
		if q.uri != "" && base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, q.resource, uri) do return q.version
		return ec.text_model_get_version_id(model)
	}
	text_edit :: proc(q: ^Query, uri: base.Uri, made: []Made, range: lsp.Range, text: string, version: Maybe(int), metadata: Maybe(ec.Workspace_Edit_Metadata)) -> ec.Workspace_Edit_Entry {
		source := uri
		for other in made do if from, has := other.from.?; has && base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, other.uri, uri) do source = from
		return ec.Workspace_Text_Edit {
			resource = uri,
			text_edit = {range = query_range_in(q, source, range), text = base.string_to_utf16(text, q.allocator)},
			version_id = version,
			metadata = metadata,
		}
	}

	made := make([dynamic]Made, allocator)
	changes, has_document_changes := edit.document_changes.?
	if !has_document_changes {
		for entry in edit.changes.? or_else nil {
			uri := parse_uri(entry.key, allocator) or_return
			version := version_of(q, uri, nil, nil)
			for item in entry.value do append(&result, text_edit(q, uri, made[:], item.range, item.new_text, version, nil))
		}
		return result[:], true
	}

	for change in changes {
		switch c in change {
		case lsp.Text_Document_Edit:
			uri := parse_uri(c.text_document.uri, allocator) or_return
			version := version_of(q, uri, c.text_document.version, made[:])
			for any_edit in c.edits do switch item in any_edit {
			case lsp.Text_Edit: append(&result, text_edit(q, uri, made[:], item.range, item.new_text, version, nil))
			case lsp.Annotated_Text_Edit: append(&result, text_edit(q, uri, made[:], item.range, item.new_text, version, metadata_of(annotations, item.annotation_id, allocator)))
			}
		case lsp.Create_File:
			uri := parse_uri(c.uri, allocator) or_return
			options := c.options.? or_else {}
			append(&made, Made{uri, nil})
			append(&result, ec.Workspace_File_Edit {
				new_resource = uri,
				options = ec.Workspace_File_Edit_Options{overwrite = options.overwrite.? or_else false, ignore_if_exists = options.ignore_if_exists.? or_else false},
				metadata = metadata_of(annotations, c.annotation_id, allocator),
			})
		case lsp.Rename_File:
			old := parse_uri(c.old_uri, allocator) or_return
			uri := parse_uri(c.new_uri, allocator) or_return
			options := c.options.? or_else {}
			append(&made, Made{uri, old})
			append(&result, ec.Workspace_File_Edit {
				old_resource = old,
				new_resource = uri,
				options = ec.Workspace_File_Edit_Options{overwrite = options.overwrite.? or_else false, ignore_if_exists = options.ignore_if_exists.? or_else false},
				metadata = metadata_of(annotations, c.annotation_id, allocator),
			})
		case lsp.Delete_File:
			uri := parse_uri(c.uri, allocator) or_return
			options := c.options.? or_else {}
			append(&result, ec.Workspace_File_Edit {
				old_resource = uri,
				options = ec.Workspace_File_Edit_Options{recursive = options.recursive.? or_else false, ignore_if_not_exists = options.ignore_if_not_exists.? or_else false},
				metadata = metadata_of(annotations, c.annotation_id, allocator),
			})
		}
	}
	return result[:], true
}

// For an edit whose owner may go away. ok is false when it cannot be copied, which does not happen for decoded edits.
@(private)
workspace_edit_clone :: proc(edit: lsp.Workspace_Edit, allocator: runtime.Allocator) -> (result: lsp.Workspace_Edit, ok: bool) {
	borrowed := edit
	js := base.js_value_clone(lsp.workspace_edit_to_js(&borrowed, allocator), allocator)
	decoder := lsp.Decoder{allocator = allocator}
	ok = lsp.workspace_edit_from_js(&decoder, js, &result)
	return
}

@(private)
Converted_Edit :: struct {
	edits:        []ec.Workspace_Edit_Entry,
	is_malformed: bool,
}

@(private)
MALFORMED_EDIT :: "The edit of the language server is malformed"

// Converts an edit that did not come as the answer of a provider: what the server wants to have applied, or its answer to a
// planned file operation. `edit` is copied. The promise holds the result.
@(private)
convert_workspace_edit :: proc(f: ^Features, edit: lsp.Workspace_Edit, token: base.Cancellation_Token) -> ^base.Promise(Converted_Edit) {
	q := query_create(f.own, nil, token)
	copied, copied_ok := workspace_edit_clone(edit, q.allocator)
	if !copied_ok {
		query_drop(q)
		return base.promise_resolved(Converted_Edit{is_malformed = true})
	}
	return query_convert(q, base.promise_resolved(copied), Converted_Edit, proc(q: ^Query, answer: lsp.Workspace_Edit) -> Converted_Edit {
		edits, ok := workspace_edit_from_lsp(q, answer)
		return {edits, !ok}
	}, .Empty_If_Modified)
}
