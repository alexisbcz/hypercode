// Ported from vscode/src/vs/workbench/contrib/terminal/browser/{terminalInstance,terminalResizeDebouncer}.ts and xterm/xtermTerminal.ts (MIT)
// The terminal view: an element that shows a terminal.Session and passes it the user's input.
//
//	view := view_create(doc, {window = window, on_event_data = app, on_event = handle})
//	dom.append_child(container, view_element(view))
//	session, err := view_open(view, {cwd = folder})   // or view_attach with a session of your own
//	...
//	view_destroy(view)
//	terminal.session_destroy(session)
//
// The view owns its elements, fonts and textures; the session stays with the caller. Main thread only.
package terminal_ui

import "base:runtime"
import "core:math"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:gfx"
import "hc:terminal"
import "hc:theming"

Paste_Warning :: enum u8 {
	Auto,   // several lines, unless the program supports bracketed paste
	Always, // several lines
	Never,
}

Right_Click :: enum u8 {
	Default,     // Open_Menu
	Copy_Paste,  // copy the selection, or paste when there is none
	Paste,
	Select_Word, // select the word under the pointer, then Open_Menu
	Nothing,     // the program gets the click
}

Decorations :: enum u8 {
	Both,
	Gutter,
	Overview_Ruler,
	Never,
}

Bell_Style :: enum u8 {
	None,
	Audible,
	Visual,
	Both,
}

// Settings of the view. Those of the emulation are in terminal.Settings.
View_Settings :: struct {
	cursor_width:           f32,  // points, of the bar cursor
	text_blinking:          bool,
	bell:                   Bell_Style,
	decorations:            Decorations, // terminal.integrated.shellIntegration.decorationsEnabled
	sticky_scroll:          bool,
	sticky_max_lines:       int,         // 1 to 10
	sticky_ignored_commands: []string,   // borrowed for the life of the view
	paste_warning:          Paste_Warning,
	right_click:            Right_Click,
	middle_click_pastes:    bool,
	copy_on_selection:      bool,
	links_open_with_alt:    bool, // instead of cmd; editor.multiCursorModifier = "ctrlCmd"
	hover_delay:            f64,  // ms
	align_top:              bool, // where the rest of the height goes: below instead of above the rows
	no_key_bindings:        bool, // the application calls view_run_action itself
	screen_reader:          bool, // announce output
}

default_view_settings :: proc() -> View_Settings {
	@(static, rodata) ignored := []string{"clear", "cls", "clear-host", "agent", "agy", "copilot", "claude", "codex", "gemini"}
	return {
		cursor_width            = 1,
		text_blinking           = true,
		bell                    = .None,
		sticky_scroll           = true,
		sticky_max_lines        = 5,
		sticky_ignored_commands = ignored,
		right_click             = .Select_Word,
		hover_delay             = 500,
	}
}

// What the view leaves to the application. Pointers and strings are borrowed for the duration of the call.
Open_Link :: struct {
	link: ^terminal.Link, // for .Search links see terminal.link_resolve_search
	mods: gfx.Modifiers,
}
Open_Menu :: struct {x, y: f64, sticky_header: bool} // window coordinates
Focus_Changed :: struct {focused: bool}
Run_Recent_Command :: struct {}
Go_To_Recent_Directory :: struct {}
Learn_About_Shell_Integration :: struct {}
Paste_Warning_Disabled :: struct {} // "Do not ask me again": store it in the settings
Find_Visibility_Changed :: struct {visible: bool}
Bell_Rang :: struct {} // also with a session that rings while the view is hidden: mark the tab
Grid_Changed :: struct {cols, rows: int}

View_Event :: union {
	Open_Link, Open_Menu, Focus_Changed, Run_Recent_Command, Go_To_Recent_Directory, Learn_About_Shell_Integration,
	Paste_Warning_Disabled, Find_Visibility_Changed, Bell_Rang, Grid_Changed,
}

View_Options :: struct {
	font:          Font_Options,  // zero = default_font_options()
	settings:      View_Settings, // zero = default_view_settings()
	window:        ^gfx.Window,   // for the question before a paste and for the bell
	// Asks the question instead of a dialog of the window.
	ask_data:      rawptr,
	ask:           proc(data: rawptr, options: gfx.Message_Options, done_data: rawptr, done: gfx.Dialog_Message_Done),
	menus:         base_ui.Context_Menu_Provider, // for the command menu; without it there is none
	on_event_data: rawptr, // a first listener
	on_event:      proc(data: rawptr, event: View_Event),
}

Terminal_View :: struct {
	on_event:         base.Emitter(View_Event),

	// Readable
	session:          ^terminal.Session, // nil while none is attached
	settings:         View_Settings,
	theme:            terminal.Theme,
	colors:           Ui_Colors,
	focused:          bool,

	// ---
	doc:              ^dom.Document,
	allocator:        runtime.Allocator,
	window:           ^gfx.Window,
	ask_data:         rawptr,
	ask:              proc(data: rawptr, options: gfx.Message_Options, done_data: rawptr, done: gfx.Dialog_Message_Done),
	menus:            base_ui.Context_Menu_Provider,
	fonts:            Fonts,
	width, height:    f64, // of the root, points
	visible:          bool,
	destroyed:        bool,

	root:             ^dom.Element, // retained
	screen:           ^dom.Element, // takes focus, text and mouse
	canvas:           ^dom.Element,
	flash:            ^dom.Element,
	store:            base.Disposable_Store,
	observer:         ^dom.Resize_Observer,
	session_listener: base.Disposable,
	frame_request:    base.Disposable,
	frame_wanted:     bool,
	narrow_resize:    base.Run_Once_Scheduler, // new widths of long buffers wait
	flash_timer:      base.Timeout_Timer,

	renderer:         Renderer,
	input:            Input_State,
	links:            Link_State,
	paste:            ^Pending_Paste,
	scrollbar:        Scrollbar,
	gutter:           Gutter,
	sticky:           Sticky,
	find:             Find_Widget,
	navigation:       Navigation,
	speech:           Speech,
}

SCROLLBAR_WIDTH :: 14
GUTTER_WIDTH :: 20

// Free with view_destroy. `options` are copied, except for what View_Settings says it borrows.
view_create :: proc(doc: ^dom.Document, options: View_Options, allocator := context.allocator) -> ^Terminal_View {
	context.allocator = allocator
	v := new(Terminal_View)
	v.doc, v.allocator = doc, allocator
	v.window, v.ask, v.ask_data, v.menus = options.window, options.ask, options.ask_data, options.menus
	v.settings = default_view_settings()
	if !settings_are_zero(options.settings) do v.settings = options.settings
	v.store.items.allocator = allocator
	if options.on_event != nil do base.subscribe(&v.on_event, options.on_event_data, options.on_event)
	fonts_init(&v.fonts, doc, options.font if options.font.size > 0 || len(options.font.families) > 0 else default_font_options(), allocator)
	v.theme, v.colors = default_colors(doc.dark)

	v.root = dom.node_retain(dom.create_element(doc, "div"))
	dom.set_class_name(v.root, "terminal-view")
	v.screen = child(v.root, "div", "terminal-screen")
	dom.set_attribute(v.screen, "contenteditable", "true")
	dom.set_attribute(v.screen, "tabindex", "0")
	v.canvas = child(v.screen, "canvas", "terminal-grid")
	v.flash = child(v.root, "div", "terminal-flash")

	renderer_init(v)
	dom.canvas_set_painter(v.canvas, v, paint_grid)
	base.run_once_scheduler_init(&v.narrow_resize, v, proc(data: rawptr) {resize_grid(cast(^Terminal_View)data, true)}, 100)
	input_init(v)
	links_init(v)
	gutter_init(v)
	scrollbar_init(v)
	sticky_init(v)
	find_init(v)
	speech_init(v)
	colors_apply(v.root, &v.theme, &v.colors)

	v.observer = dom.resize_observer_create(doc, v, proc(data: rawptr, entries: []dom.Resize_Entry) {
		view := cast(^Terminal_View)data
		for entry in entries {
			view.width, view.height = entry.content_width, entry.content_height
		}
		layout(view)
	})
	dom.resize_observe(v.observer, v.root)
	base.store_add(&v.store, dom.add_listener(doc.window, .Resize, v, proc(data: rawptr, _: ^dom.Event) {
		view := cast(^Terminal_View)data
		if f32(view.doc.scale) == view.fonts.scale do return
		fonts_measure(&view.fonts)
		fonts_changed(view)
	}))
	return v
}

view_destroy :: proc(v: ^Terminal_View) {
	if v == nil || v.destroyed do return
	context.allocator = v.allocator
	v.destroyed = true
	view_detach(v)
	if v.paste != nil do v.paste.view = nil
	dom.resize_observer_destroy(v.observer)
	base.dispose(&v.frame_request)
	base.run_once_scheduler_destroy(&v.narrow_resize)
	base.timeout_timer_destroy(&v.flash_timer)
	speech_destroy(v)
	find_destroy(v)
	sticky_destroy(v)
	scrollbar_destroy(v)
	gutter_destroy(v)
	links_destroy(v)
	input_destroy(v)
	base.store_destroy(&v.store)
	dom.canvas_set_painter(v.canvas, nil, nil)
	if v.root.parent != nil do dom.remove(v.root)
	dom.node_release(v.root)
	renderer_destroy(v)
	fonts_destroy(&v.fonts)
	navigation_clear(v)
	base.emitter_destroy(&v.on_event)
	free(v)
}

// The element to put into the page. It fills its container, which has to have a size.
view_element :: proc(v: ^Terminal_View) -> ^dom.Element {return v.root}

view_focus :: proc(v: ^Terminal_View) {dom.focus(v.screen, true)}

// Starts a shell in this view, with the size, colours and settings that fit. The caller owns the session. Options that are set
// win, except for `cols`, `rows` and `metrics` once the view has a size.
view_open :: proc(v: ^Terminal_View, options: terminal.Options, allocator := context.allocator) -> (session: ^terminal.Session, err: terminal.Create_Error) {
	o := options
	if v.width > 0 && v.height > 0 {
		o.cols, o.rows, o.metrics = view_grid_size(v)
	} else {
		o.metrics = current_metrics(v)
	}
	if o.theme == {} do o.theme = v.theme
	session = terminal.session_create(o, allocator) or_return
	view_attach(v, session)
	return
}

// Shows a session. It has to stay alive until view_detach, or until another one is attached.
view_attach :: proc(v: ^Terminal_View, session: ^terminal.Session) {
	if v.session == session do return
	view_detach(v)
	if session == nil do return
	v.session = session
	v.session_listener = base.subscribe(&session.on_event, v, handle_session_event)
	v.renderer.rebuild = true
	terminal.session_set_theme(session, v.theme)
	terminal.session_handle_focus(session, v.focused)
	resize_grid(v, true)
	schedule_frame(v)
}

view_detach :: proc(v: ^Terminal_View) {
	if v.session == nil do return
	view_hide_find(v, false)
	link_leave(v)
	base.dispose(&v.session_listener)
	v.session = nil
	base.run_once_scheduler_cancel(&v.narrow_resize)
	navigation_clear(v)
	gutter_clear(v)
	sticky_hide(v)
	renderer_clear(v)
	speech_reset(v)
	scrollbar_update(v)
}

// The grid that the view has room for.
view_grid_size :: proc(v: ^Terminal_View) -> (cols, rows: int, metrics: terminal.Metrics) {
	metrics = current_metrics(v)
	cols, rows = terminal.grid_size_for(metrics, {f32(v.width) - GUTTER_WIDTH - SCROLLBAR_WIDTH, f32(v.height)})
	return
}

// Size in points that the view needs for a grid, for example to answer terminal.Resize_Requested.
view_size_for_grid :: proc(v: ^Terminal_View, cols, rows: int) -> (width, height: f64) {
	return f64(cols * v.fonts.cell.x) / f64(v.fonts.scale) + GUTTER_WIDTH + SCROLLBAR_WIDTH, f64(rows * v.fonts.cell.y) / f64(v.fonts.scale)
}

view_set_font :: proc(v: ^Terminal_View, options: Font_Options) {
	fonts_set_options(&v.fonts, options)
	fonts_changed(v)
}

view_font :: proc(v: ^Terminal_View) -> Font_Options {return v.fonts.options} // borrowed

view_set_settings :: proc(v: ^Terminal_View, settings: View_Settings) {
	v.settings = settings
	v.renderer.rebuild = true
	layout(v)
	blink_restart(v)
	schedule_frame(v)
}

// Colours from a VS Code theme; `background_id` as in theme_colors.
view_set_theme :: proc(v: ^Terminal_View, theme: ^theming.Theme, high_contrast := false, background_id := "panel.background") {
	next, ui := theme_colors(theme, theme_kind(theme, high_contrast), background_id)
	view_set_colors(v, next, ui)
}

view_set_colors :: proc(v: ^Terminal_View, theme: terminal.Theme, ui: Ui_Colors) {
	v.theme, v.colors = theme, ui
	colors_apply(v.root, &v.theme, &v.colors)
	v.renderer.rebuild = true
	if v.session != nil do terminal.session_set_theme(v.session, theme)
	scrollbar_theme_changed(v)
	schedule_frame(v)
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
settings_are_zero :: proc(s: View_Settings) -> bool {
	return s.cursor_width == 0 && s.sticky_max_lines == 0 && s.sticky_ignored_commands == nil && s.hover_delay == 0
}

@(private)
child :: proc(parent: ^dom.Element, tag, class: string) -> ^dom.Element {
	el := dom.create_element(parent.doc, tag)
	if class != "" do dom.set_class_name(el, class)
	dom.append_child(parent, el)
	return el
}

@(private)
send_event :: proc(v: ^Terminal_View, event: View_Event) {base.fire(&v.on_event, event)}

@(private)
current_metrics :: proc(v: ^Terminal_View) -> terminal.Metrics {
	return {origin = grid_origin(v), scale = v.fonts.scale, cell_width = v.fonts.cell.x, cell_height = v.fonts.cell.y}
}

// Where the first cell is in the window, on a whole device pixel as it is drawn.
@(private)
grid_origin :: proc(v: ^Terminal_View) -> gfx.Vec2 {
	box := dom.get_bounding_client_rect(v.canvas)
	return {snap(f32(box.x), v.fonts.scale), snap(f32(box.y), v.fonts.scale)}
}

@(private)
snap :: proc(points, scale: f32) -> f32 {return math.floor(points * scale + 0.5) / scale}

// The view can move without a change of its size, so the session learns its place before it gets a mouse position.
@(private)
sync_origin :: proc(v: ^Terminal_View) {
	if v.session == nil do return
	metrics := v.session.metrics
	origin := grid_origin(v)
	if metrics.origin == origin do return
	metrics.origin = origin
	terminal.session_resize(v.session, v.session.cols, v.session.rows, metrics)
}

@(private = "file")
fonts_changed :: proc(v: ^Terminal_View) {
	renderer_clear(v)
	sticky_clear(v)
	v.renderer.rebuild = true
	layout(v)
	schedule_frame(v)
}

@(private)
layout :: proc(v: ^Terminal_View) {
	was_visible := v.visible
	v.visible = v.width > 0 && v.height > 0
	if !v.visible do return
	if v.session == nil do return
	resize_grid(v, false)
	find_layout(v)
	if !was_visible {
		blink_restart(v)
		schedule_frame(v)
	}
}

// Fits the grid to the view. Rows follow at once; a new width makes the terminal wrap all its lines again, so with a long buffer it
// waits until the size has settled.
@(private)
resize_grid :: proc(v: ^Terminal_View, now: bool) {
	s := v.session
	if s == nil || v.width <= 0 || v.height <= 0 do return
	cols, rows, metrics := view_grid_size(v)
	same_cells := s.metrics.cell_width == metrics.cell_width && s.metrics.cell_height == metrics.cell_height
	if !now && same_cells && cols != s.cols && terminal.grid_total_rows(s) >= 200 {
		cols = s.cols
		base.run_once_scheduler_schedule(&v.narrow_resize)
	} else {
		base.run_once_scheduler_cancel(&v.narrow_resize)
	}
	place_grid(v, cols, rows)
	if s.cols == cols && s.rows == rows && same_cells && s.metrics.scale == metrics.scale do return
	changed := s.cols != cols || s.rows != rows
	metrics.origin = grid_origin(v)
	terminal.session_resize(s, cols, rows, metrics)
	if v.session != s do return // a listener took it away
	update_frame(v) // in the frame of the new size
	if changed do send_event(v, Grid_Changed{cols, rows})
}

@(private = "file")
place_grid :: proc(v: ^Terminal_View, cols, rows: int) {
	scale := f64(v.fonts.scale)
	width, height := f64(cols * v.fonts.cell.x) / scale, f64(rows * v.fonts.cell.y) / scale
	top := 0.0 if v.settings.align_top else max(0, math.floor((v.height - height) * scale) / scale)
	dom.style_set_px(v.canvas, .Left, GUTTER_WIDTH)
	dom.style_set_px(v.canvas, .Top, top)
	dom.style_set_px(v.canvas, .Width, width)
	dom.style_set_px(v.canvas, .Height, height)
	v.renderer.top = top
}

// ---- Frames

// Asks for one update with the next frame of the display, however often it is called.
@(private)
schedule_frame :: proc(v: ^Terminal_View) {
	if v.destroyed || v.session == nil do return
	if !v.visible {
		v.frame_wanted = true // layout() schedules once there is something to see
		return
	}
	if v.frame_request.dispose != nil do return
	v.frame_request = dom.request_animation_frame(v.doc, v, proc(data: rawptr, _: f64) {
		view := cast(^Terminal_View)data
		view.frame_request = {}
		update_frame(view)
	})
}

@(private = "file")
handle_session_event :: proc(data: rawptr, event: terminal.Event) {
	v := cast(^Terminal_View)data
	context.allocator = v.allocator
	#partial switch e in event {
	case terminal.Frame_Needed:
		schedule_frame(v)
	case terminal.Bell:
		ring(v)
	case terminal.Selection_Changed:
		schedule_frame(v)
		selection_changed(v)
	case terminal.Search_Changed:
		find_results_changed(v)
		schedule_frame(v)
	case terminal.Links_Checked:
		link_checked(v)
	case terminal.Size_Changed:
		link_leave(v)
	case terminal.Command_Started, terminal.Command_Executed, terminal.Commands_Invalidated, terminal.Current_Command_Invalidated, terminal.Mark_Added, terminal.Integration_Status_Changed, terminal.Reset:
		schedule_frame(v)
	case terminal.Command_Finished:
		schedule_frame(v)
		speech_command_finished(v, e.command)
	case terminal.Exited:
		schedule_frame(v)
	}
}

@(private = "file")
ring :: proc(v: ^Terminal_View) {
	if v.settings.bell == .Audible || v.settings.bell == .Both do gfx.shell_beep()
	if (v.settings.bell == .Visual || v.settings.bell == .Both) && v.visible {
		dom.add_class(v.flash, "on")
		base.timeout_timer_cancel_and_set(&v.flash_timer, v, proc(data: rawptr) {
			dom.remove_class((cast(^Terminal_View)data).flash, "on")
		}, 100)
	}
	send_event(v, Bell_Rang{})
}

@(private)
clone_text :: proc(text: string, allocator: runtime.Allocator) -> string {
	return strings.clone(text, allocator)
}
