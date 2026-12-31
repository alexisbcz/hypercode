# Gaps in `gfx`

The macOS side runs. Input methods were tried with the calls that macOS makes, not with real input sources; drags to and from other apps only as `Drag_Event`.

- **Linux**: see gfx_linux.md. **Windows**: see gfx_windows.md.
- **Accessibility**: macOS only; `accessibility_other.odin` has the empty procedures for Linux (AT-SPI) and Windows (UI Automation).
  The macOS side was read, driven and observed from another process through the Accessibility API. VoiceOver itself was never turned on, so what it
  says, in which order, and whether the item of a suggestion list is said twice (it is the shared focus element and also announced) are untried.
  Attributed strings carry no font, colour or spelling marks; there are no rotors and no custom actions.
- **Input methods see only the composition**, not the document around the caret: api.odin has no way to ask for it. Reconversion of
  committed text and dictation corrections that replace earlier text are therefore not supported (`replacementRange` counts inside the composition only).
  macOS keeps the text of a composition that ends early (click, other focus); the backends for Linux and Windows should do the same.
- **Keys handed back by an input method**: a key counts as handed back only if the input method sends a command (`doCommandBySelector:`)
  after committing text in the same key press. One that cancels the composition, or that inserts a control character instead of sending
  a command, still gives only a "Process" key.
- **Before macOS 14** frames come from a timer at the display's refresh rate instead of a display link.
- **Text antialiasing** is grayscale only. The stem darkening that macOS calls "font smoothing" is off, as with
  `-webkit-font-smoothing: antialiased`.
- **Synthetic bold** strokes the outline by 1/24 em; browsers use slightly different amounts. Advances are not widened.
- **File promises** (dragging a file that does not exist yet, or receiving one from Mail or Photos) are not supported in either direction.
- **File dialog filters**: macOS merges all filters into one list and does not show their names.
- **Cursors**: diagonal resize (before macOS 15), move and wait use AppKit's private cursors when present, else a public substitute.
- **Rounded or rotated clips** are antialiased per drawing, so a drawing exactly on top of another can show a faint seam on the curved edge.
- **Path masks** have 16 vertical coverage levels per pixel row (horizontal coverage is exact).
