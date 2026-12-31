# Gaps in `dom`

Nothing in this package has been run yet: it type-checks.

## Unfinished: affects ported views
- **Fade masks**: `mask-image` works on boxes that are only a background color (icons, wavy lines). Masking real content (gradient fade at the
  end of a text) is ignored: `gfx` cannot composite a layer through a mask. Only the first mask layer is used; raster masks are not supported.
- **`filter`, `backdrop-filter`, `mix-blend-mode`, `text-shadow`**: ignored; `gfx` has no offscreen effects.
- **`contenteditable`**: delivers input, composition and clipboard events, but has no default editing and no caret of its own.
- **`<select>`** is an ordinary box without a popup. Use `gfx` menus or a ported list.
- **Selection dragging** does not scroll its container at the edges, and arrow keys do not extend a document selection. Text controls handle keys,
  and scroll to the caret.
- **Drag image** is a text label, not a picture of the element: `gfx` cannot render an element to a bitmap.
- **Incoming drags** expose text and file paths only (`gfx.Drag_Event` carries no HTML or private formats).
- **Accessibility**: `aria-owns`, `aria-flowto`, `aria-errormessage`, `aria-details`, CSS `content` in names and column spans are not used. A list that
  recycles its rows only has elements for the rows that exist; the others are known by number (`aria-setsize`).
- **`z-index` on static flex and grid items** is ignored; it needs `position`.
- **`@scope` and `@starting-style`** blocks are skipped. Use `animate` for entry transitions.
- **Popover API, `<dialog>.showModal()`, fullscreen**: there is no top layer; `:popover-open`, `:fullscreen`, `:target`, `:visited` and
  `:host-context()` never match. Append popups to `body` with a high `z-index`.
- **Transitions** of `box-shadow`, `background-image`, `grid-template-*`, `max-height: none` and other non-numeric values switch at once. Custom
  properties inside `@keyframes` are not animated.
- **Images**: PNG, JPEG and SVG. GIF and WebP are not decoded. `object-fit` is ignored.

## Simplifications in layout and painting
- A block inside an inline element is laid out as a line of its own inside the surrounding inline content.
- Floats shorten the lines of their own block container only, not those of nested blocks.
- `text-align: justify` aligns to the start. `text-indent`, `hyphens`: no hyphenation.
- Bidirectional text: every run is shaped by CoreText and its caret positions follow the glyphs, but runs of different direction on one line keep
  logical order inside their block direction (no full UAX #9 reordering across elements).
- One text decoration per text: a nested `text-decoration` replaces the outer one instead of adding to it. `text-underline-offset` is ignored.
- Several background layers share the size, position and repeat of the first. `background-attachment: fixed` is ignored.
- Elliptical corner radii use the horizontal radius. `clip-path` supports only the "hide completely" idioms.
- Radial and conic gradients are always centered in their box.
- Tables: collapsed borders are drawn as separate borders without spacing; positioned cells are not supported.
- Stacking: inside one context, flow content is painted in tree order, not in CSS's separate passes for blocks, floats and inlines.
- 3D transforms, `perspective`, `backface-visibility` and individual `rotate` axes are ignored.
- SVG: shapes, paths, `use`, `symbol`, transforms, fill and stroke. Gradients are averaged to one color; `clipPath`, `mask`, `pattern`, `text`,
  dashed strokes and CSS `stroke-linecap/linejoin` (the attributes work) are not supported.
- Elements inside `display: none` have no up-to-date computed style.

## No native meaning, ignored on purpose
`touch-action`, `text-rendering`, font smoothing, `app-region` (use `gfx.window_begin_drag`), `overscroll-behavior`, `overflow-anchor`, `scroll-behavior`
(use the ported smooth scrolling), `content-visibility` (culling is automatic), `forced-color-adjust`, `caret-animation`, tap highlight, `zoom`,
`font-display`, `box-decoration-break`, `quotes`. The full list is in `props_init` (`src/dom/css_props.odin`). Font ligatures are controlled by
`font-feature-settings`, not by `font-variant-ligatures` or `font-kerning`. Touch, gesture and stylus events, form submission, navigation of links
and native validation do not exist. HTML parsing has no script execution and no sanitizer: callers decide which tags they accept.

## Visibility
`dom` does not install the window state handler itself, because `gfx` has one slot per window: the app must forward the state. The caret of a focused text
control keeps blinking while hidden.

## Memory
Atoms (except element ids), class strings, interned value lists and parsed selectors live until the process ends. Replacing sheets very often (every keystroke of a
theme editor) therefore grows memory slowly.
