# diffs

## Parsing, layout, renderers, highlighting (types, utils/, model/, rows/, layout/, renderers/, highlighter/, worker/)

Nothing here has been run yet: it type-checks.

Left out on purpose:
- **Edit mode** and `editor/`: Monaco is the editor. The renderers have no edit sessions, line ids, editor tokens, row patching by marked line,
  `updateDiffHunks`, `finish`, ghost text rows, trailing empty row or `contenteditable`/`data-char` attributes. "No newline at end of file" rows
  always show. `hasTrailingContextMismatch` went with it.
- **Shiki and jsdiff**: `highlights` and `patches` are the only backends, so there is no `preferredHighlighter`, `preferredDiffLib` or fallback after
  a failure; the parser returns an error instead.
- **Web workers**: `Worker_Pool_Manager` runs `base` jobs on immutable snapshots. Startup, retries, failure states, statistics and their
  subscribers, `inspectCaches` and the singleton helper do not exist. `getOrCreateWorkerPoolSingleton`: the application owns the pool.
- **HTML output, server rendering, hydration of prerendered DOM** (`asyncRender`, `renderFullHTML`, `hastToHtml`, `hydrate`), `useTokenTransformer`,
  `useCSSClasses` and `lazyLineAST`.
- **i18n**: English texts are constants in `constants.odin`; no locales, no message overrides.
- **Custom languages** (`registerCustomLanguage`): languages come from `highlights`. `set_custom_extension` maps file names to them; replacing the
  whole custom table by version was only needed for workers.
- **CSS variable themes** (`cssVariables: true`, `registerCustomCSSVariableTheme`).
- `highlights-stream`: `file_stream.odin` uses `highlights.Stream_Tokenizer`.

Different from upstream:
- Highlight results hold token types, not colors. A token is `<span class="dt-<type>">`; the colors are rules in the theme's style element, so a
  theme change does not highlight again. An unstyled token has no span.
- Cells carry ids made from what they show instead of being the same object (`row_spec.odin`). Ids are 64-bit hashes: two different states of one row
  could in theory collide and leave the older one on screen.
- While a theme loads for the first time a view shows nothing; when a view changes to a theme that is not loaded, it keeps the old colors.
- `theming` fills missing git colors from `editorGutter.*`; the diff viewer ignores such filled colors, as upstream does. It cannot tell them from a theme
  that sets the same value in both places and has no ANSI color.
- When the lines after the last hunk differ in number between the two files, upstream throws; here it is logged and the shorter side counts.
- A diff or file with more than `tokenize_max_length` lines stays plain. Without a pool, highlighting a smaller one blocks the main thread; the
  application should pass one pool to all views.
- Files and diffs handed to the renderers must be reference-counted objects (`file_contents_create`, the parsers).

## Components, managers, DOM, search (components/, managers/, dom/, search/, what react/ adds)

Nothing here has been run yet: it type-checks.

Left out on purpose:
- **Edit mode** and `editor/`: edit sessions, editor attachment, item edit state and completion, ghost text, "all" row patches (`patched` lists of the
  reconciler), accepted-edit caches of the React hooks. In their place `on_open_in_editor` gets a file name and line, on a double click on a line
  number and a cmd+click on a line. These two gestures are not in upstream.
- **Replace, and search in one item**: both need an edited document. `Code_View` always searches all items. The panel keeps its replace handlers for
  a host that has a document. `searchDocument` and `buildSearchReplacementText` were only used by the editor. With them went the focused item
  (`focusedItemId`, `followItem`) and the search panel's scope.
- **React, custom elements, server rendering and hydration**: portals, slot coordinator, `SearchPanelSlot`, `slotHost`, the owner mode,
  `prerenderedHTML`. Header, annotation and gutter callbacks return `dom` nodes instead. The hooks held no other state that is needed here.
- **Touch input**: `dom` has no touch events, so long-press selection does not exist.
- **Browser workarounds**: Firefox's smaller scroll range, the mobile Safari overflow fix, `overflow-anchor`, CSS `zoom` in measurements,
  `registerProperty` for typed colors.
- Development-only logging and option validators, `__STOP`, and `disableErrorHandling`: an error view shows the message, without a stack.
- A **document (window) as the scroll root** of the simple `Virtualizer`; it needs a scrolling element.
- **i18n**: English only.

Different from upstream:
- The simple `Virtualizer` scrolls to lines at once; smooth scrolling exists in `Code_View` only, as an own spring.
- A click on a token finds it by its `<span>`; there are no `data-char` attributes.
- A selection of lines that do not exist is ignored instead of throwing.
- `Code_View` gives options to all its items when they change, on creation and when an item collapses; upstream resolves them when they are read.
  With very many items `code_view_set_options` therefore costs time per item.
- Items removed from a `Code_View` are taken down at once and freed in a microtask, since their own callback may be what removed them. Item ids stay
  in memory until the view is destroyed.
- `File_Stream` takes pushed chunks instead of a `ReadableStream`. Tokens come per complete line, so the last line is plain until its LF arrives;
  upstream colors it at once and recalls tokens. `on_stream_write` gets the chunk, not each token.
