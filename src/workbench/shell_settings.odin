// The settings of the shell. Names, texts and defaults follow vscode/src/vs/workbench/browser/workbench.contribution.ts and
// vscode/src/vs/workbench/electron-browser/desktop.contribution.ts (MIT).
package workbench

import "hc:base"
import "hc:platform"

// For the tables of the features as well. `values` and `texts` must live until shutdown.
setting_bool :: proc(key, description: string, default: bool, scope: Maybe(platform.Configuration_Scope) = nil) -> Setting {
	return {key, {type = {.Boolean}, description = description, default = default, scope = scope}}
}
setting_string :: proc(key, description: string, default := "", scope: Maybe(platform.Configuration_Scope) = nil) -> Setting {
	return {key, {type = {.String}, description = description, default = default, scope = scope}}
}
setting_number :: proc(key, description: string, default: f64, minimum: Maybe(f64) = nil, maximum: Maybe(f64) = nil, scope: Maybe(platform.Configuration_Scope) = nil) -> Setting {
	return {key, {type = {.Number}, description = description, default = default, minimum = minimum, maximum = maximum, scope = scope}}
}
setting_enum :: proc(key, description, default: string, values: []base.Js_Value, texts: []string = nil, scope: Maybe(platform.Configuration_Scope) = nil) -> Setting {
	return {key, {type = {.String}, description = description, default = default, enum_ = values, enum_descriptions = texts, scope = scope}}
}

@(private = "file")
LEFT_RIGHT := [?]base.Js_Value{"left", "right"}
@(private = "file")
PANEL_SIDES := [?]base.Js_Value{"left", "bottom", "right", "top"}
@(private = "file")
ACTIVITY_BAR := [?]base.Js_Value{"default", "hidden"}
@(private = "file")
ACTIVITY_BAR_TEXTS := [?]string{"Show the activity bar beside the primary side bar.", "Hide the activity bar."}
@(private = "file")
ICON_CLICK := [?]base.Js_Value{"toggle", "focus"}
@(private = "file")
ICON_CLICK_TEXTS := [?]string{"Hide the primary side bar if the clicked item is already visible.", "Focus the primary side bar if the clicked item is already visible."}
@(private = "file")
DIALOG_STYLES := [?]base.Js_Value{"native", "custom"}
@(private = "file")
RESTORE := [?]base.Js_Value{"preserve", "all", "folders", "one", "none"}
@(private = "file")
RESTORE_TEXTS := [?]string {
	"Always reopen all windows. A folder or file from the command line opens in addition.",
	"Reopen all windows unless a folder or file is opened, for example from the command line.",
	"Reopen all windows that had a folder or workspace, unless a folder or file is opened.",
	"Reopen the last active window, unless a folder or file is opened.",
	"Never reopen a window.",
}
@(private = "file")
OPEN_IN_NEW := [?]base.Js_Value{"on", "off", "default"}
@(private = "file")
TABS := [?]base.Js_Value{"multiple", "single", "none"}
@(private = "file")
TRUST_PROMPT := [?]base.Js_Value{"always", "once", "never"}
@(private = "file")
TRUST_PROMPT_TEXTS := [?]string{"Ask for trust every time an untrusted folder is opened.", "Ask for trust the first time an untrusted folder is opened.", "Do not ask for trust when an untrusted folder is opened."}
@(private = "file")
UNTRUSTED_FILES := [?]base.Js_Value{"prompt", "open", "newWindow"}
@(private = "file")
UNTRUSTED_FILES_TEXTS := [?]string{"Ask how to handle untrusted files.", "Always allow untrusted files in a trusted folder without asking.", "Always open untrusted files in a separate window in Restricted Mode."}

@(private = "file")
REDUCE_MOTION := [?]base.Js_Value{"on", "off", "auto"}
@(private = "file")
REDUCE_MOTION_TEXTS := [?]string{"Always render with reduced motion.", "Do not render with reduced motion.", "Render with reduced motion based on the settings of the system."}

@(private)
register_shell_settings :: proc() {
	// Whoever changes how the window looks can hide what it says, so colours are the user's alone, like the themes
	customizations := Setting{"workbench.colorCustomizations", {
		type = {.Object}, default = base.js_object_create(sh_heap()), scope = .Application,
		description = "Overrides colors from the currently selected color theme: color ids with \"#rrggbb\" or \"#rrggbbaa\". Colors in \"[Theme Name]\": {...} count for that theme only; the name may contain *. \"default\" takes a color out of the theme.",
	}}
	// theme_list_set gives the settings of the themes their values
	register_settings("workbench", "Workbench", 7, {
		setting_bool("workbench.statusBar.visible", "Controls the visibility of the status bar at the bottom of the workbench.", true),
		setting_enum("workbench.activityBar.location", "Controls the location of the activity bar.", "default", ACTIVITY_BAR[:], ACTIVITY_BAR_TEXTS[:]),
		setting_enum("workbench.activityBar.iconClickBehavior", "Controls the behavior of clicking an icon in the activity bar.", "toggle", ICON_CLICK[:], ICON_CLICK_TEXTS[:]),
		setting_enum("workbench.sideBar.location", "Controls the location of the primary side bar and the activity bar. The secondary side bar shows on the opposite side.", "left", LEFT_RIGHT[:]),
		setting_enum("workbench.panel.defaultLocation", "Controls the location of the panel (Terminal, Problems, Output) in a new window.", "bottom", PANEL_SIDES[:]),
		setting_bool("workbench.layoutControl.enabled", "Controls whether the layout controls show in the title bar.", true),
		setting_bool("workbench.shadows", "Controls whether parts cast shadows on each other.", true),
		setting_bool("workbench.tips.enabled", "When enabled, shows the most useful commands when no editor is open.", true),
		setting_enum("workbench.colorTheme", "Specifies the color theme. Only used when window.autoDetectColorScheme is off.", DEFAULT_DARK_THEME, nil, scope = .Application),
		setting_enum("workbench.preferredDarkColorTheme", "Specifies the color theme when the system is in dark mode and window.autoDetectColorScheme is on.", DEFAULT_DARK_THEME, nil, scope = .Application),
		setting_enum("workbench.preferredLightColorTheme", "Specifies the color theme when the system is in light mode and window.autoDetectColorScheme is on.", DEFAULT_LIGHT_THEME, nil, scope = .Application),
		setting_enum("workbench.iconTheme", "Specifies the theme for the icons of files and folders.", ICON_THEME_BUILT_IN, nil, scope = .Application),
		customizations,
		setting_enum("workbench.reduceMotion", "Controls whether the workbench should render with fewer animations.", "auto", REDUCE_MOTION[:], REDUCE_MOTION_TEXTS[:], .Application),
	})
	register_settings("window", "Window", 8, {
		setting_string("window.title", "Controls the window title based on the active editor and the folder. Variables: ${activeEditorShort}, ${activeEditorMedium}, ${activeEditorLong}, ${activeFolderShort}, ${activeFolderMedium}, ${activeFolderLong}, ${folderName}, ${folderPath}, ${rootName}, ${rootPath}, ${appName}, ${dirty}, ${separator}.", DEFAULT_WINDOW_TITLE),
		setting_string("window.titleSeparator", "Separator used by window.title.", DEFAULT_WINDOW_TITLE_SEPARATOR),
		setting_bool("window.commandCenter", "Show the command center in the title bar.", true),
		setting_enum("window.dialogStyle", "Adjust the appearance of dialogs.", "native", DIALOG_STYLES[:], scope = .Application),
		setting_enum("window.restoreWindows", "Controls how windows and editors are restored after starting.", "all", RESTORE[:], RESTORE_TEXTS[:], .Application),
		setting_enum("window.openFilesInNewWindow", "Controls whether files should open in a new window when they come from the command line or the Finder.", "off", OPEN_IN_NEW[:], scope = .Application),
		setting_enum("window.openFoldersInNewWindow", "Controls whether folders should open in a new window or replace the last active window.", "default", OPEN_IN_NEW[:], scope = .Application),
		setting_bool("window.closeWhenEmpty", "Controls whether closing the last editor should also close the window. This setting only applies to windows that do not show folders.", false, .Application),
		setting_bool("window.confirmSaveUntitledWorkspace", "Controls whether closing a window with an untitled workspace asks to save the workspace. Without the question the workspace is discarded.", true, .Application),
		setting_number("window.zoomLevel", "Adjust the zoom level of all windows. Each step is 20% larger or smaller; fractions are allowed.", 0, -8, 8),
		setting_bool("window.autoDetectColorScheme", "Follow the light or dark mode of the system with the preferred color themes.", true, .Application),
		setting_bool("window.autoDetectHighContrast", "Use stronger contrast if the system asks for it.", true, .Application),
	})
	register_settings("zenMode", "Zen Mode", 9, {
		setting_bool("zenMode.fullScreen", "Controls whether turning on Zen Mode also puts the window into full screen mode.", true),
		setting_bool("zenMode.centerLayout", "Controls whether turning on Zen Mode also centers the layout.", true),
		setting_enum("zenMode.showTabs", "Controls whether Zen Mode shows multiple editor tabs, a single one, or hides the title area.", "multiple", TABS[:]),
		setting_bool("zenMode.hideStatusBar", "Controls whether turning on Zen Mode also hides the status bar.", true),
		setting_bool("zenMode.hideActivityBar", "Controls whether turning on Zen Mode also hides the activity bar.", true),
		setting_bool("zenMode.hideLineNumbers", "Controls whether turning on Zen Mode also hides the line numbers.", true),
		setting_bool("zenMode.restore", "Controls whether a window should restore to Zen Mode if it was closed in Zen Mode.", true),
		setting_bool("zenMode.silentNotifications", "Controls whether notifications stay silent in Zen Mode, except for errors.", true),
	})
	// Of the user alone: a folder must not be able to trust itself
	register_settings("security", "Security", 10, {
		setting_bool("security.workspace.trust.enabled", "Controls whether Workspace Trust is enabled.", true, .Application),
		setting_enum("security.workspace.trust.startupPrompt", "Controls when the question about trust shows.", "once", TRUST_PROMPT[:], TRUST_PROMPT_TEXTS[:], .Application),
		setting_bool("security.workspace.trust.emptyWindow", "Controls whether a window without a folder is trusted.", true, .Application),
		setting_enum("security.workspace.trust.untrustedFiles", "Controls how to open files from outside the folder in a trusted window.", "prompt", UNTRUSTED_FILES[:], UNTRUSTED_FILES_TEXTS[:], .Application),
	})
}
