// Ported from vscode/src/vs/editor/contrib/sectionHeaders/browser/sectionHeaders.ts (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:regex"

SECTION_HEADER_DETECTOR_ID :: "editor.sectionHeaderDetector"

@(private = "file")
Section_Header_Detector :: struct {
	editor:         ^eb.Code_Editor,
	options:        Maybe(ec.Find_Section_Header_Options),
	find_mark:      bool,
	find_region:    bool,
	decoration_ids: []string, // owned; the ids belong to the model
	scheduler:      base.Run_Once_Scheduler,
	promise:        ^base.Promise([]ec.Section_Header),
	on_result:      base.Disposable,
	version_id:     int, // of the text that `promise` searches
	store:          base.Disposable_Store,
}

// Compiled `editor.minimap.markSectionHeaderRegex` settings. A running job may use one at any time, so they are never freed.
@(private = "file")
mark_regexes: map[string]^regex.Program

@(private = "file")
mark_regex :: proc(source: string) -> ^regex.Program {
	if program, ok := mark_regexes[source]; ok do return program
	if mark_regexes.allocator.procedure == nil do mark_regexes.allocator = editing_heap()
	program := ec.section_header_mark_regex_compile(base.string_to_utf16(source, context.temp_allocator), editing_heap())
	mark_regexes[base.text_clone(source, editing_heap())] = program
	return program
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	d := new(Section_Header_Detector, editing_heap())
	d.editor = editor
	d.store.items.allocator = editing_heap()
	create_options(d)
	base.run_once_scheduler_init(&d.scheduler, d, find, 250)

	base.store_add(&d.store, base.subscribe(&editor.on_did_change_model, d, proc(data: rawptr, _: ec.Model_Changed_Event) {
		d := cast(^Section_Header_Detector)data
		forget_decorations(d)
		restart(d)
	}))
	base.store_add(&d.store, base.subscribe(&editor.on_did_change_model_language, d, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {
		restart(cast(^Section_Header_Detector)data)
	}))
	if service := editing_language_configuration_service(editor.services); service != nil {
		base.store_add(&d.store, base.subscribe(&service.on_did_change, d, proc(data: rawptr, e: ec.Language_Configuration_Service_Change_Event) {
			d := cast(^Section_Header_Detector)data
			model := eb.code_editor_get_model(d.editor)
			if model == nil do return
			if ec.language_configuration_service_change_event_affects(e, ec.text_model_get_language_id(model)) do restart(d)
		}))
	}
	base.store_add(&d.store, base.subscribe(&editor.on_did_change_configuration, d, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		d := cast(^Section_Header_Detector)data
		if d.options != nil && !e.values[.Minimap] do return
		create_options(d)
		// Remove any links (for the getting disabled case)
		update_decorations(d, nil)
		// Stop any computation (for the getting disabled case)
		stop(d)
		// Start computing (for the getting enabled case)
		base.run_once_scheduler_schedule(&d.scheduler, 0)
	}))
	base.store_add(&d.store, base.subscribe(&editor.on_did_change_model_content, d, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		base.run_once_scheduler_schedule(&(cast(^Section_Header_Detector)data).scheduler)
	}))
	base.store_add(&d.store, base.subscribe(&editor.on_did_change_model_tokens, d, proc(data: rawptr, _: ec.Model_Tokens_Changed_Event) {
		d := cast(^Section_Header_Detector)data
		if !base.run_once_scheduler_is_scheduled(&d.scheduler) do base.run_once_scheduler_schedule(&d.scheduler, 1000)
	}))
	base.run_once_scheduler_schedule(&d.scheduler, 0)

	return {data = d, dispose = proc(data: rawptr) {
		d := cast(^Section_Header_Detector)data
		base.store_destroy(&d.store)
		stop(d)
		base.run_once_scheduler_destroy(&d.scheduler)
		eb.code_editor_remove_decorations(d.editor, d.decoration_ids)
		forget_decorations(d)
		free(d, editing_heap())
	}}
}

@(private = "file")
restart :: proc(d: ^Section_Header_Detector) {
	create_options(d)
	stop(d)
	base.run_once_scheduler_schedule(&d.scheduler, 0)
}

@(private = "file")
create_options :: proc(d: ^Section_Header_Detector) {
	d.options = nil
	model := eb.code_editor_get_model(d.editor)
	if model == nil do return
	language_id := ec.text_model_get_language_id(model)
	if language_id == "" do return
	config := ec.language_configuration_service_get_language_configuration(model.language_configuration, language_id)
	comments, has_comments := config.comments.?
	markers, has_markers := config.folding_rules.markers.?
	if !has_comments && !has_markers do return
	minimap := eb.code_editor_get_options(d.editor).minimap
	d.find_mark = minimap.show_mark_section_headers
	d.find_region = minimap.show_region_section_headers
	d.options = ec.Find_Section_Header_Options{
		region_marker             = ec.lazy_reg_exp_program(markers.start) if has_markers && d.find_region else nil,
		mark_section_header_regex = mark_regex(minimap.mark_section_header_regex) if d.find_mark else nil,
		block_comment_start_token = comments.block_comment_start_token,
		block_comment_end_token   = comments.block_comment_end_token,
	}
}

@(private = "file")
find :: proc(data: rawptr) {
	d := cast(^Section_Header_Detector)data
	model := eb.code_editor_get_model(d.editor)
	options, has_options := d.options.?
	if model == nil || !has_options || (!d.find_mark && !d.find_region) do return
	if ec.text_model_is_disposed(model) || ec.text_model_is_too_large_for_syncing(model) do return
	drop_promise(d) // an older version of the text: its result would be ignored
	d.version_id = ec.text_model_get_version_id(model)
	d.promise = ec.editor_worker_find_section_headers(model, options)
	d.on_result = base.promise_then(d.promise, d, proc(data: rawptr, headers: []ec.Section_Header, err: base.Error) {
		d := cast(^Section_Header_Detector)data
		if err != nil {
			base.on_unexpected_error(err)
			return
		}
		model := eb.code_editor_get_model(d.editor)
		if model == nil || ec.text_model_is_disposed(model) || ec.text_model_get_version_id(model) != d.version_id {
			// model changed in the meantime
			return
		}
		update_decorations(d, headers)
	})
}

@(private = "file")
is_shown :: proc(model: ^ec.Text_Model, header: ec.Section_Header) -> bool {
	if !header.should_be_in_comments do return true
	range := ec.text_model_validate_range(model, header.range)
	tokens := ec.tokenization_text_model_part_get_line_tokens(model.tokenization, range.start_line_number)
	index := ec.line_tokens_find_token_index_at_offset(tokens, range.start_column - 1)
	language_id := ec.text_model_get_language_id_at_position(model, range.start_line_number, range.start_column)
	return ec.line_tokens_get_language_id(tokens, index) == language_id && ec.line_tokens_get_standard_token_type(tokens, index) == .Comment
}

@(private = "file")
update_decorations :: proc(d: ^Section_Header_Detector, headers: []ec.Section_Header) {
	model := eb.code_editor_get_model(d.editor)
	if model == nil {
		forget_decorations(d)
		return
	}
	new_decorations := make([dynamic]ec.Model_Delta_Decoration, context.temp_allocator)
	for header in headers {
		// Remove all section headers that should be in comments and are not in comments
		if !is_shown(model, header) do continue
		minimap := ec.Model_Decoration_Minimap_Options{
			position             = .Inline,
			section_header_style = .Underlined if header.has_separator_line else .Normal,
			section_header_text  = base.utf16_to_string(header.text, context.temp_allocator),
		}
		append(&new_decorations, ec.Model_Delta_Decoration{header.range, ec.model_decoration_options_create_dynamic({
			description              = "section-header",
			stickiness               = .Grows_Only_When_Typing_After,
			collapse_on_replace_edit = true,
			minimap                  = &minimap,
		})})
	}
	ids := eb.code_editor_delta_decorations(d.editor, d.decoration_ids, new_decorations[:], editing_heap())
	for decoration in new_decorations do ec.model_decoration_options_release(decoration.options)
	forget_decorations(d)
	d.decoration_ids = ids
}

@(private = "file")
forget_decorations :: proc(d: ^Section_Header_Detector) {
	delete(d.decoration_ids, editing_heap())
	d.decoration_ids = nil
}

@(private = "file")
drop_promise :: proc(d: ^Section_Header_Detector) {
	if d.promise == nil do return
	base.dispose(&d.on_result)
	base.promise_cancel(d.promise)
	base.promise_release(d.promise)
	d.promise = nil
}

@(private = "file")
stop :: proc(d: ^Section_Header_Detector) {
	base.run_once_scheduler_cancel(&d.scheduler)
	drop_promise(d)
}

register_section_headers :: proc() {
	eb.register_editor_contribution(SECTION_HEADER_DETECTOR_ID, create, .After_First_Render)
}
