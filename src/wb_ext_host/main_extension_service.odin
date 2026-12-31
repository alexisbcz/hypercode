// Ported from vscode/src/vs/workbench/api/browser/mainThreadExtensionService.ts (MIT)
package wb_ext_host

import "core:fmt"
import "core:strings"
import "hc:base"
import x "hc:ext_host"
import "hc:platform"

@(private, rodata)
extension_service_methods := [?]x.Method {
	{"$getExtension", get_extension},
	{"$activateExtension", activate_extension},
	{"$onWillActivateExtension", proc(_: rawptr, _: ^x.Call) {}},
	{"$onDidActivateExtension", on_did_activate},
	{"$onExtensionActivationError", on_activation_error},
	{"$onExtensionRuntimeError", on_runtime_error},
	{"$setPerformanceMarks", proc(_: rawptr, _: ^x.Call) {}},
	{"$asBrowserUri", proc(_: rawptr, call: ^x.Call) {x.call_reply(call, x.call_arg(call, 0))}},
	{"$acquireExtensionLock", proc(_: rawptr, _: ^x.Call) {}}, // one host: nobody competes for it
	{"$releaseExtensionLock", proc(_: rawptr, _: ^x.Call) {}},
}

// An identifier on the wire: {value, _lower}.
@(private)
extension_name :: proc(s: ^Service, id: base.Js_Value) -> string {
	text := x.js_text(id, "value")
	if text == "" do text = id.(string) or_else ""
	if e := x.host_find_extension(s.host, text); e != nil do return e.label
	return text
}

@(private = "file")
get_extension :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	// Only of extensions that the host does not have; for those it has a list of its own
	if e := x.host_find_extension(s.host, x.call_text(call, 0)); e != nil do x.call_reply(call, x.rpc_json(e.manifest))
}

@(private = "file")
activate_extension :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	p := x.rpc_call(s.rpc, .Ext_Extension_Service, "$activate", x.call_arg(call, 0), x.call_arg(call, 1))
	answer(call, p)
}

@(private = "file")
on_did_activate :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	times := x.call_int(call, 1) + x.call_int(call, 2) + x.call_int(call, 3)
	output_log(s, .Info, fmt.tprintf("%s is active after %d ms", extension_name(s, x.call_json(call, 0)), times))
}

@(private = "file")
on_activation_error :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	name := extension_name(s, x.call_json(call, 0))
	message := x.js_text(x.call_json(call, 1), "message")
	if missing := x.js_text(x.call_json(call, 2), "dependency"); missing != "" do message = fmt.tprintf("it needs the extension '%s', which is not installed, is disabled or may not run in this folder.", missing)
	text := fmt.tprintf("The extension '%s' could not start: %s", name, message)
	output_log(s, .Error, text)
	if stack := x.js_text(x.call_json(call, 1), "stack"); stack != "" do output_log(s, .Error, stack)
	service := s.w.services.notification
	if service != nil do platform.notification_service_error(service, text)
}

@(private = "file")
on_runtime_error :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	output_log(s, .Error, fmt.tprintf("[%s] %s", extension_name(s, x.call_json(call, 0)), error_text(x.call_json(call, 1))))
}

// The stack starts with the message, mostly.
@(private)
error_text :: proc(v: base.Js_Value) -> string {
	message, stack := x.js_text(v, "message"), x.js_text(v, "stack")
	if stack == "" do return message if message != "" else base.js_value_stringify(v, allocator = context.temp_allocator)
	return stack if strings.contains(stack, message) else strings.concatenate({message, "\n", stack}, context.temp_allocator)
}
