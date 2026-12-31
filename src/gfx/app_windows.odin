// Start-up, message loop, posting from other threads, frame clock, appearance, application events.
//
// A hidden window ("the hub") gets everything that belongs to no visible window: posted calls, ticks of the frame clock, changes of the system
// settings, the end of the session. Its messages are also delivered by the message loops that Windows runs inside of menus, dialogs, dragging
// and resizing, so nothing stops there.
package gfx

import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:thread"
import win "core:sys/windows"

@(private = "file")
Post :: struct { data: rawptr, call: proc(data: rawptr) }

@(private)
App :: struct {
	ctx:          runtime.Context, // what every callback of the system runs with
	instance:     win.HINSTANCE,
	hub:          HWND,
	windows:      [dynamic]^Window_Impl,
	handlers:     App_Handlers,
	menu_data:    rawptr,
	menu_call:    Menu_Select,
	popup:        ^Popup, // the context menu that is open
	quitting:     bool,
	active:       bool, // a window of the program has the keyboard
	message:      ^win.MSG, // the one that app_run is delivering; nil inside of the loops of Windows
	appearance:   Appearance_Event,
	icon, small_icon: win.HICON,
	clock:        win.HANDLE, // event: a frame is wanted
	clock_asked:  bool, // and its tick has not arrived
	dragging_out: bool, // a drag session of ours is running
}
@(private)
app: App

// Filled from any thread, so it is separate from `app` and uses the thread-safe heap allocator.
@(private = "file")
posts: struct {
	mutex:    sync.Mutex,
	items:    [dynamic]Post,
	head:     int,
	hub:      HWND, // nil before app_init
	signaled: bool, // a message is on its way
}

@(private = "file") WM_POSTS :: win.WM_APP + 1
@(private = "file") WM_TICK :: win.WM_APP + 2

@(private)
WINDOW_CLASS := [?]u16{'H', 'y', 'p', 'e', 'r', 'c', 'o', 'd', 'e', 'W', 'i', 'n', 'd', 'o', 'w', 0}
@(private = "file")
HUB_CLASS := [?]u16{'H', 'y', 'p', 'e', 'r', 'c', 'o', 'd', 'e', 'H', 'u', 'b', 0}

@(private = "file")
run_posts :: proc() {
	sync.lock(&posts.mutex)
	posts.signaled = false
	count := len(posts.items) - posts.head
	sync.unlock(&posts.mutex)
	// Items are taken one at a time: a modal loop inside a callback keeps draining the rest of the queue.
	for _ in 0 ..< count {
		sync.lock(&posts.mutex)
		if posts.head >= len(posts.items) {
			sync.unlock(&posts.mutex)
			return
		}
		post := posts.items[posts.head]
		posts.head += 1
		if posts.head == len(posts.items) {
			clear(&posts.items)
			posts.head = 0
		} else {
			// Such a loop only runs if it is told that there is more
			signal_posts()
		}
		sync.unlock(&posts.mutex)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		post.call(post.data)
	}
}

// With the lock held.
@(private = "file")
signal_posts :: proc() {
	if posts.hub == nil || posts.signaled do return
	posts.signaled = bool(win.PostMessageW(posts.hub, WM_POSTS, 0, 0)) // false when the queue is full; the next one tries again
}

// Runs `call` on the main thread on a later turn of the message loop, in order. Any thread, also before app_init.
app_post :: proc(data: rawptr, call: proc(data: rawptr)) {
	sync.lock(&posts.mutex)
	if posts.items.allocator.procedure == nil do posts.items.allocator = runtime.heap_allocator()
	append(&posts.items, Post{data, call})
	signal_posts()
	sync.unlock(&posts.mutex)
}

// Creates the hub, the Direct3D device and the fonts. Main thread only; the calling context (allocator, logger) is used for
// all later callbacks. False when Windows is too old or nothing can draw.
app_init :: proc() -> bool {
	if app.hub != nil do return true
	app.ctx = context
	app.instance = win.HINSTANCE(win.GetModuleHandleW(nil))
	// The manifest says the same; this is for a program without one
	win.SetProcessDpiAwarenessContext(win.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
	if hr := OleInitialize(nil); !ok_hr(hr) {
		fmt.eprintfln("gfx: OleInitialize failed: %x. app_init must run on the main thread, without another COM model", u32(hr))
		return false
	}

	app.icon, app.small_icon = resource_icon(win.SM_CXICON), resource_icon(win.SM_CXSMICON)
	hub := win.WNDCLASSEXW{cbSize = size_of(win.WNDCLASSEXW), lpfnWndProc = hub_procedure, hInstance = app.instance, lpszClassName = cstring16(&HUB_CLASS[0])}
	class := win.WNDCLASSEXW{
		cbSize = size_of(win.WNDCLASSEXW), lpfnWndProc = window_procedure, hInstance = app.instance, lpszClassName = cstring16(&WINDOW_CLASS[0]),
		hIcon = app.icon, hIconSm = app.small_icon,
	}
	if win.RegisterClassExW(&hub) == 0 || win.RegisterClassExW(&class) == 0 {
		fmt.eprintln("gfx: RegisterClassExW failed:", win.GetLastError())
		return false
	}
	// Not a message-only window: those do not get broadcasts
	app.hub = win.CreateWindowExW(win.WS_EX_TOOLWINDOW, cstring16(&HUB_CLASS[0]), nil, win.WS_POPUP, 0, 0, 0, 0, nil, nil, app.instance, nil)
	if app.hub == nil {
		fmt.eprintln("gfx: CreateWindowExW failed:", win.GetLastError())
		return false
	}
	app.appearance = read_appearance()
	app.clock = win.CreateEventW(nil, false, false, nil)
	if app.clock == nil || thread.create_and_start_with_poly_data2(app.clock, app.hub, clock_run, self_cleanup = true) == nil do return false

	if !renderer_init() || !text_init() do return false
	keys_layout_changed()

	sync.lock(&posts.mutex)
	posts.hub = app.hub
	if posts.head < len(posts.items) do signal_posts() // for what was posted before
	sync.unlock(&posts.mutex)
	return true
}

// Returns after app_quit, or after the user quits. When the system ends the session the process ends without returning;
// App_Handlers.on_will_quit runs in every case.
app_run :: proc() {
	app.quitting = false
	for !app.quitting {
		message: win.MSG
		if win.GetMessageW(&message, nil, 0, 0) <= 0 do break
		app.message = &message
		win.DispatchMessageW(&message) // the windows call TranslateMessage themselves, see input_windows.odin
		app.message = nil
	}
	will_quit()
}

@(private = "file")
will_quit :: proc() {
	call := app.handlers.on_will_quit
	app.handlers.on_will_quit = nil
	if call != nil do call(app.handlers.data)
}

// Ends app_run without asking on_should_quit. Main thread.
app_quit :: proc() {
	app.quitting = true
	win.PostQuitMessage(0) // also ends the loops of menus and dialogs
}

app_set_handlers :: proc(handlers: App_Handlers) { app.handlers = handlers }

// The system appearance, independent of window_set_appearance.
app_appearance :: proc() -> Appearance_Event {
	if app.hub == nil do return read_appearance()
	return app.appearance
}

// ---- Icons

// The icon with the number 1 in the program file, which the title bar, the taskbar and the Explorer show. Nil without one.
@(private = "file")
resource_icon :: proc(metric: i32) -> win.HICON {
	ICON, DEFAULT_COLOR :: 1, 0
	size := win.GetSystemMetrics(metric)
	return win.HICON(win.LoadImageW(app.instance, cstring16(win.MAKEINTRESOURCEW(1)), ICON, size, size, DEFAULT_COLOR))
}

// The icon of the windows for a program file that has none. `image` is a PNG or an .icns file with PNGs. After app_init.
app_set_fallback_icon :: proc(image: []u8) {
	if app.icon != nil || app.hub == nil do return
	load :: proc(image: []u8, metric: i32) -> win.HICON {
		size := win.GetSystemMetrics(metric)
		picture := image
		if inner := icns_picture(image, int(size)); inner != nil do picture = inner
		if len(picture) == 0 do return nil
		VERSION :: 0x00030000
		return win.CreateIconFromResourceEx((^win.BYTE)(raw_data(picture)), u32(len(picture)), true, VERSION, size, size, 0)
	}
	app.icon, app.small_icon = load(image, win.SM_CXICON), load(image, win.SM_CXSMICON)
	for w in app.windows do window_set_icon(w)
}

@(private)
window_set_icon :: proc(w: ^Window_Impl) {
	SMALL, BIG :: 0, 1
	if app.icon != nil do win.SendMessageW(w.window, win.WM_SETICON, BIG, int(uintptr(app.icon)))
	if app.small_icon != nil do win.SendMessageW(w.window, win.WM_SETICON, SMALL, int(uintptr(app.small_icon)))
}

// ---- Appearance

// Every window of the program is told, visible or not: the first one counts.
@(private)
active_changed :: proc(active: bool) {
	if app.active == active do return
	app.active = active
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if app.handlers.on_active != nil do app.handlers.on_active(app.handlers.data, active)
}

@(private = "file")
read_appearance :: proc() -> (e: Appearance_Event) {
	light, size := u32(1), u32(size_of(u32))
	PERSONALIZE :: "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"
	RRF_RT_REG_DWORD :: 0x10
	win.RegGetValueW(win.HKEY_CURRENT_USER, PERSONALIZE, "AppsUseLightTheme", RRF_RT_REG_DWORD, nil, &light, &size)
	e.dark = light == 0

	SPI_GETHIGHCONTRAST, SPI_GETCLIENTAREAANIMATION, HCF_HIGHCONTRASTON :: 0x42, 0x1042, 1
	contrast := HIGHCONTRASTW{size = size_of(HIGHCONTRASTW)}
	if win.SystemParametersInfoW(SPI_GETHIGHCONTRAST, contrast.size, &contrast, 0) do e.high_contrast = contrast.flags & HCF_HIGHCONTRASTON != 0
	if e.high_contrast {
		// These themes have their own colors: dark when the background of windows is
		COLOR_WINDOW :: 5
		c := u32(win.GetSysColor(COLOR_WINDOW))
		e.dark = (c & 0xFF) * 299 + (c >> 8 & 0xFF) * 587 + (c >> 16 & 0xFF) * 114 < 128_000
	}
	animations: BOOL = true
	if win.SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &animations, 0) do e.reduced_motion = !animations
	return
}

@(private = "file")
settings_changed :: proc() {
	event := read_appearance()
	wheel_settings_changed()
	if event == app.appearance do return // one change in the settings gives a dozen messages
	app.appearance = event
	windows := make([]^Window_Impl, len(app.windows), context.temp_allocator)
	copy(windows, app.windows[:])
	for w in windows do if window_alive(w) {
		window_enter(w)
		window_apply_appearance(w)
		window_dispatch(w, event)
		window_leave(w)
	}
}

// ---- Frame clock: a thread that waits for the compositor, so that the main thread never does

@(private)
clock_request :: proc() {
	if app.clock_asked do return
	app.clock_asked = true
	win.SetEvent(app.clock)
}

@(private = "file")
clock_run :: proc(clock: win.HANDLE, hub: HWND) {
	ERROR_INVALID_WINDOW_HANDLE :: 1400
	for {
		if win.WaitForSingleObject(clock, win.INFINITE) != win.WAIT_OBJECT_0 do return
		before := now()
		hr := win.DwmFlush()
		// Without a display it fails or comes back at once
		if !ok_hr(hr) || now() - before < 0.0005 do win.Sleep(8)
		if !win.PostMessageW(hub, WM_TICK, 0, 0) && win.GetLastError() == ERROR_INVALID_WINDOW_HANDLE do return
	}
}

// Seconds of the host clock.
@(private)
now :: proc "contextless" () -> f64 {
	@(static) frequency: win.LARGE_INTEGER
	if frequency == 0 do win.QueryPerformanceFrequency(&frequency)
	counter: win.LARGE_INTEGER
	win.QueryPerformanceCounter(&counter)
	return f64(counter) / f64(frequency)
}

@(private = "file")
tick :: proc() {
	app.clock_asked = false
	windows := make([]^Window_Impl, len(app.windows), context.temp_allocator)
	copy(windows, app.windows[:])
	for w in windows do if window_alive(w) do window_tick(w)
	for w in app.windows do if w.frame_requested && window_can_draw(w) do clock_request()
}

// ---- The hub

@(private = "file")
hub_procedure :: proc "system" (window: HWND, message: u32, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	context = app.ctx
	switch message {
	case WM_POSTS:
		run_posts()
		return 0
	case WM_TICK:
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		tick()
		return 0
	case win.WM_SETTINGCHANGE, win.WM_THEMECHANGED, win.WM_SYSCOLORCHANGE:
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		settings_changed()
		return 0
	case win.WM_ACTIVATEAPP:
		active_changed(wparam != 0)
		return 0
	case win.WM_QUERYENDSESSION:
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if app.handlers.on_should_quit != nil && !app.handlers.on_should_quit(app.handlers.data) do return 0
		return 1
	case win.WM_ENDSESSION:
		if wparam != 0 do will_quit() // the process ends when this returns
		return 0
	case win.WM_CLOSE: // from the task manager and installers, politely
		if app.handlers.on_should_quit == nil || app.handlers.on_should_quit(app.handlers.data) do app_quit()
		return 0
	}
	return win.DefWindowProcW(window, message, wparam, lparam)
}
