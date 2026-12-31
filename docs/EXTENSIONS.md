# VS Code extensions

Owner's decision (2026-12-31): both steps. Hypercode itself stays free of JavaScript; Node runs only while an installed extension that has
code is active.

## Packages

| Package | Layer | Does |
|---|---|---|
| `src/extensions` | above `platform`, below `workbench`; no UI | Manifests, the folder of installed extensions, `.vsix` files, the Open VSX client |
| `src/wb_extensions` | `wb_*` feature | Extensions view, details page, commands; feeds themes, icon themes, snippets, languages, keybindings and default settings of extensions into the services that exist |
| `src/ext_host` | above `editor_common`, below `workbench`; no UI | Starts Node, speaks VS Code's RPC protocol, sends the init data, activates extensions |
| `src/wb_ext_host` | `wb_*` feature | The `MainThread*` side of the API, one file per actor |

`wb_extensions` never imports `ext_host`; `app` connects them. The only thing they share is folders on the disk: `ext_host` takes the absolute
folders of enabled extensions and reads `package.json` itself, because the host needs the whole manifest anyway.

## On the disk

```
~/Library/Application Support/Hypercode/extensions/
  publisher.name-1.2.3/     contents of `extension/` in the .vsix, everything
  state.json                {"version": 1, "disabled": ["publisher.name"]}
```
Write into `.tmp-<random>` and rename. Ids compare without case. An update removes the old folder after the new one is in place.

## Rules

- **Gallery: Open VSX** (`https://open-vsx.org/api`). Microsoft's Marketplace may only be used by Microsoft's own products, so never call it, and
  do not offer it as a setting. Nothing goes over the network before the user opens the Extensions view or asks for an update check.
  Send the search text and extension ids, nothing about the user, the folder or the machine (User-Agent: `Hypercode`).
- **Archives are hostile**: use the checks of `wb_settings/zip.odin` (moved, not copied). No links, no paths out of the folder, bounded sizes.
  Check the SHA-256 that Open VSX gives.
- **Installing never runs anything.** Extensions with code (`main`) say so before the install, with the publisher's name: the code gets all
  rights of the user.
- **Restricted Mode**: extensions with code do not start in an untrusted folder, unless the manifest says
  `capabilities.untrustedWorkspaces.supported = true`.
- **Node** is the user's own (`node` on the PATH of the login shell, or the setting `extensions.nodePath`, scope Application). It is never downloaded.
  Without it, extensions without code still work, and those with code say what is missing.
- **The host script** is built from VS Code's own `src/vs/workbench/api/{common,node}` (MIT) at the commit in `assets/app/licenses.md`, bundled into one
  file that is committed with the script that makes it. Its licences go into `scripts/gen/licenses.py`.
- TextMate grammars are not used: Highlights is the only highlighter. An extension that brings only a grammar installs, and says that its
  colours are not used.
- `engines.vscode` is checked against the version of the host script.

Porting rules: `docs/PORTING.md`. Gaps: `docs/gaps/<package>.md`.
