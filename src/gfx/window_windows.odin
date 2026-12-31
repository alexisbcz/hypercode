// Win32 windows: geometry with one scale per monitor, frames, state, and a frame without the title bar of the system.
//
// With `hidden_titlebar` the content reaches the upper edge and the app draws the buttons for minimise, maximise and close. The window keeps the
// styles of an ordinary one, so shadow, rounded corners, animations and snapping stay. What the app must know:
// - The buttons are expected in the upper right corner, each CONTROL_WIDTH points wide and CONTROL_HEIGHT high, in this order: minimise,
//   maximise, close. window_set_controls_position moves the upper left corner of the group.
// - The maximise button belongs to the system for hit testing: that opens the snap layouts of Windows 11. Mouse_Events over it arrive as over
//   everything else.
// - The upper 8 points or so resize the window, also over the buttons, as in other programs.
package gfx

import "base:runtime"
import "core:math"
import win "core:sys/windows"

@(private = "file") CONTROL_WIDTH :: 46
@(private = "file") CONTROL_HEIGHT :: 35

@(private = "file") STYLE :: win.WS_OVERLAPPEDWINDOW
@(private = "file") WM_BEGIN_DRAG :: win.WM_APP + 1

@(private)
Ime_Op :: struct {
	kind:             enum u8 { Insert, Mark },
	text:             string16, // heap
	selection_start, selection_length: int,
}

@(private)
Window_Impl :: struct {
	using base:      Window,
	window:          HWND,
	surface:         Window_Renderer,
	live:            bool, // the first events were delivered; nothing else before them
	frame_requested: bool,
	synchronous:     bool, // drawing inside a resize
	presented:       bool,
	user:            rawptr,
	on_event:        proc(user: rawptr, w: ^Window, e: Event) -> bool,
	state_handler:   Window_State_Handler,
	last_state:      Window_State,
	size, min_size:  Vec2,
	scale:           f32,
	hidden_titlebar: bool,
	appearance:      Appearance,
	controls:        Maybe(Vec2), // custom position of the buttons
	placing:         bool, // window_set_frame knows the size, whatever the monitor suggests
	depth:           int, // running callbacks; the struct is freed when it returns to 0
	destroyed:       bool,
	focused:         bool,
	fullscreen:      bool,
	before_fullscreen: win.WINDOWPLACEMENT,

	// Input (input_windows.odin)
	cursor:          Cursor,
	mouse_inside:    bool,
	last_pos:        [2]i32, // client pixels
	buttons:         Mouse_Buttons,
	capture_moves:   bool, // the mouse goes to the system on purpose
	click:           struct { button: Mouse_Button, time: u32, pos: [2]i32, count: int },
	wheel_precise_until: f64,
	fake_control:    bool, // the left Ctrl that comes with AltGr is down
	high_surrogate:  u16,
	ime_enabled:     bool,
	ime_rect:        Rect,
	in_key_down:     bool,
	ime_ops:         [dynamic]Ime_Op,
	composing:       bool, // Start was dispatched and End was not

	// Drag and drop (drag_windows.odin)
	drop_target:     Drop_Target,
	drop_paths:      []string, // heap, while a drag is over the window
	drop_text:       string16,
	drop_accepted:   bool,
}

// ---- Callback bookkeeping

@(private)
impl :: #force_inline proc "contextless" (w: ^Window) -> ^Window_Impl { return (^Window_Impl)(w) }

@(private)
window_alive :: proc(w: ^Window_Impl) -> bool {
	for other in app.windows do if other == w do return true
	return false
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
	if w.destroyed || !w.live || w.on_event == nil do return false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return w.on_event(w.user, &w.base, e)
}

// ---- Scales

@(private = "file")
scale_of_monitor :: proc(monitor: win.HMONITOR) -> f32 {
	x, y: u32
	if !ok_hr(win.GetDpiForMonitor(monitor, .MDT_EFFECTIVE_DPI, &x, &y)) || x == 0 do return 1
	return f32(x) / 96
}

// Positions on the desktop are pixels divided by this, whatever monitor they are on: with a scale per monitor there would be gaps.
@(private = "file")
desktop_scale :: proc() -> f32 { return scale_of_monitor(win.MonitorFromPoint({}, .MONITOR_DEFAULTTOPRIMARY)) }

@(private = "file")
round_i32 :: proc(v: f32) -> i32 { return i32(math.floor(v + 0.5)) }

@(private = "file")
monitor_info :: proc(monitor: win.HMONITOR) -> win.MONITORINFO {
	info := win.MONITORINFO{cbSize = size_of(win.MONITORINFO)}
	win.GetMonitorInfoW(monitor, &info)
	return info
}

@(private = "file")
dpi_of :: proc(w: ^Window_Impl) -> u32 { return u32(w.scale * 96 + 0.5) }

// Thickness of the invisible edge that resizes a window, in pixels.
@(private = "file")
frame_thickness :: proc(dpi: u32) -> i32 {
	SM_CXPADDEDBORDER :: 92
	return win.GetSystemMetricsForDpi(win.SM_CYSIZEFRAME, dpi) + win.GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi)
}

// How much wider and higher the window is than its content.
@(private = "file")
frame_extra :: proc(hidden_titlebar: bool, dpi: u32) -> [2]i32 {
	r: RECT
	win.AdjustWindowRectExForDpi(&r, STYLE, false, 0, dpi)
	return {r.right - r.left, r.bottom if hidden_titlebar else r.bottom - r.top}
}

// ---- Life cycle

// Creates and shows a window. desc.size and min_size are content sizes; desc.position is the top-left corner of the frame in
// global coordinates (origin at the primary screen's top-left, y down), centered if absent. The window belongs to the caller
// until window_destroy.
window_create :: proc(desc: Window_Desc) -> ^Window {
	context.allocator = app.ctx.allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	w := new(Window_Impl)
	w.user, w.on_event = desc.user, desc.on_event
	w.hidden_titlebar = desc.hidden_titlebar
	w.min_size = desc.min_size
	w.ime_enabled = true
	w.ime_ops.allocator = context.allocator

	size := Vec2{desc.size.x if desc.size.x > 0 else 1024, desc.size.y if desc.size.y > 0 else 768}
	monitor := win.MonitorFromPoint({}, .MONITOR_DEFAULTTOPRIMARY)
	corner: [2]i32
	position, placed := desc.position.?
	if placed {
		k := desktop_scale()
		corner = {round_i32(position.x * k), round_i32(position.y * k)}
		monitor = win.MonitorFromPoint({corner.x, corner.y}, .MONITOR_DEFAULTTONEAREST)
	}
	w.scale = scale_of_monitor(monitor)
	area := monitor_info(monitor).rcWork
	extra := frame_extra(desc.hidden_titlebar, dpi_of(w))
	outer := [2]i32{round_i32(size.x * w.scale) + extra.x, round_i32(size.y * w.scale) + extra.y}
	outer = {min(outer.x, area.right - area.left), min(outer.y, area.bottom - area.top)}
	if !placed do corner = {area.left + (area.right - area.left - outer.x) / 2, area.top + (area.bottom - area.top - outer.y) / 2}

	append(&app.windows, w)
	w.window = win.CreateWindowExW(0, cstring16(&WINDOW_CLASS[0]), wide(desc.title), STYLE, corner.x, corner.y, outer.x, outer.y, nil, nil, app.instance, w)
	assert(w.window != nil, "gfx: CreateWindowExW failed")
	w.surface = surface_create(w.window)
	window_apply_appearance(w)
	window_set_icon(w)
	if desc.hidden_titlebar {
		// One line of frame that is drawn by the compositor keeps the shadow
		margins := win.MARGINS{cyTopHeight = 1}
		_ = win.DwmExtendFrameIntoClientArea(w.window, &margins)
		win.SetWindowPos(w.window, nil, 0, 0, 0, 0, win.SWP_FRAMECHANGED | win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_NOZORDER | win.SWP_NOACTIVATE)
	}
	drop_register(w)
	w.size = {} // the messages of the creation came before the surface
	update_geometry(w)
	win.ShowWindow(w.window, win.SW_SHOW)
	win.SetForegroundWindow(w.window)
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
	w.live = true
	window_dispatch(w, app_appearance())
	window_dispatch(w, Resize_Event{w.size, w.scale})
	if w.focused do window_dispatch(w, Focus_Event{true})
	if w.frame_requested do clock_request()
}

// Closes the window at once. Safe inside its own callbacks; `w` is invalid afterwards.
window_destroy :: proc(w: ^Window) {
	context.allocator = app.ctx.allocator
	i := impl(w)
	if i == nil || i.destroyed do return
	window_enter(i)
	i.destroyed = true
	for other, index in app.windows do if other == i {
		ordered_remove(&app.windows, index)
		break
	}
	_ = RevokeDragDrop(i.window)
	surface_destroy(&i.surface) // before its window
	win.SetWindowLongPtrW(i.window, win.GWLP_USERDATA, 0)
	win.DestroyWindow(i.window)
	i.window = nil
	window_leave(i)
}

@(private = "file")
window_free :: proc(w: ^Window_Impl) {
	context.allocator = app.ctx.allocator
	drop_clear(w)
	for op in w.ime_ops do delete(op.text)
	delete(w.ime_ops)
	free(w)
}

// ---- Geometry and frames

// Reads size and scale from the window; true if they changed.
@(private = "file")
update_geometry :: proc(w: ^Window_Impl) -> bool {
	client: RECT
	if win.IsIconic(w.window) || !win.GetClientRect(w.window, &client) do return false
	scale := f32(max(win.GetDpiForWindow(w.window), 48)) / 96
	size := Vec2{f32(client.right), f32(client.bottom)} / scale
	if client.right <= 0 || client.bottom <= 0 || (size == w.size && scale == w.scale) do return false
	w.size, w.scale = size, scale
	surface_resize(&w.surface, int(client.right), int(client.bottom))
	return true
}

@(private = "file")
geometry_changed :: proc(w: ^Window_Impl) {
	if w.window == nil || !update_geometry(w) do return
	window_dispatch(w, Resize_Event{w.size, w.scale})
	if w.destroyed || !w.live || !w.frame_requested do return
	// Draw now, so that content and frame change together
	w.synchronous = true
	w.frame_requested = false
	window_dispatch(w, Frame_Event{now()})
	w.synchronous = false
}

@(private)
window_can_draw :: proc(w: ^Window_Impl) -> bool { return w.live && !w.destroyed && !win.IsIconic(w.window) && bool(win.IsWindowVisible(w.window)) }

@(private)
window_tick :: proc(w: ^Window_Impl) {
	if !w.frame_requested || !window_can_draw(w) do return
	window_enter(w)
	defer window_leave(w)
	w.frame_requested = false
	window_dispatch(w, Frame_Event{now()})
}

// Asks for one Frame_Event at the next display refresh. Frame_Event.time is in seconds of the host clock. Nothing is delivered while the window
// is minimized; the request stays pending.
window_request_frame :: proc(w: ^Window) {
	i := impl(w)
	if i.destroyed do return
	i.frame_requested = true
	if window_can_draw(i) do clock_request()
}

// Draws the commands and shows them at the next refresh. Normally called from a Frame_Event. The slice is only read here.
window_present :: proc(w: ^Window, commands: []Command, clear: Color) {
	i := impl(w)
	if i.destroyed do return
	if surface_present(&i.surface, commands, i.scale, clear, i.synchronous) do i.presented = true
	else do window_request_frame(w)
}

// Content size in points and device pixels per point.
window_size :: proc(w: ^Window) -> (Vec2, f32) {
	i := impl(w)
	return i.size, i.scale
}

// ---- Properties

window_set_title :: proc(w: ^Window, title: string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	win.SetWindowTextW(impl(w).window, wide(title))
}

// Windows has no mark for this; the app shows it in the title.
window_set_edited :: proc(w: ^Window, edited: bool) {}

// Windows shows the program, not the document.
window_set_document_path :: proc(w: ^Window, path: string) {}

// Brings the window to the front, un-minimizes it and gives it the keyboard. If another program is in use, Windows may only let the button in
// the taskbar flash.
window_focus :: proc(w: ^Window) {
	i := impl(w)
	if win.IsIconic(i.window) do win.ShowWindow(i.window, win.SW_RESTORE)
	win.SetForegroundWindow(i.window)
	win.SetFocus(i.window)
}

window_is_focused :: proc(w: ^Window) -> bool { return impl(w).focused }
window_minimize :: proc(w: ^Window) { win.ShowWindow(impl(w).window, win.SW_MINIMIZE) }

window_toggle_maximized :: proc(w: ^Window) {
	i := impl(w)
	if i.fullscreen do return
	win.ShowWindow(i.window, win.SW_RESTORE if win.IsZoomed(i.window) else win.SW_MAXIMIZE)
}

window_set_fullscreen :: proc(w: ^Window, fullscreen: bool) {
	i := impl(w)
	if i.fullscreen == fullscreen || i.destroyed do return
	window_enter(i)
	defer window_leave(i)
	style := u32(win.GetWindowLongPtrW(i.window, win.GWL_STYLE))
	if fullscreen {
		i.before_fullscreen = {length = size_of(win.WINDOWPLACEMENT)}
		win.GetWindowPlacement(i.window, &i.before_fullscreen)
		if win.IsIconic(i.window) do win.ShowWindow(i.window, win.SW_RESTORE)
		area := monitor_info(win.MonitorFromWindow(i.window, .MONITOR_DEFAULTTONEAREST)).rcMonitor
		i.fullscreen = true
		win.SetWindowLongPtrW(i.window, win.GWL_STYLE, int(style & ~(STYLE | win.WS_MAXIMIZE)))
		TOP :: HWND(uintptr(0))
		win.SetWindowPos(i.window, TOP, area.left, area.top, area.right - area.left, area.bottom - area.top, win.SWP_FRAMECHANGED | win.SWP_NOOWNERZORDER)
	} else {
		i.fullscreen = false
		win.SetWindowLongPtrW(i.window, win.GWL_STYLE, int(style | STYLE))
		if i.before_fullscreen.showCmd == u32(win.SW_SHOWMINIMIZED) do i.before_fullscreen.showCmd = u32(win.SW_SHOWNORMAL)
		win.SetWindowPlacement(i.window, &i.before_fullscreen)
		win.SetWindowPos(i.window, nil, 0, 0, 0, 0, win.SWP_FRAMECHANGED | win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_NOZORDER | win.SWP_NOOWNERZORDER)
	}
	geometry_changed(i)
	state_changed(i)
}

window_state :: proc(w: ^Window) -> Window_State {
	i := impl(w)
	minimized := bool(win.IsIconic(i.window))
	return {
		fullscreen = i.fullscreen,
		maximized = !i.fullscreen && bool(win.IsZoomed(i.window)),
		minimized = minimized,
		visible = !minimized && bool(win.IsWindowVisible(i.window)),
	}
}

// Called whenever window_state changes.
window_set_state_handler :: proc(w: ^Window, handler: Window_State_Handler) { impl(w).state_handler = handler }

@(private = "file")
state_changed :: proc(w: ^Window_Impl) {
	if w.destroyed || w.window == nil || !w.live do return
	state := window_state(&w.base)
	if state == w.last_state do return
	w.last_state = state
	if state.visible && w.frame_requested do clock_request()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if h := w.state_handler; h.call != nil do h.call(h.data, &w.base, state)
}

// Outer frame in global coordinates (see window_create), for saving and restoring: the one of the window when it is neither maximized,
// minimized nor in full screen.
window_frame :: proc(w: ^Window) -> Rect {
	i := impl(w)
	r: RECT
	if i.fullscreen || win.IsZoomed(i.window) || win.IsIconic(i.window) {
		placement := win.WINDOWPLACEMENT{length = size_of(win.WINDOWPLACEMENT)}
		if i.fullscreen do placement = i.before_fullscreen
		else do win.GetWindowPlacement(i.window, &placement)
		r = placement.rcNormalPosition
		// Relative to the work area, unlike all other rectangles
		info := monitor_info(win.MonitorFromRect(&r, .MONITOR_DEFAULTTONEAREST))
		dx, dy := info.rcWork.left - info.rcMonitor.left, info.rcWork.top - info.rcMonitor.top
		r = {r.left + dx, r.top + dy, r.right + dx, r.bottom + dy}
	} else {
		win.GetWindowRect(i.window, &r)
	}
	k := desktop_scale()
	return {f32(r.left) / k, f32(r.top) / k, f32(r.right - r.left) / i.scale, f32(r.bottom - r.top) / i.scale}
}

// Restores a frame of window_frame. It is moved onto a monitor if it is on none now.
window_set_frame :: proc(w: ^Window, frame: Rect) {
	i := impl(w)
	if i.fullscreen do window_set_fullscreen(w, false)
	if win.IsZoomed(i.window) || win.IsIconic(i.window) do win.ShowWindow(i.window, win.SW_RESTORE)
	k := desktop_scale()
	x, y := round_i32(frame.x * k), round_i32(frame.y * k)
	guess := RECT{x, y, x + max(1, round_i32(frame.w * k)), y + max(1, round_i32(frame.h * k))}
	monitor := win.MonitorFromRect(&guess, .MONITOR_DEFAULTTONEAREST)
	scale := scale_of_monitor(monitor)
	width, height := round_i32(frame.w * scale), round_i32(frame.h * scale)
	area := monitor_info(monitor).rcWork
	KEEP :: 100 // that much of the title area stays reachable
	x = clamp(x, area.left - max(width - KEEP, 0), max(area.right - KEEP, area.left))
	y = clamp(y, area.top, max(area.bottom - KEEP, area.top))
	i.placing = true
	// Twice: on the way to a monitor with another scale the first call only brings it there
	for _ in 0 ..< 2 do win.SetWindowPos(i.window, nil, x, y, width, height, win.SWP_NOZORDER | win.SWP_NOACTIVATE)
	i.placing = false
}

// Appearance of native parts (title bar, border) so that they fit the color theme. Does not change what app_appearance and Appearance_Event
// report.
window_set_appearance :: proc(w: ^Window, appearance: Appearance) {
	impl(w).appearance = appearance
	window_apply_appearance(impl(w))
}

@(private)
window_apply_appearance :: proc(w: ^Window_Impl) {
	dark := BOOL(is_dark(w))
	USE_DARK, USE_DARK_BEFORE_20H1 :: 20, 19
	if !ok_hr(win.DwmSetWindowAttribute(w.window, USE_DARK, &dark, size_of(dark))) {
		_ = win.DwmSetWindowAttribute(w.window, USE_DARK_BEFORE_20H1, &dark, size_of(dark)) // only a color
	}
}

@(private = "file")
is_dark :: proc(w: ^Window_Impl) -> bool { return app.appearance.dark if w.appearance == .System else w.appearance == .Dark }

// Moves the window with the pointer until the button is released. Call from the Mouse_Event that pressed the title area.
window_begin_drag :: proc(w: ^Window) {
	i := impl(w)
	if .Left not_in i.buttons || i.fullscreen do return
	// Later: the system runs its own loop until the release
	win.PostMessageW(i.window, WM_BEGIN_DRAG, 0, 0)
}

@(private = "file")
drag_run :: proc(w: ^Window_Impl) {
	if .Left in w.buttons && left_button_is_down() {
		w.capture_moves = true
		win.ReleaseCapture()
		p: POINT
		win.GetCursorPos(&p)
		win.SendMessageW(w.window, win.WM_NCLBUTTONDOWN, win.HTCAPTION, int(u32(u16(p.x)) | u32(u16(p.y)) << 16))
		w.capture_moves = false
	}
	if !w.destroyed do sync_buttons(w)
}

// What a double-click on the title area does.
window_title_double_click :: proc(w: ^Window) { window_toggle_maximized(w) }

// The area covered by buttons of the system, which is empty here: the app draws them all.
window_controls_rect :: proc(w: ^Window) -> Rect { return {} }

// Tells where the app has drawn its buttons: the top-left corner of the first one. They reach to the right edge. Nil: CONTROL_WIDTH each.
window_set_controls_position :: proc(w: ^Window, position: Maybe(Vec2)) { impl(w).controls = position }

// In points.
@(private = "file")
maximize_button :: proc(w: ^Window_Impl) -> Rect {
	if position, ok := w.controls.?; ok && position.x < w.size.x {
		width := (w.size.x - position.x) / 3
		return {position.x + width, 0, width, max(CONTROL_HEIGHT, position.y * 2)}
	}
	return {w.size.x - 2 * CONTROL_WIDTH, 0, CONTROL_WIDTH, CONTROL_HEIGHT}
}

// ---- Window procedure

// Leaves the borders at the sides and below to the system and takes the title bar for the content.
@(private = "file")
calculate_client :: proc(w: ^Window_Impl, area: ^RECT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	if w.fullscreen do return 0
	top := area.top
	result := win.DefWindowProcW(w.window, win.WM_NCCALCSIZE, wparam, lparam)
	if result != 0 do return result
	area.top = top
	if !win.IsZoomed(w.window) do return 0
	// A maximized window is larger than the screen by its borders
	monitor := win.MonitorFromWindow(w.window, .MONITOR_DEFAULTTONEAREST)
	area.top += frame_thickness(u32(scale_of_monitor(monitor) * 96 + 0.5))
	// A taskbar that hides itself needs one free line at its edge to come out
	info := monitor_info(monitor)
	for edge in ([4]u32{win.ABE_LEFT, win.ABE_TOP, win.ABE_RIGHT, win.ABE_BOTTOM}) {
		ABM_GETAUTOHIDEBAREX :: 0xB
		bar := win.APPBARDATA{cbSize = size_of(win.APPBARDATA), uEdge = edge, rc = info.rcMonitor}
		if win.SHAppBarMessage(ABM_GETAUTOHIDEBAREX, &bar) == 0 do continue
		switch edge {
		case win.ABE_LEFT:   area.left += 1
		case win.ABE_TOP:    area.top += 1
		case win.ABE_RIGHT:  area.right -= 1
		case win.ABE_BOTTOM: area.bottom -= 1
		}
	}
	return 0
}

@(private = "file")
hit_test :: proc(w: ^Window_Impl, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	hit := win.DefWindowProcW(w.window, win.WM_NCHITTEST, wparam, lparam)
	if !w.hidden_titlebar || w.fullscreen do return hit
	frame: RECT
	win.GetWindowRect(w.window, &frame)
	x, y := low_i16(lparam), high_i16(lparam)
	edge := frame_thickness(dpi_of(w))
	if !win.IsZoomed(w.window) && y < frame.top + edge {
		if x < frame.left + 2 * edge do return win.HTTOPLEFT
		if x >= frame.right - 2 * edge do return win.HTTOPRIGHT
		return win.HTTOP
	}
	if hit != win.HTCLIENT && hit != win.HTCAPTION do return hit
	p := POINT{x, y}
	win.ScreenToClient(w.window, &p)
	at := Vec2{f32(p.x), f32(p.y)} / w.scale
	b := maximize_button(w)
	if at.x >= b.x && at.x < b.x + b.w && at.y >= b.y && at.y < b.y + b.h && at.y >= 0 do return win.HTMAXBUTTON
	return win.HTCLIENT
}

@(private = "file")
erase :: proc(w: ^Window_Impl, dc: win.HDC) {
	if w.presented do return
	// Before the first frame, instead of a white flash
	area: RECT
	win.GetClientRect(w.window, &area)
	brush := win.CreateSolidBrush(0x1F1F1F if is_dark(w) else 0xFFFFFF)
	win.FillRect(dc, &area, brush)
	win.DeleteObject(win.HGDIOBJ(brush))
}

@(private)
window_procedure :: proc "system" (window: HWND, message: u32, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	context = app.ctx
	if message == win.WM_NCCREATE {
		create := (^win.CREATESTRUCTW)(uintptr(lparam))
		w := (^Window_Impl)(create.lpCreateParams)
		w.window = window
		win.SetWindowLongPtrW(window, win.GWLP_USERDATA, int(uintptr(w)))
	}
	w := (^Window_Impl)(uintptr(win.GetWindowLongPtrW(window, win.GWLP_USERDATA)))
	if w == nil || w.destroyed do return win.DefWindowProcW(window, message, wparam, lparam)
	window_enter(w)
	defer window_leave(w)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	switch message {
	case win.WM_NCCALCSIZE:
		if w.hidden_titlebar {
			// Both forms of the message begin with the rectangle
			return calculate_client(w, (^RECT)(uintptr(lparam)), wparam, lparam)
		}
	case win.WM_NCHITTEST:
		return hit_test(w, wparam, lparam)
	case win.WM_NCACTIVATE:
		// -1: do not paint a title bar
		if w.hidden_titlebar do return win.DefWindowProcW(window, message, wparam, -1)
	case win.WM_ERASEBKGND:
		erase(w, win.HDC(uintptr(wparam)))
		return 1
	case win.WM_GETMINMAXINFO:
		result := win.DefWindowProcW(window, message, wparam, lparam)
		if w.min_size != {} {
			info := (^win.MINMAXINFO)(uintptr(lparam))
			extra := frame_extra(w.hidden_titlebar, dpi_of(w))
			info.ptMinTrackSize = {round_i32(w.min_size.x * w.scale) + extra.x, round_i32(w.min_size.y * w.scale) + extra.y}
		}
		return result
	case win.WM_SIZE:
		geometry_changed(w)
		state_changed(w)
		return 0
	case win.WM_SHOWWINDOW:
		state_changed(w)
	case win.WM_DPICHANGED:
		if !w.placing {
			r := (^RECT)(uintptr(lparam))
			win.SetWindowPos(window, nil, r.left, r.top, r.right - r.left, r.bottom - r.top, win.SWP_NOZORDER | win.SWP_NOACTIVATE)
		}
		geometry_changed(w) // also when the size in pixels stays
		return 0
	case win.WM_CLOSE:
		window_dispatch(w, Close_Event{})
		return 0
	case win.WM_QUERYENDSESSION: // the hub asks the application
		return 1
	case win.WM_SETFOCUS, win.WM_KILLFOCUS:
		focused := message == win.WM_SETFOCUS
		if w.focused == focused do return 0
		w.focused = focused
		if !focused do input_focus_lost(w)
		window_dispatch(w, Focus_Event{focused})
		return 0
	case win.WM_ACTIVATEAPP:
		active_changed(wparam != 0)
	case win.WM_SYSCOMMAND:
		// Alt alone would open the system menu; the menu bar of the app wants it. Alt+Space still does.
		if wparam & 0xFFF0 == win.SC_KEYMENU && lparam != ' ' do return 0
	case WM_BEGIN_DRAG:
		drag_run(w)
		return 0
	}
	if result, handled := input_message(w, message, wparam, lparam); handled do return result
	return win.DefWindowProcW(window, message, wparam, lparam)
}
