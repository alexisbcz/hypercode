// Ported from pierrecomputer/pierre/packages/trees/src/render/slotHost.ts (Apache-2.0)
// Content of the application that is shown inside of the tree: children of the host element, shown by <slot> elements.
package trees

import "hc:base"
import "hc:dom"

@(private)
HEADER_SLOT_NAME :: "header"
@(private)
CONTEXT_MENU_SLOT_NAME :: "context-menu"

@(private)
Managed_Slot :: enum u8 {
	Header,
	Context_Menu,
}

@(private)
Slot_Host :: struct {
	host:    ^dom.Element,
	content: [Managed_Slot]^dom.Element, // owned
}

// Destroys the previous content and takes over `content`, which may be nil.
@(private)
slot_host_set_content :: proc(s: ^Slot_Host, slot: Managed_Slot, content: ^dom.Element) {
	NAMES := [Managed_Slot]string{.Header = HEADER_SLOT_NAME, .Context_Menu = CONTEXT_MENU_SLOT_NAME}
	previous := s.content[slot]
	if previous != content {
		s.content[slot] = nil
		if previous != nil do dom.destroy(previous)
	}
	s.content[slot] = content
	if content == nil do return
	dom.set_attribute(content, "slot", NAMES[slot])
	dom.set_attribute(content, "data-file-tree-managed-slot", NAMES[slot])
	if content.parent != s.host do dom.append_child(s.host, content)
}

@(private)
slot_host_set_html :: proc(s: ^Slot_Host, slot: Managed_Slot, html: string) {
	trimmed := base.text_trim(html)
	if trimmed == "" {
		slot_host_set_content(s, slot, nil)
		return
	}
	content := dom.create_element(s.host.doc, "div")
	dom.set_inner_html(content, trimmed)
	slot_host_set_content(s, slot, content)
}

@(private)
slot_host_clear :: proc(s: ^Slot_Host) {
	for slot in Managed_Slot do slot_host_set_content(s, slot, nil)
}
