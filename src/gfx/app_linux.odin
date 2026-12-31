// SDL: start-up, main loop, posting from other threads, appearance, application events.
//
// One loop serves events, posted calls and frames, in that order. Nothing in it opens a nested loop.
package gfx

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:sync"
import "core:time"
import sdl "vendor:sdl3"

@(private = "file")
Post :: struct { data: rawptr, call: proc(data: rawptr) }

@(private)
App :: struct {
	ctx:      runtime.Context, // what every callback of SDL runs with
	ready:    bool,
	x11:      bool,
	windows:  [dynamic]^Window_Impl,
	handlers: App_Handlers,
	active:   bool,
	quitting: bool,
	icon:     ^sdl.Surface,
	cursors:  [Cursor]^sdl.Cursor,
	clipboard_changes: int,
}
@(private)
app: App

// Filled from any thread, so it is separate from `app` and uses the thread-safe heap allocator.
@(private = "file")
posts: struct {
	mutex: sync.Mutex,
	items: [dynamic]Post,
	head:  int,
	event: u32, // the SDL event that wakes the loop, 0 before app_init
}

@(private = "file")
wake :: proc(type: u32) {
	e: sdl.Event
	e.type = sdl.EventType(type)
	_ = sdl.PushEvent(&e)
}

@(private = "file")
run_posts :: proc() {
	sync.lock(&posts.mutex)
	count := len(posts.items) - posts.head
	sync.unlock(&posts.mutex)
	for _ in 0 ..< count {
		sync.lock(&posts.mutex)
		post := posts.items[posts.head]
		posts.head += 1
		if posts.head == len(posts.items) {
			clear(&posts.items)
			posts.head = 0
		}
		sync.unlock(&posts.mutex)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		post.call(post.data)
		if app.quitting do break
	}
}

@(private = "file")
has_posts :: proc() -> bool {
	sync.guard(&posts.mutex)
	return posts.head < len(posts.items)
}

// Runs `call` on the main thread on a later turn of the loop, in order. Any thread, also before app_init.
app_post :: proc(data: rawptr, call: proc(data: rawptr)) {
	sync.lock(&posts.mutex)
	if posts.items.allocator.procedure == nil do posts.items.allocator = runtime.heap_allocator()
	first := posts.head == len(posts.items)
	append(&posts.items, Post{data, call})
	type := posts.event
	sync.unlock(&posts.mutex)
	if first && type != 0 do wake(type)
}

// Connects to the display and makes the OpenGL context. Main thread only; the calling context (allocator, logger) is used for all later
// callbacks. False when there is no display or no usable OpenGL.
app_init :: proc() -> bool {
	if app.ready do return true
	app.ctx = context
	_ = sdl.SetAppMetadata("Hypercode", nil, "dev.hypercode.app") // also the application id on Wayland and the window class on X11
	sdl.SetHint("SDL_KEYCODE_OPTIONS", "none") // keys as the layout has them
	sdl.SetHint("SDL_MOUSE_FOCUS_CLICKTHROUGH", "1")
	sdl.SetHint("SDL_MOUSE_DOUBLE_CLICK_RADIUS", "5")
	sdl.SetHint("SDL_QUIT_ON_LAST_WINDOW_CLOSE", "0")
	sdl.SetHint("SDL_VIDEO_ALLOW_SCREENSAVER", "1")
	sdl.SetHint("SDL_VIDEO_X11_NET_WM_BYPASS_COMPOSITOR", "0")
	if !sdl.Init({.VIDEO}) {
		fmt.eprintln("gfx: no display:", sdl.GetError())
		return false
	}
	app.x11 = sdl.GetCurrentVideoDriver() == "x11"
	type := sdl.RegisterEvents(1)
	sync.lock(&posts.mutex)
	posts.event = type
	sync.unlock(&posts.mutex)
	if !renderer_init() || !text_init() do return false
	app.ready = true
	return true
}

// Returns after app_quit, or after the user or the session ended the program.
app_run :: proc() {
	context = app.ctx
	app.quitting = false
	for !app.quitting {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		e: sdl.Event
		timeout := c.int(0) if has_posts() else frame_timeout()
		for more := sdl.WaitEventTimeout(&e, timeout); more && !app.quitting; more = sdl.PollEvent(&e) do handle_event(&e)
		if app.quitting do break
		focus_settled()
		run_posts()
		if !app.quitting do frames_run()
	}
	if call := app.handlers.on_will_quit; call != nil {
		app.handlers.on_will_quit = nil
		call(app.handlers.data)
	}
}

@(private = "file")
handle_event :: proc(e: ^sdl.Event) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	#partial switch e.type {
	case .QUIT, .TERMINATING:
		if app.handlers.on_should_quit != nil && !app.handlers.on_should_quit(app.handlers.data) do return
		app_quit()
	case .SYSTEM_THEME_CHANGED:
		broadcast_appearance()
	case .KEYMAP_CHANGED:
		keymap_changed()
	case .CLIPBOARD_UPDATE:
		if !e.clipboard.owner do app.clipboard_changes += 1
	case .WINDOW_FIRST ..= .WINDOW_LAST:
		if w := window_of(e.window.windowID); w != nil {
			window_enter(w)
			defer window_leave(w)
			window_event(w, &e.window)
		}
	case .KEY_DOWN, .KEY_UP, .TEXT_EDITING, .TEXT_INPUT:
		// The window id is at the same place in all of these
		if w := window_of(e.key.windowID); w != nil {
			window_enter(w)
			defer window_leave(w)
			keyboard_event(w, e)
		}
	case .MOUSE_MOTION, .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP, .MOUSE_WHEEL:
		if w := window_of(e.motion.windowID); w != nil {
			window_enter(w)
			defer window_leave(w)
			mouse_event(w, e)
		}
	case .PINCH_UPDATE:
		if w := window_of(e.pinch.windowID); w != nil {
			window_enter(w)
			defer window_leave(w)
			pinch_event(w, e.pinch.scale)
		}
	case .DROP_FILE, .DROP_TEXT, .DROP_BEGIN, .DROP_COMPLETE, .DROP_POSITION:
		if w := window_of(e.drop.windowID); w != nil {
			window_enter(w)
			defer window_leave(w)
			drop_event(w, &e.drop)
		}
	}
}

// The focus moves from one window to another with two events: only what is left after both counts.
@(private = "file")
focus_settled :: proc() {
	active := false
	for w in app.windows do active |= w.focused
	if active == app.active do return
	app.active = active
	if app.handlers.on_active != nil do app.handlers.on_active(app.handlers.data, active)
}

// Ends app_run without asking on_should_quit. Main thread.
app_quit :: proc() { app.quitting = true }

app_set_handlers :: proc(handlers: App_Handlers) { app.handlers = handlers }

// The icon of the windows, where the desktop does not take it from the .desktop file. `image` is any file that picture_load reads.
app_set_fallback_icon :: proc(image: []u8) {
	SIZE :: 128
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = app.ctx.allocator
	full, w, h, ok := picture_load(image)
	if !ok do return
	defer delete(full)
	pixels, nw, nh, shrunk := picture_shrink(full, w, h, SIZE)
	if !shrunk do return
	defer delete(pixels)
	surface := sdl.CreateSurface(c.int(nw), c.int(nh), .ABGR8888) // the bytes r g b a in memory
	if surface == nil do return
	for y in 0 ..< nh do copy(([^]u8)(surface.pixels)[y * int(surface.pitch):][:nw * 4], pixels[y * nw * 4:][:nw * 4])
	if app.icon != nil do sdl.DestroySurface(app.icon)
	app.icon = surface
	for win in app.windows do sdl.SetWindowIcon(win.window, surface)
}

// The colour scheme of the desktop. SDL does not tell about contrast and motion.
app_appearance :: proc() -> Appearance_Event { return {dark = sdl.GetSystemTheme() == .DARK} }

@(private = "file")
broadcast_appearance :: proc() {
	event := app_appearance()
	windows := make([]^Window_Impl, len(app.windows), context.temp_allocator)
	copy(windows, app.windows[:])
	for w in windows do if window_alive(w) {
		window_enter(w)
		window_dispatch(w, event)
		window_leave(w)
	}
}

// Nanoseconds of the monotonic clock.
@(private)
clock :: proc() -> i64 { return time.tick_now()._nsec }
