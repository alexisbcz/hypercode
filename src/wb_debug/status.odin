// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{debugStatus,statusbarColorProvider}.ts (MIT).
// The entry in the status bar with the chosen configuration, and the colour of the status bar while a program is debugged.
package wb_debug

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:platform"
import wb "hc:workbench"

@(private)
Status :: struct {
	d:       ^Debug,
	item:    ^wb.Status_Bar_Item,
	colored: bool,
}

@(private)
status_create :: proc(d: ^Debug) {
	d.status = wb.sh_new(Status)
	d.status.d = d
	base.store_add(&d.store, base.subscribe(&d.on_did_change, d, proc(data: rawptr, c: Change) {
		if c.kinds & {.State, .Sessions, .Launches, .Focus} != {} do status_update((^Debug)(data))
	}))
	base.store_add(&d.store, base.subscribe(&d.w.services.configuration.on_did_change_configuration, d, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if wb.sh_affects(e, "debug.showInStatusBar", "debug.enableStatusBarColor") do status_update((^Debug)(data))
	}))
	status_update(d)
}

@(private)
status_destroy :: proc(d: ^Debug) {
	if d.status == nil do return
	if d.status.item != nil do wb.status_bar_remove_entry(d.status.item)
	if d.status.colored && d.w.status_bar != nil do dom.remove_class(d.w.status_bar.element, "debugging")
	free(d.status, heap())
	d.status = nil
}

@(private = "file")
status_update :: proc(d: ^Debug) {
	s := d.status
	if s == nil || d.w.status_bar == nil do return
	how := wb.sh_string(d.w, "debug.showInStatusBar", "onFirstSessionStart")
	if how == "always" || (how != "never" && d.had_session) {
		l := selected_launch(d)
		name := d.selected_name
		label := ""
		if name != "" {
			label = one_line(name, 100)
			if l != nil && l.folder != "" && len(d.w.workspace.folders) > 1 do label = fmt.tprintf("%s (%s)", label, launch_folder(l).name if launch_folder(l) != nil else "")
		}
		// Names come from a file: an icon in them is text
		label, _ = strings.replace_all(label, "$(", "$\u200b(", context.temp_allocator)
		text := fmt.tprintf("$(debug-alt-small) %s", label) if label != "" else "$(debug-alt-small)"
		entry := wb.Status_Bar_Entry{
			name = "Debug", text = text, command = "workbench.action.debug.selectandstart",
			aria_label = fmt.tprintf("Debug: %s", label) if label != "" else "Select and start debug configuration",
			tooltip = "Select and Start Debug Configuration",
		}
		if s.item == nil do s.item = wb.status_bar_add_entry(d.w, entry, "status.debug", .Left, 30)
		else do wb.status_bar_update_entry(s.item, entry)
	} else if s.item != nil {
		wb.status_bar_remove_entry(s.item)
		s.item = nil
	}

	colored := false
	if wb.sh_bool(d.w, "debug.enableStatusBarColor", true) {
		live := live_sessions(d)
		state := debug_state(d)
		all_hidden := len(live) > 0
		for x in live do if !x.hide_status do all_hidden = false
		focused := focused_session(d)
		// Running without the debugger is not debugging
		colored = (state == .Running || state == .Stopped) && !all_hidden && !(focused != nil && focused.no_debug)
	}
	if colored != s.colored {
		s.colored = colored
		dom.toggle_class(d.w.status_bar.element, "debugging", colored)
	}
}
