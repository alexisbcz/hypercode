# editor/contrib, part 1: gaps

Package `src/editor_contrib`: suggest, snippet, parameterHints, wordHighlighter, linkedEditing, smartSelect, symbolIcons, placeholderText,
inPlaceReplace, tokenization, editorState. Nothing here has run yet; it only type-checks.

## Needs work elsewhere

- Word-based completions are in `editor_browser/editor_worker_service.odin`; each window needs an `Editor_Worker_Service`.
- `Suggest_Memory_Service` and the textual highlight providers are created on first use and stored in the window's services. When a window
  closes before the application ends, call `suggest_memory_service_destroy` and `textual_highlight_feature_destroy`.

## Not ported

- Inline (AI) completions: `suggestInlineCompletions.ts`, and the wait for them before quick suggestions show. The place for the wait is
  marked in `trigger_quick_suggest` (suggest_model.odin).
- Telemetry and the durations it reports, for completions, their details and accepted items.
- The console warnings about invalid completion items and about unknown values of `editor.occurrencesHighlight`.
- `currentUpdateTriggerPromise`, `currentSyncTriggerPromise` and `setDebounceDuration` of linked editing: only for upstream's tests.
- Tap on a suggestion: AppKit has no touch screens.
- wordHighlighter looks for the document of a diff editor in the list of code editors. That list never has diff editors, so the branch is gone.

## Behaviour that differs

- Suggest memory with `recentlyUsedByPrefix`: upstream restores the entries with the most recent one ranked lowest. Here the order is kept.
- Completion items and models are reference counted instead of being disposed by the suggest model, so accepted items stay valid while
  their details load.
- A completion label that is only a string and one that is an object with only `label` are the same here.
- Icons of files and folders come from the package `icons` instead of the CSS of a file icon theme.
- parameterHints, linkedEditing, wordHighlighter: the providers that remain are not asked after a cancellation, or after the document closes.
- linkedEditing: a new request cancels the one before it. The word pattern of the language is read when it is used.
- "Start Linked Editing" with [uri, position] needs an active editor that can be written, because all editor actions do.
- parameterHints: hiding the widget within 100 ms stops its fade-in; upstream lets the class `visible` return.
- wordHighlighter: `Go to Next/Previous Symbol Highlight` without highlights does nothing; upstream throws.
