// Ported from vscode/src/vs/platform/dialogs/common/dialogs.ts (MIT)
package platform

import "core:fmt"
import "core:strings"
import "hc:base"

Dialog_Type :: enum u8 {
	None,
	Info,
	Error,
	Question,
	Warning,
}

Dialog_Detail :: union {
	string,
	base.Markdown_String,
}

Dialog_Checkbox :: struct {
	label:   string,
	checked: bool,
}

// Set when the dialog had a checkbox.
Checkbox_Result :: struct {
	checkbox_checked: Maybe(bool),
}

Custom_Dialog_Markdown :: struct {
	markdown:       base.Markdown_String,
	classes:        []string,
	data:           rawptr,
	action_handler: proc(data: rawptr, link: string) -> ^base.Promise(bool), // optional
}

Dialog_Alignment :: enum u8 {
	Horizontal,
	Vertical,
}

Custom_Dialog_Options :: struct {
	button_details:       []string,
	markdown_details:     []Custom_Dialog_Markdown,
	classes:              []string,
	icon:                 Maybe(base.Theme_Icon),
	disable_close_action: bool,
	alignment:            Dialog_Alignment,
}

// Dialog options are borrowed for the duration of the call: implementations copy what they show later.
Base_Dialog_Options :: struct {
	type:     Maybe(Dialog_Type), // see dialog_type_from_severity
	title:    string,
	message:  string,
	detail:   Dialog_Detail,
	checkbox: Maybe(Dialog_Checkbox),
	custom:   bool, // use the dialog drawn by the editor instead of a native one
	options:  Custom_Dialog_Options, // only with `custom`
	token:    base.Cancellation_Token, // cancelling closes the dialog
}

Confirmation :: struct {
	using base_options: Base_Dialog_Options,
	primary_button:     string, // "": "&&Yes", for an input dialog "&&OK"
	cancel_button:      string, // "": "Cancel"
}

Confirmation_Result :: struct {
	using checkbox: Checkbox_Result,
	confirmed:      bool,
}

Input_Element :: struct {
	password:    bool,
	value:       string,
	placeholder: string,
}

Input_Dialog :: struct {
	using confirmation: Confirmation,
	inputs:             []Input_Element,
}

Input_Dialog_Result :: struct {
	using confirmation: Confirmation_Result,
	values:             []string, // borrowed from the promise; empty when cancelled
}

// `run` returns a promise reference, or nil for no result. Use base.promise_resolved for an immediate result.
Prompt_Button :: struct {
	label: string,
	data:  rawptr,
	run:   proc(data: rawptr, checkbox: Checkbox_Result) -> ^base.Promise(base.Js_Value),
}

Prompt_Cancel_Button :: union {
	bool, // true: the default "Cancel"
	string, // a label
	Prompt_Button, // label "" means "Cancel"
}

Prompt :: struct {
	using base_options: Base_Dialog_Options,
	buttons:            []Prompt_Button,
	cancel_button:      Prompt_Cancel_Button,
}

// `result` is borrowed from the promise that delivers this struct.
Prompt_Result :: struct {
	using checkbox: Checkbox_Result,
	result:         base.Js_Value,
}

// `result` is a reference owned by the receiver.
Async_Prompt_Result :: struct {
	using checkbox: Checkbox_Result,
	result:         ^base.Promise(base.Js_Value),
}

Pick_And_Open_Options :: struct {
	force_new_window:       bool,
	default_uri:            Maybe(base.Uri),
	available_file_systems: []string,
}

// Extensions without the leading dot; "*" for all files.
File_Filter :: struct {
	name:       string,
	extensions: []string,
}

Dialog_Label :: struct {
	with_mnemonic:    string,
	without_mnemonic: string,
}

Save_Dialog_Options :: struct {
	title:                  string,
	default_uri:            Maybe(base.Uri),
	filters:                []File_Filter,
	save_label:             Dialog_Label,
	available_file_systems: []string,
}

Open_Dialog_Options :: struct {
	title:                  string,
	default_uri:            Maybe(base.Uri),
	open_label:             Dialog_Label,
	can_select_files:       bool,
	can_select_folders:     bool,
	can_select_many:        bool,
	prefer_native:          bool,
	filters:                []File_Filter,
	available_file_systems: []string,
}

// Interface behind the dialog service: draws the dialogs.
Dialog_Handler :: struct {
	data:    rawptr,
	confirm: proc(data: rawptr, confirmation: Confirmation) -> ^base.Promise(Confirmation_Result),
	prompt:  proc(data: rawptr, prompt: Prompt) -> ^base.Promise(Async_Prompt_Result),
	input:   proc(data: rawptr, input: Input_Dialog) -> ^base.Promise(Input_Dialog_Result),
	about:   proc(data: rawptr, title, details, details_to_copy: string) -> ^base.Promise(struct{}),
}

// Interface, implemented by the application. The caller owns the returned promise references.
Dialog_Service :: struct {
	data:                rawptr,
	on_will_show_dialog: base.Emitter(struct{}),
	on_did_show_dialog:  base.Emitter(struct{}),
	has_dialog:          proc(data: rawptr) -> bool,
	confirm:             proc(data: rawptr, confirmation: Confirmation) -> ^base.Promise(Confirmation_Result),
	prompt:              proc(data: rawptr, prompt: Prompt) -> ^base.Promise(Prompt_Result),
	input:               proc(data: rawptr, input: Input_Dialog) -> ^base.Promise(Input_Dialog_Result),
	about:               proc(data: rawptr) -> ^base.Promise(struct{}),
}

@(private = "file")
dialog_service_message :: proc(s: ^Dialog_Service, type: Dialog_Type, message, detail: string) -> ^base.Promise(Prompt_Result) {
	return s.prompt(s.data, {base_options = {type = type, message = message, detail = detail if detail != "" else nil}})
}

dialog_service_info :: proc(s: ^Dialog_Service, message: string, detail := "") -> ^base.Promise(Prompt_Result) {
	return dialog_service_message(s, .Info, message, detail)
}

dialog_service_warn :: proc(s: ^Dialog_Service, message: string, detail := "") -> ^base.Promise(Prompt_Result) {
	return dialog_service_message(s, .Warning, message, detail)
}

dialog_service_error :: proc(s: ^Dialog_Service, message: string, detail := "") -> ^base.Promise(Prompt_Result) {
	return dialog_service_message(s, .Error, message, detail)
}

@(private = "file")
YES_BUTTON :: "&&Yes"
@(private = "file")
OK_BUTTON :: "&&OK"
@(private = "file")
CANCEL_BUTTON :: "Cancel"

// The button lists put the default button first and "Cancel" last; presenters reorder them by the rules of the OS.
// The slices are owned by the caller, the labels are borrowed from the options.
dialog_get_confirmation_buttons :: proc(dialog: Confirmation, allocator := context.allocator) -> []string {
	out := make([]string, 2, allocator)
	out[0] = dialog.primary_button if dialog.primary_button != "" else YES_BUTTON
	out[1] = dialog.cancel_button if dialog.cancel_button != "" else CANCEL_BUTTON
	return out
}

dialog_get_input_buttons :: proc(dialog: Input_Dialog, allocator := context.allocator) -> []string {
	out := make([]string, 2, allocator)
	out[0] = dialog.primary_button if dialog.primary_button != "" else OK_BUTTON
	out[1] = dialog.cancel_button if dialog.cancel_button != "" else CANCEL_BUTTON
	return out
}

dialog_get_prompt_buttons :: proc(dialog: Prompt, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	for b in dialog.buttons do append(&out, b.label)
	switch cancel in dialog.cancel_button {
	case bool: if cancel do append(&out, CANCEL_BUTTON)
	case string: if cancel != "" do append(&out, cancel)
	case Prompt_Button: append(&out, cancel.label if cancel.label != "" else CANCEL_BUTTON)
	}
	if len(out) == 0 do append(&out, OK_BUTTON)
	return out[:]
}

dialog_type_from_severity :: proc(severity: base.Severity) -> Dialog_Type {
	switch severity {
	case .Info: return .Info
	case .Error: return .Error
	case .Warning: return .Warning
	case .Ignore:
	}
	return .None
}

// Runs the button at `button_index`. The result is always a promise reference.
dialog_get_prompt_result :: proc(prompt: Prompt, button_index: int, checkbox: Checkbox_Result) -> Async_Prompt_Result {
	button: Prompt_Button
	if button_index >= 0 && button_index < len(prompt.buttons) do button = prompt.buttons[button_index]
	else if button_index == len(prompt.buttons) do button = prompt.cancel_button.(Prompt_Button) or_else {}
	result: ^base.Promise(base.Js_Value)
	if button.run != nil do result = button.run(button.data, checkbox)
	if result == nil do result = base.promise_resolved(base.Js_Value(nil))
	return {checkbox, result}
}

Confirm_Result :: enum u8 {
	Save,
	Dont_Save,
	Cancel,
}

// nil: the user cancelled. Values are borrowed from their promise, promise references belong to the caller.
File_Dialog_Service :: struct {
	data:                      rawptr,
	default_file_path:         proc(data: rawptr, scheme_filter: string) -> ^base.Promise(base.Uri),
	default_folder_path:       proc(data: rawptr, scheme_filter: string) -> ^base.Promise(base.Uri),
	default_workspace_path:    proc(data: rawptr, scheme_filter: string) -> ^base.Promise(base.Uri),
	preferred_home:            proc(data: rawptr, scheme_filter: string) -> ^base.Promise(base.Uri),
	pick_file_folder_and_open: proc(data: rawptr, options: Pick_And_Open_Options) -> ^base.Promise(struct{}),
	pick_file_and_open:        proc(data: rawptr, options: Pick_And_Open_Options) -> ^base.Promise(struct{}),
	pick_folder_and_open:      proc(data: rawptr, options: Pick_And_Open_Options) -> ^base.Promise(struct{}),
	pick_workspace_and_open:   proc(data: rawptr, options: Pick_And_Open_Options) -> ^base.Promise(struct{}),
	pick_file_to_save:         proc(data: rawptr, default_uri: base.Uri, available_file_systems: []string) -> ^base.Promise(Maybe(base.Uri)),
	show_save_dialog:          proc(data: rawptr, options: Save_Dialog_Options) -> ^base.Promise(Maybe(base.Uri)),
	show_save_confirm:         proc(data: rawptr, file_names: []string) -> ^base.Promise(Confirm_Result),
	show_open_dialog:          proc(data: rawptr, options: Open_Dialog_Options) -> ^base.Promise([]base.Uri),
}

@(private = "file")
MAX_CONFIRM_FILES :: 10

// One name per line. Callers with uris pass base.resources_basename of each.
get_file_names_message :: proc(file_names: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for name in file_names[:min(len(file_names), MAX_CONFIRM_FILES)] {
		strings.write_string(&b, name)
		strings.write_byte(&b, '\n')
	}
	more := len(file_names) - MAX_CONFIRM_FILES
	if more == 1 do strings.write_string(&b, "...1 additional file not shown\n")
	else if more > 1 do fmt.sbprintf(&b, "...%d additional files not shown\n", more)
	return strings.to_string(b)
}
