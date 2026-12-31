// Written for Hypercode; names follow vscode/src/vs/workbench/contrib/debug/common/debug.ts (MIT).
// The context keys. All of them live in the root scope of a window, except those of an editor, which editor_breakpoints.odin sets. The
// keys that describe a row are set before its menu opens.
package wb_debug

import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private)
Key :: enum u8 {
	Type,
	Configuration_Type,
	State,
	Ux,
	Has_Debugged,
	In_Debug_Mode,
	In_Repl,
	Repl_At_Start,
	Repl_At_End,
	Breakpoint_Widget_Visible,
	In_Breakpoint_Widget,
	Breakpoints_Focused,
	Watch_Focused,
	Watch_Exist,
	Variables_Focused,
	Expression_Selected,
	Breakpoint_Input_Focused,
	Call_Stack_Item_Type,
	Call_Stack_Session_Is_Attach,
	Call_Stack_Session_In_Stop_All,
	Call_Stack_Session_Can_Disconnect,
	Call_Stack_Item_Stopped,
	Call_Stack_One_Thread,
	Call_Stack_Focused,
	Watch_Item_Type,
	Can_View_Memory,
	Breakpoint_Item_Type,
	Breakpoint_Item_Bytes,
	Breakpoint_Has_Modes,
	Breakpoint_Supports_Condition,
	Breakpoint_Has_Condition,
	Loaded_Scripts_Supported,
	Loaded_Scripts_Item_Type,
	Focused_Session_Is_Attach,
	Session_Request_Is_Attach,
	Focused_Session_Is_No_Debug,
	Step_Back_Supported,
	Restart_Frame_Supported,
	Frame_Supports_Restart,
	Jump_To_Cursor_Supported,
	Step_Into_Targets_Supported,
	Breakpoints_Exist,
	Debuggers_Available,
	Extension_Available,
	Variable_Menu_Context,
	Set_Variable_Supported,
	Set_Data_Breakpoint_Address_Supported,
	Value_Formatting_Supported,
	Value_Format_Hex,
	Set_Expression_Supported,
	Break_On_Change,
	Break_On_Access,
	Break_On_Read,
	Terminate_Debuggee_Supported,
	Suspend_Debuggee_Supported,
	Terminate_Threads_Supported,
	Evaluate_Name_Present,
	Variable_Is_Read_Only,
	Exception_Widget_Visible,
	Multi_Session_Repl,
	Multi_Session_Debug,
	Disassemble_Supported,
	Disassembly_Focus,
	Language_Supports_Disassemble,
	Frame_Has_Instruction,
	Many_Frames,
	Editor_Supports_Breakpoints,
}

@(private)
KEYS: [Key]platform.Raw_Context_Key // filled at startup from KEY_DATA, which the compiler can keep as constant data

@(init, private = "file")
keys_fill :: proc "contextless" () {
	for data, key in KEY_DATA {
		value: base.Js_Value = data.flag
		if data.is_text do value = data.text
		KEYS[key] = {key = data.key, default_value = value, description = data.description}
	}
}

@(private = "file")
Key_Data :: struct {
	key, text, description: string,
	flag, is_text:          bool,
}

@(private = "file")
KEY_DATA := [Key]Key_Data {
	.Type = {key = "debugType", text = "", is_text = true, description = "Debug type of the active debug session. For example 'python'."},
	.Configuration_Type = {key = "debugConfigurationType", text = "", is_text = true, description = "Debug type of the selected launch configuration. For example 'python'."},
	.State = {key = "debugState", text = "inactive", is_text = true, description = "State that the focused debug session is in. One of the following: 'inactive', 'initializing', 'stopped' or 'running'."},
	.Ux = {key = "debugUx", text = "default", is_text = true, description = "Debug UX state. When there are no debug configurations it is 'simple', otherwise 'default'. Used to decide when to show welcome views in the debug viewlet."},
	.Has_Debugged = {key = "hasDebugged", flag = false, description = "True when a debug session has been started at least once, false otherwise."},
	.In_Debug_Mode = {key = "inDebugMode", flag = false, description = "True when debugging, false otherwise."},
	.In_Repl = {key = "inDebugRepl", flag = false, description = "True when focus is in the debug console, false otherwise."},
	.Repl_At_Start = {key = "replInputAtStart", flag = true, description = "True when the cursor is on the first line of the input of the debug console."},
	.Repl_At_End = {key = "replInputAtEnd", flag = true, description = "True when the cursor is on the last line of the input of the debug console."},
	.Breakpoint_Widget_Visible = {key = "breakpointWidgetVisible", flag = false, description = "True when breakpoint editor zone widget is visible, false otherwise."},
	.In_Breakpoint_Widget = {key = "inBreakpointWidget", flag = false, description = "True when focus is in the breakpoint editor zone widget, false otherwise."},
	.Breakpoints_Focused = {key = "breakpointsFocused", flag = true, description = "True when the BREAKPOINTS view is focused, false otherwise."},
	.Watch_Focused = {key = "watchExpressionsFocused", flag = false, description = "True when the WATCH view is focused, false otherwise."},
	.Watch_Exist = {key = "watchExpressionsExist", flag = false, description = "True when at least one watch expression exists, false otherwise."},
	.Variables_Focused = {key = "variablesFocused", flag = false, description = "True when the VARIABLES views is focused, false otherwise"},
	.Expression_Selected = {key = "expressionSelected", flag = false, description = "True when an expression input box is open in either the WATCH or the VARIABLES view, false otherwise."},
	.Breakpoint_Input_Focused = {key = "breakpointInputFocused", flag = false, description = "True when the input box has focus in the BREAKPOINTS view."},
	.Call_Stack_Item_Type = {key = "callStackItemType", text = "", is_text = true, description = "Represents the item type of the focused element in the CALL STACK view. For example: 'session', 'thread', 'stackFrame'"},
	.Call_Stack_Session_Is_Attach = {key = "callStackSessionIsAttach", flag = false, description = "True when the session in the CALL STACK view is attach, false otherwise. Used internally for inline menus in the CALL STACK view."},
	.Call_Stack_Session_In_Stop_All = {key = "callStackSessionInStopAllCompound", flag = false, description = "True when the session in the CALL STACK view belongs to a compound configured with stopAll: true, false otherwise."},
	.Call_Stack_Session_Can_Disconnect = {key = "callStackSessionCanDisconnectSafely", flag = false, description = "True when the session in the CALL STACK view can be disconnected without terminating its debuggee, false otherwise."},
	.Call_Stack_Item_Stopped = {key = "callStackItemStopped", flag = false, description = "True when the focused item in the CALL STACK is stopped. Used internaly for inline menus in the CALL STACK view."},
	.Call_Stack_One_Thread = {key = "callStackSessionHasOneThread", flag = false, description = "True when the focused session in the CALL STACK view has exactly one thread. Used internally for inline menus in the CALL STACK view."},
	.Call_Stack_Focused = {key = "callStackFocused", flag = true, description = "True when the CALLSTACK view is focused, false otherwise."},
	.Watch_Item_Type = {key = "watchItemType", text = "", is_text = true, description = "Represents the item type of the focused element in the WATCH view. For example: 'expression', 'variable'"},
	.Can_View_Memory = {key = "canViewMemory", flag = false, description = "Indicates whether the item in the view has an associated memory refrence."},
	.Breakpoint_Item_Type = {key = "breakpointItemType", text = "", is_text = true, description = "Represents the item type of the focused element in the BREAKPOINTS view. For example: 'breakpoint', 'exceptionBreakppint', 'functionBreakpoint', 'dataBreakpoint'"},
	.Breakpoint_Item_Bytes = {key = "breakpointItemBytes", flag = false, description = "Whether the breakpoint item is a data breakpoint on a byte range."},
	.Breakpoint_Has_Modes = {key = "breakpointHasModes", flag = false, description = "Whether the breakpoint has multiple modes it can switch to."},
	.Breakpoint_Supports_Condition = {key = "breakpointSupportsCondition", flag = false, description = "True when the focused breakpoint supports conditions."},
	.Breakpoint_Has_Condition = {key = "breakpointHasCondition", flag = false, description = "True when the focused breakpoint has a condition."},
	.Loaded_Scripts_Supported = {key = "loadedScriptsSupported", flag = false, description = "True when the focused sessions supports the LOADED SCRIPTS view"},
	.Loaded_Scripts_Item_Type = {key = "loadedScriptsItemType", text = "", is_text = true, description = "Represents the item type of the focused element in the LOADED SCRIPTS view."},
	.Focused_Session_Is_Attach = {key = "focusedSessionIsAttach", flag = false, description = "True when the focused session is 'attach'."},
	.Session_Request_Is_Attach = {key = "sessionRequestIsAttach", flag = false, description = "True when the focused session's launch configuration is an 'attach' request, regardless of whether the debuggee is a child of the session."},
	.Focused_Session_Is_No_Debug = {key = "focusedSessionIsNoDebug", flag = false, description = "True when the focused session is run without debugging."},
	.Step_Back_Supported = {key = "stepBackSupported", flag = false, description = "True when the focused session supports 'stepBack' requests."},
	.Restart_Frame_Supported = {key = "restartFrameSupported", flag = false, description = "True when the focused session supports 'restartFrame' requests."},
	.Frame_Supports_Restart = {key = "stackFrameSupportsRestart", flag = false, description = "True when the focused stack frame supports 'restartFrame'."},
	.Jump_To_Cursor_Supported = {key = "jumpToCursorSupported", flag = false, description = "True when the focused session supports 'jumpToCursor' request."},
	.Step_Into_Targets_Supported = {key = "stepIntoTargetsSupported", flag = false, description = "True when the focused session supports 'stepIntoTargets' request."},
	.Breakpoints_Exist = {key = "breakpointsExist", flag = false, description = "True when at least one breakpoint exists."},
	.Debuggers_Available = {key = "debuggersAvailable", flag = true, description = "True when there is at least one debug adapter known."},
	.Extension_Available = {key = "debugExtensionAvailable", flag = true, description = "True when there is at least one debug adapter known."},
	.Variable_Menu_Context = {key = "debugProtocolVariableMenuContext", text = "", is_text = true, description = "Represents the context the debug adapter sets on the focused variable in the VARIABLES view."},
	.Set_Variable_Supported = {key = "debugSetVariableSupported", flag = false, description = "True when the focused session supports 'setVariable' request."},
	.Set_Data_Breakpoint_Address_Supported = {key = "debugSetDataBreakpointAddressSupported", flag = false, description = "True when the focused session supports 'getBreakpointInfo' request on an address."},
	.Value_Formatting_Supported = {key = "debugValueFormattingSupported", flag = false, description = "True when the focused session supports value formatting options."},
	.Value_Format_Hex = {key = "debugValueFormatHex", flag = false, description = "True when debug values are formatted as hexadecimal."},
	.Set_Expression_Supported = {key = "debugSetExpressionSupported", flag = false, description = "True when the focused session supports 'setExpression' request."},
	.Break_On_Change = {key = "breakWhenValueChangesSupported", flag = false, description = "True when the focused session supports to break when value changes."},
	.Break_On_Access = {key = "breakWhenValueIsAccessedSupported", flag = false, description = "True when the focused breakpoint supports to break when value is accessed."},
	.Break_On_Read = {key = "breakWhenValueIsReadSupported", flag = false, description = "True when the focused breakpoint supports to break when value is read."},
	.Terminate_Debuggee_Supported = {key = "terminateDebuggeeSupported", flag = false, description = "True when the focused session supports the terminate debuggee capability."},
	.Suspend_Debuggee_Supported = {key = "suspendDebuggeeSupported", flag = false, description = "True when the focused session supports the suspend debuggee capability."},
	.Terminate_Threads_Supported = {key = "terminateThreadsSupported", flag = false, description = "True when the focused session supports the terminate threads capability."},
	.Evaluate_Name_Present = {key = "variableEvaluateNamePresent", flag = false, description = "True when the focused variable has an 'evalauteName' field set."},
	.Variable_Is_Read_Only = {key = "variableIsReadonly", flag = false, description = "True when the focused variable is read-only."},
	.Exception_Widget_Visible = {key = "exceptionWidgetVisible", flag = false, description = "True when the exception widget is visible."},
	.Multi_Session_Repl = {key = "multiSessionRepl", flag = false, description = "True when there is more than 1 debug console."},
	.Multi_Session_Debug = {key = "multiSessionDebug", flag = false, description = "True when there is more than 1 active debug session."},
	.Disassemble_Supported = {key = "disassembleRequestSupported", flag = false, description = "True when the focused sessions supports disassemble request."},
	.Disassembly_Focus = {key = "disassemblyViewFocus", flag = false, description = "True when the Disassembly View is focused."},
	.Language_Supports_Disassemble = {key = "languageSupportsDisassembleRequest", flag = false, description = "True when the language in the current editor supports disassemble request."},
	.Frame_Has_Instruction = {key = "focusedStackFrameHasInstructionReference", flag = false, description = "True when the focused stack frame has instruction pointer reference."},
	.Many_Frames = {key = "threadHasMultipleStackFrames", flag = false, description = "True when the focused thread has multiple stack frames."},
	.Editor_Supports_Breakpoints = {key = "editorSupportsBreakpoints", flag = false, description = "True when breakpoints can be set in the active editor."},
}

@(private)
keys_register :: proc() {
	for &k in KEYS do platform.register_raw_context_keys(&k)
}

// Remembers what was set, so that nothing is told about a value that stays.
@(private)
Keys :: struct {
	flags: [Key]Maybe(bool),
	texts: [Key]string, // owned
}

@(private)
put :: proc {
	put_flag,
	put_text,
}

@(private)
put_flag :: proc(d: ^Debug, key: Key, value: bool) {
	if d.keys.flags[key] == value do return
	d.keys.flags[key] = value
	platform.context_key_set(platform.raw_context_key_bind_to(KEYS[key], d.w.services.context_keys), value)
}

@(private)
put_text :: proc(d: ^Debug, key: Key, value: string) {
	if d.keys.texts[key] == value do return
	wb.sh_assign(&d.keys.texts[key], value)
	platform.context_key_set(platform.raw_context_key_bind_to(KEYS[key], d.w.services.context_keys), base.js_string(value, context.temp_allocator))
}

@(private)
keys_destroy :: proc(d: ^Debug) {
	for t in d.keys.texts do wb.sh_drop(t)
	d.keys.texts = {}
}

// ---- For conditions

@(private)
has :: proc(key: Key) -> ^platform.Context_Key_Expression {return platform.context_key_expr_has(KEYS[key].key)}
@(private)
has_not :: proc(key: Key) -> ^platform.Context_Key_Expression {return platform.context_key_expr_not(KEYS[key].key)}
@(private)
is :: proc(key: Key, value: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_equals(KEYS[key].key, value)}
@(private)
is_not :: proc(key: Key, value: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_not_equals(KEYS[key].key, value)}
@(private)
all :: proc(e: ..^platform.Context_Key_Expression) -> ^platform.Context_Key_Expression {return platform.context_key_expr_and(..e)}
@(private)
any_of :: proc(e: ..^platform.Context_Key_Expression) -> ^platform.Context_Key_Expression {return platform.context_key_expr_or(..e)}

// ---- Values

// Everything that follows from the sessions, the focus and the configurations.
@(private)
update_keys :: proc(d: ^Debug) {
	s, t, f := focused_session(d), focused_thread(d), focused_frame(d)
	state := debug_state(d)
	put(d, .State, STATE_NAMES[state])
	put(d, .In_Debug_Mode, state != .Inactive)
	put(d, .Has_Debugged, d.had_debugged)
	put(d, .Type, s.type if s != nil && !s.ended else "")
	put(d, .Configuration_Type, selected_type(d))
	put(d, .Ux, "default" if state != .Inactive || (len(all_entries(d)) > 0 || d.selected_type != "") else "simple")
	put(d, .Debuggers_Available, true)
	put(d, .Extension_Available, true)
	attach := s != nil && s.is_attach
	put(d, .Session_Request_Is_Attach, attach)
	// A child process that a session attached to by itself ends with the parent
	root := s
	for root != nil {
		up := get_session(root.parent)
		if up == nil do break
		root = up
	}
	put(d, .Focused_Session_Is_Attach, root != nil && root.is_attach)
	put(d, .Focused_Session_Is_No_Debug, s != nil && s.no_debug)
	caps := s.caps if s != nil else {}
	put(d, .Step_Back_Supported, caps.supports_step_back)
	put(d, .Restart_Frame_Supported, caps.supports_restart_frame)
	put(d, .Frame_Supports_Restart, f != nil && f.can_restart)
	put(d, .Step_Into_Targets_Supported, caps.supports_step_in_targets_request)
	put(d, .Jump_To_Cursor_Supported, caps.supports_goto_targets_request)
	put(d, .Set_Variable_Supported, caps.supports_set_variable)
	put(d, .Set_Data_Breakpoint_Address_Supported, caps.supports_data_breakpoint_bytes)
	put(d, .Value_Formatting_Supported, caps.supports_value_formatting_options)
	put(d, .Value_Format_Hex, d.format_hex)
	put(d, .Set_Expression_Supported, caps.supports_set_expression)
	put(d, .Loaded_Scripts_Supported, s != nil && caps.supports_loaded_sources_request)
	put(d, .Terminate_Debuggee_Supported, caps.support_terminate_debuggee)
	put(d, .Suspend_Debuggee_Supported, caps.support_suspend_debuggee)
	put(d, .Terminate_Threads_Supported, caps.supports_terminate_threads_request)
	put(d, .Disassemble_Supported, caps.supports_disassemble_request)
	put(d, .Frame_Has_Instruction, f != nil && f.instruction != "")
	put(d, .Many_Frames, t != nil && (len(t.frames) > 1 || maybe_int(t.details.total_frames) > 1))
	put(d, .Multi_Session_Debug, len(live_sessions(d)) > 1)
	consoles := 0
	for other in d.sessions do if other.own_console do consoles += 1
	put(d, .Multi_Session_Repl, consoles > 1)
	put(d, .Watch_Exist, len(d.watches) > 0)
	update_breakpoint_keys(d)
}

@(private)
update_breakpoint_keys :: proc(d: ^Debug) {
	exist := false
	for b in d.breakpoints do if b.kind != .Exception && !b.temporary do exist = true
	put(d, .Breakpoints_Exist, exist)
}

// The keys for the menu of a variable or of a watch expression.
@(private)
keys_of_expression :: proc(d: ^Debug, e: ^Expression) {
	s := get_session(e.session)
	put(d, .Watch_Item_Type, "expression" if e.kind == .Watch else "variable")
	put(d, .Variable_Menu_Context, "")
	put(d, .Can_View_Memory, e.memory_reference != "" && s != nil && s.caps.supports_read_memory_request)
	put(d, .Evaluate_Name_Present, e.evaluate_name != "" || e.kind == .Watch)
	put(d, .Variable_Is_Read_Only, e.read_only)
	put(d, .Break_On_Change, false)
	put(d, .Break_On_Access, false)
	put(d, .Break_On_Read, false)
}

// Whether breakpoints make sense in a text, by its language.
@(private)
editor_takes_breakpoints :: proc(d: ^Debug, m: ^ec.Text_Model) -> bool {
	if m == nil do return false
	scheme := m.uri.scheme
	if scheme != "file" && scheme != SCHEME do return false
	if wb.sh_bool(d.w, "debug.allowBreakpointsEverywhere") || scheme == SCHEME do return true
	return language_takes_breakpoints(d, ec.text_model_get_language_id(m))
}

@(private)
update_editor_keys :: proc(d: ^Debug) {
	e: ^eb.Code_Editor
	if d.w.editors.active_code_editor != nil do e = d.w.editors.active_code_editor(d.w.editors.data)
	m := code_editor_model(e)
	takes := editor_takes_breakpoints(d, m)
	put(d, .Editor_Supports_Breakpoints, takes)
	put(d, .Language_Supports_Disassemble, takes && m != nil && !strings.contains(ec.text_model_get_language_id(m), "script"))
}
