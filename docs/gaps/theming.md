# theming

Input: VS Code color themes (JSON with comments, `include`). Output: plain data in `Theme`. The ten Pierre themes are embedded.

Left out:
- Shiki and Zed collections, `createZedTheme.ts`, React bindings, server rendering, `unwrapDefault`: dropped or without a native meaning.
- `color/cvd.ts` and `color/deltaE.ts`: only upstream's design-time accessibility tests and preview pages use them, never a theme.
- Defaults of VS Code's color registry (`registerColor`, light/dark/high contrast): they belong to Monaco's `platform/theme`.
  `theme_get_color` reports "not set" for an id that a theme does not define.
- TextMate `.tmTheme` files (`"tokenColors": "./file"`): the reference is ignored; the theme's other parts are used.
- High-contrast types (`hcDark`, `hcLight`) are treated as dark and light.
- Token backgrounds are read, but no style exposes them, as in VS Code.

Differences:
- Display P3 colors (the two "vibrant" themes) are converted to sRGB and clipped, because `gfx` takes sRGB in 0..1. The original
  text stays in `theme.colors`.
- `normalizeThemeColors` runs when a theme is loaded instead of lazily, and changes it in place. Upstream allows this.
- `deriveMutedFg` evaluates the CSS `color-mix()` that upstream returns for colors that are not hexadecimal.
- Upstream has no conversion from VS Code scopes to `highlights` token names in its sources, only converted theme files. The table
  `TOKEN_SOURCES` in `token_styles.odin` is ours. Compared with those files, all ten Pierre themes get the same color for every token
  except: `emphasis*` (we use the theme's Markdown color, they inherit), `string.special.symbol` and `property.json_key` (we use the
  color the VS Code theme gives to that scope), and `predictive` (we use the punctuation color). The comparison was a script over
  the data, not a run of the Odin code.
- Resolver and controller use callbacks: `done` runs before the call returns when the theme is cached; destroying a resolver cancels
  waiting requests. The host reports the system appearance and stores the selection (`Theme_Persistence`, JSON helpers included).
- `Theme_Collection_Source` (nested collections) became variadic lists of descriptors.
