// Ported from vscode/src/vs/platform/terminal/node/terminalEnvironment.ts (MIT)
// Starts shells so that they load the shell integration scripts without changes to the user's configuration.
package hc_terminal

import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:pty"

Injection_Failure :: enum u8 {
	None,
	Disabled,              // by the options
	Unsupported_Shell,
	Unsupported_Arguments, // the shell gets arguments that do not combine with the script
	No_Temporary_Directory,
	Unsafe_Directory,      // the directory for the scripts belongs to somebody else
	Write_Failed,
}

@(private)
Injection :: struct {
	args: []string,
	env:  []pty.Env_Var,
}

@(private = "file") SCRIPT_BASH := #load("scripts/shellIntegration-bash.sh")
@(private = "file") SCRIPT_FISH := #load("scripts/shellIntegration.fish")
@(private = "file") SCRIPT_PWSH := #load("scripts/shellIntegration.ps1")
@(private = "file") SCRIPT_ZSH_RC := #load("scripts/shellIntegration-rc.zsh")
@(private = "file") SCRIPT_ZSH_PROFILE := #load("scripts/shellIntegration-profile.zsh")
@(private = "file") SCRIPT_ZSH_ENV := #load("scripts/shellIntegration-env.zsh")
@(private = "file") SCRIPT_ZSH_LOGIN := #load("scripts/shellIntegration-login.zsh")

shell_type_from_path :: proc(path: string) -> Shell_Type {
	name := base.path_basename(path)
	name = strings.trim_suffix(strings.to_lower(name, context.temp_allocator), ".exe")
	switch name {
	case "":                   return .Unknown
	case "bash":               return .Bash
	case "zsh":                return .Zsh
	case "fish":               return .Fish
	case "pwsh", "powershell": return .Pwsh
	}
	return .Other
}

// Arguments that mean "a login shell" (true) or "a normal shell" (false); not ok for others.
@(private = "file")
is_login :: proc(args: []string, shell: Shell_Type, login_option: bool) -> (login, ok: bool) {
	login = login_option
	for arg in args {
		lower := strings.to_lower(arg, context.temp_allocator)
		if shell == .Pwsh {
			switch lower {
			case "-l", "-login":     login = true
			case "-nol", "-nologo":
			case:                    return false, false
			}
			continue
		}
		switch lower {
		case "-l", "--login":        login = true
		case "-i", "--interactive":
		case:                        return false, false
		}
	}
	return login, true
}

// The result is temporary.
@(private)
shell_integration_injection :: proc(s: ^Session, options: Options) -> (injection: Injection, failure: Injection_Failure) {
	context.allocator = context.temp_allocator
	#partial switch s.shell_type {
	case .Unknown, .Other: return {}, .Unsupported_Shell
	}
	login, supported := is_login(options.args, s.shell_type, options.login)
	if !supported do return {}, .Unsupported_Arguments

	env := make([dynamic]pty.Env_Var)
	append(&env, pty.Env_Var{"VSCODE_INJECTION", "1"}, pty.Env_Var{"VSCODE_NONCE", s.nonce}, pty.Env_Var{"VSCODE_STABLE", "1"})
	if options.report_environment do append(&env, pty.Env_Var{"VSCODE_SHELL_ENV_REPORTING", "PATH,VIRTUAL_ENV,HOME,SHELL,PWD"})

	// path_helper on macOS and fish_user_paths put directories in front of PATH; the scripts restore the prefix after that.
	if options.path_prefix != "" && (s.shell_type == .Fish || ODIN_OS == .Darwin && login && s.shell_type != .Pwsh) {
		append(&env, pty.Env_Var{"VSCODE_PATH_PREFIX", options.path_prefix})
	}

	directory := script_directory(s.shell_type) or_return
	join :: proc(directory, name: string) -> string {return strings.concatenate({directory, "/", name})}
	args := make([dynamic]string)
	#partial switch s.shell_type {
	case .Bash:
		if login do append(&env, pty.Env_Var{"VSCODE_SHELL_LOGIN", "1"}) // --init-file excludes --login
		install_script(join(directory, "shellIntegration-bash.sh"), SCRIPT_BASH) or_return
		append(&args, "--init-file", join(directory, "shellIntegration-bash.sh"))
	case .Fish:
		install_script(join(directory, "shellIntegration.fish"), SCRIPT_FISH) or_return
		if login do append(&args, "-l")
		append(&args, "--init-command", strings.concatenate({`source "`, directory, `/shellIntegration.fish"`}))
	case .Pwsh:
		install_script(join(directory, "shellIntegration.ps1"), SCRIPT_PWSH) or_return
		if login do append(&args, "-l")
		append(&args, "-noexit", "-command")
		if ODIN_OS == .Windows {
			quoted, _ := strings.replace_all(directory, "'", "''") // a user name may have a $, which means something in double quotes
			append(&args, strings.concatenate({`try { . '`, quoted, `/shellIntegration.ps1' } catch {}`}))
		} else do append(&args, strings.concatenate({`. "`, directory, `/shellIntegration.ps1"`}))
	case .Zsh:
		install_script(join(directory, ".zshrc"), SCRIPT_ZSH_RC) or_return
		install_script(join(directory, ".zprofile"), SCRIPT_ZSH_PROFILE) or_return
		install_script(join(directory, ".zshenv"), SCRIPT_ZSH_ENV) or_return
		install_script(join(directory, ".zlogin"), SCRIPT_ZSH_LOGIN) or_return
		append(&args, "-il" if login else "-i")
		user_directory := ""
		for variable in options.env do if variable.name == "ZDOTDIR" do user_directory = variable.value.? or_else ""
		if user_directory == "" do user_directory = os.get_env("ZDOTDIR", context.temp_allocator)
		if user_directory == "" do user_directory = pty.home_directory(context.temp_allocator)
		append(&env, pty.Env_Var{"ZDOTDIR", directory}, pty.Env_Var{"USER_ZDOTDIR", user_directory})
	}
	return {args[:], env[:]}, .None
}

// <temporary directory>/<user>-hypercode-<shell>, writable by this user only.
@(private = "file")
script_directory :: proc(shell: Shell_Type) -> (path: string, failure: Injection_Failure) {
	temporary, err := os.temp_directory(context.temp_allocator)
	if err != nil do return "", .No_Temporary_Directory
	real, real_err := os.get_absolute_path(temporary, context.temp_allocator) // resolves links
	if real_err != nil do real = temporary
	if base.IS_WINDOWS do real = base.path_normalize(real, context.temp_allocator)
	user := os.get_env("USERNAME" when ODIN_OS == .Windows else "USER", context.temp_allocator)
	if user == "" || strings.contains_any(user, "/\\:" when ODIN_OS == .Windows else "/") do user = "unknown"
	name: string
	#partial switch shell {
	case .Zsh:  name = "zsh"
	case .Bash: name = "bash"
	case .Fish: name = "fish"
	case:       name = "pwsh"
	}
	path = strings.concatenate({strings.trim_right(real, "/"), "/", user, "-", PROGRAM_NAME, "-", name}, context.temp_allocator)
	return path, make_private_directory(path)
}

// Shells that are starting may be reading the file, so it only changes when it has to, and in one step.
@(private = "file")
install_script :: proc(path: string, script: []u8) -> Injection_Failure {
	if present, err := os.read_entire_file(path, context.temp_allocator); err == nil && slice.equal(present, script) do return .None
	fresh := strings.concatenate({path, ".", base.generate_uuid(context.temp_allocator)}, context.temp_allocator)
	if os.write_entire_file(fresh, script) != nil do return .Write_Failed
	if os.rename(fresh, path) != nil {
		os.remove(fresh)
		return .Write_Failed
	}
	return .None
}
