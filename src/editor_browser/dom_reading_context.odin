// Ported from vscode/src/vs/editor/browser/viewParts/viewLines/domReadingContext.ts (MIT)
package editor_browser

import "hc:dom"

// Remembers the position of `dom_node` while several texts in it are measured, and whether measuring ran a layout.
Dom_Reading_Context :: struct {
	did_dom_layout:         bool,
	dom_node:               ^dom.Element, // borrowed
	client_rect_delta_left: f64, // see dom_reading_context_client_rect
	client_rect_scale:      f64,
	client_rect_read:       bool,
}

dom_reading_context_create :: proc(dom_node: ^dom.Element) -> Dom_Reading_Context {
	return {dom_node = dom_node, client_rect_scale = 1}
}

// The left edge of the node and its zoom.
dom_reading_context_client_rect :: proc(c: ^Dom_Reading_Context) -> (delta_left, scale: f64) {
	if !c.client_rect_read {
		c.client_rect_read = true
		rect := dom.get_bounding_client_rect(c.dom_node)
		c.did_dom_layout = true
		c.client_rect_delta_left = rect.x
		offset_width := dom.offset_width(c.dom_node)
		c.client_rect_scale = rect.w / offset_width if offset_width > 0 else 1
	}
	return c.client_rect_delta_left, c.client_rect_scale
}

dom_reading_context_mark_did_dom_layout :: proc(c: ^Dom_Reading_Context) {
	if c != nil do c.did_dom_layout = true
}
