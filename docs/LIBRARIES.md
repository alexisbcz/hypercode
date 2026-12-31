# Library choices

Rule: one library for each job. Monaco is the editor core; Pierre's libraries replace Monaco's parts wherever both do the job.
Line counts are non-test source lines from the clones in `upstream/` (2026-12-30).

| Job | Chosen | Dropped because it overlaps |
|---|---|---|
| Text model, cursors, commands, view, editor features | Monaco (`docs/monaco-files.tsv`: 878 files, ~281k lines, shrinks further while porting) | Pierre Diffs' own `editor/` (17.6k) and edit mode |
| Syntax highlighting | @pierre/highlights | Shiki, vscode-textmate, Oniguruma, Monarch + its 85 grammars, tree-sitter |
| Diff algorithm, patches | @pierre/patches | jsdiff, Monaco's diff algorithms |
| Diff viewer, merge conflicts, multi-file review | @pierre/diffs | Monaco's diff and multi-diff editors |
| File tree | @pierre/trees + path-store (one engine) | Monaco's tree and table widgets (its flat list stays for popups) |
| Markdown | @pierre/words | marked, DOMPurify, Monaco's Markdown renderer |
| Themes | @pierre/theming + @pierre/theme (VS Code format) | Shiki themes, Zed themes, Monaco's standalone themes |
| Icons | Pierre icons + Codicons | Seti and other icon themes |
| Terminal | libghostty-vt (linked, MIT, commit 96e0008) | xterm.js |
| Language intelligence | Monaco's LSP client + external servers | Bundled TS/CSS/HTML/JSON services |
| Events and state | `base` Emitter/Event | Monaco's observables and service container |

## Written by us
`gfx` (AppKit, Metal, CoreText), `dom` (native DOM/CSS subset), `regex` (JavaScript syntax over UTF-16, for find and language
rules), `terminal` and `pty`, and the `app` shell.

## Kept as data only
Language configurations (brackets, comments, indentation, word patterns) from monaco-editor's language definitions: Highlights
has no equivalent. Their Monarch grammars are not used.

## Left out
Inline AI completions (16.7k lines; can be added when there is a provider), WebGPU renderer, web embedding API, telemetry, profiles,
policies, React/SSR/worker/WASM glue, Pierre Pipes, Code Storage SDKs, the VS Code workbench.
VS Code extensions were left out at first and are in now: `docs/EXTENSIONS.md`.

libghostty-vt needs Zig 0.17.0+ at build time only (`scripts/build_ghostty.sh`).
