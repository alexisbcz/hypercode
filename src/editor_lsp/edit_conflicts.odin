// Ported from vscode/src/vs/workbench/contrib/bulkEdit/browser/conflicts.ts (MIT)
// For a preview of a workspace edit: notices when one of its files changes while the user looks at it.
package editor_lsp

import "base:runtime"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

Edit_Conflict_Detector :: struct {
	models:          ^ec.Model_Service,
	resources:       base.Resource_Set,
	conflicts:       base.Resource_Set,
	watched:         [dynamic]^Watched_Model,
	store:           base.Disposable_Store,
	on_did_conflict: base.Emitter(struct{}),
}

@(private = "file")
Watched_Model :: struct {
	detector: ^Edit_Conflict_Detector,
	model:    ^ec.Text_Model, // not used once the model is gone: it has no events then
	change:   base.Disposable,
}

// Owned by the caller; `edits` are borrowed for the call. Conflicts that exist already are in the list, without an event.
edit_conflict_detector_create :: proc(edits: []ec.Workspace_Edit_Entry, models: ^ec.Model_Service, files: ^platform.File_Service) -> ^Edit_Conflict_Detector {
	context.allocator = heap()
	d := new(Edit_Conflict_Detector, heap())
	d.models = models
	d.watched.allocator = heap()
	for entry in edits do switch e in entry {
	case ec.Workspace_Text_Edit:
		base.resource_set_add(&d.resources, e.resource)
		if expected, ok := e.version_id.?; ok {
			model := ec.model_service_get_model(models, e.resource)
			if model != nil && ec.text_model_get_version_id(model) != expected do base.resource_set_add(&d.conflicts, e.resource)
		}
	case ec.Workspace_File_Edit:
		if uri, has_new := e.new_resource.?; has_new do base.resource_set_add(&d.resources, uri)
		else if old, has_old := e.old_resource.?; has_old do base.resource_set_add(&d.resources, old)
	case ec.Custom_Edit:
		base.resource_set_add(&d.resources, e.resource)
	}

	if files != nil {
		base.store_add(&d.store, base.subscribe(&files.on_did_files_change, d, proc(data: rawptr, event: ^platform.File_Changes_Event) {
			self := cast(^Edit_Conflict_Detector)data
			cursor: base.Js_Map_Cursor
			for uri in base.resource_set_next(&self.resources, &cursor) {
				// Models have a better check.
				if ec.model_service_get_model(self.models, uri) != nil || !platform.file_changes_event_contains(event, uri) do continue
				add_conflict(self, uri)
				break
			}
		}))
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for model in ec.model_service_get_models(models, context.temp_allocator) {
		if !base.resource_set_has(&d.resources, model.uri) do continue
		w := new(Watched_Model, heap())
		w^ = {detector = d, model = model}
		w.change = base.subscribe(&model.on_did_change_content, w, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
			self := cast(^Watched_Model)data
			add_conflict(self.detector, self.model.uri)
		})
		append(&d.watched, w)
	}
	return d
}

edit_conflict_detector_destroy :: proc(d: ^Edit_Conflict_Detector) {
	if d == nil do return
	base.store_destroy(&d.store)
	for w in d.watched {
		base.dispose(&w.change)
		free(w, heap())
	}
	delete(d.watched)
	base.emitter_destroy(&d.on_did_conflict)
	base.resource_set_destroy(&d.resources)
	base.resource_set_destroy(&d.conflicts)
	free(d, heap())
}

@(private = "file")
add_conflict :: proc(d: ^Edit_Conflict_Detector, uri: base.Uri) {
	context.allocator = heap()
	base.resource_set_add(&d.conflicts, uri)
	base.fire(&d.on_did_conflict, struct{}{})
}

edit_conflict_detector_has_conflicts :: proc(d: ^Edit_Conflict_Detector) -> bool {
	return base.resource_set_len(&d.conflicts) > 0
}

// The array is owned by the caller, its items are borrowed from the detector.
edit_conflict_detector_list :: proc(d: ^Edit_Conflict_Detector, allocator := context.allocator) -> []base.Uri {
	result := make([dynamic]base.Uri, 0, base.resource_set_len(&d.conflicts), allocator)
	cursor: base.Js_Map_Cursor
	for uri in base.resource_set_next(&d.conflicts, &cursor) do append(&result, uri)
	return result[:]
}
