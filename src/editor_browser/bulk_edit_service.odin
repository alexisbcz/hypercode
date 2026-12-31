// Ported from vscode/src/vs/editor/browser/services/bulkEditService.ts (MIT)
//
// The interface; the application implements it and registers it with platform.services_set. `ResourceTextEdit`, `ResourceFileEdit`
// and custom edits are the variants of ec.Workspace_Edit_Entry, so upstream's conversions between them are not needed.
package editor_browser

import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

Bulk_Edit_Options :: struct {
	editor:                   ^Code_Editor, // nil = none, like all fields here
	progress:                 Maybe(platform.Progress_Reporter),
	token:                    base.Cancellation_Token,
	show_preview:             bool,
	label:                    string,
	code:                     string,
	quotable_label:           string,
	undo_redo_source:         ^platform.Undo_Redo_Source,
	undo_redo_group_id:       int,
	undo_stop_before:         Maybe(bool),
	undo_stop_after:          Maybe(bool),
	confirm_before_undo:      bool,
	respect_auto_save_config: bool,
	reason:                   ^ec.Text_Model_Edit_Source,
}

Bulk_Edit_Step :: struct {
	edits:            []ec.Workspace_Edit_Entry,
	undo_stop_before: Maybe(bool),
	undo_stop_after:  Maybe(bool),
}

Bulk_Edit_Result :: struct {
	aria_summary: string,
	is_applied:   bool,
}

// Resolves with the edits that the user chose. The arguments are borrowed for the call, the result belongs to the promise.
Bulk_Edit_Preview_Handler :: struct {
	data: rawptr,
	call: proc(data: rawptr, edits: []ec.Workspace_Edit_Entry, options: Bulk_Edit_Options) -> ^base.Promise([]ec.Workspace_Edit_Entry),
}

// Edits and options are borrowed for the call; an implementation copies what it needs later. Callers get a promise reference.
Bulk_Edit_Service :: struct {
	data:                rawptr,
	has_preview_handler: proc(data: rawptr) -> bool,
	set_preview_handler: proc(data: rawptr, handler: Bulk_Edit_Preview_Handler) -> base.Disposable,
	apply:               proc(data: rawptr, edits: []ec.Workspace_Edit_Entry, options: Bulk_Edit_Options) -> ^base.Promise(Bulk_Edit_Result),
	apply_sequence:      proc(data: rawptr, steps: []Bulk_Edit_Step, options: Bulk_Edit_Options) -> ^base.Promise(Bulk_Edit_Result), // may be nil
}
