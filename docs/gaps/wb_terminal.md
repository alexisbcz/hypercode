# Gaps: `src/wb_terminal`

- **Windows and processes**: no auxiliary windows, no dragging terminals between windows or into the editor area, no attach/detach or process
  reconnect (no pty host), no `task.reconnection`.
- **Debugger**: external Terminal.app is not supported (`Terminal_Request.external`); only the shell's pid is returned.
- **Tasks**: no OS notification at the end. Version 0.1.0 files are refused with a message. No `task.slowProviderWarning`,
  `task.verboseLogging`. Detection stops at 6 folder levels or 5,000 folders. `tasks.json` is re-read on use (2 s cache), not watched.
- **Commands**: `selectToNextLine/PreviousLine`, picker next/previous navigation, `showEnvironmentContributions` and the accessible-view keys.
- **Settings**: `cursorStyleInactive`, `detectLocale`, `macOptionClickForcesSelection`, `showLinkHover`, `showCommandGuide`.
- **Different**: restored scrollback has no command decorations. `confirmOnKill` (`always`) and `confirmOnExit` (`hasChildProcesses`) are
  stricter than upstream.

## Linux

- Shells of the default profiles are not login shells, as in VS Code; macOS starts login shells.

## Windows

- Type-checked only.
- Profiles: PowerShell 7, Windows PowerShell, cmd, Git Bash, WSL. Not detected: Cygwin, a profile for each WSL distribution.
- cmd replaces `%NAME%` also in quotes, and a line that is typed has no way to prevent it: "Run in Terminal" with such an argument gets the value of the variable.
- The settings `quoting` and `options.shell` of tasks know PowerShell and cmd by the name of the program only.
