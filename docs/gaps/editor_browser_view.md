# Gaps: editor/browser, part 2 (`view/` layers and overlays, `viewParts/` except cursors, selections, content and overlay widgets)

Status: type-checked only, never run.

## Dropped, no native meaning

- Everything of the GPU view: `gpu/`, editorViewGpu, gpuMark, the `*Gpu` files, `IMinimapPainter`, `IOverviewRulerPainter`, and the
  parameters that only they use (`shouldRenderDecoration`, `_decoratedLinesOnly`).
- viewLayer.ts, viewOverlays.ts: no HTML strings and no trusted types. Overlays give a list of nodes per line; a row is built again only
  if its list changed. Rows that leave the viewport are destroyed, not pooled.
- viewLine.ts: a line keeps a copy of its render input and does nothing if the next one is equal. The WebKit and Firefox workarounds
  of the range measuring are left out.
- minimapDirtyRows.ts: canvas_frame.odin takes its place. The decorations of the minimap and the overview rulers are vector commands;
  a frame equal to the last one is not painted again, any other is painted whole.

## Missing

- minimap.ts: no touch gestures (tap, drag, scroll by touch); the platform reports none.
- domLineBreaksComputer.ts: if a line can not be measured, it is not wrapped and the reason is logged.

## Different output

- Spaces of view lines are U+0020 with `white-space: pre`, not U+00A0 (see editor_common_view_cursor.md).
- lineNumbers.ts: the result of a custom line number function is plain text, not HTML.
- linesDecorations.ts: tooltips are decoded from their HTML-escaped form, because attributes are set and not parsed.
- whitespace.ts: a line without visible whitespace gets no SVG at all.
- indentGuides.ts: a guide whose column has no visible range is skipped; upstream would fail.
- overviewRuler.ts, decorationsOverviewRuler.ts, minimap.ts: lines of the canvas are rectangles on whole pixels. The border of the
  overview ruler has half of the colour's opacity (upstream's stroke is centred on the edge); the line above a section header is one
  row at 40 % opacity (upstream: a stroke 0.4 pixels wide).

## Behaviour that differs

- decorationsOverviewRuler.ts: "certainly render" is not lowered to "maybe render" by a later event of the same frame.
- minimap.ts: ratios are guarded where the content can not scroll, instead of giving NaN or infinity. The rows below the last line are
  painted again when the end of the text moves. Labels of section headers are cached by text until ten others replaced them, as
  upstream, so a cached label is not fitted again after the width changes.
