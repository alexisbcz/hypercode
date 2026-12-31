# Gaps: editor/browser, part 3 (`controller/`, cursors, selections, content and overlay widgets)

Status: type-checked only, never run.

## Dropped, no native meaning

- The textarea edit context (`textArea/`), debugEditContext.ts, editContextFactory.ts. `effective_edit_context` selects nothing.
- nativeEditContext.ts: the text mirror of the EditContext, joining of split surrogates, `inputLatency`, log traces, the Electron and
  Firefox clipboard workarounds, the switch of the target window.
- pointerHandler.ts: pen, touch and iOS handlers. Only the mouse handler exists.
- mouseTarget.ts: hit testing of GPU lines, and the caret-from-point workarounds of other engines.

## Limits of the layers below

- Input methods see only the composition, not the document (gfx.md): no reconversion of text that is already there. Of the
  character bounds only one box is reported: the first character of the converted part, or of the composition.
- Input methods report one selected range instead of text formats: that part gets the thick underline, the rest thin ones.
  `edit-context-composition-none` is never used.
- Backspace, Delete, undo and redo work through keybindings only. Where a user removes the keybinding of Backspace or Delete, the
  browser still deletes a character; here the `delete*` input types are ignored.

## Behaviour that differs

- While IME is disabled the element keeps the focus with `contenteditable="false"`, instead of a read-only text area taking it.
- A click or an edit elsewhere during a composition keeps the provisional text and cancels the composition a moment later.
- Screen readers get the whole text from the model (`accessible_text.odin`), not the page around the cursor. Collapsed and hidden lines are
  part of the value, but not lines of their own. A diff editor says nothing about which lines were added or removed.
- The screen reader text is written in `render`, not in `prepare_render`, which must not change the tree.

## Needs wiring by others

- `screen_reader_keybinding_service` is nil until the application sets it. Until then the label of an inaccessible editor names no keys.
- The ARIA attributes, the text and the selection on the node have no reader before the VoiceOver bridge exists.
