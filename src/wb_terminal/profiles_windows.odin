// Written for Hypercode; defaults follow vscode/src/vs/workbench/contrib/terminal/common/terminalPlatformConfiguration.ts and
// vscode/src/vs/platform/terminal/node/terminalProfiles.ts (MIT)
package wb_terminal

import "base:runtime"
import "core:strings"
import win "core:sys/windows"
import "hc:base"

// The last part of the settings that differ between systems.
@(private)
OS_KEY :: "windows"

// There is no list of shells.
@(private)
SHELL_LIST :: ""

// Where programs are when PATH does not have them. Only what the system names is looked at, see system_program.
@(private)
PROGRAM_FOLDERS := [0]string{}

@(private)
Default_Profile :: struct {
	name, path, icon: string,
	login:            bool,
}

// The paths are looked up by system_program. A profile whose program is missing is not shown.
@(private)
DEFAULT_PROFILES := [?]Default_Profile {
	{"PowerShell", "pwsh", "terminal-powershell", false},
	{"Windows PowerShell", "powershell", "terminal-powershell", false},
	{"Command Prompt", "cmd", "terminal-cmd", false},
	{"Git Bash", "git-bash", "terminal-git-bash", true},
	{"WSL", "wsl", "terminal-linux", false},
}

@(private = "file")
first_program :: proc(allocator: runtime.Allocator, paths: ..string) -> string {
	for path in paths do if path != "" && base.win_is_program(path) do return strings.clone(path, allocator)
	return ""
}

// "" without the variable.
@(private = "file")
in_folder :: proc(variable, rest: string) -> string {
	folder := base.win_environment(variable)
	return strings.concatenate({base.win_editor_path(folder), rest}, context.temp_allocator) if folder != "" else ""
}

// The shells by the names that DEFAULT_PROFILES uses, where they are installed. "" for a name that is not one of them, and for one that is not
// there. `search_path` is the PATH of the terminals.
@(private)
system_program :: proc(name, search_path: string, allocator: runtime.Allocator) -> string {
	system := base.win_system_folder()
	in_system :: proc(system, rest: string) -> string {return strings.concatenate({system, rest}, context.temp_allocator)}
	switch name {
	case "pwsh":
		found := first_program(
			allocator,
			in_folder("ProgramW6432", "/PowerShell/7/pwsh.exe"),
			in_folder("ProgramFiles", "/PowerShell/7/pwsh.exe"),
			in_folder("LocalAppData", "/Microsoft/WindowsApps/pwsh.exe"), // from the Store
			in_folder("ProgramW6432", "/PowerShell/7-preview/pwsh.exe"),
			in_folder("USERPROFILE", "/.dotnet/tools/pwsh.exe"),
			in_folder("USERPROFILE", "/scoop/shims/pwsh.exe"),
		)
		return found if found != "" else base.win_find_program(name, search_path, allocator)
	case "powershell": return first_program(allocator, in_system(system, "/WindowsPowerShell/v1.0/powershell.exe"))
	case "cmd": return first_program(allocator, in_system(system, "/cmd.exe"))
	case "wsl":
		// The program is there without the feature; the key is there when a distribution is
		return first_program(allocator, in_system(system, "/wsl.exe")) if has_linux_distribution() else ""
	case "git-bash":
		if found := first_program(
			allocator,
			in_folder("ProgramW6432", "/Git/bin/bash.exe"),
			in_folder("ProgramFiles", "/Git/bin/bash.exe"),
			in_folder("ProgramFiles(x86)", "/Git/bin/bash.exe"),
			in_folder("LocalAppData", "/Programs/Git/bin/bash.exe"),
			in_folder("USERPROFILE", "/scoop/apps/git/current/bin/bash.exe"),
		); found != "" {
			return found
		}
		// Next to the git of the PATH: <folder>/cmd/git.exe
		git := base.win_find_program("git", search_path)
		if git == "" do return ""
		return first_program(allocator, strings.concatenate({base.path_dirname(base.path_dirname(git)), "/bin/bash.exe"}, context.temp_allocator))
	}
	return ""
}

@(private = "file")
has_linux_distribution :: proc() -> bool {
	STRING_VALUE :: 0x2
	CURRENT_USER := win.HKEY(~uintptr(0x7FFFFFFE)) // 0x80000001 as a negative number
	buffer: [64]u16
	size := u32(size_of(buffer))
	return win.RegGetValueW(CURRENT_USER, win.L(`Software\Microsoft\Windows\CurrentVersion\Lxss`), win.L("DefaultDistribution"), STRING_VALUE, nil, &buffer[0], &size) == 0
}
