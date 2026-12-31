// Ported from vscode/src/vs/editor/contrib/toggleTabFocusMode/browser/toggleTabFocusMode.ts (MIT)
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import "hc:platform"

TOGGLE_TAB_FOCUS_MODE_ACTION_ID :: "editor.action.toggleTabFocusMode"

@(private = "file")
metadata := platform.Command_Metadata{
	description = "Determines whether the tab key moves focus around the workbench or inserts the tab character in the current editor. This is also called tab trapping, tab navigation, or tab focus mode.",
}

register_toggle_tab_focus_mode :: proc() {
	_ = platform.register_action2({
		command    = {id = TOGGLE_TAB_FOCUS_MODE_ACTION_ID, title = {value = "Toggle Tab Key Moves Focus"}, metadata = &metadata},
		keybinding = {{
			primary = editing_key({.Ctrl_Cmd}, .Key_M),
			mac     = platform.Platform_Keys{primary = editing_key({.Win_Ctrl, .Shift}, .Key_M)},
			weight  = EDITING_WEIGHT,
		}},
		f1         = true,
		run        = proc(_: rawptr, _: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			mode := !eb.tab_focus_get_mode()
			eb.tab_focus_set_mode(mode)
			if mode do ui.aria_alert("Pressing Tab will now move focus to the next focusable element")
			else do ui.aria_alert("Pressing Tab will now insert the tab character")
			return nil
		},
	})
}
