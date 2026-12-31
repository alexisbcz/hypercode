# Gaps: `src/wb_search`

- No AI search, `%` quick text search or notebook results.
- Search editors: no peek on single click, no `focusResultsOnSearch`; results appear only when the search ends. Unsaved ones over 64 KB
  search again in the next session. Unsaved changes to an open `.code-search` file are not backed up (closing asks first).
- `search.sortOrder` is ignored in tree mode. Previews of very long lines are cut, so columns and `$1` previews there are approximate; the
  replacement itself uses the full text.
- Unsaved documents are matched by path without case; a file reached through a symlink is searched from disk.
- The view and the search editors share one stored history; the last one saved wins.
