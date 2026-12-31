// Pictures through the Windows Imaging Component, which every Windows has: PNG, JPEG, GIF, TIFF, BMP, ICO, and what the user installed from
// the store (WebP, HEIC, AVIF). Colour profiles are not applied.
//
// Everything here may run on any thread, also before app_init: each call has its own objects.
package gfx

import win "core:sys/windows"

// Pixels are straight RGBA and belong to the caller. The natural size is that of the file, turned as the camera says.
Picture :: struct {
	pixels:                        []u8,
	width, height:                 int,
	natural_width, natural_height: int,
}

// False when `hr` failed. S_FALSE is a success.
@(private)
ok_hr :: #force_inline proc "contextless" (hr: HRESULT) -> bool { return hr >= 0 }

// Gives up an object of COM; nil is fine.
@(private)
com_release :: proc "contextless" (object: ^$T) {
	if object == nil do return
	unknown := (^IUnknown)(rawptr(object))
	unknown.Release(unknown)
}

// COM for a thread that may not have it. The result goes to com_leave.
@(private)
com_enter :: proc() -> bool { return ok_hr(win.CoInitializeEx(nil, .MULTITHREADED)) } // fails when the thread has another model, which is fine
@(private)
com_leave :: proc(entered: bool) { if entered do win.CoUninitialize() }

@(private = "file")
imaging_factory :: proc() -> ^IWICImagingFactory {
	CLSCTX_INPROC_SERVER :: 1
	factory: rawptr
	hr := win.CoCreateInstance(&CLSID_WICImagingFactory, nil, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory, &factory)
	return (^IWICImagingFactory)(factory) if ok_hr(hr) else nil
}

// The PNG inside of an .icns file whose width is closest to `size` from above, or the largest one. Nil if `bytes` is something else.
@(private)
icns_picture :: proc(bytes: []u8, size: int) -> []u8 {
	big_endian :: proc(b: []u8) -> int { return int(b[0]) << 24 | int(b[1]) << 16 | int(b[2]) << 8 | int(b[3]) }
	if len(bytes) < 8 || string(bytes[:4]) != "icns" do return nil
	best: []u8
	best_width := 0
	for at := 8; at + 8 <= len(bytes); {
		length := big_endian(bytes[at + 4:])
		if length < 8 || length > len(bytes) - at do break
		entry := bytes[at + 8:at + length]
		at += length
		if len(entry) < 24 || string(entry[:8]) != "\x89PNG\r\n\x1a\n" do continue
		width := big_endian(entry[16:])
		better := width > best_width if best_width < size else width >= size && width < best_width
		if better do best, best_width = entry, width
	}
	return best
}

// 1..8 as in EXIF.
@(private = "file")
orientation_of :: proc(decoder: ^IWICBitmapDecoder, frame: ^IWICBitmapFrameDecode) -> int {
	container: GUID
	// The decoder of HEIF turns the picture itself
	if !ok_hr(decoder->GetContainerFormat(&container)) || container == GUID_ContainerFormatHeif do return 1
	reader: ^IWICMetadataQueryReader
	if !ok_hr(frame->GetMetadataQueryReader(&reader)) || reader == nil do return 1
	defer com_release(reader)
	value: PROPVARIANT
	if !ok_hr(reader->GetMetadataByName("System.Photo.Orientation", &value)) do return 1
	defer PropVariantClear(&value)
	VT_UI2 :: 18
	orientation := int((^u16)(&value.data)^)
	return orientation if value.vt == VT_UI2 && orientation >= 1 && orientation <= 8 else 1
}

// Decodes the first picture of a file, or the first of its largest ones among 32, scaled down to at most `limit` pixels wide and high.
picture_decode :: proc(bytes: []u8, limit: int, largest: bool, max_side := 65_536, max_pixels := 1 << 30, allocator := context.allocator) -> (out: Picture, ok: bool) {
	if len(bytes) == 0 || len(bytes) > int(max(u32)) || limit <= 0 do return
	source := bytes
	if inner := icns_picture(bytes, limit); inner != nil do source = inner
	entered := com_enter()
	defer com_leave(entered)
	factory := imaging_factory()
	if factory == nil do return
	defer com_release(factory)
	stream: ^IWICStream
	if !ok_hr(factory->CreateStream(&stream)) do return
	defer com_release(stream)
	if !ok_hr(stream->InitializeFromMemory(raw_data(source), u32(len(source)))) do return
	METADATA_ON_DEMAND :: 0
	decoder: ^IWICBitmapDecoder
	if !ok_hr(factory->CreateDecoderFromStream(stream, nil, METADATA_ON_DEMAND, &decoder)) do return
	defer com_release(decoder)

	count: u32
	if !ok_hr(decoder->GetFrameCount(&count)) || count == 0 do return
	frame: ^IWICBitmapFrameDecode
	defer com_release(frame)
	width, height: u32
	for i in 0 ..< (min(count, 32) if largest else 1) {
		other: ^IWICBitmapFrameDecode
		w, h: u32
		if !ok_hr(decoder->GetFrame(i, &other)) do continue
		if ok_hr(other->GetSize(&w, &h)) && u64(w) * u64(h) > u64(width) * u64(height) {
			com_release(frame)
			frame, width, height = other, w, h
		} else {
			com_release(other)
		}
	}
	if frame == nil || int(width) > max_side || int(height) > max_side || int(width) * int(height) > max_pixels do return

	// Scaled with premultiplied alpha, else the colour of transparent pixels bleeds into the edges
	converter: ^IWICFormatConverter
	if !ok_hr(factory->CreateFormatConverter(&converter)) do return
	defer com_release(converter)
	if !ok_hr(converter->Initialize(frame, &GUID_WICPixelFormat32bppPBGRA, 0, nil, 0, 0)) do return
	pixels: ^IWICBitmapSource = converter
	w, h := int(width), int(height)
	scaler: ^IWICBitmapScaler
	defer com_release(scaler)
	if longest := max(w, h); longest > limit {
		w, h = max(1, (w * limit + longest / 2) / longest), max(1, (h * limit + longest / 2) / longest)
		FANT :: 3
		if !ok_hr(factory->CreateBitmapScaler(&scaler)) do return
		if !ok_hr(scaler->Initialize(converter, u32(w), u32(h), FANT)) do return
		pixels = scaler
	}
	size := w * h * 4
	if size > int(max(i32)) do return
	raw, raw_error := make([]u8, size, context.allocator)
	if raw_error != nil do return
	defer delete(raw, context.allocator)
	if !ok_hr(pixels->CopyPixels(nil, u32(w * 4), u32(size), raw_data(raw))) do return

	orientation := orientation_of(decoder, frame)
	turned := orientation >= 5
	out.width, out.height = (h if turned else w), (w if turned else h)
	out.natural_width, out.natural_height = int(height if turned else width), int(width if turned else height)
	result, result_error := make([]u8, size, allocator)
	if result_error != nil do return {}, false
	out.pixels = result
	for y in 0 ..< out.height do for x in 0 ..< out.width {
		sx, sy := x, y
		switch orientation { // where the pixel of the turned picture is in the file
		case 2: sx = w - 1 - x
		case 3: sx, sy = w - 1 - x, h - 1 - y
		case 4: sy = h - 1 - y
		case 5: sx, sy = y, x
		case 6: sx, sy = y, h - 1 - x
		case 7: sx, sy = w - 1 - y, h - 1 - x
		case 8: sx, sy = w - 1 - y, x
		}
		from, to := raw[(sy * w + sx) * 4:][:4], result[(y * out.width + x) * 4:][:4]
		a := u32(from[3])
		to[3] = u8(a)
		if a == 0 do continue // new memory is zero
		for c in 0 ..< 3 do to[c] = from[2 - c] if a == 255 else u8(min(255, (u32(from[2 - c]) * 255 + a / 2) / a))
	}
	return out, true
}

// `pixels` is straight RGBA, w * h * 4 bytes.
picture_encode_png :: proc(pixels: []u8, w, h: int, allocator := context.allocator) -> (png: []u8, ok: bool) {
	if w <= 0 || h <= 0 || w > 65_536 || h > 65_536 || len(pixels) < w * h * 4 || w * h * 4 > int(max(i32)) do return
	entered := com_enter()
	defer com_leave(entered)
	factory := imaging_factory()
	if factory == nil do return
	defer com_release(factory)
	// PNG in this component has BGRA, not RGBA
	swapped, swap_error := make([]u8, w * h * 4, context.allocator)
	if swap_error != nil do return
	defer delete(swapped, context.allocator)
	for i := 0; i < len(swapped); i += 4 {
		swapped[i], swapped[i + 1], swapped[i + 2], swapped[i + 3] = pixels[i + 2], pixels[i + 1], pixels[i], pixels[i + 3]
	}
	bitmap: ^IWICBitmap
	if !ok_hr(factory->CreateBitmapFromMemory(u32(w), u32(h), &GUID_WICPixelFormat32bppBGRA, u32(w * 4), u32(len(swapped)), raw_data(swapped), &bitmap)) do return
	defer com_release(bitmap)

	stream: ^IStream
	if !ok_hr(CreateStreamOnHGlobal(nil, true, &stream)) do return
	defer com_release(stream)
	encoder: ^IWICBitmapEncoder
	if !ok_hr(factory->CreateEncoder(&GUID_ContainerFormatPng, nil, &encoder)) do return
	defer com_release(encoder)
	NO_CACHE :: 2
	if !ok_hr(encoder->Initialize(stream, NO_CACHE)) do return
	frame: ^IWICBitmapFrameEncode
	if !ok_hr(encoder->CreateNewFrame(&frame, nil)) do return
	defer com_release(frame)
	format := GUID_WICPixelFormat32bppBGRA
	if !ok_hr(frame->Initialize(nil)) || !ok_hr(frame->SetSize(u32(w), u32(h))) || !ok_hr(frame->SetPixelFormat(&format)) do return
	if !ok_hr(frame->WriteSource(bitmap, nil)) || !ok_hr(frame->Commit()) || !ok_hr(encoder->Commit()) do return

	SEEK_SET, SEEK_END :: 0, 2
	end: win.ULARGE_INTEGER
	if !ok_hr(stream->Seek(0, SEEK_END, &end)) || end == 0 || u64(end) > u64(max(i32)) || !ok_hr(stream->Seek(0, SEEK_SET, nil)) do return
	out, out_error := make([]u8, int(end), allocator)
	if out_error != nil do return
	read: u32
	if !ok_hr(stream->Read(raw_data(out), u32(len(out)), &read)) || int(read) != len(out) {
		delete(out, allocator)
		return nil, false
	}
	return out, true
}

// ---- Declarations: order of the methods from wincodec.h

// 24 bytes on 64 bits; the PROPVARIANT of Odin's bindings is too small.
@(private)
PROPVARIANT :: struct { vt: u16, reserved: [3]u16, data: [2]u64 }
#assert(size_of(PROPVARIANT) == 24)

@(private) IWICBitmapSource :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IWICBitmapSource_Vtbl }
@(private) IWICBitmapSource_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetSize: proc "system" (this: ^IWICBitmapSource, width, height: ^u32) -> HRESULT,
	GetPixelFormat: proc "system" (this: ^IWICBitmapSource, format: ^GUID) -> HRESULT,
	GetResolution, CopyPalette: rawptr,
	CopyPixels: proc "system" (this: ^IWICBitmapSource, area: ^[4]i32, stride, size: u32, pixels: [^]u8) -> HRESULT,
}
#assert(size_of(IWICBitmapSource_Vtbl) == 8 * size_of(rawptr))

@(private) IWICBitmap :: struct #raw_union { #subtype IWICBitmapSource: IWICBitmapSource, using vtable: ^IWICBitmap_Vtbl }
@(private) IWICBitmap_Vtbl :: struct {
	using IWICBitmapSource_Vtbl: IWICBitmapSource_Vtbl,
	Lock, SetPalette, SetResolution: rawptr,
}
#assert(size_of(IWICBitmap_Vtbl) == 11 * size_of(rawptr))

@(private) IWICMetadataQueryReader :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IWICMetadataQueryReader_Vtbl }
@(private) IWICMetadataQueryReader_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetContainerFormat, GetLocation: rawptr,
	GetMetadataByName: proc "system" (this: ^IWICMetadataQueryReader, name: cstring16, value: ^PROPVARIANT) -> HRESULT,
	GetEnumerator: rawptr,
}
#assert(size_of(IWICMetadataQueryReader_Vtbl) == 7 * size_of(rawptr))

@(private) IWICBitmapFrameDecode :: struct #raw_union { #subtype IWICBitmapSource: IWICBitmapSource, using vtable: ^IWICBitmapFrameDecode_Vtbl }
@(private) IWICBitmapFrameDecode_Vtbl :: struct {
	using IWICBitmapSource_Vtbl: IWICBitmapSource_Vtbl,
	GetMetadataQueryReader: proc "system" (this: ^IWICBitmapFrameDecode, reader: ^^IWICMetadataQueryReader) -> HRESULT,
	GetColorContexts, GetThumbnail: rawptr,
}
#assert(size_of(IWICBitmapFrameDecode_Vtbl) == 11 * size_of(rawptr))

@(private) IWICBitmapDecoder :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IWICBitmapDecoder_Vtbl }
@(private) IWICBitmapDecoder_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	QueryCapability, Initialize: rawptr,
	GetContainerFormat: proc "system" (this: ^IWICBitmapDecoder, format: ^GUID) -> HRESULT,
	GetDecoderInfo, CopyPalette, GetMetadataQueryReader, GetPreview, GetColorContexts, GetThumbnail: rawptr,
	GetFrameCount: proc "system" (this: ^IWICBitmapDecoder, count: ^u32) -> HRESULT,
	GetFrame: proc "system" (this: ^IWICBitmapDecoder, index: u32, frame: ^^IWICBitmapFrameDecode) -> HRESULT,
}
#assert(size_of(IWICBitmapDecoder_Vtbl) == 14 * size_of(rawptr))

@(private) IWICBitmapFrameEncode :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IWICBitmapFrameEncode_Vtbl }
@(private) IWICBitmapFrameEncode_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	Initialize: proc "system" (this: ^IWICBitmapFrameEncode, options: ^IUnknown) -> HRESULT,
	SetSize: proc "system" (this: ^IWICBitmapFrameEncode, width, height: u32) -> HRESULT,
	SetResolution: rawptr,
	SetPixelFormat: proc "system" (this: ^IWICBitmapFrameEncode, format: ^GUID) -> HRESULT,
	SetColorContexts, SetPalette, SetThumbnail, WritePixels: rawptr,
	WriteSource: proc "system" (this: ^IWICBitmapFrameEncode, source: ^IWICBitmapSource, area: ^[4]i32) -> HRESULT,
	Commit: proc "system" (this: ^IWICBitmapFrameEncode) -> HRESULT,
	GetMetadataQueryWriter: rawptr,
}
#assert(size_of(IWICBitmapFrameEncode_Vtbl) == 14 * size_of(rawptr))

@(private) IWICBitmapEncoder :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IWICBitmapEncoder_Vtbl }
@(private) IWICBitmapEncoder_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	Initialize: proc "system" (this: ^IWICBitmapEncoder, stream: ^IStream, cache: i32) -> HRESULT,
	GetContainerFormat, GetEncoderInfo, SetColorContexts, SetPalette, SetThumbnail, SetPreview: rawptr,
	CreateNewFrame: proc "system" (this: ^IWICBitmapEncoder, frame: ^^IWICBitmapFrameEncode, options: ^^IUnknown) -> HRESULT,
	Commit: proc "system" (this: ^IWICBitmapEncoder) -> HRESULT,
	GetMetadataQueryWriter: rawptr,
}
#assert(size_of(IWICBitmapEncoder_Vtbl) == 13 * size_of(rawptr))

@(private) IWICFormatConverter :: struct #raw_union { #subtype IWICBitmapSource: IWICBitmapSource, using vtable: ^IWICFormatConverter_Vtbl }
@(private) IWICFormatConverter_Vtbl :: struct {
	using IWICBitmapSource_Vtbl: IWICBitmapSource_Vtbl,
	Initialize: proc "system" (this: ^IWICFormatConverter, source: ^IWICBitmapSource, format: ^GUID, dither: i32, palette: ^IUnknown, alpha_threshold: f64, palette_type: i32) -> HRESULT,
	CanConvert: rawptr,
}
#assert(size_of(IWICFormatConverter_Vtbl) == 10 * size_of(rawptr))

@(private) IWICBitmapScaler :: struct #raw_union { #subtype IWICBitmapSource: IWICBitmapSource, using vtable: ^IWICBitmapScaler_Vtbl }
@(private) IWICBitmapScaler_Vtbl :: struct {
	using IWICBitmapSource_Vtbl: IWICBitmapSource_Vtbl,
	Initialize: proc "system" (this: ^IWICBitmapScaler, source: ^IWICBitmapSource, width, height: u32, mode: i32) -> HRESULT,
}
#assert(size_of(IWICBitmapScaler_Vtbl) == 9 * size_of(rawptr))

@(private) IWICStream :: struct #raw_union { #subtype IStream: IStream, using vtable: ^IWICStream_Vtbl }
@(private) IWICStream_Vtbl :: struct {
	using IStreamVtbl: win.IStreamVtbl,
	InitializeFromIStream, InitializeFromFilename: rawptr,
	InitializeFromMemory: proc "system" (this: ^IWICStream, bytes: [^]u8, size: u32) -> HRESULT,
	InitializeFromIStreamRegion: rawptr,
}
#assert(size_of(IWICStream_Vtbl) == 18 * size_of(rawptr))

@(private) IWICImagingFactory :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IWICImagingFactory_Vtbl }
@(private) IWICImagingFactory_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	CreateDecoderFromFilename: rawptr,
	CreateDecoderFromStream: proc "system" (this: ^IWICImagingFactory, stream: ^IStream, vendor: ^GUID, options: i32, decoder: ^^IWICBitmapDecoder) -> HRESULT,
	CreateDecoderFromFileHandle, CreateComponentInfo, CreateDecoder: rawptr,
	CreateEncoder: proc "system" (this: ^IWICImagingFactory, container, vendor: ^GUID, encoder: ^^IWICBitmapEncoder) -> HRESULT,
	CreatePalette: rawptr,
	CreateFormatConverter: proc "system" (this: ^IWICImagingFactory, converter: ^^IWICFormatConverter) -> HRESULT,
	CreateBitmapScaler: proc "system" (this: ^IWICImagingFactory, scaler: ^^IWICBitmapScaler) -> HRESULT,
	CreateBitmapClipper, CreateBitmapFlipRotator: rawptr,
	CreateStream: proc "system" (this: ^IWICImagingFactory, stream: ^^IWICStream) -> HRESULT,
	CreateColorContext, CreateColorTransformer, CreateBitmap, CreateBitmapFromSource, CreateBitmapFromSourceRect: rawptr,
	CreateBitmapFromMemory: proc "system" (this: ^IWICImagingFactory, width, height: u32, format: ^GUID, stride, size: u32, pixels: [^]u8, bitmap: ^^IWICBitmap) -> HRESULT,
	CreateBitmapFromHBITMAP, CreateBitmapFromHICON, CreateComponentEnumerator, CreateFastMetadataEncoderFromDecoder,
	CreateFastMetadataEncoderFromFrameDecode, CreateQueryWriter, CreateQueryWriterFromReader: rawptr,
}
#assert(size_of(IWICImagingFactory_Vtbl) == 28 * size_of(rawptr))

@(private) IID_IWICImagingFactory := GUID{0xec5ec8a9, 0xc395, 0x4314, {0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70}}
@(private) CLSID_WICImagingFactory := GUID{0xcacaf262, 0x9370, 0x4615, {0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a}}
@(private) GUID_ContainerFormatPng := GUID{0x1b7cfaf4, 0x713f, 0x473c, {0xbb, 0xcd, 0x61, 0x37, 0x42, 0x5f, 0xae, 0xaf}}
@(private) GUID_WICPixelFormat32bppBGRA := GUID{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f}}
@(private) GUID_WICPixelFormat32bppPBGRA := GUID{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x10}}
@(private) GUID_ContainerFormatHeif := GUID{0xe1e62521, 0x6787, 0x405b, {0xa3, 0x39, 0x50, 0x07, 0x15, 0xb5, 0x76, 0x3f}}
