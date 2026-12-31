// Ported from vscode/src/vs/editor/common/cursorEvents.ts (MIT)
package editor_common

Cursor_Change_Reason :: enum u8 {
	Not_Set              = 0,
	Content_Flush        = 1, // model.setValue() was called
	Recover_From_Markers = 2, // an edit outside of this cursor changed the text
	Explicit             = 3, // an explicit user gesture
	Paste                = 4,
	Undo                 = 5,
	Redo                 = 6,
}

// Slices are borrowed for the duration of the call.
Cursor_Position_Changed_Event :: struct {
	position:            Position, // of the primary cursor
	secondary_positions: []Position,
	reason:              Cursor_Change_Reason,
	source:              string, // what caused the event, "" = unknown
}

Cursor_Selection_Changed_Event :: struct {
	selection:            Selection, // of the primary cursor
	secondary_selections: []Selection,
	model_version_id:     int,
	old_selections:       []Selection, // nil = none
	old_model_version_id: int,
	source:               string,
	reason:               Cursor_Change_Reason,
}
