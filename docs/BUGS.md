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
- [x] Shortcuts in native menus were written as text ("Cut [⌘X]") on keyboards other than US ones: menus now use the character of the key
      (`menu_accelerator` in `src/base_ui/native_menu.odin`, also for the menu bar). Shift with punctuation stays text, as in VS Code.
- [x] Quick open showed a general icon for every file.

Not a bug: the word at the cursor is highlighted as soon as a file opens. VS Code does the same when the text gets the focus.

Tried with scripted input on 2026-12-31, second round, and working: quit, forced kill and reload with unsaved files (all text comes back, the files stay
untouched), closing a window with Save, Don't Save and Cancel, a second window, a build task, a light theme, a file of 300,000 lines (edit, find),
a folder of 50,000 files (quick open, search). Scrolling `text_model.odin` in a release build: 4.3 ms per frame on the CPU, 3 of 400 frames over
8.3 ms (120 Hz). Jumping 50 lines per frame: 4.5 ms, but 25 of 60 frames over 8.3 ms, 16.8 ms at worst. The work of the GPU is not in it.

Open:
- [ ] Not tried yet: a debug session, language servers, dragging, IME, VoiceOver.
