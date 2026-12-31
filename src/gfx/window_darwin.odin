// NSWindow with one Metal-backed view: geometry, frames from a display link, state, title bar.
// Requires macOS 14 for display-link pacing; older systems fall back to a timer at the display's refresh rate.
package gfx

import "base:runtime"
import NS "core:sys/darwin/Foundation"

@(private = "file") STYLE_TITLED :: uint(1 << 0)
@(private = "file") STYLE_CLOSABLE :: uint(1 << 1)
@(private = "file") STYLE_MINIATURIZABLE :: uint(1 << 2)
@(private = "file") STYLE_RESIZABLE :: uint(1 << 3)
@(private = "file") STYLE_FULLSCREEN :: uint(1 << 14)
@(private = "file") STYLE_FULL_SIZE_CONTENT :: uint(1 << 15)

@(private)
Ime_Op :: struct {
	kind:             enum u8 { Insert, Mark },
	text:             string16, // heap
	selection_start, selection_length: int,
}

@(private)
Window_Impl :: struct {
	using base:      Window,
	window, view, delegate: id, // owned
	surface:         Window_Renderer,
	link:            id, // CADisplayLink, or NSTimer before macOS 14
	link_is_timer:   bool,
	link_paused:     bool,
	idle_ticks:      int,
	frame_requested: bool,
	synchronous:     bool, // drawing inside a Core Animation transaction
	user:            rawptr,
	on_event:        proc(user: rawptr, w: ^Window, e: Event) -> bool,
	state_handler:   Window_State_Handler,
	last_state:      Window_State,
	size:            Vec2,
	scale:           f32,
	hidden_titlebar: bool,
	controls:        Maybe(Vec2), // custom position of the traffic lights
	depth:           int,  // running callbacks; the struct is freed when it returns to 0
	destroyed:       bool,

	// Input (input_darwin.odin)
	cursor:          Cursor,
	mouse_inside:    bool,
	buttons:         Mouse_Buttons,
	last_mouse:      id, // retained mouse-down event, needed to start a drag
	equivalent_time: f64, // timestamp of the key event already reported by performKeyEquivalent:
	ime_enabled:     bool,
	ime_rect:        Rect,
	in_key_down:     bool,
	ime_touched:     bool, // the input method reacted to the current key
	ime_committed:   bool, // the current key ended a composition with text
	ime_passed_on:   bool, // and after that the input method handed the key itself back
	ime_ops:         [dynamic]Ime_Op,
	marked:          [dynamic]u16,
	marked_selection: NSRange,
	composing:       bool, // Start was dispatched and End was not

	// Drag and drop (drag_darwin.odin)
	drop_paths:      []string, // heap, while a drag is over the window
	drop_text:       string16,
	drag_data:       rawptr,
	drag_end:        proc(data: rawptr, operation: Drag_Operation),
	drag_allowed:    Drag_Operations,

	accessible:      Accessible_Source, // accessibility_darwin.odin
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

// The window of a view or window delegate inside a callback; nil after window_destroy. Pair with callback_end.
@(private)
callback_begin :: proc(object: id) -> ^Window_Impl {
	w := (^Window_Impl)(object_slot(object)^)
	if w != nil do window_enter(w)
	return w
}
@(private)
callback_end :: proc(w: ^Window_Impl) { if w != nil do window_leave(w) }

@(private)
window_dispatch :: proc(w: ^Window_Impl, e: Event) -> bool {
	if w.destroyed || w.on_event == nil do return false
	autorelease_pool()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return w.on_event(w.user, &w.base, e)
}

// ---- Life cycle

@(private = "file")
primary_height :: proc() -> f64 {
	screens := send(id, class("NSScreen"), "screens")
	return send(NSRect, ns_at(screens, 0), "frame").h if ns_count(screens) > 0 else 0
}

// Creates and shows a window. desc.size and min_size are content sizes; desc.position is the top-left corner of the frame in
// global coordinates (origin at the primary screen's top-left, y down), centered if absent. The window belongs to the caller
// until window_destroy.
window_create :: proc(desc: Window_Desc) -> ^Window {
	context.allocator = app.ctx.allocator
	autorelease_pool()
	w := new(Window_Impl)
	w.user, w.on_event = desc.user, desc.on_event
	w.hidden_titlebar = desc.hidden_titlebar
	w.ime_enabled = true
	w.ime_ops.allocator = context.allocator
	w.marked.allocator = context.allocator

	style := STYLE_TITLED | STYLE_CLOSABLE | STYLE_MINIATURIZABLE | STYLE_RESIZABLE
	if desc.hidden_titlebar do style |= STYLE_FULL_SIZE_CONTENT
	size := NSSize{f64(desc.size.x) if desc.size.x > 0 else 1024, f64(desc.size.y) if desc.size.y > 0 else 768}
	BUFFERED :: uint(2)
	w.window = send(id, app.window_class, "alloc")
	w.window = send(id, w.window, "initWithContentRect:styleMask:backing:defer:", NSRect{0, 0, size.w, size.h}, style, BUFFERED, NO)
	object_slot(w.window)^ = w
	send(nil, w.window, "setReleasedWhenClosed:", NO)
	FULLSCREEN_PRIMARY :: uint(1 << 7)
	send(nil, w.window, "setCollectionBehavior:", FULLSCREEN_PRIMARY)
	send(nil, w.window, "setTitle:", ns_string(desc.title))
	if desc.min_size != {} do send(nil, w.window, "setContentMinSize:", NSSize{f64(desc.min_size.x), f64(desc.min_size.y)})
	if desc.hidden_titlebar {
		send(nil, w.window, "setTitlebarAppearsTransparent:", YES)
		send(nil, w.window, "setTitleVisibility:", int(1))
		// Otherwise AppKit takes clicks in the title area. The app starts moves with window_begin_drag.
		send(nil, w.window, "setMovable:", NO)
	}

	w.delegate = new_object("HypercodeWindowDelegate")
	object_slot(w.delegate)^ = w
	send(nil, w.window, "setDelegate:", w.delegate)

	w.surface = surface_create()
	w.view = send(id, app.view_class, "alloc")
	object_slot(w.view)^ = w // makeBackingLayer needs it
	w.view = send(id, w.view, "initWithFrame:", NSRect{0, 0, size.w, size.h})
	send(nil, w.view, "setWantsLayer:", YES)
	DURING_RESIZE, TOP_LEFT :: int(2), int(11)
	send(nil, w.view, "setLayerContentsRedrawPolicy:", DURING_RESIZE)
	send(nil, w.view, "setLayerContentsPlacement:", TOP_LEFT)
	TRACKING :: uint(0x01 | 0x02 | 0x04 | 0x40 | 0x200) // enter/exit, move, cursor, in the active app, visible rect
	area := send(id, class("NSTrackingArea"), "alloc")
	area = send(id, area, "initWithRect:options:owner:userInfo:", NSRect{}, TRACKING, w.view, id(nil))
	send(nil, w.view, "addTrackingArea:", area)
	release(area)
	drop_register(w)
	send(nil, w.window, "setContentView:", w.view)
	send(bool, w.window, "makeFirstResponder:", w.view)

	if position, ok := desc.position.?; ok {
		send(nil, w.window, "setFrameTopLeftPoint:", NSPoint{f64(position.x), primary_height() - f64(position.y)})
	} else {
		send(nil, w.window, "center")
	}
	append(&app.windows, w)
	update_geometry(w)
	link_create(w)
	send(nil, w.window, "makeKeyAndOrderFront:", id(nil))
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
	window_dispatch(w, app_appearance())
	window_dispatch(w, Resize_Event{w.size, w.scale})
	if send(bool, w.window, "isKeyWindow") do window_dispatch(w, Focus_Event{true})
}

// Closes the window at once. Safe inside its own callbacks; `w` is invalid afterwards.
window_destroy :: proc(w: ^Window) {
	context.allocator = app.ctx.allocator
	i := impl(w)
	if i == nil || i.destroyed do return
	autorelease_pool()
	window_set_accessible_source(w, {})
	i.destroyed = true
	for other, index in app.windows do if other == i {
		ordered_remove(&app.windows, index)
		break
	}
	send(nil, i.link, "invalidate")
	send(nil, i.window, "setDelegate:", id(nil))
	object_slot(i.view)^ = nil
	object_slot(i.delegate)^ = nil
	object_slot(i.window)^ = nil
	send(nil, i.window, "close")
	if i.depth == 0 do window_free(i)
}

@(private = "file")
window_free :: proc(w: ^Window_Impl) {
	context.allocator = app.ctx.allocator
	autorelease_pool()
	release(w.link)
	release(w.last_mouse)
	surface_destroy(&w.surface)
	release(w.view)
	release(w.delegate)
	release(w.window)
	drop_clear(w)
	for op in w.ime_ops do delete(op.text)
	delete(w.ime_ops)
	delete(w.marked)
	free(w)
}

// ---- Geometry and frames

// Reads size and scale from the view; true if they changed.
@(private = "file")
update_geometry :: proc(w: ^Window_Impl) -> bool {
	bounds := send(NSRect, w.view, "bounds")
	size := Vec2{f32(bounds.w), f32(bounds.h)}
	scale := f32(send(f64, w.window, "backingScaleFactor"))
	if scale <= 0 do scale = 1
	if size == w.size && scale == w.scale do return false
	w.size, w.scale = size, scale
	surface_resize(&w.surface, size, scale)
	return true
}

@(private = "file")
geometry_changed :: proc(w: ^Window_Impl) {
	if !update_geometry(w) do return
	window_dispatch(w, Resize_Event{w.size, w.scale})
	if w.destroyed do return
	layout_controls(w)
	// Core Animation calls displayLayer: before it commits this size, so that content and frame change together.
	if send(bool, w.view, "inLiveResize") do send(nil, w.surface.layer, "setNeedsDisplay")
}

@(private = "file")
refresh_rate :: proc(w: ^Window_Impl) -> f32 {
	screen := send(id, w.window, "screen")
	if screen == nil do screen = send(id, class("NSScreen"), "mainScreen")
	rate := send(int, screen, "maximumFramesPerSecond") if screen != nil else 60
	return f32(rate) if rate > 0 else 60
}

@(private = "file")
link_create :: proc(w: ^Window_Impl) {
	loop := send(id, class("NSRunLoop"), "mainRunLoop")
	if responds(w.view, "displayLinkWithTarget:selector:") {
		w.link = retain(send(id, w.view, "displayLinkWithTarget:selector:", w.view, selector("hcTick:")))
		link_set_rate(w)
		send(nil, w.link, "setPaused:", NS.BOOL(!w.frame_requested))
		w.link_paused = !w.frame_requested
		send(nil, w.link, "addToRunLoop:forMode:", loop, kCFRunLoopCommonModes)
	} else {
		w.link_is_timer = true
		w.link = retain(send(
			id, class("NSTimer"), "timerWithTimeInterval:target:selector:userInfo:repeats:",
			f64(1 / refresh_rate(w)), w.view, selector("hcTick:"), id(nil), YES,
		))
		send(nil, loop, "addTimer:forMode:", w.link, kCFRunLoopCommonModes)
	}
}

@(private = "file")
link_set_rate :: proc(w: ^Window_Impl) {
	if w.link_is_timer || w.link == nil do return
	CAFrameRateRange :: struct { minimum, maximum, preferred: f32 }
	rate := refresh_rate(w)
	send(nil, w.link, "setPreferredFrameRateRange:", CAFrameRateRange{min(60, rate), rate, rate})
}

@(private = "file")
tick :: proc "c" (self: id, _: SEL, link: id) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	if !w.frame_requested {
		// Stay awake for a few refreshes: restarting a paused link costs a frame.
		w.idle_ticks += 1
		if w.idle_ticks > 3 && !w.link_is_timer && !w.link_paused {
			w.link_paused = true
			send(nil, w.link, "setPaused:", YES)
		}
		return
	}
	w.idle_ticks = 0
	w.frame_requested = false
	time := CACurrentMediaTime() if w.link_is_timer else send(f64, link, "targetTimestamp")
	window_dispatch(w, Frame_Event{time})
}

// Asks for one Frame_Event at the next display refresh. Frame_Event.time is the time the frame will be shown, in seconds of
// the host clock. Nothing is delivered while the window is completely hidden; the request stays pending.
window_request_frame :: proc(w: ^Window) {
	i := impl(w)
	if i.destroyed do return
	i.frame_requested = true
	if i.link_paused && i.link != nil {
		i.link_paused = false
		send(nil, i.link, "setPaused:", NO)
	}
}

// Draws the commands and shows them at the next refresh. Normally called from a Frame_Event. The slice is only read here.
window_present :: proc(w: ^Window, commands: []Command, clear: Color) {
	context.allocator = app.ctx.allocator
	i := impl(w)
	if i.destroyed do return
	if !surface_present(&i.surface, commands, i.scale, clear, i.synchronous) do window_request_frame(w)
}

// Content size in points and device pixels per point.
window_size :: proc(w: ^Window) -> (Vec2, f32) {
	i := impl(w)
	return i.size, i.scale
}

@(private = "file")
display_layer :: proc "c" (self: id, _: SEL, layer: id) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	if !w.frame_requested do return
	w.frame_requested = false
	w.synchronous = true
	send(nil, w.surface.layer, "setPresentsWithTransaction:", YES)
	window_dispatch(w, Frame_Event{CACurrentMediaTime()})
	if !w.destroyed do send(nil, w.surface.layer, "setPresentsWithTransaction:", NO)
	w.synchronous = false
}

@(private = "file")
make_backing_layer :: proc "c" (self: id, _: SEL) -> id {
	context = app.ctx
	w := (^Window_Impl)(object_slot(self)^)
	return w.surface.layer if w != nil else send(id, class("CALayer"), "layer")
}

@(private = "file")
set_frame_size :: proc "c" (self: id, cmd: SEL, size: NSSize) {
	context = app.ctx
	super := super_of(self)
	(cast(proc "c" (^Super, SEL, NSSize))rawptr(objc_msgSendSuper))(&super, cmd, size)
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	if w.link != nil do geometry_changed(w)
}

@(private = "file")
backing_changed :: proc "c" (self: id, _: SEL) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	if w.link != nil do geometry_changed(w)
}

// ---- Properties

window_set_title :: proc(w: ^Window, title: string) {
	autorelease_pool()
	send(nil, impl(w).window, "setTitle:", ns_string(title))
	layout_controls(impl(w)) // AppKit resets the button positions
}

// The dot in the close button.
window_set_edited :: proc(w: ^Window, edited: bool) { send(nil, impl(w).window, "setDocumentEdited:", edited) }

// The file behind the window (proxy icon and Command-click menu of a visible title bar); empty = none.
window_set_document_path :: proc(w: ^Window, path: string) {
	autorelease_pool()
	send(nil, impl(w).window, "setRepresentedURL:", ns_file_url(path) if path != "" else nil)
	layout_controls(impl(w))
}

// Brings the window to the front, un-minimizes it and gives it the keyboard.
window_focus :: proc(w: ^Window) {
	autorelease_pool()
	i := impl(w)
	if send(bool, i.window, "isMiniaturized") do send(nil, i.window, "deminiaturize:", id(nil))
	send(nil, app.ns, "activateIgnoringOtherApps:", YES)
	send(nil, i.window, "makeKeyAndOrderFront:", id(nil))
}

window_is_focused :: proc(w: ^Window) -> bool { return send(bool, impl(w).window, "isKeyWindow") }
window_minimize :: proc(w: ^Window) { send(nil, impl(w).window, "miniaturize:", id(nil)) }
window_toggle_maximized :: proc(w: ^Window) { send(nil, impl(w).window, "zoom:", id(nil)) }

window_set_fullscreen :: proc(w: ^Window, fullscreen: bool) {
	if window_state(w).fullscreen != fullscreen do send(nil, impl(w).window, "toggleFullScreen:", id(nil))
}

window_state :: proc(w: ^Window) -> Window_State {
	window := impl(w).window
	VISIBLE :: uint(1 << 1)
	fullscreen := send(uint, window, "styleMask") & STYLE_FULLSCREEN != 0
	return {
		fullscreen = fullscreen,
		maximized = !fullscreen && send(bool, window, "isZoomed"),
		minimized = send(bool, window, "isMiniaturized"),
		visible = send(uint, window, "occlusionState") & VISIBLE != 0,
	}
}

// Called whenever window_state changes.
window_set_state_handler :: proc(w: ^Window, handler: Window_State_Handler) { impl(w).state_handler = handler }

// Outer frame in global coordinates (see window_create), for saving and restoring.
window_frame :: proc(w: ^Window) -> Rect {
	f := send(NSRect, impl(w).window, "frame")
	return {f32(f.x), f32(primary_height() - f.y - f.h), f32(f.w), f32(f.h)}
}
window_set_frame :: proc(w: ^Window, frame: Rect) {
	r := NSRect{f64(frame.x), primary_height() - f64(frame.y) - f64(frame.h), f64(frame.w), f64(frame.h)}
	send(nil, impl(w).window, "setFrame:display:", r, YES)
}

// Appearance of native parts (traffic lights, menus, panels) so that they fit the color theme. Does not change
// what app_appearance and Appearance_Event report.
window_set_appearance :: proc(w: ^Window, appearance: Appearance) {
	object: id
	switch appearance {
	case .System:
	case .Light: object = send(id, class("NSAppearance"), "appearanceNamed:", NSAppearanceNameAqua)
	case .Dark:  object = send(id, class("NSAppearance"), "appearanceNamed:", NSAppearanceNameDarkAqua)
	}
	send(nil, impl(w).window, "setAppearance:", object)
}

// Moves the window with the pointer until the button is released. Call from the Mouse_Event that pressed the title area.
window_begin_drag :: proc(w: ^Window) {
	i := impl(w)
	if i.last_mouse == nil do return
	send(nil, i.window, "performWindowDragWithEvent:", i.last_mouse)
}

// What a double-click on the title area does according to the system settings.
window_title_double_click :: proc(w: ^Window) {
	autorelease_pool()
	defaults := send(id, class("NSUserDefaults"), "standardUserDefaults")
	switch string_from_ns(send(id, defaults, "stringForKey:", ns_string("AppleActionOnDoubleClick"))) {
	case "None":
	case "Minimize": window_minimize(w)
	case: window_toggle_maximized(w)
	}
}

// The area covered by the traffic lights, in window coordinates; empty in fullscreen or with a normal title bar.
window_controls_rect :: proc(w: ^Window) -> Rect {
	i := impl(w)
	if !i.hidden_titlebar || window_state(w).fullscreen do return {}
	lo, hi := NSPoint{max(f64), max(f64)}, NSPoint{min(f64), min(f64)}
	for kind in uint(0) ..= 2 {
		button := send(id, i.window, "standardWindowButton:", kind)
		if button == nil || send(bool, button, "isHidden") do continue
		r := send(NSRect, i.view, "convertRect:fromView:", send(NSRect, button, "bounds"), button)
		lo = {min(lo.x, r.x), min(lo.y, r.y)}
		hi = {max(hi.x, r.x + r.w), max(hi.y, r.y + r.h)}
	}
	if hi.x < lo.x do return {}
	return {f32(lo.x), f32(lo.y), f32(hi.x - lo.x), f32(hi.y - lo.y)}
}

// Places the top-left corner of the close button; nil restores the system position at the next resize.
window_set_controls_position :: proc(w: ^Window, position: Maybe(Vec2)) {
	impl(w).controls = position
	layout_controls(impl(w))
}

@(private = "file")
layout_controls :: proc(w: ^Window_Impl) {
	position, custom := w.controls.?
	if !custom || !w.hidden_titlebar || window_state(&w.base).fullscreen do return
	close := send(id, w.window, "standardWindowButton:", uint(0))
	minimize := send(id, w.window, "standardWindowButton:", uint(1))
	if close == nil || minimize == nil do return
	bar := send(id, close, "superview")
	container := send(id, bar, "superview") if bar != nil else nil
	if container == nil do return
	button := send(NSRect, close, "frame")
	step := send(NSRect, minimize, "frame").x - button.x
	// The container is as tall as the title bar and sits at the top of the frame, y up; make room and center the buttons.
	height := button.h + 2 * f64(position.y)
	frame := send(NSRect, container, "frame")
	frame.h = height
	frame.y = send(NSRect, w.window, "frame").h - height
	send(nil, container, "setFrame:", frame)
	for kind in uint(0) ..= 2 {
		b := send(id, w.window, "standardWindowButton:", kind)
		if b == nil do continue
		send(nil, b, "setFrameOrigin:", NSPoint{f64(position.x) + f64(kind) * step, (height - button.h) / 2})
	}
}

// ---- Window delegate

@(private = "file")
should_close :: proc "c" (self: id, _: SEL, sender: id) -> NS.BOOL {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return true
	defer callback_end(w)
	window_dispatch(w, Close_Event{})
	return false
}

@(private = "file")
focus_changed :: proc(self: id, focused: bool) {
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	if !focused do input_focus_lost(w)
	window_dispatch(w, Focus_Event{focused})
}
@(private = "file")
became_key :: proc "c" (self: id, _: SEL, notification: id) {
	context = app.ctx
	focus_changed(self, true)
}
@(private = "file")
resigned_key :: proc "c" (self: id, _: SEL, notification: id) {
	context = app.ctx
	focus_changed(self, false)
}

@(private = "file")
state_changed :: proc "c" (self: id, _: SEL, notification: id) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	layout_controls(w)
	autorelease_pool()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	state := window_state(&w.base)
	if state == w.last_state do return
	w.last_state = state
	if h := w.state_handler; h.call != nil do h.call(h.data, &w.base, state)
}

@(private = "file")
screen_changed :: proc "c" (self: id, _: SEL, notification: id) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	link_set_rate(w)
	geometry_changed(w)
}

@(private = "file")
returns_yes :: proc "c" (self: id, _: SEL) -> NS.BOOL { return true }

@(private)
register_window_classes :: proc() {
	app.window_class = make_class("HypercodeWindow", "NSWindow", {}, {
		{"canBecomeKeyWindow", rawptr(returns_yes), "B@:"},
		{"canBecomeMainWindow", rawptr(returns_yes), "B@:"},
	})
	app.window_delegate_class = make_class("HypercodeWindowDelegate", "NSObject", {"NSWindowDelegate"}, {
		{"windowShouldClose:", rawptr(should_close), "B@:@"},
		{"windowDidBecomeKey:", rawptr(became_key), "v@:@"},
		{"windowDidResignKey:", rawptr(resigned_key), "v@:@"},
		{"windowDidEnterFullScreen:", rawptr(state_changed), "v@:@"},
		{"windowDidExitFullScreen:", rawptr(state_changed), "v@:@"},
		{"windowDidMiniaturize:", rawptr(state_changed), "v@:@"},
		{"windowDidDeminiaturize:", rawptr(state_changed), "v@:@"},
		{"windowDidResize:", rawptr(state_changed), "v@:@"},
		{"windowDidChangeOcclusionState:", rawptr(state_changed), "v@:@"},
		{"windowDidChangeScreen:", rawptr(screen_changed), "v@:@"},
	})
	methods := make([dynamic]Method, context.temp_allocator)
	append(&methods, ..[]Method{
		{"hcTick:", rawptr(tick), "v@:@"},
		{"displayLayer:", rawptr(display_layer), "v@:@"},
		{"makeBackingLayer", rawptr(make_backing_layer), "@@:"},
		{"wantsUpdateLayer", rawptr(returns_yes), "B@:"},
		{"setFrameSize:", rawptr(set_frame_size), "v@:{CGSize=dd}"},
		{"viewDidChangeBackingProperties", rawptr(backing_changed), "v@:"},
	})
	append(&methods, ..input_methods())
	append(&methods, ..drag_methods())
	append(&methods, ..accessibility_methods())
	app.view_class = make_class("HypercodeView", "NSView", {"NSTextInputClient", "NSDraggingSource", "CALayerDelegate"}, methods[:])
}
