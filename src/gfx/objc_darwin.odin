// Thin Objective-C, CoreFoundation and libdispatch layer. Messages are sent with `send(ReturnType, object, "selector:", ...)`;
// signatures were checked against the macOS SDK headers.
#+private
package gfx

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"

@(require) foreign import AppKit "system:AppKit.framework"
@(require) foreign import QuartzCore "system:QuartzCore.framework"
@(require) foreign import UniformTypeIdentifiers "system:UniformTypeIdentifiers.framework"
foreign import CoreFoundation "system:CoreFoundation.framework"
foreign import CoreGraphics "system:CoreGraphics.framework"
foreign import libobjc "system:objc"
foreign import libSystem "system:System"

send :: intrinsics.objc_send

@(objc_class = "NSObject")
Obj :: struct { using _: intrinsics.objc_object }
id :: ^Obj
SEL :: NS.SEL

NSPoint :: struct { x, y: f64 }
NSSize :: struct { w, h: f64 }
NSRect :: struct { x, y, w, h: f64 }
NSRange :: struct { location, length: uint }
YES :: NS.BOOL(true)
NO :: NS.BOOL(false)
NOT_FOUND :: uint(max(int))

CGAffineTransform :: struct { a, b, c, d, tx, ty: f64 }
CFRunLoopSourceContext :: struct {
	version: int,
	info: rawptr,
	retain, release, copy_description, equal, hash, schedule, cancel: rawptr,
	perform: proc "c" (info: rawptr),
}

@(default_calling_convention = "c")
foreign libobjc {
	objc_autoreleasePoolPush :: proc() -> rawptr ---
	objc_autoreleasePoolPop :: proc(pool: rawptr) ---
	objc_msgSendSuper :: proc() ---
	objc_lookUpClass :: proc(name: cstring) -> id ---
	objc_getProtocol :: proc(name: cstring) -> rawptr ---
	objc_allocateClassPair :: proc(superclass: id, name: cstring, extra: uint) -> id ---
	objc_registerClassPair :: proc(class: id) ---
	class_addMethod :: proc(class: id, name: SEL, imp: rawptr, types: cstring) -> bool ---
	class_addProtocol :: proc(class: id, protocol: rawptr) -> bool ---
	class_addIvar :: proc(class: id, name: cstring, size: uint, alignment: u8, types: cstring) -> bool ---
	class_getInstanceVariable :: proc(class: id, name: cstring) -> rawptr ---
	class_getSuperclass :: proc(class: id) -> id ---
	ivar_getOffset :: proc(ivar: rawptr) -> int ---
	sel_registerName :: proc(name: cstring) -> SEL ---
}

@(default_calling_convention = "c")
foreign CoreFoundation {
	kCFRunLoopCommonModes: id
	CFRelease :: proc(object: rawptr) ---
	CFRetain :: proc(object: rawptr) -> rawptr ---
	CFEqual :: proc(a, b: rawptr) -> b8 ---
	CFDataGetBytePtr :: proc(data: rawptr) -> rawptr ---
	CFHash :: proc(object: rawptr) -> uint ---
	CFRunLoopGetMain :: proc() -> rawptr ---
	CFRunLoopWakeUp :: proc(loop: rawptr) ---
	CFRunLoopAddSource :: proc(loop, source: rawptr, mode: id) ---
	CFRunLoopSourceCreate :: proc(allocator: rawptr, order: int, ctx: ^CFRunLoopSourceContext) -> rawptr ---
	CFRunLoopSourceSignal :: proc(source: rawptr) ---
}

@(default_calling_convention = "c")
foreign QuartzCore {
	CACurrentMediaTime :: proc() -> f64 ---
}

@(default_calling_convention = "c")
foreign CoreGraphics {
	kCGColorSpaceSRGB: id
	CGColorSpaceCreateWithName :: proc(name: id) -> rawptr ---
	CGColorSpaceCreateDeviceGray :: proc() -> rawptr ---
	CGBitmapContextCreate :: proc(data: rawptr, width, height, bits, bytes_per_row: uint, space: rawptr, info: u32) -> rawptr ---
	CGBitmapContextCreateImage :: proc(ctx: rawptr) -> rawptr ---
	CGContextRelease :: proc(ctx: rawptr) ---
	CGImageRelease :: proc(image: rawptr) ---
	CGContextSetShouldAntialias :: proc(ctx: rawptr, on: bool) ---
	CGContextSetAllowsAntialiasing :: proc(ctx: rawptr, on: bool) ---
	CGContextSetShouldSmoothFonts :: proc(ctx: rawptr, on: bool) ---
	CGContextSetAllowsFontSubpixelPositioning :: proc(ctx: rawptr, on: bool) ---
	CGContextSetShouldSubpixelPositionFonts :: proc(ctx: rawptr, on: bool) ---
	CGContextSetAllowsFontSubpixelQuantization :: proc(ctx: rawptr, on: bool) ---
	CGContextSetShouldSubpixelQuantizeFonts :: proc(ctx: rawptr, on: bool) ---
	CGContextTranslateCTM :: proc(ctx: rawptr, x, y: f64) ---
	CGContextScaleCTM :: proc(ctx: rawptr, x, y: f64) ---
	CGContextSetTextMatrix :: proc(ctx: rawptr, m: CGAffineTransform) ---
	CGContextSetTextDrawingMode :: proc(ctx: rawptr, mode: i32) ---
	CGContextSetLineWidth :: proc(ctx: rawptr, width: f64) ---
	CGContextSetLineJoin :: proc(ctx: rawptr, join: i32) ---
	CGContextSetGrayFillColor :: proc(ctx: rawptr, gray, alpha: f64) ---
	CGContextSetGrayStrokeColor :: proc(ctx: rawptr, gray, alpha: f64) ---
}

@(default_calling_convention = "c")
foreign libSystem {
	dispatch_semaphore_create :: proc(value: int) -> rawptr ---
	dispatch_semaphore_wait :: proc(semaphore: rawptr, timeout: u64) -> int ---
	dispatch_semaphore_signal :: proc(semaphore: rawptr) -> int ---
	dispatch_release :: proc(object: rawptr) ---
	pthread_main_np :: proc() -> i32 ---
}
DISPATCH_TIME_FOREVER :: ~u64(0)

class :: #force_inline proc "contextless" (name: cstring) -> id { return objc_lookUpClass(name) }
selector :: #force_inline proc "contextless" (name: cstring) -> SEL { return sel_registerName(name) }
new_object :: proc "contextless" (name: cstring) -> id { return send(id, send(id, class(name), "alloc"), "init") }
release :: proc "contextless" (object: id) { if object != nil do send(nil, object, "release") }
retain :: proc "contextless" (object: id) -> id { return send(id, object, "retain") if object != nil else nil }
responds :: proc "contextless" (object: id, name: cstring) -> bool {
	return object != nil && send(bool, object, "respondsToSelector:", selector(name))
}
is_kind :: proc "contextless" (object: id, name: cstring) -> bool {
	return object != nil && send(bool, object, "isKindOfClass:", class(name))
}

@(deferred_out = objc_autoreleasePoolPop)
autorelease_pool :: proc "contextless" () -> rawptr { return objc_autoreleasePoolPush() }

// Autoreleased; never nil (invalid UTF-8 gives an empty string).
ns_string :: proc "contextless" (s: string) -> id {
	UTF8 :: uint(4)
	object := send(id, send(id, class("NSString"), "alloc"), "initWithBytes:length:encoding:", rawptr(raw_data(s)), uint(len(s)), UTF8)
	if object == nil do return send(id, class("NSString"), "string")
	return send(id, object, "autorelease")
}
ns_string16 :: proc "contextless" (s: string16) -> id {
	object := send(id, send(id, class("NSString"), "alloc"), "initWithCharacters:length:", rawptr(raw_data(s)), uint(len(s)))
	return send(id, object, "autorelease")
}
// Accepts NSString and NSAttributedString.
string16_from_ns :: proc(object: id, allocator := context.temp_allocator) -> string16 {
	s := object
	if s == nil do return {}
	if is_kind(s, "NSAttributedString") do s = send(id, s, "string")
	n := send(uint, s, "length")
	if n == 0 do return {}
	units := make([]u16, n, allocator)
	send(nil, s, "getCharacters:range:", rawptr(raw_data(units)), NSRange{0, n})
	return transmute(string16)units
}
string_from_ns :: proc(s: id, allocator := context.temp_allocator) -> string {
	if s == nil do return ""
	text := send(cstring, s, "UTF8String")
	if text == nil do return ""
	source := string(text)
	out := make([]u8, len(source), allocator)
	copy(out, source)
	return string(out)
}
ns_array :: proc "contextless" (items: ..id) -> id {
	array := send(id, class("NSMutableArray"), "array")
	for item in items do if item != nil do send(nil, array, "addObject:", item)
	return array
}
ns_number :: proc "contextless" (v: f64) -> id { return send(id, class("NSNumber"), "numberWithDouble:", v) }
ns_int :: proc "contextless" (v: int) -> id { return send(id, class("NSNumber"), "numberWithInteger:", v) }
ns_bool :: proc "contextless" (v: bool) -> id { return send(id, class("NSNumber"), "numberWithBool:", v) }
ns_dictionary :: proc "contextless" () -> id { return send(id, class("NSMutableDictionary"), "dictionary") }
ns_set :: proc "contextless" (dictionary, key, value: id) { send(nil, dictionary, "setObject:forKey:", value, key) }
ns_get :: proc "contextless" (dictionary, key: id) -> id { return send(id, dictionary, "objectForKey:", key) }
ns_count :: proc "contextless" (array: id) -> int { return int(send(uint, array, "count")) if array != nil else 0 }
ns_at :: proc "contextless" (array: id, i: int) -> id { return send(id, array, "objectAtIndex:", uint(i)) }
ns_data :: proc "contextless" (bytes: []u8) -> id {
	return send(id, class("NSData"), "dataWithBytes:length:", rawptr(raw_data(bytes)), uint(len(bytes)))
}
ns_file_url :: proc "contextless" (path: string) -> id { return send(id, class("NSURL"), "fileURLWithPath:", ns_string(path)) }

// Paths for file URLs, the full text for others.
paths_from_urls :: proc(urls: id, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, ns_count(urls), allocator)
	for i in 0 ..< ns_count(urls) {
		url := ns_at(urls, i)
		text := send(id, url, "path") if send(bool, url, "isFileURL") else send(id, url, "absoluteString")
		if s := string_from_ns(text, allocator); s != "" do append(&out, s)
	}
	return out[:]
}

// ---- Classes implemented in Odin

Method :: struct { name: cstring, imp: rawptr, types: cstring }

// Every class gets a pointer-sized instance variable for its Odin object.
make_class :: proc(name, superclass: cstring, protocols: []cstring, methods: []Method) -> id {
	c := objc_allocateClassPair(class(superclass), name, 0)
	if c == nil do return class(name)
	class_addIvar(c, "hc_object", size_of(rawptr), 3, "^v")
	for p in protocols do if protocol := objc_getProtocol(p); protocol != nil do class_addProtocol(c, protocol)
	for m in methods do class_addMethod(c, selector(m.name), m.imp, m.types)
	objc_registerClassPair(c)
	return c
}
object_slot :: #force_inline proc "contextless" (object: id) -> ^rawptr {
	offset := ivar_getOffset(class_getInstanceVariable(send(id, object, "class"), "hc_object"))
	return (^rawptr)(uintptr(object) + uintptr(offset))
}

Super :: struct { receiver, superclass: id }
super_of :: proc "contextless" (object: id) -> Super {
	return {object, class_getSuperclass(send(id, object, "class"))}
}
