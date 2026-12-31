# icons

All 373 stable icons, 1408 beta drawings and 105 file-icon drawings are included, and upstream's three file-icon sets.

Left out:
- React components, sprites, previews and the Zed and VS Code packages. Icon color names (`Colors`) are CSS variables of a website.
- Codicons: a font, `base/codicons.odin`.

Differences:
- `file/nextjs` has one path with a linear gradient to transparent. `Icon_Path.gradient` describes it, but `gfx.Cmd_Path` only fills with
  one color; filled plainly, the diagonal does not fade out.
- `IconReplaceAll` has two stroked paths that repeat the outlines of its filled paths; the generator drops the strokes.
- Clip paths are all equal to the view box and are dropped. Shapes that reach outside the view box are not cut off.
- Coordinates are rounded to 1/1000 and arc radii to 1/500 of a view box unit.
- Upstream's theme has no language ids. `file_icon_for_language` maps VS Code language ids to its file extensions (our table).
- "LICENSE" and similar names are listed as extensions upstream; VS Code never matches them, Zed does. We follow Zed.
- `svg_path_flatten` supports filled outlines only, no strokes.
