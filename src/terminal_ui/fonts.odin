// Ported from xterm.js/addons/addon-webgl/src/{WebglRenderer,TextureAtlas}.ts (MIT)
// Also vscode/src/vs/workbench/contrib/terminal/browser/terminalConfigurationService.ts (MIT).
// Fonts, the size of a cell, and the cache of shaped text. All fonts of one terminal share the cell of the normal font.
package terminal_ui

import "base:runtime"
import "core:math"
import "core:strings"
import "core:unicode/utf8"
import "hc:base"
import "hc:dom"
import "hc:gfx"

Font_Options :: struct {
	families:        []string, // first installed one wins; copied
	size:            f32,      // points, 6 to 100
	line_height:     f32,      // factor, at least 1
	letter_spacing:  f32,      // device pixels added to each cell, at least -5
	weight:          int,
	bold_weight:     int,
	ligatures:       bool,     // terminal.integrated.fontLigatures.enabled
	ligature_features: string, // CSS font-feature-settings while ligatures are on; "" = `"calt" on`
	rescale_overlapping_glyphs: bool, // squeeze symbols of the font that are much wider than their cell
	no_custom_glyphs: bool,    // take box drawing and similar symbols from the font
}

default_font_options :: proc() -> Font_Options {
	@(static, rodata) families := []string{"Menlo", "Monaco", "Courier New", "monospace"}
	return {families = families, size = 12, line_height = 1, weight = 400, bold_weight = 700, rescale_overlapping_glyphs = true}
}

// Bit 0 is bold, bit 1 is italic.
@(private)
Font_Face :: distinct u8

// Text shaped in one face. Positions are natural, from the start of the text.
@(private)
Shaped :: struct {
	glyphs: []gfx.Glyph,
	width:  f32,
}

@(private)
Shape_Key :: struct {
	code:  rune,
	width: u8, // columns
}

@(private)
Pattern_Key :: struct {
	pattern: Glyph_Pattern,
	width:   int, // pixels
	shift:   [2]int,
}

@(private)
Fonts :: struct {
	doc:         ^dom.Document,
	allocator:   runtime.Allocator,
	options:     Font_Options, // owned
	scale:       f32,
	faces:       [4]gfx.Font,
	// Device pixels
	cell:        [2]int,
	character:   [2]int, // the cell without line height and letter spacing
	character_offset: [2]int,
	baseline:    int, // from the top of the cell
	line_width:  int, // of underlines

	ascii:       [4][128]Shaped,
	text:        [4]map[string]Shaped,
	text_count:  int,
	shapes:      map[Shape_Key]Glyph_Shape,
	patterns:    map[Pattern_Key]gfx.Texture,
	generation:  int, // changes with everything that rows were built from
}

@(private = "file")
MAX_CACHED_TEXTS :: 8192

@(private)
fonts_init :: proc(f: ^Fonts, doc: ^dom.Document, options: Font_Options, allocator := context.allocator) {
	f.doc, f.allocator = doc, allocator
	for &m in f.text do m = make(map[string]Shaped, allocator)
	f.shapes = make(map[Shape_Key]Glyph_Shape, allocator)
	f.patterns = make(map[Pattern_Key]gfx.Texture, allocator)
	fonts_set_options(f, options)
}

@(private)
fonts_destroy :: proc(f: ^Fonts) {
	fonts_clear(f)
	for m in f.text do delete(m)
	delete(f.shapes)
	delete(f.patterns)
	options_destroy(f)
}

@(private = "file")
options_destroy :: proc(f: ^Fonts) {
	for family in f.options.families do delete(family, f.allocator)
	delete(f.options.families, f.allocator)
	delete(f.options.ligature_features, f.allocator)
	f.options = {}
}

@(private)
fonts_set_options :: proc(f: ^Fonts, options: Font_Options) {
	next := options
	defaults := default_font_options()
	source := options.families if len(options.families) > 0 else defaults.families
	next.families = make([]string, len(source), f.allocator)
	for family, i in source do next.families[i] = strings.clone(family, f.allocator)
	next.ligature_features = strings.clone(options.ligature_features, f.allocator)
	next.size = clamp(options.size if options.size > 0 else defaults.size, 6, 100)
	next.line_height = max(options.line_height, 1)
	next.letter_spacing = max(math.floor(options.letter_spacing), -5)
	if next.weight == 0 do next.weight = defaults.weight
	if next.bold_weight == 0 do next.bold_weight = defaults.bold_weight
	options_destroy(f)
	f.options = next
	fonts_measure(f)
}

// Looks the fonts up again and computes the cell. Call after a change of the scale of the window too.
@(private)
fonts_measure :: proc(f: ^Fonts) {
	fonts_clear(f)
	o := &f.options
	host := &f.doc.host
	f.scale = f32(f.doc.scale) if f.doc.scale > 0 else 1
	features := `"liga" 0, "clig" 0, "calt" 0`
	if o.ligatures do features = o.ligature_features if o.ligature_features != "" else `"calt" on`
	for &face, i in f.faces {
		face = host.font_get(host.data, {
			families = o.families,
			size     = o.size,
			weight   = o.bold_weight if i & 1 != 0 else o.weight,
			style    = .Italic if i & 2 != 0 else .Normal,
			features = features,
		})
	}
	metrics := host.font_metrics(host.data, f.faces[0])
	w := fonts_shape(f, 0, "W")
	natural := w.width if w.width > 0 else o.size * 0.6
	f.character.x = max(1, int(math.floor(natural * f.scale + 0.01)))
	f.character.y = max(1, int(math.ceil((metrics.ascent + metrics.descent + metrics.leading) * f.scale - 0.01)))
	f.cell.x = max(1, f.character.x + int(math.round(o.letter_spacing)))
	f.cell.y = max(1, int(math.floor(f32(f.character.y) * o.line_height)))
	f.character_offset = {int(math.floor(o.letter_spacing / 2)), 0 if o.line_height == 1 else int(math.round(f32(f.cell.y - f.character.y) / 2))}
	f.baseline = f.character_offset.y + int(math.round((metrics.leading / 2 + metrics.ascent) * f.scale))
	f.line_width = max(1, int(math.floor(o.size * f.scale / 15)))
}

@(private)
fonts_clear :: proc(f: ^Fonts) {
	f.generation += 1
	for &face in f.ascii do for &s in face {
		delete(s.glyphs, f.allocator)
		s = {}
	}
	texts_clear(f)
	for _, &shape in f.shapes do shape_destroy(&shape, f.allocator)
	clear(&f.shapes)
	for _, texture in f.patterns do f.doc.host.texture_destroy(f.doc.host.data, texture)
	clear(&f.patterns)
}

@(private = "file")
texts_clear :: proc(f: ^Fonts) {
	for &m in f.text {
		for key, s in m {
			delete(key, f.allocator)
			delete(s.glyphs, f.allocator)
		}
		clear(&m)
	}
	f.text_count = 0
}

// Shapes a text or takes it from the cache. Borrowed until the next call.
@(private)
fonts_shape :: proc(f: ^Fonts, face: Font_Face, text: string) -> Shaped {
	if len(text) == 1 && text[0] < 128 {
		s := &f.ascii[face][text[0]]
		if s.glyphs == nil do s^ = shape_now(f, face, text)
		return s^
	}
	if s, ok := f.text[face][text]; ok do return s
	if f.text_count >= MAX_CACHED_TEXTS do texts_clear(f)
	s := shape_now(f, face, text)
	f.text[face][strings.clone(text, f.allocator)] = s
	f.text_count += 1
	return s
}

@(private = "file")
shape_now :: proc(f: ^Fonts, face: Font_Face, text: string) -> Shaped {
	host := &f.doc.host
	run := host.shape(host.data, f.faces[face], base.string_to_utf16(text, context.temp_allocator), f.allocator)
	return {run.glyphs, run.width}
}

@(private)
fonts_custom_shape :: proc(f: ^Fonts, code: rune, width: int) -> ^Glyph_Shape {
	key := Shape_Key{code, u8(width)}
	if shape, ok := &f.shapes[key]; ok do return shape
	f.shapes[key] = shape_create(code, {f.cell.x * width, f.cell.y}, {f.character.x * width, f.character.y}, f.options.size, f.scale, f.allocator)
	return &f.shapes[key]
}

// A white texture of the size of the cell with the dots of the pattern. `column` and `row` keep patterns continuous.
@(private)
fonts_pattern_texture :: proc(f: ^Fonts, pattern: Glyph_Pattern, width, column, row: int) -> gfx.Texture {
	key := Pattern_Key{pattern, f.cell.x * width, {column * f.cell.x % 2, row * f.cell.y % 2}}
	if texture, ok := f.patterns[key]; ok do return texture
	pixels := pattern_pixels(pattern, key.width, f.cell.y, key.shift, context.temp_allocator)
	texture := f.doc.host.texture_create(f.doc.host.data, key.width, f.cell.y, pixels)
	f.patterns[key] = texture
	return texture
}

// The rune of a text of exactly one rune.
@(private)
only_rune :: proc(text: string) -> (r: rune, ok: bool) {
	if len(text) == 0 do return
	size: int
	r, size = utf8.decode_rune_in_string(text)
	return r, size == len(text)
}
