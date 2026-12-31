// Ported from vscode/src/vs/platform/commands/common/commands.ts and
// vscode/src/vs/editor/standalone/browser/standaloneServices.ts (StandaloneCommandService) (MIT)
package platform

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"

// Runs a command. The arguments are borrowed for the call; read them with command_arg_js or a type assertion. nil means
// "done, no result"; otherwise return a promise reference (command_result, base.promise_rejected).
Command_Handler :: proc(data: rawptr, services: ^Services, args: []any) -> ^base.Promise(base.Js_Value)

Command :: struct {
	id:       string, // borrowed until the command is deregistered
	data:     rawptr,
	handler:  Command_Handler,
	metadata: ^Command_Metadata, // optional, borrowed
}

Command_Metadata :: struct {
	description: string,
	args:        []Command_Argument,
	returns:     string,
}

// Upstream's TypeConstraint as `typeof` strings; Predicate calls `constraint`.
Command_Argument_Type :: enum u8 {
	Any,
	String,
	Number,
	Boolean,
	Object,
	Predicate,
}

Command_Argument :: struct {
	name:        string,
	is_optional: bool,
	description: string,
	type:        Command_Argument_Type,
	constraint:  proc(arg: any) -> bool,
	schema:      ^base.Json_Schema,
}

// ---------------------------------------------------------------------------------------------------------------------
// Registry

// One global instance, see get_commands_registry. Main thread only.
Commands_Registry :: struct {
	commands:                base.Js_Map(string, ^Command_List), // keys belong to the lists
	on_did_register_command: base.Emitter(string),
}

@(private = "file")
Command_List :: struct {
	id:   string,
	list: base.Linked_List(Command), // the newest registration first; it wins
}

@(private = "file")
Command_Registration :: struct {
	list: ^Command_List,
	node: ^base.Linked_List_Node(Command),
}

@(private = "file")
commands_registry: Commands_Registry

get_commands_registry :: proc() -> ^Commands_Registry {
	r := &commands_registry
	if r.commands.entries.allocator.procedure == nil do base.js_map_init(&r.commands, heap())
	return r
}

@(private)
commands_registry_shutdown :: proc() {
	r := &commands_registry
	cursor: base.Js_Map_Cursor
	for _, list in base.js_map_next(&r.commands, &cursor) {
		base.linked_list_clear(&list.list)
		delete(list.id, heap())
		free(list, heap())
	}
	base.js_map_destroy(&r.commands)
	base.emitter_destroy(&r.on_did_register_command)
	r^ = {}
}

commands_registry_register_command :: proc {
	commands_registry_register_command_struct,
	commands_registry_register_command_handler,
}

commands_registry_register_command_handler :: proc(id: string, data: rawptr, handler: Command_Handler) -> base.Disposable {
	return commands_registry_register_command_struct({id = id, data = data, handler = handler})
}

// The Disposable removes this registration again; an older one with the same id becomes active.
commands_registry_register_command_struct :: proc(command: Command) -> base.Disposable {
	assert(command.id != "" && command.handler != nil, "invalid command")
	r := get_commands_registry()
	list := base.js_map_get(&r.commands, command.id) or_else nil
	if list == nil {
		list = new(Command_List, heap())
		list.id = strings.clone(command.id, heap())
		base.js_map_set(&r.commands, list.id, list)
	}
	registration := new(Command_Registration, heap())
	{
		context.allocator = heap()
		registration^ = {list, base.linked_list_unshift(&list.list, command)}
	}
	base.fire(&r.on_did_register_command, list.id) // tell the world about this command
	return base.to_disposable(registration, proc(data: rawptr) {
		reg := cast(^Command_Registration)data
		defer free(reg, heap())
		reg_list := reg.list
		context.allocator = heap()
		base.linked_list_remove(&reg_list.list, reg.node)
		if !base.linked_list_is_empty(&reg_list.list) do return
		base.js_map_delete(&get_commands_registry().commands, reg_list.id)
		delete(reg_list.id, heap())
		free(reg_list, heap())
	})
}

@(private = "file")
Command_Alias :: struct {
	new_id:       string,
	registration: base.Disposable,
}

commands_registry_register_command_alias :: proc(old_id, new_id: string) -> base.Disposable {
	alias := new(Command_Alias, heap())
	alias.new_id = strings.clone(new_id, heap())
	alias.registration = commands_registry_register_command_handler(old_id, alias, proc(data: rawptr, services: ^Services, args: []any) -> ^base.Promise(base.Js_Value) {
		return command_service_execute_command(services.commands, (cast(^Command_Alias)data).new_id, ..args)
	})
	return base.to_disposable(alias, proc(data: rawptr) {
		a := cast(^Command_Alias)data
		base.dispose(&a.registration)
		delete(a.new_id, heap())
		free(a, heap())
	})
}

commands_registry_get_command :: proc(id: string) -> (command: Command, ok: bool) #optional_ok {
	list := base.js_map_get(&get_commands_registry().commands, id) or_return
	return base.linked_list_first(&list.list)
}

// The slice is owned by the caller. In the order of the first registration of each id.
commands_registry_get_commands :: proc(allocator := context.allocator) -> []Command {
	r := get_commands_registry()
	out := make([dynamic]Command, 0, base.js_map_len(&r.commands), allocator)
	cursor: base.Js_Map_Cursor
	for _, list in base.js_map_next(&r.commands, &cursor) {
		if command, ok := base.linked_list_first(&list.list); ok do append(&out, command)
	}
	return out[:]
}

// The command 'noop'. Call once at startup.
register_common_commands :: proc() {
	_ = commands_registry_register_command_handler("noop", nil, proc(_: rawptr, _: ^Services, _: []any) -> ^base.Promise(base.Js_Value) {return nil})
}

// ---------------------------------------------------------------------------------------------------------------------
// Arguments and results

// An argument as a JS value, borrowed for the call: a Js_Value as it is, and the usual Odin types converted. nil when the
// argument is missing or of another type.
command_arg_js :: proc(args: []any, i: int) -> base.Js_Value {
	if i >= len(args) do return nil
	switch v in args[i] {
	case base.Js_Value: return v
	case bool: return v
	case string: return v
	case f64: return v
	case f32: return f64(v)
	case int: return f64(v)
	case i32: return f64(v)
	case i64: return f64(v)
	case u32: return f64(v)
	case base.Js_Null: return v
	case ^base.Js_Array: return v
	case ^base.Js_Object: return v
	}
	return nil
}

// A promise reference for the caller of the handler. Takes over the value, which must come from command_result_allocator.
command_result :: proc(value: base.Js_Value) -> ^base.Promise(base.Js_Value) {
	return base.promise_resolved(value, command_result_destroy)
}

command_result_create :: proc() -> ^base.Promise(base.Js_Value) {
	return base.promise_create(base.Js_Value, command_result_destroy)
}

command_result_allocator :: proc() -> runtime.Allocator {
	return heap()
}

command_result_destroy :: proc(value: base.Js_Value) {
	base.js_value_destroy(value, heap())
}

@(private = "file")
validate_constraints :: proc(args: []any, metadata: ^Command_Metadata) -> base.Error {
	if metadata == nil do return nil
	for argument, i in metadata.args {
		if i >= len(args) do break
		value := command_arg_js(args, i)
		ok := true
		name: string
		switch argument.type {
		case .Any:
		case .String:
			name = "string"
			_, ok = value.(string)
		case .Number:
			name = "number"
			_, ok = value.(f64)
		case .Boolean:
			name = "boolean"
			_, ok = value.(bool)
		case .Object:
			name = "object"
			#partial switch _ in value {
			case string, f64, bool: ok = false
			case nil: ok = args[i] != nil // a pointer to something else
			}
		case .Predicate:
			if argument.constraint != nil && !argument.constraint(args[i]) {
				return base.error_create("argument does not match one of these constraints: arg instanceof constraint, arg.constructor === constraint, nor constraint(arg) === true")
			}
		}
		if !ok do return base.error_format(.Error, "argument does not match constraint: typeof %s", name)
	}
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Service

// Borrowed for the call.
Command_Event :: struct {
	command_id: string,
	args:       []any,
}

// Owned by Services.
Command_Service :: struct {
	services:                ^Services,
	on_will_execute_command: base.Emitter(Command_Event),
	on_did_execute_command:  base.Emitter(Command_Event),
}

command_service_create :: proc(services: ^Services) -> ^Command_Service {
	s := new(Command_Service, heap())
	s.services = services
	return s
}

command_service_destroy :: proc(s: ^Command_Service) {
	base.emitter_destroy(&s.on_will_execute_command)
	base.emitter_destroy(&s.on_did_execute_command)
	free(s, heap())
}

// Never nil; the reference belongs to the caller. Rejected when the command does not exist. The arguments are borrowed until
// this returns.
command_service_execute_command :: proc(s: ^Command_Service, id: string, args: ..any) -> ^base.Promise(base.Js_Value) {
	command, ok := commands_registry_get_command(id)
	if !ok do return base.promise_rejected(base.Js_Value, base.error_format(.Error, "command '%s' not found", id))
	base.fire(&s.on_will_execute_command, Command_Event{id, args})
	if err := validate_constraints(args, command.metadata); err != nil do return base.promise_rejected(base.Js_Value, err)
	result := command.handler(command.data, s.services, args)
	base.fire(&s.on_did_execute_command, Command_Event{id, args})
	return result if result != nil else command_result(nil)
}

// Fire and forget: a failure goes to the notification service, or to the unexpected error handler without one.
command_service_run :: proc(s: ^Command_Service, id: string, args: ..any) {
	p := command_service_execute_command(s, id, ..args)
	_ = base.promise_then(p, s.services, proc(data: rawptr, _: base.Js_Value, err: base.Error) {
		if err == nil || base.is_cancellation_error(err) do return
		services := cast(^Services)data
		if services.notification != nil {
			notification_service_error(services.notification, base.get_error_message(err))
		} else {
			fmt.eprintln(base.get_error_message(err))
		}
	})
	base.promise_release(p)
}
