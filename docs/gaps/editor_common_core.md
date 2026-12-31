# Gaps: editor/common, part 1 (`core/` and the top-level files)

Status: type-checked only, never run. Files: position.odin, range.odin, ... , languages.odin, editor_common.odin, cursor_common.odin.

## Replaced by package `highlights`

- languages.ts: Token, TokenizationResult, EncodedTokenizationResult, IState, ITokenizationSupport, background tokenizers, SyntaxNode,
  QueryCapture, lazy tokenization supports. tokenizationRegistry.ts keeps the color map and its change event only; there is no
  registration of supports or factories.
- encodedTokenAttributes.ts: the metadata layout stays. getClassNameFromMetadata and getInlineStyleFromMetadata are one procedure that
  returns colors and font styles, because there is no CSS.
- Font tokens (IFontToken, font tokens changed events) do not exist, so a theme cannot give tokens a font size or line height.

## Behaviour that differs

- wordCharacterClassifier.ts: the cache of classifiers is unbounded instead of an LRU of 10. Real settings use one or two.
- wordHelper.ts: a word pattern that matches the empty string is stepped over instead of ending the search.
- viewModelEventDispatcher.ts: a view event handler that is removed while events are delivered gets no more of them; upstream still
  delivers the current batch.
- textModelEditSource.ts: rename edits do not carry the old and new name. Sources for chat, inline completions and AI edits, toKey,
  EditDeltaInfo, isAiEdit and isUserEdit are missing: they feed telemetry and AI features.
- editorColorRegistry.ts: the rule for the background of the input method text is `editor_ime_input_background`; the view must use it.

## No consumer in scope, not ported

- languages.ts: inline completions (contrib/suggest/browser/suggestInlineCompletions.ts registers such a provider, but nothing in scope
  shows its results), evaluatable expressions, inline values, comment threads, ExternalUriOpenerPriority, isLocation, isLocationLink.
- editorCommon.ts: IEditor, ICompositeCodeEditor and every diff editor type. The code editor widget is one concrete struct in
  editor_browser; so is its decorations collection.
- core/2d/rect.ts, core/2d/size.ts, core/ranges/columnRange.ts, core/ranges/rangeSingleLine.ts, core/edits/lineEdit.ts,
  core/text/getPositionOffsetTransformerFromTextModel.ts.
- core/stringBuilder.ts: a `[dynamic]u16` does the same.
- offsetRange.ts: OffsetRangeSet. lineRange.ts: LineRangeSet (its union is inside line_range_join_many), mapToLineArray, forEach and serialize (callers loop over the numbers).
- edit.ts: decomposeSplit, applyToOffset and its variants, AnnotationReplacement. stringEdit.ts: rebase, trySwap, removing common
  prefixes and suffixes, end-of-line normalization, annotated edits, applyEditsToRanges, JSON.
- textEdit.ts: compose, mapPosition, mapRange, the inverse mappings, toString, joinReplacements, extending and trimming replacements.
- abstractText.ts: LineBasedText, ArrayText.
