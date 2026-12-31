# Third-party material

The [MIT license](LICENSE) covers our own code. What is ported, linked or bundled from others keeps its own license, and nothing here changes those terms. The complete texts are in [assets/app/licenses.md](assets/app/licenses.md), which also ships inside the app.

| What | Where | Terms |
| --- | --- | --- |
| VS Code (Code - OSS) and Monaco Editor | `src/base*`, `src/platform*`, `src/editor_*`, `src/lsp`, `src/dap`, `src/workbench`, `src/wb_*`, `assets/editor`, `assets/languages` | MIT, Microsoft |
| Pierre diffs, trees, path-store, patches, highlights, words, theming | `src/diffs`, `src/trees`, `src/path_store`, `src/patches`, `src/highlights`, `src/words`, `src/theming` | Apache-2.0, Pierre Computer Company |
| Pierre Icons | `src/icons`, `assets/icons` | Apache-2.0, Pierre Computer Company |
| Pierre Theme, Pierre VS Code Icons | `assets/pierre_themes`, `src/icons`, `assets/icons` | MIT, The Pierre Computer Company |
| Codicons | `assets/codicons` | [CC BY 4.0](assets/codicons/LICENSE), Microsoft |
| Ghostty (libghostty-vt) and uucode | linked into the app, bindings in `src/ghostty` | MIT |
| xterm.js | parts of `src/terminal*` | MIT |
| vscode-textmate, Shiki | parts of `src/theming` and `src/icons` | MIT |
| Oniguruma | parts of `src/regex` | BSD-2-Clause |
| Unicode Character Database | generated tables in `src/base`, `src/regex`, `src/words`, `src/highlights` | Unicode License V3 |

The code from Pierre and Microsoft was changed: it was translated from TypeScript and WebAssembly to Odin and adapted to native windows. Ported files say where they come from.

The clones of these projects that the scripts read (`upstream/`) aren't in this repository.

The icon and the banner are our own drawings, in [assets/app/Hypercode.icon](assets/app/Hypercode.icon) and [scripts/gen/banner](scripts/gen/banner/banner.odin). Names of other products belong to their owners.
