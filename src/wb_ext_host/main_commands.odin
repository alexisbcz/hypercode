// Ported from vscode/src/vs/workbench/api/browser/mainThreadCommands.ts (MIT)
// Commands of extensions run in the window that asks: the registry is shared by all windows, but each has its own extension host.
package wb_ext_host

import "core:fmt"
import "core:strings"
import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

@(private, rodata)
commands_methods := [?]x.Method {
	{"$registerCommand", register_command},
	{"$unregisterCommand", unregister_command},
	{"$fireCommandActivationEvent", fire_command_activation_event},
	{"$executeCommand", execute_command},
	{"$getCommands", get_commands},
}

@(private = "file")
register_command :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	id := x.call_text(call, 0)
	if id == "" || id in s.commands do return
	key := wb.sh_clone(id)
	s.commands[key] = extension_command_register(key)
}

@(private = "file")
unregister_command :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	key, registration := delete_key(&s.commands, x.call_text(call, 0))
	base.dispose(&registration)
	delete(key, heap())
}

@(private)
commands_disconnect :: proc(s: ^Service) {
	for _, &registration in s.commands do base.dispose(&registration)
	clear_keys(&s.commands)
}

@(private = "file")
fire_command_activation_event :: proc(data: rawptr, call: ^x.Call) {
	activate_quietly((^Service)(data), fmt.tprintf("onCommand:%s", x.call_text(call, 0)))
}

@(private = "file")
get_commands :: proc(_: rawptr, call: ^x.Call) {
	list := x.js_array()
	for c in platform.commands_registry_get_commands(context.temp_allocator) do append(&list.(^base.Js_Array).items, c.id)
	x.call_reply(call, x.rpc_json(list))
}

@(private = "file")
execute_command :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	id := x.call_text(call, 0)
	values := x.js_items(x.call_json(call, 1))
	command, known := platform.commands_registry_get_command(id)
	if x.call_bool(call, 2) && len(values) > 0 && !known {
		// The host tries again with the arguments as they were, in case an extension that starts now has the command
		p := activate(s, fmt.tprintf("onCommand:%s", id))
		defer base.promise_release(p)
		reply := x.call_defer(call)
		_ = wb.sh_finally(p, rawptr(uintptr(reply)), proc(data: rawptr) {x.reply_error(x.Reply(uintptr(data)), "$executeCommand:retry")})
		return
	}
	args := make([]any, len(values), context.temp_allocator)
	texts := make([]string, len(values), context.temp_allocator)
	for &v, i in values {
		args[i] = v
		// Commands of the editor take resources as texts
		if uri, ok := x.uri_of(v); ok && x.js_int(v, "$mid") == 1 && command.handler != run_extension_command {
			texts[i] = uri_key(uri)
			args[i] = texts[i]
		}
	}
	answer(call, platform.command_service_execute_command(s.w.services.commands, id, ..args), proc(value: base.Js_Value) -> x.Rpc_Value {
		return x.rpc_json(value) if value != nil else {}
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// From the editor to the extension

@(private = "file")
Command_Ref :: struct {
	id: string, // owned
}

// A command that an extension has, or that its manifest promises.
@(private)
extension_command_register :: proc(id: string) -> base.Disposable {
	Registered :: struct {
		ref:   ^Command_Ref,
		inner: base.Disposable,
	}
	r := wb.sh_new(Registered)
	r.ref = wb.sh_new(Command_Ref)
	r.ref.id = wb.sh_clone(id)
	r.inner = platform.commands_registry_register_command_handler(r.ref.id, r.ref, run_extension_command)
	return base.to_disposable(r, proc(data: rawptr) {
		r := (^Registered)(data)
		base.dispose(&r.inner)
		wb.sh_drop(r.ref.id)
		free(r.ref, heap())
		free(r, heap())
	})
}

// Resources come from menus as texts; an extension gets a Uri.
@(private = "file")
argument :: proc(args: []any, index: int, allocator := context.temp_allocator) -> base.Js_Value {
	if text, is_text := args[index].(string); is_text {
		if uri, ok := base.uri_parse(text, allocator = context.temp_allocator); ok && strings.contains(text, ":/") && uri.scheme != "http" && uri.scheme != "https" do return base.js_value_clone(x.js_uri(uri), allocator)
	}
	v := platform.command_arg_js(args, index)
	return base.js_value_clone(v, allocator) if v != nil else base.js_value_clone(NULL, allocator)
}

@(private = "file")
Pending_Command :: struct {
	window: int,
	id:     string, // owned
	args:   []base.Js_Value, // owned
	out:    Value_Promise,
}

@(private)
run_extension_command :: proc(data: rawptr, services: ^platform.Services, args: []any) -> Value_Promise {
	w := wb.workbench_of(services)
	s := service_of(w)
	id := (^Command_Ref)(data).id
	if s == nil do return base.promise_rejected(base.Js_Value, base.error_create("The extension host is not available."))
	c := wb.sh_new(Pending_Command)
	c^ = {w.id, wb.sh_clone(id), make([]base.Js_Value, len(args), heap()), platform.command_result_create()}
	for &v, i in c.args do v = argument(args, i, heap())
	out := base.promise_retain(c.out)
	if s.rpc != nil && id in s.commands {
		send_command(s, c)
		return out
	}
	if e, problem := missing_command(s, id); problem != "" {
		message := fmt.tprintf(problem, e)
		base.promise_reject(c.out, base.error_create(message))
		pending_command_free(c)
		return out
	}
	p := activate(s, fmt.tprintf("onCommand:%s", id))
	defer base.promise_release(p)
	_ = wb.sh_then(p, c, proc(data: rawptr, _: struct{}, err: base.Error) {
		c := (^Pending_Command)(data)
		s := service_in(c.window)
		switch {
		case s == nil || s.closing: base.promise_reject(c.out, base.cancellation_error())
		case s.rpc != nil && c.id in s.commands: send_command(s, c)
		case s.host != nil && s.host.state == .Failed: base.promise_reject(c.out, base.error_create(s.host.failure_text))
		case: base.promise_reject(c.out, base.error_create(fmt.tprintf("command '%s' not found", c.id)))
		}
		if s == nil || s.rpc == nil || c.id not_in s.commands do pending_command_free(c)
	}, nil)
	return out
}

// Why the extension of a command cannot run here; "" = it can. The text has a place for the name of the extension.
@(private = "file")
missing_command :: proc(s: ^Service, id: string) -> (name, problem: string) {
	if s.host == nil do return
	if s.host.state == .Failed do return s.host.failure_text, "%s"
	if s.host.trusted do return
	for e in s.host.extensions do if e.has_code && !e.untrusted {
		for c in contributed_commands(e.manifest) do if x.js_text(c, "command") == id {
			return e.label, "The extension '%s' does not run in Restricted Mode. Trust this folder to use it."
		}
	}
	return
}

@(private = "file")
pending_command_free :: proc(c: ^Pending_Command) {
	for v in c.args do base.js_value_destroy(v, heap())
	delete(c.args, heap())
	wb.sh_drop(c.id)
	base.promise_release(c.out)
	free(c, heap())
}

// Takes `c`.
@(private = "file")
send_command :: proc(s: ^Service, c: ^Pending_Command) {
	args := make([]x.Rpc_Value, len(c.args) + 1, context.temp_allocator)
	args[0] = x.rpc_json(c.id)
	for v, i in c.args do args[i + 1] = x.rpc_json(v)
	p := x.rpc_call(s.rpc, .Ext_Commands, "$executeContributedCommand", ..args)
	defer base.promise_release(p)
	_ = wb.sh_then(p, c, proc(data: rawptr, value: x.Rpc_Value, err: base.Error) {
		c := (^Pending_Command)(data)
		if err != nil do base.promise_reject(c.out, err)
		else do base.promise_resolve(c.out, base.js_value_clone(value.json, platform.command_result_allocator()))
	}, proc(data: rawptr) {
		c := (^Pending_Command)(data)
		if !base.promise_is_settled(c.out) do base.promise_reject(c.out, base.cancellation_error())
		pending_command_free(c)
	})
}
