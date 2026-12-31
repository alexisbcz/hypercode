// Notifications: toasts in the corner, and the list behind the bell of the status bar.
// Behaviour follows vscode/src/vs/workbench/browser/parts/notifications and services/notification (MIT).
package workbench

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import "hc:platform_ui"

@(private = "file")
MAX_TOASTS :: 3
@(private = "file")
DO_NOT_DISTURB_KEY :: "notifications.doNotDisturbMode"
@(private = "file")
SOURCE_FILTERS_KEY :: "notifications.perSourceDoNotDisturbMode"

Notifications :: struct {
	w:               ^Workbench,
	service:         platform.Notification_Service,
	notes:           [dynamic]^Note, // the newest first
	center:          ^dom.Element, // retained
	center_title:    ^dom.Element,
	center_list:     ^dom.Element,
	toasts:          ^dom.Element, // retained
	center_visible:  bool,
	focus:           [2]base_ui.Focus_Tracker, // of the centre and the toasts
	do_not_disturb:  bool,
	filters:         [dynamic]platform.Notification_Source_Filter, // strings owned
	bell:            ^Status_Bar_Item,
	message:         Status_Message,
	key_center, key_toasts, key_focus: platform.Context_Key,
	unread:          int,
	store:           base.Disposable_Store,
}

@(private)
Status_Message :: struct {
	id:         u64, // of the last message
	item:       ^Status_Bar_Item,
	text:       string, // owned
	show, hide: base.Timer,
}

@(private)
Note :: struct {
	owner:      ^Notifications,
	handle:     platform.Notification_Handle,
	id:         string, // owned
	severity:   base.Severity,
	message:    []base.Linked_Text_Node, // owned
	text:       string, // owned; the message without links
	source:     platform.Notification_Source, // owned
	primary:    []^base.Action, // the slices are owned, the actions belong to the caller or to `prompt`
	secondary:  []^base.Action,
	sticky:     bool,
	priority:   platform.Notification_Priority,
	never:      Maybe(platform.Never_Show_Again_Options), // id owned
	progress:   Maybe(platform.Notification_Progress_Properties),
	worked:     int,
	toast, row: ^Note_View, // nil when not on the screen
	timer:      base.Timer,
	hovered:    bool,
	expanded:   bool,
	closed:     bool,
	was_toast:  bool, // had its time in the corner
	prompt:     ^Prompt_State,
}

@(private)
Note_View :: struct {
	note:     ^Note,
	toast:    bool,
	element:  ^dom.Element, // retained
	progress: ^base_ui.Progress_Bar,
	buttons:  [dynamic]^Note_Button,
	store:    base.Disposable_Store,
}

@(private)
Note_Button :: struct {
	note:   ^Note,
	action: ^base.Action,
	button: ^base_ui.Button,
	link:   string, // owned
}

@(private)
Prompt_State :: struct {
	note:    ^Note,
	choices: [dynamic]^Prompt_Choice_State,
	options: platform.Prompt_Options,
	chosen:  bool,
	drop_data: rawptr,
	drop:    proc(data: rawptr),
}

@(private)
Prompt_Choice_State :: struct {
	prompt: ^Prompt_State,
	choice: platform.Prompt_Choice,
	action: ^base.Action,
}

// ---------------------------------------------------------------------------------------------------------------------
// Life

@(private)
notifications_create :: proc(w: ^Workbench) -> ^Notifications {
	n := sh_new(Notifications)
	w.notifications = n
	n.w = w
	n.notes.allocator, n.filters.allocator = sh_heap(), sh_heap()
	s := &n.service
	s.data = n
	s.set_filter = proc(data: rawptr, filter: platform.Notifications_Filter) {set_do_not_disturb((^Notifications)(data), filter == .Error)}
	s.set_source_filter = proc(data: rawptr, filter: platform.Notification_Source_Filter) {
		n := (^Notifications)(data)
		s := &n.service
		for &f in n.filters do if f.id == filter.id {
			f.filter = filter.filter
			save_filters(n)
			return
		}
		append(&n.filters, platform.Notification_Source_Filter{source = {sh_clone(filter.id), sh_clone(filter.label)}, filter = filter.filter})
		save_filters(n)
		base.fire(&s.on_did_change_filter, struct{}{})
	}
	s.get_filter = proc(data: rawptr, source: Maybe(platform.Notification_Source)) -> platform.Notifications_Filter {
		n := (^Notifications)(data)
		if src, ok := source.?; ok {
			for f in n.filters do if f.id == src.id do return f.filter
			return .Off
		}
		return .Error if n.do_not_disturb else .Off
	}
	s.get_filters = proc(data: rawptr, allocator := context.allocator) -> []platform.Notification_Source_Filter {
		return slice.clone((^Notifications)(data).filters[:], allocator)
	}
	s.remove_filter = proc(data: rawptr, source_id: string) {
		n := (^Notifications)(data)
		for f, i in n.filters do if f.id == source_id {
			ordered_remove(&n.filters, i)
			sh_drop(f.id)
			sh_drop(f.label)
			save_filters(n)
			base.fire(&n.service.on_did_change_filter, struct{}{})
			return
		}
	}
	s.notify = proc(data: rawptr, notification: platform.Notification) -> ^platform.Notification_Handle {
		note := notify((^Notifications)(data), notification)
		return &note.handle if note != nil else platform.no_op_notification_handle()
	}
	s.prompt = prompt
	s.status = show_status
	w.services.notification = s
	n.do_not_disturb = platform.storage_service_get_boolean(w.services.storage, DO_NOT_DISTURB_KEY, .Application)
	if list, ok := platform.storage_service_get_object(w.services.storage, SOURCE_FILTERS_KEY, .Application, context.temp_allocator).(^base.Js_Array); ok {
		for v in list.items do if o, is_object := v.(^base.Js_Object); is_object {
			append(&n.filters, platform.Notification_Source_Filter{
				source = {sh_clone(sh_text(base.js_object_get(o, "id"))), sh_clone(sh_text(base.js_object_get(o, "label")))},
				filter = .Error if sh_json_bool(o, "errorsOnly") else .Off,
			})
		}
	}
	keys := w.services.context_keys
	n.key_center = platform.context_key_service_create_key(keys, "notificationCenterVisible", false)
	n.key_toasts = platform.context_key_service_create_key(keys, "notificationToastsVisible", false)
	n.key_focus = platform.context_key_service_create_key(keys, "notificationFocus", false)

	n.toasts = sh_element(w.doc, "notifications-toasts")
	n.center = sh_element(w.doc, "notifications-center")
	dom.set_attribute(n.center, "role", "dialog")
	dom.set_attribute(n.center, "aria-label", "Notifications")
	dom.set_attribute(n.center, "tabindex", "-1")
	header := sh_append(n.center, "notifications-center-header")
	n.center_title = sh_append(header, "notifications-center-header-title", "span")
	bar := sh_append(header, "notifications-center-header-toolbar")
	icon_button(n, bar, base.CODICON_CLEAR_ALL, "Clear All Notifications", "notifications.clearAll")
	icon_button(n, bar, base.CODICON_BELL_SLASH, "Toggle Do Not Disturb Mode", "notifications.toggleDoNotDisturbMode")
	icon_button(n, bar, base.CODICON_CHEVRON_DOWN, "Hide Notifications", "notifications.hideList")
	n.center_list = sh_append(n.center, "notifications-list-container")
	for el, i in ([2]^dom.Element{n.center, n.toasts}) {
		base_ui.focus_tracker_init(&n.focus[i], el)
		base.store_add(&n.store, base.subscribe(&n.focus[i].on_did_focus, n, proc(data: rawptr, _: struct{}) {platform.context_key_set((^Notifications)(data).key_focus, true)}))
		base.store_add(&n.store, base.subscribe(&n.focus[i].on_did_blur, n, proc(data: rawptr, _: struct{}) {platform.context_key_set((^Notifications)(data).key_focus, false)}))
	}
	return n
}

// The parts exist now.
@(private)
notifications_connect :: proc(w: ^Workbench) {
	n := w.notifications
	dom.append_child(w.container, n.toasts)
	dom.append_child(w.container, n.center)
	sh_show(n.center, false)
	n.bell = status_bar_add_entry(w, bell_entry(n), "status.notifications", .Right, -1e9)
	for note in n.notes do if wants_toast(note) do show_toast(note)
	refresh(n)
}

@(private)
notifications_destroy :: proc(n: ^Notifications) {
	if n == nil do return
	n.center_visible = false
	for len(n.notes) > 0 do close_note(n.notes[0])
	delete(n.notes)
	for f in n.filters {
		sh_drop(f.id)
		sh_drop(f.label)
	}
	delete(n.filters)
	clear_status(n)
	for &t in n.focus do base_ui.focus_tracker_destroy(&t)
	base.store_destroy(&n.store)
	sh_release(&n.center)
	sh_release(&n.toasts)
	base.emitter_destroy(&n.service.on_did_change_filter)
	n.w.services.notification = nil
	n.w.notifications = nil
	sh_free_later(n)
}

@(private = "file")
icon_button :: proc(n: ^Notifications, parent: ^dom.Element, icon: base.Theme_Icon, title, command: string) {
	b := sh_append(parent, "notification-action", "a")
	dom.add_class(b, base.theme_icon_as_class_name(icon, context.temp_allocator))
	dom.set_attribute(b, "role", "button")
	dom.set_attribute(b, "tabindex", "0")
	dom.set_attribute(b, "aria-label", title)
	dom.set_attribute(b, "title", title)
	dom.set_attribute(b, "data-command", command)
	press :: proc(data: rawptr, e: ^dom.Event) {
		if e.type == .Key_Down && e.key != "Enter" && e.key != " " do return
		base_ui.event_helper_stop(e, true)
		run_command_by_id((^Notifications)(data).w, dom.get_attribute(e.current_target, "data-command"))
	}
	sh_listen(&n.store, b, .Click, n, press)
	sh_listen(&n.store, b, .Key_Down, n, press)
}

// ---------------------------------------------------------------------------------------------------------------------
// Making and closing

@(private = "file")
notify :: proc(n: ^Notifications, notification: platform.Notification) -> ^Note {
	if never, ok := notification.never_show_again.?; ok {
		if platform.storage_service_get_boolean(n.w.services.storage, never.id, storage_scope(never)) do return nil
	}
	note := sh_new(Note)
	note.owner = n
	h := &note.handle
	h.data, h.visible = note, false
	h.close = proc(data: rawptr) {close_note((^Note)(data))}
	h.update_severity = proc(data: rawptr, severity: base.Severity) {
		note := (^Note)(data)
		note.severity = severity
		rerender(note)
	}
	h.update_message = proc(data: rawptr, message: platform.Notification_Message) {
		note := (^Note)(data)
		set_message(note, message)
		rerender(note)
	}
	h.update_actions = proc(data: rawptr, actions: platform.Notification_Actions) {
		note := (^Note)(data)
		set_actions(note, actions)
		rerender(note)
	}
	h.progress = {
		data = note,
		infinite = proc(data: rawptr) {
			(^Note)(data).progress = platform.Notification_Progress_Properties{infinite = true}
			update_progress((^Note)(data))
		},
		total = proc(data: rawptr, value: int) {
			(^Note)(data).progress = platform.Notification_Progress_Properties{total = value}
			update_progress((^Note)(data))
		},
		worked = proc(data: rawptr, value: int) {
			note := (^Note)(data)
			note.worked += value
			p := note.progress.? or_else {}
			p.infinite, p.worked = false, note.worked
			if p.total == nil do p.total = 100
			note.progress = p
			update_progress(note)
		},
		done = proc(data: rawptr) {
			(^Note)(data).progress = nil
			update_progress((^Note)(data))
		},
	}
	note.id = sh_clone(notification.id)
	note.severity = notification.severity
	set_message(note, notification.message)
	set_actions(note, notification.actions)
	if s, ok := notification.source.?; ok do note.source = {sh_clone(s.id), sh_clone(s.label)}
	note.progress = notification.progress
	if p, ok := note.progress.?; ok do note.worked = p.worked.? or_else 0
	note.priority = notification.priority
	// An error with a choice waits for it
	note.sticky = notification.sticky || notification.severity == .Error && len(notification.actions.primary) > 0 || note.progress != nil
	if never, ok := notification.never_show_again.?; ok {
		never.id = sh_clone(never.id)
		note.never = never
	}
	// The same again replaces the old one
	for old in n.notes {
		same := old.id == note.id if note.id != "" || old.id != "" else old.severity == note.severity && old.text == note.text && old.source.id == note.source.id && len(old.primary) == 0 && len(note.primary) == 0
		if same {
			close_note(old)
			break
		}
	}
	inject_at(&n.notes, 0, note)
	if !n.center_visible do n.unread += 1
	prefix := platform.with_severity_prefix(note.text, note.severity, context.temp_allocator)
	if note.severity == .Error do base_ui.aria_alert(prefix)
	else if note.priority != .Silent do base_ui.aria_status(prefix)
	if n.center_visible do show_row(note)
	else if n.bell != nil && wants_toast(note) do show_toast(note)
	refresh(n)
	return note
}

@(private = "file")
storage_scope :: proc(o: platform.Never_Show_Again_Options) -> platform.Storage_Scope {
	switch o.scope.? or_else .Application {
	case .Workspace: return .Workspace
	case .Profile: return .Profile
	case .Application: return .Application
	}
	return .Application
}

@(private = "file")
wants_toast :: proc(note: ^Note) -> bool {
	n := note.owner
	#partial switch note.priority {
	case .Silent: return false
	case .Urgent: return true
	case .Optional: if n.toasts.first != nil do return false
	}
	if note.severity == .Error do return true
	if n.do_not_disturb do return false
	for f in n.filters do if f.id != "" && f.id == note.source.id && f.filter == .Error do return false
	return true
}

@(private = "file")
set_message :: proc(note: ^Note, message: platform.Notification_Message) {
	drop_message(note)
	nodes := make([dynamic]base.Linked_Text_Node, sh_heap())
	add :: proc(nodes: ^[dynamic]base.Linked_Text_Node, node: base.Linked_Text_Node) {
		append(nodes, base.Linked_Text_Node{label = sh_clone(node.label), href = sh_clone(node.href), title = sh_clone(node.title)})
	}
	// Only a Notification_Text has links: plain strings may come from anywhere
	switch m in message {
	case string: add(&nodes, {label = limited(m)})
	case base.Error_Info: add(&nodes, {label = limited(m.message)})
	case platform.Notification_Text: for x in m.nodes do add(&nodes, x)
	}
	note.message = nodes[:]
	b := strings.builder_make(sh_heap())
	for x in nodes do strings.write_string(&b, x.label)
	note.text = strings.to_string(b)
}

@(private = "file")
limited :: proc(s: string) -> string {
	MAX :: 1000
	if len(s) <= MAX do return s
	end := MAX
	for end > 0 && s[end] & 0xC0 == 0x80 do end -= 1
	return joined(s[:end], "\u2026")
}

@(private = "file")
drop_message :: proc(note: ^Note) {
	for x in note.message {
		sh_drop(x.label)
		sh_drop(x.href)
		sh_drop(x.title)
	}
	delete(note.message, sh_heap())
	sh_drop(note.text)
	note.message, note.text = nil, ""
}

@(private = "file")
set_actions :: proc(note: ^Note, actions: platform.Notification_Actions) {
	delete(note.primary, sh_heap())
	delete(note.secondary, sh_heap())
	note.primary, note.secondary = slice.clone(actions.primary, sh_heap()), slice.clone(actions.secondary, sh_heap())
}

@(private = "file")
close_note :: proc(note: ^Note) {
	if note.closed do return
	note.closed = true
	n := note.owner
	if i, found := slice.linear_search(n.notes[:], note); found do ordered_remove(&n.notes, i)
	sh_clear_timer(&note.timer)
	view_destroy(&note.toast)
	view_destroy(&note.row)
	if note.handle.visible.? or_else false do base.fire(&note.handle.on_did_change_visibility, false)
	base.fire(&note.handle.on_did_close, struct{}{})
	if p := note.prompt; p != nil {
		if !p.chosen && p.options.on_cancel != nil do p.options.on_cancel(p.options.data)
		if p.drop != nil do p.drop(p.drop_data)
	}
	fill_toasts(n)
	refresh(n)
	// The callbacks of its buttons may still be on the stack
	base.set_timeout(0, note, proc(data: rawptr) {
		note := (^Note)(data)
		if p := note.prompt; p != nil {
			for c in p.choices {
				base.action_destroy(c.action)
				free(c, sh_heap())
			}
			delete(p.choices)
			free(p, sh_heap())
		}
		base.emitter_destroy(&note.handle.on_did_close)
		base.emitter_destroy(&note.handle.on_did_change_visibility)
		drop_message(note)
		delete(note.primary, sh_heap())
		delete(note.secondary, sh_heap())
		sh_drop(note.id)
		sh_drop(note.source.id)
		sh_drop(note.source.label)
		if never, ok := note.never.?; ok do sh_drop(never.id)
		free(note, sh_heap())
	})
}

@(private = "file")
prompt :: proc(
	data: rawptr,
	severity: base.Severity,
	message: platform.Notification_Message,
	choices: []platform.Prompt_Choice,
	options: platform.Prompt_Options,
	drop_data: rawptr,
	drop: proc(data: rawptr),
) -> ^platform.Notification_Handle {
	n := (^Notifications)(data)
	p := sh_new(Prompt_State)
	p.choices.allocator = sh_heap()
	p.options, p.drop_data, p.drop = options, drop_data, drop
	primary := make([dynamic]^base.Action, context.temp_allocator)
	secondary := make([dynamic]^base.Action, context.temp_allocator)
	add :: proc(p: ^Prompt_State, choice: platform.Prompt_Choice, id: string) -> ^base.Action {
		c := sh_new(Prompt_Choice_State)
		c.prompt, c.choice = p, choice
		c.action = base.to_action({id = id, label = choice.label, data = c, callback = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			c := (^Prompt_Choice_State)(data)
			c.prompt.chosen = true
			run := c.choice.run
			if run != nil do run(c.choice.data)
			if !c.choice.keep_open do close_note(c.prompt.note)
			return nil
		}})
		append(&p.choices, c)
		return c.action
	}
	for choice, i in choices {
		id := fmt.tprintf("workbench.dialog.choice.%d", i)
		append(&secondary if choice.is_secondary else &primary, add(p, choice, id))
		for sub, j in choice.menu do append(&secondary, add(p, sub, fmt.tprintf("workbench.dialog.choice.%d.%d", i, j)))
	}
	note := notify(n, {
		properties = options.properties,
		severity = severity,
		message = message,
		actions = {primary[:], secondary[:]},
	})
	if note == nil {
		for c in p.choices {
			base.action_destroy(c.action)
			free(c, sh_heap())
		}
		delete(p.choices)
		free(p, sh_heap())
		if drop != nil do drop(drop_data)
		return platform.no_op_notification_handle()
	}
	note.prompt, p.note = p, note
	return &note.handle
}

// ---------------------------------------------------------------------------------------------------------------------
// The screen

@(private = "file")
view_create :: proc(note: ^Note, parent: ^dom.Element, toast: bool) -> ^Note_View {
	v := sh_new(Note_View)
	v.note, v.toast, v.buttons.allocator = note, toast, sh_heap()
	v.element = sh_element(parent.doc, "notification-toast" if toast else "notification-row")
	dom.set_attribute(v.element, "tabindex", "0")
	dom.set_attribute(v.element, "role", "listitem")
	sh_listen(&v.store, v.element, .Mouse_Enter, v, proc(data: rawptr, _: ^dom.Event) {(^Note_View)(data).note.hovered = true})
	sh_listen(&v.store, v.element, .Mouse_Leave, v, proc(data: rawptr, _: ^dom.Event) {(^Note_View)(data).note.hovered = false})
	sh_listen(&v.store, v.element, .Key_Down, v, proc(data: rawptr, e: ^dom.Event) {
		v := (^Note_View)(data)
		if e.target != v.element do return
		next: ^dom.Element
		switch e.key {
		case "Delete", "Backspace":
			next = dom.next_element(v.element)
			if next == nil do next = dom.previous_element(v.element)
			if next != nil do dom.focus(next)
			else do editor_area_focus(v.note.owner.w)
			base_ui.event_helper_stop(e, true)
			close_note(v.note)
			return
		case "ArrowDown": next = dom.next_element(v.element)
		case "ArrowUp": next = dom.previous_element(v.element)
		case "ArrowRight", "ArrowLeft":
			v.note.expanded = e.key == "ArrowRight"
			dom.toggle_class(v.element, "expanded", v.note.expanded)
		case: return
		}
		if next != nil do dom.focus(next)
		base_ui.event_helper_stop(e, true)
	})
	if toast do dom.prepend_child(parent, v.element)
	else do dom.append_child(parent, v.element)
	view_render(v)
	return v
}

@(private = "file")
view_clear :: proc(v: ^Note_View) {
	if v.progress != nil do base_ui.progress_bar_destroy(v.progress)
	v.progress = nil
	for b in v.buttons {
		if b.button != nil do base_ui.button_destroy(b.button)
		sh_drop(b.link)
		sh_free_later(b)
	}
	clear(&v.buttons)
	dom.clear_children(v.element)
}

@(private = "file")
view_destroy :: proc(view: ^^Note_View) {
	v := view^
	view^ = nil
	if v == nil do return
	view_clear(v)
	delete(v.buttons)
	base.store_destroy(&v.store)
	sh_release(&v.element)
	sh_free_later(v)
}

@(private = "file")
view_render :: proc(v: ^Note_View) {
	view_clear(v)
	note := v.note
	dom.set_attribute(v.element, "aria-label", platform.with_severity_prefix(note.text, note.severity, context.temp_allocator))
	dom.toggle_class(v.element, "expanded", note.expanded || len(note.primary) > 0)
	item := sh_append(v.element, "notification-list-item")
	main_row := sh_append(item, "notification-list-item-main-row")
	icon, class := base.CODICON_INFO, "codicon-info"
	#partial switch note.severity {
	case .Warning: icon, class = base.CODICON_WARNING, "codicon-warning"
	case .Error: icon, class = base.CODICON_ERROR, "codicon-error"
	}
	dom.add_class(sh_icon(main_row, icon), "notification-list-item-icon", class)
	message := sh_append(main_row, "notification-list-item-message")
	for x in note.message {
		if x.href == "" {
			dom.set_text_utf8(sh_append(message, "", "span"), x.label)
			continue
		}
		b := new_button(v, nil)
		b.link = sh_clone(x.href)
		a := sh_append(message, "", "a")
		dom.set_attribute(a, "tabindex", "0")
		if x.title != "" do dom.set_attribute(a, "title", x.title)
		dom.set_text_utf8(a, x.label)
		open :: proc(data: rawptr, e: ^dom.Event) {
			if e.type == .Key_Down && e.key != "Enter" && e.key != " " do return
			base_ui.event_helper_stop(e, true)
			b := (^Note_Button)(data)
			open_link(b.note.owner.w, b.link)
		}
		_ = dom.add_listener(a, .Click, b, open)
		_ = dom.add_listener(a, .Key_Down, b, open)
	}
	bar := sh_append(main_row, "notification-list-item-toolbar-container")
	tool :: proc(v: ^Note_View, bar: ^dom.Element, icon: base.Theme_Icon, title: string, run: proc(data: rawptr, e: ^dom.Event)) {
		a := sh_append(bar, "notification-action", "a")
		dom.add_class(a, base.theme_icon_as_class_name(icon, context.temp_allocator))
		dom.set_attribute(a, "role", "button")
		dom.set_attribute(a, "tabindex", "0")
		dom.set_attribute(a, "aria-label", title)
		dom.set_attribute(a, "title", title)
		_ = dom.add_listener(a, .Click, v.note, run)
		_ = dom.add_listener(a, .Key_Down, v.note, run)
	}
	pressed :: proc(e: ^dom.Event) -> bool {
		if e.type == .Key_Down && e.key != "Enter" && e.key != " " do return false
		base_ui.event_helper_stop(e, true)
		return true
	}
	if len(note.secondary) > 0 || note.never != nil || note.source.id != "" do tool(v, bar, base.CODICON_GEAR, "More Actions...", proc(data: rawptr, e: ^dom.Event) {
		if pressed(e) do show_more((^Note)(data), e.current_target)
	})
	tool(v, bar, base.CODICON_CLOSE, "Clear Notification", proc(data: rawptr, e: ^dom.Event) {
		if pressed(e) do close_note((^Note)(data))
	})
	if note.source.label != "" || len(note.primary) > 0 {
		details := sh_append(item, "notification-list-item-details-row")
		source := sh_append(details, "notification-list-item-source")
		if note.source.label != "" do dom.set_text_utf8(source, joined("Source: ", note.source.label))
		box := sh_append(details, "notification-list-item-buttons-container")
		for action, i in note.primary {
			b := new_button(v, action)
			b.button = base_ui.button_create(box, {styles = platform_ui.DEFAULT_BUTTON_STYLES, secondary = i > 0, disabled = !action.enabled, small = true})
			base_ui.button_set_label(b.button, action.label)
			_ = base.subscribe(&b.button.on_did_click, b, proc(data: rawptr, _: ^dom.Event) {
				b := (^Note_Button)(data)
				run_action(b.note, b.action)
			})
		}
	}
	v.progress = base_ui.progress_bar_create(item, platform_ui.DEFAULT_PROGRESS_BAR_STYLES)
	view_progress(v)
}

@(private = "file")
new_button :: proc(v: ^Note_View, action: ^base.Action) -> ^Note_Button {
	b := sh_new(Note_Button)
	b.note, b.action = v.note, action
	append(&v.buttons, b)
	return b
}

@(private = "file")
run_action :: proc(note: ^Note, action: ^base.Action) {
	is_prompt := note.prompt != nil
	base.promise_release(base.action_run(action))
	if !is_prompt do close_note(note) // a prompt closes itself, unless it wants to stay
}

@(private = "file")
show_more :: proc(note: ^Note, anchor: ^dom.Element) {
	m := simple_menu_create(note.owner.w)
	// By number: the note may be gone when the entry is chosen
	find :: proc(m: ^Simple_Menu, handle: string) -> ^Note {
		for x in m.w.notifications.notes do if fmt.tprintf("%p", x) == handle do return x
		return nil
	}
	key := fmt.tprintf("%p", note)
	for action, i in note.secondary {
		simple_menu_add(m, fmt.tprintf("%s:%d", key, i), action.label, enabled = action.enabled, checked = action.checked, run = proc(m: ^Simple_Menu, id: string) {
			at := strings.index_byte(id, ':')
			x := find(m, id[:at])
			i := 0
			for c in id[at + 1:] do i = i * 10 + int(c - '0')
			if x != nil && i < len(x.secondary) do run_action(x, x.secondary[i])
		})
	}
	if note.never != nil {
		if len(note.secondary) > 0 do simple_menu_separator(m)
		simple_menu_add(m, key, "Don't Show Again", run = proc(m: ^Simple_Menu, id: string) {
			x := find(m, id)
			if x == nil do return
			n := x.never.? or_else {}
			platform.storage_service_store(m.w.services.storage, n.id, true, storage_scope(n), .User)
			close_note(x)
		})
	}
	if note.source.id != "" {
		simple_menu_add(m, key, joined("Turn Off Info and Warning Notifications from '", note.source.label, "'"), run = proc(m: ^Simple_Menu, id: string) {
			x := find(m, id)
			if x == nil do return
			s := &m.w.notifications.service
			s.set_source_filter(s.data, {source = x.source, filter = .Error})
		})
	}
	simple_menu_show(m, anchor)
}

@(private = "file")
rerender :: proc(note: ^Note) {
	if note.closed do return
	if note.toast != nil do view_render(note.toast)
	if note.row != nil do view_render(note.row)
}

@(private = "file")
view_progress :: proc(v: ^Note_View) {
	p, active := v.note.progress.?
	if !active do base_ui.progress_bar_hide(v.progress)
	else if p.infinite || p.total == nil {
		base_ui.progress_bar_infinite(v.progress)
		base_ui.progress_bar_show(v.progress)
	} else {
		base_ui.progress_bar_total(v.progress, f64(p.total.? or_else 100))
		if v.note.worked > 0 do base_ui.progress_bar_set_worked(v.progress, f64(v.note.worked))
		base_ui.progress_bar_show(v.progress)
	}
}

@(private = "file")
update_progress :: proc(note: ^Note) {
	if note.closed do return
	if note.toast != nil do view_progress(note.toast)
	if note.row != nil do view_progress(note.row)
}

@(private = "file")
show_toast :: proc(note: ^Note) {
	n := note.owner
	if note.toast != nil || count_toasts(n) >= MAX_TOASTS do return
	note.toast = view_create(note, n.toasts, true)
	note.was_toast = true
	set_visible(note, true)
	if !note.sticky do arm(note)
	refresh(n)
}

@(private = "file")
count_toasts :: proc(n: ^Notifications) -> (count: int) {
	for x in n.notes do if x.toast != nil do count += 1
	return
}

@(private = "file")
fill_toasts :: proc(n: ^Notifications) {
	if n.center_visible || n.w.closing do return
	#reverse for x in n.notes do if x.toast == nil && !x.was_toast && !x.closed && wants_toast(x) do show_toast(x)
}

@(private = "file")
arm :: proc(note: ^Note) {
	delay := 10000.0
	#partial switch note.severity {
	case .Warning: delay = 12000
	case .Error: delay = 15000
	}
	note.timer = base.set_timeout(delay, note, proc(data: rawptr) {
		note := (^Note)(data)
		note.timer = {}
		if note.toast == nil do return
		// Stays while someone reads it, and while nobody can see it
		if note.hovered || dom.contains(note.toast.element, dom.active_element(note.owner.w.doc)) || !dom.has_focus(note.owner.w.doc) {
			arm(note)
			return
		}
		hide_toast(note)
	})
}

@(private = "file")
hide_toast :: proc(note: ^Note) {
	sh_clear_timer(&note.timer)
	view_destroy(&note.toast)
	note.hovered = false
	set_visible(note, note.row != nil)
	fill_toasts(note.owner)
	refresh(note.owner)
}

@(private = "file")
show_row :: proc(note: ^Note) {
	if note.row != nil do return
	n := note.owner
	note.row = view_create(note, n.center_list, false)
	if n.notes[0] == note do dom.prepend_child(n.center_list, note.row.element)
	set_visible(note, true)
}

@(private = "file")
set_visible :: proc(note: ^Note, visible: bool) {
	if (note.handle.visible.? or_else false) == visible do return
	note.handle.visible = visible
	base.fire(&note.handle.on_did_change_visibility, visible)
}

@(private = "file")
refresh :: proc(n: ^Notifications) {
	dom.set_text_utf8(n.center_title, "No new notifications" if len(n.notes) == 0 else "Notifications")
	sh_show(n.toasts, count_toasts(n) > 0 && !n.center_visible)
	platform.context_key_set(n.key_toasts, count_toasts(n) > 0 && !n.center_visible)
	if n.bell != nil && !n.w.closing do status_bar_update_entry(n.bell, bell_entry(n))
}

@(private = "file")
bell_entry :: proc(n: ^Notifications) -> Status_Bar_Entry {
	icon := "$(bell-slash)" if n.do_not_disturb else "$(bell)"
	if n.unread > 0 && !n.center_visible do icon = "$(bell-slash-dot)" if n.do_not_disturb else "$(bell-dot)"
	tooltip := "No Notifications"
	if n.center_visible do tooltip = "Hide Notifications"
	else if n.unread > 0 do tooltip = fmt.tprintf("%d New Notification%s", n.unread, "" if n.unread == 1 else "s")
	else if len(n.notes) > 0 do tooltip = "No New Notifications"
	if n.do_not_disturb do tooltip = joined(tooltip, " (Do Not Disturb)")
	return {name = "Notifications", text = icon, aria_label = tooltip, tooltip = tooltip, command = "notifications.toggleList"}
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands

notifications_show_center :: proc(w: ^Workbench, visible: bool) {
	n := w.notifications
	if n.center_visible == visible do return
	had_focus := dom.contains(n.center, dom.active_element(w.doc))
	n.center_visible = visible
	n.unread = 0
	platform.context_key_set(n.key_center, visible)
	sh_show(n.center, visible)
	if visible {
		for note in n.notes {
			sh_clear_timer(&note.timer)
			view_destroy(&note.toast)
			note.was_toast = true
		}
		for note in n.notes do show_row(note)
		// view_create appends, so the order is that of the list
		for note in n.notes do dom.append_child(n.center_list, note.row.element)
		if len(n.notes) > 0 do dom.focus(n.notes[0].row.element)
		else do dom.focus(n.center)
	} else {
		for note in n.notes {
			view_destroy(&note.row)
			set_visible(note, false)
		}
		if had_focus do editor_area_focus(w)
	}
	refresh(n)
}

notifications_is_center_visible :: proc(w: ^Workbench) -> bool {return w.notifications.center_visible}

notifications_hide_toasts :: proc(w: ^Workbench) {
	for note in w.notifications.notes do note.was_toast = true
	for note in w.notifications.notes do if note.toast != nil do hide_toast(note)
}

notifications_focus_toasts :: proc(w: ^Workbench) {
	if first := w.notifications.toasts.first; first != nil do dom.focus(first)
}

// Keeps those that show progress.
notifications_clear_all :: proc(w: ^Workbench) {
	n := w.notifications
	for i := len(n.notes) - 1; i >= 0; i -= 1 {
		if i < len(n.notes) && n.notes[i].progress == nil do close_note(n.notes[i])
	}
	notifications_show_center(w, false)
}

notifications_do_not_disturb :: proc(w: ^Workbench) -> bool {return w.notifications.do_not_disturb}

// For a while, without remembering it. The command toggles it for good.
notifications_set_do_not_disturb :: proc(w: ^Workbench, on: bool) {
	n := w.notifications
	if n.do_not_disturb == on do return
	n.do_not_disturb = on
	if on do for note in n.notes do if note.toast != nil && note.severity != .Error && note.priority != .Urgent do hide_toast(note)
	refresh(n)
	base.fire(&n.service.on_did_change_filter, struct{}{})
}

@(private = "file")
set_do_not_disturb :: proc(n: ^Notifications, on: bool) {
	notifications_set_do_not_disturb(n.w, on)
	platform.storage_service_store(n.w.services.storage, DO_NOT_DISTURB_KEY, on, .Application, .Machine)
}

notifications_toggle_do_not_disturb :: proc(w: ^Workbench) {set_do_not_disturb(w.notifications, !w.notifications.do_not_disturb)}

@(private = "file")
save_filters :: proc(n: ^Notifications) {
	a := context.temp_allocator
	list := base.js_array_create(a)
	for f in n.filters {
		o := base.js_object_create(a)
		base.js_object_set(o, "id", f.id)
		base.js_object_set(o, "label", f.label)
		base.js_object_set(o, "errorsOnly", f.filter == .Error)
		append(&list.items, o)
	}
	platform.storage_service_store(n.w.services.storage, SOURCE_FILTERS_KEY, list, .Application, .Machine)
}

// ---------------------------------------------------------------------------------------------------------------------
// Messages in the status bar, one at a time

@(private = "file")
show_status :: proc(data: rawptr, message: platform.Notification_Message, options: platform.Status_Message_Options) -> platform.Status_Handle {
	n := (^Notifications)(data)
	clear_status(n)
	s := &n.message
	s.id += 1
	switch m in message {
	case string: s.text = sh_clone(m)
	case base.Error_Info: s.text = sh_clone(m.message)
	case platform.Notification_Text:
		b := strings.builder_make(sh_heap())
		for x in m.nodes do strings.write_string(&b, x.label)
		s.text = strings.to_string(b)
	}
	show :: proc(data: rawptr) {
		n := (^Notifications)(data)
		n.message.show = {}
		if n.w.status_bar == nil do return
		// Icons in foreign text are only text
		text := base.escape_icons(n.message.text, context.temp_allocator)
		n.message.item = status_bar_add_entry(n.w, {name = "Status Message", text = text, aria_label = n.message.text}, "status.message", .Left, -1e9)
	}
	if delay, ok := options.show_after.?; ok && delay > 0 do s.show = base.set_timeout(delay, n, show)
	else do show(n)
	if delay, ok := options.hide_after.?; ok do s.hide = base.set_timeout(delay, n, proc(data: rawptr) {
		n := (^Notifications)(data)
		n.message.hide = {}
		clear_status(n)
	})
	return {data = n, id = s.id, close = proc(data: rawptr, id: u64) {
		n := (^Notifications)(data)
		if n.message.id == id do clear_status(n)
	}}
}

@(private = "file")
clear_status :: proc(n: ^Notifications) {
	s := &n.message
	sh_clear_timer(&s.show)
	sh_clear_timer(&s.hide)
	if s.item != nil && n.w.status_bar != nil do status_bar_remove_entry(s.item)
	sh_drop(s.text)
	s.item, s.text = nil, ""
}
