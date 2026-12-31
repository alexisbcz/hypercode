// Ported from vscode/src/vs/base/browser/ui/aria/aria.ts (MIT)
// Upstream inserts the text into hidden live regions. Here dom.announce passes it to the screen reader bridge (dom.set_announcer).
package base_ui

import "hc:dom"

@(private = "file")
MAX_MESSAGE_LENGTH :: 20000

@(private = "file")
aria_document: ^dom.Document

// Messages go to the window of `parent`. Pass nil before that document is destroyed.
set_aria_container :: proc(parent: ^dom.Element) {aria_document = nil if parent == nil else parent.doc}

@(private = "file")
insert_message :: proc(msg: string, assertive: bool) {
	if aria_document == nil do return
	end := len(msg)
	if end > MAX_MESSAGE_LENGTH {
		end = MAX_MESSAGE_LENGTH
		for end > 0 && msg[end] & 0xC0 == 0x80 do end -= 1 // whole characters only
	}
	dom.announce(aria_document, msg[:end], assertive)
}

// alert(msg): read at once.
aria_alert :: proc(msg: string) {insert_message(msg, true)}
// status(msg): read when the user is idle.
aria_status :: proc(msg: string) {insert_message(msg, false)}

// AriaRole is a plain string.
Aria_Role :: string
