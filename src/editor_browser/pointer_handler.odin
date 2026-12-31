// Ported from vscode/src/vs/editor/browser/controller/pointerHandler.ts (MIT)
//
// Only the branch for a mouse: a Mac has no touch screen or pen in the window, trackpad gestures arrive as wheel events.
package editor_browser

import ec "hc:editor_common"

Pointer_Handler :: struct {
	handler: ^Mouse_Handler,
}

// Owned by the caller, who destroys it before the view context and the nodes of `helper`.
pointer_handler_create :: proc(ctx: ^ec.View_Context, view_controller: ^View_Controller, helper: Pointer_Handler_Helper) -> ^Pointer_Handler {
	p := new(Pointer_Handler)
	p.handler = mouse_handler_create(ctx, view_controller, helper)
	return p
}

pointer_handler_destroy :: proc(p: ^Pointer_Handler) {
	if p == nil do return
	mouse_handler_destroy(p.handler)
	free(p)
}

// nil: outside of the editor.
pointer_handler_get_target_at_client_point :: proc(p: ^Pointer_Handler, client_x, client_y: f64) -> Maybe(Mouse_Target) {
	return mouse_handler_get_target_at_client_point(p.handler, client_x, client_y)
}
