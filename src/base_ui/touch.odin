// Ported from vscode/src/vs/base/browser/touch.ts (MIT)
// Upstream's Gesture does nothing on a device without a touch screen, and `dom` has no touch events. So these procedures behave
// like upstream on such a device: targets are accepted and no gesture event is ever fired. See docs/gaps/base_ui.md.
package base_ui

import "hc:base"
import "hc:dom"

GESTURE_TAP :: "-monaco-gesturetap"
GESTURE_CHANGE :: "-monaco-gesturechange"
GESTURE_START :: "-monaco-gesturestart"
GESTURE_END :: "-monaco-gesturesend"
GESTURE_CONTEXTMENU :: "-monaco-gesturecontextmenu"

// `user` of a custom gesture event.
Gesture_Event :: struct {
	initial_target:             ^dom.Node,
	translation_x, translation_y: f64,
	page_x, page_y:             f64,
	tap_count:                  int,
}

gesture_add_target :: proc(element: ^dom.Element) -> base.Disposable {return {}}
gesture_ignore_target :: proc(element: ^dom.Element) -> base.Disposable {return {}}
gesture_is_touch_device :: proc() -> bool {return false}
gesture_is_hover_device :: proc() -> bool {return true}
