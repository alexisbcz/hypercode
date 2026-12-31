// DirectWrite, declared here because Odin's bindings do not have it. Order of the methods from the Windows headers (dwrite.h to dwrite_3.h);
// methods that nobody calls are plain pointers. IDWriteFactory5 is in Windows 10 1709 and later.
//
// Where a header overloads a method, the compiler of Microsoft puts the overloads in reverse order into the table, and other headers do not
// agree about it: such methods must not be called without a look at the real table. They are plain pointers here.
#+private
package gfx
import win "core:sys/windows"
foreign import dwrite "system:Dwrite.lib"
@(default_calling_convention = "system")
foreign dwrite {
	DWriteCreateFactory :: proc(type: i32, riid: ^GUID, factory: ^rawptr) -> HRESULT ---
}
DWRITE_FACTORY_TYPE_SHARED :: 0
DWRITE_E_NOCOLOR :: HRESULT(-2003283956) // 0x8898500C
DWRITE_FONT_SIMULATIONS_BOLD :: 1
DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC :: 5
DWRITE_MEASURING_MODE_NATURAL :: 0
DWRITE_GRID_FIT_MODE_DISABLED :: 1
DWRITE_TEXT_ANTIALIAS_MODE_GRAYSCALE :: 1
DWRITE_TEXTURE_ALIASED_1x1 :: 0
DWRITE_FONT_STYLE_NORMAL :: 0
DWRITE_FONT_STRETCH_NORMAL :: 5
DWRITE_INFORMATIONAL_STRING_FULL_NAME :: 16
DWRITE_INFORMATIONAL_STRING_POSTSCRIPT_NAME :: 17
DWRITE_GLYPH_IMAGE_FORMATS_PNG :: 0x10
DWRITE_FONT_METRICS :: struct {
	designUnitsPerEm, ascent, descent: u16,
	lineGap:                           i16,
	capHeight, xHeight:                u16,
	underlinePosition:                 i16,
	underlineThickness:                u16,
	strikethroughPosition:             i16,
	strikethroughThickness:            u16,
}
DWRITE_GLYPH_OFFSET :: struct { advance, ascender: f32 }
DWRITE_GLYPH_RUN :: struct {
	face:       ^IDWriteFontFace,
	em_size:    f32,
	count:      u32,
	glyphs:     [^]u16,
	advances:   [^]f32,
	offsets:    [^]DWRITE_GLYPH_OFFSET,
	sideways:   BOOL,
	bidi_level: u32,
}
DWRITE_MATRIX :: struct { m11, m12, m21, m22, dx, dy: f32 }
DWRITE_SCRIPT_ANALYSIS :: struct { script: u16, shapes: u32 }
DWRITE_FONT_FEATURE :: struct { tag, parameter: u32 }
DWRITE_TYPOGRAPHIC_FEATURES :: struct { features: [^]DWRITE_FONT_FEATURE, count: u32 }
DWRITE_SHAPING_TEXT_PROPERTIES :: distinct u16
DWRITE_SHAPING_GLYPH_PROPERTIES :: distinct u16
DWRITE_COLOR_GLYPH_RUN :: struct {
	run:         DWRITE_GLYPH_RUN,
	description: rawptr,
	x, y:        f32,
	color:       [4]f32,
	palette:     u16, // 0xFFFF: the color of the text
}
DWRITE_FONT_AXIS_VALUE :: struct { tag: u32, value: f32 }
DWRITE_FONT_AXIS_RANGE :: struct { tag: u32, lo, hi: f32 }
DWRITE_GLYPH_IMAGE_DATA :: struct {
	data:                                                       [^]u8,
	size, unique_id, pixels_per_em:                             u32,
	pixel_size:                                                 [2]u32,
	left_origin, right_origin, top_origin, bottom_origin:       POINT, // of the horizontal and of the vertical line
}
#assert(size_of(DWRITE_FONT_METRICS) == 20)
#assert(size_of(DWRITE_GLYPH_RUN) == 48)
#assert(size_of(DWRITE_SCRIPT_ANALYSIS) == 8)
#assert(size_of(DWRITE_TYPOGRAPHIC_FEATURES) == 16)
#assert(size_of(DWRITE_COLOR_GLYPH_RUN) == 88)
#assert(size_of(DWRITE_GLYPH_IMAGE_DATA) == 64)
IDWriteFontFile :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteFontFile_Vtbl }
IDWriteFontFile_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetReferenceKey, GetLoader: rawptr,
	Analyze: proc "system" (this: ^IDWriteFontFile, supported: ^BOOL, file_type: ^i32, face_type: ^i32, faces: ^u32) -> HRESULT,
}
#assert(size_of(IDWriteFontFile_Vtbl) == 6 * size_of(rawptr))

IDWriteLocalizedStrings :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteLocalizedStrings_Vtbl }
IDWriteLocalizedStrings_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetCount: proc "system" (this: ^IDWriteLocalizedStrings) -> u32,
	FindLocaleName: proc "system" (this: ^IDWriteLocalizedStrings, locale: cstring16, index: ^u32, exists: ^BOOL) -> HRESULT,
	GetLocaleNameLength, GetLocaleName: rawptr,
	GetStringLength: proc "system" (this: ^IDWriteLocalizedStrings, index: u32, length: ^u32) -> HRESULT,
	GetString: proc "system" (this: ^IDWriteLocalizedStrings, index: u32, buffer: [^]u16, size: u32) -> HRESULT,
}
#assert(size_of(IDWriteLocalizedStrings_Vtbl) == 9 * size_of(rawptr))

IDWriteFontFace :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteFontFace_Vtbl }
IDWriteFontFace_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetType: proc "system" (this: ^IDWriteFontFace) -> i32,
	GetFiles: proc "system" (this: ^IDWriteFontFace, count: ^u32, files: [^]^IDWriteFontFile) -> HRESULT,
	GetIndex: proc "system" (this: ^IDWriteFontFace) -> u32,
	GetSimulations: proc "system" (this: ^IDWriteFontFace) -> u32,
	IsSymbolFont: rawptr,
	GetMetrics: proc "system" (this: ^IDWriteFontFace, metrics: ^DWRITE_FONT_METRICS),
	GetGlyphCount, GetDesignGlyphMetrics: rawptr,
	GetGlyphIndices: proc "system" (this: ^IDWriteFontFace, code_points: [^]u32, count: u32, glyphs: [^]u16) -> HRESULT,
	TryGetFontTable, ReleaseFontTable, GetGlyphRunOutline, GetRecommendedRenderingMode, GetGdiCompatibleMetrics,
	GetGdiCompatibleGlyphMetrics: rawptr,
}
#assert(size_of(IDWriteFontFace_Vtbl) == 18 * size_of(rawptr))

IDWriteFontFace1 :: struct #raw_union { #subtype IDWriteFontFace: IDWriteFontFace, using vtable: ^IDWriteFontFace1_Vtbl }
IDWriteFontFace1_Vtbl :: struct {
	using IDWriteFontFace_Vtbl: IDWriteFontFace_Vtbl,
	GetMetrics_1, GetGdiCompatibleMetrics_1, GetCaretMetrics, GetUnicodeRanges: rawptr,
	IsMonospacedFont: proc "system" (this: ^IDWriteFontFace1) -> BOOL,
	GetDesignGlyphAdvances, GetGdiCompatibleGlyphAdvances, GetKerningPairAdjustments, HasKerningPairs, GetRecommendedRenderingMode_1,
	GetVerticalGlyphVariants, HasVerticalGlyphVariants: rawptr,
}
#assert(size_of(IDWriteFontFace1_Vtbl) == 30 * size_of(rawptr))

IDWriteFontFace2 :: struct #raw_union { #subtype IDWriteFontFace1: IDWriteFontFace1, using vtable: ^IDWriteFontFace2_Vtbl }
IDWriteFontFace2_Vtbl :: struct {
	using IDWriteFontFace1_Vtbl: IDWriteFontFace1_Vtbl,
	IsColorFont: proc "system" (this: ^IDWriteFontFace2) -> BOOL,
	GetColorPaletteCount, GetPaletteEntryCount, GetPaletteEntries, GetRecommendedRenderingMode_2: rawptr,
}
#assert(size_of(IDWriteFontFace2_Vtbl) == 35 * size_of(rawptr))

IDWriteFontFace3 :: struct #raw_union { #subtype IDWriteFontFace2: IDWriteFontFace2, using vtable: ^IDWriteFontFace3_Vtbl }
IDWriteFontFace3_Vtbl :: struct {
	using IDWriteFontFace2_Vtbl: IDWriteFontFace2_Vtbl,
	GetFontFaceReference, GetPanose: rawptr,
	GetWeight: proc "system" (this: ^IDWriteFontFace3) -> i32,
	GetStretch: proc "system" (this: ^IDWriteFontFace3) -> i32,
	GetStyle: proc "system" (this: ^IDWriteFontFace3) -> i32,
	GetFamilyNames: proc "system" (this: ^IDWriteFontFace3, names: ^^IDWriteLocalizedStrings) -> HRESULT,
	GetFaceNames: rawptr,
	GetInformationalStrings: proc "system" (this: ^IDWriteFontFace3, id: i32, strings: ^^IDWriteLocalizedStrings, exists: ^BOOL) -> HRESULT,
	HasCharacter, GetRecommendedRenderingMode_3, IsCharacterLocal, IsGlyphLocal, AreCharactersLocal, AreGlyphsLocal: rawptr,
}
#assert(size_of(IDWriteFontFace3_Vtbl) == 49 * size_of(rawptr))

IDWriteFontFace4 :: struct #raw_union { #subtype IDWriteFontFace3: IDWriteFontFace3, using vtable: ^IDWriteFontFace4_Vtbl }
IDWriteFontFace4_Vtbl :: struct {
	using IDWriteFontFace3_Vtbl: IDWriteFontFace3_Vtbl,
	GetGlyphImageFormats_, GetGlyphImageFormats: rawptr,
	GetGlyphImageData: proc "system" (this: ^IDWriteFontFace4, glyph: u16, pixels_per_em: u32, format: u32, data: ^DWRITE_GLYPH_IMAGE_DATA, ctx: ^rawptr) -> HRESULT,
	ReleaseGlyphImageData: proc "system" (this: ^IDWriteFontFace4, ctx: rawptr),
}
#assert(size_of(IDWriteFontFace4_Vtbl) == 53 * size_of(rawptr))

IDWriteFontFace5 :: struct #raw_union { #subtype IDWriteFontFace4: IDWriteFontFace4, using vtable: ^IDWriteFontFace5_Vtbl }
IDWriteFontFace5_Vtbl :: struct {
	using IDWriteFontFace4_Vtbl: IDWriteFontFace4_Vtbl,
	GetFontAxisValueCount: proc "system" (this: ^IDWriteFontFace5) -> u32,
	GetFontAxisValues: proc "system" (this: ^IDWriteFontFace5, values: [^]DWRITE_FONT_AXIS_VALUE, count: u32) -> HRESULT,
	HasVariations: proc "system" (this: ^IDWriteFontFace5) -> BOOL,
	GetFontResource: proc "system" (this: ^IDWriteFontFace5, resource: ^^IDWriteFontResource) -> HRESULT,
	Equals: proc "system" (this: ^IDWriteFontFace5, face: ^IDWriteFontFace) -> BOOL,
}
#assert(size_of(IDWriteFontFace5_Vtbl) == 58 * size_of(rawptr))

IDWriteFontResource :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteFontResource_Vtbl }
IDWriteFontResource_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetFontFile, GetFontFaceIndex: rawptr,
	GetFontAxisCount: proc "system" (this: ^IDWriteFontResource) -> u32,
	GetDefaultFontAxisValues: rawptr,
	GetFontAxisRanges: proc "system" (this: ^IDWriteFontResource, ranges: [^]DWRITE_FONT_AXIS_RANGE, count: u32) -> HRESULT,
	GetFontAxisAttributes, GetAxisNames, GetAxisValueNameCount, GetAxisValueNames, HasVariations: rawptr,
	CreateFontFace: proc "system" (this: ^IDWriteFontResource, simulations: u32, values: [^]DWRITE_FONT_AXIS_VALUE, count: u32, face: ^^IDWriteFontFace5) -> HRESULT,
	CreateFontFaceReference: rawptr,
}
#assert(size_of(IDWriteFontResource_Vtbl) == 15 * size_of(rawptr))

IDWriteFont :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteFont_Vtbl }
IDWriteFont_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetFontFamily: rawptr,
	GetWeight: proc "system" (this: ^IDWriteFont) -> i32,
	GetStretch: proc "system" (this: ^IDWriteFont) -> i32,
	GetStyle: proc "system" (this: ^IDWriteFont) -> i32,
	IsSymbolFont, GetFaceNames: rawptr,
	GetInformationalStrings: proc "system" (this: ^IDWriteFont, id: i32, strings: ^^IDWriteLocalizedStrings, exists: ^BOOL) -> HRESULT,
	GetSimulations: proc "system" (this: ^IDWriteFont) -> u32,
	GetMetrics, HasCharacter: rawptr,
	CreateFontFace: proc "system" (this: ^IDWriteFont, face: ^^IDWriteFontFace) -> HRESULT,
}
#assert(size_of(IDWriteFont_Vtbl) == 14 * size_of(rawptr))

IDWriteFontList :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteFontList_Vtbl }
IDWriteFontList_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetFontCollection: rawptr,
	GetFontCount: proc "system" (this: ^IDWriteFontList) -> u32,
	GetFont: proc "system" (this: ^IDWriteFontList, index: u32, font: ^^IDWriteFont) -> HRESULT,
}
#assert(size_of(IDWriteFontList_Vtbl) == 6 * size_of(rawptr))

IDWriteFontFamily :: struct #raw_union { #subtype IDWriteFontList: IDWriteFontList, using vtable: ^IDWriteFontFamily_Vtbl }
IDWriteFontFamily_Vtbl :: struct {
	using IDWriteFontList_Vtbl: IDWriteFontList_Vtbl,
	GetFamilyNames: proc "system" (this: ^IDWriteFontFamily, names: ^^IDWriteLocalizedStrings) -> HRESULT,
	GetFirstMatchingFont, GetMatchingFonts: rawptr,
}
#assert(size_of(IDWriteFontFamily_Vtbl) == 9 * size_of(rawptr))

IDWriteFontCollection :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteFontCollection_Vtbl }
IDWriteFontCollection_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetFontFamilyCount: proc "system" (this: ^IDWriteFontCollection) -> u32,
	GetFontFamily: proc "system" (this: ^IDWriteFontCollection, index: u32, family: ^^IDWriteFontFamily) -> HRESULT,
	FindFamilyName: proc "system" (this: ^IDWriteFontCollection, name: cstring16, index: ^u32, exists: ^BOOL) -> HRESULT,
	GetFontFromFontFace: rawptr,
}
#assert(size_of(IDWriteFontCollection_Vtbl) == 7 * size_of(rawptr))

IDWriteTextAnalysisSource :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteTextAnalysisSource_Vtbl }
IDWriteTextAnalysisSource_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetTextAtPosition: proc "system" (this: ^IDWriteTextAnalysisSource, position: u32, text: ^[^]u16, length: ^u32) -> HRESULT,
	GetTextBeforePosition: proc "system" (this: ^IDWriteTextAnalysisSource, position: u32, text: ^[^]u16, length: ^u32) -> HRESULT,
	GetParagraphReadingDirection: proc "system" (this: ^IDWriteTextAnalysisSource) -> i32,
	GetLocaleName: proc "system" (this: ^IDWriteTextAnalysisSource, position: u32, length: ^u32, name: ^cstring16) -> HRESULT,
	GetNumberSubstitution: proc "system" (this: ^IDWriteTextAnalysisSource, position: u32, length: ^u32, substitution: ^^IUnknown) -> HRESULT,
}
#assert(size_of(IDWriteTextAnalysisSource_Vtbl) == 8 * size_of(rawptr))

IDWriteTextAnalysisSink :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteTextAnalysisSink_Vtbl }
IDWriteTextAnalysisSink_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	SetScriptAnalysis: proc "system" (this: ^IDWriteTextAnalysisSink, position, length: u32, analysis: ^DWRITE_SCRIPT_ANALYSIS) -> HRESULT,
	SetLineBreakpoints: proc "system" (this: ^IDWriteTextAnalysisSink, position, length: u32, breakpoints: [^]u8) -> HRESULT,
	SetBidiLevel: proc "system" (this: ^IDWriteTextAnalysisSink, position, length: u32, explicit_level, resolved_level: u8) -> HRESULT,
	SetNumberSubstitution: proc "system" (this: ^IDWriteTextAnalysisSink, position, length: u32, substitution: ^IUnknown) -> HRESULT,
}
#assert(size_of(IDWriteTextAnalysisSink_Vtbl) == 7 * size_of(rawptr))

IDWriteTextAnalyzer :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteTextAnalyzer_Vtbl }
IDWriteTextAnalyzer_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	AnalyzeScript: proc "system" (this: ^IDWriteTextAnalyzer, source: ^IDWriteTextAnalysisSource, position, length: u32, sink: ^IDWriteTextAnalysisSink) -> HRESULT,
	AnalyzeBidi: proc "system" (this: ^IDWriteTextAnalyzer, source: ^IDWriteTextAnalysisSource, position, length: u32, sink: ^IDWriteTextAnalysisSink) -> HRESULT,
	AnalyzeNumberSubstitution, AnalyzeLineBreakpoints: rawptr,
	GetGlyphs: proc "system" (
		this: ^IDWriteTextAnalyzer, text: [^]u16, length: u32, face: ^IDWriteFontFace, sideways, right_to_left: BOOL, script: ^DWRITE_SCRIPT_ANALYSIS, locale: cstring16,
		substitution: ^IUnknown, features: [^]^DWRITE_TYPOGRAPHIC_FEATURES, feature_lengths: [^]u32, feature_ranges: u32, max_glyphs: u32,
		clusters: [^]u16, text_properties: [^]DWRITE_SHAPING_TEXT_PROPERTIES, glyphs: [^]u16, glyph_properties: [^]DWRITE_SHAPING_GLYPH_PROPERTIES,
		glyph_count: ^u32,
	) -> HRESULT,
	GetGlyphPlacements: proc "system" (
		this: ^IDWriteTextAnalyzer, text: [^]u16, clusters: [^]u16, text_properties: [^]DWRITE_SHAPING_TEXT_PROPERTIES, length: u32, glyphs: [^]u16,
		glyph_properties: [^]DWRITE_SHAPING_GLYPH_PROPERTIES, glyph_count: u32, face: ^IDWriteFontFace, em_size: f32, sideways, right_to_left: BOOL,
		script: ^DWRITE_SCRIPT_ANALYSIS, locale: cstring16, features: [^]^DWRITE_TYPOGRAPHIC_FEATURES, feature_lengths: [^]u32, feature_ranges: u32,
		advances: [^]f32, offsets: [^]DWRITE_GLYPH_OFFSET,
	) -> HRESULT,
	GetGdiCompatibleGlyphPlacements: rawptr,
}
#assert(size_of(IDWriteTextAnalyzer_Vtbl) == 10 * size_of(rawptr))

IDWriteGlyphRunAnalysis :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteGlyphRunAnalysis_Vtbl }
IDWriteGlyphRunAnalysis_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetAlphaTextureBounds: proc "system" (this: ^IDWriteGlyphRunAnalysis, type: i32, bounds: ^RECT) -> HRESULT,
	CreateAlphaTexture: proc "system" (this: ^IDWriteGlyphRunAnalysis, type: i32, bounds: ^RECT, values: [^]u8, size: u32) -> HRESULT,
	GetAlphaBlendParams: rawptr,
}
#assert(size_of(IDWriteGlyphRunAnalysis_Vtbl) == 6 * size_of(rawptr))

IDWriteColorGlyphRunEnumerator :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteColorGlyphRunEnumerator_Vtbl }
IDWriteColorGlyphRunEnumerator_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	MoveNext: proc "system" (this: ^IDWriteColorGlyphRunEnumerator, has_run: ^BOOL) -> HRESULT,
	GetCurrentRun: proc "system" (this: ^IDWriteColorGlyphRunEnumerator, run: ^^DWRITE_COLOR_GLYPH_RUN) -> HRESULT,
}
#assert(size_of(IDWriteColorGlyphRunEnumerator_Vtbl) == 5 * size_of(rawptr))

IDWriteFontFallback :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteFontFallback_Vtbl }
IDWriteFontFallback_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	MapCharacters: proc "system" (
		this: ^IDWriteFontFallback, source: ^IDWriteTextAnalysisSource, position, length: u32, collection: ^IDWriteFontCollection, family: cstring16,
		weight, style, stretch: i32, mapped_length: ^u32, font: ^^IDWriteFont, scale: ^f32,
	) -> HRESULT,
}
#assert(size_of(IDWriteFontFallback_Vtbl) == 4 * size_of(rawptr))

IDWriteFontFileLoader :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteFontFileLoader_Vtbl }
IDWriteFontFileLoader_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	CreateStreamFromKey: rawptr,
}
#assert(size_of(IDWriteFontFileLoader_Vtbl) == 4 * size_of(rawptr))

IDWriteInMemoryFontFileLoader :: struct #raw_union { #subtype IDWriteFontFileLoader: IDWriteFontFileLoader, using vtable: ^IDWriteInMemoryFontFileLoader_Vtbl }
IDWriteInMemoryFontFileLoader_Vtbl :: struct {
	using IDWriteFontFileLoader_Vtbl: IDWriteFontFileLoader_Vtbl,
	CreateInMemoryFontFileReference: proc "system" (this: ^IDWriteInMemoryFontFileLoader, factory: ^IDWriteFactory, data: rawptr, size: u32, owner: ^IUnknown, file: ^^IDWriteFontFile) -> HRESULT,
	GetFileCount: rawptr,
}
#assert(size_of(IDWriteInMemoryFontFileLoader_Vtbl) == 6 * size_of(rawptr))

IDWriteFactory :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDWriteFactory_Vtbl }
IDWriteFactory_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetSystemFontCollection: proc "system" (this: ^IDWriteFactory, collection: ^^IDWriteFontCollection, check_for_updates: BOOL) -> HRESULT,
	CreateCustomFontCollection, RegisterFontCollectionLoader, UnregisterFontCollectionLoader, CreateFontFileReference,
	CreateCustomFontFileReference: rawptr,
	CreateFontFace: proc "system" (this: ^IDWriteFactory, face_type: i32, file_count: u32, files: [^]^IDWriteFontFile, index: u32, simulations: u32, face: ^^IDWriteFontFace) -> HRESULT,
	CreateRenderingParams, CreateMonitorRenderingParams, CreateCustomRenderingParams: rawptr,
	RegisterFontFileLoader: proc "system" (this: ^IDWriteFactory, loader: ^IDWriteFontFileLoader) -> HRESULT,
	UnregisterFontFileLoader: proc "system" (this: ^IDWriteFactory, loader: ^IDWriteFontFileLoader) -> HRESULT,
	CreateTextFormat, CreateTypography, GetGdiInterop, CreateTextLayout, CreateGdiCompatibleTextLayout, CreateEllipsisTrimmingSign: rawptr,
	CreateTextAnalyzer: proc "system" (this: ^IDWriteFactory, analyzer: ^^IDWriteTextAnalyzer) -> HRESULT,
	CreateNumberSubstitution, CreateGlyphRunAnalysis: rawptr,
}
#assert(size_of(IDWriteFactory_Vtbl) == 24 * size_of(rawptr))

IDWriteFactory1 :: struct #raw_union { #subtype IDWriteFactory: IDWriteFactory, using vtable: ^IDWriteFactory1_Vtbl }
IDWriteFactory1_Vtbl :: struct {
	using IDWriteFactory_Vtbl: IDWriteFactory_Vtbl,
	GetEudcFontCollection, CreateCustomRenderingParams_1: rawptr,
}
#assert(size_of(IDWriteFactory1_Vtbl) == 26 * size_of(rawptr))

IDWriteFactory2 :: struct #raw_union { #subtype IDWriteFactory1: IDWriteFactory1, using vtable: ^IDWriteFactory2_Vtbl }
IDWriteFactory2_Vtbl :: struct {
	using IDWriteFactory1_Vtbl: IDWriteFactory1_Vtbl,
	GetSystemFontFallback: proc "system" (this: ^IDWriteFactory2, fallback: ^^IDWriteFontFallback) -> HRESULT,
	CreateFontFallbackBuilder: rawptr,
	TranslateColorGlyphRun: proc "system" (this: ^IDWriteFactory2, x, y: f32, run: ^DWRITE_GLYPH_RUN, description: rawptr, measuring_mode: i32, transform: ^DWRITE_MATRIX, palette: u32, layers: ^^IDWriteColorGlyphRunEnumerator) -> HRESULT,
	CreateCustomRenderingParams_2: rawptr,
	CreateGlyphRunAnalysis_2: proc "system" (this: ^IDWriteFactory2, run: ^DWRITE_GLYPH_RUN, transform: ^DWRITE_MATRIX, rendering_mode, measuring_mode, grid_fit, antialias: i32, x, y: f32, analysis: ^^IDWriteGlyphRunAnalysis) -> HRESULT,
}
#assert(size_of(IDWriteFactory2_Vtbl) == 31 * size_of(rawptr))

IDWriteFactory3 :: struct #raw_union { #subtype IDWriteFactory2: IDWriteFactory2, using vtable: ^IDWriteFactory3_Vtbl }
IDWriteFactory3_Vtbl :: struct {
	using IDWriteFactory2_Vtbl: IDWriteFactory2_Vtbl,
	CreateGlyphRunAnalysis_3, CreateCustomRenderingParams_3, CreateFontFaceReference_, CreateFontFaceReference, GetSystemFontSet,
	CreateFontSetBuilder, CreateFontCollectionFromFontSet, GetSystemFontCollection_3, GetFontDownloadQueue: rawptr,
}
#assert(size_of(IDWriteFactory3_Vtbl) == 40 * size_of(rawptr))

IDWriteFactory4 :: struct #raw_union { #subtype IDWriteFactory3: IDWriteFactory3, using vtable: ^IDWriteFactory4_Vtbl }
IDWriteFactory4_Vtbl :: struct {
	using IDWriteFactory3_Vtbl: IDWriteFactory3_Vtbl,
	TranslateColorGlyphRun_4, ComputeGlyphOrigins_, ComputeGlyphOrigins: rawptr,
}
#assert(size_of(IDWriteFactory4_Vtbl) == 43 * size_of(rawptr))

IDWriteFactory5 :: struct #raw_union { #subtype IDWriteFactory4: IDWriteFactory4, using vtable: ^IDWriteFactory5_Vtbl }
IDWriteFactory5_Vtbl :: struct {
	using IDWriteFactory4_Vtbl: IDWriteFactory4_Vtbl,
	CreateFontSetBuilder_5: rawptr,
	CreateInMemoryFontFileLoader: proc "system" (this: ^IDWriteFactory5, loader: ^^IDWriteInMemoryFontFileLoader) -> HRESULT,
	CreateHttpFontFileLoader, AnalyzeContainerType, UnpackFontFile: rawptr,
}
#assert(size_of(IDWriteFactory5_Vtbl) == 48 * size_of(rawptr))

IID_IDWriteFactory5 := GUID{0x958db99a, 0xbe2a, 0x4f09, {0xaf, 0x7d, 0x65, 0x18, 0x98, 0x03, 0xd1, 0xd3}}
IID_IDWriteFontFace3 := GUID{0xd37d7598, 0x09be, 0x4222, {0xa2, 0x36, 0x20, 0x81, 0x34, 0x1c, 0xc1, 0xf2}}
IID_IDWriteFontFace4 := GUID{0x27f2a904, 0x4eb8, 0x441d, {0x96, 0x78, 0x05, 0x63, 0xf5, 0x3e, 0x3e, 0x2f}}
IID_IDWriteFontFace5 := GUID{0x98eff3a5, 0xb667, 0x479a, {0xb1, 0x45, 0xe2, 0xfa, 0x5b, 0x9f, 0xdc, 0x29}}
IID_IDWriteTextAnalysisSource := GUID{0x688e1a58, 0x5094, 0x47c8, {0xad, 0xc8, 0xfb, 0xce, 0xa6, 0x0a, 0xe9, 0x2b}}
IID_IDWriteTextAnalysisSink := GUID{0x5810cd44, 0x0ca0, 0x4701, {0xb3, 0xfa, 0xbe, 0xc5, 0x18, 0x2a, 0xe4, 0xf6}}
