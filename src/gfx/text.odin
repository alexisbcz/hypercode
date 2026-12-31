// OS-neutral text helpers: CSS font-feature/variation parsing, CSS weight matching, glyph run ownership.
package gfx

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"

run_destroy :: proc(run: ^Glyph_Run, allocator := context.allocator) {
	delete(run.glyphs, allocator)
	run^ = {}
}

// One entry of font-feature-settings or font-variation-settings.
@(private)
Font_Setting :: struct {
	tag:   string, // four characters, borrowed from the parsed string
	value: f64,
}

// Parses `"liga" on, "calt" 0, 'ss01'` and `"wght" 350`. Invalid entries are skipped; "normal" yields nothing.
@(private)
parse_font_settings :: proc(css: string, allocator: mem.Allocator) -> []Font_Setting {
	out := make([dynamic]Font_Setting, allocator)
	rest := css
	for part in strings.split_iterator(&rest, ",") {
		item := strings.trim_space(part)
		if len(item) < 6 || (item[0] != '"' && item[0] != '\'') || item[5] != item[0] do continue
		value := strings.trim_space(item[6:])
		setting := Font_Setting{item[1:5], 1}
		switch value {
		case "", "on":
		case "off":
			setting.value = 0
		case:
			number, ok := strconv.parse_f64(value)
			if !ok do continue
			setting.value = number
		}
		append(&out, setting)
	}
	return out[:]
}

// Lower is better. Follows the font matching order of CSS Fonts 4: width, then style, then weight.
@(private)
font_match_score :: proc(weight: int, italic, normal_width: bool, want_weight: int, want_italic: bool) -> int {
	score := 0
	if !normal_width do score += 100_000
	if italic != want_italic do score += 10_000
	distance := weight - want_weight
	switch {
	case distance == 0:
	case want_weight >= 400 && want_weight <= 500:
		if distance > 0 && weight <= 500 do score += distance
		else if distance < 0 do score += 500 - distance
		else do score += 1500 + distance
	case want_weight < 400:
		score += -distance if distance < 0 else 1000 + distance
	case:
		score += distance if distance > 0 else 1000 - distance
	}
	return score
}

@(private)
font_desc_key :: proc(desc: Font_Desc, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	for family in desc.families do fmt.sbprintf(&b, "%s\x1f", family)
	fmt.sbprintf(&b, "\x1e%v|%d|%d|%v|%s|%s", desc.size, desc.weight, int(desc.style), desc.letter_spacing, desc.features, desc.variations)
	return strings.to_string(b)
}
