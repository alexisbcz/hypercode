# Gaps: `src/wb_files`

- Workspace folders cannot be reordered by dragging (workbench has no procedure for it).
- The open editors view refreshes after keys and mouse actions: workbench has no event for tabs opened in the background, moved or pinned.
- `search.quickOpen.includeSymbols` is missing; quick open rows show a generic file icon. `search.*` ignore settings are read for the first
  folder only. Quick open with 500,000 files has not been measured.
- `trees` may show its error tooltip while typing a name with "/" (creating `a/b.txt` works).
- A permanently deleted folder cannot be undone; undoing a permanent delete does not restore permissions.
- No "Open With…" and no "Compare New Untitled Text Files". An installed theme's icon disappears while a row is being renamed.

## Windows

- Type-checked only. "Trash" in texts means the recycle bin.
- Files of a cloud drive that are not on the computer are listed, but the search does not download them.
