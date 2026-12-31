// Drag and drop, in both directions.
package gfx

import "base:runtime"
import "core:slice"
import NS "core:sys/darwin/Foundation"

@(private = "file") OP_COPY :: uint(1)
@(private = "file") OP_LINK :: uint(2)
@(private = "file") OP_MOVE :: uint(16)

// ---- Into the window

@(private)
drop_register :: proc(w: ^Window_Impl) {
	send(nil, w.view, "registerForDraggedTypes:", ns_array(NSPasteboardTypeFileURL, NSPasteboardTypeString))
}

@(private)
drop_clear :: proc(w: ^Window_Impl) {
	for path in w.drop_paths do delete(path)
	delete(w.drop_paths)
	delete(w.drop_text)
	w.drop_paths, w.drop_text = nil, {}
}

// The event handler accepts by returning true from Enter, Over and Drop.
@(private = "file")
drop_dispatch :: proc(w: ^Window_Impl, info: id, phase: Drag_Phase) -> bool {
	e := Drag_Event{phase = phase, paths = w.drop_paths, text = w.drop_text}
	if info != nil do e.pos = event_position(w, send(NSPoint, info, "draggingLocation"))
	e.mods = modifiers_of(send(uint, class("NSEvent"), "modifierFlags"))
	return window_dispatch(w, e)
}

@(private = "file")
drop_operation :: proc(info: id, accepted: bool) -> uint {
	if !accepted do return 0
	allowed := send(uint, info, "draggingSourceOperationMask")
	internal := send(id, info, "draggingSource") != nil
	option := send(uint, class("NSEvent"), "modifierFlags") & FLAG_ALT != 0
	if internal && !option && allowed & OP_MOVE != 0 do return OP_MOVE
	for op in ([4]uint{OP_COPY, OP_LINK, 4 /* generic */, OP_MOVE}) do if allowed & op != 0 do return op
	return 0
}

@(private = "file")
dragging_entered :: proc "c" (self: id, _: SEL, info: id) -> uint {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return 0
	defer callback_end(w)
	drop_clear(w)
	board := send(id, info, "draggingPasteboard")
	w.drop_paths = pasteboard_paths(board, context.allocator)
	// A dragged file also offers its name or URL as text; that is not a text drop.
	if len(w.drop_paths) == 0 do w.drop_text = pasteboard_text(board, context.allocator)
	return drop_operation(info, drop_dispatch(w, info, .Enter))
}
@(private = "file")
dragging_updated :: proc "c" (self: id, _: SEL, info: id) -> uint {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return 0
	defer callback_end(w)
	return drop_operation(info, drop_dispatch(w, info, .Over))
}
@(private = "file")
dragging_exited :: proc "c" (self: id, _: SEL, info: id) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	drop_dispatch(w, info, .Leave)
	drop_clear(w)
}
@(private = "file")
perform_drag :: proc "c" (self: id, _: SEL, info: id) -> NS.BOOL {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return false
	defer callback_end(w)
	accepted := drop_dispatch(w, info, .Drop)
	drop_clear(w)
	return accepted
}
@(private = "file")
prepare_drag :: proc "c" (self: id, _: SEL, info: id) -> NS.BOOL { return true }

// ---- Out of the window

@(private = "file")
image_from_rgba :: proc(rgba: []u8, w, h: int, scale: f32) -> id { // owned NSImage
	pixels := make([]u8, w * h * 4, context.temp_allocator)
	for i := 0; i < len(pixels); i += 4 {
		a := u32(rgba[i + 3])
		for c in 0 ..< 3 do pixels[i + c] = u8((u32(rgba[i + c]) * a + 127) / 255)
		pixels[i + 3] = u8(a)
	}
	space := CGColorSpaceCreateWithName(kCGColorSpaceSRGB)
	defer CFRelease(space)
	PREMULTIPLIED_LAST :: u32(1)
	ctx := CGBitmapContextCreate(raw_data(pixels), uint(w), uint(h), 8, uint(w * 4), space, PREMULTIPLIED_LAST)
	if ctx == nil do return nil
	defer CGContextRelease(ctx)
	image := CGBitmapContextCreateImage(ctx) // copies
	defer CGImageRelease(image)
	size := NSSize{f64(f32(w) / scale), f64(f32(h) / scale)}
	return send(id, send(id, class("NSImage"), "alloc"), "initWithCGImage:size:", image, size)
}

@(private = "file")
image_from_label :: proc(label: id) -> id { // owned NSImage
	PADDING :: 6
	attributes := ns_dictionary()
	ns_set(attributes, ns_string("NSFont"), send(id, class("NSFont"), "systemFontOfSize:", f64(12)))
	ns_set(attributes, ns_string("NSColor"), send(id, class("NSColor"), "whiteColor"))
	size := send(NSSize, label, "sizeWithAttributes:", attributes)
	full := NSSize{min(size.w, 320) + 2 * PADDING, size.h + PADDING}
	image := send(id, send(id, class("NSImage"), "alloc"), "initWithSize:", full)
	send(nil, image, "lockFocus")
	send(nil, send(id, class("NSColor"), "colorWithWhite:alpha:", f64(0.15), f64(0.85)), "setFill")
	path := send(id, class("NSBezierPath"), "bezierPathWithRoundedRect:xRadius:yRadius:", NSRect{0, 0, full.w, full.h}, f64(4), f64(4))
	send(nil, path, "fill")
	send(nil, label, "drawInRect:withAttributes:", NSRect{PADDING, PADDING / 2, full.w - 2 * PADDING, size.h}, attributes)
	send(nil, image, "unlockFocus")
	return image
}

// Starts a system drag session. Call it from the Mouse_Event(Move) that crossed the drag threshold, while the button is down.
// The session takes over the mouse: no further mouse events arrive until it ends, then the pending Mouse_Event(Up) is
// delivered, followed by source.on_end. Drops on our own windows arrive as Drag_Events. False if no button is down.
window_start_drag :: proc(w: ^Window, source: Drag_Source) -> bool {
	context.allocator = app.ctx.allocator
	i := impl(w)
	if i.last_mouse == nil || i.buttons == {} || i.destroyed do return false
	autorelease_pool()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	contents := pasteboard_items(source.content)
	count := ns_count(contents)
	if count == 0 do return false

	image: id
	if source.image_w > 0 && source.image_h > 0 && len(source.image) >= source.image_w * source.image_h * 4 {
		image = image_from_rgba(source.image, source.image_w, source.image_h, i.scale)
	} else if source.label != "" {
		image = image_from_label(ns_string(source.label))
	} else if len(source.content.paths) > 0 {
		workspace := send(id, class("NSWorkspace"), "sharedWorkspace")
		image = send(id, send(id, workspace, "iconForFile:", ns_string(source.content.paths[0])), "copy")
		send(nil, image, "setSize:", NSSize{32, 32})
	} else {
		text := transmute([]u16)source.content.text
		image = image_from_label(ns_string16(transmute(string16)text[:min(len(text), 80)]) if len(text) > 0 else ns_string("…"))
	}
	defer release(image)

	pointer := send(NSPoint, i.window, "mouseLocationOutsideOfEventStream")
	at := send(NSPoint, i.view, "convertPoint:fromView:", pointer, id(nil))
	size := send(NSSize, image, "size") if image != nil else NSSize{16, 16}
	items := send(id, class("NSMutableArray"), "array")
	for index in 0 ..< count {
		item := send(id, send(id, class("NSDraggingItem"), "alloc"), "initWithPasteboardWriter:", ns_at(contents, index))
		frame := NSRect{at.x + 8, at.y + 8, size.w, size.h}
		send(nil, item, "setDraggingFrame:contents:", frame, image if index == 0 else nil)
		send(nil, items, "addObject:", item)
		release(item)
	}
	i.drag_data, i.drag_end = source.data, source.on_end
	i.drag_allowed = source.allowed if source.allowed - {.None} != {} else {.Copy}
	return send(id, i.view, "beginDraggingSessionWithItems:event:source:", items, i.last_mouse, i.view) != nil
}

@(private = "file")
source_operations :: proc "c" (self: id, _: SEL, session: id, ctx: int) -> uint {
	w := (^Window_Impl)(object_slot(self)^)
	if w == nil do return 0
	mask: uint
	if .Copy in w.drag_allowed do mask |= OP_COPY
	if .Move in w.drag_allowed do mask |= OP_MOVE
	if .Link in w.drag_allowed do mask |= OP_LINK
	return mask
}

@(private = "file")
source_ended :: proc "c" (self: id, _: SEL, session: id, point: NSPoint, operation: uint) {
	context = app.ctx
	w := callback_begin(self)
	if w == nil do return
	defer callback_end(w)
	sync_buttons(w)
	done, data := w.drag_end, w.drag_data
	w.drag_end, w.drag_data = nil, nil
	if done == nil do return
	result := Drag_Operation.None
	if operation & OP_MOVE != 0 do result = .Move
	else if operation & OP_LINK != 0 do result = .Link
	else if operation != 0 do result = .Copy
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	done(data, result)
}

@(private)
drag_methods :: proc() -> []Method {
	return slice.clone([]Method{
		{"draggingEntered:", rawptr(dragging_entered), "Q@:@"},
		{"draggingUpdated:", rawptr(dragging_updated), "Q@:@"},
		{"draggingExited:", rawptr(dragging_exited), "v@:@"},
		{"prepareForDragOperation:", rawptr(prepare_drag), "B@:@"},
		{"performDragOperation:", rawptr(perform_drag), "B@:@"},
		{"draggingSession:sourceOperationMaskForDraggingContext:", rawptr(source_operations), "Q@:@q"},
		{"draggingSession:endedAtPoint:operation:", rawptr(source_ended), "v@:@{CGPoint=dd}Q"},
	}, context.temp_allocator)
}
