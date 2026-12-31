// Ported from vscode/src/vs/editor/contrib/unusualLineTerminators/browser/unusualLineTerminators.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

UNUSUAL_LINE_TERMINATORS_DETECTOR_ID :: "editor.contrib.unusualLineTerminatorsDetector"

@(private = "file")
IGNORE_PROPERTY :: "ignoreUnusualLineTerminators"

@(private = "file")
Unusual_Line_Terminators_Detector :: struct {
	editor:     ^eb.Code_Editor,
	config:     ec.Unusual_Line_Terminators,
	// While the dialog is shown. It is async; avoid spamming the user.
	dialog:     ^base.Promise(platform.Confirmation_Result),
	on_answer:  base.Disposable,
	dialog_uri: base.Uri, // owned: the document it asks about
	store:      base.Disposable_Store,
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	d := new(Unusual_Line_Terminators_Detector, editing_heap())
	d.editor = editor
	d.store.items.allocator = editing_heap()
	d.config = eb.code_editor_get_options(editor).unusual_line_terminators
	base.store_add(&d.store, base.subscribe(&editor.on_did_change_configuration, d, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		d := cast(^Unusual_Line_Terminators_Detector)data
		if !e.values[.Unusual_Line_Terminators] do return
		d.config = eb.code_editor_get_options(d.editor).unusual_line_terminators
		check(d)
	}))
	base.store_add(&d.store, base.subscribe(&editor.on_did_change_model, d, proc(data: rawptr, _: ec.Model_Changed_Event) {
		check(cast(^Unusual_Line_Terminators_Detector)data)
	}))
	base.store_add(&d.store, base.subscribe(&editor.on_did_change_model_content, d, proc(data: rawptr, e: ec.Model_Content_Changed_Event) {
		// skip checking in case of undoing
		if !e.is_undoing do check(cast(^Unusual_Line_Terminators_Detector)data)
	}))
	check(d)
	return {data = d, dispose = proc(data: rawptr) {
		d := cast(^Unusual_Line_Terminators_Detector)data
		base.store_destroy(&d.store)
		end_dialog(d)
		free(d, editing_heap())
	}}
}

@(private = "file")
end_dialog :: proc(d: ^Unusual_Line_Terminators_Detector) {
	if d.dialog == nil do return
	base.dispose(&d.on_answer)
	base.promise_release(d.dialog)
	d.dialog = nil
	base.uri_destroy(d.dialog_uri, editing_heap())
	d.dialog_uri = {}
}

@(private = "file")
remove_terminators :: proc(d: ^Unusual_Line_Terminators_Detector, model: ^ec.Text_Model) {
	ec.text_model_remove_unusual_line_terminators(model, eb.code_editor_get_selections(d.editor, context.temp_allocator))
}

@(private = "file")
check :: proc(d: ^Unusual_Line_Terminators_Detector) {
	if d.config == .Off do return
	model := eb.code_editor_get_model(d.editor)
	if model == nil || !ec.text_model_might_contain_unusual_line_terminators(model) do return
	code_editors := platform.services_get(d.editor.services, eb.Code_Editor_Service)
	// this model should be ignored
	if ignore, ok := eb.code_editor_service_get_model_property(code_editors, model.uri, IGNORE_PROPERTY).(bool); ok && ignore do return
	// read only editor => sorry!
	if eb.code_editor_get_options(d.editor).read_only do return
	if d.config == .Auto {
		// just do it!
		remove_terminators(d, model)
		return
	}
	service := d.editor.services.dialog
	if d.dialog != nil || service == nil do return

	d.dialog = service.confirm(service.data, {
		title          = "Unusual Line Terminators",
		message        = "Detected unusual line terminators",
		detail         = fmt.tprintf("The file '%s' contains one or more unusual line terminator characters, like Line Separator (LS) or Paragraph Separator (PS).\n\nIt is recommended to remove them from the file. This can be configured via `editor.unusualLineTerminators`.", base.resources_basename(model.uri)),
		primary_button = "&&Remove Unusual Line Terminators",
		cancel_button  = "Ignore",
	})
	if d.dialog == nil do return
	d.dialog_uri = base.uri_clone(model.uri, editing_heap())
	d.on_answer = base.promise_then(d.dialog, d, proc(data: rawptr, result: platform.Confirmation_Result, err: base.Error) {
		d := cast(^Unusual_Line_Terminators_Detector)data
		defer end_dialog(d)
		if err != nil {
			base.on_unexpected_error(err)
			return
		}
		if !result.confirmed {
			// this model should be ignored
			code_editors := platform.services_get(d.editor.services, eb.Code_Editor_Service)
			eb.code_editor_service_set_model_property(code_editors, d.dialog_uri, IGNORE_PROPERTY, true)
			return
		}
		// The document may have been closed while the question was open
		if models := platform.services_get(d.editor.services, ec.Model_Service); models != nil {
			if asked := ec.model_service_get_model(models, d.dialog_uri); asked != nil do remove_terminators(d, asked)
		}
	})
}

register_unusual_line_terminators :: proc() {
	eb.register_editor_contribution(UNUSUAL_LINE_TERMINATORS_DETECTOR_ID, create, .After_First_Render)
}
