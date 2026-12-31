# Gaps: editor/contrib, part 3 (find, folding, stickyScroll, multicursor, line and word operations, comment, clipboard, dnd, dropOrPasteInto, ...)

Status: type-checked only, never run.

## Needs something outside of these files

- `ec.text_model_find_*` drop the regex status, so `Budget_Exceeded` is lost there. Find therefore has its own search (find_search.odin),
  which shows the message in the find widget. Other callers of the text model still see "no match".
- `Editor_Action_Options` has no `canTriggerInlineEdits`; Paste As sets it upstream.
- Paste and drop edits that touch other files need a `Bulk_Edit_Service`. Without one the edit of the editor applies and an error
  notification tells that the rest did not.

## Not ported

- structuralDiff: nothing in scope uses it.
- dropOrPasteInto: dragging items of tree views (`ITreeViewsDnDService`, `LocalSelectionTransfer`); there is no such service.
  `clearInternalState` of the clipboard service exists for the web only.
- clipboard: the `execCommand` workarounds of browsers. The commands use the pasteboard directly.
- find: `filters` of the find state, which only notebooks use; named groups in the replace pattern, as upstream; `shouldAnimate` is
  accepted nowhere, the widget always animates by CSS.
- folding.css: the rules for the GPU renderer, which does not exist here.
- Telemetry.

## Behaviour that differs

- find: large documents are searched on a background thread over a snapshot, in slices that can be cancelled. Replace, Replace All and
  Select All Matches search synchronously. Replace All in a large document respects "whole word"; upstream ignores it there.
- dropOrPasteInto: a paste that only the plain-text provider would handle is the normal paste of the editor, without waiting. Copy metadata
  has only an id and mime types; the content comes from the editor's own metadata. "Configure default paste action" in Paste As works;
  upstream compares it with an item that it never offers.
- inlineProgress is ported although it is not in monaco-files.tsv: drop and paste use it.
- folding: an action that waits for new ranges also runs when the text changes once more meanwhile; upstream drops it. "Go to Next
  Folding Range" stops at the last region instead of reading behind it. More than 65535 ranges are cut; upstream throws.
- folding: when the start and end markers have the same flags, upstream joins both patterns. Here they are searched one after the other
  with the same precedence, so back references in the end marker count from its own groups.
- stickyScroll: no `stickyLine<number>` class. Lines that did not change keep their nodes; upstream builds them again when only the
  position moves. The minimum content width is that of the scrollbar, which is what upstream computes in effect.
- stickyScroll: a request that was replaced by a newer one does not cause a render.
- stickyScroll: folding range providers that are all unregistered are forgotten; upstream keeps using the last ones.
