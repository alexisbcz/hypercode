# Gaps: editor/contrib, part 2 (hover, codeAction, codelens, inlayHints, gotoError, colorPicker, message, unicodeHighlighter, readOnlyMessage, floatingMenu)

Status: type-checked only, never run.

## Needs something outside of these files

- At shutdown, when the editors are gone and before the services are destroyed, the app calls `code_lens_cache_destroy`,
  `inlay_hints_cache_destroy` and `default_color_provider_destroy`. They hold answers of language servers.
- `MenuId.InlineChatEditorAffordance` is not in platform/menu_ids.odin, so "Quick Fix" is not added to that menu.
- `fmt` treats `{` as a placeholder: two CSS rules in platform_ui/hover_service.odin (rows and `hr` of the hover) write a single `{`
  and probably come out broken. Not changed, since the file belongs to platform_ui.
- `enumDescriptions` and `markdownDescription` in the argument schemas of commands get lost in `command_argument_schema_create`.

## Not ported

- Accessibility signals (hover, code actions, markers), telemetry and trace logs: there are no such services.
- The hooks for inline completions in the hover and in the light bulb, as the task asked.
- `_executeCodeActionProvider` answers `hasEdit` instead of the workspace edit itself.
- codelens: the removal of the old storage key `codelens/cache`, which never existed here.
- Hover: the render on a change of the tokenization registry, which has no effect in upstream.
- The setting for highlighting in comments and strings has no command, as in upstream, where those two actions are never registered.

## Behaviour that differs

- Lifetimes: sets of code actions, models of code lenses, hints and color pickers are reference counted instead of disposed. An answer of
  a provider lives until its last user is gone. A provider is only asked again after a check that it is still registered.
- Kept mouse events look up their target again when they are replayed.
- Content hover: the position of the widget is where the visible hover is shown; upstream never sets that field.
- Code actions: a second, identical request to the providers is skipped while the first one runs. The state of the light bulb is an
  event and a getter instead of an observable.
- codelens: lenses from the cache that have no provider go away when the document changes or they expire. "Show CodeLens Commands for
  Current Line" keeps the lenses it shows instead of finding them again.
- colorPicker: only a missing answer of a provider lets the default provider answer; an empty list is an answer. The default provider is
  registered with the first editor. The saturation box is painted pixel by pixel instead of with gradients of a canvas. The standalone
  picker also closes when the document changes.
- inlayHints: a hint is not inserted when the document changed while its edits were resolved. The highlight of a link is taken off with
  the hints that are on the line then, not with those from when it was put on. The hints are cached before the document changes, since
  the decorations are gone after it. While typing, the length of old hints that have no successor gets lost; upstream means to give it to
  the last hint, but does not.
- inlayHints: the link "Execute Command" is trusted for that one command only and its title is escaped, since it comes from a language
  server. Upstream trusts the whole text. The hover keeps the last 16 hints that the mouse was over; an older anchor gives nothing.
- unicodeHighlighter: in documents that are too large for the worker the counts of the visible ranges are really added up. In upstream
  they stay 0, and the banner always blames non-basic ASCII characters. The link "Adjust settings" is trusted for its command only.
- floatingMenu: a command of the menu gets a `^base.Uri`, borrowed for the call, as its argument.
