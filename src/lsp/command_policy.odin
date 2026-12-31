// Ported from monaco-editor/monaco-lsp-client/src/adapters/LspCommandPolicy.ts and LspCommands.ts (MIT)
package lsp

import "base:runtime"
import "core:strings"
import "hc:base"

// Local editor commands that a language server may trigger without further configuration.
// They only open editor UI and cannot modify the document or reach the host.
@(rodata)
DEFAULT_ALLOWED_LOCAL_COMMANDS := [?]string{"editor.action.triggerSuggest", "editor.action.triggerParameterHints"}

Resolved_Command_Kind :: enum u8 {
	None, // must not be executed
	Server, // send it back with client_execute_command
	Local, // a command of the editor
}

// Borrows from the command it was resolved from.
Resolved_Command :: struct {
	kind:      Resolved_Command_Kind,
	command:   string,
	title:     string,
	arguments: Maybe([]base.Js_Value),
}

// Decides how commands that come from a language server may be executed.
//
// Answers of a language server are untrusted input. A command is only executed if
// - the server advertised it (executeCommandProvider.commands): then it is sent back to the server with
//   workspace/executeCommand and never runs as a local editor command, or
// - it is an allowed local editor command (DEFAULT_ALLOWED_LOCAL_COMMANDS and the allowlist of the configuration).
//
// All other commands are dropped.
Command_Policy :: struct {
	allocator:              runtime.Allocator,
	allowed_local_commands: map[string]struct {}, // owns its keys
	server_commands:        map[string]int, // registration count; owns its keys
}

command_policy_init :: proc(p: ^Command_Policy, allowed_local_commands: []string = nil, allocator := context.allocator) {
	p.allocator = allocator
	p.allowed_local_commands.allocator = allocator
	p.server_commands.allocator = allocator
	allow :: proc(p: ^Command_Policy, command: string) {
		if command not_in p.allowed_local_commands do p.allowed_local_commands[strings.clone(command, p.allocator)] = {}
	}
	for command in DEFAULT_ALLOWED_LOCAL_COMMANDS do allow(p, command)
	for command in allowed_local_commands do allow(p, command)
}

command_policy_destroy :: proc(p: ^Command_Policy) {
	for command in p.allowed_local_commands do delete(command, p.allocator)
	delete(p.allowed_local_commands)
	for command in p.server_commands do delete(command, p.allocator)
	delete(p.server_commands)
	p^ = {}
}

// Dispose the result before the policy is destroyed.
command_policy_add_server_commands :: proc(p: ^Command_Policy, commands: []string) -> base.Disposable {
	Added :: struct {
		policy:   ^Command_Policy,
		commands: []string,
	}
	added := new(Added, p.allocator)
	added^ = {p, make([]string, len(commands), p.allocator)}
	for command, i in commands {
		added.commands[i] = strings.clone(command, p.allocator)
		if command in p.server_commands do p.server_commands[command] += 1
		else do p.server_commands[strings.clone(command, p.allocator)] = 1
	}
	return base.to_disposable(added, proc(data: rawptr) {
		self := cast(^Added)data
		policy := self.policy
		for command in self.commands {
			if count := policy.server_commands[command]; count > 1 {
				policy.server_commands[command] = count - 1
			} else {
				key, _ := delete_key(&policy.server_commands, command)
				delete(key, policy.allocator)
			}
			delete(command, policy.allocator)
		}
		delete(self.commands, policy.allocator)
		free(self, policy.allocator)
	})
}

command_policy_is_server_command :: proc(p: ^Command_Policy, command: string) -> bool {
	return command in p.server_commands
}

command_policy_resolve :: proc(p: ^Command_Policy, command: Maybe(Command)) -> Resolved_Command {
	c, ok := command.?
	if !ok || c.command == "" do return {}
	kind := Resolved_Command_Kind.None
	if command_policy_is_server_command(p, c.command) do kind = .Server
	else if c.command in p.allowed_local_commands do kind = .Local
	else do return {}
	return {kind, c.command, c.title, c.arguments}
}

// `command:` URIs execute local editor commands when opened, so links from a language server must not use them.
is_command_uri :: proc(target: string) -> bool {
	return base.starts_with_ignore_case(base.text_trim(target), "command:")
}
