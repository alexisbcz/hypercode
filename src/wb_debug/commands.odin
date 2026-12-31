// Written for Hypercode; ids, titles, keys and menus follow vscode/src/vs/workbench/contrib/debug/browser/{debugCommands,debugEditorActions,
// debug.contribution,breakpointsView,callStackView,variablesView,watchExpressionsView,repl}.ts (MIT).
package wb_debug

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dap"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
A :: "workbench.action.debug."
@(private = "file")
B :: "workbench.debug.viewlet.action."

@(private)
CONTINUE :: A + "continue"
@(private)
PAUSE :: A + "pause"
@(private)
STEP_OVER :: A + "stepOver"
@(private)
STEP_INTO :: A + "stepInto"
@(private)
STEP_OUT :: A + "stepOut"
@(private)
RESTART :: A + "restart"
@(private)
STOP :: A + "stop"
@(private)
DISCONNECT :: A + "disconnect"
@(private)
RESTART_FRAME :: A + "restartFrame"
@(private)
FOCUS_SESSION :: A + "focusProcess"
@(private)
REMOVE_BREAKPOINT :: B + "removeBreakpoint"

@(private = "file")
Act :: enum u16 {
	// The program
	Continue,
	Pause,
	Step_Over,
	Step_Into,
	Step_Into_Target,
	Step_Out,
	Step_Back,
	Reverse,
	Restart,
	Stop,
	Disconnect,
	Disconnect_Suspend,
	Disconnect_Single,
	Terminate_Thread,
	Restart_Frame,
	Copy_Stack,
	Focus_Session,
	Next_Session,
	Previous_Session,
	Stack_Top,
	Stack_Bottom,
	Stack_Up,
	Stack_Down,
	Nothing,
	// Starting
	Start,
	Run,
	Start_Additional,
	Select_And_Start,
	Start_From_Config,
	Configure,
	Add_Configuration,
	Select_Console,
	Select_Session,
	Loaded_Scripts,
	Open_View,
	// Editor
	Toggle_Breakpoint,
	Toggle_Inline,
	Condition,
	Log,
	Trigger,
	Edit,
	Run_To_Cursor,
	Jump_To_Cursor,
	Selection_To_Repl,
	Selection_To_Watch,
	Show_Hover,
	Next_Breakpoint,
	Previous_Breakpoint,
	Close_Exception,
	Widget_Accept,
	Widget_Close,
	// Instructions
	Open_Disassembly,
	Toggle_Disassembly_Source,
	Go_To_Address,
	Copy_Address,
	Toggle_Instruction_Breakpoint,
	// Values
	View_Memory,
	Set_Value,
	Copy_Value,
	Copy_Path,
	Add_To_Watch,
	Break_On_Change,
	Break_On_Access,
	Break_On_Read,
	Toggle_Hex,
	Collapse_Variables,
	Add_Watch,
	Edit_Watch,
	Copy_Watch,
	Set_Watch,
	Remove_Watch,
	Remove_All_Watches,
	Copy_All_Watches,
	Collapse_Watches,
	Collapse_Stack,
	Collapse_Loaded,
	// Breakpoints
	Add_Function,
	Add_Data,
	Edit_Data,
	Toggle_Presentation,
	Toggle_Activated,
	Remove,
	Remove_All,
	Enable_All,
	Disable_All,
	Reapply,
	Edit_Condition,
	Clear_Condition,
	Edit_Function,
	Edit_Hit_Count,
	Edit_Mode,
	Toggle_Enabled,
	Enable_Or_Disable,
	Open_To_Side,
	Exceptions,
	// Console
	Focus_Repl,
	Accept_Input,
	History_Previous,
	History_Next,
	Focus_Filter,
	Copy_All,
	Repl_Copy,
	Repl_Paste,
	Clear_Repl,
	Collapse_Repl,
	Next_Console,
	Previous_Console,
	Toggle_Repl,
}

@(private = "file")
add :: proc(act: Act, id, title: string, x := Extra{}, category := "Debug") {
	x := x
	x.data = rawptr(uintptr(act))
	command(id, title, category, run, x)
}

@(private = "file")
menu :: proc(id: platform.Menu_Id, group: string, order: f64, when_: ^platform.Context_Key_Expression = nil) -> platform.Action2_Menu {
	return {id = id, group = group, order = order, when_ = when_}
}

@(private = "file")
expr :: proc(text: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_deserialize(text)}

@(private = "file")
key :: proc(code_: base.Key_Code, mods: u32 = 0) -> platform.Keybindings {return {primary = mods | code(code_)}}

@(private = "file")
WEIGHT :: int(platform.Keybinding_Weight.Workbench_Contrib)

@(private)
commands_register :: proc() {
	CTRL :: base.KEY_MOD_WIN_CTRL when base.IS_MACINTOSH else base.KEY_MOD_CTRL_CMD
	main :: platform.MENU_MENUBAR_DEBUG_MENU
	new_breakpoint :: platform.MENU_MENUBAR_NEW_BREAKPOINT_MENU
	debugging, stopped, running := has(.In_Debug_Mode), is(.State, "stopped"), is(.State, "running")
	in_editor := platform.context_key_expr_has("editorTextFocus")
	docked := all(platform.context_key_expr_equals("viewContainer", VIEWLET), platform.context_key_expr_equals("config.debug.toolBarLocation", "docked"))
	can_stop := any_of(has_not(.Focused_Session_Is_Attach), has(.Terminate_Debuggee_Supported))
	can_disconnect := any_of(has(.Focused_Session_Is_Attach), has(.Terminate_Debuggee_Supported))
	startable := is_not(.State, "initializing")

	// The buttons, floating or in the title of the side bar
	button :: proc(order: f64, when_, docked: ^platform.Context_Key_Expression) -> [2]platform.Action2_Menu {
		return {menu(platform.MENU_DEBUG_TOOL_BAR, "navigation", order, when_), menu(platform.MENU_VIEW_CONTAINER_TITLE, "navigation", order, all(docked, when_) if when_ != nil else docked)}
	}
	is_thread, is_session, is_frame := is(.Call_Stack_Item_Type, "thread"), is(.Call_Stack_Item_Type, "session"), is(.Call_Stack_Item_Type, "stackFrame")
	item_stopped := has(.Call_Stack_Item_Stopped)
	runnable := any_of(is_thread, all(is_session, has(.Call_Stack_One_Thread)))
	stack :: platform.MENU_DEBUG_CALL_STACK_CONTEXT

	b := button(10, stopped, docked)
	add(.Continue, CONTINUE, "Continue", {mnemonic = "&&Continue", keys = key(.F5), key_when = stopped, weight = WEIGHT + 10, when_ = any_of(stopped, item_stopped), icon = "debug-continue", menus = {b[0], b[1], menu(main, "3_step", 4), menu(stack, "2_debug", 10, all(runnable, item_stopped))}})
	b = button(10, is_not(.State, "stopped"), all(docked, debugging))
	add(.Pause, PAUSE, "Pause", {keys = key(.F6), key_when = running, weight = WEIGHT + 2, when_ = any_of(running, all(debugging, platform.context_key_expr_not(KEYS[.Call_Stack_Item_Stopped].key))), icon = "debug-pause", menus = {b[0], b[1], menu(stack, "2_debug", 10, all(runnable, has_not(.Call_Stack_Item_Stopped)))}})
	b = button(20, nil, all(docked, debugging))
	add(.Step_Over, STEP_OVER, "Step Over", {mnemonic = "Step &&Over", keys = key(.F10), key_when = stopped, when_ = any_of(stopped, item_stopped), icon = "debug-step-over", menus = {b[0], b[1], menu(main, "3_step", 1), menu(stack, "2_debug", 20, runnable)}})
	b = button(30, nil, all(docked, debugging))
	add(.Step_Into, STEP_INTO, "Step Into", {mnemonic = "Step &&Into", keys = key(.F11), key_when = is_not(.State, "inactive"), weight = WEIGHT + 10, when_ = any_of(stopped, item_stopped), icon = "debug-step-into", menus = {b[0], b[1], menu(main, "3_step", 2), menu(stack, "2_debug", 30, runnable)}})
	b = button(40, nil, all(docked, debugging))
	add(.Step_Out, STEP_OUT, "Step Out", {mnemonic = "Step O&&ut", keys = key(.F11, SHIFT), key_when = all(stopped, has(.Many_Frames)), when_ = any_of(stopped, item_stopped), icon = "debug-step-out", menus = {b[0], b[1], menu(main, "3_step", 3), menu(stack, "2_debug", 40, runnable)}})
	b = button(50, has(.Step_Back_Supported), docked)
	add(.Step_Back, A + "stepBack", "Step Back", {when_ = all(stopped, has(.Step_Back_Supported)), icon = "debug-step-back", menus = b[:]})
	b = button(55, has(.Step_Back_Supported), docked)
	add(.Reverse, A + "reverseContinue", "Reverse", {when_ = all(stopped, has(.Step_Back_Supported)), icon = "debug-reverse-continue", menus = b[:]})
	b = button(60, nil, all(docked, debugging))
	add(.Restart, RESTART, "Restart", {mnemonic = "&&Restart Debugging", keys = key(.F5, SHIFT | CMD), key_when = debugging, when_ = debugging, icon = "debug-restart", menus = {b[0], b[1], menu(main, "1_debug", 4), menu(stack, "3_modification", 10, is_session)}})
	b = button(70, has_not(.Focused_Session_Is_Attach), all(docked, debugging))
	add(.Stop, STOP, "Stop", {mnemonic = "&&Stop Debugging", keys = key(.F5, SHIFT), key_when = all(has_not(.Focused_Session_Is_Attach), debugging), when_ = all(debugging, can_stop), icon = "debug-stop", menus = {b[0], b[1], menu(main, "1_debug", 3), menu(stack, "3_modification", 30, is_session)}})
	b = button(70, has(.Focused_Session_Is_Attach), all(docked, debugging))
	add(.Disconnect, DISCONNECT, "Disconnect", {keys = key(.F5, SHIFT), key_when = all(has(.Focused_Session_Is_Attach), debugging), when_ = all(debugging, can_disconnect), icon = "debug-disconnect", menus = {b[0], b[1], menu(stack, "3_modification", 20, all(is_session, has(.Call_Stack_Session_Can_Disconnect)))}})
	add(.Disconnect_Suspend, A + "disconnectAndSuspend", "Disconnect and Suspend", {when_ = all(debugging, has(.Suspend_Debuggee_Supported), can_disconnect), icon = "debug-disconnect", menus = {menu(stack, "3_modification", 21, all(is_session, has(.Suspend_Debuggee_Supported), has(.Terminate_Debuggee_Supported)))}})
	add(.Disconnect_Single, A + "disconnectSingleSession", "Disconnect Session", {hidden = true, menus = {menu(stack, "3_modification", 22, all(is_session, has(.Call_Stack_Session_In_Stop_All), has(.Call_Stack_Session_Can_Disconnect)))}})
	add(.Terminate_Thread, A + "terminateThread", "Terminate Thread", {hidden = true, when_ = has(.Terminate_Threads_Supported), menus = {menu(stack, "termination", 10, all(is_thread, has(.Terminate_Threads_Supported)))}})
	add(.Restart_Frame, RESTART_FRAME, "Restart Frame", {hidden = true, when_ = has(.Frame_Supports_Restart), icon = "debug-restart-frame", menus = {menu(stack, "3_modification", 10, all(is_frame, has(.Restart_Frame_Supported)))}})
	add(.Copy_Stack, "debug.copyStackTrace", "Copy Call Stack", {hidden = true, menus = {menu(stack, "3_modification", 20, is_frame)}})
	b = button(100, has(.Multi_Session_Debug), docked)
	add(.Focus_Session, FOCUS_SESSION, "Focus Session", {when_ = has(.Multi_Session_Debug), menus = b[:]})
	add(.Next_Session, A + "nextSession", "Focus Next Session", {when_ = has(.Multi_Session_Debug)})
	add(.Previous_Session, A + "prevSession", "Focus Previous Session", {when_ = has(.Multi_Session_Debug)})
	add(.Step_Into_Target, A + "stepIntoTarget", "Step Into Target", {keys = key(.F11, CMD), key_when = all(has(.Step_Into_Targets_Supported), debugging, stopped), when_ = all(has(.Step_Into_Targets_Supported), debugging, stopped), menus = {menu(platform.MENU_EDITOR_CONTEXT, "debug", 1.5, all(debugging, has(.Step_Into_Targets_Supported), stopped, in_editor))}})
	add(.Step_Into_Target, "editor.debug.action.stepIntoTargets", "Step Into Target", {hidden = true, when_ = all(has(.Step_Into_Targets_Supported), stopped, in_editor)})
	add(.Stack_Top, A + "callStackTop", "Navigate to Top of Call Stack", {when_ = stopped})
	add(.Stack_Bottom, A + "callStackBottom", "Navigate to Bottom of Call Stack", {when_ = stopped})
	add(.Stack_Up, A + "callStackUp", "Navigate Up Call Stack", {when_ = stopped})
	add(.Stack_Down, A + "callStackDown", "Navigate Down Call Stack", {when_ = stopped})
	// F5 while a program runs must not reach anything else
	add(.Nothing, "workbench.action.debug.noop", "Debug", {hidden = true, keys = key(.F5), key_when = debugging, weight = WEIGHT - 1})

	// Starting
	add(.Start, A + "start", "Start Debugging", {
		mnemonic = "&&Start Debugging", keys = key(.F5), key_when = is(.State, "inactive"), when_ = startable, icon = "debug-start",
		menus = {menu(main, "1_debug", 1), menu(platform.MENU_VIEW_CONTAINER_TITLE, "navigation", 10, all(platform.context_key_expr_equals("viewContainer", VIEWLET), is(.Ux, "default"), any_of(is(.State, "inactive"), all(platform.context_key_expr_not_equals("config.debug.toolBarLocation", "docked"), platform.context_key_expr_not("config.debug.hideLauncherWhileDebugging")))))},
	})
	add(.Run, A + "run", "Start Without Debugging", {mnemonic = "Run &&Without Debugging", keys = {primary = CTRL | code(.F5)}, when_ = startable, icon = "run", menus = {menu(main, "1_debug", 2)}})
	add(.Start_Additional, A + "startAdditional", "Start Additional Session", {when_ = debugging, menus = {menu(platform.MENU_VIEW_CONTAINER_TITLE, "2_start", 1, all(platform.context_key_expr_equals("viewContainer", VIEWLET), debugging))}})
	add(.Select_And_Start, A + "selectandstart", "Select and Start Debugging", {when_ = startable})
	add(.Start_From_Config, "debug.startFromConfig", "Start from Configuration", {hidden = true})
	add(.Configure, A + "configure", "Open 'launch.json'", {mnemonic = "Open &&Configurations", icon = "gear", menus = {menu(main, "2_configuration", 1), menu(platform.MENU_VIEW_CONTAINER_TITLE, "navigation", 20, all(platform.context_key_expr_equals("viewContainer", VIEWLET), is(.Ux, "default"), any_of(is(.State, "inactive"), platform.context_key_expr_not_equals("config.debug.toolBarLocation", "docked"))))}})
	add(.Add_Configuration, "debug.addConfiguration", "Add Configuration...", {mnemonic = "A&&dd Configuration...", menus = {menu(main, "2_configuration", 2)}})
	add(.Select_Console, A + "selectDebugConsole", "Select Debug Console")
	add(.Select_Session, A + "selectDebugSession", "Select Debug Session")
	add(.Loaded_Scripts, A + "showLoadedScripts", "Open Loaded Script...", {when_ = has(.Loaded_Scripts_Supported)})
	add(.Open_View, "debug.openView", "Open View", {hidden = true})

	// The editor
	context_menu :: platform.MENU_EDITOR_CONTEXT
	can_break := has(.Editor_Supports_Breakpoints)
	add(.Toggle_Breakpoint, "editor.debug.action.toggleBreakpoint", "Toggle Breakpoint", {mnemonic = "Toggle &&Breakpoint", keys = key(.F9), key_when = any_of(in_editor, has(.Disassembly_Focus)), menus = {menu(main, "4_new_breakpoint", 1)}})
	add(.Toggle_Inline, "editor.debug.action.toggleInlineBreakpoint", "Inline Breakpoint", {mnemonic = "Inline Breakp&&oint", keys = key(.F9, SHIFT), key_when = in_editor, when_ = can_break, menus = {menu(new_breakpoint, "1_breakpoints", 2)}})
	add(.Condition, "editor.debug.action.conditionalBreakpoint", "Add Conditional Breakpoint...", {mnemonic = "&&Conditional Breakpoint...", when_ = can_break, icon = "debug-breakpoint-conditional", menus = {menu(new_breakpoint, "1_breakpoints", 1)}})
	add(.Log, "editor.debug.action.addLogPoint", "Add Logpoint...", {mnemonic = "&&Logpoint...", when_ = can_break, icon = "debug-breakpoint-log", menus = {menu(new_breakpoint, "1_breakpoints", 4)}})
	add(.Trigger, "editor.debug.action.triggerByBreakpoint", "Add Triggered Breakpoint...", {mnemonic = "&&Triggered Breakpoint...", when_ = can_break, icon = "debug-breakpoint-conditional", menus = {menu(new_breakpoint, "1_breakpoints", 5)}})
	add(.Edit, "editor.debug.action.editBreakpoint", "Edit Breakpoint", {mnemonic = "&&Edit Breakpoint", when_ = can_break, menus = {menu(new_breakpoint, "1_breakpoints", 1.5)}})
	add(.Run_To_Cursor, "editor.debug.action.runToCursor", "Run to Cursor", {when_ = any_of(in_editor, has(.Disassembly_Focus)), menus = {menu(context_menu, "debug", 2, all(debugging, can_break))}})
	add(.Jump_To_Cursor, "debug.jumpToCursor", "Jump to Cursor", {when_ = all(has(.Jump_To_Cursor_Supported), stopped, any_of(in_editor, has(.Disassembly_Focus))), menus = {menu(context_menu, "debug", 3, all(has(.Jump_To_Cursor_Supported), stopped, in_editor, can_break))}})
	add(.Jump_To_Cursor, "debug.setNextStatement", "Set Next Statement", {when_ = all(has(.Jump_To_Cursor_Supported), stopped, any_of(in_editor, has(.Disassembly_Focus)))})
	add(.Selection_To_Repl, "editor.debug.action.selectionToRepl", "Evaluate in Debug Console", {when_ = all(debugging, in_editor), menus = {menu(context_menu, "debug", 0, all(debugging, can_break))}})
	add(.Selection_To_Watch, "editor.debug.action.selectionToWatch", "Add to Watch", {when_ = all(debugging, in_editor), menus = {menu(context_menu, "debug", 1, all(debugging, can_break))}})
	add(.Show_Hover, "editor.debug.action.showDebugHover", "Show Hover", {keys = {primary = base.key_chord(CMD | code(.Key_K), CMD | code(.Key_I))}, key_when = all(stopped, in_editor), weight = WEIGHT + 10, when_ = all(debugging, in_editor)})
	add(.Next_Breakpoint, "editor.debug.action.goToNextBreakpoint", "Go to Next Breakpoint", {when_ = has(.Breakpoints_Exist)})
	add(.Previous_Breakpoint, "editor.debug.action.goToPreviousBreakpoint", "Go to Previous Breakpoint", {when_ = has(.Breakpoints_Exist)})
	add(.Close_Exception, "editor.debug.action.closeExceptionWidget", "Close Exception Widget", {hidden = true, keys = key(.Escape), key_when = has(.Exception_Widget_Visible), when_ = has(.Exception_Widget_Visible)})
	add(.Widget_Accept, "breakpointWidget.action.acceptInput", "Accept", {hidden = true, keys = key(.Enter), key_when = expr(IN_WIDGET), weight = WEIGHT + 100})
	add(.Widget_Close, "closeBreakpointWidget", "Close Breakpoint Widget", {hidden = true, keys = {primary = code(.Escape), secondary = ESCAPES}, key_when = expr(WIDGET_OPEN), weight = WEIGHT + 100})

	// Instructions
	add(.Open_Disassembly, "debug.action.openDisassemblyView", "Open Disassembly View", {mnemonic = "&&DisassemblyView", when_ = all(has(.Frame_Has_Instruction), has(.Disassemble_Supported)), menus = {
		menu(context_menu, "debug", 5, all(stopped, in_editor, has(.Disassemble_Supported), has(.Language_Supports_Disassemble))), menu(stack, "z_commands", 50, all(stopped, is_frame, has(.Disassemble_Supported))),
	}})
	add(.Toggle_Disassembly_Source, "debug.action.toggleDisassemblyViewSourceCode", "Toggle Source Code in Disassembly View", {mnemonic = "&&ToggleSource"})
	add(.Go_To_Address, "debug.action.goToDisassemblyAddress", "Go to Address...", {when_ = all(stopped, has(.Disassemble_Supported))})
	add(.Copy_Address, "editor.debug.action.copyAddress", "Copy Address", {when_ = has(.Disassembly_Focus), menus = {menu(platform.MENU_DEBUG_DISASSEMBLY_CONTEXT, "1_edit", 2)}})
	add(.Toggle_Instruction_Breakpoint, "debug.action.toggleInstructionBreakpoint", "Toggle Breakpoint", {hidden = true, menus = {menu(platform.MENU_DEBUG_DISASSEMBLY_CONTEXT, "3_breakpoints", 2)}})

	values_register(stopped)
	breakpoints_register()
	console_register()
}

@(private = "file")
IN_WIDGET :: "inBreakpointWidget && !suggestWidgetVisible"
@(private = "file")
WIDGET_OPEN :: "breakpointWidgetVisible && !suggestWidgetVisible"
@(private = "file")
ESCAPES := []u32{base.KEY_MOD_SHIFT | u32(base.Key_Code.Escape)}

@(private = "file")
in_view :: proc(id: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_equals("view", id)}

@(private = "file")
values_register :: proc(stopped: ^platform.Context_Key_Expression) {
	ALT :: base.KEY_MOD_ALT
	variables, watch, hover :: platform.MENU_DEBUG_VARIABLES_CONTEXT, platform.MENU_DEBUG_WATCH_CONTEXT, platform.MENU_DEBUG_HOVER_CONTEXT
	is_watch, is_variable := is(.Watch_Item_Type, "expression"), is(.Watch_Item_Type, "variable")
	idle := has_not(.Expression_Selected)
	writable := has_not(.Variable_Is_Read_Only)
	memory := has(.Can_View_Memory)
	enter := platform.Keybindings{primary = code(.F2), mac = platform.Platform_Keys{primary = code(.Enter)}}

	add(.View_Memory, B + "viewMemory", "View Binary Data", {hidden = true, icon = "file-binary", menus = {menu(variables, "inline", 100, memory), menu(variables, "z_commands", 300, memory), menu(watch, "inline", 100, memory), menu(watch, "3_modification", 60, memory), menu(hover, "z_commands", 300, memory)}})
	add(.Set_Value, "debug.setVariable", "Set Value", {
		hidden = true, keys = enter, key_when = all(has(.Variables_Focused), idle), weight = WEIGHT + 5,
		menus = {menu(variables, "3_modification", 10, all(any_of(has(.Set_Variable_Supported), all(has(.Evaluate_Name_Present), has(.Set_Expression_Supported))), writable))},
	})
	copyable := any_of(has(.Variables_Focused), has(.Watch_Focused))
	add(.Copy_Value, B + "copyValue", "Copy Value", {
		hidden = true, keys = key(.Key_C, CMD), key_when = all(copyable, idle), weight = WEIGHT + 5,
		menus = {menu(variables, "5_cutcopypaste", 10), menu(hover, "5_cutcopypaste", 10), menu(watch, "3_modification", 40, any_of(is_watch, is_variable))},
	})
	add(.Copy_Path, "debug.copyEvaluatePath", "Copy as Expression", {hidden = true, menus = {menu(variables, "5_cutcopypaste", 20, has(.Evaluate_Name_Present)), menu(hover, "5_cutcopypaste", 20, has(.Evaluate_Name_Present)), menu(watch, "3_modification", 50, is_variable)}})
	add(.Add_To_Watch, "debug.addToWatchExpressions", "Add to Watch", {hidden = true, menus = {menu(variables, "z_commands", 100, has(.Evaluate_Name_Present)), menu(hover, "z_commands", 100, has(.Evaluate_Name_Present))}})
	breaks :: proc(act: Act, id, title: string, order: f64, when_: ^platform.Context_Key_Expression) {
		add(act, id, title, {hidden = true, menus = {menu(variables, "z_commands", order, when_), menu(watch, "z_commands", order, when_), menu(hover, "z_commands", order, when_)}})
	}
	breaks(.Break_On_Read, "debug.breakWhenValueIsRead", "Break on Value Read", 200, has(.Break_On_Read))
	breaks(.Break_On_Change, "debug.breakWhenValueChanges", "Break on Value Change", 210, has(.Break_On_Change))
	breaks(.Break_On_Access, "debug.breakWhenValueIsAccessed", "Break on Value Access", 220, has(.Break_On_Access))
	in_variables, in_watch := in_view(VARIABLES_VIEW), in_view(WATCH_VIEW)
	add(.Toggle_Hex, "debug.toggleHexValueFormat", "Show Values as Hexadecimal", {when_ = has(.Value_Formatting_Supported), toggled = has(.Value_Format_Hex), menus = {menu(platform.MENU_VIEW_TITLE, "3_configure", 10, all(any_of(in_variables, in_watch), has(.Value_Formatting_Supported)))}})
	add(.Collapse_Variables, "variables.collapse", "Collapse All", {hidden = true, icon = "collapse-all", menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 20, in_variables)}})

	add(.Add_Watch, B + "addWatchExpression", "Add Expression", {icon = "add", menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 10, in_watch), menu(watch, "3_modification", 10)}})
	add(.Edit_Watch, "debug.renameWatchExpression", "Edit Expression", {hidden = true, keys = enter, key_when = all(has(.Watch_Focused), idle), weight = WEIGHT + 5, menus = {menu(watch, "3_modification", 20, is_watch)}})
	add(.Copy_Watch, "debug.copyWatchExpression", "Copy Expression", {hidden = true, keys = key(.Key_C, CMD | ALT), key_when = all(has(.Watch_Focused), idle), weight = WEIGHT + 5, menus = {menu(watch, "3_modification", 25, is_watch)}})
	add(.Set_Watch, "debug.setWatchExpression", "Set Value", {hidden = true, menus = {menu(watch, "3_modification", 30, all(writable, any_of(all(is_watch, has(.Set_Expression_Supported)), all(is_variable, has(.Set_Variable_Supported)))))}})
	add(.Copy_All_Watches, B + "copyAllWatchExpressions", "Copy All Expressions", {hidden = true, menus = {menu(watch, "3_modification", 45, has(.Watch_Exist))}})
	add(.Remove_Watch, "debug.removeWatchExpression", "Remove Expression", {hidden = true, icon = "close", keys = key(.Backspace, CMD), key_when = all(has(.Watch_Focused), idle), weight = WEIGHT + 5, menus = {menu(watch, "z_commands", 10, is_watch)}})
	add(.Collapse_Watches, "watch.collapse", "Collapse All", {hidden = true, icon = "collapse-all", menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 30, in_watch)}})
	add(.Remove_All_Watches, B + "removeAllWatchExpressions", "Remove All Expressions", {hidden = true, icon = "close-all", when_ = has(.Watch_Exist), menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 40, in_watch), menu(watch, "z_commands", 20)}})
	add(.Collapse_Stack, "callStack.collapse", "Collapse All", {hidden = true, icon = "collapse-all", menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 10, in_view(CALL_STACK_VIEW))}})
	add(.Collapse_Loaded, "loadedScripts.collapse", "Collapse All", {hidden = true, icon = "collapse-all", menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 10, in_view(LOADED_VIEW))}})
}

@(private = "file")
breakpoints_register :: proc() {
	main :: platform.MENU_MENUBAR_DEBUG_MENU
	new_breakpoint :: platform.MENU_MENUBAR_NEW_BREAKPOINT_MENU
	context_menu :: platform.MENU_DEBUG_BREAKPOINTS_CONTEXT
	view := in_view(BREAKPOINTS_VIEW)
	focused := all(has(.Breakpoints_Focused), has_not(.Breakpoint_Input_Focused))
	wb.register_submenu(main, new_breakpoint, "New Breakpoint", "4_new_breakpoint", 2, "&&New Breakpoint")
	bytes_supported := has(.Set_Data_Breakpoint_Address_Supported)
	kind :: proc(names: ..string) -> ^platform.Context_Key_Expression {
		list := make([]^platform.Context_Key_Expression, len(names), context.temp_allocator)
		for name, i in names do list[i] = is(.Breakpoint_Item_Type, name)
		return any_of(..list)
	}
	add(.Add_Function, B + "addFunctionBreakpointAction", "Add Function Breakpoint", {mnemonic = "&&Function Breakpoint...", icon = "add", menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 10, view), menu(new_breakpoint, "1_breakpoints", 3)}})
	add(.Add_Data, B + "addDataBreakpointOnAddress", "Add Data Breakpoint at Address", {mnemonic = "&&Data Breakpoint...", icon = "variable-group", when_ = bytes_supported, menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 11, all(view, bytes_supported)), menu(new_breakpoint, "1_breakpoints", 4, bytes_supported)}})
	add(.Edit_Data, B + "editDataBreakpointOnAddress", "Edit Address...", {hidden = true, menus = {menu(context_menu, "navigation", 15, all(bytes_supported, has(.Breakpoint_Item_Bytes)))}})
	add(.Toggle_Presentation, B + "toggleBreakpointsPresentation", "Toggle Breakpoints View Presentation", {icon = "list-tree", menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 12, view)}})
	add(.Toggle_Activated, B + "toggleBreakpointsActivatedAction", "Toggle Activate Breakpoints", {icon = "activate-breakpoints", menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 20, view)}})
	add(.Remove_All, B + "removeAllBreakpoints", "Remove All Breakpoints", {
		mnemonic = "Remove &&All Breakpoints", icon = "close-all", when_ = has(.Breakpoints_Exist),
		menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 30, view), menu(context_menu, "3_modification", 20, is_not(.Breakpoint_Item_Type, "exceptionBreakpoint")), menu(main, "5_breakpoints", 3)},
	})
	add(.Enable_All, B + "enableAllBreakpoints", "Enable All Breakpoints", {mnemonic = "&&Enable All Breakpoints", when_ = has(.Breakpoints_Exist), menus = {menu(context_menu, "z_commands", 10), menu(main, "5_breakpoints", 1)}})
	add(.Disable_All, B + "disableAllBreakpoints", "Disable All Breakpoints", {mnemonic = "Disable A&&ll Breakpoints", when_ = has(.Breakpoints_Exist), menus = {menu(context_menu, "z_commands", 20), menu(main, "5_breakpoints", 2)}})
	add(.Reapply, B + "reapplyBreakpointsAction", "Reapply All Breakpoints", {when_ = all(has(.In_Debug_Mode), has(.Breakpoints_Exist)), menus = {menu(context_menu, "z_commands", 30, has(.In_Debug_Mode))}})
	add(.Remove, REMOVE_BREAKPOINT, "Remove Breakpoint", {hidden = true, icon = "close", keys = key(.Backspace, CMD), key_when = focused, weight = WEIGHT + 5, menus = {menu(context_menu, "3_modification", 10, is_not(.Breakpoint_Item_Type, "exceptionBreakpoint"))}})
	add(.Edit_Condition, "debug.editBreakpoint", "Edit Condition...", {hidden = true, icon = "edit", when_ = has(.Breakpoint_Supports_Condition), menus = {menu(context_menu, "navigation", 10, all(kind("breakpoint", "exceptionBreakpoint", "dataBreakpoint", "instructionBreakpoint"), has(.Breakpoint_Supports_Condition)))}})
	add(.Clear_Condition, "debug.clearBreakpointCondition", "Clear Condition", {hidden = true, menus = {menu(context_menu, "navigation", 12, has(.Breakpoint_Has_Condition))}})
	add(.Edit_Function, "debug.editFunctionBreakpoint", "Edit Function Condition...", {hidden = true, icon = "edit", menus = {menu(context_menu, "navigation", 10, kind("functionBreakpoint"))}})
	add(.Edit_Hit_Count, "debug.editFunctionBreakpointHitCount", "Edit Hit Count...", {hidden = true, menus = {menu(context_menu, "navigation", 20, kind("functionBreakpoint", "dataBreakpoint"))}})
	add(.Edit_Mode, "debug.editBreakpointMode", "Edit Mode...", {hidden = true, menus = {menu(context_menu, "navigation", 20, all(has(.Breakpoint_Has_Modes), kind("breakpoint", "exceptionBreakpoint", "instructionBreakpoint")))}})
	add(.Toggle_Enabled, "debug.toggleBreakpoint", "Toggle Breakpoint", {hidden = true, keys = key(.Space), key_when = focused, weight = WEIGHT + 5})
	add(.Enable_Or_Disable, "debug.enableOrDisableBreakpoint", "Enable or Disable Breakpoint", {hidden = true, when_ = platform.context_key_expr_has("editorTextFocus")})
	add(.Open_To_Side, "debug.openBreakpointToSide", "Open to the Side", {hidden = true, keys = {primary = CMD | code(.Enter), secondary = SIDE_KEYS}, key_when = focused, weight = WEIGHT + 5})
	add(.Exceptions, "debug.toggleExceptionBreakpoints", "Toggle Exception Breakpoints", {when_ = has(.In_Debug_Mode)})
}

@(private = "file")
SIDE_KEYS := []u32{base.KEY_MOD_ALT | u32(base.Key_Code.Enter)}

@(private = "file")
console_register :: proc() {
	context_menu :: platform.MENU_DEBUG_CONSOLE_CONTEXT
	in_repl := has(.In_Repl)
	view := in_view(REPL_VIEW)
	typing := all(in_repl, platform.context_key_expr_has("textInputFocus"))
	add(.Focus_Repl, "workbench.debug.action.focusRepl", "Focus on Debug Console View")
	add(.Toggle_Repl, "debug.toggleReplIgnoreFocus", "Toggle Debug Console Without Focus", {hidden = true})
	add(.Accept_Input, "repl.action.acceptInput", "Debug Console: Accept Input", {hidden = true, keys = key(.Enter), key_when = all(typing, platform.context_key_expr_not("suggestWidgetVisible")), weight = int(platform.Keybinding_Weight.Editor_Contrib) + 10})
	at_edge :: proc(k: Key) -> ^platform.Context_Key_Expression {return all(has(.In_Repl), platform.context_key_expr_has("textInputFocus"), has(k), platform.context_key_expr_not("suggestWidgetVisible"))}
	add(.History_Previous, "repl.action.historyPrevious", "Previous Input", {hidden = true, keys = key(.Up_Arrow), key_when = at_edge(.Repl_At_Start), weight = WEIGHT + 100})
	add(.History_Next, "repl.action.historyNext", "Next Input", {hidden = true, keys = key(.Down_Arrow), key_when = at_edge(.Repl_At_End), weight = WEIGHT + 100})
	add(.Focus_Filter, "repl.action.filter", "Focus Filter", {hidden = true, keys = key(.Key_F, CMD), key_when = in_repl, weight = int(platform.Keybinding_Weight.Editor_Contrib) + 10})
	add(.Copy_All, "repl.action.copyAll", "Debug: Console Copy All", {hidden = true})
	add(.Select_Console, A + "selectRepl", "Select Debug Console", {hidden = true, when_ = has(.Multi_Session_Repl)})
	add(.Clear_Repl, "workbench.debug.panel.action.clearReplAction", "Clear Console", {icon = "clear-all", keys = key(.Key_K, CMD), key_when = in_repl, weight = int(platform.Keybinding_Weight.Editor_Contrib) + 10, menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 30, view), menu(context_menu, "z_commands", 20)}})
	add(.Collapse_Repl, "debug.collapseRepl", "Collapse All", {hidden = true, icon = "collapse-all", menus = {menu(platform.MENU_VIEW_TITLE, "navigation", 20, view), menu(context_menu, "z_commands", 10)}})
	add(.Repl_Paste, "debug.replPaste", "Paste", {hidden = true, when_ = is_not(.State, "inactive"), menus = {menu(context_menu, "2_cutcopypaste", 30)}})
	add(.Copy_All, "workbench.debug.action.copyAll", "Copy All", {hidden = true, menus = {menu(context_menu, "2_cutcopypaste", 20)}})
	add(.Repl_Copy, "debug.replCopy", "Copy", {hidden = true, menus = {menu(context_menu, "2_cutcopypaste", 10)}})
	add(.Next_Console, A + "nextConsole", "Focus Next Debug Console", {keys = key(.Bracket_Right, SHIFT | CMD), key_when = in_repl, weight = WEIGHT + 1, when_ = has(.Multi_Session_Repl)})
	add(.Previous_Console, A + "prevConsole", "Focus Previous Debug Console", {keys = key(.Bracket_Left, SHIFT | CMD), key_when = in_repl, weight = WEIGHT + 1, when_ = has(.Multi_Session_Repl)})
}

// ---- What they do

@(private = "file")
run :: proc(data: rawptr, w: ^wb.Workbench, args: []any) -> Value_Promise {
	d := debug_of(w)
	if d == nil do return nil
	act := Act(uintptr(data))
	switch act {
	case .Continue ..= .Nothing: run_program(d, act)
	case .Start ..= .Open_View: run_start(d, act, args)
	case .Toggle_Breakpoint ..= .Widget_Close: run_editor(d, act)
	case .Open_Disassembly:
		_, _, f := target_of(d)
		if f != nil && f.instruction != "" && d.target != 0 do focus(d, f, f.thread, f.thread.session, {explicit = true, keep_editor = true})
		disassembly_open(d, false)
	case .Toggle_Disassembly_Source: base.promise_release(platform.configuration_service_update_value(w.services.configuration, "debug.disassemblyView.showSourceCode", !wb.sh_bool(w, "debug.disassemblyView.showSourceCode", true)))
	case .Go_To_Address: disassembly_ask_address(d)
	case .Copy_Address: disassembly_copy_address(d)
	case .Toggle_Instruction_Breakpoint: disassembly_toggle_breakpoint(d)
	case .View_Memory ..= .Collapse_Loaded: run_values(d, act)
	case .Add_Function ..= .Exceptions: run_breakpoints(d, act)
	case .Focus_Repl ..= .Toggle_Repl: run_console(d, act)
	}
	return nil
}

@(private = "file")
step :: proc(d: ^Debug, kind: Step_Kind) {
	s, t, _ := target_of(d)
	if s == nil || t == nil do return
	granularity: Maybe(dap.Stepping_Granularity)
	if disassembly_is_active(d) && kind != .Continue && kind != .Reverse do granularity = .Instruction
	if t.stopped do session_step(s, {kind = kind, thread = t.id, granularity = granularity})
}

// The session that stopping is about: with hidden children the one that started them.
@(private = "file")
top_session :: proc(d: ^Debug, s: ^Session) -> ^Session {
	s := s
	if wb.sh_bool(d.w, "debug.showSubSessionsInToolBar") do return s
	for s != nil {
		up := get_session(s.parent)
		if up == nil || up.ended do break
		s = up
	}
	return s
}

@(private = "file")
run_program :: proc(d: ^Debug, act: Act) {
	s, t, f := target_of(d)
	#partial switch act {
	case .Continue: step(d, .Continue)
	case .Step_Over: step(d, .Next)
	case .Step_Into: step(d, .In)
	case .Step_Out: step(d, .Out)
	case .Step_Back: step(d, .Back)
	case .Reverse: step(d, .Reverse)
	case .Step_Into_Target: step_into_target(d, s, f)
	case .Pause: if s != nil && !s.ended {
		id := t.id if t != nil && t.session == s else s.threads[0].id if len(s.threads) > 0 else 0
		session_pause(s, id)
	}
	case .Restart:
		if s != nil do restart_session(d, s)
		else do start_debugging(d, {by_user = true})
	case .Stop, .Disconnect, .Disconnect_Suspend, .Disconnect_Single:
		if act != .Disconnect_Single && d.target == 0 do s = top_session(d, s)
		if act == .Disconnect_Single && s != nil && s.compound != nil {
			// The others go on
			compound_release(s.compound)
			s.compound = nil
		}
		stop_session(d, s, act != .Stop, act == .Disconnect_Suspend)
	case .Terminate_Thread: if s != nil && t != nil do session_terminate_threads(s, {t.id})
	case .Restart_Frame: if f != nil do frame_restart(f)
	case .Copy_Stack: if t != nil do copy_text(d.w, call_stack_text(d, t))
	case .Focus_Session: session_pick(d, false)
	case .Next_Session, .Previous_Session: if next := session_after(d, 1 if act == .Next_Session else -1); next != nil do focus(d, nil, nil, next, {explicit = true})
	case .Stack_Top, .Stack_Bottom, .Stack_Up, .Stack_Down: navigate(d, act)
	case .Nothing:
	}
}

@(private = "file")
navigate :: proc(d: ^Debug, act: Act) {
	t := focused_thread(d)
	if t == nil || len(t.frames) == 0 do return
	n := len(t.frames)
	visible :: proc(f: ^Frame) -> bool {return !frame_is_deemphasized(f) && (frame_source_available(f) || f.instruction != "")}
	at, delta := 0, 1
	#partial switch act {
	case .Stack_Top:
	case .Stack_Bottom: at, delta = n - 1, -1
	case .Stack_Up, .Stack_Down:
		delta = -1 if act == .Stack_Up else 1
		f := focused_frame(d)
		if f != nil && f.thread == t do at = (f.index + delta + n) %% n
	}
	for _ in 0 ..< n {
		if at < 0 || at >= n do break
		if f := t.frames[at]; visible(f) {
			focus(d, f, t, t.session, {explicit = true})
			return
		}
		at = (at + delta + n) %% n
	}
}

@(private = "file")
step_into_target :: proc(d: ^Debug, s: ^Session, f: ^Frame) {
	if s == nil || f == nil || !s.caps.supports_step_in_targets_request do return
	ask(s, dap.STEP_IN_TARGETS, dap.Step_In_Targets_Arguments{frame_id = f.id}, to_data(f.handle), proc(data: rawptr, body: ^dap.Step_In_Targets_Response_Body, err: base.Error) {
		f := get_frame(to_handle(data))
		if f == nil do return
		d := f.thread.session.d
		if err != nil || len(body.targets) == 0 {
			notify(d.w, .Info, "Step targets are not available here")
			return
		}
		list := pick_list_create()
		for target in body.targets do pick_list_add(list, fmt.tprint(target.id), one_line(target.label, 300))
		pick_show(d.w, list, {placeholder = "Select the function to step into"}, to_data(f.thread.handle), proc(data: rawptr, _: ^wb.Workbench, item: ^Pick_Item) {
			t := get_thread(to_handle(data))
			if t != nil && item != nil && t.stopped do session_step(t.session, {kind = .In, thread = t.id, target = int_of(item.id)})
		})
	})
}

@(private = "file")
arg_object :: proc(args: []any) -> ^base.Js_Object {
	if len(args) == 0 do return nil
	switch v in args[0] {
	case base.Js_Value: return v.(^base.Js_Object) or_else nil
	case ^base.Js_Object: return v
	}
	return nil
}

@(private = "file")
run_start :: proc(d: ^Debug, act: Act, args: []any) {
	#partial switch act {
	case .Start, .Run:
		o := arg_object(args)
		no_debug := act == .Run || js_flag(o, "noDebug")
		if config := js_object(o, "config"); config != nil do start_debugging(d, {config = config, no_debug = no_debug, by_user = true})
		else do start_debugging(d, {no_debug = no_debug, by_user = true})
	case .Start_From_Config: if config := arg_object(args); config != nil do start_debugging(d, {config = config, by_user = true})
	case .Start_Additional, .Select_And_Start: wb.quick_access_open(d.w, QUICK_ACCESS_PREFIX)
	case .Configure: open_launch_file(d, selected_folder_launch(d))
	case .Add_Configuration:
		l := selected_folder_launch(d)
		if l == nil && len(d.launches) > 0 do l = d.launches[0]
		if l != nil do add_configuration(d, l)
	case .Select_Console, .Select_Session: session_pick(d, true)
	case .Loaded_Scripts: loaded_pick(d)
	case .Open_View: wb.views_open_container(d.w, VIEWLET, true)
	}
}

@(private = "file")
run_editor :: proc(d: ^Debug, act: Act) {
	e := editor_debug_active(d)
	in_code := disassembly_is_active(d)
	#partial switch act {
	case .Next_Breakpoint, .Previous_Breakpoint:
		breakpoint_go(d, act == .Next_Breakpoint)
		return
	case .Close_Exception:
		for other in d.editors do if other.exception != nil && (e == nil || other == e || e.exception == nil) do exception_widget_close(other, true)
		return
	case .Widget_Accept, .Widget_Close:
		for other in d.editors do if other.widget != nil {
			if act == .Widget_Accept do breakpoint_widget_accept(other)
			else do breakpoint_widget_close(other)
			return
		}
		return
	case .Toggle_Breakpoint: if in_code {
		disassembly_toggle_breakpoint(d)
		return
	}
	case .Run_To_Cursor, .Jump_To_Cursor: if in_code {
		uri, line, ok := disassembly_current_source(d)
		if !ok do return
		if act == .Run_To_Cursor do run_to(d, uri, line, 0)
		else do jump_to(d, uri, line, 1)
		return
	}
	}
	if e == nil do return
	model := eb.code_editor_get_model(e.editor)
	position, ok := eb.code_editor_get_position(e.editor).?
	if model == nil || !ok do return
	#partial switch act {
	case .Toggle_Breakpoint: editor_toggle_breakpoint(e)
	case .Toggle_Inline: editor_toggle_inline(e)
	case .Condition, .Log, .Trigger:
		if !editor_takes_breakpoints(d, model) do return
		line, b := editor_breakpoint(e)
		what: Widget_Context = .Condition if act == .Condition else .Log_Message if act == .Log else .Trigger
		breakpoint_widget_show(e, line, b.column if b != nil else 0, what)
	case .Edit: if line, b := editor_breakpoint(e); b != nil do breakpoint_widget_show(e, line, b.column)
	case .Run_To_Cursor:
		column := 0
		if f := editor_frame(e); f != nil && f.range.start_line_number == position.line_number do column = position.column
		run_to(d, model.uri, position.line_number, column)
	case .Jump_To_Cursor: jump_to(d, model.uri, position.line_number, position.column)
	case .Selection_To_Repl, .Selection_To_Watch:
		text: string
		selection := eb.code_editor_get_selection(e.editor).? or_else {}
		if !ec.range_is_empty(selection.range) do text = base.utf16_to_string(ec.text_model_get_value_in_range(model, selection.range, allocator = context.temp_allocator), context.temp_allocator)
		else if act == .Selection_To_Repl do text = strings.trim_space(base.utf16_to_string(ec.text_model_get_line_content(model, position.line_number), context.temp_allocator))
		else {
			// What the cursor is on
			line := ec.text_model_get_line_content(model, position.line_number)
			if start, end := expression_at_column(line, position.column); end > start do text = base.utf16_to_string(string16((transmute([]u16)line)[start:end]), context.temp_allocator)
		}
		if strings.trim_space(text) == "" do return
		if act == .Selection_To_Watch {
			wb.views_open_view(d.w, WATCH_VIEW, false)
			watch_add(d, text)
			return
		}
		wb.views_open_view(d.w, REPL_VIEW, false)
		if d.views.console != nil do console_send(d.views.console, text)
	case .Show_Hover: hover_show(e, position, true)
	}
}

@(private = "file")
run_values :: proc(d: ^Debug, act: Act) {
	e := target_expression(d)
	#partial switch act {
	case .Toggle_Hex:
		d.format_hex = !d.format_hex
		update_keys(d)
		reload_values(d)
		return
	case .Collapse_Variables:
		if d.views.variables != nil do values_collapse(d.views.variables)
		return
	case .Collapse_Watches:
		if d.views.watch != nil do values_collapse(d.views.watch)
		return
	case .Collapse_Stack:
		if d.views.call_stack != nil do call_stack_collapse(d.views.call_stack)
		return
	case .Collapse_Loaded:
		if d.views.loaded != nil do loaded_collapse(d.views.loaded)
		return
	case .Add_Watch:
		wb.views_open_view(d.w, WATCH_VIEW, true)
		watch_add_prompt(d)
		return
	case .Remove_All_Watches:
		watch_remove_all(d)
		return
	case .Copy_All_Watches:
		watches_copy_all(d)
		return
	case .Break_On_Change:
		data_breakpoint_from_menu(d, .Write)
		return
	case .Break_On_Access:
		data_breakpoint_from_menu(d, .Read_Write)
		return
	case .Break_On_Read:
		data_breakpoint_from_menu(d, .Read)
		return
	}
	if e == nil do return
	#partial switch act {
	case .View_Memory: memory_open(d, e)
	case .Set_Value, .Set_Watch: value_edit_prompt(d, e)
	case .Copy_Value: value_copy(d, e)
	case .Copy_Path, .Copy_Watch: copy_text(d.w, evaluate_name(e))
	case .Add_To_Watch: if name := evaluate_name(e); name != "" do watch_add(d, strings.clone(name, context.temp_allocator))
	case .Edit_Watch: if e.kind == .Watch do watch_rename_prompt(d, e)
	else do value_edit_prompt(d, e)
	case .Remove_Watch: if e.kind == .Watch do watch_remove(d, e)
	}
}

@(private = "file")
run_breakpoints :: proc(d: ^Debug, act: Act) {
	#partial switch act {
	case .Add_Function:
		function_breakpoint_prompt(d)
		return
	case .Add_Data:
		address_breakpoint_prompt(d)
		return
	case .Toggle_Presentation:
		value := "list" if wb.sh_string(d.w, "debug.breakpointsView.presentation", "list") == "tree" else "tree"
		base.promise_release(platform.configuration_service_update_value(d.w.services.configuration, "debug.breakpointsView.presentation", value))
		return
	case .Toggle_Activated:
		breakpoints_activate(d, !d.activated)
		return
	case .Remove_All:
		breakpoints_remove(d, breakpoints_of_kinds(d, {.Source, .Function, .Data, .Instruction}))
		return
	case .Enable_All, .Disable_All:
		breakpoints_enable_all(d, act == .Enable_All)
		return
	case .Reapply:
		send_all_breakpoints(d)
		return
	case .Exceptions:
		exceptions_pick(d)
		return
	case .Enable_Or_Disable:
		if e := editor_debug_active(d); e != nil do if _, b := editor_breakpoint(e); b != nil do breakpoint_enable(d, b, !b.enabled)
		return
	}
	list := target_breakpoints(d)
	if len(list) == 0 do return
	b := list[0]
	#partial switch act {
	case .Remove: if b.kind != .Exception do breakpoints_remove(d, list)
	case .Toggle_Enabled:
		enabled := false
		for other in list do if other.enabled do enabled = true
		for other in list do breakpoint_enable(d, other, !enabled)
	case .Edit_Data: address_breakpoint_prompt(d, b)
	case .Clear_Condition: breakpoint_clear_condition(d, b)
	case .Edit_Mode: breakpoint_mode_prompt(d, b)
	case .Edit_Hit_Count: breakpoint_edit_in_row(d, b, .Hit_Count)
	case .Edit_Function: breakpoint_edit_in_row(d, b, .Condition)
	case .Open_To_Side: breakpoint_open(d, b, {pinned = true, to_side = true})
	case .Edit_Condition:
		if b.kind != .Source {
			breakpoint_edit_in_row(d, b, .Condition)
			return
		}
		edit_in_editor(d, b)
	}
}

// Opens the file and then the widget below the line.
@(private = "file")
edit_in_editor :: proc(d: ^Debug, b: ^Breakpoint) {
	if d.w.editors.open == nil do return
	Edit :: struct {
		d:  Handle,
		id: string, // owned
	}
	edit := wb.sh_new(Edit)
	edit^ = {d.handle, wb.sh_clone(b.id)}
	untyped := platform.Untyped_Editor_Input{resource = b.uri}
	untyped.options.pinned = true
	untyped.options.selection = platform.Text_Editor_Selection{start_line_number = b.line, start_column = max(b.column, 1)}
	p := d.w.editors.open(d.w.editors.data, untyped, .Active_Group)
	defer base.promise_release(p)
	_ = wb.sh_then(p, edit, proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		edit := (^Edit)(data)
		d := get_debug(edit.d)
		if d == nil do return
		if err != nil {
			wb.sh_report(d.w, err)
			return
		}
		b, e := breakpoint_by_id(d, edit.id), editor_debug_active(d)
		model := eb.code_editor_get_model(e.editor) if e != nil else nil
		if b != nil && model != nil && uri_key(model.uri) == b.key do breakpoint_widget_show(e, b.line, b.column)
	}, proc(data: rawptr) {
		wb.sh_drop((^Edit)(data).id)
		free(data, heap())
	})
}

@(private = "file")
exceptions_pick :: proc(d: ^Debug) {
	list := pick_list_create()
	for b in d.breakpoints do if b.kind == .Exception && exception_shown(d, b) {
		pick_list_add(list, b.id, strings.concatenate({"$(check) " if b.enabled else "$(blank) ", one_line(b.name, 200)}, context.temp_allocator), one_line(b.description, 300))
	}
	if len(list.items) == 0 {
		pick_list_destroy(list)
		notify(d.w, .Info, "This debug session has no exception breakpoints.")
		return
	}
	pick_show(d.w, list, {placeholder = "Pick a caught or uncaught exception to break on or not"}, nil, proc(_: rawptr, w: ^wb.Workbench, item: ^Pick_Item) {
		d := debug_of(w)
		b := breakpoint_by_id(d, item.id) if d != nil && item != nil else nil
		if b == nil do return
		breakpoint_enable(d, b, !b.enabled)
		// Several can be changed in a row; Escape ends it
		exceptions_pick(d)
	})
}

@(private = "file")
run_console :: proc(d: ^Debug, act: Act) {
	#partial switch act {
	case .Focus_Repl:
		wb.views_open_view(d.w, REPL_VIEW, true)
		return
	case .Toggle_Repl:
		if wb.views_is_view_visible(d.w, REPL_VIEW) do wb.views_close_container(d.w, REPL_CONTAINER)
		else do wb.views_open_view(d.w, REPL_VIEW, false)
		return
	case .Next_Console, .Previous_Console:
		console_step(d, 1 if act == .Next_Console else -1)
		return
	}
	v := d.views.console
	if v == nil do return
	#partial switch act {
	case .Accept_Input: console_accept(v)
	case .History_Previous: console_history(v, true)
	case .History_Next: console_history(v, false)
	case .Focus_Filter: console_view_focus_filter(v)
	case .Copy_All: console_view_copy(v, true)
	case .Repl_Copy: console_view_copy(v, false)
	case .Repl_Paste: console_view_paste(v)
	case .Clear_Repl:
		console_view_clear(v)
		dom.announce(d.w.doc, "Debug console was cleared")
	case .Collapse_Repl: console_view_collapse(v)
	}
}
