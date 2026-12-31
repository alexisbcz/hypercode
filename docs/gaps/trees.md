# trees

Upstream: `@pierre/trees`. Everything type-checks; nothing has been run, measured or compared with upstream yet. That includes the
target of 500,000 files.

Left out:
- React, server rendering, hydration, custom elements, worker and wasm loading, and with them: adopting a preview that was rendered
  before the script started (`preview`, `file-tree-wheel-position`, keeping a pressed button of the preview alive) and `getActiveEngine`.
  Loading a small preview as model and replacing it with a stream or a compact listing is supported.
- Touch: long press, touch dragging with its floating copy, long press for the menu. `dom` has no touch events on macOS.
- Picture of the dragged rows. The drag shows the name of the item, or the number of items: `dom` accepts only a text label.
- Custom SVG sprite sheets (`icons.spriteSheet`). Rules name icons of package `icons`, or of the Codicon font. The application has to
  register that font under the family "codicon"; the tree does not do it.
- Color variables per icon token (`--trees-file-icon-color-*`). Colors come from package `icons`, or from `Remapped_Icon.color`.
- Workarounds for browsers: measuring scrollbars, Firefox's `:hover` after scrolling, the overlay that is mounted before the first
  scroll, the window that sticks to the viewport, blocking clicks while the compositor is ahead. Scroll events of `dom` run before the
  next paint.
- `computeStickyRows` over an array of all rows; `path_store` finds the sticky folders directly.
- Debug events and test hooks (`data-file-tree-debug-*`, forced trigger path).
- File nesting of the VS Code explorer. The order "folders nest files" exists, but the nested structure itself has to be expressed in
  the paths, and a path that has children must end in '/'.
- Type-to-navigate without a filter, as Monaco's tree offers. A letter starts the search when `search` is on, and does nothing otherwise.

Differences:
- Rows are not `<button>` but `<div role="treeitem">`; Enter and Space are handled by the view.
- Recycled rows do not follow the reading order in the DOM. `aria-posinset`, `aria-setsize` and `aria-level` are set, but a screen reader
  that walks the DOM can read rows in another order.
- Rows have no path attributes (`data-item-path`, `-parent-path`, ancestors, flattened segments). Use `file_tree_view_path_of(view, node)`
  and `file_tree_view_row_element(view, path)`. CSS in `unsafe_css` cannot select a row by path.
- The focused row has the constant id `<id>__focused-item` instead of an id made from its path.
- Item handles are values (`Item_Handle`), not cached objects. They hold a path; after a move they refer to nothing.
- The tree has one rename input that moves between rows.
- Names in the default order use the natural order of `path_store`, not a locale's collation, also in the explorer orders.
- Labels with highlighted ranges are cut at the end; ordinary names keep their extension visible.
- The target "no allocation per scrolled row" is NOT fully met. The view reuses its elements and one memory block, but `dom` copies
  changed texts, attributes and styles, and `path_store` allocates once per fetched run of rows, see below. Neither has been measured.
- Right clicks on the empty space below the rows are left to the application.

Additions: row hooks (label, detail, highlights, tooltip, icon, trailing actions, custom content, activation), `expand_on_chevron_only`,
`single_selection`, PageUp and PageDown, Shift ranges with every navigation key except Home and End, drops from outside of the tree, drops
on the empty space, live validation of names, creation of items, explorer sort orders and `file_tree_controller_set_sort`.

Changes in other packages that would help:
- `dom`: setters of text, attributes and styles allocate a copy for each change. Reusing the previous buffer would end the allocations of
  scrolling.
- `dom`: export `Resize_Observer` (the view stores it as `rawptr`), and accept an element or picture as drag image.
- `path_store`: `row_paths` allocates and frees a list of ends per call.
