# Gaps: editor/contrib, part 4 (zoneWidget, peekView, documentSymbols, gotoSymbol, rename, quickAccess, links, format, semanticTokens)

Status: type-checked only, never run.

## Needs something outside of these files

- quickAccess: upstream has only base classes here, so `register_quick_access` registers nothing. The subclasses of
  editor/standalone (":" "::" "@" ">" and the actions editor.action.gotoLine, gotoOffset, quickOutline, quickCommand) are not in the
  file list. The workbench registers providers made from Goto_Line_Quick_Access, Goto_Symbol_Quick_Access and
  Editor_Commands_Quick_Access.
- semanticTokens: Document_Semantic_Tokens_Feature is an editor feature (`ec.register_editor_feature`). Nothing calls
  `ec.get_editor_features` yet, so whole-document semantic tokens stay off. Those of the viewport do not depend on it.
- semanticTokens: the setting `editor.semanticHighlighting.enabled` is not registered. Without a value the theme decides.

## Not ported

- diffEditorBreadcrumbs: not in the file list.
- Accessibility signals (format, and the `userGesture` argument that only they use): there is no such service.
- Trace logs of the outline model, rename and format: there is no log service. Errors that upstream logs are reported as unexpected.
- Keybindings that only apply in a web browser (IsWebContext).
- semanticTokensDto: `_provideDocumentSemanticTokens` and `_provideDocumentRangeSemanticTokens` answer `{type: "full", data}` instead of
  the packed bytes for the extension host.
- The editor option `editorViewBackgrounds` of the embedded preview of the references; CSS sets the backgrounds.

## Behaviour that differs

- References tree: package `trees`. Its search, which starts when a letter is typed, replaces the find and type navigation of Monaco's
  tree. The text of a reference is empty until its document is resolved.
- References widget: when another reference is revealed before a preview is loaded, the older preview is skipped.
- Peek view: the context keys of the embedded editor are bound a turn later.
- GenericGoToLocationAction: its id `editor.action.goToLocation` cannot be chosen as an alternative command in the settings.
- Rename called with [uri, position] needs an active editor, because all editor actions do.
- Links: a new computation cancels the running one, and clicks work with the shown links until new ones replace them.
- Format: overlapping ranges are joined to the range that covers both; upstream ends at the end of the later one.
- Format on paste is also set up when the contribution is created, not only after the first event.
- Formatting a document without an editor ignores a change of the line endings, like upstream.
- Quick access in a diff editor works with its modified editor; the view state of the original side is not restored.
- Semantic tokens of a provider that was unregistered are dropped without telling the provider.
