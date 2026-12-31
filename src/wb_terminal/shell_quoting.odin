// Written for Hypercode; the rules follow vscode/src/vs/workbench/contrib/tasks/browser/terminalTaskSystem.ts and
// vscode/src/vs/workbench/contrib/debug/node/terminals.ts (MIT)
// What the shells of Windows need: they do not agree on how a text is quoted.
package wb_terminal

import "core:strings"

@(private)
Shell_Kind :: enum u8 {
	Posix, // also Git Bash and WSL
	Power_Shell,
	Cmd,
}

// By the name of the program.
@(private)
shell_kind :: proc(name: string) -> Shell_Kind {
	lower := strings.to_lower(name, context.temp_allocator)
	if strings.contains(lower, "pwsh") || strings.contains(lower, "powershell") do return .Power_Shell
	return .Cmd if lower == "cmd" || lower == "cmd.exe" else .Posix
}

// Nothing in it means anything then. PowerShell takes the round quotes for straight ones.
@(private)
power_shell_quote :: proc(text: string) -> string {
	out := text
	for q in ([?]string{"'", "\u2018", "\u2019", "\u201a", "\u201b"}) do out, _ = strings.replace_all(out, q, strings.concatenate({q, q}, context.temp_allocator), context.temp_allocator)
	return strings.concatenate({"'", out, "'"}, context.temp_allocator)
}

// cmd.exe still replaces %NAME% in quotes; a line that is typed has no way to prevent that.
@(private)
cmd_quote :: proc(text: string) -> string {
	if text != "" && !strings.contains_any(text, " \t\"^&|<>(),;=!") do return strings.clone(text, context.temp_allocator)
	inner, _ := strings.replace_all(text, "\"", "\"\"", context.temp_allocator)
	return strings.concatenate({"\"", inner, "\""}, context.temp_allocator)
}

// The line that runs a file.
@(private)
file_command :: proc(shell, path: string) -> string {
	switch shell_kind(shell) {
	case .Power_Shell: return strings.concatenate({"& ", power_shell_quote(path)}, context.temp_allocator)
	case .Cmd:
		native, _ := strings.replace_all(path, "/", "\\", context.temp_allocator) // a slash would start an option
		return cmd_quote(native)
	case .Posix:
	}
	return shell_quote(path)
}
