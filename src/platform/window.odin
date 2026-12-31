// Ported from vscode/src/vs/platform/window/common/window.ts (MIT)
package platform

import "core:math"
import "hc:base"

WINDOW_MINIMUM_WIDTH :: 400
WINDOW_MINIMUM_WIDTH_WITH_VERTICAL_PANEL :: 600
WINDOW_MINIMUM_HEIGHT :: 270

Point :: struct {
	x, y: f64,
}

Rectangle :: struct {
	using point:   Point,
	width, height: f64,
}

Open_Window_Options :: struct {
	force_reuse_window: bool, // reuse a window that shows the same workspace
	force_new_window:   bool,
	prefer_new_window:  bool, // unless the setting says otherwise
	no_recent_entry:    bool,
	add_mode:           bool, // add the folders to the current workspace
	remove_mode:        bool,
	diff_mode:          bool,
	merge_mode:         bool,
	goto_line_mode:     bool,
	from_file_picker:   bool,
	wait_marker_file:   Maybe(base.Uri), // deleted when the files are closed
}

Opened_Window :: struct {
	id:              int,
	title:           string,
	filename:        string,
	workspace:       Maybe(Workspace_Identifier),
	dirty:           bool,
	last_focus_time: i64,
	parent_id:       Maybe(int), // of an auxiliary window
}

is_opened_auxiliary_window :: proc(w: Opened_Window) -> bool {return w.parent_id != nil}

Window_Openable_Kind :: enum u8 {
	Workspace,
	Folder,
	File,
}

Window_Openable :: struct {
	kind:  Window_Openable_Kind,
	uri:   base.Uri,
	label: string,
}

MENU_STYLE_SETTING :: "window.menuStyle"
MENU_BAR_VISIBILITY_SETTING :: "window.menuBarVisibility"
REVEAL_LABEL :: "Reveal in Finder" when base.IS_MACINTOSH else "Reveal in File Explorer" when base.IS_WINDOWS else "Open Containing Folder"
TITLE_BAR_STYLE_SETTING :: "window.titleBarStyle"
CUSTOM_TITLE_BAR_VISIBILITY_SETTING :: "window.customTitleBarVisibility"

MENU_STYLE_CUSTOM :: "custom"
MENU_STYLE_NATIVE :: "native"
MENU_STYLE_INHERIT :: "inherit"

CUSTOM_TITLE_BAR_VISIBILITY_AUTO :: "auto"
CUSTOM_TITLE_BAR_VISIBILITY_WINDOWED :: "windowed"
CUSTOM_TITLE_BAR_VISIBILITY_NEVER :: "never"

Titlebar_Style :: enum u8 {
	Custom,
	Native,
}

Window_Controls_Style :: enum u8 {
	Native,
	Custom,
	Hidden,
}

Menu_Bar_Visibility :: enum u8 {
	Classic,
	Visible,
	Toggle,
	Hidden,
	Compact,
}

get_title_bar_style :: proc(c: ^Configuration_Service) -> Titlebar_Style {
	when base.IS_MACINTOSH {
		// Native tabs and simple fullscreen do not work with a custom title bar.
		if configuration_service_get_bool(c, "window.nativeTabs") do return .Native
		if !configuration_service_get_bool(c, "window.nativeFullScreen", true) do return .Native
	}
	return .Native if configuration_service_get_string(c, TITLE_BAR_STYLE_SETTING) == "native" else .Custom
}

has_native_titlebar :: proc(c: ^Configuration_Service, style: Maybe(Titlebar_Style) = nil) -> bool {
	return (style.? or_else get_title_bar_style(c)) == .Native
}

has_native_context_menu :: proc(c: ^Configuration_Service, style: Maybe(Titlebar_Style) = nil) -> bool {
	when !base.IS_MACINTOSH do return false // gfx has no native menus there
	native_title := has_native_titlebar(c, style)
	switch configuration_service_get_string(c, MENU_STYLE_SETTING) {
	case MENU_STYLE_NATIVE: return base.IS_MACINTOSH || native_title // no native menu with a custom title bar
	case MENU_STYLE_CUSTOM: return false
	}
	return native_title // by default like the title bar
}

has_native_menu :: proc(c: ^Configuration_Service, style: Maybe(Titlebar_Style) = nil) -> bool {
	return base.IS_MACINTOSH || has_native_context_menu(c, style)
}

get_menu_bar_visibility :: proc(c: ^Configuration_Service) -> Menu_Bar_Visibility {
	if base.IS_MACINTOSH do return .Classic
	switch configuration_service_get_string(c, MENU_BAR_VISIBILITY_SETTING) {
	case "visible": return .Visible
	case "toggle": return .Toggle
	case "hidden": return .Hidden
	case "compact": return .Classic if has_native_menu(c) else .Compact
	}
	return .Classic
}

get_window_controls_style :: proc(c: ^Configuration_Service) -> Window_Controls_Style {
	if base.IS_MACINTOSH || get_title_bar_style(c) == .Native do return .Native
	switch configuration_service_get_string(c, "window.controlsStyle") {
	case "custom": return .Custom
	case "hidden": return .Hidden
	}
	return .Native
}

DEFAULT_CUSTOM_TITLEBAR_HEIGHT :: 35 // includes space for the command center

// nil: the default place. `is_tahoe_or_newer`: macOS 26 has smaller buttons.
get_macos_window_controls_position :: proc(height: f64, is_tahoe_or_newer: bool, horizontal_inset: Maybe(f64) = nil) -> Maybe(Point) {
	button_height: f64 = 14 if is_tahoe_or_newer else 16
	offset := math.floor((height - button_height) / 2)
	inset, has_inset := horizontal_inset.?
	if offset == 0 && !has_inset do return nil
	return Point{inset if has_inset else offset + 1, offset}
}

use_window_controls_overlay :: proc(c: ^Configuration_Service) -> bool {
	if has_native_titlebar(c) do return false // only with a custom title bar
	return base.IS_MACINTOSH || get_window_controls_style(c) == .Native
}

use_native_full_screen :: proc(c: ^Configuration_Service) -> bool {
	if configuration_service_get_bool(c, "window.nativeTabs") do return true
	return configuration_service_get_bool(c, "window.nativeFullScreen", true)
}

// A file named on the command line or by the system.
Path_To_Open :: struct {
	file_uri:            Maybe(base.Uri),
	options:             ^Text_Editor_Options,
	exists:              Maybe(bool),
	type:                File_Types,
	open_only_if_exists: bool,
}

Open_File_Request :: struct {
	files_to_open_or_create: []Path_To_Open,
	files_to_diff:           []Path_To_Open,
	files_to_merge:          []Path_To_Open,
	files_to_wait:           []Path_To_Open,
	wait_marker_file:        Maybe(base.Uri), // deleted when `files_to_wait` are closed
}

Run_Action_Source :: enum u8 {
	Menu,
	Touchbar,
	Mouse,
	System_Wide_Keybinding,
}

Run_Action_In_Window_Request :: struct {
	id:   string,
	from: Run_Action_Source,
	args: []any,
}

Os_Color_Scheme :: struct {
	dark:          bool,
	high_contrast: bool,
}

// The window zoom: each level is 20 %.
zoom_level_to_zoom_factor :: proc(zoom_level: f64 = 0) -> f64 {
	return math.pow(f64(1.2), zoom_level)
}

DEFAULT_WORKSPACE_WINDOW_WIDTH :: 1440
DEFAULT_WORKSPACE_WINDOW_HEIGHT :: 900
DEFAULT_EMPTY_WINDOW_WIDTH :: 1200
DEFAULT_EMPTY_WINDOW_HEIGHT :: 800
DEFAULT_AUX_WINDOW_WIDTH :: 1024
DEFAULT_AUX_WINDOW_HEIGHT :: 768
