// Ported from vscode/src/vs/editor/common/config/fontInfo.ts and fontInfoFromSettings.ts (MIT)
package editor_common

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

import "hc:base"
import "hc:regex"

// Determined from empirical observations.
GOLDEN_LINE_HEIGHT_RATIO :: 1.5 when base.IS_MACINTOSH else 1.35
MINIMUM_LINE_HEIGHT :: 8

FONT_VARIATION_OFF :: "normal"
FONT_VARIATION_TRANSLATE :: "translate"

DEFAULT_WINDOWS_FONT_FAMILY :: "Consolas, 'Courier New', monospace"
DEFAULT_MAC_FONT_FAMILY :: "Menlo, Monaco, 'Courier New', monospace"
DEFAULT_LINUX_FONT_FAMILY :: "'Droid Sans Mono', monospace"

// EDITOR_FONT_DEFAULTS
EDITOR_FONT_DEFAULT_FAMILY :: DEFAULT_MAC_FONT_FAMILY when base.IS_MACINTOSH else DEFAULT_WINDOWS_FONT_FAMILY when base.IS_WINDOWS else DEFAULT_LINUX_FONT_FAMILY
EDITOR_FONT_DEFAULT_WEIGHT :: "normal"
EDITOR_FONT_DEFAULT_SIZE :: 12 when base.IS_MACINTOSH else 14
EDITOR_FONT_DEFAULT_LINE_HEIGHT :: 0
EDITOR_FONT_DEFAULT_LETTER_SPACING :: 0

// Change this whenever the fields of Font_Info change.
SERIALIZED_FONT_INFO_VERSION :: 2

// A plain value. Its strings are borrowed from the options it was made from; see bare_font_info_clone.
Bare_Font_Info :: struct {
	pixel_ratio:             f64,
	font_family:             string,
	font_weight:             string,
	font_size:               f64,
	font_feature_settings:   string,
	font_variation_settings: string,
	line_height:             int,
	letter_spacing:          f64,
}

Font_Info :: struct {
	using bare:                        Bare_Font_Info,
	version:                           int,
	is_trusted:                        bool,
	is_monospace:                      bool,
	typical_halfwidth_character_width: f64,
	typical_fullwidth_character_width: f64,
	can_use_halfwidth_rightwards_arrow: bool,
	space_width:                       f64,
	middot_width:                      f64,
	wsmiddot_width:                    f64,
	max_digit_width:                   f64,
}

// The variation settings are allocated from `allocator` if they translate a font weight, everything else is borrowed.
bare_font_info_create :: proc(
	font_family, font_weight: string,
	font_size: f64,
	font_feature_settings, font_variation_settings: string,
	line_height, letter_spacing, pixel_ratio: f64,
	ignore_editor_zoom: bool,
	allocator := context.allocator,
) -> Bare_Font_Info {
	height := line_height
	if height == 0 do height = GOLDEN_LINE_HEIGHT_RATIO * font_size
	else if height < MINIMUM_LINE_HEIGHT do height *= font_size // too small to be pixels: ems

	// Enforce integer, minimum constraints.
	height = max(math.floor(height + 0.5), MINIMUM_LINE_HEIGHT)
	zoom := 1 + (0 if ignore_editor_zoom else editor_zoom_get_zoom_level() * 0.1)

	weight := font_weight
	variations := font_variation_settings
	if variations == FONT_VARIATION_TRANSLATE {
		if weight == "normal" || weight == "bold" {
			variations = FONT_VARIATION_OFF
		} else {
			number, _ := strconv.parse_int(weight, 10)
			variations = fmt.aprintf("'wght' %d", number, allocator = allocator)
			weight = "normal"
		}
	}
	return {
		pixel_ratio = pixel_ratio,
		font_family = font_family,
		font_weight = weight,
		font_size = font_size * zoom,
		font_feature_settings = font_feature_settings,
		font_variation_settings = variations,
		line_height = int(height * zoom),
		letter_spacing = letter_spacing,
	}
}

create_bare_font_info_from_validated_settings :: proc(
	options: ^Computed_Editor_Options,
	pixel_ratio: f64,
	ignore_editor_zoom: bool,
	allocator := context.allocator,
) -> Bare_Font_Info {
	return bare_font_info_create(
		options.font_family,
		options.font_weight,
		options.font_size,
		options.font_ligatures,
		options.font_variations,
		options.line_height,
		options.letter_spacing,
		pixel_ratio,
		ignore_editor_zoom,
		allocator,
	)
}

// Only the font options of `raw` are read. All strings of the result come from `allocator` or are constants.
create_bare_font_info_from_raw_settings :: proc(
	raw: ^Editor_Options,
	pixel_ratio: f64,
	ignore_editor_zoom := false,
	allocator := context.allocator,
) -> Bare_Font_Info {
	return bare_font_info_create(
		editor_option_validate_font_family(raw.values[.Font_Family], allocator),
		editor_option_validate_font_weight(raw.values[.Font_Weight], allocator),
		editor_option_validate_font_size(raw.values[.Font_Size]),
		editor_option_validate_font_ligatures(raw.values[.Font_Ligatures], allocator),
		editor_option_validate_font_variations(raw.values[.Font_Variations], allocator),
		editor_option_validate_line_height(raw.values[.Line_Height]),
		editor_option_validate_letter_spacing(raw.values[.Letter_Spacing]),
		pixel_ratio,
		ignore_editor_zoom,
		allocator,
	)
}

// Free with bare_font_info_destroy.
bare_font_info_clone :: proc(info: Bare_Font_Info, allocator := context.allocator) -> Bare_Font_Info {
	out := info
	out.font_family = strings.clone(info.font_family, allocator)
	out.font_weight = strings.clone(info.font_weight, allocator)
	out.font_feature_settings = strings.clone(info.font_feature_settings, allocator)
	out.font_variation_settings = strings.clone(info.font_variation_settings, allocator)
	return out
}

bare_font_info_destroy :: proc(info: Bare_Font_Info, allocator := context.allocator) {
	delete(info.font_family, allocator)
	delete(info.font_weight, allocator)
	delete(info.font_feature_settings, allocator)
	delete(info.font_variation_settings, allocator)
}

bare_font_info_get_id :: proc(info: ^Bare_Font_Info, allocator := context.allocator) -> string {
	number :: proc(v: f64) -> string {return base.js_number_to_string(v, context.temp_allocator)}
	return fmt.aprintf(
		"%s-%s-%s-%s-%s-%s-%d-%s",
		number(info.pixel_ratio),
		info.font_family,
		info.font_weight,
		number(info.font_size),
		info.font_feature_settings,
		info.font_variation_settings,
		info.line_height,
		number(info.letter_spacing),
		allocator = allocator,
	)
}

bare_font_info_get_massaged_font_family :: proc(info: ^Bare_Font_Info, allocator := context.allocator) -> string {
	family := info.font_family
	// With a comma or a quote it looks like the font family might be already escaped.
	quote := strings.index_any(family, ",\"'") < 0 && strings.index_any(family, "+ ") >= 0
	parts := [?]string{"\"" if quote else "", family, "\"" if quote else "", ", ", EDITOR_FONT_DEFAULT_FAMILY}
	return strings.concatenate(parts[:] if family != EDITOR_FONT_DEFAULT_FAMILY else parts[:3], allocator)
}

font_info_equals :: proc(a, b: ^Font_Info) -> bool {
	return(
		a.font_family == b.font_family &&
		a.font_weight == b.font_weight &&
		a.font_size == b.font_size &&
		a.font_feature_settings == b.font_feature_settings &&
		a.font_variation_settings == b.font_variation_settings &&
		a.line_height == b.line_height &&
		a.letter_spacing == b.letter_spacing &&
		a.typical_halfwidth_character_width == b.typical_halfwidth_character_width &&
		a.typical_fullwidth_character_width == b.typical_fullwidth_character_width &&
		a.can_use_halfwidth_rightwards_arrow == b.can_use_halfwidth_rightwards_arrow &&
		a.space_width == b.space_width &&
		a.middot_width == b.middot_width &&
		a.wsmiddot_width == b.wsmiddot_width &&
		a.max_digit_width == b.max_digit_width \
	)
}

// Letters, marks, numbers and the punctuation of CSS font family lists. Returns `font_family` or the constant default.
sanitize_font_family :: proc(font_family: string) -> string {
	@(static) allowed: ^regex.Program
	if allowed == nil do allowed, _ = regex.compile(`^[\p{L}\p{M}\p{N} _+'",.-]+$`, {.Unicode}, runtime.heap_allocator())
	matcher: regex.Matcher
	regex.matcher_init(&matcher)
	defer regex.matcher_destroy(&matcher)
	ok := regex.test(&matcher, allowed, regex.input(base.string_to_utf16(font_family, context.temp_allocator)))
	return font_family if ok else EDITOR_FONT_DEFAULT_FAMILY
}
