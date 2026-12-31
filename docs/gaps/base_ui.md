# Gaps: UI toolkit (`src/base_ui`)

## Foundation, list, scroll bars, splitview and small widgets

### Not done
- **Touch**: `dom` has no touch events. `gesture_add_target` returns an empty disposable, so there is no tap, long press or touch
  inertia in lists, scroll bars and sashes. `GESTURE_*` names exist for callers.
- **Codicon font**: no codicon.ttf is in the upstream clones or in `assets/`. The styles are registered, but icons have no glyphs until
  the host calls `register_codicon_font(doc, ttf)`.
- **Drag image**: only a text label (`apply_drag_image`). dnd.css and an element as drag image are not ported.
- **CSS animations of a hidden window**: they pause when scrolled out of view, not when the window is hidden (`dom` has no
  `visibilitychange`).
- **Zoom level** (browser.ts): only recorded and announced; the host must change the document's scale.
- **Wheel classifier**: uses the system's "precise" flag instead of guessing the device from the deltas.
- `dom.set_attribute` copies a value when it changes, so scrolling a list still allocates for `data-index`, `aria-posinset` and
  `data-parity`. The list code itself recycles rows and reuses its buffers.

### Different from upstream
- Nothing here was run; it only type-checks.
- `register_window(doc)` installs all widget styles and must follow `dom.document_create`; `unregister_window` must come before
  `dom.document_destroy`.
- List: elements are `rawptr`; the row `id` is only set on the active descendant; nested row-cache transactions join instead of
  failing; range selection works on the sorted selection; keyboard focus moves without a reveal when nothing is focused (upstream
  throws). A Page Up/Down that continues after its timeout has no browser event. A list's own style sheet goes into a shadow root only
  if the container is attached when the list is created.
- Splitview: `on_did_sash_change` fires after the drag has ended and the proportions are saved, so a listener may change the views.
- Icon label: a title that moves between the label and its container no longer leaves the old hover behind. Several names are compared
  by content, not by array identity.
- Keybinding label: compares what is shown, not the identity of the keybinding. Its style strings must outlive it.
- Highlighted label: `highlighted_label_set` works on a copy of the highlights. Overlapping highlights are clipped.
- Click animations take an `Animation_Target` from `capture_animation_target`, not a bare element.

### Not ported
- Dropped by decision: tree and table widgets (and their CSS rules in list.css), observables (animated value, style sheets, ARIA).
- Web only: indexedDB, iframe, trustedTypes, canIUse, history; the iframe shield of the sash.
- `getFonts`, `DomEmitter` (event.ts) and the input latency part of performance.ts.
- Paneview, grid and centered layout are not in `docs/monaco-files.tsv`.

## Package `base_ui`: widgets and Markdown view
Menu, action bar, tool bar, dropdown, button, toggle, radio, context view, hover, select box, input box, find and replace inputs, dialog,
formatted text, native menu, Markdown view. Nothing here was run; it only type-checks.

### Missing
- **Custom context menu service**: `Menu` and `Context_View` exist, but no `Context_Menu_Provider` draws a menu from a
  `Context_Menu_Delegate` (upstream: platform/contextview). `Native_Context_Menu` is the only provider; its `fallback` waits for the other.
- `Context_Menu_Delegate` has no `close_animation` and no `host_as_popover`, so dropdowns and tool bars do not pass theirs on.
  Its `get_action_view_item` returns `^Action_View_Item`, but our items only share the `Base_Action_View_Item` part.
- **Popover API**: `dom` has no top layer; `host_as_popover` uses upstream's fallback, a fixed element with a z-index.
- **Shadow root rules**: `:host-context` does not exist. The context view's font and motion rules are dropped there; the menu picks its
  high contrast and Linux rules when it is created.
- **Frosted glass menus** (`backdrop-filter`) are left out.
- **Touch**: no events arrive, so touch branches never run (select box, menu, native activation of buttons).
- **Native menus**: no initially selected item (`auto_select_item`), no radio marks (a check mark instead), and the modifier keys held
  while choosing come from the last key event. They ignore `get_action_view_item` and `get_menu_class_name`; use `prefer_custom` for those.
- **Native select box**: the menu opens below the box, not with the selected item over it, and on mouse down.
- **Input box**: `select` with a range does not scroll to the end of the value by itself; that is left to the caret of `dom`.

### Markdown view
- No signal when an image has loaded: call the layout of your own container again after images arrive. Remote images depend on the
  host's `load_resource`. No lazy loading and no `FileAccess` resolution.
- `<video>` and `<source>` stay empty. Loose text in a closed `<details>` is not hidden.
- Code blocks are highlighted synchronously; for a late result call `markdown_view_refresh_code`.
- Math is drawn on a canvas, so its text cannot be selected. Stroked paths have round joins.
- An alert title is its own paragraph, and paragraphs of a tight list are spans.

### Different from upstream
- Strings in `*_Styles` structs are borrowed and must outlive the widget. So is everything in `Dialog_Options`.
- Dialog: `dialog_show` works once. Separators in the primary button's dropdown stay separators. The promise owns `values`.
- Input box: the text area also reports its own scrolling to the scrollbar. Inserting at the cursor puts the caret behind the inserted
  text (upstream: behind its first character). Without a validator `input_box_is_input_valid` is false, as upstream.
- Buttons: destroying a button with a description also removes its wrapper; Markdown labels are limited to inline tags.
- Menu: a pending mouse-up click is dropped when the menu is destroyed first. No CSS zoom.
- Telemetry flags, Firefox branches and Radio's unused `activeIcon` are dropped.
