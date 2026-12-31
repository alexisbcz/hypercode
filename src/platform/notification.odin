// Ported from vscode/src/vs/platform/notification/common/notification.ts (MIT)
package platform

import "core:fmt"
import "hc:base"

Notification_Message :: union {
	string,
	base.Error_Info,
	Notification_Text,
}

Notification_Priority :: enum u8 {
	Default, // the notification shows as a toast unless in do not disturb mode
	Optional, // only shows as a toast when it is not hidden by other notifications
	Silent, // never shows as a toast, only in the notification center
	Urgent, // shows as a toast even in do not disturb mode
}

Never_Show_Again_Scope :: enum u8 {
	Workspace,
	Profile,
	Application,
}

Never_Show_Again_Options :: struct {
	id:           string,
	is_secondary: bool,
	scope:        Maybe(Never_Show_Again_Scope), // nil: Application
}

// `id` is "" when only a label is known.
Notification_Source :: struct {
	id:    string,
	label: string,
}

Notification_Properties :: struct {
	sticky:           bool,
	priority:         Notification_Priority,
	never_show_again: Maybe(Never_Show_Again_Options),
}

Notification_Actions :: struct {
	primary:   []^base.Action,
	secondary: []^base.Action,
}

Notification_Progress_Properties :: struct {
	infinite: bool,
	total:    Maybe(int),
	worked:   Maybe(int),
}

// Everything is borrowed for the duration of `notify`, except actions, which must live until the notification closes.
Notification :: struct {
	using properties: Notification_Properties,
	id:               string, // notifications with the same id are duplicates; "" if unknown
	severity:         base.Severity,
	message:          Notification_Message,
	source:           Maybe(Notification_Source),
	actions:          Notification_Actions,
	progress:         Maybe(Notification_Progress_Properties),
}

Notification_Progress :: struct {
	data:     rawptr,
	infinite: proc(data: rawptr),
	total:    proc(data: rawptr, value: int),
	worked:   proc(data: rawptr, value: int),
	done:     proc(data: rawptr),
}

// Owned by the notification service. Valid until `on_did_close` has fired.
Notification_Handle :: struct {
	data:                     rawptr,
	visible:                  Maybe(bool),
	on_did_close:             base.Emitter(struct{}),
	on_did_change_visibility: base.Emitter(bool),
	progress:                 Notification_Progress,
	update_severity:          proc(data: rawptr, severity: base.Severity),
	update_message:           proc(data: rawptr, message: Notification_Message),
	update_actions:           proc(data: rawptr, actions: Notification_Actions),
	close:                    proc(data: rawptr),
}

// A value; closing twice is harmless.
Status_Handle :: struct {
	data:  rawptr,
	id:    u64,
	close: proc(data: rawptr, id: u64),
}

status_handle_close :: proc(h: ^Status_Handle) {
	if h.close != nil do h.close(h.data, h.id)
	h^ = {}
}

Prompt_Choice :: struct {
	label:        string,
	keep_open:    bool,
	is_secondary: bool,
	menu:         []Prompt_Choice, // shows the choice with a dropdown when not empty
	data:         rawptr,
	run:          proc(data: rawptr),
}

Prompt_Options :: struct {
	using properties: Notification_Properties,
	data:             rawptr,
	on_cancel:        proc(data: rawptr), // optional
}

Status_Message_Options :: struct {
	show_after: Maybe(f64), // milliseconds
	hide_after: Maybe(f64),
}

Notifications_Filter :: enum u8 {
	Off, // no filter: all notifications show
	Error, // only errors show
}

Notification_Source_Filter :: struct {
	using source: Notification_Source,
	filter:       Notifications_Filter,
}

// Interface, implemented by the application. Arguments are borrowed for the duration of each call.
Notification_Service :: struct {
	data:                 rawptr,
	on_did_change_filter: base.Emitter(struct{}),
	set_filter:           proc(data: rawptr, filter: Notifications_Filter),
	set_source_filter:    proc(data: rawptr, filter: Notification_Source_Filter),
	get_filter:           proc(data: rawptr, source: Maybe(Notification_Source)) -> Notifications_Filter,
	get_filters:          proc(data: rawptr, allocator := context.allocator) -> []Notification_Source_Filter,
	remove_filter:        proc(data: rawptr, source_id: string),
	notify:               proc(data: rawptr, notification: Notification) -> ^Notification_Handle,
	// `drop` runs once the choices can no longer be picked; use it to free their data.
	prompt:               proc(
		data: rawptr,
		severity: base.Severity,
		message: Notification_Message,
		choices: []Prompt_Choice,
		options: Prompt_Options,
		drop_data: rawptr,
		drop: proc(data: rawptr),
	) -> ^Notification_Handle,
	status:               proc(data: rawptr, message: Notification_Message, options: Status_Message_Options) -> Status_Handle,
}

notification_service_info :: proc(s: ^Notification_Service, messages: ..Notification_Message) {
	for m in messages do s.notify(s.data, {severity = .Info, message = m})
}

notification_service_warn :: proc(s: ^Notification_Service, messages: ..Notification_Message) {
	for m in messages do s.notify(s.data, {severity = .Warning, message = m})
}

notification_service_error :: proc(s: ^Notification_Service, messages: ..Notification_Message) {
	for m in messages do s.notify(s.data, {severity = .Error, message = m})
}

@(private = "file")
no_op_notification: Notification_Handle

// NoOpNotification: a shared handle whose procedures do nothing.
no_op_notification_handle :: proc() -> ^Notification_Handle {
	no_op_notification.progress = {
		infinite = proc(_: rawptr) {},
		total    = proc(_: rawptr, _: int) {},
		worked   = proc(_: rawptr, _: int) {},
		done     = proc(_: rawptr) {},
	}
	no_op_notification.update_severity = proc(_: rawptr, _: base.Severity) {}
	no_op_notification.update_message = proc(_: rawptr, _: Notification_Message) {}
	no_op_notification.update_actions = proc(_: rawptr, _: Notification_Actions) {}
	no_op_notification.close = proc(_: rawptr) {}
	return &no_op_notification
}

// "Error: ..." and so on, for WCAG 4.1.3 status messages.
with_severity_prefix :: proc(label: string, severity: base.Severity, allocator := context.allocator) -> string {
	#partial switch severity {
	case .Error: return fmt.aprintf("Error: %s", label, allocator = allocator)
	case .Warning: return fmt.aprintf("Warning: %s", label, allocator = allocator)
	}
	return fmt.aprintf("Info: %s", label, allocator = allocator)
}
