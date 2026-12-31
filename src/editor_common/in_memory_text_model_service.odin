// Ported from vscode/src/vs/editor/common/services/inMemoryTextModelService.ts (MIT)
package editor_common

import "base:runtime"
import "core:strings"

import "hc:base"

// Finds documents that are already open in the model service and creates documents in memory. It never loads files.
In_Memory_Text_Model_Service :: struct {
	model_service: ^Model_Service,
	entries:       map[string]^In_Memory_Entry, // by uri
	allocator:     runtime.Allocator,
}

@(private)
In_Memory_Entry :: struct {
	using resolved: Resolved_Text_Editor_Model, // first: the references point to it
	service:        ^In_Memory_Text_Model_Service, // nil when the model is gone and the entry is no longer in the map
	key:            string, // owned
	refs:           int,
	owns_model:     bool,
	on_gone:        base.Disposable,
	allocator:      runtime.Allocator,
}

in_memory_text_model_service_create :: proc(model_service: ^Model_Service, allocator := context.allocator) -> ^In_Memory_Text_Model_Service {
	s := new(In_Memory_Text_Model_Service, allocator)
	s.model_service, s.allocator = model_service, allocator
	s.entries.allocator = allocator
	return s
}

// All references must have been given up.
in_memory_text_model_service_destroy :: proc(s: ^In_Memory_Text_Model_Service) {
	if s == nil do return
	assert(len(s.entries) == 0)
	delete(s.entries)
	free(s, s.allocator)
}

// The interface; valid as long as the service.
in_memory_text_model_service_as_text_model_service :: proc(s: ^In_Memory_Text_Model_Service) -> Text_Model_Service {
	return {
		data = s,
		create_model_reference = proc(data: rawptr, resource: base.Uri) -> ^base.Promise(^Resolved_Text_Editor_Model) {
			return acquire(cast(^In_Memory_Text_Model_Service)data, resource, nil, nil, false)
		},
		create_synthetic_document = proc(data: rawptr, value: Text_Model_Source, language_selection: Language_Id_Or_Selection) -> ^base.Promise(^Resolved_Text_Editor_Model) {
			uuid := base.generate_uuid(context.temp_allocator)
			resource := base.Uri{scheme = "inmemory", path = strings.concatenate({"/synthetic/", uuid}, context.temp_allocator)}
			return acquire(cast(^In_Memory_Text_Model_Service)data, resource, value, language_selection, true)
		},
		register_text_model_content_provider = proc(data: rawptr, scheme: string, provider: Text_Model_Content_Provider) -> base.Disposable {
			return {}
		},
		can_handle_resource = proc(data: rawptr, resource: base.Uri) -> bool {
			return false
		},
	}
}

@(private = "file")
acquire :: proc(
	s: ^In_Memory_Text_Model_Service,
	resource: base.Uri,
	value: Text_Model_Source,
	language_selection: Language_Id_Or_Selection,
	create: bool,
) -> ^base.Promise(^Resolved_Text_Editor_Model) {
	key := base.uri_to_string(resource, allocator = context.temp_allocator)
	entry, found := s.entries[key]
	if !found {
		// The entry must exist before the model is created, because listeners of the model service may ask for it.
		entry = new(In_Memory_Entry, s.allocator)
		entry.service, entry.allocator, entry.owns_model = s, s.allocator, create
		entry.key = strings.clone(key, s.allocator)
		s.entries[entry.key] = entry
	}
	entry.refs += 1
	if entry.text_editor_model == nil {
		model := model_service_get_model(s.model_service, resource)
		if model == nil && create do model = model_service_create_model(s.model_service, value, language_selection, resource)
		if model == nil {
			release(entry)
			return base.promise_rejected(^Resolved_Text_Editor_Model, base.error_create("Model not found"))
		}
		if entry.text_editor_model == nil {
			entry.text_editor_model = model
			entry.on_gone = base.subscribe(&model.on_will_dispose, entry, on_model_gone)
		}
	}
	return base.promise_resolved(&entry.resolved, proc(value: ^Resolved_Text_Editor_Model) {release(cast(^In_Memory_Entry)value)})
}

// Someone else destroys the model.
@(private = "file")
on_model_gone :: proc(data: rawptr, _: struct{}) {
	entry := cast(^In_Memory_Entry)data
	base.fire(&entry.on_will_dispose, struct{}{})
	base.dispose(&entry.on_gone)
	entry.text_editor_model = nil
	delete_key(&entry.service.entries, entry.key)
	entry.service = nil
}

@(private = "file")
release :: proc(entry: ^In_Memory_Entry) {
	entry.refs -= 1
	if entry.refs > 0 do return
	if entry.service != nil do delete_key(&entry.service.entries, entry.key)
	if entry.text_editor_model != nil {
		base.fire(&entry.on_will_dispose, struct{}{})
		base.dispose(&entry.on_gone)
		if entry.owns_model do text_model_destroy(entry.text_editor_model)
	}
	base.emitter_destroy(&entry.on_will_dispose)
	delete(entry.key, entry.allocator)
	free(entry, entry.allocator)
}
