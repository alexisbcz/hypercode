# `dom`: native DOM and CSS

The subset of the browser that Monaco, Pierre Trees and Pierre Diffs need, so that their view code ports almost line by line.
`import "hc:dom"`. Main thread only. It runs in the app; `docs/BUGS.md` lists what was tried. Limits: `docs/gaps/dom.md`.

## Start
```odin
on_event :: proc(user: rawptr, w: ^gfx.Window, e: gfx.Event) -> bool {
	doc := (^My_App)(user).doc
	return doc != nil && dom.document_handle_event(doc, e) // input, resize, appearance, and frames: renders and presents
}
doc := dom.document_create_for_window(window)
sheet := dom.add_css(doc, css)                 // caller owns the sheet (sheet_destroy)
row := dom.append_child(doc.body, dom.create_element(doc, "div"))
dom.set_class_name(row, "view-line")
off := dom.add_listener(row, .Mouse_Down, self, proc(data: rawptr, e: ^dom.Event) { ... })   // base.Disposable
```
- `document_create(Host, w, h, scale)` takes any host. `Host.load_resource` serves `url()` (default: files); override it for bundled assets.
  `@font-face` loads by itself; `register_font(doc, "codicon", bytes)` does it from memory.
- Window visibility: the app forwards it from the window's only state handler, `gfx.window_set_state_handler`:
  `document_set_visible(doc, state.visible && !state.minimized)`. While hidden, transitions, `@keyframes` and `animate` stand still, and their
  events (`.Transition_End`, `on_finish`) wait until the window is visible. A document starts visible.
- `doc.root` is `document`, `doc.window` is `window` (listeners only), then `doc.html`, `doc.body`.
- `user agent` rules are minimal (`ua_css.odin`). `body` has the usual 8px margin: reset it.

## Ownership
- A created node belongs to the caller until inserted, then to its parent. `destroy(n)` frees a subtree with its listeners, animations and
  observer entries; `remove(n)` only detaches and returns it to the caller. `clear_children`, `replace_children`, `set_text` and
  `set_inner_html` **destroy** the old children. `node_retain`/`node_release` keep a node that you cache.
- JS removes and forgets; here a removed node that nobody destroys leaks until `document_destroy`.
- Destroying nodes inside event callbacks is safe; memory is recycled after the outermost dispatch. Do not keep the pointer.
- Observers are typed handles: `^dom.Resize_Observer`, `^dom.Intersection_Observer`, `^dom.Mutation_Observer`; `Animation_Handle` for animations.
- An atom read from `el.id` is valid only while the element has that id. Keep the string, or intern it with `atom`.
- Listeners die with their node. Dispose the returned `Disposable` earlier to stop them; never after `document_destroy`.
- Observers and sheets belong to their creator. `Event`, `e.path`, `e.transfer` are valid during the callback only.
- Attribute values are UTF-8 `string`; text is `string16`, offsets are UTF-16. `*_utf8` variants convert.
- `Element` is an alias of `Node`: no casts. `n.user_data` and `set_data/get_data` replace `WeakMap<Node, T>` (values are not owned).

## Idioms
| Browser | Here |
|---|---|
| `document.createElement('div')`, SVG `createElementNS` | `create_element(doc, "div")`, `create_svg_element(doc, "path")` |
| `parent.appendChild(c)`, `append(a, b)`, `prepend`, `insertBefore`, `after` | `append_child`, `append_children`, `prepend_child`, `insert_before`, `insert_after(ref, c)` |
| `el.remove()` for good / to reuse | `destroy(el)` / `remove(el)` |
| `el.textContent = s`, reading it | `set_text(el, s)`, `text_content(el)` (owned) |
| `el.innerHTML = html`, `insertAdjacentHTML` | `set_inner_html`, `insert_adjacent_html(el, .Before_End, html)`; for rows use the builder |
| `el.className = 'a b'`, `classList.add/remove/toggle/contains/replace` | `set_class_name`, `add_class`, `remove_class`, `toggle_class(el, "x", force)`, `has_class`, `replace_class` |
| `setAttribute`, `el.dataset.fooBar`, `el.id = x`, `el.tabIndex = 0` | `set_attribute`, `dataset_get/set(el, "fooBar")`, `set_id`, `set_attribute(el, "tabindex", "0")` |
| `el.title`, `el.draggable = true`, `el.disabled = true` | the attributes `title`, `draggable="true"`, `disabled` |
| `el.style.top = n + 'px'` | `style_set_px(el, .Top, n)` (fast) |
| `el.style.opacity = '0.5'`, `zIndex`, `flexGrow` | `style_set_number(el, .Opacity, 0.5)` |
| `el.style.width = 'calc(100% - 4px)'`, `= ''` | `style_set(el, .Width, "calc(100% - 4px)")`, `style_remove(el, .Width)` |
| `el.style.setProperty('--x', v)`, `cssText` | `style_set_property(el, "--x", v)`, `style_set_css_text` |
| `getComputedStyle(el).getPropertyValue(p)` | `computed_value(el, p)`, or `computed_style(el).color` typed |
| `el.closest(s)`, `matches`, `querySelector(All)`, `getElementById` | `closest`, `matches`, `query`, `query_all`, `get_element_by_id(doc.root, id)` |
| `a.contains(b)`, `isConnected`, `getRootNode()` | `contains`, `is_connected`, `root_node`; `contains_composed` crosses shadow roots |
| `children[i]`, `firstElementChild`, `nextElementSibling` | `child_at`, `first_element`, `next_element`; all nodes: `n.first`, `n.next`, `n.parent` |
| `offsetWidth`, `clientHeight`, `scrollHeight`, `getBoundingClientRect()` | same names in snake_case; each runs pending style and layout |
| `el.scrollTop`, `= y`, `scrollIntoView({block:'nearest'})` | `scroll_top(el)`, `set_scroll_top(el, y)`, `scroll_into_view(el, .Nearest)` |
| `range.setStart/End(text, i)`, `getClientRects()` | `range_of_text(node, a, b)`, `get_range_client_rects`, `get_range_bounding_rect` |
| `caretPositionFromPoint`, `elementFromPoint`, `elementsFromPoint` | `caret_position_from_point`, `element_from_point`, `elements_from_point` |
| `ctx.measureText(s).width` | `measure_text(el, s)` (font of `el`), `measure_text_font(...)` |
| `addEventListener(t, f, {capture, once, passive})` | `add_listener(n, .Type, data, f, {capture = true})` |
| `dispatchEvent(new CustomEvent('x', {detail, bubbles}))` | `dispatch_custom(n, "x", detail_ptr, bubbles = true)`; listen with `add_custom_listener`, read `e.user` |
| `e.preventDefault()`, `stopPropagation()`, `composedPath()` | `prevent_default(e)`, `stop_propagation(e)`, `e.path` |
| `e.clientX`, `offsetX`, `button`, `buttons`, `detail`, `deltaY` | `e.client_x`, `event_offset(e)`, `e.button`, `e.buttons`, `e.detail`, `e.delta_y` (pixels) |
| `e.key`, `e.code`, `e.metaKey`, `e.isComposing` | `e.key`, `e.code`, `e.meta_key`, `e.is_composing` |
| `el.setPointerCapture(id)` | `set_pointer_capture(el)`, `release_pointer_capture(el)` |
| `el.focus({preventScroll:true})`, `document.activeElement` | `focus(el, prevent_scroll = true)`, `active_element(doc)` (looks into shadow trees), `active_element_in(root)` |
| `requestAnimationFrame(f)` | `request_animation_frame(doc, data, f)` -> `Disposable` |
| `setTimeout`, `queueMicrotask` | `base.set_timeout`; after changing the tree there, `document_checkpoint(doc)` delivers mutation records early |
| `new ResizeObserver(f)`, `IntersectionObserver`, `MutationObserver` | `resize_observer_create` + `resize_observe`, `intersection_...`, `mutation_...`; `_destroy` when done |
| `el.animate(frames, opts)`, `getAnimations()` | `animate(el, {{css = "opacity:0"}, {css = "opacity:1"}}, {duration = 150})`, `get_animations` |
| `attachShadow`, `<slot>`, `adoptedStyleSheets`, `<style>` | `attach_shadow(host)`, same, `add_sheet(root, sheet)`, same |
| `sheet.insertRule(css, 0)`, `deleteRule(i)` | `sheet_insert_rule(style_element_sheet(el), css)`, `sheet_delete_rule` |
| `matchMedia(q).matches`, `'change'` | `match_media(doc, q)`, listen to `.Media_Change` on `doc.window` |
| `window.innerWidth`, `devicePixelRatio`, `'resize'` | `doc.width`, `doc.scale`, `.Resize` on `doc.window` |
| `document.hidden`, `'visibilitychange'` | `doc.hidden`, `.Visibility_Change` on `doc.root` (bubbles to `doc.window`) |
| `CSS.highlights.set(name, new Highlight(...))` | `highlight_set(doc, name, ranges)` with `::highlight(name)` |
| `getSelection()` | `doc.selection.anchor/focus`, `selection_range/text/set/clear` |
| `input.value`, `selectionStart`, `setSelectionRange`, `checked` | `control_value`, `control_set_value`, `control_selection`, `control_select`, `control_checked` |
| `e.dataTransfer.setData/getData/types`, `files` | `transfer_set_data(e.transfer, f, s)`, `transfer_get_data`, `transfer_has`, `transfer_files` (paths) |
| `effectAllowed`, `dropEffect`, `setDragImage(el)` | `e.transfer.effect_allowed = {.Move}`, `.drop_effect`, `transfer_set_drag_label(t, text)` |
| canvas 2D | `canvas_set_size`, `canvas_pixels` + `canvas_commit`, `canvas_fill_rect`, `canvas_put_image`; or `canvas_set_painter` with `ctx_*` vector helpers |
| `aria.alert(text)` | `announce(doc, text, assertive = true)`: VoiceOver says it |

## Rows
Upstream concatenates HTML strings for speed. Build nodes instead; nothing is invalidated until they enter the document in one step.
```odin
b := dom.build_begin(doc)
for line in lines {
	dom.build_open_atom(&b, div, "view-line")  // div := dom.atom("div")
	dom.build_style_px(&b, .Top, line.top)
	for t in line.tokens do dom.build_span(&b, t.class, t.text)   // <span class="mtk1">text</span>
	dom.build_close(&b)
}
dom.build_replace_children(&b, container)  // or build_append_to, build_insert_before, build_replace_node, build_finish -> fragment
```
`build_attr`, `build_style`, `build_var`, `build_id`, `build_text`, `build_node`, `build_html` act on the open element. `remove_range(first, last)`
drops scrolled-out rows. Create class strings once: equal class strings are interned, and equal parent + rules share one computed style.

## Speed
- Writing styles, classes or text only marks nodes. Style and layout run at the next frame or at the first geometry read. As in a
  browser, **do not alternate writes and reads**.
- An absolutely positioned box, or one with fixed width and height that clips (`overflow`, `contain`), stops relayout from spreading.
  Moving with `top/left` or `transform` does not lay out the content.
- Scrolling (`set_scroll_top`, wheel) neither restyles nor lays out. Rows without positioned descendants replay cached commands; rows
  outside of the viewport are skipped. A changed row is recorded again, its siblings are not.

- **Recycle rows** instead of rebuilding them. Changed attributes, ids, inline styles and text overwrite their buffers, and freed buffers and
  computed styles are reused, so these setters settle without heap allocations. Class strings are interned forever: never put an index or
  another unique value into a class, use `id` or `data-*`. New text still has to be shaped, and inline custom properties, `color` and
  font properties still build a full style.

## Events
- Order per frame: animation frame callbacks, transitions and animations, style and layout, resize observers (repeated until stable, at most
  8 rounds), intersection observers, hover update, painting. Scroll, slot and lost-focus events are queued to the end of the task.
- Pointer events come before their mouse twins; preventing `.Pointer_Down` suppresses `.Mouse_Down`. `.Contextmenu` fires on press (macOS).
- `document_handle_event` returns true when the event was used. A `.Key_Down` that was prevented produces no text. Unused keys return false,
  so app-level shortcuts can be tried after it, or in a capturing `.Key_Down` listener on `doc.window`.
- Text arrives as `.Before_Input` (`e.data`, `e.input_type`), then the edit, then `.Input`. An editor that owns its text uses a focusable element
  with `contenteditable="true"`: it receives `.Before_Input` and `.Composition_*`, but dom edits nothing itself. **While composing, draw the
  text of `.Composition_Update`; the final text comes once, as `.Before_Input` after `.Composition_End`** (do not insert `.Composition_End`).
  Report the caret with `set_ime_caret(el, box)`.
- Such an element also receives `.Copy`, `.Cut`, `.Paste`; call `prevent_default` and fill `e.transfer`. Menus call `exec_command(doc, .Copy)`.
- Drag and drop uses the system session. `draggable="true"` starts it; accept a drop by preventing `.Drag_Over`. Items with private
  formats are visible to `transfer_get_data` for drags from this document; drags from other apps carry text and file paths only.

### Input events of `contenteditable`
`.Before_Input` is the only sign of an edit; `.Input` never follows, because dom edits nothing there. `e.data` is empty unless stated.

| Cause | `e.input_type` |
|---|---|
| typed text, dictation, emoji panel, committed composition | `insertText`, text in `e.data` |
| Enter, Alt+Enter | `insertParagraph` |
| Shift+Enter, Ctrl+Enter | `insertLineBreak` |
| Backspace, Ctrl+H / with Alt / with Cmd | `deleteContentBackward` / `deleteWordBackward` / `deleteSoftLineBackward` |
| Delete, Ctrl+D / with Alt / with Cmd | `deleteContentForward` / `deleteWordForward` / `deleteSoftLineForward` |
| Ctrl+K | `deleteSoftLineForward` |
| Cmd+Z, Shift+Cmd+Z, `exec_command(.Undo/.Redo)` | `historyUndo`, `historyRedo`; the key counts as used only if you prevent the event |
| `.Paste` that was not prevented | `insertFromPaste`, text in `e.data`, everything in `e.transfer` |
| `.Cut` that was not prevented and copied something | `deleteByCut`, after the clipboard was written |

- **Keys**: `.Key_Down` (all listeners, up to `doc.window`), then `.Before_Input`, then `.Key_Up`. A prevented `.Key_Down` gives no
  `.Before_Input`. Neither does a key pressed while composing, which has `e.is_composing` and usually `e.key == "Process"`.
- **Without** `.Before_Input`: Tab (moves the focus), arrows, Home, End, Escape, Cmd+Enter, drops (use `.Drop`).
- **Composition**: `.Composition_Start`, `.Composition_Update`..., `.Composition_End`.
  - Committed: `.Composition_End` carries the text, and **exactly one** `.Before_Input` (`insertText`, the same text, `is_composing` false) follows
    directly, on the same element, even if a listener moved the focus. Only an element destroyed by such a listener misses it.
  - Cancelled (Escape, focus change, `cancel_composition`): `e.data` of `.Composition_End` is empty and **no** `.Before_Input` follows.
  - An element removed from the tree while composing gets neither event, and the text is dropped. Clean up when you remove it.
  - There is no `insertCompositionText` for `contenteditable`; use `.Composition_Update`.

## CSS
- Selectors: tag, id, class, attribute (all operators, `i`), all combinators, nesting with `&`, `:is :where :not :has`, `:hover :active :focus
  :focus-visible :focus-within :disabled :enabled :checked :placeholder-shown :root :empty :lang :dir :host`, `:first/last/only-child`,
  `:nth-*`, `::before ::after ::placeholder ::selection ::marker ::highlight() ::slotted() ::-webkit-scrollbar*`.
- At-rules: `@layer @media @supports @container @keyframes @font-face`. Media: size, `prefers-color-scheme/reduced-motion/contrast`, `pointer`, `hover`.
- Values: `var()`, `calc min max clamp round abs sign mod`, `rgb hsl lab lch oklab oklch color() color-mix light-dark contrast-color`, relative colors,
  units `px em rem ch ex lh % vw vh cqw` and absolute ones.
- Layout: block, inline, inline-block, flex, grid with areas and subgrid, tables, floats, `contents`, absolute, fixed, sticky, `direction: rtl`.
- Theme variables: set them on one element with `style_set_property`, or replace one sheet with `sheet_set_text`.

## Accessibility
Set `role` and `aria-*` attributes as upstream does (`set_aria_bool`, `set_aria_int`). Screen readers read them through
`accessible_source(doc)` (`accessibility_tree.odin`), which answers questions about roles, names, states, frames, relations and text by node id and is
connected to the window by `document_create_for_window`. Nothing is built before the first question; from then on `dom` collects changes and
reports them about every 15 ms. `src/gfx/accessibility.odin` has the platform-neutral types, `accessibility_darwin.odin` the NSAccessibility
side; another platform implements the seven procedures of `accessibility_other.odin`.

- Names follow the accname rules. A role without a name (tree, list, dialog, toolbar) needs an `aria-label`.
- Live regions (`role="alert"`, `role="status"`, `aria-live`) are announced when their content changes.
- An element that draws its text elsewhere, like an editor or a terminal, gives it with `set_accessible_text(el, &text)` and reports with
  `accessible_changed(el, .Value)` and `.Selection`. Take it away with nil before the element is destroyed.
