// Shows how long work goes on: in a view, the status bar, a notification or a dialog.
// Behaviour follows vscode/src/vs/workbench/services/progress/browser/progressService.ts (MIT).
package workbench

import "core:fmt"
import "hc:base"
import "hc:base_ui"
import "hc:platform"
import "hc:platform_ui"

Progress_Center :: struct {
	w:       ^Workbench,
	service: platform.Progress_Service,
	tasks:   [dynamic]^Progress_Task,
	status:  ^Status_Bar_Item, // of the newest window task
}

@(private)
Progress_Task :: struct {
	owner:     ^Progress_Center, // nil after the window went away
	kind:      platform.Progress_Location_Kind, // where it shows; .Explorer = in a view or container
	place:     string, // owned; the id of a view or container
	title:     string, // owned
	message:   string, // owned
	command:   string, // owned
	type:      platform.Progress_Type,
	source:    platform.Notification_Source, // owned
	priority:  platform.Notification_Priority,
	cancellable: bool,
	cancel_label: string, // owned
	buttons:   []string, // owned
	total:     Maybe(f64),
	worked:    f64,
	infinite:  bool,
	task_data: rawptr,
	on_cancel: proc(data: rawptr, choice: Maybe(int)),
	timer:     base.Timer,
	view:      bool, // progress of the view has begun
	handle:    ^platform.Notification_Handle,
	closed:    base.Disposable,
	actions:   [dynamic]^base.Action,
	dialog:    ^base_ui.Dialog,
	result:    ^base.Promise(struct{}),
	done:      bool,
	cancelled: bool,
}

@(private)
progress_create :: proc(w: ^Workbench) -> ^Progress_Center {
	c := sh_new(Progress_Center)
	w.progress = c
	c.w = w
	c.tasks.allocator = sh_heap()
	c.service = {data = c, with_progress = with_progress}
	w.services.progress = &c.service
	return c
}

// Running tasks go on without anything on the screen.
@(private)
progress_destroy :: proc(c: ^Progress_Center) {
	if c == nil do return
	for t in c.tasks {
		hide(t)
		t.owner = nil
	}
	delete(c.tasks)
	c.w.services.progress, c.w.progress = nil, nil
	sh_free_later(c)
}

@(private = "file")
with_progress :: proc(
	data: rawptr,
	options: platform.Progress_Options,
	task_data: rawptr,
	task: proc(data: rawptr, progress: platform.Progress_Reporter) -> ^base.Promise(struct{}),
	on_did_cancel: proc(data: rawptr, choice: Maybe(int)),
) -> ^base.Promise(struct{}) {
	c := (^Progress_Center)(data)
	t := sh_new(Progress_Task)
	t.owner = c
	t.actions.allocator = sh_heap()
	switch l in options.location {
	case string: t.kind, t.place = .Explorer, sh_clone(l)
	case platform.Progress_Location_Kind:
		t.kind = l
		#partial switch l {
		case .Explorer: t.place = sh_clone("workbench.view.explorer")
		case .Scm: t.place, t.kind = sh_clone("workbench.view.scm"), .Explorer
		case .Extensions: t.kind = .Window
		}
	}
	t.title, t.command, t.type, t.priority = sh_clone(options.title), sh_clone(options.command), options.type, options.priority
	t.message = sh_clone(options.detail)
	if s, ok := options.source.?; ok do t.source = {sh_clone(s.id), sh_clone(s.label)}
	t.cancellable, t.cancel_label = options.cancellable, sh_clone(options.cancel_label if options.cancel_label != "" else "Cancel")
	t.buttons = make([]string, len(options.buttons), sh_heap())
	for b, i in options.buttons do t.buttons[i] = sh_clone(b)
	t.total, t.infinite = options.total, options.total == nil
	t.task_data, t.on_cancel = task_data, on_did_cancel
	t.result = base.promise_create(struct{})
	append(&c.tasks, t)

	// Short work shows nothing
	delay := options.delay.? or_else (150 if t.kind == .Window else 0)
	if delay > 0 do t.timer = base.set_timeout(delay, t, proc(data: rawptr) {
		t := (^Progress_Task)(data)
		t.timer = 0
		show(t)
	})
	else do show(t)

	result := base.promise_retain(t.result)
	p := task(task_data, {data = t, report = report})
	if p == nil {
		finish(t, nil)
		return result
	}
	_ = sh_then(p, t, proc(data: rawptr, _: struct{}, err: base.Error) {finish((^Progress_Task)(data), err)})
	base.promise_release(p)
	return result
}

@(private = "file")
report :: proc(data: rawptr, step: platform.Progress_Step) {
	t := (^Progress_Task)(data)
	if t.done do return
	if step.message != "" do sh_assign(&t.message, step.message)
	if total, ok := step.total.?; ok do t.total, t.infinite = total, false
	if more, ok := step.increment.?; ok {
		t.worked += more
		t.infinite = false
		if t.total == nil do t.total = 100
		if t.handle != nil do t.handle.progress.worked(t.handle.progress.data, int(more))
	}
	if t.owner == nil || t.timer != 0 do return
	#partial switch t.kind {
	case .Window: update_status(t.owner)
	case .Notification: if t.handle != nil do t.handle.update_message(t.handle.data, text(t))
	case .Dialog: if t.dialog != nil do base_ui.dialog_update_message(t.dialog, text(t))
	}
}

@(private = "file")
text :: proc(t: ^Progress_Task) -> string {
	if t.title != "" && t.message != "" do return joined(t.title, ": ", t.message)
	return t.title if t.title != "" else t.message
}

@(private = "file")
finish :: proc(t: ^Progress_Task, err: base.Error) {
	t.done = true
	sh_clear_timer(&t.timer)
	if c := t.owner; c != nil {
		hide(t)
		for x, i in c.tasks do if x == t {
			ordered_remove(&c.tasks, i)
			break
		}
		if t.kind == .Window do update_status(c)
	}
	if err != nil do base.promise_reject(t.result, err)
	else do base.promise_resolve(t.result, struct{}{})
	base.promise_release(t.result)
	base.set_timeout(0, t, proc(data: rawptr) {
		t := (^Progress_Task)(data)
		for a in t.actions do base.action_destroy(a)
		delete(t.actions)
		for s in t.buttons do sh_drop(s)
		delete(t.buttons, sh_heap())
		for s in ([?]string{t.place, t.title, t.message, t.command, t.cancel_label, t.source.id, t.source.label}) do sh_drop(s)
		free(t, sh_heap())
	})
}

@(private = "file")
cancel :: proc(t: ^Progress_Task, choice: Maybe(int)) {
	if t.done || t.cancelled do return
	t.cancelled = true
	if t.on_cancel != nil do t.on_cancel(t.task_data, choice)
}

@(private = "file")
show :: proc(t: ^Progress_Task) {
	c := t.owner
	if c == nil || t.done do return
	w := c.w
	#partial switch t.kind {
	case .Explorer:
		view, container := views_get_view(w, t.place), views_find_container(w, t.place)
		if view == nil && container != nil {
			if shown := container_shown_views(container); len(shown) > 0 do view = shown[0]
		}
		if view == nil {
			t.kind = .Window
			update_status(c)
			return
		}
		view_progress_begin(view)
		t.view = true
		if view.descriptor.id != t.place do sh_assign(&t.place, view.descriptor.id)
		if container != nil && t.type != .Default do view_container_set_badge(c.w, container.descriptor.id, View_Badge{kind = .Progress})
	case .Window: update_status(c)
	case .Notification: show_notification(t)
	case .Dialog: show_dialog(t)
	}
}

@(private = "file")
hide :: proc(t: ^Progress_Task) {
	c := t.owner
	if c == nil do return
	if t.view {
		if view := views_get_view(c.w, t.place); view != nil {
			view_progress_end(view)
			if t.type != .Default do view_container_set_badge(c.w, view.container.descriptor.id, nil)
		}
		t.view = false
	}
	base.dispose(&t.closed)
	if t.handle != nil {
		t.handle.close(t.handle.data)
		t.handle = nil
	}
	if t.dialog != nil {
		base_ui.dialog_destroy(t.dialog)
		t.dialog = nil
	}
}

@(private = "file")
update_status :: proc(c: ^Progress_Center) {
	if c.w.status_bar == nil do return
	newest: ^Progress_Task
	for t in c.tasks do if t.kind == .Window && !t.done && t.timer == 0 && text(t) != "" do newest = t
	if newest == nil {
		if c.status != nil do status_bar_remove_entry(c.status)
		c.status = nil
		return
	}
	label := base.escape_icons(text(newest), context.temp_allocator)
	if newest.type == .Syncing do label = joined("$(sync~spin) ", label)
	entry := Status_Bar_Entry{name = "Progress Message", text = label, aria_label = text(newest), tooltip = text(newest), command = newest.command, show_progress = newest.type != .Syncing}
	if c.status == nil do c.status = status_bar_add_entry(c.w, entry, "status.progress", .Left, -1e8)
	else do status_bar_update_entry(c.status, entry)
}

@(private = "file")
Button_Data :: struct {
	task:  ^Progress_Task,
	index: int,
}

@(private = "file")
show_notification :: proc(t: ^Progress_Task) {
	n := t.owner.w.services.notification
	for label, i in t.buttons do add_action(t, label, i)
	if t.cancellable do add_action(t, t.cancel_label, -1)
	total: Maybe(int)
	if x, ok := t.total.?; ok do total = int(x)
	t.handle = n.notify(n.data, {
		properties = {priority = t.priority, sticky = true},
		severity = .Info,
		message = text(t),
		source = t.source if t.source.id != "" else nil,
		actions = {primary = t.actions[:]},
		progress = platform.Notification_Progress_Properties{infinite = t.infinite, total = total, worked = int(t.worked)},
	})
	// Closing the notification cancels what can be cancelled; the rest goes on in the status bar
	t.closed = base.subscribe(&t.handle.on_did_close, t, proc(data: rawptr, _: struct{}) {
		t := (^Progress_Task)(data)
		base.dispose(&t.closed)
		t.handle = nil
		if t.done do return
		if t.cancellable do cancel(t, nil)
		else {
			t.kind = .Window
			update_status(t.owner)
		}
	})
}

@(private = "file")
add_action :: proc(t: ^Progress_Task, label: string, index: int) {
	append(&t.actions, base.to_action({id = fmt.tprintf("progress.button.%d", index), label = label, data = t, callback = proc(data: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		t := (^Progress_Task)(data)
		choice: Maybe(int)
		for a, i in t.actions do if a == action && i < len(t.buttons) do choice = i
		cancel(t, choice)
		return nil
	}}))
}

@(private = "file")
show_dialog :: proc(t: ^Progress_Task) {
	buttons := make([dynamic]string, context.temp_allocator)
	append(&buttons, ..t.buttons)
	cancel_id: Maybe(int)
	if t.cancellable {
		append(&buttons, t.cancel_label)
		cancel_id = len(buttons) - 1
	}
	t.dialog = base_ui.dialog_create(t.owner.w.container, text(t), buttons[:], {
		data = t, type = .Pending, cancel_id = cancel_id, disable_close_action = !t.cancellable, disable_default_action = true,
		button_styles = platform_ui.DEFAULT_BUTTON_STYLES, checkbox_styles = platform_ui.DEFAULT_CHECKBOX_STYLES,
		input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES, dialog_styles = platform_ui.DEFAULT_DIALOG_STYLES,
	})
	p := base_ui.dialog_show(t.dialog)
	defer base.promise_release(p)
	_ = sh_then(p, t, proc(data: rawptr, r: base_ui.Dialog_Result, err: base.Error) {
		t := (^Progress_Task)(data)
		if err != nil || t.done do return
		cancel(t, r.button if r.button < len(t.buttons) else nil)
	})
}
