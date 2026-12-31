// Makes a small PNG of any picture that ImageIO can read. For worker threads.
package wb_extensions

import "base:runtime"

foreign import CoreFoundation "system:CoreFoundation.framework"
foreign import ImageIO "system:ImageIO.framework"

@(private = "file", default_calling_convention = "c")
foreign CoreFoundation {
	kCFTypeDictionaryKeyCallBacks: struct {}
	kCFTypeDictionaryValueCallBacks: struct {}
	kCFBooleanTrue: rawptr
	kCFAllocatorNull: rawptr
	CFRelease :: proc(object: rawptr) ---
	CFDataCreateWithBytesNoCopy :: proc(allocator: rawptr, bytes: rawptr, length: int, deallocator: rawptr) -> rawptr ---
	CFDataCreateMutable :: proc(allocator: rawptr, capacity: int) -> rawptr ---
	CFDataGetLength :: proc(data: rawptr) -> int ---
	CFDataGetBytePtr :: proc(data: rawptr) -> [^]u8 ---
	CFNumberCreate :: proc(allocator: rawptr, type: int, value: rawptr) -> rawptr ---
	CFNumberGetValue :: proc(number: rawptr, type: int, value: rawptr) -> bool ---
	CFDictionaryCreate :: proc(allocator: rawptr, keys, values: [^]rawptr, count: int, key_callbacks, value_callbacks: rawptr) -> rawptr ---
	CFDictionaryGetValue :: proc(dictionary, key: rawptr) -> rawptr ---
	CFStringCreateWithBytes :: proc(allocator: rawptr, bytes: [^]u8, length: int, encoding: u32, external: b8) -> rawptr ---
}

@(private = "file", default_calling_convention = "c")
foreign ImageIO {
	kCGImageSourceCreateThumbnailFromImageAlways: rawptr
	kCGImageSourceCreateThumbnailWithTransform: rawptr
	kCGImageSourceThumbnailMaxPixelSize: rawptr
	kCGImagePropertyPixelWidth: rawptr
	kCGImagePropertyPixelHeight: rawptr
	CGImageSourceCreateWithData :: proc(data, options: rawptr) -> rawptr ---
	CGImageSourceCopyPropertiesAtIndex :: proc(source: rawptr, index: uint, options: rawptr) -> rawptr ---
	CGImageSourceCreateThumbnailAtIndex :: proc(source: rawptr, index: uint, options: rawptr) -> rawptr ---
	CGImageDestinationCreateWithData :: proc(data, type: rawptr, count: uint, options: rawptr) -> rawptr ---
	CGImageDestinationAddImage :: proc(destination, image, properties: rawptr) ---
	CGImageDestinationFinalize :: proc(destination: rawptr) -> bool ---
}

@(private = "file")
SINT64 :: 4
@(private = "file")
UTF8 :: 0x08000100
@(private = "file")
MAX_PIXELS :: 100_000_000

// The first picture of the file, at most `size` pixels wide and high.
@(private)
picture_convert :: proc(bytes: []u8, size: int, allocator: runtime.Allocator) -> (png: []u8, ok: bool) {
	if len(bytes) == 0 do return
	data := CFDataCreateWithBytesNoCopy(nil, raw_data(bytes), len(bytes), kCFAllocatorNull)
	if data == nil do return
	defer CFRelease(data)
	source := CGImageSourceCreateWithData(data, nil)
	if source == nil do return
	defer CFRelease(source)

	properties := CGImageSourceCopyPropertiesAtIndex(source, 0, nil) // from the head of the file
	if properties == nil do return
	width, height: i64
	if v := CFDictionaryGetValue(properties, kCGImagePropertyPixelWidth); v != nil do CFNumberGetValue(v, SINT64, &width)
	if v := CFDictionaryGetValue(properties, kCGImagePropertyPixelHeight); v != nil do CFNumberGetValue(v, SINT64, &height)
	CFRelease(properties)
	if width <= 0 || height <= 0 || width > 65_536 || height > 65_536 || width * height > MAX_PIXELS do return

	limit := min(max(width, height), i64(size))
	number := CFNumberCreate(nil, SINT64, &limit)
	defer CFRelease(number)
	keys := [3]rawptr{kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceCreateThumbnailWithTransform, kCGImageSourceThumbnailMaxPixelSize}
	values := [3]rawptr{kCFBooleanTrue, kCFBooleanTrue, number}
	options := CFDictionaryCreate(nil, raw_data(keys[:]), raw_data(values[:]), 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)
	defer CFRelease(options)
	image := CGImageSourceCreateThumbnailAtIndex(source, 0, options)
	if image == nil do return
	defer CFRelease(image)

	TYPE := "public.png"
	type := CFStringCreateWithBytes(nil, raw_data(TYPE), len(TYPE), UTF8, false)
	defer CFRelease(type)
	out := CFDataCreateMutable(nil, 0)
	defer CFRelease(out)
	destination := CGImageDestinationCreateWithData(out, type, 1, nil)
	if destination == nil do return
	defer CFRelease(destination)
	CGImageDestinationAddImage(destination, image, nil)
	if !CGImageDestinationFinalize(destination) do return
	copied, err := make([]u8, CFDataGetLength(out), allocator)
	if err != nil do return
	copy(copied, CFDataGetBytePtr(out)[:len(copied)])
	return copied, true
}
