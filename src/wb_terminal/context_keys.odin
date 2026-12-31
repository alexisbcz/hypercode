// Written for Hypercode; names follow vscode/src/vs/workbench/contrib/terminal/common/terminalContextKey.ts (MIT)
package wb_terminal

import "hc:base"
import "hc:platform"
import "hc:terminal"
import wb "hc:workbench"

@(private = "file")
Id :: enum u8 {
	Is_Open,
	Count,
	Group_Count,
	Tabs_Narrow,
	Fixed_Width,
	Process_Supported,
	Focus,
	Focus_In_Any,
	Editor_Focus,
	Tabs_Focus,
	Has_Been_Created,
	Editor_Active,
	Tabs_Mouse,
	Alt_Buffer,
	View_Showing,
	Text_Selected,
	Text_Selected_In_Focused,
	Find_Visible,
	Find_Input_Focused,
	Find_Focused,
	Singular_Selection,
	Split_Terminal,
	Split_Pane_Active,
	Shell_Type,
	Run_Command_Picker,
	Integration_Enabled,
	Task_Active,
	Tabs_Hidden,
	Show_Actions,
	Task_Running,
}

@(private = "file")
KEYS := [Id]platform.Raw_Context_Key {
	.Is_Open = {key = "terminalIsOpen", default_value = false, description = "Whether the terminal view is showing"},
	.Count = {key = "terminalCount", default_value = 0.0, description = "The current number of terminals"},
	.Group_Count = {key = "terminalGroupCount", default_value = 0.0, description = "The current number of terminal groups"},
	.Tabs_Narrow = {key = "isTerminalTabsNarrow", default_value = false, description = "Whether the terminal tabs view is narrow"},
	.Fixed_Width = {key = "terminalHasFixedWidth", default_value = false, description = "Whether the terminal has a fixed width"},
	.Process_Supported = {key = "terminalProcessSupported", default_value = true, description = "Whether terminal processes can be launched in the current workspace"},
	.Focus = {key = "terminalFocus", default_value = false, description = "Whether the terminal is focused"},
	.Focus_In_Any = {key = "terminalFocusInAny", default_value = false, description = "Whether any terminal is focused, including its other parts"},
	.Editor_Focus = {key = "terminalEditorFocus", default_value = false, description = "Whether a terminal in the editor area is focused"},
	.Tabs_Focus = {key = "terminalTabsFocus", default_value = false, description = "Whether the terminal tabs widget is focused"},
	.Has_Been_Created = {key = "terminalHasBeenCreated", default_value = false, description = "Whether a terminal has been created"},
	.Editor_Active = {key = "terminalEditorActive", default_value = false, description = "Whether the active editor is a terminal"},
	.Tabs_Mouse = {key = "terminalTabsMouse", default_value = false, description = "Whether the mouse is within the terminal tabs list"},
	.Alt_Buffer = {key = "terminalAltBufferActive", default_value = false, description = "Whether the terminal's alt buffer is active"},
	.View_Showing = {key = "terminalViewShowing", default_value = false, description = "Whether the terminal view is showing"},
	.Text_Selected = {key = "terminalTextSelected", default_value = false, description = "Whether text is selected in the active terminal"},
	.Text_Selected_In_Focused = {key = "terminalTextSelectedInFocused", default_value = false, description = "Whether text is selected in a focused terminal"},
	.Find_Visible = {key = "terminalFindVisible", default_value = false, description = "Whether the find widget of the terminal is visible"},
	.Find_Input_Focused = {key = "terminalFindInputFocused", default_value = false, description = "Whether the find input of the terminal is focused"},
	.Find_Focused = {key = "terminalFindFocused", default_value = false, description = "Whether the find widget of the terminal is focused"},
	.Singular_Selection = {key = "terminalTabsSingularSelection", default_value = false, description = "Whether one terminal is selected in the terminal tabs list"},
	.Split_Terminal = {key = "terminalSplitTerminal", default_value = false, description = "Whether the focused tab's terminal is a split terminal"},
	.Split_Pane_Active = {key = "terminalSplitPaneActive", default_value = false, description = "Whether the active terminal is a split pane"},
	.Shell_Type = {key = "terminalShellType", default_value = "", description = "The shell type of the active terminal"},
	.Run_Command_Picker = {key = "inTerminalRunCommandPicker", default_value = false, description = "Whether the terminal run command picker is open"},
	.Integration_Enabled = {key = "terminalShellIntegrationEnabled", default_value = false, description = "Whether shell integration is enabled in the active terminal"},
	.Task_Active = {key = "taskTerminalActive", default_value = false, description = "Whether the active terminal is a task terminal"},
	.Tabs_Hidden = {key = "terminalTabsHidden", default_value = false, description = "Whether the terminal view shows without its tabs"},
	.Show_Actions = {key = "terminalShowActions", default_value = false, description = "Whether split and kill are in the title of the terminal view"},
	.Task_Running = {key = "taskRunning", default_value = false, description = "Whether a task is running"},
}

@(private)
register_context_keys :: proc() {
	for &k in KEYS do platform.register_raw_context_keys(&k)
}

@(private = "file")
put :: proc(t: ^Terminals, id: Id, value: base.Js_Value) {
	s := t.w.services.context_keys
	platform.context_key_set(platform.raw_context_key_bind_to(KEYS[id], s), value)
}

// Keys of the tab of the panel that has the focus or a menu.
@(private)
context_keys_tabs :: proc(t: ^Terminals, focused, mouse: bool, selected: int, split: bool) {
	put(t, .Tabs_Focus, focused)
	put(t, .Tabs_Mouse, mouse)
	put(t, .Singular_Selection, selected == 1)
	put(t, .Split_Terminal, split)
}

@(private)
context_keys_layout :: proc(t: ^Terminals, narrow, hidden, actions: bool) {
	put(t, .Tabs_Narrow, narrow)
	put(t, .Tabs_Hidden, hidden)
	put(t, .Show_Actions, actions)
}

@(private)
context_keys_picker :: proc(t: ^Terminals, open: bool) {put(t, .Run_Command_Picker, open)}

@(private)
context_keys_task :: proc(t: ^Terminals, running: bool) {put(t, .Task_Running, running)}

@(private)
context_keys_alt_buffer :: proc(t: ^Terminals) {
	put(t, .Alt_Buffer, t.active != nil && t.active.session != nil && terminal.grid_is_alternate(t.active.session))
}

@(private)
context_keys_update :: proc(t: ^Terminals) {
	if t.closing do return
	focused, in_any, selected_in_focused: bool
	find_open, find_input, find_focused: bool
	focused_instance: ^Instance
	for i in t.instances {
		has_find_focus := find_has_focus(i)
		if i.view.focused do focused_instance = i
		focused ||= i.view.focused
		find_input ||= find_input_has_focus(i)
		find_focused ||= has_find_focus
		in_any ||= i.view.focused || has_find_focus
	}
	i := focused_instance if focused_instance != nil else t.active
	if i != nil do find_open = i.view.find.visible
	selected := i != nil && i.session != nil && terminal.session_has_selection(i.session)
	selected_in_focused = selected && focused

	put(t, .Count, f64(len(t.instances)))
	put(t, .Group_Count, f64(len(t.groups)))
	put(t, .Is_Open, len(t.instances) > 0)
	put(t, .Focus, focused)
	put(t, .Focus_In_Any, in_any)
	put(t, .Editor_Focus, focused_instance != nil && focused_instance.editor != nil)
	if len(t.instances) > 0 do put(t, .Has_Been_Created, true)
	put(t, .Editor_Active, terminal_editor_active(t) != nil)
	context_keys_alt_buffer(t)
	put(t, .View_Showing, t.w.views != nil && wb.views_is_view_visible(t.w, VIEW_ID))
	put(t, .Text_Selected, selected)
	put(t, .Text_Selected_In_Focused, selected_in_focused)
	put(t, .Find_Visible, find_open)
	put(t, .Find_Input_Focused, find_input)
	put(t, .Find_Focused, find_focused)
	put(t, .Split_Pane_Active, i != nil && i.group != nil && len(i.group.instances) > 1)
	shell := ""
	if i != nil && i.session != nil do switch i.session.shell_type {
	case .Bash: shell = "bash"
	case .Zsh: shell = "zsh"
	case .Fish: shell = "fish"
	case .Pwsh: shell = "pwsh"
	case .Unknown, .Other:
	}
	put(t, .Shell_Type, shell)
	put(t, .Fixed_Width, i != nil && i.fixed_cols > 0)
	put(t, .Integration_Enabled, i != nil && i.session != nil && len(terminal.commands_list(i.session)) > 0)
	put(t, .Task_Active, i != nil && i.launch.kind == .Task)
}
