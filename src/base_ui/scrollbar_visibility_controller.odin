// Ported from vscode/src/vs/base/browser/ui/scrollbar/scrollbarVisibilityController.ts (MIT)
package base_ui

import "hc:base"
import "hc:dom"

// Must not move after init. The class names are borrowed: use constants.
Scrollbar_Visibility_Controller :: struct {
	visibility:             base.Scrollbar_Visibility,
	visible_class_name:     string,
	invisible_class_name:   string,
	fade_class_name:        string, // invisible_class_name + " fade"
	dom_node:               ^dom.Element,
	raw_should_be_visible:  bool,
	should_be_visible:      bool,
	is_needed:              bool,
	is_visible:             bool,
	reveal_timer:           base.Timeout_Timer,
}

scrollbar_visibility_controller_init :: proc(
	c: ^Scrollbar_Visibility_Controller,
	visibility: base.Scrollbar_Visibility,
	visible_class_name, invisible_class_name, fade_class_name: string,
) {
	c^ = {
		visibility           = visibility,
		visible_class_name   = visible_class_name,
		invisible_class_name = invisible_class_name,
		fade_class_name      = fade_class_name,
	}
}

scrollbar_visibility_controller_destroy :: proc(c: ^Scrollbar_Visibility_Controller) {base.timeout_timer_destroy(&c.reveal_timer)}

scrollbar_visibility_controller_set_visibility :: proc(c: ^Scrollbar_Visibility_Controller, visibility: base.Scrollbar_Visibility) {
	if c.visibility == visibility do return
	c.visibility = visibility
	update_should_be_visible(c)
}

scrollbar_visibility_controller_set_should_be_visible :: proc(c: ^Scrollbar_Visibility_Controller, raw_should_be_visible: bool) {
	c.raw_should_be_visible = raw_should_be_visible
	update_should_be_visible(c)
}

@(private = "file")
update_should_be_visible :: proc(c: ^Scrollbar_Visibility_Controller) {
	should_be_visible := c.raw_should_be_visible
	switch c.visibility {
	case .Hidden: should_be_visible = false
	case .Visible: should_be_visible = true
	case .Auto:
	}
	if c.should_be_visible == should_be_visible do return
	c.should_be_visible = should_be_visible
	scrollbar_visibility_controller_ensure_visibility(c)
}

scrollbar_visibility_controller_set_is_needed :: proc(c: ^Scrollbar_Visibility_Controller, is_needed: bool) {
	if c.is_needed == is_needed do return
	c.is_needed = is_needed
	scrollbar_visibility_controller_ensure_visibility(c)
}

// The node is borrowed.
scrollbar_visibility_controller_set_dom_node :: proc(c: ^Scrollbar_Visibility_Controller, node: ^dom.Element) {
	c.dom_node = node
	dom.set_class_name(node, c.invisible_class_name)
	// Now that the flags and the node are in a consistent state, ensure the Hidden/Visible configuration
	scrollbar_visibility_controller_set_should_be_visible(c, false)
}

scrollbar_visibility_controller_ensure_visibility :: proc(c: ^Scrollbar_Visibility_Controller) {
	switch {
	case !c.is_needed: hide(c, false) // nothing to be rendered
	case c.should_be_visible: reveal(c)
	case: hide(c, true)
	}
}

@(private = "file")
reveal :: proc(c: ^Scrollbar_Visibility_Controller) {
	if c.is_visible do return
	c.is_visible = true
	// The CSS animation doesn't play otherwise
	base.timeout_timer_set_if_not_set(&c.reveal_timer, c, proc(data: rawptr) {
		self := cast(^Scrollbar_Visibility_Controller)data
		if self.dom_node != nil do dom.set_class_name(self.dom_node, self.visible_class_name)
	}, 0)
}

@(private = "file")
hide :: proc(c: ^Scrollbar_Visibility_Controller, with_fade_away: bool) {
	base.timeout_timer_cancel(&c.reveal_timer)
	if !c.is_visible do return
	c.is_visible = false
	if c.dom_node != nil do dom.set_class_name(c.dom_node, c.fade_class_name if with_fade_away else c.invisible_class_name)
}
