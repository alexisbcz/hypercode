// fontconfig finds fonts, HarfBuzz shapes, FreeType draws: font lookup, fallback, metrics, shaping and glyph rasterization.
//
// Text is one line in left-to-right order. A cluster (what the reader sees as one character) always comes from one font: the first of the
// CSS list that has all of it, else the system's fallback order. Emoji take a colour font first, unless U+FE0E asks for text.
package gfx

import "core:c"
import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode/utf16"
import "core:unicode/utf8"

@(private = "file") OBLIQUE :: 0.2 // tan of about 11 degrees, for families without an italic
@(private = "file") UNITS :: 1024  // HarfBuzz units per point: advances are not rounded to anything visible
@(private = "file") NO_GLYPH :: 0xFFFF // a character that draws nothing

// One font file, mapped once however many sizes use it.
@(private = "file")
Font_File :: struct {
	blob:  ^hb_blob_t,
	data:  [^]u8,
	size:  int,
	faces: map[u32]^hb_face_t,
}

// Where a face comes from. A registered face has no pattern.
@(private = "file")
Match :: struct {
	file:         ^Font_File,
	index:        u32,
	weight:       int,
	italic:       bool,
	normal_width: bool,
}

@(private)
Font_Rec :: struct {
	file:           ^Font_File,
	index:          u32,
	ft:             FT_Face,
	hb:             ^hb_font_t,
	size:           f32,
	letter_spacing: f32,
	embolden:       f32, // stroke width in points for synthetic bold
	oblique:        bool,
	color:          bool, // may have colour glyphs
	bitmap_color:   bool, // they are pictures (CBDT, sbix), else layers (COLR)
	features:       []hb_feature_t,
	cascade:        []Font, // the other families of the CSS list
	weight:         int,    // wanted, for fallback fonts
	italic:         bool,
	monospace:      bool,
	ascii:          bool,   // has all printable ASCII characters
	coordinates:    []f32,  // of a variable font
	raster_size:    c.long, // FT_Set_Char_Size of `ft` now
	metrics:        Font_Metrics,
}

@(private = "file")
Registered :: struct { family, full_name: string, match: Match }

@(private = "file")
Fallback_Key :: struct { file: ^Font_File, index: u32, size: f32, weight: int, italic: bool }
@(private = "file")
Sort_Key :: struct { monospace, bold, italic, emoji: bool }

@(private = "file")
state: struct {
	library:       FT_Library,
	fonts:         [dynamic]^Font_Rec, // Font 1 is index 0
	keys:          map[string]Font,
	files:         map[string]^Font_File,
	registered:    [dynamic]Registered,
	fallbacks:     map[Fallback_Key]Font,
	sorted:        map[Sort_Key]^FcFontSet,
	buffer:        ^hb_buffer_t,
	unicode:       rawptr,
	language:      rawptr,
	load_flags:    i32,
	scratch:       [dynamic]u8,
}

@(private)
text_init :: proc() -> bool {
	if FT_Init_FreeType(&state.library) != 0 || !FcInit() do return false
	state.buffer = hb_buffer_create()
	state.unicode = hb_unicode_funcs_get_default()
	state.language = hb_language_get_default()
	// The desktop's choice: none, or vertical only ("slight"). Stronger hinting changes widths, which does not go with positions between pixels.
	state.load_flags = FT_LOAD_NO_BITMAP | FT_LOAD_TARGET_LIGHT
	if p := generic_match("sans-serif"); p != nil {
		hinting, style := b32(true), i32(1)
		FcPatternGetBool(p, FC_HINTING, 0, &hinting)
		FcPatternGetInteger(p, FC_HINT_STYLE, 0, &style)
		if !hinting || style == 0 do state.load_flags = FT_LOAD_NO_BITMAP | FT_LOAD_NO_HINTING
		FcPatternDestroy(p)
	}
	return true
}

@(private)
font_rec :: proc(font: Font) -> ^Font_Rec {
	if font == 0 || int(font) > len(state.fonts) do return nil
	return state.fonts[font - 1]
}

// The font's size in points.
@(private)
font_em :: proc(font: Font) -> f32 {
	r := font_rec(font)
	return r.size if r != nil else 0
}

// ---- Files

@(private = "file")
file_open :: proc(path: string) -> ^Font_File {
	if f, ok := state.files[path]; ok do return f
	f: ^Font_File
	if blob := hb_blob_create_from_file_or_fail(strings.clone_to_cstring(path, context.temp_allocator)); blob != nil do f = file_from_blob(blob)
	state.files[strings.clone(path)] = f // nil too: not tried again
	return f
}

@(private = "file")
file_from_blob :: proc(blob: ^hb_blob_t) -> ^Font_File {
	length: u32
	data := hb_blob_get_data(blob, &length)
	if data == nil || length == 0 {
		hb_blob_destroy(blob)
		return nil
	}
	f := new(Font_File)
	f.blob, f.data, f.size = blob, data, int(length)
	return f
}

@(private = "file")
file_face :: proc(f: ^Font_File, index: u32) -> ^hb_face_t {
	if face, ok := f.faces[index]; ok do return face
	face := hb_face_create(f.blob, index)
	f.faces[index] = face
	return face
}

// ---- Lookup

@(private = "file")
pattern_string :: proc(p: ^FcPattern, object: cstring, n: i32 = 0) -> string { // borrowed from the pattern
	value: cstring
	if FcPatternGetString(p, object, n, &value) != 0 do return ""
	return string(value)
}

@(private = "file")
generic_match :: proc(family: cstring) -> ^FcPattern { // owned
	p := FcPatternCreate()
	defer FcPatternDestroy(p)
	FcPatternAddString(p, FC_FAMILY, family)
	FcConfigSubstitute(nil, p, FC_MATCH_PATTERN)
	FcDefaultSubstitute(p)
	result: i32
	return FcFontMatch(nil, p, &result)
}

@(private = "file")
pattern_weight :: proc(p: ^FcPattern, wanted: int) -> int {
	range: ^FcRange
	lo, hi: f64
	if FcPatternGetDouble(p, FC_WEIGHT, 0, &lo) == 0 do hi = lo
	else if FcPatternGetRange(p, FC_WEIGHT, 0, &range) != 0 || !FcRangeGetDouble(range, &lo, &hi) do return 400
	return clamp(wanted, int(FcWeightToOpenTypeDouble(lo) + 0.5), int(FcWeightToOpenTypeDouble(hi) + 0.5))
}

@(private = "file")
installed :: proc(object: cstring, name: string, weight: int, italic: bool) -> (best: Match, ok: bool) {
	p := FcPatternCreate()
	defer FcPatternDestroy(p)
	FcPatternAddString(p, object, strings.clone_to_cstring(name, context.temp_allocator))
	objects := FcObjectSetCreate()
	defer FcObjectSetDestroy(objects)
	for o in ([?]cstring{FC_FILE, FC_INDEX, FC_WEIGHT, FC_SLANT, FC_WIDTH, FC_VARIABLE, FC_FONTFORMAT}) do FcObjectSetAdd(objects, o)
	set := FcFontList(nil, p, objects)
	if set == nil do return
	defer FcFontSetDestroy(set)
	best_score := max(int)
	best_path := ""
	for f in set.fonts[:set.nfont] {
		format := pattern_string(f, FC_FONTFORMAT)
		if format != "TrueType" && format != "CFF" do continue
		m := Match{weight = pattern_weight(f, weight), normal_width = true}
		index, slant: i32
		width: f64 = 100
		variable: b32
		FcPatternGetInteger(f, FC_INDEX, 0, &index)
		FcPatternGetInteger(f, FC_SLANT, 0, &slant)
		FcPatternGetBool(f, FC_VARIABLE, 0, &variable)
		if FcPatternGetDouble(f, FC_WIDTH, 0, &width) != 0 do width = 100
		// Named instances of a variable font: the font itself is in the list too
		if !variable && index >> 16 != 0 do continue
		m.index = u32(index & 0xFFFF)
		m.italic = slant > 0
		m.normal_width = width > 90 && width < 110
		score := font_match_score(m.weight, m.italic, m.normal_width, weight, italic)
		path := pattern_string(f, FC_FILE)
		// Equal ones in a fixed order, whatever order the cache has
		if score > best_score || score == best_score && path >= best_path do continue
		best, best_score, best_path, ok = m, score, path, true
	}
	if ok {
		best.file = file_open(best_path)
		ok = best.file != nil
	}
	return
}

@(private = "file")
from_registered :: proc(name: string, weight: int, italic: bool) -> (best: Match, ok: bool) {
	best_score := max(int)
	for r in state.registered {
		if !strings.equal_fold(r.family, name) && !strings.equal_fold(r.full_name, name) do continue
		score := font_match_score(r.match.weight, r.match.italic, r.match.normal_width, weight, italic)
		if score < best_score do best, best_score, ok = r.match, score, true
	}
	return
}

@(private = "file")
is_monospace_name :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	return lower == "monospace" || lower == "ui-monospace" || strings.contains(lower, "mono") || strings.contains(lower, "code") || strings.contains(lower, "consol") || strings.contains(lower, "courier")
}

// Family (or PostScript or full font name) to the best face.
@(private = "file")
find_family :: proc(name: string, weight: int, italic: bool) -> (m: Match, ok: bool) {
	generic: cstring
	switch strings.to_lower(name, context.temp_allocator) {
	case "": return
	case "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif", "system": generic = "system-ui"
	case "monospace", "ui-monospace": generic = "monospace"
	case "sans-serif": generic = "sans-serif"
	case "serif", "ui-serif": generic = "serif"
	case "cursive": generic = "cursive"
	case "fantasy": generic = "fantasy"
	case "emoji": generic = "emoji"
	case "math": generic = "math"
	}
	if generic != nil {
		p := generic_match(generic)
		if p == nil do return
		defer FcPatternDestroy(p)
		if m, ok = installed(FC_FAMILY, pattern_string(p, FC_FAMILY), weight, italic); ok do return
		index: i32
		FcPatternGetInteger(p, FC_INDEX, 0, &index)
		m = {file = file_open(pattern_string(p, FC_FILE)), index = u32(index & 0xFFFF), weight = 400, normal_width = true}
		return m, m.file != nil
	}
	if m, ok = from_registered(name, weight, italic); ok do return
	if m, ok = installed(FC_FAMILY, name, weight, italic); ok do return
	if m, ok = installed(FC_POSTSCRIPT_NAME, name, weight, italic); ok do return // names like "DejaVuSansMono-Bold" select one face
	return installed(FC_FULLNAME, name, weight, italic)
}

@(private = "file")
tag4 :: proc(tag: string) -> u32 { return u32(tag[0]) << 24 | u32(tag[1]) << 16 | u32(tag[2]) << 8 | u32(tag[3]) }

@(private = "file")
font_has :: proc(r: ^Font_Rec, unicode: rune) -> bool {
	glyph: u32
	return bool(hb_font_get_nominal_glyph(r.hb, u32(unicode), &glyph)) && glyph != 0
}

@(private = "file")
add_font :: proc(m: Match, size: f32, weight: int, italic: bool, variations: []Font_Setting) -> Font {
	face := file_face(m.file, m.index)
	r := new(Font_Rec)
	r.file, r.index = m.file, m.index
	r.size, r.weight, r.italic = max(size, 0.01), weight, italic
	r.raster_size = -1
	if FT_New_Memory_Face(state.library, m.file.data, c.long(m.file.size), c.long(m.index), &r.ft) != 0 do r.ft = nil
	r.hb = hb_font_create(face)
	scale := i32(r.size * UNITS + 0.5)
	hb_font_set_scale(r.hb, scale, scale)

	actual_weight := m.weight
	axes: [32]hb_ot_var_axis_info_t
	count := u32(len(axes))
	if hb_ot_var_get_axis_infos(face, 0, &count, &axes[0]) > 0 && count > 0 {
		r.coordinates = make([]f32, count)
		for axis, i in axes[:count] {
			value := axis.default_value
			if axis.tag == tag4("wght") {
				value = clamp(f32(weight), axis.min_value, axis.max_value)
				actual_weight = int(value)
			}
			if axis.tag == tag4("opsz") do value = clamp(r.size, axis.min_value, axis.max_value) // font-optical-sizing: auto
			for v in variations do if tag4(v.tag) == axis.tag do value = clamp(f32(v.value), axis.min_value, axis.max_value)
			r.coordinates[i] = value
		}
		hb_font_set_var_coords_design(r.hb, raw_data(r.coordinates), count)
		if r.ft != nil {
			fixed: [32]c.long
			for v, i in r.coordinates do fixed[i] = c.long(v * 65536)
			FT_Set_Var_Design_Coordinates(r.ft, count, &fixed[0])
		}
	}
	r.bitmap_color = r.ft != nil && r.ft.num_fixed_sizes > 0 && r.ft.face_flags & FT_FACE_FLAG_SCALABLE == 0 || bool(hb_ot_color_has_png(face))
	r.color = r.bitmap_color || bool(hb_ot_color_has_layers(face)) || bool(hb_ot_color_has_paint(face))
	if !r.color {
		r.oblique = italic && !m.italic
		if weight >= 600 && actual_weight < 600 do r.embolden = r.size / 24
	}

	metric :: proc(r: ^Font_Rec, tag: string) -> f32 {
		value: i32
		hb_ot_metrics_get_position(r.hb, tag4(tag), &value)
		return f32(value) / UNITS
	}
	r.metrics = {
		ascent = metric(r, "hasc"), descent = -metric(r, "hdsc"), leading = metric(r, "hlgp"),
		x_height = metric(r, "xhgt"), cap_height = metric(r, "cpht"),
		underline_position = -metric(r, "undo"), underline_thickness = metric(r, "unds"),
	}
	r.metrics.descent = abs(r.metrics.descent)
	height_of :: proc(r: ^Font_Rec, char: rune) -> f32 {
		glyph: u32
		extents: hb_glyph_extents_t
		if !hb_font_get_nominal_glyph(r.hb, u32(char), &glyph) || !hb_font_get_glyph_extents(r.hb, glyph, &extents) do return 0
		return f32(extents.y_bearing) / UNITS
	}
	if r.metrics.x_height <= 0 do r.metrics.x_height = height_of(r, 'x')
	if r.metrics.x_height <= 0 do r.metrics.x_height = r.size / 2
	if r.metrics.cap_height <= 0 do r.metrics.cap_height = height_of(r, 'H')
	if r.metrics.cap_height <= 0 do r.metrics.cap_height = r.metrics.ascent
	if r.metrics.underline_thickness <= 0 do r.metrics.underline_thickness = r.size / 20
	r.ascii = true
	for char in rune(' ') ..= '~' do if !font_has(r, char) {
		r.ascii = false
		break
	}
	append(&state.fonts, r)
	return Font(len(state.fonts))
}

// Interned: equal descriptions give the same Font. Fonts live as long as the process. Call after app_init. Never returns 0 on a system with
// any font: if no family is installed, the result is the system font. In the metrics, underline_position is positive downwards.
font_get :: proc(desc: Font_Desc) -> Font {
	context.allocator = app.ctx.allocator
	key := font_desc_key(desc, context.temp_allocator)
	if font, ok := state.keys[key]; ok do return font

	weight := clamp(desc.weight, 1, 1000) if desc.weight > 0 else 400
	italic := desc.style == .Italic
	variations := parse_font_settings(desc.variations, context.temp_allocator)
	first: Font
	cascade := make([dynamic]Font)
	monospace := false
	for family in desc.families {
		if is_monospace_name(family) do monospace = true
		m := find_family(family, weight, italic) or_continue
		if first == 0 do first = add_font(m, desc.size, weight, italic, variations)
		else do append(&cascade, fallback_font(m, desc.size, weight, italic))
	}
	if first == 0 {
		m, ok := find_family("system-ui", weight, italic)
		if !ok do return 0
		first = add_font(m, desc.size, weight, italic, variations)
	}

	r := font_rec(first)
	r.letter_spacing = desc.letter_spacing
	r.cascade = cascade[:]
	r.monospace = monospace
	settings := parse_font_settings(desc.features, context.temp_allocator)
	features := make([dynamic]hb_feature_t)
	if desc.letter_spacing != 0 { // CSS: letter-spacing turns optional ligatures off
		for tag in ([2]string{"liga", "clig"}) do append(&features, hb_feature_t{tag4(tag), 0, 0, HB_FEATURE_GLOBAL_END})
	}
	for f in settings do append(&features, hb_feature_t{tag4(f.tag), u32(max(f.value, 0)), 0, HB_FEATURE_GLOBAL_END}) // the last one wins
	r.features = features[:]
	state.keys[strings.clone(key)] = first
	return first
}

font_metrics :: proc(font: Font) -> Font_Metrics {
	r := font_rec(font)
	return r.metrics if r != nil else {}
}

// Makes the fonts of a TTF/OTF/TTC file available to font_get, only inside this process. They are found under their own
// family names and, if given, under `family`. The data is copied. Register before the first font_get that needs it.
font_register_data :: proc(data: []u8, family := "") -> bool {
	context.allocator = app.ctx.allocator
	if len(data) == 0 || len(data) > int(max(i32)) do return false
	f := file_from_blob(hb_blob_create(raw_data(data), u32(len(data)), HB_MEMORY_MODE_DUPLICATE, nil, nil))
	if f == nil do return false
	added := false
	for index in 0 ..< hb_face_count(f.blob) {
		ft: FT_Face
		if FT_New_Memory_Face(state.library, f.data, c.long(f.size), c.long(index), &ft) != 0 do continue
		defer FT_Done_Face(ft)
		m := Match{file = f, index = index, weight = 700 if ft.style_flags & 2 != 0 else 400, italic = ft.style_flags & 1 != 0, normal_width = true}
		if weight, ok := os2_weight(f, index); ok do m.weight = weight
		own, style := strings.clone(string(ft.family_name)), string(ft.style_name)
		full := strings.concatenate({own, " ", style})
		append(&state.registered, Registered{own, full, m})
		if family != "" do append(&state.registered, Registered{strings.clone(family), full, m})
		added = true
	}
	return added
}

// usWeightClass of the OS/2 table, read from the file itself.
@(private = "file")
os2_weight :: proc(f: ^Font_File, index: u32) -> (weight: int, ok: bool) {
	u16_at :: proc(d: []u8, at: int) -> int { return int(d[at]) << 8 | int(d[at + 1]) if at >= 0 && at + 2 <= len(d) else 0 }
	u32_at :: proc(d: []u8, at: int) -> int { return u16_at(d, at) << 16 | u16_at(d, at + 2) }
	d := f.data[:f.size]
	base := 0
	if len(d) > 12 && string(d[:4]) == "ttcf" do base = u32_at(d, 12 + 4 * int(index))
	for i in 0 ..< u16_at(d, base + 4) {
		entry := base + 12 + 16 * i
		if entry + 16 > len(d) do break
		if string(d[entry:entry + 4]) != "OS/2" do continue
		weight = u16_at(d, u32_at(d, entry + 8) + 4)
		return weight, weight >= 1 && weight <= 1000
	}
	return
}

font_exists :: proc(family: string) -> bool {
	context.allocator = app.ctx.allocator
	_, ok := find_family(family, 400, false)
	return ok
}

// Installed and registered family names, sorted. The caller owns the slice and the strings.
font_families :: proc(allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	seen := make(map[string]bool, context.temp_allocator)
	add :: proc(out: ^[dynamic]string, seen: ^map[string]bool, name: string) {
		if name == "" || name[0] == '.' || name in seen^ do return
		copied := strings.clone(name, out.allocator)
		seen[copied] = true
		append(out, copied)
	}
	p := FcPatternCreate()
	defer FcPatternDestroy(p)
	objects := FcObjectSetCreate()
	defer FcObjectSetDestroy(objects)
	FcObjectSetAdd(objects, FC_FAMILY)
	FcObjectSetAdd(objects, FC_FONTFORMAT)
	if set := FcFontList(nil, p, objects); set != nil {
		defer FcFontSetDestroy(set)
		for f in set.fonts[:set.nfont] {
			format := pattern_string(f, FC_FONTFORMAT)
			if format == "TrueType" || format == "CFF" do add(&out, &seen, pattern_string(f, FC_FAMILY))
		}
	}
	for r in state.registered do add(&out, &seen, r.family)
	slice.sort(out[:])
	return out[:]
}

// ---- Fallback

@(private = "file")
fallback_font :: proc(m: Match, size: f32, weight: int, italic: bool) -> Font {
	key := Fallback_Key{m.file, m.index, size, weight, italic}
	if font, ok := state.fallbacks[key]; ok do return font
	font := add_font(m, size, weight, italic, nil)
	state.fallbacks[key] = font
	return font
}

// All installed fonts, best first, without those that add no characters.
@(private = "file")
sorted_fonts :: proc(key: Sort_Key) -> ^FcFontSet {
	if set, ok := state.sorted[key]; ok do return set
	p := FcPatternCreate()
	defer FcPatternDestroy(p)
	FcPatternAddString(p, FC_FAMILY, "emoji" if key.emoji else "monospace" if key.monospace else "sans-serif")
	if key.bold do FcPatternAddInteger(p, FC_WEIGHT, 200)
	if key.italic do FcPatternAddInteger(p, FC_SLANT, 100)
	FcConfigSubstitute(nil, p, FC_MATCH_PATTERN)
	FcDefaultSubstitute(p)
	result: i32
	set := FcFontSort(nil, p, true, nil, &result)
	state.sorted[key] = set
	return set
}

// Characters that need no glyph of their own: joiners, variation selectors, controls.
@(private = "file")
is_ignorable :: proc(r: rune) -> bool {
	switch r {
	case 0 ..= 0x1F, 0x7F ..= 0x9F, 0xAD, 0x34F, 0x61C, 0x200B ..= 0x200F, 0x2028 ..= 0x202E, 0x2060 ..= 0x206F, 0xFE00 ..= 0xFE0F, 0xFEFF, 0xE0000 ..= 0xE0FFF: return true
	}
	return false
}

@(private = "file")
covers :: proc(r: ^Font_Rec, cluster: string) -> bool {
	for char in cluster do if !is_ignorable(char) && !font_has(r, char) do return false
	return true
}

@(private = "file")
font_for_cluster :: proc(base: Font, r: ^Font_Rec, cluster: string) -> Font {
	first, _ := utf8.decode_rune(cluster)
	emoji := is_emoji(first)
	for char in cluster {
		if char == 0xFE0F && first >= 0x80 || char == 0x20E3 do emoji = true
		if char == 0xFE0E {
			emoji = false
			break
		}
	}
	if !emoji || r.color {
		if covers(r, cluster) do return base
		for font in r.cascade do if covers(font_rec(font), cluster) do return font
	} else {
		for font in r.cascade do if f := font_rec(font); f.color && covers(f, cluster) do return font
		if font := system_fallback(r, cluster, {emoji = true}); font != 0 && font_rec(font).color do return font
		if covers(r, cluster) do return base
	}
	if font := system_fallback(r, cluster, {monospace = r.monospace, bold = r.weight >= 600, italic = r.italic}); font != 0 do return font
	// No font has the whole cluster: then one with its first character
	size := utf8.rune_size(first)
	if size < len(cluster) do return font_for_cluster(base, r, cluster[:size])
	return base
}

@(private = "file")
system_fallback :: proc(r: ^Font_Rec, cluster: string, key: Sort_Key) -> Font {
	set := sorted_fonts(key)
	if set == nil do return 0
	next: for f in set.fonts[:set.nfont] {
		chars: ^FcCharSet
		if FcPatternGetCharSet(f, FC_CHARSET, 0, &chars) != 0 do continue
		for char in cluster do if !is_ignorable(char) && !FcCharSetHasChar(chars, u32(char)) do continue next
		format := pattern_string(f, FC_FONTFORMAT)
		if format != "TrueType" && format != "CFF" do continue
		m := Match{weight = pattern_weight(f, r.weight), normal_width = true}
		index, slant: i32
		FcPatternGetInteger(f, FC_INDEX, 0, &index)
		FcPatternGetInteger(f, FC_SLANT, 0, &slant)
		m.index, m.italic = u32(index & 0xFFFF), slant > 0
		m.file = file_open(pattern_string(f, FC_FILE))
		if m.file == nil do continue
		font := fallback_font(m, r.size, r.weight, r.italic)
		if covers(font_rec(font), cluster) do return font
		if key.emoji do return 0 // the first one is the emoji font; the rest is ordinary fallback
	}
	return 0
}

// Emoji_Presentation=Yes of emoji-data.txt: drawn in colour without U+FE0F.
@(private = "file")
is_emoji :: proc(r: rune) -> bool {
	if r < 0x231A do return false
	@(static, rodata)
	RANGES := [?][2]rune{
		{0x231A, 0x231B}, {0x23E9, 0x23EC}, {0x23F0, 0x23F0}, {0x23F3, 0x23F3}, {0x25FD, 0x25FE}, {0x2614, 0x2615}, {0x2648, 0x2653}, {0x267F, 0x267F},
		{0x2693, 0x2693}, {0x26A1, 0x26A1}, {0x26AA, 0x26AB}, {0x26BD, 0x26BE}, {0x26C4, 0x26C5}, {0x26CE, 0x26CE}, {0x26D4, 0x26D4}, {0x26EA, 0x26EA},
		{0x26F2, 0x26F3}, {0x26F5, 0x26F5}, {0x26FA, 0x26FA}, {0x26FD, 0x26FD}, {0x2705, 0x2705}, {0x270A, 0x270B}, {0x2728, 0x2728}, {0x274C, 0x274C},
		{0x274E, 0x274E}, {0x2753, 0x2755}, {0x2757, 0x2757}, {0x2795, 0x2797}, {0x27B0, 0x27B0}, {0x27BF, 0x27BF}, {0x2B1B, 0x2B1C}, {0x2B50, 0x2B50},
		{0x2B55, 0x2B55}, {0x1F004, 0x1F004}, {0x1F0CF, 0x1F0CF}, {0x1F18E, 0x1F18E}, {0x1F191, 0x1F19A}, {0x1F1E6, 0x1F1FF}, {0x1F201, 0x1F201},
		{0x1F21A, 0x1F21A}, {0x1F22F, 0x1F22F}, {0x1F232, 0x1F236}, {0x1F238, 0x1F23A}, {0x1F250, 0x1F251}, {0x1F300, 0x1F320}, {0x1F32D, 0x1F335},
		{0x1F337, 0x1F37C}, {0x1F37E, 0x1F393}, {0x1F3A0, 0x1F3CA}, {0x1F3CF, 0x1F3D3}, {0x1F3E0, 0x1F3F0}, {0x1F3F4, 0x1F3F4}, {0x1F3F8, 0x1F43E},
		{0x1F440, 0x1F440}, {0x1F442, 0x1F4FC}, {0x1F4FF, 0x1F53D}, {0x1F54B, 0x1F54E}, {0x1F550, 0x1F567}, {0x1F57A, 0x1F57A}, {0x1F595, 0x1F596},
		{0x1F5A4, 0x1F5A4}, {0x1F5FB, 0x1F64F}, {0x1F680, 0x1F6C5}, {0x1F6CC, 0x1F6CC}, {0x1F6D0, 0x1F6D2}, {0x1F6D5, 0x1F6D7}, {0x1F6DC, 0x1F6DF},
		{0x1F6EB, 0x1F6EC}, {0x1F6F4, 0x1F6FC}, {0x1F7E0, 0x1F7EB}, {0x1F7F0, 0x1F7F0}, {0x1F90C, 0x1F93A}, {0x1F93C, 0x1F945}, {0x1F947, 0x1F9FF},
		{0x1FA70, 0x1FAFF},
	}
	lo, hi := 0, len(RANGES)
	for lo < hi {
		mid := (lo + hi) / 2
		if r > RANGES[mid][1] do lo = mid + 1
		else do hi = mid
	}
	return lo < len(RANGES) && r >= RANGES[lo][0]
}

// ---- Shaping

@(private = "file")
Run :: struct { start, end: int, font: Font, script: hb_script_t, level: u8 }

@(private = "file")
SCRIPT_COMMON :: hb_script_t(0x5A797979) // Zyyy
@(private = "file")
SCRIPT_INHERITED :: hb_script_t(0x5A696E68) // Zinh
@(private = "file")
SCRIPT_LATIN :: hb_script_t(0x4C61746E) // Latn

// Splits the text into runs of one font, script and direction, in reading order.
@(private = "file")
itemize :: proc(font: Font, r: ^Font_Rec, units: []u16) -> []Run {
	runs := make([dynamic]Run, context.temp_allocator)
	simple := r.ascii
	if simple do for u in units do if u >= 0x7F || u < 0x20 {
		simple = false
		break
	}
	if simple {
		append(&runs, Run{0, len(units), font, SCRIPT_LATIN, 0})
		return runs[:]
	}

	n := len(units)
	fonts := make([]Font, n, context.temp_allocator)
	scripts := make([]hb_script_t, n, context.temp_allocator)
	classes := make([]Bidi_Class, n, context.temp_allocator)
	levels := make([]u8, n, context.temp_allocator)

	// Clusters come from the UTF-8 text; a lone surrogate counts as U+FFFD and one unit
	bytes := make([]u8, n * 3, context.temp_allocator)
	text := string(bytes[:utf16.decode_to_utf8(bytes, units)])
	at := 0
	last_font := font
	it := utf8.decode_grapheme_iterator_make(text)
	for cluster, _ in utf8.decode_grapheme_iterate(&it) {
		first := cluster[0]
		if len(cluster) > 1 || first >= 0x20 && !(r.ascii && first < 0x7F) do last_font = font_for_cluster(font, r, cluster)
		else do last_font = font
		for char in cluster {
			width := 2 if char > 0xFFFF else 1
			for k in 0 ..< width do if at + k < n do fonts[at + k] = last_font
			at += width
		}
	}
	for &f in fonts[min(at, n):] do f = font

	any_rtl := false
	previous := SCRIPT_COMMON
	for i := 0; i < n; {
		char := rune(units[i])
		width := 1
		if units[i] & 0xFC00 == 0xD800 && i + 1 < n && units[i + 1] & 0xFC00 == 0xDC00 {
			char = utf16.decode_surrogate_pair(rune(units[i]), rune(units[i + 1]))
			width = 2
		}
		script := hb_unicode_script(state.unicode, u32(char))
		class := bidi_class(char, script, hb_unicode_general_category(state.unicode, u32(char)))
		if class == .R || class == .AL || class == .AN do any_rtl = true
		if script == SCRIPT_COMMON || script == SCRIPT_INHERITED do script = previous
		else {
			// Leading spaces and punctuation belong to the first script
			if previous == SCRIPT_COMMON do for &s in scripts[:i] do s = script
			previous = script
		}
		for k in i ..< i + width do scripts[k], classes[k] = script, class
		i += width
	}
	if any_rtl do bidi_levels(classes, levels)

	for i in 0 ..< n {
		if len(runs) > 0 {
			last := &runs[len(runs) - 1]
			if last.font == fonts[i] && last.level == levels[i] && last.script == scripts[i] {
				last.end = i + 1
				continue
			}
		}
		append(&runs, Run{i, i + 1, fonts[i], scripts[i], levels[i]})
	}
	if any_rtl {
		run_levels := make([]u8, len(runs), context.temp_allocator)
		order := make([]int, len(runs), context.temp_allocator)
		for run, i in runs do run_levels[i] = run.level
		bidi_order(run_levels, order)
		visual := make([]Run, len(runs), context.temp_allocator)
		for index, i in order do visual[i] = runs[index]
		return visual
	}
	return runs[:]
}

// One line of left-to-right text; right-to-left parts are reordered, so glyphs come in visual order.
// Glyph.pos is relative to the start of the baseline, y down. Free the result with run_destroy and the same allocator.
shape :: proc(font: Font, text: string16, allocator := context.allocator) -> Glyph_Run {
	r := font_rec(font)
	if r == nil || len(text) == 0 do return {}
	units := transmute([]u16)text
	runs: []Run
	{
		context.allocator = app.ctx.allocator // fallback fonts stay
		runs = itemize(font, r, units)
	}
	glyphs := make([dynamic]Glyph, 0, len(units), allocator)
	pen: Vec2
	for run in runs {
		f := font_rec(run.font)
		b := state.buffer
		hb_buffer_reset(b)
		hb_buffer_add_utf16(b, raw_data(units), i32(len(units)), u32(run.start), i32(run.end - run.start))
		hb_buffer_set_direction(b, HB_DIRECTION_RTL if run.level & 1 != 0 else HB_DIRECTION_LTR)
		hb_buffer_set_script(b, run.script)
		hb_buffer_set_language(b, state.language)
		hb_shape(f.hb, b, raw_data(r.features), u32(len(r.features)))
		count: u32
		infos := hb_buffer_get_glyph_infos(b, &count)
		positions := hb_buffer_get_glyph_positions(b, &count)
		for i in 0 ..< count {
			info, p := infos[i], positions[i]
			g := Glyph{
				id = info.codepoint, font = run.font, cluster = int(info.cluster),
				pos = {pen.x + f32(p.x_offset) / UNITS, pen.y - f32(p.y_offset) / UNITS}, advance = f32(p.x_advance) / UNITS,
			}
			if g.id == 0 {
				u := units[info.cluster]
				if u < 0x20 || u >= 0x7F && u < 0xA0 { // a control character is not a missing one
					g.id, g.advance = NO_GLYPH, 0
				}
			}
			append(&glyphs, g)
			pen.x += g.advance
			pen.y -= f32(p.y_advance) / UNITS
		}
	}
	out := Glyph_Run{glyphs = glyphs[:], width = pen.x}
	if r.letter_spacing != 0 { // after the last glyph of every cluster
		shift: f32
		for &g, i in out.glyphs {
			g.pos.x += shift
			if i + 1 == len(out.glyphs) || out.glyphs[i + 1].cluster != g.cluster {
				g.advance += r.letter_spacing
				shift += r.letter_spacing
			}
		}
		out.width += shift
	}
	return out
}

// ---- Rasterization

// Loads the outline of a glyph at `pixels` per em into r.ft.glyph, with synthetic styles. Coordinates are 26.6 pixels, y up.
@(private)
glyph_outline :: proc(r: ^Font_Rec, glyph: u32, pixels: f32, flags: i32) -> ^FT_Outline {
	if r.ft == nil do return nil
	size := c.long(pixels * 64 + 0.5)
	if r.raster_size != size {
		if FT_Set_Char_Size(r.ft, 0, size, 72, 72) != 0 do return nil
		r.raster_size = size
	}
	if FT_Load_Glyph(r.ft, glyph, flags) != 0 || r.ft.glyph.format != FT_GLYPH_FORMAT_OUTLINE do return nil
	outline := &r.ft.glyph.outline
	if outline.n_points == 0 do return nil
	if r.embolden > 0 {
		strength := c.long(r.embolden / r.size * pixels * 64)
		FT_Outline_Embolden(outline, strength)
		FT_Outline_Translate(outline, -strength / 2, -strength / 2)
	}
	if r.oblique {
		m := FT_Matrix{0x10000, 13107 /* OBLIQUE in 16.16 */, 0, 0x10000}
		FT_Outline_Transform(outline, &m)
	}
	return outline
}

@(private)
os_glyph_raster :: proc(font: Font, glyph: u32, scale, subpixel: f32) -> (out: Glyph_Bitmap) {
	r := font_rec(font)
	if r == nil || glyph == NO_GLYPH || scale <= 0 do return
	context.allocator = app.ctx.allocator
	if state.scratch.allocator.procedure == nil do state.scratch.allocator = context.allocator
	if r.color {
		drawn: bool
		if r.bitmap_color do out, drawn = bitmap_glyph(r, glyph, r.size * scale, subpixel)
		else do out, drawn = color_glyph_paint(r, glyph, r.size * scale, subpixel, &state.scratch)
		if drawn do return
	}
	pixels := r.size * scale
	out.stretch = 1
	flags := state.load_flags
	// Hinting makes horizontal strokes sharp on ordinary displays. It would only bend slanted, large and dense ones.
	if r.oblique || scale >= 1.75 || pixels > 48 do flags = FT_LOAD_NO_BITMAP | FT_LOAD_NO_HINTING
	outline: ^FT_Outline
	box: FT_BBox
	for {
		outline = glyph_outline(r, glyph, pixels, flags)
		if outline == nil do return {}
		FT_Outline_Get_CBox(outline, &box)
		if max(box.x_max - box.x_min, box.y_max - box.y_min) <= (RASTER_MAX - 8) * 64 do break
		pixels /= 2
		out.stretch *= 2
		if pixels < 1 do return {}
	}
	sub := c.long(subpixel * 64) if out.stretch == 1 else 0
	x0, y0 := int((box.x_min + sub) >> 6) - 1, int(box.y_min >> 6) - 1
	x1, y1 := int((box.x_max + sub + 63) >> 6) + 1, int((box.y_max + 63) >> 6) + 1
	out.w, out.h = x1 - x0, y1 - y0
	out.left, out.top = x0, -y1
	FT_Outline_Translate(outline, sub - c.long(x0) * 64, -c.long(y0) * 64)
	resize(&state.scratch, out.w * out.h)
	slice.zero(state.scratch[:])
	bitmap := FT_Bitmap{
		rows = u32(out.h), width = u32(out.w), pitch = i32(out.w), buffer = raw_data(state.scratch), num_grays = 256, pixel_mode = FT_PIXEL_MODE_GRAY,
	}
	if FT_Outline_Get_Bitmap(state.library, outline, &bitmap) != 0 do return {}
	out.pixels = state.scratch[:]
	return
}

// A glyph that is a picture in the font, made smaller or larger by averaging.
@(private = "file")
bitmap_glyph :: proc(r: ^Font_Rec, glyph: u32, pixels, subpixel: f32) -> (out: Glyph_Bitmap, ok: bool) {
	if r.ft == nil || r.ft.num_fixed_sizes <= 0 do return
	strike := 0
	sizes := r.ft.available_sizes[:r.ft.num_fixed_sizes]
	for s, i in sizes {
		best, own := f32(sizes[strike].y_ppem) / 64, f32(s.y_ppem) / 64
		if best < pixels && own > best || own >= pixels && own < best do strike = i
	}
	if FT_Select_Size(r.ft, i32(strike)) != 0 do return
	r.raster_size = -1
	if FT_Load_Glyph(r.ft, glyph, FT_LOAD_COLOR) != 0 do return
	slot := r.ft.glyph
	b := &slot.bitmap
	if b.pixel_mode != FT_PIXEL_MODE_BGRA || b.width == 0 || b.rows == 0 || b.pitch < 0 do return
	k := pixels / (f32(sizes[strike].y_ppem) / 64)
	out.stretch = 1
	for f32(max(b.width, b.rows)) * k > RASTER_MAX - 8 {
		k /= 2
		out.stretch *= 2
	}
	sub := subpixel if out.stretch == 1 else 0
	left, top := f32(slot.bitmap_left) * k + sub, -f32(slot.bitmap_top) * k
	x0, y0 := int(math.floor(left)) - 1, int(math.floor(top)) - 1
	x1, y1 := int(math.ceil(left + f32(b.width) * k)) + 1, int(math.ceil(top + f32(b.rows) * k)) + 1
	out.w, out.h, out.left, out.top, out.color = x1 - x0, y1 - y0, x0, y0, true
	resize(&state.scratch, out.w * out.h * 4)
	slice.zero(state.scratch[:])

	// First across, then down
	Span :: struct { first, last: int, from, to: f32 }
	span :: proc(pixel: int, origin, k: f32, limit: int) -> (s: Span) {
		// Source range of this pixel. When enlarging, at least one source pixel wide, which blends neighbours.
		s.from, s.to = (f32(pixel) - origin) / k, (f32(pixel + 1) - origin) / k
		if s.to - s.from < 1 {
			middle := (s.from + s.to) / 2
			s.from, s.to = middle - 0.5, middle + 0.5
		}
		s.first, s.last = max(int(math.floor(s.from)), 0), min(int(math.ceil(s.to)), limit)
		return
	}
	across := make([][4]f32, out.w * int(b.rows), context.temp_allocator)
	for x in 0 ..< out.w {
		s := span(x + x0, left, k, int(b.width))
		for y in 0 ..< int(b.rows) {
			row := b.buffer[y * int(b.pitch):]
			sum: [4]f32
			for i in s.first ..< s.last {
				weight := min(s.to, f32(i + 1)) - max(s.from, f32(i))
				for channel in 0 ..< 4 do sum[channel] += f32(row[i * 4 + channel]) * weight
			}
			across[y * out.w + x] = sum / (s.to - s.from)
		}
	}
	for y in 0 ..< out.h {
		s := span(y + y0, top, k, int(b.rows))
		for x in 0 ..< out.w {
			sum: [4]f32
			for i in s.first ..< s.last do sum += across[i * out.w + x] * (min(s.to, f32(i + 1)) - max(s.from, f32(i)))
			sum /= s.to - s.from
			for channel in 0 ..< 4 do state.scratch[(y * out.w + x) * 4 + channel] = u8(clamp(sum[channel] + 0.5, 0, 255))
		}
	}
	out.pixels = state.scratch[:]
	return out, true
}

// Draws one glyph per character as white coverage, for the minimap's font sample. `out` is w * h bytes; characters stand `step` pixels
// apart, and the middle of the em square is on the middle line. The first family that is installed is used, else monospace.
font_draw_sample :: proc(families: []string, size: f32, weight: int, characters: []u16, step: int, out: []u8, w, h: int) {
	font := font_get({families = families, size = size, weight = weight})
	r := font_rec(font)
	if r == nil do return
	baseline := int(math.floor(f32(h) / 2 + (r.metrics.ascent - r.metrics.descent) / 2 + 0.5))
	for char, i in characters {
		glyph: u32
		if !hb_font_get_nominal_glyph(r.hb, u32(char), &glyph) do glyph = 0
		b := os_glyph_raster(font, glyph, 1, 0)
		if b.color || b.stretch != 1 do continue
		for y in 0 ..< b.h do for x in 0 ..< b.w {
			px, py := i * step + b.left + x, baseline + b.top + y
			if px < 0 || px >= w || py < 0 || py >= h do continue
			at := &out[py * w + px]
			at^ = max(at^, b.pixels[y * b.w + x])
		}
	}
}
