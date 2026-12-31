// Ported from vscode/src/vs/editor/contrib/dropOrPasteInto/browser/{dropIntoEditorController.ts,dropIntoEditorContribution.ts} (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

DROP_INTO_EDITOR_CONTROLLER_ID :: "editor.contrib.dropIntoEditorController"
CHANGE_DROP_TYPE_COMMAND_ID :: "editor.changeDropType"
DROP_AS_PREFERENCE_CONFIG :: "editor.dropIntoEditor.preferences"

DROP_WIDGET_VISIBLE := platform.Raw_Context_Key {
	key           = "dropWidgetVisible",
	default_value = false,
	description   = "Whether the drop widget is showing",
}

Drop_Into_Editor_Controller :: struct {
	editor:           ^eb.Code_Editor,
	progress_manager: Inline_Progress_Manager,
	widget_manager:   Post_Edit_Widget_Manager,
	listener:         base.Disposable,
}

// Lives until nothing refers to it any more. `is_finished` comes first: then only the references count.
@(private = "file")
Drop_Operation :: struct {
	refs:          int,
	is_finished:   bool,
	controller:    ^Drop_Into_Editor_Controller,
	model:         ^ec.Text_Model,
	position:      ec.Position,
	data_transfer: base.VS_Data_Transfer,
	cts:           ^base.Cancellation_Token_Source,
	state:         ^Editor_State_Cancellation_Token_Source,
	on_cancel:     base.Disposable, // of the state
	on_abort:      base.Disposable, // of cts
	progress:      int,
}

@(private = "file")
current_operation: ^Drop_Operation // of all editors

@(private = "file")
configure_default_action: ^base.Action

// Offered below the edits. Borrowed forever; nil removes it.
drop_into_editor_controller_set_configure_default_action :: proc(action: ^base.Action) {configure_default_action = action}

drop_into_editor_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Drop_Into_Editor_Controller {
	return cast(^Drop_Into_Editor_Controller)eb.code_editor_get_contribution(editor, DROP_INTO_EDITOR_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Drop_Into_Editor_Controller, editing_heap())
	c.editor = editor
	inline_progress_manager_init(&c.progress_manager, "dropIntoEditor", editor)
	post_edit_widget_manager_init(
		&c.widget_manager, "dropIntoEditor", editor, DROP_WIDGET_VISIBLE, CHANGE_DROP_TYPE_COMMAND_ID, "Show drop options...",
		proc() -> ^base.Action {return configure_default_action},
		&c.progress_manager,
	)
	c.listener = base.subscribe(&editor.on_drop_into_editor, c, on_drop_into_editor)
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Drop_Into_Editor_Controller)data
		if current_operation != nil && current_operation.controller == c do operation_cancel(current_operation)
		base.dispose(&c.listener)
		post_edit_widget_manager_destroy(&c.widget_manager)
		inline_progress_manager_destroy(&c.progress_manager)
		free(c, editing_heap())
	}}
}

drop_into_editor_controller_clear_widgets :: proc(c: ^Drop_Into_Editor_Controller) {post_edit_widget_manager_clear(&c.widget_manager)}

drop_into_editor_controller_change_drop_type :: proc(c: ^Drop_Into_Editor_Controller) {post_edit_widget_manager_try_show_selector(&c.widget_manager)}

@(private = "file")
operation_release :: proc(op: ^Drop_Operation) {
	op.refs -= 1
	if op.refs > 0 do return
	base.vs_data_transfer_destroy(&op.data_transfer)
	base.cancellation_token_source_destroy(op.cts)
	free(op, editing_heap())
}

@(private = "file")
operation_finish :: proc(op: ^Drop_Operation) {
	if op.is_finished do return
	op.is_finished = true
	if current_operation == op do current_operation = nil
	base.dispose(&op.on_cancel)
	base.dispose(&op.on_abort)
	if op.state != nil do editor_state_cancellation_token_source_destroy(op.state)
	op.state = nil
	inline_progress_manager_end(&op.controller.progress_manager, op.progress)
	op.controller = nil
	operation_release(op)
}

@(private = "file")
operation_cancel :: proc(op: ^Drop_Operation) {
	op.refs += 1
	defer operation_release(op)
	base.cancellation_token_source_cancel(op.cts)
	operation_finish(op)
}

@(private = "file")
on_drop_into_editor :: proc(data: rawptr, e: eb.Drop_Into_Editor_Event) {
	c := cast(^Drop_Into_Editor_Controller)data
	editor := c.editor
	if e.event.transfer == nil || !editing_has_model(editor) do return
	e.is_handled^ = true
	if current_operation != nil do operation_cancel(current_operation)
	eb.code_editor_focus(editor)
	eb.code_editor_set_position(editor, e.position)

	model := eb.code_editor_get_model(editor)
	if model == nil do return
	data_transfer := eb.to_external_vs_data_transfer(e.event.transfer, allocator = editing_heap())
	if base.vs_data_transfer_size(&data_transfer) == 0 {
		base.vs_data_transfer_destroy(&data_transfer)
		return
	}

	op := new(Drop_Operation, editing_heap())
	op.refs = 2 // one for this procedure
	defer operation_release(op)
	op.controller, op.model, op.position, op.data_transfer = c, model, e.position, data_transfer
	op.cts = base.cancellation_token_source_create()
	op.state = editor_state_cancellation_token_source_create(editor, {.Value}, nil, base.cancellation_token_source_token(op.cts))
	token := editor_state_cancellation_token_source_token(op.state)
	cancel :: proc(data: rawptr) {operation_cancel(cast(^Drop_Operation)data)}
	op.on_cancel = base.cancellation_token_on_cancellation_requested(token, op, proc(data: rawptr, _: struct{}) {cancel(data)})
	current_operation = op
	op.progress = inline_progress_manager_begin(&c.progress_manager, e.position, "Running drop handlers. Click to cancel", op, cancel)

	features := platform.services_get(editor.services, ec.Language_Features_Service)
	providers := make([dynamic]^ec.Document_Drop_Edit_Provider, context.temp_allocator)
	for p in ec.language_feature_registry_ordered(&features.document_drop_edit_provider, model, allocator = context.temp_allocator) {
		matches := p.drop_mime_types == nil // Keep all providers that don't specify mime types
		for mime in p.drop_mime_types do matches ||= base.vs_data_transfer_matches(&op.data_transfer, mime)
		if matches do append(&providers, p)
	}
	op.refs += 1
	collector := post_edit_collector_create(len(providers), nil, op, after_edits)
	for p, i in providers {
		if op.is_finished do break
		post_edit_collector_add_drop(collector, i, p.provide_document_drop_edits(p.data, model, e.position, &op.data_transfer, token))
	}
	post_edit_collector_end(collector)
}

// Takes over the session.
@(private = "file")
after_edits :: proc(data: rawptr, session: ^Post_Edit_Session) {
	op := cast(^Drop_Operation)data
	defer operation_release(op)
	if op.is_finished || len(session.edits) == 0 {
		post_edit_session_release(session)
		operation_finish(op)
		return
	}
	c := op.controller
	// The edit changes the state of the editor
	base.dispose(&op.on_cancel)
	token := base.cancellation_token_source_token(op.cts)
	op.on_abort = base.cancellation_token_on_cancellation_requested(token, op, proc(data: rawptr, _: struct{}) {operation_finish(cast(^Drop_Operation)data)})
	can_show_widget := eb.code_editor_get_options(c.editor).drop_into_editor.show_drop_selector == .After_Drop
	active := post_edit_get_initial_active_index(c.editor.services, DROP_AS_PREFERENCE_CONFIG, op.model, session.edits)
	op.refs += 1
	post_edit_widget_manager_apply(&c.widget_manager, {ec.range_from_positions(op.position)}, session, active, can_show_widget, token, op, proc(data: rawptr, _: bool) {
		op := cast(^Drop_Operation)data
		operation_finish(op)
		operation_release(op)
	})
}

register_drop_or_paste_into :: proc() {
	register_copy_paste()

	platform.register_raw_context_keys(&DROP_WIDGET_VISIBLE)
	eb.register_editor_contribution(DROP_INTO_EDITOR_CONTROLLER_ID, create, .Before_First_Interaction)
	register_default_drop_providers()

	is_visible := platform.raw_context_key_expr(DROP_WIDGET_VISIBLE)
	eb.register_editor_command({
		id           = CHANGE_DROP_TYPE_COMMAND_ID,
		precondition = is_visible,
		kb_opts      = {{primary = editing_key({.Ctrl_Cmd}, .Period), weight = EDITING_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := drop_into_editor_controller_get(editor); c != nil do drop_into_editor_controller_change_drop_type(c)
		return nil
	})
	eb.register_editor_command({
		id           = "editor.hideDropWidget",
		precondition = is_visible,
		kb_opts      = {{primary = editing_key({}, .Escape), weight = EDITING_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := drop_into_editor_controller_get(editor); c != nil do drop_into_editor_controller_clear_widgets(c)
		return nil
	})
}
