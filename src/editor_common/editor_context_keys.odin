// Ported from vscode/src/vs/editor/common/editorContextKeys.ts (MIT)
//
// Bind them with platform.raw_context_key_bind_to.
package editor_common

import "hc:platform"

EDITOR_CONTEXT_SIMPLE_INPUT := platform.Raw_Context_Key{key = "editorSimpleInput", default_value = false, hide = true}
EDITOR_CONTEXT_TEXT_FOCUS := platform.Raw_Context_Key{key = "editorTextFocus", default_value = false, description = "Whether the editor text has focus (cursor is blinking)"}
EDITOR_CONTEXT_FOCUS := platform.Raw_Context_Key{key = "editorFocus", default_value = false, description = "Whether the editor or an editor widget has focus (e.g. focus is in the find widget)"}
EDITOR_CONTEXT_TEXT_INPUT_FOCUS := platform.Raw_Context_Key{key = "textInputFocus", default_value = false, description = "Whether an editor or a rich text input has focus (cursor is blinking)"}
EDITOR_CONTEXT_READ_ONLY := platform.Raw_Context_Key{key = "editorReadonly", default_value = false, description = "Whether the editor is read-only"}
EDITOR_CONTEXT_IN_DIFF_EDITOR := platform.Raw_Context_Key{key = "inDiffEditor", default_value = false, description = "Whether the context is a diff editor"}
EDITOR_CONTEXT_IS_EMBEDDED_DIFF_EDITOR := platform.Raw_Context_Key{key = "isEmbeddedDiffEditor", default_value = false, description = "Whether the context is an embedded diff editor"}
EDITOR_CONTEXT_IN_MULTI_DIFF_EDITOR := platform.Raw_Context_Key{key = "inMultiDiffEditor", default_value = false, description = "Whether the context is a multi diff editor"}
EDITOR_CONTEXT_MULTI_DIFF_EDITOR_ALL_COLLAPSED := platform.Raw_Context_Key{key = "multiDiffEditorAllCollapsed", description = "Whether all files in multi diff editor are collapsed"}
EDITOR_CONTEXT_MULTI_DIFF_EDITOR_ITEM_ALL_UNCHANGED_REGIONS_SHOWN := platform.Raw_Context_Key{key = "multiDiffEditorItemAllUnchangedRegionsShown", default_value = false, description = "Whether all unchanged regions of a multi diff editor file are revealed"}
EDITOR_CONTEXT_MULTI_DIFF_EDITOR_RENDER_SIDE_BY_SIDE := platform.Raw_Context_Key{key = "multiDiffEditorRenderSideBySide", default_value = true, description = "Whether the multi diff editor renders diffs side by side instead of inline"}
EDITOR_CONTEXT_HAS_CHANGES := platform.Raw_Context_Key{key = "diffEditorHasChanges", default_value = false, description = "Whether the diff editor has changes"}
EDITOR_CONTEXT_COMPARING_MOVED_CODE := platform.Raw_Context_Key{key = "comparingMovedCode", default_value = false, description = "Whether a moved code block is selected for comparison"}
EDITOR_CONTEXT_ACCESSIBLE_DIFF_VIEWER_VISIBLE := platform.Raw_Context_Key{key = "accessibleDiffViewerVisible", default_value = false, description = "Whether the accessible diff viewer is visible"}
EDITOR_CONTEXT_DIFF_EDITOR_RENDER_SIDE_BY_SIDE_INLINE_BREAKPOINT_REACHED := platform.Raw_Context_Key{key = "diffEditorRenderSideBySideInlineBreakpointReached", default_value = false, description = "Whether the diff editor render side by side inline breakpoint is reached"}
EDITOR_CONTEXT_DIFF_EDITOR_INLINE_MODE := platform.Raw_Context_Key{key = "diffEditorInlineMode", default_value = false, description = "Whether inline mode is active"}
EDITOR_CONTEXT_DIFF_EDITOR_SHOW_WHITESPACE_DIFFERENCES := platform.Raw_Context_Key{key = "diffEditorShowWhitespaceDifferences", default_value = false, description = "Whether the diff editor shows leading and trailing whitespace differences"}
EDITOR_CONTEXT_DIFF_EDITOR_TEMPORARY_INLINE_MODE := platform.Raw_Context_Key{key = "diffEditorTemporaryInlineMode", default_value = false, description = "Whether inline mode is temporarily active after manually resizing the diff editor"}
EDITOR_CONTEXT_DIFF_EDITOR_AUTOMATIC_RENDER_SIDE_BY_SIDE := platform.Raw_Context_Key{key = "diffEditorAutomaticRenderSideBySide", default_value = true, description = "Whether automatic diff editor layout would render side by side"}
EDITOR_CONTEXT_DIFF_EDITOR_ORIGINAL_WRITABLE := platform.Raw_Context_Key{key = "diffEditorOriginalWritable", default_value = false, description = "Whether modified is writable in the diff editor"}
EDITOR_CONTEXT_DIFF_EDITOR_MODIFIED_WRITABLE := platform.Raw_Context_Key{key = "diffEditorModifiedWritable", default_value = false, description = "Whether modified is writable in the diff editor"}
EDITOR_CONTEXT_DIFF_EDITOR_ORIGINAL_URI := platform.Raw_Context_Key{key = "diffEditorOriginalUri", default_value = "", description = "The uri of the original document"}
EDITOR_CONTEXT_DIFF_EDITOR_MODIFIED_URI := platform.Raw_Context_Key{key = "diffEditorModifiedUri", default_value = "", description = "The uri of the modified document"}
EDITOR_CONTEXT_COLUMN_SELECTION := platform.Raw_Context_Key{key = "editorColumnSelection", default_value = false, description = "Whether `editor.columnSelection` is enabled"}
EDITOR_CONTEXT_HAS_NON_EMPTY_SELECTION := platform.Raw_Context_Key{key = "editorHasSelection", default_value = false, description = "Whether the editor has text selected"}
EDITOR_CONTEXT_HAS_MULTIPLE_SELECTIONS := platform.Raw_Context_Key{key = "editorHasMultipleSelections", default_value = false, description = "Whether the editor has multiple selections"}
EDITOR_CONTEXT_TAB_MOVES_FOCUS := platform.Raw_Context_Key{key = "editorTabMovesFocus", default_value = false, description = "Whether `Tab` will move focus out of the editor"}
EDITOR_CONTEXT_IS_IN_EMBEDDED_EDITOR := platform.Raw_Context_Key{key = "isInEmbeddedEditor", default_value = false, hide = true}
EDITOR_CONTEXT_CAN_UNDO := platform.Raw_Context_Key{key = "canUndo", default_value = false, hide = true}
EDITOR_CONTEXT_CAN_REDO := platform.Raw_Context_Key{key = "canRedo", default_value = false, hide = true}
EDITOR_CONTEXT_HOVER_VISIBLE := platform.Raw_Context_Key{key = "editorHoverVisible", default_value = false, description = "Whether the editor hover is visible"}
EDITOR_CONTEXT_HOVER_FOCUSED := platform.Raw_Context_Key{key = "editorHoverFocused", default_value = false, description = "Whether the editor hover is focused"}
EDITOR_CONTEXT_STICKY_SCROLL_FOCUSED := platform.Raw_Context_Key{key = "stickyScrollFocused", default_value = false, description = "Whether the sticky scroll is focused"}
EDITOR_CONTEXT_STICKY_SCROLL_VISIBLE := platform.Raw_Context_Key{key = "stickyScrollVisible", default_value = false, description = "Whether the sticky scroll is visible"}
EDITOR_CONTEXT_STANDALONE_COLOR_PICKER_VISIBLE := platform.Raw_Context_Key{key = "standaloneColorPickerVisible", default_value = false, description = "Whether the standalone color picker is visible"}
EDITOR_CONTEXT_STANDALONE_COLOR_PICKER_FOCUSED := platform.Raw_Context_Key{key = "standaloneColorPickerFocused", default_value = false, description = "Whether the standalone color picker is focused"}
EDITOR_CONTEXT_IS_COMPOSING := platform.Raw_Context_Key{key = "isComposing", default_value = false, description = "Whether the editor is in the composition mode"}
EDITOR_CONTEXT_IN_COMPOSITE_EDITOR := platform.Raw_Context_Key{key = "inCompositeEditor", description = "Whether the editor is part of a larger editor (e.g. notebooks)"}
EDITOR_CONTEXT_LANGUAGE_ID := platform.Raw_Context_Key{key = "editorLangId", default_value = "", description = "The language identifier of the editor"}
EDITOR_CONTEXT_HAS_COMPLETION_ITEM_PROVIDER := platform.Raw_Context_Key{key = "editorHasCompletionItemProvider", default_value = false, description = "Whether the editor has a completion item provider"}
EDITOR_CONTEXT_HAS_CODE_ACTIONS_PROVIDER := platform.Raw_Context_Key{key = "editorHasCodeActionsProvider", default_value = false, description = "Whether the editor has a code actions provider"}
EDITOR_CONTEXT_HAS_CODE_LENS_PROVIDER := platform.Raw_Context_Key{key = "editorHasCodeLensProvider", default_value = false, description = "Whether the editor has a code lens provider"}
EDITOR_CONTEXT_HAS_DEFINITION_PROVIDER := platform.Raw_Context_Key{key = "editorHasDefinitionProvider", default_value = false, description = "Whether the editor has a definition provider"}
EDITOR_CONTEXT_HAS_DECLARATION_PROVIDER := platform.Raw_Context_Key{key = "editorHasDeclarationProvider", default_value = false, description = "Whether the editor has a declaration provider"}
EDITOR_CONTEXT_HAS_IMPLEMENTATION_PROVIDER := platform.Raw_Context_Key{key = "editorHasImplementationProvider", default_value = false, description = "Whether the editor has an implementation provider"}
EDITOR_CONTEXT_HAS_TYPE_DEFINITION_PROVIDER := platform.Raw_Context_Key{key = "editorHasTypeDefinitionProvider", default_value = false, description = "Whether the editor has a type definition provider"}
EDITOR_CONTEXT_HAS_HOVER_PROVIDER := platform.Raw_Context_Key{key = "editorHasHoverProvider", default_value = false, description = "Whether the editor has a hover provider"}
EDITOR_CONTEXT_HAS_DOCUMENT_HIGHLIGHT_PROVIDER := platform.Raw_Context_Key{key = "editorHasDocumentHighlightProvider", default_value = false, description = "Whether the editor has a document highlight provider"}
EDITOR_CONTEXT_HAS_DOCUMENT_SYMBOL_PROVIDER := platform.Raw_Context_Key{key = "editorHasDocumentSymbolProvider", default_value = false, description = "Whether the editor has a document symbol provider"}
EDITOR_CONTEXT_HAS_REFERENCE_PROVIDER := platform.Raw_Context_Key{key = "editorHasReferenceProvider", default_value = false, description = "Whether the editor has a reference provider"}
EDITOR_CONTEXT_HAS_RENAME_PROVIDER := platform.Raw_Context_Key{key = "editorHasRenameProvider", default_value = false, description = "Whether the editor has a rename provider"}
EDITOR_CONTEXT_HAS_SIGNATURE_HELP_PROVIDER := platform.Raw_Context_Key{key = "editorHasSignatureHelpProvider", default_value = false, description = "Whether the editor has a signature help provider"}
EDITOR_CONTEXT_HAS_INLAY_HINTS_PROVIDER := platform.Raw_Context_Key{key = "editorHasInlayHintsProvider", default_value = false, description = "Whether the editor has an inline hints provider"}
EDITOR_CONTEXT_HAS_DOCUMENT_FORMATTING_PROVIDER := platform.Raw_Context_Key{key = "editorHasDocumentFormattingProvider", default_value = false, description = "Whether the editor has a document formatting provider"}
EDITOR_CONTEXT_HAS_DOCUMENT_SELECTION_FORMATTING_PROVIDER := platform.Raw_Context_Key{key = "editorHasDocumentSelectionFormattingProvider", default_value = false, description = "Whether the editor has a document selection formatting provider"}
EDITOR_CONTEXT_HAS_MULTIPLE_DOCUMENT_FORMATTING_PROVIDER := platform.Raw_Context_Key{key = "editorHasMultipleDocumentFormattingProvider", default_value = false, description = "Whether the editor has multiple document formatting providers"}
EDITOR_CONTEXT_HAS_MULTIPLE_DOCUMENT_SELECTION_FORMATTING_PROVIDER := platform.Raw_Context_Key{key = "editorHasMultipleDocumentSelectionFormattingProvider", default_value = false, description = "Whether the editor has multiple document selection formatting providers"}
EDITOR_CONTEXT_SELECTION_HAS_DIAGNOSTICS := platform.Raw_Context_Key{key = "editorSelectionHasDiagnostics", default_value = false, description = "Whether any diagnostic is present in the current editor selection"}

editor_context_writable :: proc() -> ^platform.Context_Key_Expression {return platform.raw_context_key_to_negated(EDITOR_CONTEXT_READ_ONLY)}
editor_context_has_only_empty_selection :: proc() -> ^platform.Context_Key_Expression {return platform.raw_context_key_to_negated(EDITOR_CONTEXT_HAS_NON_EMPTY_SELECTION)}
editor_context_has_single_selection :: proc() -> ^platform.Context_Key_Expression {return platform.raw_context_key_to_negated(EDITOR_CONTEXT_HAS_MULTIPLE_SELECTIONS)}
editor_context_tab_does_not_move_focus :: proc() -> ^platform.Context_Key_Expression {return platform.raw_context_key_to_negated(EDITOR_CONTEXT_TAB_MOVES_FOCUS)}
editor_context_not_in_composite_editor :: proc() -> ^platform.Context_Key_Expression {return platform.raw_context_key_to_negated(EDITOR_CONTEXT_IN_COMPOSITE_EDITOR)}

// Call once at startup.
register_editor_context_keys :: proc() {
	platform.register_raw_context_keys(
		&EDITOR_CONTEXT_SIMPLE_INPUT,
		&EDITOR_CONTEXT_TEXT_FOCUS,
		&EDITOR_CONTEXT_FOCUS,
		&EDITOR_CONTEXT_TEXT_INPUT_FOCUS,
		&EDITOR_CONTEXT_READ_ONLY,
		&EDITOR_CONTEXT_IN_DIFF_EDITOR,
		&EDITOR_CONTEXT_IS_EMBEDDED_DIFF_EDITOR,
		&EDITOR_CONTEXT_IN_MULTI_DIFF_EDITOR,
		&EDITOR_CONTEXT_MULTI_DIFF_EDITOR_ALL_COLLAPSED,
		&EDITOR_CONTEXT_MULTI_DIFF_EDITOR_ITEM_ALL_UNCHANGED_REGIONS_SHOWN,
		&EDITOR_CONTEXT_MULTI_DIFF_EDITOR_RENDER_SIDE_BY_SIDE,
		&EDITOR_CONTEXT_HAS_CHANGES,
		&EDITOR_CONTEXT_COMPARING_MOVED_CODE,
		&EDITOR_CONTEXT_ACCESSIBLE_DIFF_VIEWER_VISIBLE,
		&EDITOR_CONTEXT_DIFF_EDITOR_RENDER_SIDE_BY_SIDE_INLINE_BREAKPOINT_REACHED,
		&EDITOR_CONTEXT_DIFF_EDITOR_INLINE_MODE,
		&EDITOR_CONTEXT_DIFF_EDITOR_SHOW_WHITESPACE_DIFFERENCES,
		&EDITOR_CONTEXT_DIFF_EDITOR_TEMPORARY_INLINE_MODE,
		&EDITOR_CONTEXT_DIFF_EDITOR_AUTOMATIC_RENDER_SIDE_BY_SIDE,
		&EDITOR_CONTEXT_DIFF_EDITOR_ORIGINAL_WRITABLE,
		&EDITOR_CONTEXT_DIFF_EDITOR_MODIFIED_WRITABLE,
		&EDITOR_CONTEXT_DIFF_EDITOR_ORIGINAL_URI,
		&EDITOR_CONTEXT_DIFF_EDITOR_MODIFIED_URI,
		&EDITOR_CONTEXT_COLUMN_SELECTION,
		&EDITOR_CONTEXT_HAS_NON_EMPTY_SELECTION,
		&EDITOR_CONTEXT_HAS_MULTIPLE_SELECTIONS,
		&EDITOR_CONTEXT_TAB_MOVES_FOCUS,
		&EDITOR_CONTEXT_IS_IN_EMBEDDED_EDITOR,
		&EDITOR_CONTEXT_CAN_UNDO,
		&EDITOR_CONTEXT_CAN_REDO,
		&EDITOR_CONTEXT_HOVER_VISIBLE,
		&EDITOR_CONTEXT_HOVER_FOCUSED,
		&EDITOR_CONTEXT_STICKY_SCROLL_FOCUSED,
		&EDITOR_CONTEXT_STICKY_SCROLL_VISIBLE,
		&EDITOR_CONTEXT_STANDALONE_COLOR_PICKER_VISIBLE,
		&EDITOR_CONTEXT_STANDALONE_COLOR_PICKER_FOCUSED,
		&EDITOR_CONTEXT_IS_COMPOSING,
		&EDITOR_CONTEXT_IN_COMPOSITE_EDITOR,
		&EDITOR_CONTEXT_LANGUAGE_ID,
		&EDITOR_CONTEXT_HAS_COMPLETION_ITEM_PROVIDER,
		&EDITOR_CONTEXT_HAS_CODE_ACTIONS_PROVIDER,
		&EDITOR_CONTEXT_HAS_CODE_LENS_PROVIDER,
		&EDITOR_CONTEXT_HAS_DEFINITION_PROVIDER,
		&EDITOR_CONTEXT_HAS_DECLARATION_PROVIDER,
		&EDITOR_CONTEXT_HAS_IMPLEMENTATION_PROVIDER,
		&EDITOR_CONTEXT_HAS_TYPE_DEFINITION_PROVIDER,
		&EDITOR_CONTEXT_HAS_HOVER_PROVIDER,
		&EDITOR_CONTEXT_HAS_DOCUMENT_HIGHLIGHT_PROVIDER,
		&EDITOR_CONTEXT_HAS_DOCUMENT_SYMBOL_PROVIDER,
		&EDITOR_CONTEXT_HAS_REFERENCE_PROVIDER,
		&EDITOR_CONTEXT_HAS_RENAME_PROVIDER,
		&EDITOR_CONTEXT_HAS_SIGNATURE_HELP_PROVIDER,
		&EDITOR_CONTEXT_HAS_INLAY_HINTS_PROVIDER,
		&EDITOR_CONTEXT_HAS_DOCUMENT_FORMATTING_PROVIDER,
		&EDITOR_CONTEXT_HAS_DOCUMENT_SELECTION_FORMATTING_PROVIDER,
		&EDITOR_CONTEXT_HAS_MULTIPLE_DOCUMENT_FORMATTING_PROVIDER,
		&EDITOR_CONTEXT_HAS_MULTIPLE_DOCUMENT_SELECTION_FORMATTING_PROVIDER,
		&EDITOR_CONTEXT_SELECTION_HAS_DIAGNOSTICS,
	)
}
