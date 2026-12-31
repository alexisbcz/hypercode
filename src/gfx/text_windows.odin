// DirectWrite: font lookup, metrics, shaping and glyph rasterization.
//
// DirectWrite's text layout object is not used: it wraps lines and has no way to cascade through the families of CSS. This file splits a line
// into runs of one font, script and direction, and lets IDWriteTextAnalyzer shape each of them.
package gfx

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

@(private = "file") OBLIQUE :: 0.2 // tan of about 11 degrees, for families without an italic

@(private = "file")
Font_Rec :: struct {
	face:           ^IDWriteFontFace, // for shaping
	raster:         ^IDWriteFontFace, // the same, or one with synthetic bold, which would change the advances
	size:           f32,
	letter_spacing: f32,
	weight:         int, // asked for, like italic: for the fallback of the system
	italic:         bool,
	oblique:        bool,
	color:          bool, // has color glyphs
	features:       []DWRITE_FONT_FEATURE,
	cascade:        []Font, // the other installed families of the description
	fallbacks:      [dynamic]Font, // that the system chose for characters that all of these lack
	fallback_of:    map[rune]Font,
	metrics:        Font_Metrics,
}

@(private = "file")
Registered :: struct { family: string, face: ^IDWriteFontFace, weight: int, italic, normal_width: bool }

@(private = "file")
Named_Face :: struct { family, font: u32 } // indices into the collection

@(private = "file")
text: struct {
	factory:      ^IDWriteFactory5,
	collection:   ^IDWriteFontCollection,
	fallback:     ^IDWriteFontFallback,
	analyzer:     ^IDWriteTextAnalyzer,
	memory:       ^IDWriteInMemoryFontFileLoader,
	locale:       [85]u16, // LOCALE_NAME_MAX_LENGTH
	latin:        DWRITE_SCRIPT_ANALYSIS,
	fonts:        [dynamic]Font_Rec, // Font 1 is index 0
	keys:         map[string]Font,
	registered:   [dynamic]Registered,
	named:        map[string]Named_Face, // full and PostScript names in lower case; filled when a family is not found
	named_loaded: bool,
	scratch, scratch2: [dynamic]u8,
}

@(private)
text_init :: proc() -> bool {
	context.allocator = app.ctx.allocator
	factory: rawptr
	if hr := DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, &IID_IDWriteFactory5, &factory); !ok_hr(hr) {
		fmt.eprintfln("gfx: DirectWrite 5 (Windows 10 1709) is missing: %x", u32(hr))
		return false
	}
	text.factory = (^IDWriteFactory5)(factory)
	f := text.factory
	if !ok_hr(f->GetSystemFontCollection(&text.collection, false)) || !ok_hr(f->GetSystemFontFallback(&text.fallback)) || !ok_hr(f->CreateTextAnalyzer(&text.analyzer)) {
		fmt.eprintln("gfx: DirectWrite does not start")
		return false
	}
	// Without it only font_register_data fails
	if ok_hr(f->CreateInMemoryFontFileLoader(&text.memory)) && !ok_hr(f->RegisterFontFileLoader(text.memory)) {
		com_release(text.memory)
		text.memory = nil
	}
	if GetUserDefaultLocaleName(&text.locale[0], len(text.locale)) == 0 do copy(text.locale[:], []u16{'e', 'n', '-', 'u', 's', 0})
	sample := [1]u16{'a'}
	scripts: [1]DWRITE_SCRIPT_ANALYSIS
	levels: [1]u8
	if analyze(sample[:], scripts[:], levels[:]) do text.latin = scripts[0]
	return true
}

@(private = "file")
rec :: proc(font: Font) -> ^Font_Rec {
	if font == 0 || int(font) > len(text.fonts) do return nil
	return &text.fonts[font - 1]
}

// The font's size in points.
@(private)
font_em :: proc(font: Font) -> f32 {
	r := rec(font)
	return r.size if r != nil else 0
}

// ---- Lookup

// In English if there is an English name, else the first one. Empty if `strings_` is nil.
@(private = "file")
localized :: proc(names: ^IDWriteLocalizedStrings, allocator := context.temp_allocator) -> string {
	if names == nil || names->GetCount() == 0 do return ""
	index: u32
	exists: BOOL
	if !ok_hr(names->FindLocaleName("en-us", &index, &exists)) || !exists do index = 0
	length: u32
	if !ok_hr(names->GetStringLength(index, &length)) do return ""
	buffer := make([]u16, int(length) + 1, context.temp_allocator)
	if !ok_hr(names->GetString(index, raw_data(buffer), length + 1)) do return ""
	return utf8_of(buffer[:length], allocator)
}

// What a family lookup found. `face` is owned.
@(private = "file")
Match :: struct { face: ^IDWriteFontFace, weight: int, italic: bool }

@(private = "file")
best_in_family :: proc(index: u32, weight: int, italic: bool) -> (m: Match, ok: bool) {
	family: ^IDWriteFontFamily
	if !ok_hr(text.collection->GetFontFamily(index, &family)) do return
	defer com_release(family)
	best := max(int)
	chosen: ^IDWriteFont
	defer com_release(chosen)
	for i in 0 ..< family->GetFontCount() {
		font: ^IDWriteFont
		if !ok_hr(family->GetFont(i, &font)) do continue
		w, is_italic := int(font->GetWeight()), font->GetStyle() != DWRITE_FONT_STYLE_NORMAL
		score := font_match_score(w, is_italic, font->GetStretch() == DWRITE_FONT_STRETCH_NORMAL, weight, italic)
		// Bold and slanted versions that DirectWrite would only simulate are made here, with the right advances
		if font->GetSimulations() != 0 || score >= best {
			com_release(font)
			continue
		}
		com_release(chosen)
		chosen, best = font, score
		m.weight, m.italic = w, is_italic
	}
	if chosen == nil do return
	ok = ok_hr(chosen->CreateFontFace(&m.face)) // before `m` is read
	return
}

@(private = "file")
load_names :: proc() {
	if text.named_loaded do return
	text.named_loaded = true
	context.allocator = app.ctx.allocator
	for i in 0 ..< text.collection->GetFontFamilyCount() {
		family: ^IDWriteFontFamily
		if !ok_hr(text.collection->GetFontFamily(i, &family)) do continue
		defer com_release(family)
		for j in 0 ..< family->GetFontCount() {
			font: ^IDWriteFont
			if !ok_hr(family->GetFont(j, &font)) do continue
			defer com_release(font)
			if font->GetSimulations() != 0 do continue
			for id in ([2]i32{DWRITE_INFORMATIONAL_STRING_FULL_NAME, DWRITE_INFORMATIONAL_STRING_POSTSCRIPT_NAME}) {
				names: ^IDWriteLocalizedStrings
				exists: BOOL
				if !ok_hr(font->GetInformationalStrings(id, &names, &exists)) || !exists do continue
				defer com_release(names)
				key := strings.to_lower(localized(names), context.temp_allocator)
				if key != "" && key not_in text.named do text.named[strings.clone(key)] = {i, j}
			}
		}
	}
}

@(private = "file")
family_index :: proc(family: string) -> (u32, bool) {
	index: u32
	exists: BOOL
	if !ok_hr(text.collection->FindFamilyName(wide(family), &index, &exists)) do return 0, false
	return index, bool(exists)
}

// Family (or PostScript or full font name) to the best face.
@(private = "file")
find_family :: proc(name: string, weight: int, italic: bool) -> (m: Match, ok: bool) {
	family := name
	switch strings.to_lower(name, context.temp_allocator) {
	case "": return
	case "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif", "system": family = "Segoe UI"
	case "ui-monospace":
		family = "Consolas"
		if _, has := family_index("Cascadia Mono"); has do family = "Cascadia Mono"
	case "monospace": family = "Consolas"
	case "sans-serif": family = "Arial"
	case "serif", "ui-serif": family = "Times New Roman"
	case "cursive": family = "Comic Sans MS"
	case "fantasy": family = "Impact"
	case "emoji": family = "Segoe UI Emoji"
	case "math": family = "Cambria Math"
	}
	best := max(int)
	for r in text.registered {
		if !strings.equal_fold(r.family, family) do continue
		score := font_match_score(r.weight, r.italic, r.normal_width, weight, italic)
		if score < best do best, m = score, Match{r.face, r.weight, r.italic}
	}
	if m.face != nil {
		m.face.AddRef(m.face)
		return m, true
	}
	if index, found := family_index(family); found do return best_in_family(index, weight, italic)
	// Names like "Consolas-Bold" or "Consolas Bold" select one face.
	load_names()
	named := text.named[strings.to_lower(family, context.temp_allocator)] or_return
	list: ^IDWriteFontFamily
	if !ok_hr(text.collection->GetFontFamily(named.family, &list)) do return
	defer com_release(list)
	font: ^IDWriteFont
	if !ok_hr(list->GetFont(named.font, &font)) do return
	defer com_release(font)
	m.weight, m.italic = int(font->GetWeight()), font->GetStyle() != DWRITE_FONT_STYLE_NORMAL
	ok = ok_hr(font->CreateFontFace(&m.face)) // before `m` is read
	return
}

// Another interface of an object of DirectWrite; nil if this version of Windows does not have it. Owned.
@(private = "file")
query :: proc($T: typeid, face: ^IDWriteFontFace, id: ^GUID) -> ^T {
	out: rawptr
	return (^T)(out) if ok_hr(face.QueryInterface(face, id, &out)) else nil
}

@(private = "file")
tag_of :: proc(tag: string) -> u32 { return u32(tag[0]) | u32(tag[1]) << 8 | u32(tag[2]) << 16 | u32(tag[3]) << 24 }

// The same face with other values of its axes. Keeps the ones of the named instance that was matched.
@(private = "file")
apply_variations :: proc(m: ^Match, weight: int, settings: []Font_Setting) {
	face := query(IDWriteFontFace5, m.face, &IID_IDWriteFontFace5)
	if face == nil do return
	defer com_release(face)
	if !face->HasVariations() do return
	resource: ^IDWriteFontResource
	if !ok_hr(face->GetFontResource(&resource)) do return
	defer com_release(resource)
	ranges := make([]DWRITE_FONT_AXIS_RANGE, resource->GetFontAxisCount(), context.temp_allocator)
	values := make([]DWRITE_FONT_AXIS_VALUE, face->GetFontAxisValueCount(), context.temp_allocator)
	if len(ranges) == 0 || len(values) == 0 do return
	if !ok_hr(resource->GetFontAxisRanges(raw_data(ranges), u32(len(ranges)))) || !ok_hr(face->GetFontAxisValues(raw_data(values), u32(len(values)))) do return
	changed := false
	new_weight := m.weight
	for &v in values {
		for r in ranges {
			if r.tag != v.tag || r.lo >= r.hi do continue
			value := v.value
			if v.tag == tag_of("wght") && m.weight != weight {
				value = clamp(f32(weight), r.lo, r.hi)
				new_weight = int(value)
			}
			for s in settings do if tag_of(s.tag) == v.tag do value = clamp(f32(s.value), r.lo, r.hi)
			if value != v.value do v.value, changed = value, true
		}
	}
	if !changed do return
	varied: ^IDWriteFontFace5
	if !ok_hr(resource->CreateFontFace(0, raw_data(values), u32(len(values)), &varied)) do return
	com_release(m.face)
	m.face = varied
	m.weight = new_weight
}

// Owned; nil if it cannot be made.
@(private = "file")
simulate_bold :: proc(face: ^IDWriteFontFace) -> ^IDWriteFontFace {
	if varied := query(IDWriteFontFace5, face, &IID_IDWriteFontFace5); varied != nil {
		defer com_release(varied)
		if varied->HasVariations() {
			resource: ^IDWriteFontResource
			if !ok_hr(varied->GetFontResource(&resource)) do return nil
			defer com_release(resource)
			values := make([]DWRITE_FONT_AXIS_VALUE, varied->GetFontAxisValueCount(), context.temp_allocator)
			if !ok_hr(varied->GetFontAxisValues(raw_data(values), u32(len(values)))) do return nil
			bold: ^IDWriteFontFace5
			return bold if ok_hr(resource->CreateFontFace(DWRITE_FONT_SIMULATIONS_BOLD, raw_data(values), u32(len(values)), &bold)) else nil
		}
	}
	count: u32
	if !ok_hr(face->GetFiles(&count, nil)) || count == 0 do return nil
	files := make([]^IDWriteFontFile, count, context.temp_allocator)
	if !ok_hr(face->GetFiles(&count, raw_data(files))) do return nil
	defer for f in files do com_release(f)
	bold: ^IDWriteFontFace
	hr := text.factory->CreateFontFace(face->GetType(), count, raw_data(files), face->GetIndex(), DWRITE_FONT_SIMULATIONS_BOLD, &bold)
	return bold if ok_hr(hr) else nil
}

// Takes over `r.face`.
@(private = "file")
add_font :: proc(r: Font_Rec) -> Font {
	context.allocator = app.ctx.allocator
	out := r
	if out.raster == nil do out.raster = out.face
	if other := query(IDWriteFontFace3, out.face, &IID_IDWriteFontFace3); other != nil {
		out.color = bool(other->IsColorFont())
		com_release(other)
	}
	m: DWRITE_FONT_METRICS
	out.face->GetMetrics(&m)
	k := out.size / f32(max(m.designUnitsPerEm, 1))
	out.metrics = {
		ascent = f32(m.ascent) * k, descent = f32(m.descent) * k, leading = f32(m.lineGap) * k,
		x_height = f32(m.xHeight) * k, cap_height = f32(m.capHeight) * k,
		underline_position = -f32(m.underlinePosition) * k, underline_thickness = f32(m.underlineThickness) * k,
	}
	append(&text.fonts, out)
	return Font(len(text.fonts))
}

// Interned: equal descriptions give the same Font. Fonts live as long as the process. Call after app_init. Never returns 0:
// if no family is installed, the result is the system font. In the metrics, underline_position is positive downwards.
font_get :: proc(desc: Font_Desc) -> Font {
	context.allocator = app.ctx.allocator
	key := font_desc_key(desc, context.temp_allocator)
	if font, ok := text.keys[key]; ok do return font

	weight := clamp(desc.weight, 1, 999) if desc.weight > 0 else 400
	italic := desc.style == .Italic
	size := max(desc.size, 0.01)
	variations := parse_font_settings(desc.variations, context.temp_allocator)

	make_font :: proc(match: Match, base: Font_Rec, variations: []Font_Setting) -> Font {
		m, r := match, base
		apply_variations(&m, r.weight, variations)
		r.face = m.face
		r.oblique = r.italic && !m.italic
		if r.weight >= 600 && m.weight < 600 do r.raster = simulate_bold(m.face)
		return add_font(r)
	}
	r := Font_Rec{size = size, weight = weight, italic = italic}
	font: Font
	cascade := make([dynamic]Font)
	for family in desc.families {
		m := find_family(family, weight, italic) or_continue
		if font == 0 do font = make_font(m, r, variations)
		else do append(&cascade, make_font(m, r, variations))
	}
	for family in ([?]string{"system-ui", "sans-serif", "monospace"}) {
		if font != 0 do break
		if m, ok := find_family(family, weight, italic); ok do font = make_font(m, r, variations)
	}
	if font == 0 && text.collection->GetFontFamilyCount() > 0 {
		if m, ok := best_in_family(0, weight, italic); ok do font = make_font(m, r, variations)
	}
	assert(font != 0, "gfx: this Windows has no fonts")

	settings := parse_font_settings(desc.features, context.temp_allocator)
	features := make([dynamic]DWRITE_FONT_FEATURE)
	if desc.letter_spacing != 0 { // CSS: letter-spacing turns optional ligatures off
		for tag in ([2]string{"liga", "clig"}) {
			explicit := false
			for f in settings do if f.tag == tag do explicit = true
			if !explicit do append(&features, DWRITE_FONT_FEATURE{tag_of(tag), 0})
		}
	}
	for f in settings do append(&features, DWRITE_FONT_FEATURE{tag_of(f.tag), u32(max(f.value, 0))})
	made := rec(font)
	made.letter_spacing = desc.letter_spacing
	made.features = features[:]
	made.cascade = cascade[:]
	text.keys[strings.clone(key)] = font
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
	if text.memory == nil || len(data) == 0 || len(data) > int(max(u32)) do return false
	file: ^IDWriteFontFile
	// Without an owner the loader makes a copy
	if !ok_hr(text.memory->CreateInMemoryFontFileReference(text.factory, raw_data(data), u32(len(data)), nil, &file)) do return false
	defer com_release(file)
	supported: BOOL
	file_type, face_type: i32
	count: u32
	if !ok_hr(file->Analyze(&supported, &file_type, &face_type, &count)) || !supported do return false
	added := false
	for i in 0 ..< count {
		face: ^IDWriteFontFace
		if !ok_hr(text.factory->CreateFontFace(face_type, 1, &file, i, 0, &face)) do continue
		info := query(IDWriteFontFace3, face, &IID_IDWriteFontFace3)
		if info == nil {
			com_release(face)
			continue
		}
		defer com_release(info)
		r := Registered{face = face, weight = int(info->GetWeight()), italic = info->GetStyle() != DWRITE_FONT_STYLE_NORMAL, normal_width = info->GetStretch() == DWRITE_FONT_STRETCH_NORMAL}
		names: ^IDWriteLocalizedStrings
		if ok_hr(info->GetFamilyNames(&names)) {
			r.family = localized(names, context.allocator)
			com_release(names)
		}
		append(&text.registered, r) // keeps the face as long as the process
		if family != "" {
			r.family = strings.clone(family)
			append(&text.registered, r)
		}
		added = true
	}
	return added
}

font_exists :: proc(family: string) -> bool {
	m, ok := find_family(family, 400, false)
	if ok do com_release(m.face)
	return ok
}

// Installed and registered family names, sorted. The caller owns the slice and the strings.
font_families :: proc(allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	for i in 0 ..< text.collection->GetFontFamilyCount() {
		family: ^IDWriteFontFamily
		if !ok_hr(text.collection->GetFontFamily(i, &family)) do continue
		defer com_release(family)
		names: ^IDWriteLocalizedStrings
		if !ok_hr(family->GetFamilyNames(&names)) do continue
		defer com_release(names)
		if name := localized(names); name != "" do append(&out, strings.clone(name, allocator))
	}
	next: for r in text.registered {
		if r.family == "" do continue
		for name in out do if name == r.family do continue next
		append(&out, strings.clone(r.family, allocator))
	}
	slice.sort(out[:])
	return out[:]
}

// ---- Analysis: a text that DirectWrite reads and an object that takes the results, both on the stack

@(private = "file")
Analysis :: struct {
	source:  IDWriteTextAnalysisSource,
	sink:    IDWriteTextAnalysisSink,
	text:    []u16,
	scripts: []DWRITE_SCRIPT_ANALYSIS, // one per unit, like the levels
	levels:  []u8,
}

@(private = "file")
from_source :: #force_inline proc "contextless" (this: ^IDWriteTextAnalysisSource) -> ^Analysis { return container_of(this, Analysis, "source") }
@(private = "file")
from_sink :: #force_inline proc "contextless" (this: ^IDWriteTextAnalysisSink) -> ^Analysis { return container_of(this, Analysis, "sink") }

@(private = "file")
stack_add_ref :: proc "system" (this: ^IUnknown) -> u32 { return 2 }
@(private = "file")
stack_release :: proc "system" (this: ^IUnknown) -> u32 { return 1 }

@(private = "file")
source_table := IDWriteTextAnalysisSource_Vtbl{
	QueryInterface = proc "system" (this: ^IUnknown, id: ^GUID, out: ^rawptr) -> HRESULT {
		if out == nil do return E_INVALIDARG
		out^ = this if id^ == IID_IDWriteTextAnalysisSource || id^ == IID_IUnknown else nil
		return S_OK if out^ != nil else E_NOINTERFACE
	},
	AddRef = stack_add_ref,
	Release = stack_release,
	GetTextAtPosition = proc "system" (this: ^IDWriteTextAnalysisSource, position: u32, out: ^[^]u16, length: ^u32) -> HRESULT {
		t := from_source(this).text
		out^, length^ = nil, 0
		if int(position) < len(t) do out^, length^ = &t[position], u32(len(t)) - position
		return S_OK
	},
	GetTextBeforePosition = proc "system" (this: ^IDWriteTextAnalysisSource, position: u32, out: ^[^]u16, length: ^u32) -> HRESULT {
		t := from_source(this).text
		out^, length^ = nil, 0
		if position > 0 && int(position) <= len(t) do out^, length^ = &t[0], position
		return S_OK
	},
	GetParagraphReadingDirection = proc "system" (this: ^IDWriteTextAnalysisSource) -> i32 { return 0 }, // left to right
	GetLocaleName = proc "system" (this: ^IDWriteTextAnalysisSource, position: u32, length: ^u32, name: ^cstring16) -> HRESULT {
		length^ = u32(len(from_source(this).text)) - position
		name^ = cstring16(&text.locale[0])
		return S_OK
	},
	GetNumberSubstitution = proc "system" (this: ^IDWriteTextAnalysisSource, position: u32, length: ^u32, substitution: ^^IUnknown) -> HRESULT {
		length^ = u32(len(from_source(this).text)) - position
		substitution^ = nil
		return S_OK
	},
}

@(private = "file")
sink_table := IDWriteTextAnalysisSink_Vtbl{
	QueryInterface = proc "system" (this: ^IUnknown, id: ^GUID, out: ^rawptr) -> HRESULT {
		if out == nil do return E_INVALIDARG
		out^ = this if id^ == IID_IDWriteTextAnalysisSink || id^ == IID_IUnknown else nil
		return S_OK if out^ != nil else E_NOINTERFACE
	},
	AddRef = stack_add_ref,
	Release = stack_release,
	SetScriptAnalysis = proc "system" (this: ^IDWriteTextAnalysisSink, position, length: u32, analysis: ^DWRITE_SCRIPT_ANALYSIS) -> HRESULT {
		a := from_sink(this)
		for i in int(position) ..< min(int(position) + int(length), len(a.scripts)) do a.scripts[i] = analysis^
		return S_OK
	},
	SetLineBreakpoints = proc "system" (this: ^IDWriteTextAnalysisSink, position, length: u32, breakpoints: [^]u8) -> HRESULT { return S_OK },
	SetBidiLevel = proc "system" (this: ^IDWriteTextAnalysisSink, position, length: u32, explicit_level, resolved_level: u8) -> HRESULT {
		a := from_sink(this)
		for i in int(position) ..< min(int(position) + int(length), len(a.levels)) do a.levels[i] = resolved_level
		return S_OK
	},
	SetNumberSubstitution = proc "system" (this: ^IDWriteTextAnalysisSink, position, length: u32, substitution: ^IUnknown) -> HRESULT { return S_OK },
}

@(private = "file")
analyze :: proc(units: []u16, scripts: []DWRITE_SCRIPT_ANALYSIS, levels: []u8) -> bool {
	a := Analysis{text = units, scripts = scripts, levels = levels}
	a.source.vtable = &source_table
	a.sink.vtable = &sink_table
	length := u32(len(units))
	return ok_hr(text.analyzer->AnalyzeScript(&a.source, 0, length, &a.sink)) && ok_hr(text.analyzer->AnalyzeBidi(&a.source, 0, length, &a.sink))
}

// ---- Fonts for characters

@(private = "file")
has_glyph :: proc(font: Font, r: rune) -> bool {
	point := u32(r)
	glyph: u16
	return ok_hr(rec(font).face->GetGlyphIndices(&point, 1, &glyph)) && glyph != 0
}

@(private = "file")
is_regional :: proc(r: rune) -> bool { return r >= 0x1F1E6 && r <= 0x1F1FF }

// Characters that never start a cluster.
@(private = "file")
is_extender :: proc(r: rune) -> bool {
	switch r {
	case 0 ..< 0x300: return false
	case 0x200C, 0x200D, 0xFE00 ..= 0xFE0F, 0xE0100 ..= 0xE01EF, 0xE0020 ..= 0xE007F, 0x1F3FB ..= 0x1F3FF, 0x20D0 ..= 0x20FF: return true
	}
	return unicode.is_nonspacing_mark(r) || unicode.is_spacing_mark(r) || unicode.is_enclosing_mark(r)
}

@(private = "file")
decode16 :: proc(units: []u16, at: int) -> (r: rune, size: int) {
	u := units[at]
	if u >= 0xD800 && u < 0xDC00 && at + 1 < len(units) && units[at + 1] >= 0xDC00 && units[at + 1] < 0xE000 {
		return rune(0x10000 + (u32(u) - 0xD800) << 10 + u32(units[at + 1]) - 0xDC00), 2
	}
	return rune(u) if u < 0xD800 || u >= 0xE000 else utf8.RUNE_ERROR, 1
}

// End of the cluster at `at`, its first character, and whether it asks for a picture (emoji presentation).
@(private = "file")
next_cluster :: proc(units: []u16, at: int) -> (end: int, first: rune, emoji: bool) {
	size: int
	first, size = decode16(units, at)
	end = at + size
	if is_regional(first) && end < len(units) {
		if r, n := decode16(units, end); is_regional(r) do return end + n, first, true
	}
	for end < len(units) {
		r, n := decode16(units, end)
		if !is_extender(r) do break
		end += n
		if r == 0xFE0F || (r >= 0x1F3FB && r <= 0x1F3FF) do emoji = true
		if r == 0x200D && end < len(units) && first >= 0x2190 {
			// Joined pictures: the next one belongs to it
			if joined, joined_size := decode16(units, end); joined >= 0x2190 do end, emoji = end + joined_size, true
		}
	}
	return
}

// The font of the system for a cluster that the families of `base` cannot show.
@(private = "file")
system_font :: proc(base: Font, units: []u16, first: rune, emoji: bool) -> Font {
	context.allocator = app.ctx.allocator
	key := first | (1 << 30 if emoji else 0)
	if font, ok := rec(base).fallback_of[key]; ok do return font
	b := rec(base)^
	chosen := base
	r := Font_Rec{size = b.size, weight = b.weight, italic = b.italic}
	if emoji {
		if m, ok := find_family("emoji", b.weight, false); ok do r.face = m.face
	}
	if r.face != nil {
		point := u32(first)
		glyph: u16
		if !ok_hr(r.face->GetGlyphIndices(&point, 1, &glyph)) || glyph == 0 {
			com_release(r.face)
			r.face = nil
		}
	}
	if r.face == nil {
		a := Analysis{text = units}
		a.source.vtable = &source_table
		mapped: u32
		found: ^IDWriteFont
		scale: f32 = 1
		style: i32 = 2 if b.italic else 0
		hr := text.fallback->MapCharacters(&a.source, 0, u32(len(units)), text.collection, nil, i32(b.weight), style, DWRITE_FONT_STRETCH_NORMAL, &mapped, &found, &scale)
		if ok_hr(hr) && found != nil {
			if ok_hr(found->CreateFontFace(&r.face)) {
				r.size *= scale
				r.oblique = b.italic && found->GetStyle() == DWRITE_FONT_STYLE_NORMAL
			}
			com_release(found)
		}
	}
	if r.face != nil {
		chosen = 0
		for font in b.fallbacks do if same_face(rec(font).face, r.face) && rec(font).size == r.size do chosen = font
		if chosen != 0 {
			com_release(r.face)
		} else {
			chosen = add_font(r)
			append(&rec(base).fallbacks, chosen)
		}
	}
	rec(base).fallback_of[key] = chosen
	return chosen
}

@(private = "file")
same_face :: proc(a, b: ^IDWriteFontFace) -> bool {
	if a == b do return true
	face := query(IDWriteFontFace5, a, &IID_IDWriteFontFace5)
	if face == nil do return false
	defer com_release(face)
	return bool(face->Equals(b))
}

@(private = "file")
font_for_cluster :: proc(base: Font, units: []u16, first: rune, emoji: bool) -> Font {
	if first < 0x20 || first == 0x200B || first == 0x2060 || first == 0xFEFF do return base // nothing to see
	b := rec(base)^
	if (!emoji || b.color) && has_glyph(base, first) do return base
	for font in b.cascade do if (!emoji || rec(font).color) && has_glyph(font, first) do return font
	font := system_font(base, units, first, emoji)
	if emoji && !rec(font).color && has_glyph(base, first) do return base
	return font
}

// ---- Shaping

@(private = "file")
Shaper :: struct { glyphs: [dynamic]Glyph, pen: f32 }

// Appends the glyphs of one run in visual order.
@(private = "file")
shape_run :: proc(s: ^Shaper, base, font: Font, units: []u16, start, end: int, analysis: DWRITE_SCRIPT_ANALYSIS, rtl: bool) {
	r, features := rec(font)^, rec(base).features
	count := end - start
	script := analysis
	part := raw_data(units[start:])
	clusters := make([]u16, count, context.temp_allocator)
	text_properties := make([]DWRITE_SHAPING_TEXT_PROPERTIES, count, context.temp_allocator)
	list := DWRITE_TYPOGRAPHIC_FEATURES{raw_data(features), u32(len(features))}
	lists := [1]^DWRITE_TYPOGRAPHIC_FEATURES{&list}
	length := u32(count)
	ranges := u32(1 if len(features) > 0 else 0)
	list_pointer: [^]^DWRITE_TYPOGRAPHIC_FEATURES = &lists[0] if ranges > 0 else nil
	length_pointer: [^]u32 = &length if ranges > 0 else nil

	ids: []u16
	glyph_properties: []DWRITE_SHAPING_GLYPH_PROPERTIES
	n: u32
	hr := E_FAIL
	for capacity := count * 3 / 2 + 16; capacity <= count * 32 + 256; capacity *= 2 {
		ids = make([]u16, capacity, context.temp_allocator)
		glyph_properties = make([]DWRITE_SHAPING_GLYPH_PROPERTIES, capacity, context.temp_allocator)
		hr = text.analyzer->GetGlyphs(
			part, u32(count), r.face, false, BOOL(rtl), &script, cstring16(&text.locale[0]), nil, list_pointer, length_pointer, ranges, u32(capacity),
			raw_data(clusters), raw_data(text_properties), raw_data(ids), raw_data(glyph_properties), &n,
		)
		if hr != E_NOT_SUFFICIENT_BUFFER do break
	}
	if !ok_hr(hr) || n == 0 do return
	advances := make([]f32, n, context.temp_allocator)
	offsets := make([]DWRITE_GLYPH_OFFSET, n, context.temp_allocator)
	hr = text.analyzer->GetGlyphPlacements(
		part, raw_data(clusters), raw_data(text_properties), u32(count), raw_data(ids), raw_data(glyph_properties), n, r.face, r.size, false, BOOL(rtl),
		&script, cstring16(&text.locale[0]), list_pointer, length_pointer, ranges, raw_data(advances), raw_data(offsets),
	)
	if !ok_hr(hr) do return

	// `clusters` leads from characters to glyphs; here the way back is needed
	sources := make([]int, n, context.temp_allocator)
	for i := 0; i < count; {
		next := i + 1
		for next < count && clusters[next] == clusters[i] do next += 1
		stop := int(clusters[next]) if next < count else int(n)
		for g in int(clusters[i]) ..< min(stop, int(n)) do sources[g] = start + i
		i = next
	}
	for i in 0 ..< int(n) {
		g := int(n) - 1 - i if rtl else i
		shift := -offsets[g].advance if rtl else offsets[g].advance
		append(&s.glyphs, Glyph{id = u32(ids[g]), font = font, cluster = sources[g], pos = {s.pen + shift, -offsets[g].ascender}, advance = advances[g]})
		s.pen += advances[g]
	}
}

@(private = "file")
Run :: struct { start, end: int, font: Font, level: u8 }

// One line of left-to-right text; right-to-left parts are reordered, so glyphs come in visual order.
// Glyph.pos is relative to the start of the baseline, y down. Free the result with run_destroy and the same allocator.
shape :: proc(font: Font, text_: string16, allocator := context.allocator) -> Glyph_Run {
	base := rec(font)
	if base == nil || len(text_) == 0 do return {}
	spacing := base.letter_spacing
	units := transmute([]u16)text_
	s := Shaper{glyphs = make([dynamic]Glyph, 0, len(units) + 8, allocator)}

	plain := true
	for u in units do if u < 0x20 || u > 0x7E {
		plain = false
		break
	}
	LONGEST :: 60_000 // DirectWrite counts the glyphs of a run in 16 bits
	if plain && len(units) <= LONGEST / 2 {
		shape_run(&s, font, font, units, 0, len(units), text.latin, false)
	} else {
		scripts := make([]DWRITE_SCRIPT_ANALYSIS, len(units), context.temp_allocator)
		levels := make([]u8, len(units), context.temp_allocator)
		if !analyze(units, scripts, levels) {
			slice.fill(scripts, text.latin)
			slice.zero(levels)
		}
		runs := make([dynamic]Run, context.temp_allocator)
		for at := 0; at < len(units); {
			end, first, emoji := next_cluster(units, at)
			run_font := font_for_cluster(font, units[at:end], first, emoji)
			if len(runs) > 0 {
				last := &runs[len(runs) - 1]
				if last.font == run_font && last.level == levels[at] && scripts[last.start] == scripts[at] && end - last.start <= LONGEST / 2 {
					last.end = end
					at = end
					continue
				}
			}
			append(&runs, Run{at, end, run_font, levels[at]})
			at = end
		}
		// Rule L2: from the highest level down to the lowest odd one, turn around every sequence at that level or above
		highest: u8
		for r in runs do highest = max(highest, r.level)
		for level := highest; level >= 1; level -= 1 {
			for i := 0; i < len(runs); {
				if runs[i].level < level {
					i += 1
					continue
				}
				j := i
				for j < len(runs) && runs[j].level >= level do j += 1
				slice.reverse(runs[i:j])
				i = j
			}
		}
		for r in runs do shape_run(&s, font, r.font, units, r.start, r.end, scripts[r.start], r.level % 2 == 1)
	}

	out := Glyph_Run{glyphs = s.glyphs[:], width = s.pen}
	if spacing != 0 { // after the last glyph of every cluster
		shift: f32
		for &g, i in out.glyphs {
			g.pos.x += shift
			if i + 1 == len(out.glyphs) || out.glyphs[i + 1].cluster != g.cluster {
				g.advance += spacing
				shift += spacing
			}
		}
		out.width += shift
	}
	return out
}

// ---- Rasterization

// `x`, `y`: position of the pen in pixels. Owned; nil if it fails.
@(private = "file")
glyph_analysis :: proc(run: ^DWRITE_GLYPH_RUN, oblique: bool, x, y: f32) -> (analysis: ^IDWriteGlyphRunAnalysis, box: RECT) {
	slant := DWRITE_MATRIX{1, 0, -OBLIQUE, 1, 0, 0}
	hr := text.factory->CreateGlyphRunAnalysis_2(
		run, &slant if oblique else nil, DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC, DWRITE_MEASURING_MODE_NATURAL, DWRITE_GRID_FIT_MODE_DISABLED,
		DWRITE_TEXT_ANTIALIAS_MODE_GRAYSCALE, x, y, &analysis,
	)
	if !ok_hr(hr) do return nil, {}
	if !ok_hr(analysis->GetAlphaTextureBounds(DWRITE_TEXTURE_ALIASED_1x1, &box)) {
		com_release(analysis)
		return nil, {}
	}
	return
}

// Copies the coverage of an analysis into scratch2, box.width * box.height bytes.
@(private = "file")
glyph_coverage :: proc(analysis: ^IDWriteGlyphRunAnalysis, area: RECT) -> bool {
	box := area
	resize(&text.scratch2, int(box.right - box.left) * int(box.bottom - box.top))
	return ok_hr(analysis->CreateAlphaTexture(DWRITE_TEXTURE_ALIASED_1x1, &box, raw_data(text.scratch2), u32(len(text.scratch2))))
}

@(private = "file")
is_empty :: proc(r: RECT) -> bool { return r.right <= r.left || r.bottom <= r.top }

@(private)
os_glyph_raster :: proc(font: Font, glyph: u32, scale, subpixel: f32) -> (out: Glyph_Bitmap) {
	context.allocator = app.ctx.allocator
	r := rec(font)
	if r == nil || glyph >= 0xFFFF do return
	id16 := u16(glyph)
	advance: f32
	offset: DWRITE_GLYPH_OFFSET
	run := DWRITE_GLYPH_RUN{face = r.raster, em_size = r.size * scale, count = 1, glyphs = &id16, advances = &advance, offsets = &offset}
	if r.color {
		if picture := raster_picture(r, id16, scale); picture.w > 0 do return picture
	}

	// Larger glyphs are rasterized smaller and stretched
	out.stretch = 1
	analysis: ^IDWriteGlyphRunAnalysis
	box: RECT
	for {
		analysis, box = glyph_analysis(&run, r.oblique, subpixel if out.stretch == 1 else 0, 0)
		if analysis == nil do return {}
		if max(box.right - box.left, box.bottom - box.top) <= RASTER_MAX - 8 do break
		com_release(analysis)
		run.em_size /= 2
		out.stretch *= 2
	}
	defer com_release(analysis)

	if r.color {
		layers: ^IDWriteColorGlyphRunEnumerator
		slant := DWRITE_MATRIX{1, 0, -OBLIQUE, 1, 0, 0}
		hr := text.factory->TranslateColorGlyphRun(subpixel if out.stretch == 1 else 0, 0, &run, nil, DWRITE_MEASURING_MODE_NATURAL, &slant if r.oblique else nil, 0, &layers)
		if ok_hr(hr) && layers != nil {
			defer com_release(layers)
			if colored := raster_layers(r, layers, out.stretch); colored.w > 0 do return colored
		}
	}

	if is_empty(box) || !glyph_coverage(analysis, box) do return {}
	w, h := int(box.right - box.left), int(box.bottom - box.top)
	out.w, out.h, out.left, out.top = w + 2, h + 2, int(box.left) - 1, int(box.top) - 1
	resize(&text.scratch, out.w * out.h)
	slice.zero(text.scratch[:])
	for y in 0 ..< h do copy(text.scratch[(y + 1) * out.w + 1:][:w], text.scratch2[y * w:][:w])
	out.pixels = text.scratch[:]
	return
}

// Paints the layers of a COLR glyph over each other, the first at the bottom.
@(private = "file")
raster_layers :: proc(r: ^Font_Rec, layers: ^IDWriteColorGlyphRunEnumerator, stretch: f32) -> (out: Glyph_Bitmap) {
	Layer_Analysis :: struct { analysis: ^IDWriteGlyphRunAnalysis, box: RECT, color: [4]f32 }
	list := make([dynamic]Layer_Analysis, context.temp_allocator)
	defer for l in list do com_release(l.analysis)
	all := RECT{max(i32), max(i32), min(i32), min(i32)}
	plain := true
	for {
		more: BOOL
		if !ok_hr(layers->MoveNext(&more)) do return {}
		if !more do break
		layer: ^DWRITE_COLOR_GLYPH_RUN
		if !ok_hr(layers->GetCurrentRun(&layer)) || layer == nil do return {}
		analysis, box := glyph_analysis(&layer.run, r.oblique, layer.x, layer.y)
		if analysis == nil do continue
		if is_empty(box) {
			com_release(analysis)
			continue
		}
		color := layer.color
		if layer.palette == 0xFFFF do color = 1
		else do plain = false
		append(&list, Layer_Analysis{analysis, box, color})
		all = {min(all.left, box.left), min(all.top, box.top), max(all.right, box.right), max(all.bottom, box.bottom)}
	}
	// Only the color of the text: an ordinary glyph
	if len(list) == 0 || plain || is_empty(all) do return {}
	w, h := int(all.right - all.left) + 2, int(all.bottom - all.top) + 2
	if w > RASTER_MAX + 64 || h > RASTER_MAX + 64 do return {}
	resize(&text.scratch, w * h * 4)
	slice.zero(text.scratch[:])
	for l in list {
		if !glyph_coverage(l.analysis, l.box) do continue
		lw, lh := int(l.box.right - l.box.left), int(l.box.bottom - l.box.top)
		x0, y0 := int(l.box.left - all.left) + 1, int(l.box.top - all.top) + 1
		for y in 0 ..< lh do for x in 0 ..< lw {
			c := text.scratch2[y * lw + x]
			if c == 0 do continue
			a := clamp(l.color.a, 0, 1) * f32(c) / 255
			p := text.scratch[((y0 + y) * w + x0 + x) * 4:][:4]
			source := [4]f32{l.color.b * a, l.color.g * a, l.color.r * a, a} * 255
			for k in 0 ..< 4 do p[k] = u8(clamp(source[k] + f32(p[k]) * (1 - a) + 0.5, 0, 255))
		}
	}
	return {w = w, h = h, left = int(all.left) - 1, top = int(all.top) - 1, color = true, pixels = text.scratch[:], stretch = stretch}
}

// Glyphs that are PNG pictures in the font.
@(private = "file")
raster_picture :: proc(r: ^Font_Rec, glyph: u16, scale: f32) -> (out: Glyph_Bitmap) {
	face := query(IDWriteFontFace4, r.face, &IID_IDWriteFontFace4)
	if face == nil do return
	defer com_release(face)
	em := r.size * scale
	data: DWRITE_GLYPH_IMAGE_DATA
	ctx: rawptr
	if !ok_hr(face->GetGlyphImageData(glyph, u32(clamp(em + 0.5, 1, 1000)), DWRITE_GLYPH_IMAGE_FORMATS_PNG, &data, &ctx)) do return
	defer if ctx != nil do face->ReleaseGlyphImageData(ctx)
	if data.data == nil || data.size == 0 || data.pixels_per_em == 0 do return
	k := em / f32(data.pixels_per_em)
	longest := f32(max(data.pixel_size.x, data.pixel_size.y))
	stretch: f32 = 1
	for longest * k > RASTER_MAX - 8 do k, stretch = k / 2, stretch * 2
	// A picture is never made larger than it is; the renderer stretches it
	if k > 1 do stretch, k = stretch * k, 1
	picture, ok := picture_decode(data.data[:data.size], max(1, int(longest * k + 0.5)), false, allocator = context.temp_allocator)
	if !ok do return
	w, h := picture.width + 2, picture.height + 2
	resize(&text.scratch, w * h * 4)
	slice.zero(text.scratch[:])
	for y in 0 ..< picture.height do for x in 0 ..< picture.width {
		from, to := picture.pixels[(y * picture.width + x) * 4:][:4], text.scratch[((y + 1) * w + x + 1) * 4:][:4]
		a := u32(from[3])
		for c in 0 ..< 3 do to[2 - c] = u8((u32(from[c]) * a + 127) / 255)
		to[3] = u8(a)
	}
	return {
		w = w, h = h, color = true, pixels = text.scratch[:], stretch = stretch,
		left = int(math.round(-f32(data.left_origin.x) * k)) - 1, top = int(math.round(-f32(data.left_origin.y) * k)) - 1,
	}
}

// Draws text without the GPU into 8-bit coverage, white on black: for what needs the pixels themselves. `origin` is the start of the baseline
// in pixels of `out`, which has w * h bytes and is only made brighter. Main thread, after app_init.
text_mask :: proc(run: Glyph_Run, scale: f32, origin: Vec2, out: []u8, w, h: int) {
	for g in run.glyphs {
		p := origin + g.pos * scale
		pen := math.floor(p.x)
		b := os_glyph_raster(g.font, g.id, scale, p.x - pen)
		if b.stretch != 1 do continue
		x0, y0 := int(pen) + b.left, int(math.round(p.y)) + b.top
		for y in max(0, -y0) ..< min(b.h, h - y0) do for x in max(0, -x0) ..< min(b.w, w - x0) {
			c := b.pixels[(y * b.w + x) * 4 + 3] if b.color else b.pixels[y * b.w + x]
			at := &out[(y0 + y) * w + x0 + x]
			at^ = max(at^, c)
		}
	}
}
