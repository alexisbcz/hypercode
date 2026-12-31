// Written for Hypercode; names, texts and defaults follow
// vscode/src/vs/workbench/contrib/terminal/common/terminalConfiguration.ts and terminalPlatformConfiguration.ts (MIT)
package wb_terminal

import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:ghostty"
import "hc:platform"
import "hc:terminal"
import tui "hc:terminal_ui"
import wb "hc:workbench"

@(private)
PREFIX :: "terminal.integrated."

// What all terminals of a window share. Strings live in Terminals.settings_arena.
@(private)
Settings :: struct {
	view:         tui.View_Settings,
	session:      terminal.Settings,
	font:         tui.Font_Options,
	panel_family: string,
	scrollback:   int,
	tabs_enabled: bool,
}

@(private = "file")
HIDE_TABS := [?]base.Js_Value{"never", "singleTerminal", "singleGroup"}
@(private = "file")
HIDE_TABS_TEXTS := [?]string{"Never hide the terminal tabs view", "Hide the terminal tabs view when there is only a single terminal opened", "Hide the terminal tabs view when there is only a single terminal group opened"}
@(private = "file")
SHOW_TERMINAL := [?]base.Js_Value{"always", "singleTerminal", "singleTerminalOrNarrow", "never"}
@(private = "file")
TABS_LOCATIONS := [?]base.Js_Value{"left", "right"}
@(private = "file")
FOCUS_MODES := [?]base.Js_Value{"singleClick", "doubleClick"}
@(private = "file")
LOCATIONS := [?]base.Js_Value{"editor", "view"}
@(private = "file")
PASTE_WARNINGS := [?]base.Js_Value{"auto", "always", "never"}
@(private = "file")
PASTE_TEXTS := [?]string{"Ask unless the program in the terminal supports bracketed paste.", "Always ask if the text contains a new line.", "Never ask."}
@(private = "file")
CURSORS := [?]base.Js_Value{"block", "line", "underline"}
@(private = "file")
RIGHT_CLICKS := [?]base.Js_Value{"default", "copyPaste", "paste", "selectWord", "nothing"}
@(private = "file")
RIGHT_CLICK_TEXTS := [?]string{"Show the context menu.", "Copy when there is a selection, otherwise paste.", "Paste on right click.", "Select the word under the cursor and show the context menu.", "Do nothing and pass the event to the terminal."}
@(private = "file")
MIDDLE_CLICKS := [?]base.Js_Value{"default", "paste"}
@(private = "file")
CONFIRM_EXITS := [?]base.Js_Value{"never", "always", "hasChildProcesses"}
@(private = "file")
CONFIRM_EXIT_TEXTS := [?]string{"Never confirm.", "Always confirm if there are terminals.", "Confirm if there are any terminals that have child processes."}
@(private = "file")
CONFIRM_KILLS := [?]base.Js_Value{"never", "editor", "panel", "always"}
@(private = "file")
CONFIRM_KILL_TEXTS := [?]string{"Never confirm.", "Confirm if the terminal is in the editor.", "Confirm if the terminal is in the panel.", "Confirm if the terminal is either in the editor or panel."}
@(private = "file")
SPLIT_CWDS := [?]base.Js_Value{"workspaceRoot", "initial", "inherited"}
@(private = "file")
SPLIT_CWD_TEXTS := [?]string{"A new split terminal uses the workspace root. In a multi-root workspace a choice of the root folder is offered.", "A new split terminal uses the directory that the parent terminal started with.", "A new split terminal uses the directory of the parent terminal."}
@(private = "file")
REVIVE := [?]base.Js_Value{"onExit", "onExitAndWindowClose", "never"}
@(private = "file")
REVIVE_TEXTS := [?]string{"Bring terminals back after the application quits.", "Bring terminals back after the application quits or their window closes.", "Never bring terminals back."}
@(private = "file")
HIDE_ON_STARTUP := [?]base.Js_Value{"never", "whenEmpty", "always"}
@(private = "file")
DECORATIONS := [?]base.Js_Value{"both", "gutter", "overviewRuler", "never"}
@(private = "file")
FILE_LINKS := [?]base.Js_Value{"off", "on", "notRemote"}
@(private = "file")
CLIPBOARD_WRITES := [?]base.Js_Value{"allow", "ask", "deny"}
@(private = "file")
CLIPBOARD_READS := [?]base.Js_Value{"ask", "deny"}

@(private = "file")
IGNORED_PROCESSES := [?]string{"starship", "oh-my-posh", "bash", "zsh", "fish", "tmux"}
@(private = "file")
STICKY_IGNORED := [?]string{"clear", "cls", "clear-host", "copilot", "claude", "codex", "gemini"}
@(private = "file")
LINK_SCHEMES := [?]string{"file", "http", "https", "mailto", "vscode", "vscode-insiders", "hypercode"}
@(private)
DEFAULT_SEPARATORS :: " ()[]{}',\"`─‘’“”|"

@(private = "file")
string_array :: proc(items: []string) -> base.Js_Value {
	a := base.js_array_create(wb.sh_heap())
	for s in items do append(&a.items, base.Js_Value(s))
	return a
}

@(private)
register_terminal_settings :: proc() {
	list :: proc(key, description: string, default: base.Js_Value, scope: Maybe(platform.Configuration_Scope) = nil, restricted := false) -> wb.Setting {
		return {key, {type = {.Array}, description = description, default = default, scope = scope, restricted = restricted}}
	}
	object :: proc(key, description: string, default: base.Js_Value, scope: Maybe(platform.Configuration_Scope) = nil) -> wb.Setting {
		return {key, {type = {.Object, .Null}, description = description, default = default, scope = scope, restricted = true}}
	}
	restricted_bool :: proc(key, description: string, default: bool) -> wb.Setting {
		s := wb.setting_bool(key, description, default, .Application)
		s.schema.restricted = true
		return s
	}
	cwd := wb.setting_string(PREFIX + "cwd", "An explicit start path where the terminal will be launched, this is used as the current working directory (cwd) for the shell process. This may be particularly useful in workspace settings if the root directory is not a convenient cwd.", "", .Resource)
	cwd.schema.restricted = true
	default_profile := wb.Setting{PREFIX + "defaultProfile." + OS_KEY, {type = {.String, .Null}, description = "The default terminal profile. Without one the login shell of the user starts.", default = base.Js_Null{}, restricted = true}}
	clipboard_write := wb.setting_enum(PREFIX + "clipboardWrite", "Controls whether programs in the terminal can write to the clipboard with escape sequences (OSC 52).", "allow", CLIPBOARD_WRITES[:], scope = .Application)
	clipboard_write.schema.restricted = true
	clipboard_read := wb.setting_enum(PREFIX + "clipboardRead", "Controls whether programs in the terminal can ask to read the clipboard with escape sequences (OSC 52). They never read it without your consent.", "ask", CLIPBOARD_READS[:], scope = .Application)
	clipboard_read.schema.restricted = true
	font_size: f64 = 12 when ODIN_OS == .Darwin else 14

	wb.register_settings("terminal", "Integrated Terminal", 100, {
		wb.setting_bool(PREFIX + "sendKeybindingsToShell", "Dispatches most keybindings to the terminal instead of the workbench, overriding commandsToSkipShell, which can be used alternatively for fine tuning.", false),
		wb.setting_string(PREFIX + "tabs.defaultColor", "A theme color ID to associate with terminal icons by default, such as terminal.ansiRed.", ""),
		wb.setting_string(PREFIX + "tabs.defaultIcon", "A codicon ID to associate with terminal icons by default.", "terminal"),
		wb.setting_bool(PREFIX + "tabs.enabled", "Controls whether terminal tabs display as a list to the side of the terminal. When this is disabled a dropdown will display instead.", true),
		wb.setting_bool(PREFIX + "tabs.enableAnimation", "Controls whether terminal tab statuses support animation (eg. in progress tasks).", true),
		wb.setting_enum(PREFIX + "tabs.hideCondition", "Controls whether the terminal tabs view will hide under certain conditions.", "singleTerminal", HIDE_TABS[:], HIDE_TABS_TEXTS[:]),
		wb.setting_enum(PREFIX + "tabs.showActiveTerminal", "Shows the active terminal information in the view. This is particularly useful when the title within the tabs isn't visible.", "singleTerminalOrNarrow", SHOW_TERMINAL[:]),
		wb.setting_enum(PREFIX + "tabs.showActions", "Controls whether terminal split and kill buttons are displayed next to the new terminal button.", "singleTerminalOrNarrow", SHOW_TERMINAL[:]),
		wb.setting_enum(PREFIX + "tabs.location", "Controls the location of the terminal tabs, either to the left or right of the actual terminals.", "right", TABS_LOCATIONS[:]),
		wb.setting_enum(PREFIX + "tabs.focusMode", "Controls whether focusing the terminal of a tab happens on double or single click.", "doubleClick", FOCUS_MODES[:]),
		wb.setting_string(PREFIX + "tabs.title", "Controls the terminal title. Variables: ${cwd}, ${cwdFolder}, ${workspaceFolder}, ${workspaceFolderName}, ${local}, ${process}, ${progress}, ${separator}, ${sequence}, ${task}, ${shellType}, ${shellCommand}, ${shellPromptInput}.", terminal.DEFAULT_TITLE_TEMPLATE),
		wb.setting_string(PREFIX + "tabs.description", "Controls the terminal description, which appears to the right of the title. It takes the variables of terminal.integrated.tabs.title.", terminal.DEFAULT_DESCRIPTION_TEMPLATE),
		wb.setting_string(PREFIX + "tabs.separator", "Separator used by terminal.integrated.tabs.title and terminal.integrated.tabs.description.", " - "),
		wb.setting_enum(PREFIX + "defaultLocation", "Controls where newly created terminals will appear.", "view", LOCATIONS[:]),
		wb.Setting{PREFIX + "macOptionIsMeta", {type = {.Boolean, .String}, description = "Controls whether to treat the option key as the meta key in the terminal on macOS: true, false, or \"left\" or \"right\" for one of the two keys.", default = false}},
		wb.setting_bool(PREFIX + "altClickMovesCursor", "If enabled, alt/option + click will reposition the prompt cursor to underneath the mouse when editor.multiCursorModifier is set to 'alt' (the default value). This may not work reliably depending on your shell.", true),
		wb.setting_bool(PREFIX + "copyOnSelection", "Controls whether text selected in the terminal will be copied to the clipboard.", false),
		wb.setting_enum(PREFIX + "enableMultiLinePasteWarning", "Controls whether to show a warning dialog when pasting multiple lines into the terminal.", "auto", PASTE_WARNINGS[:], PASTE_TEXTS[:]),
		clipboard_write,
		clipboard_read,
		wb.setting_bool(PREFIX + "drawBoldTextInBrightColors", "Controls whether bold text in the terminal will always use the \"bright\" ANSI color variant.", true),
		wb.setting_string(PREFIX + "fontFamily", "Controls the font family of the terminal. Defaults to the font family of the editor.", ""),
		wb.setting_bool(PREFIX + "fontLigatures.enabled", "Controls whether font ligatures are enabled in the terminal. Ligatures will only work if the configured font supports them.", false),
		wb.setting_string(PREFIX + "fontLigatures.featureSettings", "Controls what font feature settings are used when ligatures are enabled, in the format of the font-feature-settings CSS property.", "\"calt\" on"),
		wb.setting_number(PREFIX + "fontSize", "Controls the font size in pixels of the terminal.", font_size, 6, 100),
		wb.setting_number(PREFIX + "letterSpacing", "Controls the letter spacing of the terminal. This is an integer value which represents the number of additional pixels to add between characters.", 0, -5),
		wb.setting_number(PREFIX + "lineHeight", "Controls the line height of the terminal. This number is multiplied by the terminal font size to get the actual line-height in pixels.", 1, 1),
		wb.setting_number(PREFIX + "minimumContrastRatio", "When set, the foreground color of each cell will change to try meet the contrast ratio specified. 1: do nothing; 4.5: WCAG AA compliance; 7: WCAG AAA compliance; 21: white on black or black on white.", 4.5, 1, 21),
		wb.setting_number(PREFIX + "fastScrollSensitivity", "Scrolling speed multiplier when pressing Alt.", 5),
		wb.setting_number(PREFIX + "mouseWheelScrollSensitivity", "A multiplier to be used on the deltaY of mouse wheel scroll events.", 1),
		wb.setting_bool(PREFIX + "mouseWheelZoom", "Zoom the font of the terminal when using the mouse wheel and holding Cmd.", false),
		wb.setting_number(PREFIX + "bellDuration", "The number of milliseconds to show the bell within a terminal tab when triggered.", 1000),
		wb.setting_bool(PREFIX + "enableBell", "Controls whether the terminal rings an audible bell.", false),
		wb.setting_bool(PREFIX + "enableVisualBell", "Controls whether the visual terminal bell is enabled. This shows up next to the terminal's name.", false),
		wb.Setting{PREFIX + "fontWeight", {type = {.String, .Number}, description = "The font weight to use within the terminal for non-bold text. Accepts \"normal\" and \"bold\" keywords or numbers between 1 and 1000.", default = "normal"}},
		wb.Setting{PREFIX + "fontWeightBold", {type = {.String, .Number}, description = "The font weight to use within the terminal for bold text. Accepts \"normal\" and \"bold\" keywords or numbers between 1 and 1000.", default = "bold"}},
		wb.setting_bool(PREFIX + "cursorBlinking", "Controls whether the terminal cursor blinks.", false),
		wb.setting_bool(PREFIX + "textBlinking", "Controls whether text blinking is enabled in the terminal.", false),
		wb.setting_enum(PREFIX + "cursorStyle", "Controls the style of terminal cursor when the terminal is focused.", "block", CURSORS[:]),
		wb.setting_number(PREFIX + "cursorWidth", "Controls the width of the cursor when terminal.integrated.cursorStyle is set to line.", 1, 1),
		wb.setting_number(PREFIX + "scrollback", "Controls the maximum number of lines the terminal keeps in its buffer. New terminals use a changed value.", 1000, 0),
		wb.setting_enum(PREFIX + "rightClickBehavior", "Controls how terminal reacts to right click.", "selectWord" when ODIN_OS == .Darwin else "default", RIGHT_CLICKS[:], RIGHT_CLICK_TEXTS[:]),
		wb.setting_enum(PREFIX + "middleClickBehavior", "Controls how terminal reacts to middle click.", "default", MIDDLE_CLICKS[:]),
		cwd,
		wb.setting_enum(PREFIX + "confirmOnExit", "Controls whether to confirm when the window closes if there are active terminal sessions.", "hasChildProcesses", CONFIRM_EXITS[:], CONFIRM_EXIT_TEXTS[:]),
		wb.setting_enum(PREFIX + "confirmOnKill", "Controls whether to confirm killing terminals when they have child processes.", "always", CONFIRM_KILLS[:], CONFIRM_KILL_TEXTS[:]),
		list(PREFIX + "confirmIgnoreProcesses", "A set of process names to ignore when using terminal.integrated.confirmOnKill and terminal.integrated.confirmOnExit.", string_array(IGNORED_PROCESSES[:])),
		list(PREFIX + "commandsToSkipShell", "A set of command IDs whose keybindings will not be sent to the shell but instead always be handled by the workbench. A leading - removes one of the default commands.", string_array(nil)),
		wb.setting_bool(PREFIX + "allowChords", "Whether or not to allow chord keybindings in the terminal. Note that when this is true and the keystroke results in a chord it will bypass terminal.integrated.commandsToSkipShell.", true),
		object(PREFIX + "env." + OS_KEY, "Object with environment variables that will be added to the process to be used by the terminal. Set to null to delete the environment variable.", base.js_object_create(wb.sh_heap())),
		wb.Setting{PREFIX + "inheritEnv", {type = {.Boolean}, description = "Whether new shells should inherit the environment of your login shell.", default = true, scope = .Application, restricted = true}},
		object(PREFIX + "profiles." + OS_KEY, "A set of terminal profile customizations which allows adding, removing or changing how terminals are launched. Profiles are made up of a path, optional arguments and other presentation options. Set a profile to null to remove it.", default_profiles(), .Window),
		object(PREFIX + "automationProfile." + OS_KEY, "The terminal profile to use for automation-related terminal usage like tasks and debug.", base.Js_Null{}, .Window),
		default_profile,
		wb.setting_bool(PREFIX + "showExitAlert", "Controls whether to show the alert \"The terminal process terminated with exit code\" when exit code is non-zero.", true),
		wb.setting_enum(PREFIX + "splitCwd", "Controls the working directory a split terminal starts with.", "inherited", SPLIT_CWDS[:], SPLIT_CWD_TEXTS[:]),
		wb.setting_string(PREFIX + "wordSeparators", "A string containing all characters to be considered word separators when double-clicking to select word in the terminal.", DEFAULT_SEPARATORS),
		wb.setting_enum(PREFIX + "enableFileLinks", "Whether to enable file links in terminals. Links can be slow when working on a network drive in particular because each file link is verified against the file system. New terminals use a changed value.", "on", FILE_LINKS[:]),
		list(PREFIX + "allowedLinkSchemes", "An array of strings containing the URI schemes that the terminal is allowed to open links for. By default, only a small subset of possible schemes are allowed for security reasons.", string_array(LINK_SCHEMES[:]), .Application, true),
		wb.setting_bool(PREFIX + "enablePersistentSessions", "Bring back terminals, their layout and their scrollback after a restart.", true),
		wb.setting_enum(PREFIX + "persistentSessionReviveProcess", "Controls when terminals are brought back in a new session. Their contents are restored and new processes start.", "onExit", REVIVE[:], REVIVE_TEXTS[:]),
		wb.setting_number(PREFIX + "persistentSessionScrollback", "Controls the maximum amount of lines that will be restored when bringing a terminal back.", 100, 0),
		wb.setting_enum(PREFIX + "hideOnStartup", "Whether to hide the terminal view on startup, avoiding creating a terminal when there are no persistent sessions.", "never", HIDE_ON_STARTUP[:]),
		wb.setting_bool(PREFIX + "hideOnLastClosed", "Whether to hide the terminal view when the last terminal is closed.", true),
		wb.setting_bool(PREFIX + "shellIntegration.enabled", "Determines whether or not shell integration is auto-injected to support features like enhanced command tracking and current working directory detection.", true),
		wb.setting_enum(PREFIX + "shellIntegration.decorationsEnabled", "When shell integration is enabled, adds a decoration for each command.", "both", DECORATIONS[:]),
		wb.setting_number(PREFIX + "shellIntegration.history", "Controls the number of recently used commands to keep in the terminal command history. Set to 0 to disable terminal command history.", 100, 0),
		restricted_bool(PREFIX + "allowInUntrustedWorkspace", "Controls whether terminals may start in an untrusted workspace. Files in it, such as the configuration of version managers, can make a shell run code.", false),
		wb.setting_bool(PREFIX + "stickyScroll.enabled", "Shows the current command at the top of the terminal. This feature requires shell integration to be activated.", true),
		wb.setting_number(PREFIX + "stickyScroll.maxLineCount", "Defines the maximum number of sticky lines to show. Sticky scroll lines will never exceed 40% of the viewport regardless of this setting.", 5, 1, 10),
		list(PREFIX + "stickyScroll.ignoredCommands", "A list of commands that should not trigger sticky scroll. New terminals use a changed value.", string_array(STICKY_IGNORED[:])),
		wb.setting_bool(PREFIX + "rescaleOverlappingGlyphs", "Whether to rescale glyphs horizontally that are a single cell wide but have glyphs that would overlap following cell(s).", true),
		wb.setting_bool(PREFIX + "customGlyphs", "Whether to draw custom glyphs for block element and box drawing characters instead of using the font.", true),
		wb.setting_bool(PREFIX + "enableImages", "Enables image support in the terminal (Kitty graphics protocol).", true),
	})
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
font_weight :: proc(value: string, fallback: int) -> int {
	switch value {
	case "normal": return 400
	case "bold": return 700
	}
	n := 0
	for r in value {
		if r < '0' || r > '9' do return fallback
		n = n * 10 + int(r - '0')
	}
	return clamp(n, 1, 1000) if n > 0 else fallback
}

// "Menlo, 'Fira Code', monospace" as a list.
@(private = "file")
font_families :: proc(value: string, allocator: mem.Allocator) -> []string {
	out := make([dynamic]string, allocator)
	rest := value
	for part in strings.split_iterator(&rest, ",") {
		name := strings.trim(strings.trim_space(part), "\"'")
		if name == "" || name == "monospace" do continue
		append(&out, strings.clone(name, allocator))
	}
	return out[:]
}

// Reads all settings that the views and sessions have.
@(private)
settings_read :: proc(t: ^Terminals) {
	w := t.w
	arena := mem.dynamic_arena_allocator(&t.settings_arena)
	s := &t.settings
	s.tabs_enabled = wb.sh_bool(w, PREFIX + "tabs.enabled", true)
	s.scrollback = int(wb.sh_number(w, PREFIX + "scrollback", 1000))
	if s.scrollback <= 0 do s.scrollback = -1 // 0 means the default to the session

	v := tui.default_view_settings()
	v.cursor_width = f32(wb.sh_number(w, PREFIX + "cursorWidth", 1))
	v.text_blinking = wb.sh_bool(w, PREFIX + "textBlinking")
	v.bell = .Audible if wb.sh_bool(w, PREFIX + "enableBell") else .None
	switch wb.sh_string(w, PREFIX + "shellIntegration.decorationsEnabled", "both") {
	case "gutter": v.decorations = .Gutter
	case "overviewRuler": v.decorations = .Overview_Ruler
	case "never": v.decorations = .Never
	case: v.decorations = .Both
	}
	v.sticky_scroll = wb.sh_bool(w, PREFIX + "stickyScroll.enabled", true)
	v.sticky_max_lines = clamp(int(wb.sh_number(w, PREFIX + "stickyScroll.maxLineCount", 5)), 1, 10)
	ignored := js_strings(platform.configuration_service_get_value(w.services.configuration, PREFIX + "stickyScroll.ignoredCommands"))
	if !slice.equal(ignored, s.view.sticky_ignored_commands) {
		copied := make([]string, len(ignored), arena)
		for text, i in ignored do copied[i] = strings.clone(text, arena)
		v.sticky_ignored_commands = copied
	} else do v.sticky_ignored_commands = s.view.sticky_ignored_commands
	switch wb.sh_string(w, PREFIX + "enableMultiLinePasteWarning", "auto") {
	case "always": v.paste_warning = .Always
	case "never": v.paste_warning = .Never
	case: v.paste_warning = .Auto
	}
	switch wb.sh_string(w, PREFIX + "rightClickBehavior", "default") {
	case "copyPaste": v.right_click = .Copy_Paste
	case "paste": v.right_click = .Paste
	case "selectWord": v.right_click = .Select_Word
	case "nothing": v.right_click = .Nothing
	case: v.right_click = .Default
	}
	v.middle_click_pastes = wb.sh_string(w, PREFIX + "middleClickBehavior") == "paste"
	v.copy_on_selection = wb.sh_bool(w, PREFIX + "copyOnSelection")
	v.links_open_with_alt = wb.sh_string(w, "editor.multiCursorModifier") == "ctrlCmd"
	v.hover_delay = wb.sh_number(w, "workbench.hover.delay", v.hover_delay)
	v.no_key_bindings = true
	v.screen_reader = platform.context_key_service_get_context_key_value(w.services.context_keys, "accessibilityModeEnabled").(bool) or_else false
	s.view = v

	e := terminal.default_settings()
	e.option_as_meta = .False
	#partial switch value in platform.configuration_service_get_value(w.services.configuration, PREFIX + "macOptionIsMeta") {
	case bool: if value do e.option_as_meta = .True
	case string: if value == "left" do e.option_as_meta = .Left
		else if value == "right" do e.option_as_meta = .Right
	}
	separators := wb.sh_string(w, PREFIX + "wordSeparators", DEFAULT_SEPARATORS)
	e.word_separators = s.session.word_separators if separators == s.session.word_separators else strings.clone(separators, arena)
	e.scroll_sensitivity = f32(wb.sh_number(w, PREFIX + "mouseWheelScrollSensitivity", 1))
	e.fast_scroll_sensitivity = f32(wb.sh_number(w, PREFIX + "fastScrollSensitivity", 5))
	e.alt_click_moves_cursor = wb.sh_bool(w, PREFIX + "altClickMovesCursor", true) && wb.sh_string(w, "editor.multiCursorModifier", "alt") == "alt"
	switch wb.sh_string(w, PREFIX + "cursorStyle", "block") {
	case "line": e.cursor_style = .Bar
	case "underline": e.cursor_style = .Underline
	case: e.cursor_style = ghostty.Cursor_Style.Block
	}
	e.cursor_blink = wb.sh_bool(w, PREFIX + "cursorBlinking")
	e.bold_is_bright = wb.sh_bool(w, PREFIX + "drawBoldTextInBrightColors", true)
	e.minimum_contrast = f32(wb.sh_number(w, PREFIX + "minimumContrastRatio", 4.5))
	e.enable_images = wb.sh_bool(w, PREFIX + "enableImages", true)
	e.title_reports = false
	s.session = e

	f := tui.default_font_options()
	family := wb.sh_string(w, PREFIX + "fontFamily")
	if family == "" do family = wb.sh_string(w, "editor.fontFamily")
	if family == s.panel_family && len(s.font.families) > 0 do f.families = s.font.families
	else {
		s.panel_family = strings.clone(family, arena)
		f.families = font_families(family, arena)
		if len(f.families) == 0 do f.families = tui.default_font_options().families
	}
	f.size = f32(clamp(wb.sh_number(w, PREFIX + "fontSize", f64(f.size)), 6, 100))
	f.line_height = f32(math.max(wb.sh_number(w, PREFIX + "lineHeight", 1), 1))
	f.letter_spacing = f32(math.max(wb.sh_number(w, PREFIX + "letterSpacing", 0), -5))
	f.weight = font_weight(weight_text(w, PREFIX + "fontWeight"), 400)
	f.bold_weight = font_weight(weight_text(w, PREFIX + "fontWeightBold"), 700)
	f.ligatures = wb.sh_bool(w, PREFIX + "fontLigatures.enabled")
	features := wb.sh_string(w, PREFIX + "fontLigatures.featureSettings")
	f.ligature_features = s.font.ligature_features if features == s.font.ligature_features else strings.clone(features, arena)
	f.rescale_overlapping_glyphs = wb.sh_bool(w, PREFIX + "rescaleOverlappingGlyphs", true)
	f.no_custom_glyphs = !wb.sh_bool(w, PREFIX + "customGlyphs", true)
	s.font = f
}

// The weight can be written as a number as well.
@(private = "file")
weight_text :: proc(w: ^wb.Workbench, key: string) -> string {
	#partial switch v in platform.configuration_service_get_value(w.services.configuration, key) {
	case string: return v
	case f64: return wb.sh_int(int(v))
	}
	return ""
}

@(private)
settings_changed :: proc(t: ^Terminals, e: ^platform.Configuration_Change_Event) {
	if wb.sh_affects(e, PREFIX + "commandsToSkipShell", PREFIX + "sendKeybindingsToShell", PREFIX + "allowChords") do keys_read(t)
	if !wb.sh_affects(e, "terminal.integrated", "editor.fontFamily", "editor.multiCursorModifier", "workbench.hover.delay") do return
	settings_read(t)
	for i in t.instances do instance_apply_settings(i)
	for i in t.instances do instance_update_title(i)
	context_keys_update(t)
	if t.panel != nil do panel_update(t.panel)
}
