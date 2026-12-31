# Gaps: editor/browser, part 1 (public types, extensions, core commands, configuration, services, code editor widget)

Status: type-checked only, never run.

## Dropped, no native meaning or no user

- observableCodeEditor.ts: the plain events of `Code_Editor` serve instead.
- inlineCompletionsService.ts, triggerInlineEditCommandsRegistry.ts, renameSymbolTrackerService.ts: nothing in scope uses them.
- diffAlgorithmRollout.ts and all telemetry. editorMarkdownSanitizer.ts: `base_ui/markdown_view.odin` renders Markdown.
- markerDecorations.ts: the contribution only made sure that a service is created. The application creates the service.
- codeEditorWidget.ts: `editorViewBackgrounds`, `IUserInteractionService`, diff editor models. abstractCodeEditorService.ts: the events for
  diff editors.
- editorWorkerService.ts: the worker manager and the synchronization of models. `ec.editor_worker_*` copy the text into a pool job.
- editor.css: `::-ms-clear` and `.editorCanvas`.
- openerService.ts is `platform/opener.odin`.

## Only an interface

- bulkEditService.ts: upstream's file holds types only. The application must implement `Bulk_Edit_Service` and register it.
- `Code_Editor_Service` needs `active_code_editor` and open handlers from the application.

## Behaviour that differs

- "offWithInlineSuggestions" (the default of `editor.wordBasedSuggestions`) always acts like "matchingDocuments": the check for inline
  suggestions depends on a setting of Copilot, which is not ported.
- The duration of word based completions includes the wait for a pool thread.
- Drops: the editor itself inserts the text or the paths unless a listener of `on_drop_into_editor` sets `is_handled`. Upstream's
  text area does this on its own.
- A view that is replaced inside one of its own events is freed a little later. Destroying the text model inside such an event stops the
  program with a message; upstream carries on.
- Decoration types: injected text is always part of the resolved options; upstream leaves it out where the options are not writable.
- Sub types of decorations are keyed by a 32-bit hash of their render options, as upstream. The hash values are other ones.
- dataTransfer.ts: the clipboard cannot list its formats, so only plain text, HTML, URI lists and the editor's own metadata are copied.
  Images and other private formats on the clipboard are missing. The type of a file comes from a short table of extensions, else "".
