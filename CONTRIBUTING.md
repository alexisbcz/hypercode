# Contributing

Thanks for wanting to help. Bug reports, small fixes and whole features are all welcome.

## Reporting a bug

Open an issue with your macOS version, what you did, what you expected and what happened. A screenshot helps for anything visual. If it crashed, attach the newest `Hypercode` report from `~/Library/Logs/DiagnosticReports`, and read it first: it can contain names of folders.

Look at [docs/BUGS.md](docs/BUGS.md) before: it lists what is already known. For anything related to security, follow [SECURITY.md](SECURITY.md) instead.

## Building

Follow [Build it](README.md#build-it) once. After that:

```sh
scripts/check.sh                 # type-check every package
scripts/check.sh gfx dom         # or only some
scripts/build.sh debug           # a build with debug information
build/debug/Hypercode <folder>
```

If linking fails with a missing symbol such as `_element`, run `python3 -I scripts/find_literal_bug.py`. It finds code that triggers a compiler bug described at the end of [docs/PORTING.md](docs/PORTING.md).

## Finding your way

Each folder in `src/` is one package, and packages only import the ones below them:

| Packages | What they do |
| --- | --- |
| `base`, `gfx`, `dom` | Events and text, windows and drawing, the native document tree |
| `base_ui`, `platform`, `platform_ui` | Lists, menus and inputs; commands, shortcuts and settings |
| `editor_common`, `editor_browser`, `editor_contrib`, `editor_lsp` | The editor: model, view, features, language servers |
| `highlights`, `diffs`, `patches`, `trees`, `words`, `theming` | Pierre's libraries |
| `terminal`, `terminal_ui`, `ghostty`, `pty` | The terminal |
| `extensions`, `ext_host` | Installing VS Code extensions, and talking to the Node process that runs them |
| `workbench`, `wb_*`, `app` | The shell, one package per feature, and the program |

[docs/WORKBENCH.md](docs/WORKBENCH.md) shows how to add a feature.

## Rules of the code

- **One library per job.** See [docs/LIBRARIES.md](docs/LIBRARIES.md) before you add or port anything.
- **Port the whole behaviour.** If a part has no native meaning or isn't done, write it down in `docs/gaps/<package>.md`. An honest gap is fine; a silent one is not.
- **Name the origin.** A ported file starts with a comment that says where it comes from and under which license.
- **Never edit generated files by hand.** Change the script in `scripts/gen/` and commit its output too.

The rest is in [docs/PORTING.md](docs/PORTING.md).

## Pull requests

- Keep each one to a single change, and say how you tested it.
- `scripts/check.sh` must pass for the packages you touched and those above them.
- Add a screenshot for visual changes, in a light and a dark theme when colors are involved.
- Use [Conventional Commits](https://www.conventionalcommits.org), subject line only: `fix(terminal): keep the cursor visible after a resize`.
- Be kind to each other.

By contributing you agree that your work is released under the [MIT license](LICENSE).

Questions? [@alexisbouchez on X](https://x.com/alexisbouchez).
