// Ported from vscode/src/vs/workbench/api/browser/mainThreadMessageService.ts (MIT)
package wb_ext_host

import "core:fmt"
import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

@(private, rodata)
message_service_methods := [?]x.Method{{"$showMessage", show_message}}

@(private = "file")
Pending_Message :: struct {
	refs:    int,
	reply:   x.Reply,
	choices: []Message_Choice,
}

@(private = "file")
Message_Choice :: struct {
	message: ^Pending_Message,
	handle:  int, // -1 = none
	action:  ^base.Action, // of a notification; owned
}

@(private = "file")
release :: proc(data: rawptr) {
	m := (^Pending_Message)(data)
	m.refs -= 1
	if m.refs > 0 do return
	x.reply_value(m.reply, {}) // unless a button was used
	for c in m.choices do if c.action != nil do base.action_destroy(c.action)
	delete(m.choices, heap())
	free(m, heap())
}

@(private = "file")
show_message :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	severity := base.Severity(clamp(x.call_int(call, 0), 0, 3))
	message := x.call_text(call, 1)
	options := x.call_json(call, 2)
	commands := x.js_items(x.call_json(call, 3))
	m := wb.sh_new(Pending_Message)
	m^ = {1, x.call_defer(call), make([]Message_Choice, len(commands) + 1, heap())}
	for c, i in commands do m.choices[i] = {message = m, handle = x.js_int(c, "handle")}
	m.choices[len(commands)] = {message = m, handle = -1}
	if x.js_bool(options, "modal") do show_dialog(s, m, severity, message, x.js_text(options, "detail"), commands)
	else do show_notification(s, m, severity, message, options, commands)
}

@(private = "file")
show_notification :: proc(s: ^Service, m: ^Pending_Message, severity: base.Severity, message: string, options: base.Js_Value, commands: []base.Js_Value) {
	service := s.w.services.notification
	if service == nil {
		release(m)
		return
	}
	buttons := make([]^base.Action, len(commands), context.temp_allocator)
	for c, i in commands {
		buttons[i] = base.action_create(fmt.tprintf("_extension_message_handle_%d", x.js_int(c, "handle")), x.js_text(c, "title"), data = &m.choices[i], callback = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			c := (^Message_Choice)(data)
			x.reply_value(c.message.reply, x.rpc_json(num(c.handle)))
			return nil
		})
		m.choices[i].action = buttons[i]
	}
	label := x.js_text(options, "source", "label")
	handle := service.notify(service.data, {
		severity = severity,
		message  = message,
		source   = platform.Notification_Source{id = x.js_text(options, "source", "identifier", "value"), label = label if label != "" else "Extension"},
		actions  = {primary = buttons},
	})
	if handle == nil || handle == platform.no_op_notification_handle() {
		release(m)
		return
	}
	_ = base.subscribe(&handle.on_did_close, m, proc(data: rawptr, _: struct{}) {
		x.reply_value((^Pending_Message)(data).reply, {})
		// The callback of a button may still be on the stack
		base.set_timeout(0, data, release)
	})
}

@(private = "file")
show_dialog :: proc(s: ^Service, m: ^Pending_Message, severity: base.Severity, message, detail: string, commands: []base.Js_Value) {
	service := s.w.services.dialog
	if service == nil {
		release(m)
		return
	}
	run :: proc(data: rawptr, _: platform.Checkbox_Result) -> Value_Promise {
		c := (^Message_Choice)(data)
		if c.handle >= 0 do x.reply_value(c.message.reply, x.rpc_json(num(c.handle)))
		return nil
	}
	buttons := make([dynamic]platform.Prompt_Button, context.temp_allocator)
	cancel := platform.Prompt_Button{data = &m.choices[len(commands)], run = run}
	has_cancel := false
	for c, i in commands {
		b := platform.Prompt_Button{label = x.js_text(c, "title"), data = &m.choices[i], run = run}
		if x.js_bool(c, "isCloseAffordance") do cancel, has_cancel = b, true
		else do append(&buttons, b)
	}
	if !has_cancel do cancel.label = "Cancel" if len(buttons) > 0 else "OK"
	prompt: platform.Prompt
	prompt.type = platform.dialog_type_from_severity(severity)
	prompt.message = message
	if detail != "" do prompt.detail = detail
	prompt.buttons = buttons[:]
	prompt.cancel_button = cancel
	p := service.prompt(service.data, prompt)
	defer base.promise_release(p)
	_ = wb.sh_finally(p, m, proc(_: rawptr) {}, release)
}
