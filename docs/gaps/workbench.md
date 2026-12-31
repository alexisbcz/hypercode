# Gaps: the shell (`src/workbench`)

Status: type-checked only, never run. The API is in `docs/WORKBENCH.md`. The editor area adds its own section below.

## Shell: missing compared to upstream

- **Workspaces**: folders are added and removed, but not renamed or moved within the list, except in the file itself. No "Duplicate Workspace". A
  workspace file with unsaved changes in an editor is written nevertheless; the editor then reports the conflict.
- **Adding a folder to a window without a workspace** starts the window anew, so its terminals end (after asking).
- **Auxiliary windows** (an editor or view in a window of its own) and modal editors.
- **Activity bar** at the top or bottom of the side bar, and its compact size; labels instead of icons in the panel cannot be configured.
- **Title bar**: no custom title bar controls and no in-window menu bar for Windows and Linux; these need their own `*_windows.odin` and
  `*_linux.odin` for `application_darwin.odin` too.
- **Closing a folder or changing it** replaces the whole window content by a new `Workbench` at the same place. Terminals and other processes
  of the old folder end; the close participants are asked first.
- **Settings** `window.newWindowDimensions`, `window.nativeTabs`, `window.titleBarStyle`, `window.menuBarVisibility`,
  `window.zoomPerWindow`, `workbench.reduceTransparency` do not exist.
- **Color customizations** count in the user settings only, not in a workspace; no `editor.tokenColorCustomizations` or
  `editor.semanticTokenColorCustomizations`.
- **Notifications** cannot be silenced per source, and the centre is always at the bottom right.
- **Themes**: no `.tmTheme` files, no product icon themes. The themes folder is not watched: `workbench.action.reloadThemes` reads it again.
- **File icon themes**: the lookup is there (`application_file_icon`), but tabs, breadcrumbs, the explorer and the lists draw the built-in
  icons until they call it. WOFF2 fonts are handed to the system as they are; if it refuses one, a notification says so. A definition
  with an image and a mask shows only one of them, and `showLanguageModeIcons` is not read.
- **Command line**: `--new-window`, `--reuse-window`, `--goto` and paths. No `--wait`, `--diff`, `--add`, no reading from stdin.
- **Quick open** has no "quick navigate" (hold the modifier, release to open).

## Shell: different behaviour

- `window.autoDetectColorScheme` is on by default: the theme follows the light or dark mode of the system.
- One storage file per folder or empty window, `workspaces/<id>.json`. What all windows share is copied between the windows and the application at once.
- The last window that the user closes comes back at the next start.
- A second instance that gets no answer from the first one within a few seconds ends without opening anything.
- The menu bar runs a command directly; keys reach the keybindings of the window first.
- Each window registers the theming participant of the code editor, so its rules appear once per window in the shared style sheet.

# Gaps: the editor area and text files (`grid_view`, `editor_*`, `editors_support`, `text_file*`, `image_decode_darwin`)

Status: type-checked only, never run.

## Editor area: missing compared to upstream

- **Grid**: no sashes at the outer border, no resizing of a view in a direction.
- **Tabs**: no resource decorations (git colors and badges, problem counts), pinned tabs on a row of their own, tab groups selected together,
  "…/" shortening of long paths, or opening a tab by hovering over it while dragging. A tab dragged to another window opens the resource there
  and stays here; unsaved text does not travel.
- **Editor actions** in the title bar: `workbench.editor.editorActionsLocation` knows `default` and `hidden` only.
- **Editors**: no split inside of a group, "Compare with Clipboard", auxiliary windows or modal editors.
- **Diff editor** cannot be edited; the file is edited in its own tab. No accept or revert of single changes.
- **Image preview**: at most 8192 px per side, one frame of animations. The address of an SVG image (at most 2 MB) stays in memory until the end.
- **Recently used**: "next/previous recently used" and its picker cover one group, not the whole history.
- **Watermark** shows the shortcuts without a logo.

## Text files: missing compared to upstream

- **Encodings**: UTF-8, UTF-8 with BOM, UTF-16 LE and BE. No guessing of others; such files open read-only as files with invalid bytes.
- **Language detection** uses names and the first line, not the contents.
- **Saving**: `editor.formatOnSave` formats whole files, not only modified lines; no code actions on save, no saving with `sudo`.
- **Backups** are written about one second after an edit (five for large files), so a crash can lose that much.

## Bulk edits (rename, code actions, language servers)

- There is no preview of the changes: edits that need confirmation show a dialog with the files. `Bulk_Edits.preview` is where one can be set.
- A sequence of edits with one step that needs confirmation is refused as a whole.
- Snippets in files without an editor are inserted as plain text. More limits are in `docs/gaps/editor_lsp.md`.

## Different behaviour

- A save that still waits for a formatter or language server when the window ends writes the text as it is.
- Closing waits for running saves and backups, at most the ten seconds of the shell. What still runs then completes in the background, and a
  failure shows in another window, or on stderr when there is none.

## Linux

- Saving replaces the file (mode, owner where allowed, extended attributes and access lists are kept, links are followed), with the same
  fallback to writing in place as on macOS. The creation time becomes that of the last save: Linux has no call to set it. Flags of
  `chattr` such as `nodump` are lost; a file with `+i` is not written ("Operation not permitted") and
  the editor does not offer to unlock it: only root can.

## Windows

- Saving: `ReplaceFileW` keeps the attributes, the access list and the streams. Where it cannot be used (links with several names, some network drives) the file is written in
  place, after the text went to the recovery folder. Checked on Windows Server 2025 by `scripts/windows_sys_test`.
