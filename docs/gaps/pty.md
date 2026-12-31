# Gaps: pty

Status: type-checked only, never run.

- `pty.odin` is OS-neutral; a backend provides the `os_*` procs, as in `pty_posix.odin`.

## Linux

- The name of the program in front comes from `/proc` (`cmdline`, then `comm`), for a script it is that of its interpreter.

## Windows

- ConPTY (Windows 10 1809). Checked on Windows Server 2025 by `scripts/windows_sys_test`.
- The current folder of a shell is unknown to the system, so without shell integration a terminal keeps its first folder.
- There are no signals: `Interrupt` types Ctrl+C, `Hangup` closes the console, `Terminate` and `Kill` end the console programs at once. `Quit`, `Continue`, `User_1` and `User_2` do nothing.
- Closing a terminal ends its console programs; programs with windows that were started from it stay open, as in a console of Windows.
- The program in front is guessed: the newest child of the shell.
