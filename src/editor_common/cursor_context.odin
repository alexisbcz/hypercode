// Ported from vscode/src/vs/editor/common/cursor/cursorContext.ts (MIT)
package editor_common

Cursor_Context :: struct {
	model:                 ^Text_Model,
	view_model:            Cursor_Simple_Model,
	coordinates_converter: Coordinates_Converter,
	cursor_config:         ^Cursor_Configuration, // borrowed
}
