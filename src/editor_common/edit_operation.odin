// Ported from vscode/src/vs/editor/common/core/editOperation.ts (MIT)
package editor_common

// Replaces `range` by `text`. Text "" deletes. The text is borrowed; who keeps an operation clones it.
Single_Edit_Operation :: struct {
	range:              Range,
	text:               string16,
	force_move_markers: bool, // collapsed markers move past text that is inserted at their position
}

edit_operation_insert :: proc "contextless" (position: Position, text: string16) -> Single_Edit_Operation {
	return {{position.line_number, position.column, position.line_number, position.column}, text, true}
}

edit_operation_delete :: proc "contextless" (range: Range) -> Single_Edit_Operation {
	return {range = range}
}

edit_operation_replace :: proc "contextless" (range: Range, text: string16) -> Single_Edit_Operation {
	return {range = range, text = text}
}

edit_operation_replace_move :: proc "contextless" (range: Range, text: string16) -> Single_Edit_Operation {
	return {range, text, true}
}
