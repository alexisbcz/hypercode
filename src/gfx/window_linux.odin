// SDL window with an OpenGL surface: geometry, frames, state, and the borderless window whose title bar the content draws.
//
// Points: SDL measures windows in its own coordinates, which are pixels on X11 and units of the compositor on Wayland. `scale` is pixels per
// point, `factor` points per SDL unit.
package gfx

import "base:runtime"
import "core:c"
import "core:math"
import "core:strings"
import sdl "vendor:sdl3"

@(private = "file") EDGE :: 4    // points at the border of a borderless window that resize it
@(private = "file") CORNER :: 14
@(private) DOUBLE_CLICK :: i64(500_000_000)

@(private)
Window_Impl :: struct {
	using base:      Window,
	window:          ^sdl.Window, // owned
	id:              sdl.WindowID,
	surface:         Window_Renderer,
	frame_requested: bool,
	last_frame:      i64, // clock() at the start of the last frame
	period:          i64, // nanoseconds between two refreshes of the display
	user:            rawptr,
	on_event:        proc(user: rawptr, w: ^Window, e: Event) -> bool,
	state_handler:   Window_State_Handler,
	last_state:      Window_State,
	size:            Vec2,
	scale, factor:   f32,
	hidden_titlebar: bool,
	focused:         bool,
	started:         bool, // the first events were delivered; SDL's own events are ignored before
	depth:           int,  // running callbacks; the struct is freed when it returns to 0
	destroyed:       bool,

	// Title area
	title_data:      rawptr,
	title_at:        proc(data: rawptr, pos: Vec2) -> bool,
	hit:             sdl.HitTestResult, // the last answer to SDL
	title_press:     Click,
	title_hit:       i64, // time of SDL
	press:           struct {button: Mouse_Button, pos: Vec2, time, released: i64, count: int}, // the last one, times of SDL

	// Input (input_linux.odin)
	cursor:          Cursor,
	mouse_inside:    bool,
	mouse:           Vec2,
	buttons:         Mouse_Buttons,
	ime_enabled:     bool,
	ime_rect:        Rect,
	composing:       bool, // Start was dispatched and End was not
	composed:        bool, // the last thing the input method did belongs to a composition
	handled_key:     u64,  // time of the last key press that was a shortcut; its text is dropped

	// Dropping (drag_linux.odin)
	dropping:        bool,
	drop_paths:      [dynamic]string,
	drop_text:       [dynamic]u16,
}

@(private)
Click :: struct { time: i64, pos: Vec2, count: int }

// ---- Callback bookkeeping

@(private)
impl :: #force_inline proc "contextless" (w: ^Window) -> ^Window_Impl { return (^Window_Impl)(w) }

@(private)
window_alive :: proc(w: ^Window_Impl) -> bool {
	for other in app.windows do if other == w do return true
	return false
}

@(private)
window_of :: proc(id: sdl.WindowID) -> ^Window_Impl {
	for w in app.windows do if w.id == id && w.started do return w
	return nil
}

@(private)
window_enter :: proc(w: ^Window_Impl) { w.depth += 1 }

@(private)
window_leave :: proc(w: ^Window_Impl) {
	w.depth -= 1
	if w.depth == 0 && w.destroyed do window_free(w)
}

@(private)
window_dispatch :: proc(w: ^Window_Impl, e: Event) -> bool {
	if w.destroyed || w.on_event == nil do return false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return w.on_event(w.user, &w.base, e)
}

// ---- Life cycle

@(private = "file")
units :: proc(points, factor: f32) -> c.int { return c.int(math.round(points / factor)) }

// Creates and shows a window. desc.size and min_size are content sizes; desc.position is the top-left corner of the content in global
// coordinates, centered if absent. Wayland places windows itself. The window belongs to the caller until window_destroy; nil when the
// system refuses it.
window_create :: proc(desc: Window_Desc) -> ^Window {
	context.allocator = app.ctx.allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	size := Vec2{desc.size.x if desc.size.x > 0 else 1024, desc.size.y if desc.size.y > 0 else 768}
	display := sdl.GetPrimaryDisplay()
	content_scale := sdl.GetDisplayContentScale(display)
	factor := 1 / content_scale if content_scale > 0 else 1
	usable: sdl.Rect
	if sdl.GetDisplayUsableBounds(display, &usable) && usable.w > 0 && usable.h > 0 {
		size = {min(size.x, f32(usable.w) * factor), min(size.y, f32(usable.h) * factor)}
	}

	renderer_set_attributes()
	flags := sdl.WindowFlags{.OPENGL, .RESIZABLE, .HIGH_PIXEL_DENSITY, .HIDDEN}
	if desc.hidden_titlebar do flags += {.BORDERLESS}
	window := sdl.CreateWindow(strings.clone_to_cstring(desc.title, context.temp_allocator), units(size.x, factor), units(size.y, factor), flags)
	if window == nil do return nil

	w := new(Window_Impl)
	w.window, w.id = window, sdl.GetWindowID(window)
	w.user, w.on_event = desc.user, desc.on_event
	w.hidden_titlebar = desc.hidden_titlebar
	w.ime_enabled = true
	w.drop_paths.allocator, w.drop_text.allocator = context.allocator, context.allocator
	w.surface = surface_create(window)
	if desc.min_size != {} do sdl.SetWindowMinimumSize(window, units(desc.min_size.x, factor), units(desc.min_size.y, factor))
	if desc.hidden_titlebar do sdl.SetWindowHitTest(window, hit_test, w)
	if app.icon != nil do sdl.SetWindowIcon(window, app.icon)
	if position, ok := desc.position.?; ok do sdl.SetWindowPosition(window, units(position.x, factor), units(position.y, factor))
	append(&app.windows, w)
	sdl.ShowWindow(window)
	_ = sdl.StartTextInput(window)
	update_geometry(w)
	w.last_state = window_state(&w.base)
	app_post(w, first_events)
	return &w.base
}

@(private = "file")
first_events :: proc(data: rawptr) {
	w := (^Window_Impl)(data)
	if !window_alive(w) do return
	window_enter(w)
	defer window_leave(w)
	w.started = true
	update_geometry(w)
	window_dispatch(w, app_appearance())
	window_dispatch(w, Resize_Event{w.size, w.scale})
	if w.destroyed do return
	if sdl.GetMouseFocus() == w.window do mouse_crossed(w, true)
	if w.destroyed do return
	if window_is_focused(&w.base) do set_focused(w, true)
}

// Closes the window at once. Safe inside its own callbacks; `w` is invalid afterwards.
window_destroy :: proc(w: ^Window) {
	context.allocator = app.ctx.allocator
	i := impl(w)
	if i == nil || i.destroyed do return
	i.destroyed = true
	for other, index in app.windows do if other == i {
		ordered_remove(&app.windows, index)
		break
	}
	surface_destroy(&i.surface)
	sdl.DestroyWindow(i.window)
	i.window = nil
	if i.depth == 0 do window_free(i)
}

@(private = "file")
window_free :: proc(w: ^Window_Impl) {
	context.allocator = app.ctx.allocator
	drop_clear(w)
	delete(w.drop_paths)
	delete(w.drop_text)
	free(w)
}

// ---- Geometry and frames

// Reads size and scale; true if they changed.
@(private = "file")
update_geometry :: proc(w: ^Window_Impl) -> bool {
	pw, ph: c.int
	sdl.GetWindowSizeInPixels(w.window, &pw, &ph)
	scale := sdl.GetWindowDisplayScale(w.window)
	if scale <= 0 do scale = 1
	density := sdl.GetWindowPixelDensity(w.window)
	if density <= 0 do density = 1
	w.factor = density / scale
	w.period = 1_000_000_000 / 60
	if mode := sdl.GetCurrentDisplayMode(sdl.GetDisplayForWindow(w.window)); mode != nil && mode.refresh_rate >= 20 {
		w.period = i64(1e9 / f64(mode.refresh_rate))
	}
	size := Vec2{f32(pw), f32(ph)} / scale
	if size == w.size && scale == w.scale do return false
	w.size, w.scale = size, scale
	surface_resize(&w.surface, int(pw), int(ph))
	return true
}

@(private = "file")
geometry_changed :: proc(w: ^Window_Impl) {
	if !update_geometry(w) do return
	window_dispatch(w, Resize_Event{w.size, w.scale})
	if w.destroyed do return
	state_changed(w)
	w.last_frame = 0 // draw the new size at once
}

@(private = "file")
drawable :: proc(w: ^Window_Impl) -> bool {
	return sdl.GetWindowFlags(w.window) & {.HIDDEN, .MINIMIZED, .OCCLUDED} == {}
}

// When the next frame of a window may start. A swap that waits for the display does the exact timing, so that this only has to
// keep a driver without such a wait from drawing as fast as it can.
@(private = "file")
next_frame :: proc(w: ^Window_Impl) -> i64 {
	return w.last_frame + (w.period * 3 / 4 if app.x11 else w.period)
}

// Milliseconds until the next frame; -1 = only an event can cause one.
@(private)
frame_timeout :: proc() -> c.int {
	timeout := i64(-1)
	now := clock()
	for w in app.windows do if w.frame_requested && drawable(w) {
		left := max((next_frame(w) - now + 999_999) / 1_000_000, 0)
		if timeout < 0 || left < timeout do timeout = left
	}
	return c.int(timeout)
}

@(private)
frames_run :: proc() {
	windows := make([]^Window_Impl, len(app.windows), context.temp_allocator)
	copy(windows, app.windows[:])
	for w in windows {
		if !window_alive(w) || !w.frame_requested || !drawable(w) do continue
		now := clock()
		if now < next_frame(w) do continue
		w.last_frame = now
		w.frame_requested = false
		window_enter(w)
		window_dispatch(w, Frame_Event{f64(now + w.period) / 1e9})
		window_leave(w)
		if app.quitting do return
	}
}

// Asks for one Frame_Event at the next display refresh. Frame_Event.time is about when the frame will be shown, in seconds of the
// monotonic clock. Nothing is delivered while the window is completely hidden; the request stays pending.
window_request_frame :: proc(w: ^Window) {
	i := impl(w)
	if !i.destroyed do i.frame_requested = true
}

// Draws the commands and shows them at the next refresh. Normally called from a Frame_Event. The slice is only read here.
window_present :: proc(w: ^Window, commands: []Command, clear: Color) {
	context.allocator = app.ctx.allocator
	i := impl(w)
	if i.destroyed do return
	// Waiting for the display blocks the thread, so several windows would share its refresh rate; Wayland compositors never tear
	wait := app.x11 && len(app.windows) == 1
	if !surface_present(&i.surface, commands, i.scale, clear, wait) do window_request_frame(w)
}

// Content size in points and device pixels per point.
window_size :: proc(w: ^Window) -> (Vec2, f32) {
	i := impl(w)
	return i.size, i.scale
}

// ---- Properties

window_set_title :: proc(w: ^Window, title: string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	sdl.SetWindowTitle(impl(w).window, strings.clone_to_cstring(title, context.temp_allocator))
}

// The desktops have nothing for these two: the title says it.
window_set_edited :: proc(w: ^Window, edited: bool) {}
window_set_document_path :: proc(w: ^Window, path: string) {}

// Brings the window to the front, un-minimizes it and gives it the keyboard, as far as the desktop allows it.
window_focus :: proc(w: ^Window) {
	i := impl(w)
	if .MINIMIZED in sdl.GetWindowFlags(i.window) do sdl.RestoreWindow(i.window)
	sdl.RaiseWindow(i.window)
}

window_is_focused :: proc(w: ^Window) -> bool { return .INPUT_FOCUS in sdl.GetWindowFlags(impl(w).window) }
window_minimize :: proc(w: ^Window) { sdl.MinimizeWindow(impl(w).window) }
window_toggle_maximized :: proc(w: ^Window) {
	i := impl(w)
	if .MAXIMIZED in sdl.GetWindowFlags(i.window) do sdl.RestoreWindow(i.window)
	else do sdl.MaximizeWindow(i.window)
}
window_set_fullscreen :: proc(w: ^Window, fullscreen: bool) { sdl.SetWindowFullscreen(impl(w).window, fullscreen) }

window_state :: proc(w: ^Window) -> Window_State {
	flags := sdl.GetWindowFlags(impl(w).window)
	fullscreen := .FULLSCREEN in flags
	return {fullscreen, !fullscreen && .MAXIMIZED in flags, .MINIMIZED in flags, flags & {.HIDDEN, .MINIMIZED, .OCCLUDED} == {}}
}

// Called whenever window_state changes.
window_set_state_handler :: proc(w: ^Window, handler: Window_State_Handler) { impl(w).state_handler = handler }

// Frame in global coordinates (see window_create), for saving and restoring.
window_frame :: proc(w: ^Window) -> Rect {
	i := impl(w)
	x, y: c.int
	sdl.GetWindowPosition(i.window, &x, &y)
	return {f32(x) * i.factor, f32(y) * i.factor, i.size.x, i.size.y}
}
window_set_frame :: proc(w: ^Window, frame: Rect) {
	i := impl(w)
	sdl.SetWindowPosition(i.window, units(frame.x, i.factor), units(frame.y, i.factor))
	sdl.SetWindowSize(i.window, units(frame.w, i.factor), units(frame.h, i.factor))
}

// There are no native parts to colour: the app draws its title bar and menus.
window_set_appearance :: proc(w: ^Window, appearance: Appearance) {}

// Where the content of a window without native title bar can be taken to move the window. X11 and Wayland want to know before the button
// goes down, so window_begin_drag comes too late there; `at` is asked while the pointer moves, outside of other callbacks.
window_set_title_area :: proc(w: ^Window, data: rawptr, at: proc(data: rawptr, pos: Vec2) -> bool) {
	i := impl(w)
	i.title_data, i.title_at = data, at
}

// See window_set_title_area: the window manager already moves the window when the press arrives.
window_begin_drag :: proc(w: ^Window) {}

window_title_double_click :: proc(w: ^Window) { window_toggle_maximized(w) }

// The app draws the buttons as part of its content.
window_controls_rect :: proc(w: ^Window) -> Rect { return {} }
window_set_controls_position :: proc(w: ^Window, position: Maybe(Vec2)) {}

@(private = "file")
hit_test :: proc "c" (_: ^sdl.Window, area: ^sdl.Point, data: rawptr) -> sdl.HitTestResult {
	context = app.ctx
	w := (^Window_Impl)(data)
	if w.destroyed || w.depth > 0 do return .NORMAL
	pos := Vec2{f32(area.x), f32(area.y)} * w.factor
	w.hit = hit_at(w, pos)
	return w.hit
}

@(private = "file")
hit_at :: proc(w: ^Window_Impl, pos: Vec2) -> sdl.HitTestResult {
	if w.buttons != {} do return .NORMAL
	flags := sdl.GetWindowFlags(w.window)
	if .FULLSCREEN in flags do return .NORMAL
	if .MAXIMIZED not_in flags {
		right, bottom := w.size.x - pos.x, w.size.y - pos.y
		if min(pos.x, pos.y, right, bottom) < EDGE {
			switch {
			case pos.x < CORNER && pos.y < CORNER:  return .RESIZE_TOPLEFT
			case right < CORNER && pos.y < CORNER:  return .RESIZE_TOPRIGHT
			case pos.x < CORNER && bottom < CORNER: return .RESIZE_BOTTOMLEFT
			case right < CORNER && bottom < CORNER: return .RESIZE_BOTTOMRIGHT
			case pos.x < EDGE:                      return .RESIZE_LEFT
			case pos.y < EDGE:                      return .RESIZE_TOP
			case right < EDGE:                      return .RESIZE_RIGHT
			}
			return .RESIZE_BOTTOM
		}
	}
	if w.title_at == nil do return .NORMAL
	// The second press of a double click belongs to the content
	if clock() - w.title_press.time < DOUBLE_CLICK && near(pos, w.title_press.pos) do return .NORMAL
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return .DRAGGABLE if w.title_at(w.title_data, pos) else .NORMAL
}

@(private)
near :: proc(a, b: Vec2) -> bool { return abs(a.x - b.x) <= 5 && abs(a.y - b.y) <= 5 }

// ---- Events

@(private = "file")
state_changed :: proc(w: ^Window_Impl) {
	if w.destroyed do return
	state := window_state(&w.base)
	if state == w.last_state do return
	w.last_state = state
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if h := w.state_handler; h.call != nil do h.call(h.data, &w.base, state)
}

@(private = "file")
set_focused :: proc(w: ^Window_Impl, focused: bool) {
	if w.focused == focused do return
	w.focused = focused
	if !focused do input_focus_lost(w)
	window_dispatch(w, Focus_Event{focused})
}

@(private)
window_event :: proc(w: ^Window_Impl, e: ^sdl.WindowEvent) {
	#partial switch e.type {
	case .WINDOW_CLOSE_REQUESTED: window_dispatch(w, Close_Event{})
	case .WINDOW_FOCUS_GAINED:    set_focused(w, true)
	case .WINDOW_FOCUS_LOST:      set_focused(w, false)
	case .WINDOW_MOUSE_ENTER:     mouse_crossed(w, true)
	case .WINDOW_MOUSE_LEAVE:     mouse_crossed(w, false)
	case .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_DISPLAY_CHANGED, .WINDOW_DISPLAY_SCALE_CHANGED:
		geometry_changed(w)
	case .WINDOW_EXPOSED:
		surface_repair(&w.surface)
		state_changed(w)
	case .WINDOW_HIT_TEST:
		// The window manager moves or resizes the window now and the press never comes. The content hears of it, so that menus close
		if w.hit != .DRAGGABLE do return
		// Twice for one press, as in mouse_event
		again := i64(e.timestamp) - w.title_hit < 3_000_000
		w.title_hit = i64(e.timestamp)
		if !again do title_pressed(w)
	case .WINDOW_SHOWN, .WINDOW_HIDDEN, .WINDOW_MINIMIZED, .WINDOW_MAXIMIZED, .WINDOW_RESTORED, .WINDOW_OCCLUDED,
	     .WINDOW_ENTER_FULLSCREEN, .WINDOW_LEAVE_FULLSCREEN:
		state_changed(w)
	}
}
