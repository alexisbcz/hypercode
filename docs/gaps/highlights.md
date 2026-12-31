# highlights gaps

`src/highlights` is type-checked only; nothing has been run.

Not ported yet (next wave):

- Languages without a `lang_*.odin` file give one plain run (`language_is_ported` is false). `registry_generated.odin` ends with the
  fallbacks this needs. Effects on ported languages: YAML front matter in Markdown is not recognised (`astro`, `yaml`), and fences in an
  unported language are plain.

Left out on purpose:

- ANSI input, and HTML with CSS variables, several themes or prepared openers. Only HTML with inline styles remains.
- Display P3 colours in HTML: `Html_Style` holds RGBA.
- Lexers registered at run time (`registerLanguages`): they are WebAssembly modules upstream. Hypercode's are compiled in.
- WebAssembly loading, instance pools and separate modules for embedded languages: no native meaning.
- Theme parsing, bundled themes, theme CSS and themed token objects: `theming` does this.
- `onDeferTokenize`, `pause` and `resume`: the caller decides when to call `live_tokenizer_run`.
- The change list in old and new coordinates: `run` returns the changed lines in current coordinates.

Different on purpose:

- Upstream's live tokenizer keeps the text. This one reads it from the model, so `apply_edits` needs the new line count.
- Records and line states also carry the language of the last token. In rare cases an edit retokenizes a few more lines.
- Unpaired surrogates reach the lexers as U+FFFD. Upstream's live tokenizer can keep them as WTF-8. Both are three non-identifier bytes.
- `ID_Start` and `ID_Continue` come from Python's Unicode version, named in `unicode_generated.odin`; upstream uses the JavaScript
  engine's.
