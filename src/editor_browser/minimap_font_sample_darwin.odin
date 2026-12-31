// Ported from vscode/src/vs/editor/browser/viewParts/minimap/minimapCharRendererFactory.ts (MIT)
// `createSampleData`: `gfx` draws text on the GPU only, so the font sample comes straight from CoreText.
package editor_browser

import "core:strings"

foreign import CoreText "system:CoreText.framework"
foreign import CoreGraphics "system:CoreGraphics.framework"
foreign import CoreFoundation "system:CoreFoundation.framework"

@(private = "file")
Point :: struct {x, y: f64}

@(private = "file", default_calling_convention = "c")
foreign CoreText {
	CTFontCreateWithName :: proc(name: rawptr, size: f64, m: rawptr) -> rawptr ---
	CTFontCreateCopyWithSymbolicTraits :: proc(font: rawptr, size: f64, m: rawptr, value, mask: u32) -> rawptr ---
	CTFontCopyFamilyName :: proc(font: rawptr) -> rawptr ---
	CTFontCopyPostScriptName :: proc(font: rawptr) -> rawptr ---
	CTFontGetAscent :: proc(font: rawptr) -> f64 ---
	CTFontGetDescent :: proc(font: rawptr) -> f64 ---
	CTFontGetGlyphsForCharacters :: proc(font: rawptr, characters: [^]u16, glyphs: [^]u16, count: int) -> bool ---
	CTFontDrawGlyphs :: proc(font: rawptr, glyphs: [^]u16, positions: [^]Point, count: uint, ctx: rawptr) ---
}

@(private = "file", default_calling_convention = "c")
foreign CoreGraphics {
	CGColorSpaceCreateDeviceGray :: proc() -> rawptr ---
	CGColorSpaceRelease :: proc(space: rawptr) ---
	CGBitmapContextCreate :: proc(data: rawptr, width, height, bits, stride: uint, space: rawptr, info: u32) -> rawptr ---
	CGContextRelease :: proc(ctx: rawptr) ---
	CGContextSetGrayFillColor :: proc(ctx: rawptr, gray, alpha: f64) ---
	CGContextSetShouldSmoothFonts :: proc(ctx: rawptr, on: bool) ---
}

@(private = "file", default_calling_convention = "c")
foreign CoreFoundation {
	CFStringCreateWithBytes :: proc(allocator: rawptr, bytes: [^]u8, length: int, encoding: u32, external: b8) -> rawptr ---
	CFStringCompare :: proc(a, b: rawptr, options: uint) -> int ---
	CFRelease :: proc(object: rawptr) ---
}

@(private = "file")
create_font :: proc(name: string, only_exact: bool) -> rawptr {
	UTF8 :: 0x08000100
	CASE_INSENSITIVE :: 1
	text := CFStringCreateWithBytes(nil, raw_data(name), len(name), UTF8, false)
	if text == nil do return nil
	defer CFRelease(text)
	font := CTFontCreateWithName(text, MINIMAP_SAMPLED_CHAR_HEIGHT, nil)
	if font == nil || !only_exact do return font
	// An unknown name gives a substitute.
	for copy_name in ([2]proc "c" (rawptr) -> rawptr{CTFontCopyFamilyName, CTFontCopyPostScriptName}) {
		actual := copy_name(font)
		if actual == nil do continue
		same := CFStringCompare(actual, text, CASE_INSENSITIVE) == 0
		CFRelease(actual)
		if same do return font
	}
	CFRelease(font)
	return nil
}

// Draws every minimap character in bold, 16px, vertically centred, as white coverage. `out` is zeroed, one byte per pixel.
@(private)
minimap_os_sample_font :: proc(font_family: string, out: []u8) {
	font: rawptr
	families := font_family
	for part in strings.split_iterator(&families, ",") {
		name := strings.trim(part, " \t\"'")
		if name == "" do continue
		if name == "monospace" do name = "Menlo"
		font = create_font(name, true)
		if font != nil do break
	}
	if font == nil do font = create_font("Menlo", false)
	if font == nil do return
	defer CFRelease(font)
	BOLD :: 1 << 1
	if bold := CTFontCreateCopyWithSymbolicTraits(font, 0, nil, BOLD, BOLD); bold != nil {
		CFRelease(font)
		font = bold
	}

	WIDTH :: MINIMAP_CHAR_COUNT * MINIMAP_SAMPLED_CHAR_WIDTH
	space := CGColorSpaceCreateDeviceGray()
	defer CGColorSpaceRelease(space)
	ctx := CGBitmapContextCreate(raw_data(out), WIDTH, MINIMAP_SAMPLED_CHAR_HEIGHT, 8, WIDTH, space, 0)
	if ctx == nil do return
	defer CGContextRelease(ctx)
	CGContextSetShouldSmoothFonts(ctx, false)
	CGContextSetGrayFillColor(ctx, 1, 1)

	// textBaseline = 'middle': the middle of the em square is on the middle line. y goes up here.
	ascent, descent := CTFontGetAscent(font), CTFontGetDescent(font)
	baseline := MINIMAP_SAMPLED_CHAR_HEIGHT / 2 - (ascent - descent) / 2
	characters, glyphs: [MINIMAP_CHAR_COUNT]u16
	positions: [MINIMAP_CHAR_COUNT]Point
	for i in 0 ..< MINIMAP_CHAR_COUNT {
		characters[i] = u16(MINIMAP_START_CH_CODE + i) if i < MINIMAP_CHAR_COUNT - 1 else MINIMAP_UNKNOWN_CODE
		positions[i] = {f64(i * MINIMAP_SAMPLED_CHAR_WIDTH), baseline}
	}
	CTFontGetGlyphsForCharacters(font, raw_data(&characters), raw_data(&glyphs), MINIMAP_CHAR_COUNT)
	CTFontDrawGlyphs(font, raw_data(&glyphs), raw_data(&positions), MINIMAP_CHAR_COUNT, ctx)
}
