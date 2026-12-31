# Gaps: editor/common, part 4 (`cursor/`, `commands/`, `viewModel/`, `viewLayout/`)

Status: type-checked only, never run.

## Different output

- viewLineRenderer.ts: gives styled runs and a character mapping instead of HTML. Spaces and tabs are U+0020 instead of U+00A0. NUL
  without control character rendering becomes U+FFFD. The "Show more" text of long lines is a run with the flag `.Overflow`.
- viewModelImpl.ts: getRichTextToCopy still gives HTML, for the clipboard. Without a color map it writes #000000 where upstream writes
  "undefined". getPlainTextToCopy always gives a list of texts (one text = upstream's plain string, none = "").

## Expected from the view layer

- browser/view/domLineBreaksComputer.ts is not here. For `wrappingStrategy: advanced` the view model calls the
  `Line_Breaks_Computer_Factory` that it is given as `dom_line_breaks_computer_factory`; there is no fallback if it is missing.
- `Batchable_Target` is a pair of begin and end procedures instead of one that takes a closure.

## Behaviour that differs

- viewModelImpl.ts: every change of the options creates the cursor configuration again, not only the ones in
  `CursorConfiguration.shouldRecreate`, because it borrows strings from the options.
- viewModelLines.ts: a model position below the last visible line goes to that line where upstream reads past the end.
- cursorDeleteOperations.ts: cut sorts a copy of the selections by their start. Upstream compares a start with an end and sorts
  the caller's array.
- cursorWordOperations.ts: deleting a word part to the left does nothing with fewer than three candidates. The Intl word segmenter
  depends on wordCharacterClassifier.
- surroundSelectionCommand.ts and some other commands: where upstream would fail on missing inverse edits, the cursor stays.
- viewLayout.ts, overviewZoneManager.ts: the ratio is guarded when the outer height is 0.
- linesLayout.ts: ids of removed view zones stay in memory until the layout is destroyed.
- cursorMoveCommands.ts: the metadata of the command `cursorMove` is a set of constants, not a JSON schema.
- cursor.ts: no log line when overlapping commands are ignored.

## Kept as upstream has it

- lineHeights.ts: how custom line heights shrink when lines inside them are deleted.
- viewModelLines.ts: visible columns of bracket guides are not converted in wrapped lines.
- monospaceLineBreaksComputer.ts: `wordWrapBreak*Characters` outside the BMP do not match, because lines are read by UTF-16 unit.
