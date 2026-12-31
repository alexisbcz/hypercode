// Fonts, shaping cache and text measurement by UTF-16 offset.
package dom

import "core:hash"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:gfx"

@(private)
Font_Key :: struct {
	family:         rawptr,
	family_len:     i32,
	size:           f32,
	weight:         i32,
	features:       Atom,
	variations:     Atom,
	letter_spacing: f32,
	flags:          u32, // 1 italic, 2 tabular
}
@(private)
Font_Info :: struct {
	font:    gfx.Font,
	m:       gfx.Font_Metrics,
	ch, ex:  f64,
	space:   f64,
	ascent, descent: f64, // rounded like browsers do for line layout
}

@(private)
Shaped :: struct {
	refs:   i32,
	hash:   u64,
	frame:  u64, // last use
	font:   ^Font_Info,
	text:   []u16,
	run:    gfx.Glyph_Run,
	xs:     []f32, // cumulative advance before each unit; len(text) + 1
	sides:  [][2]f32, // visual left and right of each unit; only when the run contains right-to-left text
	width:  f64,
}

@(private)
font_for :: proc(doc: ^Document, s: ^Style) -> ^Font_Info {return font_sized(doc, s, f64(s.font_size))}

@(private = "file")
font_sized :: proc(doc: ^Document, s: ^Style, size: f64) -> ^Font_Info {
	k := Font_Key{raw_data(s.font_family), i32(len(s.font_family)), f32(size), s.font_weight, s.font_features, s.font_variations, s.letter_spacing, 0}
	if s.font_style == .Italic do k.flags |= 1
	if s.tabular_nums do k.flags |= 2
	if f, ok := doc.fonts[k]; ok do return f
	families := make([]string, len(s.font_family), context.temp_allocator)
	for f, i in s.font_family do families[i] = atom_string(f)
	features := atom_string(s.font_features)
	if s.tabular_nums do features = features == "" ? "\"tnum\"" : strings.concatenate({features, ", \"tnum\""}, context.temp_allocator)
	h := &doc.host
	f := new(Font_Info, doc.allocator)
	f.font = h.font_get(h.data, gfx.Font_Desc{
		families = families, size = f32(size), weight = int(s.font_weight), style = s.font_style,
		features = features, variations = atom_string(s.font_variations), letter_spacing = s.letter_spacing,
	})
	f.m = h.font_metrics(h.data, f.font)
	f.ascent = math.round(f64(f.m.ascent))
	f.descent = math.round(f64(f.m.descent))
	doc.fonts[k] = f
	zero := []u16{'0'}
	run := h.shape(h.data, f.font, string16(zero), context.temp_allocator)
	f.ch = f64(run.width) - f64(s.letter_spacing)
	if f.ch <= 0 do f.ch = size / 2
	space := []u16{' '}
	run = h.shape(h.data, f.font, string16(space), context.temp_allocator)
	f.space = f64(run.width)
	f.ex = f.m.x_height > 0 ? f64(f.m.x_height) : size / 2
	return f
}

@(private)
font_ch :: proc(doc: ^Document, s: ^Style, size: f64) -> f64 {return doc == nil || size <= 0 ? size / 2 : font_sized(doc, s, size).ch}
@(private)
font_ex :: proc(doc: ^Document, s: ^Style, size: f64) -> f64 {return doc == nil || size <= 0 ? size / 2 : font_sized(doc, s, size).ex}

// Used line-height in pixels.
line_height_px :: proc(doc: ^Document, s: ^Style) -> f64 {
	switch s.line_height.kind {
	case .Number: return s.line_height.value * f64(s.font_size)
	case .Px: return s.line_height.value
	case .Normal:
	}
	if doc == nil || s.font_size <= 0 do return f64(s.font_size) * 1.2
	f := font_for(doc, s)
	return f.ascent + f.descent + f64(f.m.leading)
}

// Forgets fonts and shaped text, after a font was registered or the scale changed.
@(private)
fonts_reset :: proc(doc: ^Document) {
	for k, f in doc.fonts {
		h := &doc.host
		f.font = h.font_get(h.data, font_desc_of(k))
		f.m = h.font_metrics(h.data, f.font)
		f.ascent = math.round(f64(f.m.ascent))
		f.descent = math.round(f64(f.m.descent))
		zero := []u16{'0'}
		run := h.shape(h.data, f.font, string16(zero), context.temp_allocator)
		f.ch = f64(run.width) - f64(k.letter_spacing)
	}
	// Entries still referenced by layouts are only unlinked from the cache.
	for _, list in doc.shape_cache {
		for s in list {
			s.hash = 0
			if s.refs == 0 do shaped_free(doc, s)
		}
		delete(list)
	}
	clear(&doc.shape_cache)
	doc.shape_count = 0
}

@(private = "file")
font_desc_of :: proc(k: Font_Key) -> gfx.Font_Desc {
	atoms := ([^]Atom)(k.family)[:k.family_len]
	families := make([]string, len(atoms), context.temp_allocator)
	for a, i in atoms do families[i] = atom_string(a)
	features := atom_string(k.features)
	if k.flags & 2 != 0 do features = features == "" ? "\"tnum\"" : strings.concatenate({features, ", \"tnum\""}, context.temp_allocator)
	return {families = families, size = k.size, weight = int(k.weight), style = k.flags & 1 != 0 ? .Italic : .Normal,
		features = features, variations = atom_string(k.variations), letter_spacing = k.letter_spacing}
}

@(private)
is_rtl_char :: proc(c: u16) -> bool {
	return c >= 0x0590 && c <= 0x08ff || c >= 0xfb1d && c <= 0xfdff || c >= 0xfe70 && c <= 0xfeff || c == 0x200f || c == 0x202b || c == 0x202e
}

// Shapes `text` with the font of `s`. Retained; free with shaped_release.
@(private)
shape_text :: proc(doc: ^Document, s: ^Style, text: []u16) -> ^Shaped {
	f := font_for(doc, s)
	h := hash_mix(hash.fnv64a(mem.slice_to_bytes(text)), u64(uintptr(f)))
	if h == 0 do h = 1
	if list, ok := doc.shape_cache[h]; ok do for c in list do if c.font == f && slice.equal(c.text, text) {
		c.refs += 1
		c.frame = doc.frame
		return c
	}
	host := &doc.host
	sh := new(Shaped, doc.allocator)
	sh.refs = 1
	sh.hash = h
	sh.frame = doc.frame
	sh.font = f
	sh.text = slice.clone(text, doc.allocator)
	sh.run = host.shape(host.data, f.font, string16(text), doc.allocator)
	sh.width = f64(sh.run.width)
	shaped_measure(doc, sh)
	if h not_in doc.shape_cache do doc.shape_cache[h] = make([dynamic]^Shaped, 0, 1, doc.allocator)
	append(&doc.shape_cache[h], sh)
	doc.shape_count += 1
	return sh
}

@(private)
is_cluster_extend :: proc(c: u16) -> bool {
	return c >= 0xdc00 && c <= 0xdfff || c >= 0x0300 && c <= 0x036f || c >= 0xfe00 && c <= 0xfe0f || c == 0x200d || c >= 0x20d0 && c <= 0x20ff
}

@(private = "file")
shaped_measure :: proc(doc: ^Document, sh: ^Shaped) {
	n := len(sh.text)
	sh.xs = make([]f32, n + 1, doc.allocator)
	rtl := false
	for c in sh.text do if is_rtl_char(c) {
		rtl = true
		break
	}
	// Extent of each cluster, keyed by its first unit.
	ext := make([][2]f32, n, context.temp_allocator)
	for &e in ext do e = {max(f32), min(f32)}
	for g in sh.run.glyphs {
		c := clamp(g.cluster, 0, max(n - 1, 0))
		if n == 0 do break
		ext[c][0] = min(ext[c][0], g.pos.x)
		ext[c][1] = max(ext[c][1], g.pos.x + g.advance)
	}
	if n > 0 && ext[0][0] > ext[0][1] do ext[0] = {0, 0}
	if rtl do sh.sides = make([][2]f32, n, doc.allocator)
	total: f32
	i := 0
	for i < n {
		j := i + 1
		for j < n && ext[j][0] > ext[j][1] do j += 1
		e := ext[i]
		w := e[1] - e[0]
		if !rtl {
			// Advances between cluster starts are authoritative (kerning moves the next glyph).
			end := j < n ? ext[j][0] : sh.run.width
			w = end - e[0]
		}
		// A ligature is divided evenly between its characters.
		parts := 0
		for k in i ..< j do if k == i || !is_cluster_extend(sh.text[k]) do parts += 1
		part := 0
		for k in i ..< j {
			if k > i && !is_cluster_extend(sh.text[k]) do part += 1
			sh.xs[k] = k > i && is_cluster_extend(sh.text[k]) ? total + w * f32(part + 1) / f32(parts) : total + w * f32(part) / f32(parts)
			if rtl {
				step := w / f32(parts)
				if is_rtl_char(sh.text[i]) do sh.sides[k] = {e[1] - step * f32(part + 1), e[1] - step * f32(part)}
				else do sh.sides[k] = {e[0] + step * f32(part), e[0] + step * f32(part + 1)}
			}
		}
		total += w
		i = j
	}
	sh.xs[n] = rtl ? total : sh.run.width
}

@(private = "file")
shaped_free :: proc(doc: ^Document, sh: ^Shaped) {
	doc.host.run_destroy(doc.host.data, &sh.run, doc.allocator)
	delete(sh.text, doc.allocator)
	delete(sh.xs, doc.allocator)
	delete(sh.sides, doc.allocator)
	free(sh, doc.allocator)
}

@(private)
shaped_release :: proc(doc: ^Document, sh: ^Shaped) {
	if sh == nil do return
	sh.refs -= 1
	if sh.refs <= 0 && sh.hash == 0 do shaped_free(doc, sh)
}

// Frees shaped text that no layout uses and that was not needed recently.
@(private)
shape_cache_trim :: proc(doc: ^Document) {
	if doc.shape_count < 20000 do return
	limit := doc.frame > 120 ? doc.frame - 120 : 0
	dead := make([dynamic]u64, 0, 64, context.temp_allocator)
	doc.shape_count = 0
	for key, &list in doc.shape_cache {
		k := 0
		for s in list {
			if s.refs <= 0 && s.frame <= limit {
				shaped_free(doc, s)
				continue
			}
			list[k] = s
			k += 1
		}
		resize(&list, k)
		doc.shape_count += k
		if k == 0 do append(&dead, key)
	}
	for key in dead {
		delete(doc.shape_cache[key])
		delete_key(&doc.shape_cache, key)
	}
}

// Glyphs of the units [a, b) and the x of the first one. Right-to-left parts may need an allocation (owned = true).
@(private)
shaped_glyphs :: proc(doc: ^Document, sh: ^Shaped, a, b: int) -> (glyphs: []gfx.Glyph, x0: f32, owned: bool) {
	if a <= 0 && b >= len(sh.text) do return sh.run.glyphs, 0, false
	if a >= b do return
	all := sh.run.glyphs
	if sh.sides == nil {
		lo, hi := 0, len(all)
		for lo < hi {
			mid := (lo + hi) / 2
			if all[mid].cluster < a do lo = mid + 1
			else do hi = mid
		}
		first := lo
		hi = len(all)
		for lo < hi {
			mid := (lo + hi) / 2
			if all[mid].cluster < b do lo = mid + 1
			else do hi = mid
		}
		return all[first:lo], sh.xs[a], false
	}
	out := make([dynamic]gfx.Glyph, 0, b - a, doc.allocator)
	for g in all do if g.cluster >= a && g.cluster < b do append(&out, g)
	x0 = max(f32)
	for i in a ..< b do x0 = min(x0, sh.sides[i][0])
	return out[:], x0, true
}

// ---- text transforms and breaking ----

@(private)
text_transformed :: proc(s: ^Style, text: []u16) -> []u16 {
	if s.text_transform == .None || len(text) == 0 do return text
	out := slice.clone(text, context.temp_allocator)
	put :: proc(out: []u16, at: int, part: []u16, upper: bool) {
		r := upper ? base.text_to_upper_case(string16(part), context.temp_allocator) : base.text_to_lower_case(string16(part), context.temp_allocator)
		// Offsets must stay valid: conversions that change the length are skipped.
		if len(r) == len(part) do copy(out[at:], base.text_units(r))
	}
	if s.text_transform == .Capitalize {
		prev: u16 = ' '
		for c, i in text {
			if (prev == ' ' || prev == '\t' || prev == '\n' || prev == 0xa0 || prev == '-') do put(out, i, text[i:i + 1], true)
			prev = c
		}
		return out
	}
	i := 0
	for i < len(text) {
		w := i + 1 < len(text) && text[i] >= 0xd800 && text[i] < 0xdc00 ? 2 : 1
		put(out, i, text[i:i + w], s.text_transform == .Uppercase)
		i += w
	}
	return out
}

@(private = "file")
is_ideographic :: proc(c: u16) -> bool {
	return c >= 0x2e80 && c <= 0x312f || c >= 0x3130 && c <= 0x9fff || c >= 0xac00 && c <= 0xd7af || c >= 0xf900 && c <= 0xfaff || c >= 0xff00 && c <= 0xffef || c >= 0xd840 && c <= 0xd880
}
@(private = "file")
no_break_before :: proc(c: u16) -> bool {
	switch c {
	case 0x3001, 0x3002, 0xff0c, 0xff0e, 0xff01, 0xff1f, 0xff09, 0x300d, 0x300f, 0x3011, 0x3015, 0x30fc, 0x3005, ')', ']', '}', ',', '.', '!', '?', ':', ';', 0x201d, 0x2019: return true
	}
	return false
}
@(private = "file")
no_break_after :: proc(c: u16) -> bool {
	switch c {
	case 0xff08, 0x300c, 0x300e, 0x3010, 0x3014, '(', '[', '{', 0x201c, 0x2018: return true
	}
	return false
}

// Whether a line may break between `a` and `b` (a subset of UAX #14).
@(private)
can_break :: proc(a, b: u16, mode: Word_Break) -> bool {
	if b == ' ' || b == '\t' || b == 0xa0 || a == 0xa0 || a == 0x2060 || b == 0x2060 || a == 0xfeff do return false
	if a == ' ' || a == '\t' || a == 0x200b || a == 0xad do return true
	if is_cluster_extend(b) || a == 0x200d do return false
	if mode == .Break_All do return !no_break_before(b)
	if a == '-' || a == 0x2010 || a == 0x2013 || a == 0x2014 {
		return !(b >= '0' && b <= '9') && b != '-' && !no_break_before(b)
	}
	if mode != .Keep_All && (is_ideographic(a) || is_ideographic(b)) do return !no_break_before(b) && !no_break_after(a)
	return false
}

// Width of `text` in the font of `el`, like canvas measureText.
measure_text :: proc(el: ^Element, text: string16) -> f64 {
	s := computed_style(el)
	sh := shape_text(el.doc, s, base.text_units(text))
	defer shaped_release(el.doc, sh)
	return sh.width
}

// Width of `text` for a CSS font given by its parts; for code that measures without an element.
measure_text_font :: proc(doc: ^Document, families: string, size: f64, weight: int, features: string, letter_spacing: f64, text: string16) -> f64 {
	s := initial_style
	ctx := Value_Ctx{doc = doc, s = &s, parent = &initial_style, font_size = 16}
	apply_value(&ctx, .Font_Family, css_tokenize(families))
	s.font_size = f32(size)
	s.font_weight = i32(weight)
	s.font_features = features == "normal" ? 0 : atom(features)
	s.letter_spacing = f32(letter_spacing)
	sh := shape_text(doc, &s, base.text_units(text))
	defer shaped_release(doc, sh)
	return sh.width
}

// Metrics of the font an element uses.
font_metrics_of :: proc(el: ^Element) -> gfx.Font_Metrics {return font_for(el.doc, computed_style(el)).m}
// Font handle of an element, for custom painting.
font_of :: proc(el: ^Element) -> gfx.Font {return font_for(el.doc, computed_style(el)).font}
