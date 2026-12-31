// Ported from vscode/src/vs/editor/contrib/fontZoom/browser/fontZoom.ts (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

register_font_zoom :: proc() {
	eb.register_editor_action({id = "editor.action.fontZoomIn", label = "Increase Editor Font Size"}, nil, proc(_: rawptr, _: ^platform.Services, _: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		ec.editor_zoom_set_zoom_level(ec.editor_zoom_get_zoom_level() + 1)
		return nil
	})
	eb.register_editor_action({id = "editor.action.fontZoomOut", label = "Decrease Editor Font Size"}, nil, proc(_: rawptr, _: ^platform.Services, _: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		ec.editor_zoom_set_zoom_level(ec.editor_zoom_get_zoom_level() - 1)
		return nil
	})
	eb.register_editor_action({id = "editor.action.fontZoomReset", label = "Reset Editor Font Size"}, nil, proc(_: rawptr, _: ^platform.Services, _: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		ec.editor_zoom_set_zoom_level(0)
		return nil
	})
}
