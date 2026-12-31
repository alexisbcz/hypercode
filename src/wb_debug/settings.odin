// Written for Hypercode; settings and colors follow vscode/src/vs/workbench/contrib/debug/browser/{debug.contribution,debugColors,
// statusbarColorProvider,callStackEditorContribution,debugEditorContribution,exceptionWidget}.ts (MIT).
package wb_debug

import "hc:base"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
CONSOLE_OPTIONS := []base.Js_Value{"neverOpen", "openOnSessionStart", "openOnFirstSessionStart"}
@(private = "file")
OPEN_DEBUG := []base.Js_Value{"neverOpen", "openOnSessionStart", "openOnFirstSessionStart", "openOnDebugBreak"}
@(private = "file")
MIDDLE_CLICK := []base.Js_Value{"logpoint", "conditionalBreakpoint", "triggeredBreakpoint", "none"}
@(private = "file")
MIDDLE_CLICK_TEXTS := []string{"Add Logpoint.", "Add Conditional Breakpoint.", "Add Triggered Breakpoint.", "Don't perform any action."}
@(private = "file")
ON_OFF_AUTO := []base.Js_Value{"on", "off", "auto"}
@(private = "file")
INLINE_TEXTS := []string {
	"Always show variable values inline in editor while debugging.", "Never show variable values inline in editor while debugging.",
	"Show variable values inline in editor while debugging. For now the same as on.",
}
@(private = "file")
TOOL_BAR := []base.Js_Value{"floating", "docked", "hidden"}
@(private = "file")
TOOL_BAR_TEXTS := []string{"Show debug toolbar in all views.", "Show debug toolbar only in debug views.", "Do not show debug toolbar."}
@(private = "file")
STATUS := []base.Js_Value{"never", "always", "onFirstSessionStart"}
@(private = "file")
STATUS_TEXTS := []string{"Never show debug item in status bar", "Always show debug item in status bar", "Show debug item in status bar only after debug was started for the first time"}
@(private = "file")
OFF_ON := []base.Js_Value{"off", "on"}
@(private = "file")
TASK_ERRORS := []base.Js_Value{"debugAnyway", "showErrors", "prompt", "abort"}
@(private = "file")
TASK_ERRORS_TEXTS := []string{"Ignore task errors and start debugging.", "Show the Problems view and do not start debugging.", "Prompt user.", "Cancel debugging."}
@(private = "file")
PRESENTATION := []base.Js_Value{"tree", "list"}
@(private = "file")
SAVE := []base.Js_Value{"allEditorsInActiveGroup", "nonUntitledEditorsInActiveGroup", "none"}
@(private = "file")
SAVE_TEXTS := []string{"Save all editors before starting a debug session.", "Save all editors except untitled ones before starting a debug session.", "Don't save any editors before starting a debug session."}
@(private = "file")
EXIT := []base.Js_Value{"never", "always"}
@(private = "file")
EXIT_TEXTS := []string{"Never confirm.", "Always confirm if there are debug sessions."}
@(private = "file")
LAZY := []base.Js_Value{"auto", "on", "off"}
@(private = "file")
LAZY_TEXTS := []string{"When in screen reader optimized mode, automatically expand lazy variables.", "Always automatically expand lazy variables.", "Never automatically expand lazy variables."}

// A program that this package starts: only the settings of the user count, whatever a workspace says.
@(private = "file")
program_setting :: proc(key, description: string) -> wb.Setting {
	s := wb.setting_string(key, description, "")
	s.schema.scope = .Application
	s.schema.restricted = true
	return s
}

@(private)
settings_register :: proc() {
	custom := wb.Setting{key = "debug.adapters.custom", schema = {}}
	custom.schema.type = {.Object}
	custom.schema.description = "More debug adapters by debug type: { \"type\": { \"command\", \"args\", \"env\", \"label\", \"languages\", \"program\", \"port\", \"socket\" } }. Only the user settings count."
	custom.schema.scope = .Application
	custom.schema.restricted = true
	filters := wb.Setting{key = "debug.console.filters", schema = {}}
	filters.schema.type = {.Object}
	filters.schema.description = "Defines named filter presets available from the Debug Console filter menu. Each property name appears in the menu, and its value uses the same syntax as the filter box."
	launch := wb.Setting{key = "launch", schema = {}}
	launch.schema.type = {.Object}
	launch.schema.description = "Global debug launch configuration. Should be used as an alternative to 'launch.json' that is shared across workspaces."
	launch.schema.restricted = true
	list := [?]wb.Setting {
		wb.setting_bool("debug.showVariableTypes", "Show variable type in variable pane during debug session", false),
		wb.setting_bool("debug.allowBreakpointsEverywhere", "Allow setting breakpoints in any file.", false),
		wb.setting_enum("debug.gutterMiddleClickAction", "Controls the action to perform when clicking the editor gutter with the middle mouse button.", "logpoint", MIDDLE_CLICK, MIDDLE_CLICK_TEXTS),
		wb.setting_bool("debug.openExplorerOnEnd", "Automatically open the explorer view at the end of a debug session.", false),
		wb.setting_bool("debug.closeReadonlyTabsOnEnd", "At the end of a debug session, all the read-only tabs associated with that session will be closed", false),
		wb.setting_enum("debug.inlineValues", "Show variable values inline in editor while debugging.", "auto", ON_OFF_AUTO, INLINE_TEXTS),
		wb.setting_enum("debug.toolBarLocation", "Controls the location of the debug toolbar. Either `floating` in all views, `docked` in the debug view, or `hidden`.", "floating", TOOL_BAR, TOOL_BAR_TEXTS),
		wb.setting_enum("debug.showInStatusBar", "Controls when the debug status bar item should be visible.", "onFirstSessionStart", STATUS, STATUS_TEXTS),
		wb.setting_enum("debug.internalConsoleOptions", "Controls when the internal Debug Console should open.", "openOnFirstSessionStart", CONSOLE_OPTIONS),
		wb.setting_bool("debug.console.closeOnEnd", "Controls if the Debug Console should be automatically closed when the debug session ends.", false),
		wb.setting_enum("debug.openDebug", "Controls when the debug view should open.", "openOnDebugBreak", OPEN_DEBUG),
		wb.setting_bool("debug.showSubSessionsInToolBar", "Controls whether the debug sub-sessions are shown in the debug tool bar. When this setting is false the stop command on a sub-session will also stop the parent session.", false),
		wb.setting_number("debug.console.fontSize", "Controls the font size in pixels in the Debug Console.", 12, 6, 100),
		wb.setting_string("debug.console.fontFamily", "Controls the font family in the Debug Console.", "default"),
		wb.setting_number("debug.console.lineHeight", "Controls the line height in pixels in the Debug Console. Use 0 to compute the line height from the font size.", 0, 0, 200),
		wb.setting_bool("debug.console.wordWrap", "Controls if the lines should wrap in the Debug Console.", true),
		wb.setting_bool("debug.console.historySuggestions", "Controls if the Debug Console should suggest previously typed input.", true),
		wb.setting_bool("debug.console.collapseIdenticalLines", "Controls if the Debug Console should collapse identical lines and show a number of occurrences with a badge.", true),
		wb.setting_enum("debug.console.acceptSuggestionOnEnter", "Controls whether suggestions should be accepted on Enter in the Debug Console. Enter is also used to evaluate whatever is typed in the Debug Console.", "off", OFF_ON),
		wb.setting_number("debug.console.maximumLines", "Controls the maximum number of entries in the Debug Console.", 10000, 100, 100000),
		filters,
		launch,
		wb.setting_bool("debug.focusWindowOnBreak", "Controls whether the workbench window should be focused when the debugger breaks.", true),
		wb.setting_bool("debug.focusEditorOnBreak", "Controls whether the editor should be focused when the debugger breaks.", true),
		wb.setting_enum("debug.onTaskErrors", "Controls what to do when errors are encountered after running a preLaunchTask.", "prompt", TASK_ERRORS, TASK_ERRORS_TEXTS),
		wb.setting_bool("debug.showBreakpointsInOverviewRuler", "Controls whether breakpoints should be shown in the overview ruler.", false),
		wb.setting_enum("debug.breakpointsView.presentation", "Controls whether breakpoints are displayed in a tree view grouped by file, or as a flat list.", "list", PRESENTATION),
		wb.setting_bool("debug.showInlineBreakpointCandidates", "Controls whether inline breakpoints candidate decorations should be shown in the editor while debugging.", true),
		wb.setting_enum("debug.saveBeforeStart", "Controls what editors to save before starting a debug session.", "allEditorsInActiveGroup", SAVE, SAVE_TEXTS),
		wb.setting_enum("debug.confirmOnExit", "Controls whether to confirm when the window closes if there are active debug sessions.", "always", EXIT, EXIT_TEXTS),
		wb.setting_bool("debug.disassemblyView.showSourceCode", "Show Source Code in Disassembly View.", true),
		wb.setting_bool("debug.disassemblyView.closeOnEnd", "Controls whether the Disassembly View is automatically closed when its debug session ends.", true),
		wb.setting_enum("debug.autoExpandLazyVariables", "Controls whether variables that are lazily resolved, such as getters, are automatically resolved and expanded by the debugger.", "auto", LAZY, LAZY_TEXTS),
		wb.setting_bool("debug.enableStatusBarColor", "Color of the status bar when the debugger is active.", true),
		wb.setting_bool("debug.hideLauncherWhileDebugging", "Hide 'Start Debugging' control in title bar of 'Run and Debug' view while debugging is active. Only relevant when `#debug.toolBarLocation#` is not `docked`.", false),
		wb.setting_bool("debug.hideSlowPreLaunchWarning", "Hide the warning shown when a `preLaunchTask` has been running for a while.", false),
		program_setting("debug.adapters.lldb.path", "The path of lldb-dap, for C, C++, Objective-C, Odin, Rust, Swift and Zig. Empty: the one of Xcode, or one on the PATH."),
		program_setting("debug.adapters.python.path", "The path of a Python interpreter that has the module debugpy. It runs the adapter. Empty: debugpy-adapter or python3 on the PATH."),
		program_setting("debug.adapters.delve.path", "The path of dlv, for Go. Empty: the one on the PATH or in ~/go/bin."),
		program_setting("debug.adapters.javascript.server", "The path of dapDebugServer.js of js-debug, for JavaScript and TypeScript. Empty: a copy that is already installed."),
		program_setting("debug.adapters.javascript.node", "The path of the node that runs js-debug. Empty: the one on the PATH."),
		custom,
	}
	wb.register_settings("debug", "Debug", 20, list[:])
}

// ---- Colors

@(private)
STATUS_BACKGROUND :: "statusBar.debuggingBackground"
@(private)
STATUS_FOREGROUND :: "statusBar.debuggingForeground"
@(private)
STATUS_BORDER :: "statusBar.debuggingBorder"
@(private)
FOCUSED_LINE :: "editor.focusedStackFrameHighlightBackground"
@(private)
TOP_LINE :: "editor.stackFrameHighlightBackground"

@(private)
colors_register :: proc() {
	Defaults :: platform.Color_Defaults
	two :: proc(dark, light: string) -> Defaults {return {.Dark = dark, .Light = light, .High_Contrast_Dark = dark, .High_Contrast_Light = light}}
	r := platform.register_color
	r("debugToolBar.background", Defaults{.Dark = "#333333", .Light = "#F3F3F3", .High_Contrast_Dark = "#000000", .High_Contrast_Light = "#FFFFFF"}, "Debug toolbar background color.")
	r("debugToolBar.border", nil, "Debug toolbar border color.")
	green, blue, red := two("#89D185", "#388A34"), two("#75BEFF", "#007ACC"), two("#F48771", "#A1260D")
	r("debugIcon.startForeground", green, "Debug toolbar icon for start debugging.")
	r("debugIcon.pauseForeground", blue, "Debug toolbar icon for pause.")
	r("debugIcon.stopForeground", red, "Debug toolbar icon for stop.")
	r("debugIcon.disconnectForeground", red, "Debug toolbar icon for disconnect.")
	r("debugIcon.restartForeground", green, "Debug toolbar icon for restart.")
	r("debugIcon.stepOverForeground", blue, "Debug toolbar icon for step over.")
	r("debugIcon.stepIntoForeground", blue, "Debug toolbar icon for step into.")
	r("debugIcon.stepOutForeground", blue, "Debug toolbar icon for step over.")
	r("debugIcon.continueForeground", blue, "Debug toolbar icon for continue.")
	r("debugIcon.stepBackForeground", blue, "Debug toolbar icon for step back.")
	r("debugIcon.breakpointForeground", "#E51400", "Icon color for breakpoints.")
	r("debugIcon.breakpointDisabledForeground", "#848484", "Icon color for disabled breakpoints.")
	r("debugIcon.breakpointUnverifiedForeground", "#848484", "Icon color for unverified breakpoints.")
	r("debugIcon.breakpointCurrentStackframeForeground", two("#FFCC00", "#BE8700"), "Icon color for the current breakpoint stack frame.")
	r("debugIcon.breakpointStackframeForeground", "#89D185", "Icon color for all breakpoint stack frames.")
	F :: platform.FOREGROUND
	r("debugTokenExpression.name", Defaults{.Dark = "#c586c0", .Light = "#9b46b0", .High_Contrast_Dark = F, .High_Contrast_Light = F}, "Foreground color for the token names shown in the debug views (ie. the Variables or Watch view).")
	r("debugTokenExpression.type", Defaults{.Dark = "#4A90E2", .Light = "#4A90E2", .High_Contrast_Dark = F, .High_Contrast_Light = F}, "Foreground color for the token types shown in the debug views (ie. the Variables or Watch view).")
	r("debugTokenExpression.value", Defaults{.Dark = "#cccccc99", .Light = "#6c6c6ccc", .High_Contrast_Dark = F, .High_Contrast_Light = F}, "Foreground color for the token values shown in the debug views (ie. the Variables or Watch view).")
	r("debugTokenExpression.string", Defaults{.Dark = "#ce9178", .Light = "#a31515", .High_Contrast_Dark = "#f48771", .High_Contrast_Light = "#a31515"}, "Foreground color for strings in the debug views (ie. the Variables or Watch view).")
	r("debugTokenExpression.boolean", Defaults{.Dark = "#4e94ce", .Light = "#0000ff", .High_Contrast_Dark = "#75bdfe", .High_Contrast_Light = "#0000ff"}, "Foreground color for booleans in the debug views (ie. the Variables or Watch view).")
	r("debugTokenExpression.number", Defaults{.Dark = "#b5cea8", .Light = "#098658", .High_Contrast_Dark = "#89d185", .High_Contrast_Light = "#098658"}, "Foreground color for numbers in the debug views (ie. the Variables or Watch view).")
	r("debugTokenExpression.error", two("#f48771", "#e51400"), "Foreground color for expression errors in the debug views (ie. the Variables or Watch view) and for error logs shown in the debug console.")
	r("debugView.exceptionLabelForeground", Defaults{.Dark = F, .Light = "#FFF", .High_Contrast_Dark = F, .High_Contrast_Light = F}, "Foreground color for a label shown in the CALL STACK view when the debugger breaks on an exception.")
	r("debugView.exceptionLabelBackground", two("#6C2022", "#A31515"), "Background color for a label shown in the CALL STACK view when the debugger breaks on an exception.")
	r("debugView.stateLabelForeground", F, "Foreground color for a label in the CALL STACK view showing the current session's or thread's state.")
	r("debugView.stateLabelBackground", "#88888844", "Background color for a label in the CALL STACK view showing the current session's or thread's state.")
	r("debugView.valueChangedHighlight", "#569CD6", "Color used to highlight value changes in the debug views (ie. in the Variables view).")
	r("debugConsole.infoForeground", Defaults{.Dark = "editorInfo.foreground", .Light = "editorInfo.foreground", .High_Contrast_Dark = F, .High_Contrast_Light = F}, "Foreground color for info messages in debug REPL console.")
	r("debugConsole.warningForeground", Defaults{.Dark = "editorWarning.foreground", .Light = "editorWarning.foreground", .High_Contrast_Dark = "#008000", .High_Contrast_Light = "editorWarning.foreground"}, "Foreground color for warning messages in debug REPL console.")
	r("debugConsole.errorForeground", platform.ERROR_FOREGROUND, "Foreground color for error messages in debug REPL console.")
	r("debugConsole.sourceForeground", F, "Foreground color for source filenames in debug REPL console.")
	r("debugConsoleInputIcon.foreground", F, "Foreground color for debug console input marker icon.")
	r(STATUS_BACKGROUND, Defaults{.Dark = "#CC6633", .Light = "#CC6633", .High_Contrast_Dark = "#BA592C", .High_Contrast_Light = "#B5200D"}, "Status bar background color when a program is being debugged. The status bar is shown in the bottom of the window")
	r(STATUS_FOREGROUND, Defaults{.Dark = "statusBar.foreground", .Light = "statusBar.foreground", .High_Contrast_Dark = "statusBar.foreground", .High_Contrast_Light = "#FFFFFF"}, "Status bar foreground color when a program is being debugged. The status bar is shown in the bottom of the window")
	r(STATUS_BORDER, "statusBar.border", "Status bar border color separating to the sidebar and editor when a program is being debugged. The status bar is shown in the bottom of the window")
	r(TOP_LINE, Defaults{.Dark = "#ffff0033", .Light = "#ffff6673", .High_Contrast_Dark = "#ffff0033", .High_Contrast_Light = "#ffff6673"}, "Background color for the highlight of line at the top stack frame position.")
	r(FOCUSED_LINE, Defaults{.Dark = "#7abd7a4d", .Light = "#cee7ce73", .High_Contrast_Dark = "#7abd7a4d", .High_Contrast_Light = "#cee7ce73"}, "Background color for the highlight of line at focused stack frame position.")
	r("editor.inlineValuesForeground", Defaults{.Dark = "#ffffff80", .Light = "#00000080", .High_Contrast_Dark = "#ffffff80", .High_Contrast_Light = "#00000080"}, "Color for the debug inline value text.")
	r("editor.inlineValuesBackground", "#ffc80033", "Color for the debug inline value background.")
	r("debugExceptionWidget.border", "#a31515", "Exception widget border color.")
	r("debugExceptionWidget.background", Defaults{.Dark = "#420b0d", .Light = "#f1dfde", .High_Contrast_Dark = "#420b0d", .High_Contrast_Light = "#f1dfde"}, "Exception widget background color.")
}
