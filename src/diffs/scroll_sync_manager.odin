// Ported from pierre/packages/diffs/src/managers/ScrollSyncManager.ts (Apache-2.0)
package diffs

import "hc:base"
import "hc:dom"

@(private = "file")
Scrolling_Side :: enum u8 {None, Deletions, Additions}

// Keeps the two columns of a split view at the same horizontal position. The zero value is ready; the struct must not move
// between setup and clean_up.
Scroll_Sync_Manager :: struct {
	deletions, additions: ^dom.Element, // borrowed
	deletions_listener:   base.Disposable,
	additions_listener:   base.Disposable,
	scrolling:            Scrolling_Side, // the column the user scrolls; the other one's events are echoes
	timer:                base.Timer,
}

scroll_sync_manager_clean_up :: proc(m: ^Scroll_Sync_Manager) {
	base.dispose(&m.deletions_listener)
	base.dispose(&m.additions_listener)
	base.clear_timeout(m.timer)
	m^ = {}
}

// Without both columns the manager is cleaned up. Missing columns are looked up in `pre`.
scroll_sync_manager_setup :: proc(m: ^Scroll_Sync_Manager, pre: ^dom.Element, code_deletions: ^dom.Element = nil, code_additions: ^dom.Element = nil) {
	deletions, additions := code_deletions, code_additions
	if deletions == nil || additions == nil {
		for el := dom.first_element(pre); el != nil; el = dom.next_element(el) {
			if dom.has_attribute(el, "data-deletions") do deletions = el
			else if dom.has_attribute(el, "data-additions") do additions = el
		}
	}
	if deletions == nil || additions == nil {
		scroll_sync_manager_clean_up(m)
		return
	}
	if m.deletions != deletions {
		base.dispose(&m.deletions_listener)
		m.deletions = deletions
		m.deletions_listener = dom.add_listener(deletions, .Scroll, m, handle_deletions_scroll, {passive = true})
	}
	if m.additions != additions {
		base.dispose(&m.additions_listener)
		m.additions = additions
		m.additions_listener = dom.add_listener(additions, .Scroll, m, handle_additions_scroll, {passive = true})
	}
}

@(private = "file")
hold :: proc(m: ^Scroll_Sync_Manager, side: Scrolling_Side) {
	m.scrolling = side
	base.clear_timeout(m.timer)
	m.timer = base.set_timeout(300, m, proc(data: rawptr) {
		m := (^Scroll_Sync_Manager)(data)
		m.scrolling = .None
		m.timer = 0
	})
}

@(private = "file")
handle_deletions_scroll :: proc(data: rawptr, e: ^dom.Event) {
	m := (^Scroll_Sync_Manager)(data)
	if m.scrolling == .Additions do return
	hold(m, .Deletions)
	dom.set_scroll_left(m.additions, dom.scroll_left(m.deletions))
}

@(private = "file")
handle_additions_scroll :: proc(data: rawptr, e: ^dom.Event) {
	m := (^Scroll_Sync_Manager)(data)
	if m.scrolling == .Deletions do return
	hold(m, .Additions)
	dom.set_scroll_left(m.deletions, dom.scroll_left(m.additions))
}
