# Gaps: editor/common, part 3 (languages/, services/, config/)

Status: type-checked only, never run. The generators ran; their output was not compared with a running VS Code.

## Replaced by something else

- languages/supports/tokenization.ts (token themes, CSS for color and font maps): packages `theming` and `highlights`.
- languages/textToHtmlTokenizer.ts: only tokenizeLineToHTML. tokenizeToString and its CSS classes: `highlights.highlight_html`.
- languages/nullTokenize.ts: no tokenizer states; a line without tokens is `line_tokens_create_empty`.
- services/editorWebWorker.ts, editorWorkerHost.ts, editorBaseApi.ts, textModelSync/*: thread-pool jobs on a snapshot of the text. There
  is no mirror model that lives on between jobs, so every job copies the document.
- services/diffTiming.ts and the choice of a diff algorithm: package `patches`. No moved code. The line diff has no time limit and
  cannot be cancelled once it runs, so `max_computation_time` is not enforced there.
- services/getIconClasses.ts: returns an icon of package `icons`, not CSS classes for icon themes. The parent directory has no influence.
- The CSS and DOM parts of editorConfiguration.ts (view backgrounds, shadow DOM).

## Not ported

- services/completionsEnablement.ts: a setting of Copilot.
- services/semanticTokensDto.ts: the binary format between the extension host and the window.
- services/treeViewsDnd.ts, treeViewsDndService.ts: drags from extension tree views into the editor.
- Inline completion, inline value and evaluatable expression registries of languageFeatures.ts (their types are not ported, see
  editor_common_core.md).
- Settings: editor.experimentalGpuAcceleration, diffEditor.diffAlgorithm, diffEditor.experimental.showMoves and verifyDiffSampleRate,
  the experimental tree-sitter, async tokenization and web assembly settings, editor.dirtyDiff/minimalEdits.useDiffPackage. The option
  experimental_gpu_acceleration still exists, unused.

## Behaviour that differs

- The word-based completion provider belongs to editor/browser. `editor_worker_textual_suggest` does its work.
- An invalid regular expression in a language configuration is reported once and then matches nothing.
- linkComputer.ts: custom state machines cannot be passed in.
- editorOptions.ts: applyUpdate compares lists of objects by value.
- defaultDocumentColorsComputer.ts and the origin of links: no IDNA or IPv4 normalization of host names.
- languagesRegistry.ts: disposing a definition rebuilds the registry at once. The association lookup returns only the best match.
- modelService.ts: a settings change that does not concern a model keeps its remembered options; upstream forgets them and then
  applies the next change in full.
- markerDecorationsService.ts: markers are compared by content instead of by reference, so replacing markers by equal ones does not
  fire. The start column corrected for whole-line markers is not written back into the marker service.
- semanticTokensStylingService.ts: Odin has no weak map. Call `semantic_tokens_styling_service_forget` when a provider is freed.
- inMemoryTextModelService.ts: a promise is the reference; releasing it gives the document up.

## Language data

- odin and zig: no upstream source has a configuration, so those in scripts/gen/language_configs.py (OWN) are written for this project.
- The other languages that only `highlights` knows (toml, cmake, elm, erlang, vue and about 85 more) have a name and files, but no
  comments, brackets or indentation rules, because no upstream source has them.
- No lexer in `highlights`: aes, azcli, csp, ecl, flow9, freemarker2*, ignore, jsx-tags, lexon, m3, pla, postiats, qsharp, redis, sb,
  scilab, search-result. They are edited as configured and shown without colors.
- Icons and descriptions that extensions give to languages are not in the data.
