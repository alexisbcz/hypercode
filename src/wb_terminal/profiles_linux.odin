// Written for Hypercode; defaults follow vscode/src/vs/workbench/contrib/terminal/common/terminalPlatformConfiguration.ts (MIT)
package wb_terminal

// The last part of the settings that differ between systems.
@(private)
OS_KEY :: "linux"

@(private)
SHELL_LIST :: "/etc/shells"

// Where programs are when PATH does not have them.
@(private)
PROGRAM_FOLDERS := [?]string{"/bin", "/usr/bin", "/usr/local/bin", "/snap/bin", "/usr/sbin", "/sbin"}

@(private)
Default_Profile :: struct {
	name, path, icon: string,
	login:            bool,
}

// No login shells: the desktop session has read the profile already.
@(private)
DEFAULT_PROFILES := [?]Default_Profile {
	{"bash", "bash", "terminal-bash", false},
	{"zsh", "zsh", "", false},
	{"fish", "fish", "", false},
	{"tmux", "tmux", "terminal-tmux", false},
	{"pwsh", "pwsh", "terminal-powershell", false},
}
