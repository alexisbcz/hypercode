// Ported from vscode/src/vs/editor/browser/config/tabFocus.ts (MIT)
package editor_browser

import "hc:base"

// Whether Tab moves the focus instead of inserting text. One mode for all editors.
tab_focus_on_did_change: base.Emitter(bool)

@(private = "file")
tab_focus: bool

tab_focus_get_mode :: proc() -> bool {return tab_focus}

tab_focus_set_mode :: proc(tab_focus_mode: bool) {
	tab_focus = tab_focus_mode
	base.fire(&tab_focus_on_did_change, tab_focus_mode)
}
