# Gaps: `src/wb_debug`

Nothing has been run: the package type-checks and links; no session has been started, no view has been seen.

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

## Copies to join later
- `variables.odin` and `wb_terminal/variables.odin`; `debug_tree.odin` and `wb_language/key_tree.odin`. Both belong in `workbench`.
