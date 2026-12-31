# Bugs seen while running the app

Fixed:
- [x] Two commands registered twice stopped the start (2026-12-30).
- [x] Every fixed height below a parent of unknown height became 0 (`48px + 0% * NaN`): no tabs, activity bar icons or file tree.
      `len_resolve` in `src/dom/css_value.odin`; found with a windowless `dom` program, which is a good base for the layout tests.
- [x] Features started before the editor area, views and status bar existed (`window.odin`).
- [x] Link failures `_element`: compiler bug, see the end of `docs/PORTING.md`.
- [x] Typing crashed: `for x in m[key]` with a missing key (compiler bug, see `docs/PORTING.md`); also in diffs, file nesting, lsp.
- [x] Completions of settings, snippets and the debug console were freed twice (receiver and promise).
- [x] Drawing crashed when a first layer texture was made: `list[f()]` reads the list before `f` grows it. Same in `words/block.odin`.
- [x] Reused list rows showed old text or crashed: a detached box kept valid runs (`leave_tree` in `src/dom/document.odin`).
- [x] Floats without `clear` each got their own line (search and find buttons).
- [x] Opening another file crashed in the breadcrumbs (items destroyed after their elements).
- [x] Breadcrumb separator and "rerun task" icons were not registered; matches in search results were unreadable.

Tried with scripted input on 2026-12-31 and working: typing, completion, undo/redo, save, folding, split editors, find, replace, several
cursors, palette, quick open, search, terminal (split, vim, kill), git diff/stage/commit, new file/folder, themes, settings, shortcuts.

Open:
- [ ] The word at the cursor is highlighted as soon as a file opens.
- [ ] Quick open shows a general file icon for README.md; the explorer shows the Markdown one.
- [ ] The native context menu writes shortcuts as text: "Cut [⌘X]".
- [ ] Not tried yet: a debug session, language servers, tasks, dragging, several windows, closing with unsaved files, restart, large
      files and folders, IME, VoiceOver, scrolling speed.
