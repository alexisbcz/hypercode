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
- [x] The Problems list stayed empty: views that are open at the start were filled before the features they use existed (`views_create_contents`).
- [x] Quitting could crash with a terminal open (features ended before their views), after a hover (the hover service kept elements of a closed
      window) and after the palette was used (focus went to editors that were gone).
- [x] A task with a short command could run forever: its exit was missed when it came together with the last output (`piped_drain`).

Not a bug: the word at the cursor is highlighted as soon as a file opens. VS Code does the same when the text gets the focus.

Tried with scripted input on 2026-12-31, second round, and working: quit, forced kill and reload with unsaved files (all text comes back, the files stay
untouched), closing a window with Save, Don't Save and Cancel, a second window, a build task, a light theme, a file of 300,000 lines (edit, find),
a folder of 50,000 files (quick open, search). Scrolling `text_model.odin` in a release build: 4.3 ms per frame on the CPU, 3 of 400 frames over
8.3 ms (120 Hz). Jumping 50 lines per frame: 4.5 ms, but 25 of 60 frames over 8.3 ms, 16.8 ms at worst. The work of the GPU is not in it.
- [x] Nothing could replace a command: the oldest registration won, not the newest (`linked_list_first` in `src/base/linked_list.odin`).
- [x] Every diff editor crashed the app (`diff_clear` in `src/workbench/editor_panes.odin`).
- [x] Registering a language after the start crashed (`src/editor_common/languages_registry.odin`).

Extensions from Open VSX, tried on 2026-12-31: Vim (motions, `dd`, insert, Escape), Sort Lines and Dracula work, also after a restart. Better Comments
runs but colours nothing. In a folder that is not trusted no code of an extension runs.

Third round, same day, and working: clangd (problems, hover, completion, inlay hints), lldb-dap (breakpoint, variables, call stack, step, continue).
All scripted tests also end with a normal quit while freed memory is overwritten (`MallocScribble=1 MallocPreScribble=1`), which shows most uses
of freed memory. `-sanitize:address` does not start with this compiler.

Fourth round, 2026-12-31, and working after the fixes below:
- Language servers: typescript-language-server, pyright, gopls, ols and the CSS, HTML and JSON servers of VS Code (problems, hover, completion with
  imports, signature help, definition, references, rename over two files, formatting, quick fixes, outline, as far as each has them); inlay hints
  and semantic colours with TypeScript and gopls; a server that is slow, one that crashes, and saving while it works.
- Debuggers: debugpy, Delve and js-debug (launch, attach, conditional and log points, steps, exceptions, setting a variable, watch, console,
  input in the terminal, restart, stop).
- Dragging with scripted mouse events: tabs, explorer, files from outside, selected text, sashes, views, terminal tabs.
- Input methods, with the calls that macOS makes (`NSTextInputClient`): Japanese, Chinese, Korean, emoji, dictation, accents; in the editor with
  several cursors, find box, quick open, settings, terminal.

- [x] Squiggles stayed where they were when the server moved a problem (`marker_decorations_service.odin`: markers are now told apart by a serial).
- [x] The quick fix menu never opened: nothing made its service (`action_widgets` in `src/workbench/window.odin`).
- [x] Quick fixes of the CSS server were left out: they are commands that VS Code's extension carries out (`css_code_action`).
- [x] Rows of the references list broke into two lines (`wraps_between` in `src/dom/inline.odin`).
- [x] The breakpoint widget and other zones opened at the top of the editor (`overlay_widgets.odin` took their `top` away).
- [x] Go programs could not read input, and their output was lost: Delve runs in the terminal, or with `outputMode: remote`.
- [x] Debuggers could not attach: no `${command:pickProcess}`; debugpy ignored `connect`.
- [x] A variable of a Node program kept its old value on the screen after it was set (`expression_set`).
- [x] Changed values in the debug views were covered by a solid colour. js-debug showed whole paths.
- [x] A file dragged in the explorer over a folder that opened was copied without a question instead of moved.
- [x] A view container dropped on another did not join it. A terminal could not be dropped on another one (tabs acted when the button went down).
      The list of terminals did not follow the active one.
- [x] A composition was thrown away by a click or a change of focus instead of kept. The candidate window stood at the start of the composition.

- [x] A damaged PNG printed in the terminal, or used as a picture, could freeze the editor and fill the memory (`core:image/png`): now `base.png_decode`
      and `gfx.jpeg_load`, tried with 306 damaged files in the terminal.

- [x] Pickers for icon themes, extensions, tab size and Unicode options freed their items while the list still showed them: Ctrl+P after it crashed.
- [x] Tabs and breadcrumbs ignored installed icon themes (`file_icon_view_set` in `src/workbench/editor_tabs.odin`).

Open:
- [ ] Search results, the Problems list and path suggestions show our own file icons, also with an installed icon theme.
- [ ] VoiceOver: the tree was read and driven by another program through the Accessibility API, but nobody has listened to it.
- [ ] Not tried yet: rust-analyzer, zls, debugging with `console: externalTerminal`, a remote debugger, dragging with the
      system's own drag session (to and from Finder), real input sources and dead keys of the keyboard (macOS composes only for the active app).
- [ ] TypeScript 7 has no `tsserver`: typescript-language-server refuses it. Its own server (`tsc --lsp --stdio`) is not a built-in definition.
