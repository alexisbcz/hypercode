// CoreText: font lookup, metrics, shaping and glyph rasterization.
package gfx

import "core:math"
import "core:slice"
import "core:strings"

foreign import CoreText "system:CoreText.framework"

@(private = "file")
CFRange :: struct { location, length: int }
@(private = "file")
CTParagraphStyleSetting :: struct { spec: u32, size: uint, value: rawptr }

@(private = "file", default_calling_convention = "c")
foreign CoreText {
	kCTFontAttributeName, kCTParagraphStyleAttributeName: id
	kCTFontFamilyNameAttribute, kCTFontNameAttribute, kCTFontDisplayNameAttribute, kCTFontTraitsAttribute: id
	kCTFontVariationAttribute, kCTFontCascadeListAttribute, kCTFontFeatureSettingsAttribute: id
	kCTFontWeightTrait, kCTFontSymbolicTrait: id
	kCTFontOpenTypeFeatureTag, kCTFontOpenTypeFeatureValue: id
	kCTFontVariationAxisIdentifierKey, kCTFontVariationAxisMinimumValueKey, kCTFontVariationAxisMaximumValueKey: id

	CTFontCreateWithFontDescriptor :: proc(descriptor: id, size: f64, m: ^CGAffineTransform) -> rawptr ---
	CTFontCreateCopyWithSymbolicTraits :: proc(font: rawptr, size: f64, m: ^CGAffineTransform, value, mask: u32) -> rawptr ---
	CTFontCopyFontDescriptor :: proc(font: rawptr) -> id ---
	CTFontCopyVariationAxes :: proc(font: rawptr) -> id ---
	CTFontGetSize :: proc(font: rawptr) -> f64 ---
	CTFontGetAscent :: proc(font: rawptr) -> f64 ---
	CTFontGetDescent :: proc(font: rawptr) -> f64 ---
	CTFontGetLeading :: proc(font: rawptr) -> f64 ---
	CTFontGetXHeight :: proc(font: rawptr) -> f64 ---
	CTFontGetCapHeight :: proc(font: rawptr) -> f64 ---
	CTFontGetUnderlinePosition :: proc(font: rawptr) -> f64 ---
	CTFontGetUnderlineThickness :: proc(font: rawptr) -> f64 ---
	CTFontGetSymbolicTraits :: proc(font: rawptr) -> u32 ---
	CTFontGetBoundingRectsForGlyphs :: proc(font: rawptr, orientation: u32, glyphs: [^]u16, rects: [^]NSRect, count: int) -> NSRect ---
	CTFontDrawGlyphs :: proc(font: rawptr, glyphs: [^]u16, positions: [^]NSPoint, count: uint, ctx: rawptr) ---
	CTFontDescriptorCreateWithAttributes :: proc(attributes: id) -> id ---
	CTFontDescriptorCreateCopyWithAttributes :: proc(descriptor, attributes: id) -> id ---
	CTFontDescriptorCreateMatchingFontDescriptors :: proc(descriptor, mandatory: id) -> id ---
	CTFontDescriptorCopyAttribute :: proc(descriptor, name: id) -> id ---
	CTFontManagerCreateFontDescriptorsFromData :: proc(data: id) -> id ---
	CTFontManagerCopyAvailableFontFamilyNames :: proc() -> id ---
	CTLineCreateWithAttributedString :: proc(text: id) -> rawptr ---
	CTLineGetGlyphRuns :: proc(line: rawptr) -> id ---
	CTLineGetTypographicBounds :: proc(line: rawptr, ascent, descent, leading: ^f64) -> f64 ---
	CTRunGetGlyphCount :: proc(run: id) -> int ---
	CTRunGetAttributes :: proc(run: id) -> id ---
	CTRunGetGlyphs :: proc(run: id, range: CFRange, out: [^]u16) ---
	CTRunGetPositions :: proc(run: id, range: CFRange, out: [^]NSPoint) ---
	CTRunGetAdvances :: proc(run: id, range: CFRange, out: [^]NSSize) ---
	CTRunGetStringIndices :: proc(run: id, range: CFRange, out: [^]int) ---
	CTParagraphStyleCreate :: proc(settings: [^]CTParagraphStyleSetting, count: uint) -> id ---
}

@(private = "file") TRAIT_ITALIC :: 1 << 0
@(private = "file") TRAIT_EXPANDED :: 1 << 5
@(private = "file") TRAIT_CONDENSED :: 1 << 6
@(private = "file") TRAIT_COLOR :: 1 << 13
@(private = "file") OBLIQUE :: 0.2 // tan of about 11 degrees, for families without an italic

@(private = "file")
Font_Rec :: struct {
	ct:             rawptr, // CTFont
	attributes:     id,     // for shaping: font and left-to-right paragraph
	size:           f32,
	letter_spacing: f32,
	embolden:       f32, // stroke width in points for synthetic bold
	oblique:        bool,
	color:          bool, // may have color glyphs
	metrics:        Font_Metrics,
}

@(private = "file")
Registered :: struct { family: string, descriptor: id }

@(private = "file")
fonts: [dynamic]Font_Rec // Font 1 is index 0
@(private = "file")
font_keys: map[string]Font
@(private = "file")
fallback_fonts: map[uint][dynamic]Font // by CFHash
@(private = "file")
registered: [dynamic]Registered
@(private = "file")
paragraph: id
@(private = "file")
raster_scratch: [dynamic]u8
@(private = "file")
gray_space, srgb_space: rawptr

@(private)
text_init :: proc() {
	LEFT_TO_RIGHT := i8(0)
	setting := CTParagraphStyleSetting{13, 1, &LEFT_TO_RIGHT} // kCTParagraphStyleSpecifierBaseWritingDirection
	paragraph = CTParagraphStyleCreate(&setting, 1)
	gray_space = CGColorSpaceCreateDeviceGray()
	srgb_space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB)
}

@(private = "file")
rec :: proc(font: Font) -> ^Font_Rec {
	if font == 0 || int(font) > len(fonts) do return nil
	return &fonts[font - 1]
}

// The font's size in points.
@(private)
font_em :: proc(font: Font) -> f32 {
	r := rec(font)
	return r.size if r != nil else 0
}

// ---- Lookup

@(private = "file")
css_weight :: proc(trait: f64) -> int {
	steps := [9]f64{-0.8, -0.6, -0.4, 0, 0.23, 0.3, 0.4, 0.56, 0.62} // NSFontWeightUltraLight .. Black
	best := 0
	for s, i in steps do if abs(s - trait) < abs(steps[best] - trait) do best = i
	return (best + 1) * 100
}
@(private = "file")
trait_weight :: proc(weight: int) -> f64 {
	steps := [9]f64{-0.8, -0.6, -0.4, 0, 0.23, 0.3, 0.4, 0.56, 0.62}
	return steps[clamp((weight + 50) / 100, 1, 9) - 1]
}

// What a family lookup found. `descriptor` is owned (+1).
@(private = "file")
Match :: struct { descriptor: id, weight: int, italic: bool }

@(private = "file")
best_match :: proc(candidates: id, weight: int, italic: bool) -> (m: Match, ok: bool) {
	best := max(int)
	for i in 0 ..< ns_count(candidates) {
		d := ns_at(candidates, i)
		traits := CTFontDescriptorCopyAttribute(d, kCTFontTraitsAttribute)
		w, symbolic := 400, u32(0)
		if traits != nil {
			if v := ns_get(traits, kCTFontWeightTrait); v != nil do w = css_weight(send(f64, v, "doubleValue"))
			if v := ns_get(traits, kCTFontSymbolicTrait); v != nil do symbolic = send(u32, v, "unsignedIntValue")
			CFRelease(traits)
		}
		is_italic := symbolic & TRAIT_ITALIC != 0
		score := font_match_score(w, is_italic, symbolic & (TRAIT_EXPANDED | TRAIT_CONDENSED) == 0, weight, italic)
		if score < best {
			best = score
			m = {d, w, is_italic}
			ok = true
		}
	}
	if ok do CFRetain(m.descriptor)
	return
}

@(private = "file")
installed :: proc(attribute: id, name: string) -> id { // autoreleased array or nil
	query := ns_dictionary()
	ns_set(query, attribute, ns_string(name))
	d := CTFontDescriptorCreateWithAttributes(query)
	defer CFRelease(d)
	found := CTFontDescriptorCreateMatchingFontDescriptors(d, send(id, class("NSSet"), "setWithObject:", attribute))
	if found == nil do return nil
	send(nil, found, "autorelease")
	return found if ns_count(found) > 0 else nil
}

// Family (or PostScript or full font name) to the best descriptor.
@(private = "file")
find_family :: proc(name: string, weight: int, italic: bool) -> (Match, bool) {
	system :: proc(font: id, weight: int, italic: bool) -> (Match, bool) {
		if font == nil do return {}, false
		ct := rawptr(font)
		slanted: rawptr
		if italic do slanted = CTFontCreateCopyWithSymbolicTraits(ct, 0, nil, TRAIT_ITALIC, TRAIT_ITALIC)
		defer if slanted != nil do CFRelease(slanted)
		return {CTFontCopyFontDescriptor(slanted if slanted != nil else ct), weight, slanted != nil}, true
	}
	family := name
	switch strings.to_lower(name, context.temp_allocator) {
	case "":
		return {}, false
	case "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif", "system":
		return system(send(id, class("NSFont"), "systemFontOfSize:weight:", f64(13), trait_weight(weight)), weight, italic)
	case "ui-monospace", "sf mono", "sfmono", "sfmono-regular":
		// A user-installed SF Mono wins; otherwise the copy that only AppKit hands out.
		if found := installed(kCTFontFamilyNameAttribute, "SF Mono"); found != nil do return best_match(found, weight, italic)
		return system(send(id, class("NSFont"), "monospacedSystemFontOfSize:weight:", f64(13), trait_weight(weight)), weight, italic)
	case "monospace": family = "Menlo"
	case "sans-serif": family = "Helvetica"
	case "serif", "ui-serif": family = "Times"
	case "cursive": family = "Apple Chancery"
	case "fantasy": family = "Papyrus"
	case "emoji": family = "Apple Color Emoji"
	case "math": family = "STIX Two Math"
	}
	own := send(id, class("NSMutableArray"), "array")
	for r in registered do if strings.equal_fold(r.family, family) do send(nil, own, "addObject:", r.descriptor)
	if ns_count(own) > 0 do return best_match(own, weight, italic)
	if found := installed(kCTFontFamilyNameAttribute, family); found != nil do return best_match(found, weight, italic)
	// Names like "Menlo-Bold" or "Menlo Bold" select one face.
	if found := installed(kCTFontNameAttribute, family); found != nil do return best_match(found, weight, italic)
	if found := installed(kCTFontDisplayNameAttribute, family); found != nil do return best_match(found, weight, italic)
	return {}, false
}

@(private = "file")
add_font :: proc(r: Font_Rec) -> Font {
	context.allocator = app.ctx.allocator
	out := r
	ct := r.ct
	attributes := new_object("NSMutableDictionary")
	ns_set(attributes, kCTFontAttributeName, id(ct))
	ns_set(attributes, kCTParagraphStyleAttributeName, paragraph)
	out.attributes = attributes
	out.size = f32(CTFontGetSize(ct))
	out.color = CTFontGetSymbolicTraits(ct) & TRAIT_COLOR != 0
	out.metrics = {
		ascent = f32(CTFontGetAscent(ct)), descent = f32(CTFontGetDescent(ct)), leading = f32(CTFontGetLeading(ct)),
		x_height = f32(CTFontGetXHeight(ct)), cap_height = f32(CTFontGetCapHeight(ct)),
		underline_position = f32(-CTFontGetUnderlinePosition(ct)), underline_thickness = f32(CTFontGetUnderlineThickness(ct)),
	}
	append(&fonts, out)
	return Font(len(fonts))
}

@(private = "file")
four_cc :: proc(tag: string) -> int {
	return int(tag[0]) << 24 | int(tag[1]) << 16 | int(tag[2]) << 8 | int(tag[3])
}

// Interned: equal descriptions give the same Font. Fonts live as long as the process. Call after app_init. Never returns 0:
// if no family is installed, the result is the system font. In the metrics, underline_position is positive downwards.
font_get :: proc(desc: Font_Desc) -> Font {
	context.allocator = app.ctx.allocator
	autorelease_pool()
	key := font_desc_key(desc, context.temp_allocator)
	if font, ok := font_keys[key]; ok do return font

	weight := clamp(desc.weight, 1, 1000) if desc.weight > 0 else 400
	italic := desc.style == .Italic
	match: Match
	found := false
	cascade := send(id, class("NSMutableArray"), "array")
	for family in desc.families {
		m := find_family(family, weight, italic) or_continue
		if !found {
			match, found = m, true
		} else {
			send(nil, cascade, "addObject:", m.descriptor)
			CFRelease(m.descriptor)
		}
	}
	if !found do match, _ = find_family("system-ui", weight, italic)

	attributes := ns_dictionary()
	if ns_count(cascade) > 0 do ns_set(attributes, kCTFontCascadeListAttribute, cascade)

	features := parse_font_settings(desc.features, context.temp_allocator)
	settings := send(id, class("NSMutableArray"), "array")
	add_feature :: proc(settings: id, tag: string, value: int) {
		entry := ns_dictionary()
		ns_set(entry, kCTFontOpenTypeFeatureTag, ns_string(tag))
		ns_set(entry, kCTFontOpenTypeFeatureValue, ns_int(value))
		send(nil, settings, "addObject:", entry)
	}
	if desc.letter_spacing != 0 { // CSS: letter-spacing turns optional ligatures off
		for tag in ([2]string{"liga", "clig"}) {
			explicit := false
			for f in features do if f.tag == tag do explicit = true
			if !explicit do add_feature(settings, tag, 0)
		}
	}
	for f in features do add_feature(settings, f.tag, int(f.value))
	if ns_count(settings) > 0 do ns_set(attributes, kCTFontFeatureSettingsAttribute, settings)

	size := f64(max(desc.size, 0.01))
	base := CTFontCreateWithFontDescriptor(match.descriptor, size, nil)
	variations := ns_dictionary()
	axes := CTFontCopyVariationAxes(base)
	if axes != nil {
		for i in 0 ..< ns_count(axes) {
			axis := ns_at(axes, i)
			tag := send(int, ns_get(axis, kCTFontVariationAxisIdentifierKey), "integerValue")
			if tag == four_cc("wght") && match.weight != weight {
				lo := send(f64, ns_get(axis, kCTFontVariationAxisMinimumValueKey), "doubleValue")
				hi := send(f64, ns_get(axis, kCTFontVariationAxisMaximumValueKey), "doubleValue")
				value := clamp(f64(weight), lo, hi)
				ns_set(variations, ns_int(tag), ns_number(value))
				match.weight = int(value)
			}
		}
		CFRelease(axes)
	}
	for v in parse_font_settings(desc.variations, context.temp_allocator) {
		ns_set(variations, ns_int(four_cc(v.tag)), ns_number(v.value))
	}
	if ns_count(variations) > 0 {
		// Keep the coordinates of the named instance that was matched.
		if old := CTFontDescriptorCopyAttribute(match.descriptor, kCTFontVariationAttribute); old != nil {
			merged := send(id, class("NSMutableDictionary"), "dictionaryWithDictionary:", old)
			send(nil, merged, "addEntriesFromDictionary:", variations)
			variations = merged
			CFRelease(old)
		}
		ns_set(attributes, kCTFontVariationAttribute, variations)
	}

	r := Font_Rec{letter_spacing = desc.letter_spacing}
	r.oblique = italic && !match.italic
	if weight >= 600 && match.weight < 600 do r.embolden = f32(size) / 24
	matrix_ := CGAffineTransform{1, 0, OBLIQUE, 1, 0, 0}
	if ns_count(attributes) > 0 || r.oblique {
		d := CTFontDescriptorCreateCopyWithAttributes(match.descriptor, attributes)
		r.ct = CTFontCreateWithFontDescriptor(d, size, &matrix_ if r.oblique else nil)
		CFRelease(d)
		CFRelease(base)
	} else {
		r.ct = base
	}
	CFRelease(match.descriptor)
	font := add_font(r)
	font_keys[strings.clone(key)] = font
	return font
}

font_metrics :: proc(font: Font) -> Font_Metrics {
	r := rec(font)
	return r.metrics if r != nil else {}
}

// Makes the fonts of a TTF/OTF/TTC file available to font_get, only inside this process. They are found under their own
// family names and, if given, under `family`. The data is copied. Register before the first font_get that needs it.
font_register_data :: proc(data: []u8, family := "") -> bool {
	context.allocator = app.ctx.allocator
	autorelease_pool()
	descriptors := CTFontManagerCreateFontDescriptorsFromData(ns_data(data))
	if descriptors == nil do return false
	defer CFRelease(descriptors)
	for i in 0 ..< ns_count(descriptors) {
		d := ns_at(descriptors, i)
		own := CTFontDescriptorCopyAttribute(d, kCTFontFamilyNameAttribute)
		if own != nil {
			append(&registered, Registered{string_from_ns(own, context.allocator), retain(d)})
			CFRelease(own)
		}
		if family != "" do append(&registered, Registered{strings.clone(family), retain(d)})
	}
	return ns_count(descriptors) > 0
}

font_exists :: proc(family: string) -> bool {
	autorelease_pool()
	m, ok := find_family(family, 400, false)
	if ok do CFRelease(m.descriptor)
	return ok
}

// Installed and registered family names, sorted. The caller owns the slice and the strings.
font_families :: proc(allocator := context.allocator) -> []string {
	autorelease_pool()
	out := make([dynamic]string, allocator)
	names := CTFontManagerCopyAvailableFontFamilyNames()
	defer CFRelease(names)
	for i in 0 ..< ns_count(names) {
		name := string_from_ns(ns_at(names, i))
		if !strings.has_prefix(name, ".") do append(&out, strings.clone(name, allocator))
	}
	next: for r in registered {
		for name in out do if name == r.family do continue next
		append(&out, strings.clone(r.family, allocator))
	}
	slice.sort(out[:])
	return out[:]
}

// ---- Shaping

@(private = "file")
font_of_run :: proc(base: Font, run: id) -> Font {
	context.allocator = app.ctx.allocator
	r := rec(base)
	ct := rawptr(ns_get(CTRunGetAttributes(run), kCTFontAttributeName))
	if ct == nil || ct == r.ct || CFEqual(ct, r.ct) do return base
	key := CFHash(ct)
	bucket := fallback_fonts[key]
	for f in bucket do if rec(f).ct == ct || CFEqual(rec(f).ct, ct) do return f
	font := add_font(Font_Rec{ct = CFRetain(ct)})
	append(&bucket, font)
	fallback_fonts[key] = bucket
	return font
}

// One line of left-to-right text; right-to-left parts are reordered by CoreText, so glyphs come in visual order.
// Glyph.pos is relative to the start of the baseline, y down. Free the result with run_destroy and the same allocator.
shape :: proc(font: Font, text: string16, allocator := context.allocator) -> Glyph_Run {
	r := rec(font)
	if r == nil || len(text) == 0 do return {}
	autorelease_pool()
	spacing := r.letter_spacing
	attributed := send(id, class("NSAttributedString"), "alloc")
	attributed = send(id, attributed, "initWithString:attributes:", ns_string16(text), r.attributes)
	defer release(attributed)
	line := CTLineCreateWithAttributedString(attributed)
	defer CFRelease(line)
	runs := CTLineGetGlyphRuns(line)

	total := 0
	for i in 0 ..< ns_count(runs) do total += CTRunGetGlyphCount(ns_at(runs, i))
	out := Glyph_Run{glyphs = make([]Glyph, total, allocator)}
	ids := make([]u16, total, context.temp_allocator)
	positions := make([]NSPoint, total, context.temp_allocator)
	advances := make([]NSSize, total, context.temp_allocator)
	indices := make([]int, total, context.temp_allocator)
	at := 0
	for i in 0 ..< ns_count(runs) {
		run := ns_at(runs, i)
		n := CTRunGetGlyphCount(run)
		if n == 0 do continue
		CTRunGetGlyphs(run, {0, 0}, raw_data(ids))
		CTRunGetPositions(run, {0, 0}, raw_data(positions))
		CTRunGetAdvances(run, {0, 0}, raw_data(advances))
		CTRunGetStringIndices(run, {0, 0}, raw_data(indices))
		run_font := font_of_run(font, run)
		for j in 0 ..< n {
			out.glyphs[at] = {
				id = u32(ids[j]), font = run_font, cluster = indices[j],
				pos = {f32(positions[j].x), f32(-positions[j].y)}, advance = f32(advances[j].w),
			}
			at += 1
		}
	}
	out.width = f32(CTLineGetTypographicBounds(line, nil, nil, nil))
	if spacing != 0 { // after the last glyph of every cluster
		shift: f32
		for &g, i in out.glyphs {
			g.pos.x += shift
			if i + 1 == total || out.glyphs[i + 1].cluster != g.cluster {
				g.advance += spacing
				shift += spacing
			}
		}
		out.width += shift
	}
	return out
}

// ---- Rasterization

@(private)
os_glyph_raster :: proc(font: Font, glyph: u32, scale, subpixel: f32) -> (out: Glyph_Bitmap) {
	r := rec(font)
	if r == nil || glyph >= 0xFFFF do return // 0xFFFF: a character that draws nothing
	id16 := u16(glyph)
	box: NSRect
	CTFontGetBoundingRectsForGlyphs(r.ct, 0, &id16, &box, 1)
	if !(box.w > 0 && box.h > 0) || math.is_inf(box.x) || math.is_inf(box.y) do return
	if r.oblique { // the box may or may not include the font matrix; make it large enough for both
		lo, hi := min(box.y, 0) * OBLIQUE, max(box.y + box.h, 0) * OBLIQUE
		box.x += lo
		box.w += hi - lo
	}
	bold := f64(r.embolden) / 2
	k := f64(scale)
	out.stretch = 1
	for max(box.w, box.h) * k > RASTER_MAX - 8 {
		k /= 2
		out.stretch *= 2
	}
	sub := f64(subpixel) if out.stretch == 1 else 0
	x0 := int(math.floor((box.x - bold) * k + sub)) - 1
	y0 := int(math.floor((box.y - bold) * k)) - 1
	x1 := int(math.ceil((box.x + box.w + bold) * k + sub)) + 1
	y1 := int(math.ceil((box.y + box.h + bold) * k)) + 1
	out.w, out.h = x1 - x0, y1 - y0
	out.left, out.top = x0, -y1

	stride := out.w * (4 if r.color else 1)
	resize(&raster_scratch, stride * out.h)
	slice.zero(raster_scratch[:])
	PREMULTIPLIED_FIRST_LITTLE :: 2 | 2 << 12 // BGRA in memory
	ctx := CGBitmapContextCreate(
		raw_data(raster_scratch), uint(out.w), uint(out.h), 8, uint(stride),
		srgb_space if r.color else gray_space, PREMULTIPLIED_FIRST_LITTLE if r.color else 0,
	)
	if ctx == nil do return {}
	CGContextSetAllowsAntialiasing(ctx, true)
	CGContextSetShouldAntialias(ctx, true)
	CGContextSetShouldSmoothFonts(ctx, false)
	CGContextSetAllowsFontSubpixelPositioning(ctx, true)
	CGContextSetShouldSubpixelPositionFonts(ctx, true)
	CGContextSetAllowsFontSubpixelQuantization(ctx, false)
	CGContextSetShouldSubpixelQuantizeFonts(ctx, false)
	CGContextSetGrayFillColor(ctx, 1, 1)
	CGContextTranslateCTM(ctx, sub - f64(x0), f64(-y0))
	CGContextScaleCTM(ctx, k, k)
	CGContextSetTextMatrix(ctx, {1, 0, 0, 1, 0, 0})
	if r.embolden > 0 {
		CGContextSetGrayStrokeColor(ctx, 1, 1)
		CGContextSetLineWidth(ctx, f64(r.embolden))
		CGContextSetLineJoin(ctx, 1)
		CGContextSetTextDrawingMode(ctx, 2) // fill and stroke
	}
	origin: NSPoint
	CTFontDrawGlyphs(r.ct, &id16, &origin, 1, ctx)
	CGContextRelease(ctx)
	out.pixels = raster_scratch[:]
	if r.color {
		// A glyph that came out in the plain white fill color is an ordinary outline and takes the text color.
		plain := true
		for i := 0; i < len(raster_scratch) && plain; i += 4 {
			a := raster_scratch[i + 3]
			plain = raster_scratch[i] == a && raster_scratch[i + 1] == a && raster_scratch[i + 2] == a
		}
		if plain {
			for i in 0 ..< out.w * out.h do raster_scratch[i] = raster_scratch[i * 4 + 3]
			out.pixels = raster_scratch[:out.w * out.h]
		} else {
			out.color = true
		}
	}
	return
}
