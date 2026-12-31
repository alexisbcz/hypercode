// Host services beyond api.odin: window control, menus, dialogs, clipboard formats, drag sources, shell, application hooks.
// This file is OS-neutral: it only declares types. Every procedure named here is implemented by the `*_darwin.odin` files
// (later `*_windows.odin`, `*_linux.odin`) with the same signature. Everything except app_post is main-thread only.
//
// A backend must provide:
//   app_*, window_*, menu_*, dialog_*, clipboard_*, shell_*, texture_*     public API
//   font_get, font_metrics, font_register_data, font_exists, font_families, shape
//   os_glyph_raster(Font, glyph: u32, scale, subpixel: f32) -> Glyph_Bitmap (used by atlas.odin)
// Scene building (scene.odin), path masks (path.odin), atlas packing (atlas.odin) and CSS font matching (text.odin) are shared.
//
// Rules for on_event callbacks:
// - Memory taken from context.temp_allocator inside a callback is released when the callback returns.
//   Do not call free_all(context.temp_allocator) inside one.
// - window_destroy may be called from any callback, also for the window that is receiving the event.
// - The first Resize_Event, Appearance_Event and (if active) Focus_Event arrive on the first run-loop turn after
//   window_create; window_size and app_appearance answer at once.
package gfx

// ---- Application

App_Handlers :: struct {
	data:           rawptr,
	on_open:        proc(data: rawptr, paths: []string), // files (as paths) and custom-scheme URLs opened from the OS; borrowed
	on_should_quit: proc(data: rawptr) -> bool,          // false cancels; nil means yes
	on_will_quit:   proc(data: rawptr),                  // last call before app_run returns or the process ends
	on_reopen:      proc(data: rawptr),                  // Dock icon clicked without visible windows
	on_active:      proc(data: rawptr, active: bool),
}

Appearance :: enum u8 { System, Light, Dark }

// ---- Windows

Window_State :: struct { fullscreen, maximized, minimized, visible: bool } // visible: not fully covered or hidden
Window_State_Handler :: struct {
	data: rawptr,
	call: proc(data: rawptr, w: ^Window, state: Window_State),
}

// ---- Menus

Menu_Role :: enum u8 {
	None, // plain item; reports its id
	Separator,
	// Handled by the OS. The editing roles act on native text fields (file panels) by themselves and report their id
	// when one of our windows has the focus.
	About, Services, Hide, Hide_Others, Show_All, Quit,
	Undo, Redo, Cut, Copy, Paste, Select_All,
	Minimize, Zoom, Bring_All_To_Front, Toggle_Fullscreen, Emoji_Panel,
	// For items with a submenu: the OS adds its own entries.
	Window_Menu, Help_Menu,
}

Menu_Item :: struct {
	role:     Menu_Role,
	id:       int,
	title:    string,
	key:      string, // DOM KeyboardEvent.key: "s", "Enter", "ArrowUp", "F5"; empty = none
	mods:     Modifiers,
	disabled: bool,
	checked:  bool,
	submenu:  []Menu_Item,
}

Menu_Select :: proc(data: rawptr, id: int)
// Called once per popup, after it closed. `selected` is false when it was dismissed.
Menu_Done :: proc(data: rawptr, id: int, selected: bool)

// ---- Dialogs. Completion callbacks run on the main thread, always after the opening call returned.

File_Filter :: struct { name: string, extensions: []string } // extensions without the dot; "*" = any

Open_Options :: struct {
	title, message, button_label, directory: string,
	files, directories, multiple:            bool, // neither files nor directories set = files
	show_hidden:                             bool,
	filters:                                 []File_Filter,
}
Save_Options :: struct {
	title, message, button_label, directory, file_name: string,
	show_hidden:                                        bool,
	filters:                                            []File_Filter,
}
Dialog_Files_Done :: proc(data: rawptr, paths: []string) // borrowed; empty = cancelled

Message_Kind :: enum u8 { Info, Warning, Error }
Message_Options :: struct {
	kind:             Message_Kind,
	message, detail:  string,
	buttons:          []string, // first = default; empty = "OK"
	cancel:           Maybe(int), // index of the button that Escape triggers
	checkbox:         string, // empty = none
	checkbox_checked: bool,
}
Dialog_Message_Done :: proc(data: rawptr, button: int, checkbox: bool)

// ---- Clipboard and drag source

// A private format, e.g. {"vscode-editor-data", json}. The name is used as is on macOS.
Clipboard_Custom :: struct { format: string, data: []u8 }
Clipboard_Content :: struct {
	text:   string16,
	html:   string,
	paths:  []string,
	custom: []Clipboard_Custom,
}

Drag_Operation :: enum u8 { None, Copy, Move, Link }
Drag_Operations :: bit_set[Drag_Operation; u8]
Drag_Source :: struct {
	content: Clipboard_Content,
	allowed: Drag_Operations, // empty = Copy
	label:   string,          // drawn under the pointer when there is no image; default: the text or the file icon
	image:   []u8,            // RGBA, straight alpha, image_w * image_h * 4 bytes; optional
	image_w, image_h: int,    // device pixels
	data:    rawptr,
	on_end:  proc(data: rawptr, operation: Drag_Operation),
}
