// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/terminal/browser/terminalInstance.ts (attachCustomKeyEventHandler) and common/terminal.ts
// (DEFAULT_COMMANDS_TO_SKIP_SHELL) (MIT)
// Which keys the workbench takes and which go to the shell.
package wb_terminal

import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import "hc:platform"
import "hc:platform_ui"
import tui "hc:terminal_ui"
import wb "hc:workbench"

@(private)
Keys :: struct {
	skip:         map[string]struct{}, // owned names
	send_all:     bool, // sendKeybindingsToShell
	allow_chords: bool,
}

@(private)
A :: "workbench.action."
@(private)
T :: "workbench.action.terminal."

@(private = "file")
SKIP_SHELL := [?]string {
	T + "clearSelection", T + "clear", T + "copyAndClearSelection", T + "copySelection", T + "copySelectionAsHtml", T + "copyLastCommand", T + "copyLastCommandOutput",
	T + "copyLastCommandAndLastCommandOutput", T + "focusNextPane", T + "focusNext", T + "focusPreviousPane", T + "focusPrevious", T + "focus",
	T + "sizeToContentWidth", T + "kill", T + "killEditor", T + "killViewOrEditor", T + "moveToEditor", T + "moveToTerminalPanel", T + "newInActiveWorkspace", T + "new", T + "newInNewWindow",
	T + "paste", T + "pasteSelection", T + "resizePaneDown", T + "resizePaneLeft", T + "resizePaneRight", T + "resizePaneUp", T + "runActiveFile", T + "runSelectedText",
	T + "scrollDown", T + "scrollDownPage", T + "scrollToBottom", T + "scrollToNextCommand", T + "scrollToPreviousCommand", T + "scrollToTop", T + "scrollUp", T + "scrollUpPage",
	T + "sendSequence", T + "selectAll", T + "selectToNextCommand", T + "selectToNextLine", T + "selectToPreviousCommand", T + "selectToPreviousLine", T + "splitInActiveWorkspace",
	T + "split", T + "toggleTerminal", T + "focusHover", T + "sendSignal", T + "focusAtIndex1", T + "focusAtIndex2", T + "focusAtIndex3", T + "focusAtIndex4", T + "focusAtIndex5",
	T + "focusAtIndex6", T + "focusAtIndex7", T + "focusAtIndex8", T + "focusAtIndex9", T + "focusFind", T + "hideFind", T + "findNext", T + "findPrevious", T + "toggleFindRegex",
	T + "toggleFindWholeWord", T + "toggleFindCaseSensitive", T + "searchWorkspace", T + "clearPreviousSessionHistory", T + "goToRecentDirectory", T + "runRecentCommand",
	T + "openDetectedLink", T + "fontZoomIn", T + "fontZoomOut", T + "fontZoomReset", T + "focusTabs",
	A + "quickOpenTerm", A + "tasks.rerunForActiveTerminal", "editor.action.toggleTabFocusMode", "notifications.hideList", "notifications.hideToasts",
	A + "closeQuickOpen", A + "quickOpen", A + "quickOpenPreviousEditor", A + "showCommands", A + "tasks.build", A + "tasks.restartTask", A + "tasks.runTask", A + "tasks.reRunTask",
	A + "tasks.showLog", A + "tasks.showTasks", A + "tasks.terminate", A + "tasks.test", A + "toggleFullScreen", A + "focusSecondEditorGroup", A + "focusThirdEditorGroup",
	A + "focusFourthEditorGroup", A + "focusFifthEditorGroup", A + "focusSixthEditorGroup", A + "focusSeventhEditorGroup", A + "focusEighthEditorGroup", A + "focusNextPart",
	A + "focusPreviousPart", A + "nextPanelView", A + "previousPanelView", A + "nextSideBarView", A + "previousSideBarView", A + "debug.disconnect", A + "debug.start", A + "debug.stop",
	A + "debug.run", A + "debug.restart", A + "debug.continue", A + "debug.pause", A + "debug.stepInto", A + "debug.stepOut", A + "debug.stepOver", A + "nextEditor", A + "previousEditor",
	A + "nextEditorInGroup", A + "previousEditorInGroup", A + "openNextRecentlyUsedEditor", A + "openPreviousRecentlyUsedEditor", A + "openNextRecentlyUsedEditorInGroup",
	A + "openPreviousRecentlyUsedEditorInGroup", A + "quickOpenPreviousRecentlyUsedEditor", A + "quickOpenLeastRecentlyUsedEditor", A + "quickOpenPreviousRecentlyUsedEditorInGroup",
	A + "quickOpenLeastRecentlyUsedEditorInGroup", A + "focusActiveEditorGroup", A + "focusFirstEditorGroup", A + "focusLastEditorGroup", A + "firstEditorInGroup", A + "lastEditorInGroup",
	A + "navigateUp", A + "navigateDown", A + "navigateLeft", A + "navigateRight", A + "togglePanel", A + "quickOpenView", A + "toggleMaximizedPanel", A + "zoomIn", A + "zoomOut",
	A + "zoomReset", A + "newWindow", A + "closeWindow", A + "quit", A + "openSettings", A + "toggleSidebarVisibility", "notification.acceptPrimaryAction", "runCommands",
}

@(private)
keys_read :: proc(t: ^Terminals) {
	h := wb.sh_heap()
	keys_free(t)
	t.keys.skip.allocator = h
	for id in SKIP_SHELL do t.keys.skip[strings.clone(id, h)] = {}
	for id in js_strings(platform.configuration_service_get_value(t.w.services.configuration, PREFIX + "commandsToSkipShell")) {
		if strings.has_prefix(id, "-") {
			key, _ := delete_key(&t.keys.skip, id[1:])
			delete(key, h)
		} else if id not_in t.keys.skip do t.keys.skip[strings.clone(id, h)] = {}
	}
	t.keys.send_all = wb.sh_bool(t.w, PREFIX + "sendKeybindingsToShell")
	t.keys.allow_chords = wb.sh_bool(t.w, PREFIX + "allowChords", true)
}

@(private)
keys_free :: proc(t: ^Terminals) {
	for id in t.keys.skip do delete(id, wb.sh_heap())
	delete(t.keys.skip)
	t.keys.skip = {}
}

@(private)
keys_attach :: proc(i: ^Instance) {
	base.store_add(&i.listeners, dom.add_listener(tui.view_element(i.view), .Key_Down, i, proc(data: rawptr, e: ^dom.Event) {
		instance := (^Instance)(data)
		t := instance.t
		// Other widgets of the view, like the find input, have keys as everywhere
		if e.is_composing || !instance.view.focused do return
		// Tab moves the focus in this mode. The document does that when nobody takes the key.
		if eb.tab_focus_get_mode() && e.key == "Tab" && !e.ctrl_key && !e.meta_key && !e.alt_key {
			dom.stop_propagation(e)
			return
		}
		standard := base_ui.standard_keyboard_event(e)
		event := platform_ui.to_keyboard_event(&standard)
		s := t.w.services.keybindings
		take := platform.keybinding_service_in_chord_mode(s)
		if !take {
			result := platform.keybinding_service_soft_dispatch(s, event, e.target)
			switch result.kind {
			case .No_Matching_Kb:
			case .More_Chords_Needed: take = t.keys.allow_chords && e.key != "Escape"
			case .Kb_Found: take = !t.keys.send_all && result.command_id in t.keys.skip
			}
		}
		if take {
			dom.prevent_default(e)
			dom.stop_propagation(e)
			_ = platform.keybinding_service_handle_key_down(s, event, e.target)
			return
		}
		if instance.exited && instance.launch.wait_on_exit != .No && !is_modifier(e.key) && !e.meta_key {
			dom.prevent_default(e)
			dom.stop_propagation(e)
			instance_dispose(instance)
		}
	}, {capture = true}))
	// The find widget takes the focus without an event of the view
	for type in ([2]dom.Event_Type{.Focusin, .Focusout}) do base.store_add(&i.listeners, dom.add_listener(tui.view_element(i.view), type, i, proc(data: rawptr, e: ^dom.Event) {
		if i := (^Instance)(data); !i.disposed do base.queue_microtask(instance_ref(i), proc(data: rawptr) {
			defer free_ref(data)
			if instance := instance_resolve((^Instance_Ref)(data)); instance != nil do context_keys_update(instance.t)
		})
	}))
	base.store_add(&i.listeners, dom.add_listener(tui.view_element(i.view), .Wheel, i, proc(data: rawptr, e: ^dom.Event) {
		instance := (^Instance)(data)
		if !e.meta_key || e.delta_y == 0 || !wb.sh_bool(instance.t.w, PREFIX + "mouseWheelZoom") do return
		dom.prevent_default(e)
		dom.stop_propagation(e)
		font_zoom(instance.t, 1 if e.delta_y < 0 else -1)
	}, {capture = true}))
}

@(private = "file")
is_modifier :: proc(key: string) -> bool {
	switch key {
	case "Shift", "Control", "Alt", "Meta", "CapsLock", "Fn", "AltGraph": return true
	}
	return false
}

// By 1 in the user settings, 0 goes back to the default.
@(private)
font_zoom :: proc(t: ^Terminals, by: f64) {
	if by == 0 {
		wb.setting_update(t.w, PREFIX + "fontSize", nil)
		return
	}
	wb.setting_update(t.w, PREFIX + "fontSize", clamp(wb.sh_number(t.w, PREFIX + "fontSize", 12) + by, 6, 100))
}

@(private)
find_has_focus :: proc(i: ^Instance) -> bool {
	active := dom.active_element(i.t.w.doc)
	return i.view.find.visible && active != nil && dom.contains(i.view.find.wrapper, active)
}

@(private)
find_input_has_focus :: proc(i: ^Instance) -> bool {
	if !find_has_focus(i) do return false
	active := dom.active_element(i.t.w.doc)
	return active != nil && dom.atom_string(active.tag) == "input"
}
