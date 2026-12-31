// Ported from vscode/src/vs/workbench/contrib/terminal/browser/terminalInstance.ts, TerminalLabelComputer (MIT)
// and the template proc of vscode/src/vs/base/common/labels.ts (MIT)
// Titles and descriptions of tabs from templates such as "${process}${separator}${cwdFolder}".
package hc_terminal

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:ghostty"
import "hc:pty"

DEFAULT_TITLE_TEMPLATE :: "${process}"
DEFAULT_DESCRIPTION_TEMPLATE :: "${task}${separator}${local}${separator}${cwdFolder}"

// What the session cannot know by itself.
Title_Context :: struct {
	separator:             string, // "" = " - "
	static_title:          string, // name given by the user or an extension; wins over the template
	workspace_folder:      string, // path of the folder in which the terminal was started
	workspace_folder_name: string, // "" = last part of the path
	is_multi_root:         bool,
	is_task:               bool,
	is_local:              bool,   // a local terminal in a remote window
	host:                  string,
	fixed_cols:            int,
	fixed_rows:            int,
	progress:              Maybe(Progress), // the last Progress event
}

@(private = "file")
Segment_Kind :: enum u8 {
	Text,
	Variable,
	Separator,
}

@(private = "file")
Segment :: struct {
	value: string,
	kind:  Segment_Kind,
}

// `is_title` falls back to the process name when nothing is left. Icons appear as $(name). The caller owns the string.
format_title :: proc(s: ^Session, title_template: string, c: Title_Context, is_title := true, allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	template := strings.trim_space(title_template)
	if template == "" do return clone_string(s.process_name if is_title else "", allocator)
	if is_title && c.static_title != "" {
		static := remove_line_breaks(c.static_title)
		return clone_string(static if static != "" else remove_line_breaks(s.process_name), allocator)
	}

	segments := make([dynamic]Segment, context.temp_allocator)
	in_variable := false
	start := 0
	for i in 0 ..< len(template) {
		char := template[i]
		if char == '$' || in_variable && char == '{' {
			if i > start do append(&segments, Segment{template[start:i], .Text})
			in_variable, start = true, i + 1
		} else if char == '}' && in_variable {
			name := template[start:i]
			if name == "separator" {
				if len(segments) == 0 || segments[len(segments) - 1].kind != .Separator {
					append(&segments, Segment{c.separator if c.separator != "" else " - ", .Separator})
				}
			} else if value := title_variable(s, name, c, is_title); value != "" {
				append(&segments, Segment{value, .Variable})
			}
			in_variable, start = false, i + 1
		}
	}
	if start < len(template) && !in_variable do append(&segments, Segment{template[start:], .Text})

	b := strings.builder_make(context.temp_allocator)
	for segment, i in segments {
		// Separators need something on both sides.
		if segment.kind == .Separator {
			if i == 0 || i == len(segments) - 1 do continue
			if segments[i - 1].kind == .Separator || segments[i + 1].kind == .Separator do continue
		}
		strings.write_string(&b, segment.value)
	}
	label := strings.trim_space(remove_line_breaks(strings.to_string(b)))
	if label == "" && is_title do label = s.process_name
	return clone_string(label, allocator)
}

@(private = "file")
remove_line_breaks :: proc(text: string) -> string {
	out, _ := strings.remove_all(text, "\n", context.temp_allocator)
	out, _ = strings.remove_all(out, "\r", context.temp_allocator)
	out, _ = strings.remove_all(out, "\t", context.temp_allocator)
	return out
}

@(private = "file")
title_variable :: proc(s: ^Session, name: string, c: Title_Context, is_title: bool) -> string {
	context.allocator = context.temp_allocator
	spinner := "" if c.is_task else " $(loading~spin)"
	executing := commands_executing(s)
	switch name {
	case "cwd":
		return tildify(s.cwd.cwd if s.cwd.cwd != "" else s.initial_cwd)
	case "cwdFolder":
		// Only when it tells something: in multi-root workspaces, or away from the folder of the terminal.
		if s.cwd.cwd == "" || c.is_task && !is_title do return ""
		if !c.is_multi_root {
			if c.workspace_folder == "" do return ""
			same := strings.equal_fold(s.cwd.cwd, c.workspace_folder) if ODIN_OS != .Linux else s.cwd.cwd == c.workspace_folder
			if same do return ""
		}
		return base.path_basename(tildify(s.cwd.cwd))
	case "workspaceFolder":
		return base.path_basename(c.workspace_folder)
	case "workspaceFolderName":
		return c.workspace_folder_name if c.workspace_folder_name != "" else base.path_basename(c.workspace_folder)
	case "local":
		return "Local" if c.is_local else ""
	case "host":
		return c.host
	case "process":
		return s.process_name
	case "sequence":
		return session_title(s)
	case "task":
		return "Task" if c.is_task else ""
	case "fixedDimensions":
		if c.fixed_cols > 0 && c.fixed_rows > 0 do return fmt.tprintf("\u2194%d \u2195%d", c.fixed_cols, c.fixed_rows)
		if c.fixed_cols > 0 do return fmt.tprintf("\u2194%d", c.fixed_cols)
		if c.fixed_rows > 0 do return fmt.tprintf("\u2195%d", c.fixed_rows)
	case "shellType":
		switch s.shell_type {
		case .Bash:            return "bash"
		case .Zsh:             return "zsh"
		case .Fish:            return "fish"
		case .Pwsh:            return "pwsh"
		case .Unknown, .Other: return ""
		}
	case "shellCommand":
		if executing != nil && executing.confidence == .High do return strings.concatenate({s.prompt.value, spinner})
	case "shellPromptInput":
		input := prompt_input_combined(s, true, context.temp_allocator)
		return strings.concatenate({input, spinner}) if executing != nil else input
	case "progress":
		progress := c.progress.? or_break
		switch progress.state {
		case .Remove:        return ""
		case .Set:           return fmt.tprintf("%d%%", progress.value.? or_else 0)
		case .Error:         return "$(error)"
		case .Indeterminate: return "$(loading~spin)"
		case .Pause:         return "$(alert)"
		}
	}
	return ""
}

// Shortens the home directory to "~".
@(private = "file")
tildify :: proc(path: string) -> string {
	home := strings.trim_right(pty.home_directory(context.temp_allocator), "/")
	if ODIN_OS == .Windows || path == "" || home == "" do return path
	if len(path) < len(home) do return path
	same := path[:len(home)] == home if ODIN_OS == .Linux else strings.equal_fold(path[:len(home)], home)
	if !same do return path
	if len(path) == len(home) do return "~"
	if path[len(home)] != '/' do return path
	return strings.concatenate({"~", path[len(home):]}, context.temp_allocator)
}
