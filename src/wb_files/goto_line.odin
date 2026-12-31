// Ported from vscode/src/vs/workbench/contrib/codeEditor/browser/quickaccess/gotoLineQuickAccess.ts (MIT)
// Quick open with ":": Go to Line/Column in the active editor.
package wb_files

import "hc:base"
import eb "hc:editor_browser"
import contrib "hc:editor_contrib"
import "hc:platform"
import pui "hc:platform_ui"
import wb "hc:workbench"

@(private = "file")
goto_line_help := [?]pui.Quick_Access_Help{{description = "Go to Line/Column", command_id = "workbench.action.gotoLine"}}

@(private)
register_goto_line :: proc() {
	wb.register_disposable(pui.quick_access_register_provider({
		prefix = contrib.GO_TO_LINE_PREFIX, placeholder = "Type the line number and optional column to go to (e.g. :42:5 for line 42, column 5). Type :: to go to a character offset (e.g. ::1024 for character 1024 from the start of the file).",
		help_entries = goto_line_help[:], context_key = "inLineNumberPicker",
		create = proc(services: ^platform.Services) -> pui.Quick_Access_Provider {
			w := wb.workbench_of(services)
			p := new(contrib.Goto_Line_Quick_Access, heap())
			p.services, p.data = services, w
			p.get_active_text_editor_control = proc(p: ^contrib.Editor_Navigation_Quick_Access) -> ^eb.Code_Editor {
				w := (^wb.Workbench)(p.data)
				return w.editors.active_code_editor(w.editors.data) if w.editors.active_code_editor != nil else nil
			}
			p.on_did_active_editor_change = &w.editors.on_did_active_editor_change
			p.goto_location = goto_location
			p.dispose = proc(p: ^contrib.Editor_Navigation_Quick_Access) {free((^contrib.Goto_Line_Quick_Access)(p), heap())}
			contrib.goto_line_quick_access_init(p)
			return contrib.editor_navigation_quick_access_provider(p)
		},
	}))
	wb.register_command({
		id = "workbench.action.gotoLine", title = "Go to Line/Column...", mnemonic_title = "Go to &&Line/Column...", palette = true,
		menus = {{id = platform.MENU_MENUBAR_GO_MENU, group = "4_symbol_nav", order = 7}},
		keybindings = {{keys = {primary = CMD | u32(base.Key_Code.Key_G), mac = platform.Platform_Keys{primary = CTRL | u32(base.Key_Code.Key_G)}}}},
		run = proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
			wb.quick_access_open(w, contrib.GO_TO_LINE_PREFIX)
			return nil
		},
	})
}

// With a modifier key the place opens in an editor to the side.
@(private = "file")
goto_location :: proc(p: ^contrib.Editor_Navigation_Quick_Access, ctx: ^contrib.Quick_Access_Text_Editor_Context, options: contrib.Goto_Location_Options) {
	w := (^wb.Workbench)(p.data)
	input := w.editors.active_input(w.editors.data)
	pinned := !wb.sh_bool(w, "workbench.editor.enablePreviewFromQuickOpen") || !wb.sh_bool(w, "workbench.editor.enablePreview", true)
	if input == nil || !(options.key_mods.alt || pinned && options.key_mods.ctrl_cmd || options.force_side_by_side) {
		contrib.editor_navigation_quick_access_goto_location(ctx, options)
		return
	}
	contrib.quick_access_context_restore_view_state(ctx) // the editor here stays where it was
	r := options.range
	o := platform.Text_Editor_Options{selection = platform.Text_Editor_Selection{r.start_line_number, r.start_column, r.end_line_number, r.end_column}}
	o.pinned, o.preserve_focus = true, options.preserve_focus
	report(w, w.editors.open_input(w.editors.data, input, o, .Side_Group))
}
