// NSApplication: start-up, run loop, posting from other threads, appearance, application events.
package gfx

import "base:runtime"
import "core:sync"
import NS "core:sys/darwin/Foundation"

foreign import AppKit "system:AppKit.framework"

@(private, default_calling_convention = "c")
foreign AppKit {
	NSAppearanceNameAqua, NSAppearanceNameDarkAqua: id
	NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification: id
	NSPasteboardTypeString, NSPasteboardTypeHTML, NSPasteboardTypeFileURL: id
	NSPasteboardNameFind, NSPasteboardURLReadingFileURLsOnlyKey: id
}

@(private = "file")
Post :: struct { data: rawptr, call: proc(data: rawptr) }

@(private)
App :: struct {
	ctx:       runtime.Context, // what every Objective-C callback runs with
	ns:        id,
	delegate:  id,
	view_class, window_class, window_delegate_class: id,
	windows:   [dynamic]^Window_Impl,
	handlers:  App_Handlers,
	menu_data: rawptr,
	menu_call: Menu_Select,
	popup:     ^Popup, // the context menu that is tracking
	quitting:  bool,
}
@(private)
app: App

// Filled from any thread, so it is separate from `app` and uses the thread-safe heap allocator.
@(private = "file")
posts: struct {
	mutex:  sync.Mutex,
	items:  [dynamic]Post,
	head:   int,
	source: rawptr, // CFRunLoopSource, nil before app_init
}

@(private = "file")
EVENT_APPLICATION_DEFINED :: uint(15)

@(private = "file")
run_posts :: proc "c" (_: rawptr) {
	context = app.ctx
	sync.lock(&posts.mutex)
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
		}
		sync.unlock(&posts.mutex)
		autorelease_pool()
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		post.call(post.data)
	}
	sync.lock(&posts.mutex)
	more := posts.head < len(posts.items)
	sync.unlock(&posts.mutex)
	if more do CFRunLoopSourceSignal(posts.source)
}

// Runs `call` on the main thread on a later turn of the run loop, in order. Any thread, also before app_init.
app_post :: proc(data: rawptr, call: proc(data: rawptr)) {
	sync.lock(&posts.mutex)
	if posts.items.allocator.procedure == nil do posts.items.allocator = runtime.heap_allocator()
	append(&posts.items, Post{data, call})
	source := posts.source
	sync.unlock(&posts.mutex)
	if source != nil {
		CFRunLoopSourceSignal(source)
		CFRunLoopWakeUp(CFRunLoopGetMain())
	}
}

// Creates the application object, the Metal device and a default menu bar. Main thread only; the calling context
// (allocator, logger) is used for all later callbacks. False when there is no usable GPU.
app_init :: proc() -> bool {
	if app.ns != nil do return true
	assert(pthread_main_np() != 0, "gfx.app_init must run on the main thread")
	autorelease_pool()
	app.ctx = context
	register_classes()
	app.ns = send(id, class("HypercodeApplication"), "sharedApplication")
	send(bool, app.ns, "setActivationPolicy:", int(0))
	app.delegate = new_object("HypercodeAppDelegate")
	send(nil, app.ns, "setDelegate:", app.delegate)

	defaults := send(id, class("NSUserDefaults"), "standardUserDefaults")
	// Holding a key repeats it instead of showing the accent popup.
	send(nil, defaults, "setBool:forKey:", NO, ns_string("ApplePressAndHoldEnabled"))
	send(nil, class("NSWindow"), "setAllowsAutomaticWindowTabbing:", NO)

	options: uint = 0
	send(nil, app.ns, "addObserver:forKeyPath:options:context:", app.delegate, ns_string("effectiveAppearance"), options, rawptr(nil))
	center := send(id, send(id, class("NSWorkspace"), "sharedWorkspace"), "notificationCenter")
	send(
		nil, center, "addObserver:selector:name:object:", app.delegate, selector("hcDisplayOptionsChanged:"),
		NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification, id(nil),
	)

	layout_observe(app.delegate)

	source := CFRunLoopSourceContext{perform = run_posts}
	sync.lock(&posts.mutex)
	posts.source = CFRunLoopSourceCreate(nil, 0, &source)
	sync.unlock(&posts.mutex)
	CFRunLoopAddSource(CFRunLoopGetMain(), posts.source, kCFRunLoopCommonModes)
	CFRunLoopSourceSignal(posts.source) // for what was posted before

	if !renderer_init() do return false
	text_init()
	menu_install_default()
	return true
}

// Returns after app_quit, or after the user quits. When the system ends the session or another application asks us to
// quit, the process ends without returning; App_Handlers.on_will_quit runs in every case.
app_run :: proc() {
	autorelease_pool()
	app.quitting = false
	send(nil, app.ns, "activateIgnoringOtherApps:", YES)
	send(nil, app.ns, "run")
	will_quit()
}

@(private = "file")
will_quit :: proc() {
	call := app.handlers.on_will_quit
	app.handlers.on_will_quit = nil
	if call != nil do call(app.handlers.data)
}

// The icon in the Dock for a program that runs outside of an .app; one inside keeps the icon of its bundle, which follows the look of the
// system. `image` is a file of any type that the system reads. After app_init.
app_set_fallback_icon :: proc(image: []u8) {
	autorelease_pool()
	if send(id, send(id, class("NSBundle"), "mainBundle"), "bundleIdentifier") != nil do return
	data := send(id, class("NSData"), "dataWithBytes:length:", rawptr(raw_data(image)), uint(len(image)))
	icon := send(id, send(id, class("NSImage"), "alloc"), "initWithData:", data)
	if icon == nil do return
	send(nil, app.ns, "setApplicationIconImage:", icon)
	send(nil, icon, "release")
}

// Ends app_run without asking on_should_quit. Main thread.
app_quit :: proc() {
	app.quitting = true
	send(nil, app.ns, "stop:", id(nil))
	// The run loop only notices after an event.
	event := send(
		id, class("NSEvent"), "otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:",
		EVENT_APPLICATION_DEFINED, NSPoint{}, uint(0), f64(0), int(0), id(nil), i16(0), int(0), int(0),
	)
	send(nil, app.ns, "postEvent:atStart:", event, YES)
}

app_set_handlers :: proc(handlers: App_Handlers) { app.handlers = handlers }

// The system appearance, independent of app_set_appearance.
app_appearance :: proc() -> Appearance_Event {
	autorelease_pool()
	names := ns_array(NSAppearanceNameAqua, NSAppearanceNameDarkAqua)
	best := send(id, send(id, app.ns, "effectiveAppearance"), "bestMatchFromAppearancesWithNames:", names)
	workspace := send(id, class("NSWorkspace"), "sharedWorkspace")
	return {
		dark = best != nil && send(bool, best, "isEqualToString:", NSAppearanceNameDarkAqua),
		high_contrast = send(bool, workspace, "accessibilityDisplayShouldIncreaseContrast"),
		reduced_motion = send(bool, workspace, "accessibilityDisplayShouldReduceMotion"),
	}
}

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

// ---- Objective-C classes

@(private = "file")
application_send_event :: proc "c" (self: id, cmd: SEL, event: id) {
	KEY_UP, COMMAND :: uint(11), uint(1 << 20)
	if send(uint, event, "type") == KEY_UP && send(uint, event, "modifierFlags") & COMMAND != 0 {
		// AppKit swallows key-up events while Command is held.
		if window := send(id, self, "keyWindow"); window != nil {
			send(nil, window, "sendEvent:", event)
			return
		}
	}
	super := super_of(self)
	(cast(proc "c" (^Super, SEL, id))rawptr(objc_msgSendSuper))(&super, cmd, event)
}

@(private = "file")
should_terminate :: proc "c" (self: id, _: SEL, sender: id) -> uint {
	context = app.ctx
	CANCEL, NOW :: uint(0), uint(1)
	if app.handlers.on_should_quit != nil && !app.handlers.on_should_quit(app.handlers.data) do return CANCEL
	manager := send(id, class("NSAppleEventManager"), "sharedAppleEventManager")
	if send(id, manager, "currentAppleEvent") != nil do return NOW // Dock, logout, shutdown: must not be cancelled
	app_quit()
	return CANCEL
}

@(private = "file")
will_terminate :: proc "c" (self: id, _: SEL, notification: id) {
	context = app.ctx
	will_quit()
}

@(private = "file")
open_urls :: proc "c" (self: id, _: SEL, sender, urls: id) {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if app.handlers.on_open != nil do app.handlers.on_open(app.handlers.data, paths_from_urls(urls))
}

@(private = "file")
should_reopen :: proc "c" (self: id, _: SEL, sender: id, visible: NS.BOOL) -> NS.BOOL {
	context = app.ctx
	if !visible && app.handlers.on_reopen != nil do app.handlers.on_reopen(app.handlers.data)
	return true
}

@(private = "file")
became_active :: proc "c" (self: id, _: SEL, notification: id) {
	context = app.ctx
	if app.handlers.on_active != nil do app.handlers.on_active(app.handlers.data, true)
}
@(private = "file")
resigned_active :: proc "c" (self: id, _: SEL, notification: id) {
	context = app.ctx
	if app.handlers.on_active != nil do app.handlers.on_active(app.handlers.data, false)
}

@(private = "file")
returns_no :: proc "c" (self: id, _: SEL, sender: id) -> NS.BOOL { return false }
@(private = "file")
returns_yes :: proc "c" (self: id, _: SEL, sender: id) -> NS.BOOL { return true }

@(private = "file")
observe_value :: proc "c" (self: id, _: SEL, path, object, change: id, ctx: rawptr) {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	broadcast_appearance()
}
@(private = "file")
display_options_changed :: proc "c" (self: id, _: SEL, notification: id) {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	broadcast_appearance()
}

@(private = "file")
register_classes :: proc() {
	make_class("HypercodeApplication", "NSApplication", {}, {
		{"sendEvent:", rawptr(application_send_event), "v@:@"},
	})
	make_class("HypercodeAppDelegate", "NSObject", {"NSApplicationDelegate", "NSMenuDelegate"}, {
		{"applicationShouldTerminate:", rawptr(should_terminate), "Q@:@"},
		{"applicationWillTerminate:", rawptr(will_terminate), "v@:@"},
		{"applicationShouldTerminateAfterLastWindowClosed:", rawptr(returns_no), "B@:@"},
		{"applicationSupportsSecureRestorableState:", rawptr(returns_yes), "B@:@"},
		{"application:openURLs:", rawptr(open_urls), "v@:@@"},
		{"applicationShouldHandleReopen:hasVisibleWindows:", rawptr(should_reopen), "B@:@B"},
		{"applicationDidBecomeActive:", rawptr(became_active), "v@:@"},
		{"applicationDidResignActive:", rawptr(resigned_active), "v@:@"},
		{"observeValueForKeyPath:ofObject:change:context:", rawptr(observe_value), "v@:@@@^v"},
		{"hcDisplayOptionsChanged:", rawptr(display_options_changed), "v@:@"},
		{"hcLayoutChanged:", rawptr(layout_changed), "v@:@"},
		{"hcMenu:", rawptr(menu_action), "v@:@"},
		{"hcPopup:", rawptr(popup_action), "v@:@"},
	})
	register_window_classes()
}
