# Gaps: terminal_ui

Status: never run. `scripts/check.sh terminal_ui` FAILS, see "Blocked". Type-checked and linked only against a scratch copy of `src/`
in which `src/terminal` has another package name.

## Blocked by code outside this package

- `src/terminal` declares `package terminal`, and so does Odin's `core:terminal`, which `core:log` imports. A program that contains
  both does not compile. `base_ui` and `theming` import `core:log`, so this package and later `app` are affected. Another name in the
  `package` line of the files of `src/terminal` is enough; importers keep `import "hc:terminal"` and `terminal.`.

## Needs something from other packages

- `dom.Event` has no `left_mods`/`right_mods`. The view follows the key events of the modifier keys instead. A side that was pressed
  before the terminal had the focus counts as left; this matters for `option_as_meta = .Left/.Right`.
- `terminal.Mark` has no hover text (OSC 633 `SetMark` can carry one upstream), so marks have no hover.
- The hover delegate of `base_ui` has to be set before `view_create`; the sticky header and the find buttons ask for it only then.
- `terminal` exports no constructor for markers. Navigation follows commands and marks by id instead, and the reading out of new
  output follows the row ids of the frame.

## Different from upstream

- Font ligatures: runs are shaped with `calt`, or with the given features; there is no list of fallback ligatures for fonts that have
  none. A ligature never spans a change between bold, italic and normal.
- The grid follows a new width after 100 ms when the buffer has 200 rows or more; upstream measures the cost first.
- The query of the find widget is checked by the search itself. The text of an error is not shown, only the red border, because no
  `Context_View_Provider` is passed to the input. History is kept for the life of the view.
- "Toggle Visibility" in the gutter menu hides the gutter marks; upstream opens a picker for gutter and overview ruler.
- `Copy Output as HTML` selects the output for a moment and restores the selection.
- Pasting with `paste_warning = .Auto` asks when libghostty calls the text unsafe, which includes control sequences in a single line.
  Without a window and without an `ask` hook such a paste is dropped.
- Screen readers get the terminal as one text area (`view_accessible_content`), instead of one list element per row: the last 1000 rows, or all
  from the first visible one on when scrolled further up. `aria-valuetext` with the visible rows is updated once a second with `screen_reader`.
- Cells above and below the viewport are not drawn while scrolling: the terminal scrolls by whole rows, without smooth scrolling.

## Left to `app`

- Opening links, the question about unknown URL schemes, workspace search for `.Search` links, "Run Recent Command",
  "Go To Recent Directory", the documentation page, context menu contents (`Open_Menu`), and storing "Do not ask me again".
- Changing the font size with the wheel or keys: `view_font` and `view_set_font`.

## Not ported

- Select to previous or next line, copy mode on Windows and Linux, X11 primary selection.
- Suggest (completion popup), quick fixes, chat and initial hint, the dimensions overlay while resizing, terminal image export.
