// Ported from vscode/src/vs/editor/common/config/editorZoom.ts (MIT)
package editor_common

import "hc:base"

editor_zoom_on_did_change_zoom_level: base.Emitter(f64)

@(private = "file")
zoom_level: f64

editor_zoom_get_zoom_level :: proc() -> f64 {return zoom_level}

editor_zoom_set_zoom_level :: proc(level: f64) {
	next := clamp(level, -5, 20)
	if next == zoom_level do return
	zoom_level = next
	base.fire(&editor_zoom_on_did_change_zoom_level, next)
}
