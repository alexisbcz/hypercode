# Gaps: `src/wb_debug`

Tried on macOS with lldb-dap, debugpy, Delve and js-debug; see `docs/BUGS.md`. The memory view and the disassembly have not been tried.

## Left out
- **Extensions**: no contributed debuggers, dynamic configurations, visualizers, inline-value providers or `debug.installAdditionalDebuggers`.
  Adapters are lldb-dap, debugpy, delve and js-debug if installed, plus `debug.adapters.custom` of the user settings. Never a download.
- **Places without a counterpart**: `debug.toolBarLocation = commandCenter`, the touch bar, notebook cells and their variables, comments, chat and testing hooks,
  the call stack widget of the multi-file view, auxiliary windows.
- **Accessible views** and accessibility signals; the console says when it was cleared.
- **Settings of upstream that have no effect are not registered.**

## Different
- `debug.inlineValues = auto` is the same as `on`: words of the lines up to the current one, matched with the variables in scope.
- `debug.confirmOnExit` is `always` by default. Closing, quitting and changing the folder ask; launched programs then get 4 seconds to end, attached ones go on.
- Before a start `allEditorsInActiveGroup` saves all groups if the editor area cannot limit it.
- The console has a filter with patterns and levels, no separate find widget. "Select Debug Console" and "Select Debug Session" are one picker
  instead of the "debug consoles " prefix.
- "Toggle Exception Breakpoints" changes one at a time and stays open until Escape.
- The memory view is built in (a hex view with editing) instead of an extension; bytes before the reference load when the cursor goes up.
- Submenus of the breakpoint margin are flat. While a program runs, F5 is swallowed.
- "Aborting" a slow `preLaunchTask` ends the start, not the task: there is no hook to end a task.
- The terminal colours of the console are those of the integrated terminal's theme variables.
- Terminals of a session are not used again (`Hooks.session_ended` is optional and the application leaves it out), so there is no
  `debug.terminal.clearBeforeReusing`.

- Delve cannot ask for a terminal. With `console: integratedTerminal` or `externalTerminal` it runs in one itself, reached by a socket in the
  temporary folder; not on Windows. Without a terminal `outputMode` is `remote` unless the configuration says otherwise.
- `${command:pickProcess}` is built in, also under the names of the Python, Go and native extensions. Not on Windows yet: it lists nothing there.
- debugpy with `connect` (or `host` and `port`) is reached directly, without an adapter in between.

## Copies to join later
- `variables.odin` and `wb_terminal/variables.odin`; `debug_tree.odin` and `wb_language/key_tree.odin`. Both belong in `workbench`.

## Linux

- lldb-dap is looked for in PATH and where Debian, Fedora, SUSE and Gentoo put it. The message when it is missing speaks of Xcode.

## Windows

- Type-checked only.
- `lldb-dap` is looked up in the PATH and in the folder of LLVM; the debugger of Visual Studio (`vsdbg`) may not be used by other editors.
