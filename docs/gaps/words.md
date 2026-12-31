# words

Status: type-checked only, never run. No CommonMark or GFM conformance run yet.

Port of `@pierre/words` 100% native. The main output is a tree of blocks and inlines (`tree.odin`). It also covers what Hypercode
needs from Monaco's Markdown renderer (`markdown_string.odin`).

## Dropped by the owner

- The ANSI renderer.
- marked and DOMPurify, with everything Monaco builds on them: `fillInIncompleteTokens` (words has its own completion),
  `markedExtensions`, the `gfm: false` option.

## No native meaning

- WASM loading (`init`, module variants without math or format), and the 4096-byte limits of the id prefix, the allowed list and the
  island names. The limits on input size and container nesting remain.
- The React component, server rendering and hydration, `data-streaming`, CSS.
- DOM events: copy and download clicks, the "Copied" label, selections, reduced-motion queries, link clicks and keys, image loading
  and its size signals. The tree has the data for them. `code_download_name` gives the file name of a download.

## Moved from the DOM renderer to the tree

- `document_session.odin` and `patch.odin` replace `createDomRenderer`: they yield edits, and the UI applies them.
- Fading is a hint on each edit; the UI keeps the timers. After a full parse, text inside a block counts as known when the old block
  had it anywhere (upstream: the direct parent).
- Code blocks report the changed bytes and the first changed line. The UI groups lines and draws the gutter.
- A tree cannot overlap elements, so a raw closing tag also closes the nodes that were opened after its element.
- `accepts`, `pending` and `fallback` of islands are up to the app, which reads `Island` nodes, `island_parse_data` and
  `tree_islands`. Any `island-NAME` fence counts as an island, without a registry.
- New hook functions apply to later blocks only, as upstream. A changed `uris` map also needs `document_session_invalidate`.

## Not ported

- Formatted HTML (`render_formatted_html`) renders once, for copy and export. The streaming HTML session gives plain HTML only.
  Left out with it: reuse of closed blocks, highlighter sessions, `highlightLines`, islands in formatted HTML.
- `createMermaidPlugin`: Pele is not part of the product. A `Code_Renderer` for `mermaid` can draw diagrams in HTML. In the tree, an
  open code block keeps its node id, so a UI can keep its last good diagram there.
- The literal paragraph and fence shortcuts of the sessions. They only save time; each update parses the pending end again.

## Different from Monaco's renderer

- Parsing follows words (CommonMark 0.31.2), not marked, so odd input can differ. Footnotes always parse.
- Icons are not replaced inside code or attributes.
- A command link that is not trusted stays a link, with `Command` but without `Trusted`. The UI must not run it.
- `data-code`, `data-href`, `data-severity` and the `code` class of `div` are not allowed attributes: they only served the DOM.
- Inside a mapped URI's query, nested URIs of `uris` are not replaced (`uriMassage`); this served the extension host's marshalling.
- `FileAccess` and image loading are left to the app; image URLs are resolved but not rewritten for a browser.
- `render_as_plaintext` always works as with `omitMarkdownSyntax`: the tree has no raw source of inlines. So `codeBlockText` gets no
  `raw`, and list items and quotes lose their inline syntax.
- `append_escaped_markdown_inline_code`, `create_markdown_link`, `is_portable_link_target` and other builders of htmlContent.ts are
  not here; `docs/gaps/base_text.md` lists them.

## Limits

- `source` ranges are missing (0, 0) for inlines and for containers without text. A quote or list starts at the text of its first
  block, not at its marker. When completion repaired the input, the last block's range is not exact.
- Upstream marks a list item's task box in the paragraph; here it is a flag of the item.
