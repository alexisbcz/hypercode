// Decodes pictures with ImageIO: PNG, JPEG, GIF, WebP, HEIC, AVIF, TIFF, BMP, ICO, ICNS. Runs on a worker thread.
package workbench

import "base:runtime"

foreign import CoreFoundation "system:CoreFoundation.framework"
foreign import CoreGraphics "system:CoreGraphics.framework"
foreign import ImageIO "system:ImageIO.framework"

@(private = "file")
CGRect :: struct {
	x, y, width, height: f64,
}

@(private = "file", default_calling_convention = "c")
foreign CoreFoundation {
	kCFTypeDictionaryKeyCallBacks: struct {}
	kCFTypeDictionaryValueCallBacks: struct {}
	kCFBooleanTrue: rawptr
	kCFAllocatorNull: rawptr
	CFRelease :: proc(object: rawptr) ---
	CFDataCreateWithBytesNoCopy :: proc(allocator: rawptr, bytes: rawptr, length: int, deallocator: rawptr) -> rawptr ---
	CFNumberCreate :: proc(allocator: rawptr, type: int, value: rawptr) -> rawptr ---
	CFDictionaryCreate :: proc(allocator: rawptr, keys, values: [^]rawptr, count: int, key_callbacks, value_callbacks: rawptr) -> rawptr ---
}

@(private = "file", default_calling_convention = "c")
foreign CoreGraphics {
	kCGColorSpaceSRGB: rawptr
	CGColorSpaceCreateWithName :: proc(name: rawptr) -> rawptr ---
	CGBitmapContextCreate :: proc(data: rawptr, width, height, bits, bytes_per_row: uint, space: rawptr, info: u32) -> rawptr ---
	CGContextDrawImage :: proc(ctx: rawptr, rect: CGRect, image: rawptr) ---
	CGImageGetWidth :: proc(image: rawptr) -> uint ---
	CGImageGetHeight :: proc(image: rawptr) -> uint ---
}

@(private = "file", default_calling_convention = "c")
foreign ImageIO {
	kCGImageSourceCreateThumbnailFromImageAlways: rawptr
	kCGImageSourceCreateThumbnailWithTransform: rawptr
	kCGImageSourceThumbnailMaxPixelSize: rawptr
	CGImageSourceCreateWithData :: proc(data, options: rawptr) -> rawptr ---
	CGImageSourceGetCount :: proc(source: rawptr) -> uint ---
	CGImageSourceCreateImageAtIndex :: proc(source: rawptr, index: uint, options: rawptr) -> rawptr ---
	CGImageSourceCreateThumbnailAtIndex :: proc(source: rawptr, index: uint, options: rawptr) -> rawptr ---
}

@(private = "file")
CF_NUMBER_SINT64 :: 4
@(private = "file")
ALPHA_PREMULTIPLIED_LAST :: 1

@(private)
Decoded_Image :: struct {
	pixels:                       []u8, // straight RGBA, owned by the allocator; at most `limit` pixels wide or high
	width, height:                int,
	natural_width, natural_height: f64,
}

@(private)
image_decode :: proc(bytes: []u8, limit: int, allocator: runtime.Allocator) -> (out: Decoded_Image, ok: bool) {
	if len(bytes) == 0 do return
	data := CFDataCreateWithBytesNoCopy(nil, raw_data(bytes), len(bytes), kCFAllocatorNull)
	if data == nil do return
	defer CFRelease(data)
	source := CGImageSourceCreateWithData(data, nil)
	if source == nil do return
	defer CFRelease(source)

	// An icon file has several sizes, an animation many frames: the first of the largest
	best, best_width, best_height := uint(0), uint(0), uint(0)
	for i in 0 ..< min(CGImageSourceGetCount(source), 32) {
		image := CGImageSourceCreateImageAtIndex(source, i, nil) // decodes nothing yet
		if image == nil do continue
		w, h := CGImageGetWidth(image), CGImageGetHeight(image)
		CFRelease(image)
		if w * h > best_width * best_height do best, best_width, best_height = i, w, h
	}
	if best_width == 0 || best_height == 0 do return

	longest := max(best_width, best_height)
	size := i64(min(longest, uint(limit)))
	number := CFNumberCreate(nil, CF_NUMBER_SINT64, &size)
	defer CFRelease(number)
	keys := [3]rawptr{kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceCreateThumbnailWithTransform, kCGImageSourceThumbnailMaxPixelSize}
	values := [3]rawptr{kCFBooleanTrue, kCFBooleanTrue, number}
	options := CFDictionaryCreate(nil, raw_data(keys[:]), raw_data(values[:]), 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)
	defer CFRelease(options)
	image := CGImageSourceCreateThumbnailAtIndex(source, best, options) // turned as the camera says
	if image == nil do return
	defer CFRelease(image)

	width, height := CGImageGetWidth(image), CGImageGetHeight(image)
	if width == 0 || height == 0 do return
	pixels, err := make([]u8, width * height * 4, allocator)
	if err != nil do return
	space := CGColorSpaceCreateWithName(kCGColorSpaceSRGB)
	defer CFRelease(space)
	ctx := CGBitmapContextCreate(raw_data(pixels), width, height, 8, width * 4, space, ALPHA_PREMULTIPLIED_LAST)
	if ctx == nil {
		delete(pixels, allocator)
		return
	}
	CGContextDrawImage(ctx, {0, 0, f64(width), f64(height)}, image)
	CFRelease(ctx)
	for i := 0; i < len(pixels); i += 4 {
		a := u32(pixels[i + 3])
		if a == 0 || a == 255 do continue
		for k in 0 ..< 3 do pixels[i + k] = u8(min(255, (u32(pixels[i + k]) * 255 + a / 2) / a))
	}
	scale := f64(longest) / f64(max(width, height))
	return {pixels, int(width), int(height), f64(width) * scale, f64(height) * scale}, true
}
