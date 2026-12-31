# wb_language

Not built, or different from VS Code:

- **Call and type hierarchy**: the protocol types are in `lsp`, but `editor_lsp` neither announces nor drives them. The views need providers first.
- **Problems**: no table mode and no several lines per message, because rows of `trees` have one height (the tooltip has the whole message).
  `problems.sortOrder` does not exist.
- **Format on save** formats the whole file; `editor.formatOnSaveMode` (only the changed lines) needs the changes of the source control.
- **Language servers**: the login shell is asked for its PATH once per session. "Look Again" searches the same PATH for a server that was
  installed meanwhile.
- **Markdown preview**
  - Relative scrolling works with whole blocks: `words` gives source ranges to blocks, not to inlines.
  - Pictures: PNG, JPEG and SVG, what `dom` decodes. A local picture whose path contains `?` or `#` is left out, because `dom` cuts paths there.
    Without a folder in the window no local picture shows.
  - `markdown.preview.remoteImages` loads over HTTPS only, at most 20 MB and 30 seconds for each, into the temporary folder until the document closes.
    A server may still redirect to another address.
  - No find widget, no style sheets from `markdown.styles`, no scripts, no preview of notebooks or custom editors, no typographer.
- **Hover texts** and the preview color at most 200,000 bytes of a code block.
- `load_order.odin` imports `diffs` for the compiler only: without it Odin dev-2026-09 reports `Virtualized_Instance` as an invalid map key.

## Linux

- Pictures of the network in the Markdown preview need `libcurl.so.4`, see `extensions.md`.

## Windows

- Pictures of the preview come through WinHTTP. Type-checked only.
