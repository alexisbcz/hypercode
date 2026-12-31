// The parts of FreeType, HarfBuzz and fontconfig that text_linux.odin and color_glyph_linux.odin use. All three keep a stable C interface;
// the structs below are the public heads of the real ones.
#+private
package gfx

import "core:c"

foreign import freetype "system:freetype"
foreign import harfbuzz "system:harfbuzz"
foreign import fontconfig "system:fontconfig"

// ---- FreeType

FT_Library :: distinct rawptr
FT_Vector :: struct { x, y: c.long }
FT_Matrix :: struct { xx, xy, yx, yy: c.long } // 16.16
FT_BBox :: struct { x_min, y_min, x_max, y_max: c.long }
FT_Generic :: struct { data, finalizer: rawptr }
FT_Bitmap :: struct {
	rows, width: u32,
	pitch:       i32,
	buffer:      [^]u8,
	num_grays:   u16,
	pixel_mode, palette_mode: u8,
	palette:     rawptr,
}
FT_Outline :: struct {
	n_contours, n_points: u16,
	points:               [^]FT_Vector,
	tags:                 [^]u8,
	contours:             [^]u16,
	flags:                i32,
}
FT_Bitmap_Size :: struct { height, width: i16, size, x_ppem, y_ppem: c.long }
FT_Glyph_Metrics :: struct { width, height, hori_x, hori_y, hori_advance, vert_x, vert_y, vert_advance: c.long }
FT_Glyph_Slot :: struct {
	library:      FT_Library,
	face, next:   rawptr,
	glyph_index:  u32,
	generic:      FT_Generic,
	metrics:      FT_Glyph_Metrics,
	linear_hori_advance, linear_vert_advance: c.long,
	advance:      FT_Vector,
	format:       u32,
	bitmap:       FT_Bitmap,
	bitmap_left, bitmap_top: i32,
	outline:      FT_Outline,
}
FT_Face_Rec :: struct {
	num_faces, face_index, face_flags, style_flags, num_glyphs: c.long,
	family_name, style_name: cstring,
	num_fixed_sizes: i32,
	available_sizes: [^]FT_Bitmap_Size,
	num_charmaps:    i32,
	charmaps:        rawptr,
	generic:         FT_Generic,
	bbox:            FT_BBox,
	units_per_em:    u16,
	ascender, descender, height, max_advance_width, max_advance_height, underline_position, underline_thickness: i16,
	glyph:           ^FT_Glyph_Slot,
	size, charmap:   rawptr,
}
FT_Face :: ^FT_Face_Rec

FT_FACE_FLAG_SCALABLE :: 1 << 0
FT_LOAD_NO_HINTING :: i32(1 << 1)
FT_LOAD_NO_BITMAP :: i32(1 << 3)
FT_LOAD_NO_AUTOHINT :: i32(1 << 15)
FT_LOAD_COLOR :: i32(1 << 20)
FT_LOAD_TARGET_LIGHT :: i32(1 << 16)
FT_GLYPH_FORMAT_OUTLINE :: u32('o') << 24 | u32('u') << 16 | u32('t') << 8 | u32('l')
FT_PIXEL_MODE_MONO :: 1
FT_PIXEL_MODE_GRAY :: 2
FT_PIXEL_MODE_BGRA :: 7
FT_OUTLINE_EVEN_ODD_FILL :: 2

@(default_calling_convention = "c")
foreign freetype {
	FT_Init_FreeType :: proc(library: ^FT_Library) -> i32 ---
	FT_New_Memory_Face :: proc(library: FT_Library, data: [^]u8, size, index: c.long, face: ^FT_Face) -> i32 ---
	FT_Done_Face :: proc(face: FT_Face) -> i32 ---
	FT_Set_Char_Size :: proc(face: FT_Face, width, height: c.long, horizontal_dpi, vertical_dpi: u32) -> i32 ---
	FT_Select_Size :: proc(face: FT_Face, strike: i32) -> i32 ---
	FT_Load_Glyph :: proc(face: FT_Face, glyph: u32, flags: i32) -> i32 ---
	FT_Set_Var_Design_Coordinates :: proc(face: FT_Face, count: u32, coordinates: [^]c.long) -> i32 ---
	FT_Outline_Translate :: proc(outline: ^FT_Outline, x, y: c.long) ---
	FT_Outline_Transform :: proc(outline: ^FT_Outline, m: ^FT_Matrix) ---
	FT_Outline_Embolden :: proc(outline: ^FT_Outline, strength: c.long) -> i32 ---
	FT_Outline_Get_CBox :: proc(outline: ^FT_Outline, box: ^FT_BBox) ---
	FT_Outline_Get_Bitmap :: proc(library: FT_Library, outline: ^FT_Outline, bitmap: ^FT_Bitmap) -> i32 ---
}

// ---- HarfBuzz

hb_blob_t :: struct {}
hb_face_t :: struct {}
hb_font_t :: struct {}
hb_buffer_t :: struct {}
hb_paint_funcs_t :: struct {}
hb_color_line_t :: struct {
	data:      rawptr,
	get_stops: proc "c" (line: ^hb_color_line_t, data: rawptr, start: u32, count: ^u32, stops: [^]hb_color_stop_t, user: rawptr) -> u32,
	get_stops_user: rawptr,
	get_extend: proc "c" (line: ^hb_color_line_t, data, user: rawptr) -> i32,
	get_extend_user: rawptr,
	reserved: [8]rawptr,
}
hb_color_stop_t :: struct { offset: f32, is_foreground: b32, color: u32 } // color: B G R A from the highest byte
hb_script_t :: distinct u32
hb_feature_t :: struct { tag, value, start, end: u32 }
hb_glyph_info_t :: struct { codepoint, mask, cluster: u32, _: [2]u32 }
hb_glyph_position_t :: struct { x_advance, y_advance, x_offset, y_offset: i32, _: u32 }
hb_glyph_extents_t :: struct { x_bearing, y_bearing, width, height: i32 }
hb_ot_var_axis_info_t :: struct {
	axis_index, tag, name_id, flags: u32,
	min_value, default_value, max_value: f32,
	_: u32,
}

HB_DIRECTION_LTR :: i32(4)
HB_DIRECTION_RTL :: i32(5)
HB_MEMORY_MODE_DUPLICATE :: i32(0)
HB_FEATURE_GLOBAL_END :: max(u32)

@(default_calling_convention = "c")
foreign harfbuzz {
	hb_blob_create :: proc(data: [^]u8, length: u32, mode: i32, user: rawptr, destroy: rawptr) -> ^hb_blob_t ---
	hb_blob_create_from_file_or_fail :: proc(name: cstring) -> ^hb_blob_t ---
	hb_blob_get_data :: proc(blob: ^hb_blob_t, length: ^u32) -> [^]u8 ---
	hb_blob_destroy :: proc(blob: ^hb_blob_t) ---
	hb_face_create :: proc(blob: ^hb_blob_t, index: u32) -> ^hb_face_t ---
	hb_face_count :: proc(blob: ^hb_blob_t) -> u32 ---
	hb_face_get_upem :: proc(face: ^hb_face_t) -> u32 ---
	hb_font_create :: proc(face: ^hb_face_t) -> ^hb_font_t ---
	hb_font_set_scale :: proc(font: ^hb_font_t, x, y: i32) ---
	hb_font_set_var_coords_design :: proc(font: ^hb_font_t, coordinates: [^]f32, count: u32) ---
	hb_font_get_nominal_glyph :: proc(font: ^hb_font_t, unicode: u32, glyph: ^u32) -> b32 ---
	hb_font_get_glyph_extents :: proc(font: ^hb_font_t, glyph: u32, extents: ^hb_glyph_extents_t) -> b32 ---
	hb_ot_metrics_get_position :: proc(font: ^hb_font_t, tag: u32, position: ^i32) -> b32 ---
	hb_ot_var_get_axis_infos :: proc(face: ^hb_face_t, start: u32, count: ^u32, axes: [^]hb_ot_var_axis_info_t) -> u32 ---
	hb_ot_color_has_layers :: proc(face: ^hb_face_t) -> b32 ---
	hb_ot_color_has_paint :: proc(face: ^hb_face_t) -> b32 ---
	hb_ot_color_has_png :: proc(face: ^hb_face_t) -> b32 ---
	hb_buffer_create :: proc() -> ^hb_buffer_t ---
	hb_buffer_reset :: proc(buffer: ^hb_buffer_t) ---
	hb_buffer_add_utf16 :: proc(buffer: ^hb_buffer_t, text: [^]u16, text_length: i32, offset: u32, length: i32) ---
	hb_buffer_set_direction :: proc(buffer: ^hb_buffer_t, direction: i32) ---
	hb_buffer_set_script :: proc(buffer: ^hb_buffer_t, script: hb_script_t) ---
	hb_buffer_set_language :: proc(buffer: ^hb_buffer_t, language: rawptr) ---
	hb_buffer_get_glyph_infos :: proc(buffer: ^hb_buffer_t, length: ^u32) -> [^]hb_glyph_info_t ---
	hb_buffer_get_glyph_positions :: proc(buffer: ^hb_buffer_t, length: ^u32) -> [^]hb_glyph_position_t ---
	hb_language_get_default :: proc() -> rawptr ---
	hb_shape :: proc(font: ^hb_font_t, buffer: ^hb_buffer_t, features: [^]hb_feature_t, count: u32) ---
	hb_unicode_funcs_get_default :: proc() -> rawptr ---
	hb_unicode_general_category :: proc(funcs: rawptr, unicode: u32) -> i32 ---
	hb_unicode_script :: proc(funcs: rawptr, unicode: u32) -> hb_script_t ---

	hb_paint_funcs_create :: proc() -> ^hb_paint_funcs_t ---
	hb_paint_funcs_set_push_transform_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_paint_funcs_set_pop_transform_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_paint_funcs_set_push_clip_glyph_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_paint_funcs_set_push_clip_rectangle_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_paint_funcs_set_pop_clip_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_paint_funcs_set_color_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_paint_funcs_set_linear_gradient_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_paint_funcs_set_radial_gradient_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_paint_funcs_set_sweep_gradient_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_paint_funcs_set_push_group_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_paint_funcs_set_pop_group_func :: proc(funcs: ^hb_paint_funcs_t, call: rawptr, user, destroy: rawptr) ---
	hb_font_paint_glyph :: proc(font: ^hb_font_t, glyph: u32, funcs: ^hb_paint_funcs_t, data: rawptr, palette: u32, foreground: u32) ---
}

// ---- fontconfig

FcPattern :: struct {}
FcObjectSet :: struct {}
FcCharSet :: struct {}
FcRange :: struct {}
FcFontSet :: struct { nfont, sfont: i32, fonts: [^]^FcPattern }

FC_MATCH_PATTERN :: i32(0)
FC_FAMILY :: cstring("family")
FC_STYLE :: cstring("style")
FC_SLANT :: cstring("slant")
FC_WEIGHT :: cstring("weight")
FC_WIDTH :: cstring("width")
FC_FILE :: cstring("file")
FC_INDEX :: cstring("index")
FC_CHARSET :: cstring("charset")
FC_FULLNAME :: cstring("fullname")
FC_POSTSCRIPT_NAME :: cstring("postscriptname")
FC_VARIABLE :: cstring("variable")
FC_FONTFORMAT :: cstring("fontformat")
FC_HINT_STYLE :: cstring("hintstyle")
FC_HINTING :: cstring("hinting")
FC_WEIGHT_REGULAR_WIDTH :: 100

@(default_calling_convention = "c")
foreign fontconfig {
	FcInit :: proc() -> b32 ---
	FcPatternCreate :: proc() -> ^FcPattern ---
	FcPatternDestroy :: proc(p: ^FcPattern) ---
	FcPatternAddString :: proc(p: ^FcPattern, object, value: cstring) -> b32 ---
	FcPatternAddInteger :: proc(p: ^FcPattern, object: cstring, value: i32) -> b32 ---
	FcPatternGetString :: proc(p: ^FcPattern, object: cstring, n: i32, value: ^cstring) -> i32 ---
	FcPatternGetInteger :: proc(p: ^FcPattern, object: cstring, n: i32, value: ^i32) -> i32 ---
	FcPatternGetDouble :: proc(p: ^FcPattern, object: cstring, n: i32, value: ^f64) -> i32 ---
	FcPatternGetBool :: proc(p: ^FcPattern, object: cstring, n: i32, value: ^b32) -> i32 ---
	FcPatternGetCharSet :: proc(p: ^FcPattern, object: cstring, n: i32, value: ^^FcCharSet) -> i32 ---
	FcPatternGetRange :: proc(p: ^FcPattern, object: cstring, n: i32, value: ^^FcRange) -> i32 ---
	FcRangeGetDouble :: proc(range: ^FcRange, begin, end: ^f64) -> b32 ---
	FcCharSetHasChar :: proc(set: ^FcCharSet, unicode: u32) -> b32 ---
	FcConfigSubstitute :: proc(config: rawptr, p: ^FcPattern, kind: i32) -> b32 ---
	FcDefaultSubstitute :: proc(p: ^FcPattern) ---
	FcFontMatch :: proc(config: rawptr, p: ^FcPattern, result: ^i32) -> ^FcPattern ---
	FcFontSort :: proc(config: rawptr, p: ^FcPattern, trim: b32, charset: ^^FcCharSet, result: ^i32) -> ^FcFontSet ---
	FcFontList :: proc(config: rawptr, p: ^FcPattern, objects: ^FcObjectSet) -> ^FcFontSet ---
	FcObjectSetCreate :: proc() -> ^FcObjectSet ---
	FcObjectSetAdd :: proc(objects: ^FcObjectSet, object: cstring) -> b32 ---
	FcObjectSetDestroy :: proc(objects: ^FcObjectSet) ---
	FcFontSetDestroy :: proc(set: ^FcFontSet) ---
	FcWeightToOpenTypeDouble :: proc(weight: f64) -> f64 ---
	FcWeightFromOpenTypeDouble :: proc(weight: f64) -> f64 ---
}
