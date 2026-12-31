# Gaps: terminal

Status: type-checked only, never linked or run.

## Missing because of libghostty

- OSC 1337 `SetMark` and other OSC 1337 keys that libghostty recognises but does not report. `CurrentDir` and `Copy` work.
- `CSI 2 J` is not reported. Commands that a program erased are dropped at the next prompt, not at once.
- libghostty's own prompt jumps do not know OSC 633; `session_scroll_to_command` uses our command list and falls back to them.

## Different from upstream

- Search uses `regex` for every query, so that it behaves like the editor's find, and not libghostty's search (which ignores the
  case of ASCII letters only). libghostty must be read on the main thread, so the grid is copied there in slices of about 3 ms
  between events; matching runs in pool jobs. The first search of a long scrollback therefore takes many turns.
- A search never matches across logical lines, and a logical line is cut after 1,000 rows. It stops at about 20,000 matches
  (`limited`).
- A pattern that exceeds the step budget or the backtrack stack stops the search with `problem = .Too_Complex`. It is tried again only
  after a new query or a resize.
- Until the first refresh after a change (200 ms) highlights can be stale where a program redrew the screen.
- `command_match_output` takes a callback per line instead of a RegExp.
- Links: paths are looked up in pool jobs, at most two at a time for a session, and remembered for 10 s. The first request for a line
  returns `pending`; the caller asks again after `Links_Checked`. Two lookups that hang on a dead network volume stop the detection of
  new path links in that session. Limits count bytes where upstream counts UTF-16 units.
- The search for the path above a ripgrep, eslint or diff line gives up after 4 ms.
- Opening links is left to the caller: file search in the workspace and quick open for `.Search` links, the question about unknown
  URL schemes, editors and windows. `link_resolve_search` does the part that needs the terminal.
- Alt-click sends arrow keys for grid cells; on lines with wide characters it can stop beside the clicked cell.
- `Frame_Cell` minimum contrast is computed against the cell background, not against the selection colour.
- libghostty knows one side per modifier. With both option keys held, the side that `option_as_meta` names counts.
- The theme colours for selection, find and command decorations are fixed defaults; the caller should fill `Theme` from the theme.

## Not ported

- Windows: heuristics for ConPTY wrapping, `~`/drive resolution of links (only their detection is ported).
- WSL and remote terminals, telemetry, extension-host environment collections (only a ready `path_prefix` is taken).
- The PSReadLine module that VS Code ships for PowerShell; the script uses the one that is installed.
- Agent command lines as shell types (`tabs.allowAgentCliTitle`), and tasks or debug terminals (`isFeatureTerminal`).

## Still on the main thread

- `session_create` starts the shell and, when the integration scripts changed, writes them (small files in the temporary directory).
- `session_links_in_rows`, `session_text` and `session_snapshot` read as much of the grid as they are asked for, in one go.

## Windows

- Type-checked only; see `scripts/windows_sys_test`.
- cmd has no shell integration (upstream has none either). WSL starts without it.
- Git Bash and other shells that run on MSYS report their folder as `/c/...`; it is not turned into `c:/...`.
