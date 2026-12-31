// Ported from vscode/src/vs/editor/common/services/semanticTokensProviderStyling.ts and semanticTokensStylingService.ts (MIT)
package editor_common

import "base:runtime"
import "core:log"
import "core:slice"
import "core:strings"

import "hc:base"
import "hc:platform"

// The theme says nothing about the token.
@(private = "file")
NO_STYLING: u32 : 0b01111111111111111111111111111111

@(private = "file")
Styling_Key :: struct {
	token_type_index:   u32,
	token_modifier_set: u32,
	language:           int, // index into `language_ids`
}

// Turns the numbers of a semantic tokens provider into token metadata of the current theme, and remembers the results.
Semantic_Tokens_Provider_Styling :: struct {
	legend:                          Semantic_Tokens_Legend, // copied
	theme:                           ^platform.Theme_Service,
	metadata:                        map[Styling_Key]u32,
	language_ids:                    [dynamic]string, // those seen so far, owned
	has_warned_overlapping_tokens:   bool,
	has_warned_invalid_length:       bool,
	has_warned_invalid_edit_start:   bool,
	has_warned_invalid_delete_count: bool,
	allocator:                       runtime.Allocator,
}

semantic_tokens_provider_styling_create :: proc(
	legend: Semantic_Tokens_Legend,
	theme: ^platform.Theme_Service,
	allocator := context.allocator,
) -> ^Semantic_Tokens_Provider_Styling {
	clone_all :: proc(names: []string, allocator: runtime.Allocator) -> []string {
		out := make([]string, len(names), allocator)
		for name, i in names do out[i] = strings.clone(name, allocator)
		return out
	}
	s := new(Semantic_Tokens_Provider_Styling, allocator)
	s.legend = {clone_all(legend.token_types, allocator), clone_all(legend.token_modifiers, allocator)}
	s.theme, s.allocator = theme, allocator
	s.metadata.allocator = allocator
	s.language_ids.allocator = allocator
	return s
}

semantic_tokens_provider_styling_destroy :: proc(s: ^Semantic_Tokens_Provider_Styling) {
	if s == nil do return
	for names in ([2][]string{s.legend.token_types, s.legend.token_modifiers}) {
		for name in names do delete(name, s.allocator)
		delete(names, s.allocator)
	}
	for id in s.language_ids do delete(id, s.allocator)
	delete(s.language_ids)
	delete(s.metadata)
	free(s, s.allocator)
}

@(private = "file")
get_metadata :: proc(s: ^Semantic_Tokens_Provider_Styling, token_type_index, token_modifier_set: u32, language_id: string) -> u32 {
	language, known := slice.linear_search(s.language_ids[:], language_id)
	if !known {
		language = len(s.language_ids)
		append(&s.language_ids, strings.clone(language_id, s.allocator))
	}
	key := Styling_Key{token_type_index, token_modifier_set, language}
	if found, ok := s.metadata[key]; ok do return found
	metadata := compute_metadata(s, token_type_index, token_modifier_set, language_id)
	s.metadata[key] = metadata
	return metadata
}

@(private = "file")
compute_metadata :: proc(s: ^Semantic_Tokens_Provider_Styling, token_type_index, token_modifier_set: u32, language_id: string) -> (metadata: u32) {
	theme := platform.theme_service_get_color_theme(s.theme)
	if int(token_type_index) >= len(s.legend.token_types) || theme.get_token_style_metadata == nil do return NO_STYLING
	modifiers := make([dynamic]string, context.temp_allocator)
	for modifier, i in s.legend.token_modifiers do if i < 32 && token_modifier_set & (1 << uint(i)) != 0 do append(&modifiers, modifier)

	style, ok := theme.get_token_style_metadata(theme.data, s.legend.token_types[token_type_index], modifiers[:], language_id).?
	if !ok do return NO_STYLING
	font :: proc(metadata: ^u32, value: Maybe(bool), style: Font_Style, use: u32) {
		on, given := value.?
		if !given do return
		metadata^ |= use
		if on do metadata^ |= u32(transmute(u8)style) << METADATA_FONT_STYLE_OFFSET
	}
	font(&metadata, style.italic, {.Italic}, METADATA_SEMANTIC_USE_ITALIC)
	font(&metadata, style.bold, {.Bold}, METADATA_SEMANTIC_USE_BOLD)
	font(&metadata, style.underline, {.Underline}, METADATA_SEMANTIC_USE_UNDERLINE)
	font(&metadata, style.strikethrough, {.Strikethrough}, METADATA_SEMANTIC_USE_STRIKETHROUGH)
	if foreground := style.foreground.? or_else 0; foreground != 0 do metadata |= u32(foreground) << METADATA_FOREGROUND_OFFSET | METADATA_SEMANTIC_USE_FOREGROUND
	return metadata if metadata != 0 else NO_STYLING // Nothing!
}

// These warn once per styling.

semantic_tokens_provider_styling_warn_overlapping_tokens :: proc(s: ^Semantic_Tokens_Provider_Styling, line_number, start_column: int) {
	if s.has_warned_overlapping_tokens do return
	s.has_warned_overlapping_tokens = true
	log.warnf("Overlapping semantic tokens detected at lineNumber %d, column %d", line_number, start_column)
}

semantic_tokens_provider_styling_warn_invalid_length :: proc(s: ^Semantic_Tokens_Provider_Styling, line_number, start_column: int) {
	if s.has_warned_invalid_length do return
	s.has_warned_invalid_length = true
	log.warnf("Semantic token with invalid length detected at lineNumber %d, column %d", line_number, start_column)
}

semantic_tokens_provider_styling_warn_invalid_edit_start :: proc(
	s: ^Semantic_Tokens_Provider_Styling,
	previous_result_id, result_id: string,
	edit_index, edit_start, max_expected_start: int,
) {
	if s.has_warned_invalid_edit_start do return
	s.has_warned_invalid_edit_start = true
	log.warnf(
		"Invalid semantic tokens edit detected (previousResultId: %s, resultId: %s) at edit #%d: The provided start offset %d is outside the previous data (length %d).",
		previous_result_id, result_id, edit_index, edit_start, max_expected_start,
	)
}

semantic_tokens_provider_styling_warn_invalid_edit_delete_count :: proc(
	s: ^Semantic_Tokens_Provider_Styling,
	previous_result_id, result_id: string,
	src_length, delta_length: int,
) {
	if s.has_warned_invalid_delete_count do return
	s.has_warned_invalid_delete_count = true
	log.warnf(
		"Invalid semantic tokens edit detected (previousResultId: %s, resultId: %s): The edits delete more tokens than the previous data contains (previous length %d, computed length %d).",
		previous_result_id, result_id, src_length, src_length + delta_length,
	)
}

@(private = "file")
DESIRED_TOKENS_PER_AREA :: 400

// Try to keep the total number of areas under 1024 if possible, simply compensate by having more tokens per area...
@(private = "file")
DESIRED_MAX_AREAS :: 1024

// The tokens of a document (five numbers each: line and character relative to the token before, length, type, modifiers) with
// the metadata of the theme. The slice and the tokens are owned by the caller.
to_multiline_tokens2 :: proc(
	tokens: Semantic_Tokens,
	styling: ^Semantic_Tokens_Provider_Styling,
	language_id: string,
	allocator := context.allocator,
) -> []Sparse_Multiline_Tokens {
	src := tokens.data
	token_count := len(src) / 5
	tokens_per_area := max((token_count + DESIRED_MAX_AREAS - 1) / DESIRED_MAX_AREAS, DESIRED_TOKENS_PER_AREA)
	result := make([dynamic]Sparse_Multiline_Tokens, allocator)

	int32 :: proc(v: int) -> int {return int(transmute(i32)u32(v & 0xFFFFFFFF))}

	token_index := 0
	last_line_number := 1
	last_start_character := 0
	for token_index < token_count {
		token_start_index := token_index
		token_end_index := min(token_start_index + tokens_per_area, token_count)

		// Keep tokens on the same line in the same area...
		if token_end_index < token_count {
			small := token_end_index
			for small - 1 > token_start_index && src[5 * small] == 0 do small -= 1
			if small - 1 == token_start_index {
				// there are so many tokens on this line that our area would be empty, we must now go right
				big := token_end_index
				for big + 1 < token_count && src[5 * big] == 0 do big += 1
				token_end_index = big
			} else {
				token_end_index = small
			}
		}

		dest := make([dynamic]Sparse_Token, 0, token_end_index - token_start_index, allocator)
		area_line := 0
		prev_line_number := 0
		prev_end_character := 0
		for token_index < token_end_index {
			token := src[5 * token_index:][:5]
			delta_line, delta_character := int(token[0]), int(token[1])
			line_number := int32(last_line_number + delta_line)
			start_character := int32(last_start_character + delta_character) if delta_line == 0 else delta_character
			end_character := int32(start_character + int(token[2]))
			if end_character <= start_character {
				// this token is invalid (most likely a negative length casted to uint32)
				semantic_tokens_provider_styling_warn_invalid_length(styling, line_number, start_character + 1)
			} else if prev_line_number == line_number && prev_end_character > start_character {
				// this token overlaps with the previous token
				semantic_tokens_provider_styling_warn_overlapping_tokens(styling, line_number, start_character + 1)
			} else if metadata := get_metadata(styling, token[3], token[4], language_id); metadata != NO_STYLING {
				if area_line == 0 do area_line = line_number
				append(&dest, Sparse_Token{u32(line_number - area_line), u32(start_character), u32(end_character), metadata})
				prev_line_number = line_number
				prev_end_character = end_character
			}
			last_line_number = line_number
			last_start_character = start_character
			token_index += 1
		}
		shrink(&dest)
		append(&result, sparse_multiline_tokens_create(area_line, dest[:], allocator))
	}
	return result[:]
}

// ---------------------------------------------------------------------------------------------------------------------

// Keeps one styling per provider until the theme changes.
Semantic_Tokens_Styling_Service :: struct {
	theme:                     ^platform.Theme_Service,
	caches:                    map[rawptr]^Semantic_Tokens_Provider_Styling,
	on_did_color_theme_change: base.Disposable,
	allocator:                 runtime.Allocator,
}

semantic_tokens_styling_service_create :: proc(theme: ^platform.Theme_Service, allocator := context.allocator) -> ^Semantic_Tokens_Styling_Service {
	s := new(Semantic_Tokens_Styling_Service, allocator)
	s.theme, s.allocator = theme, allocator
	s.caches.allocator = allocator
	s.on_did_color_theme_change = base.subscribe(&theme.on_did_color_theme_change, s, proc(data: rawptr, _: ^platform.Color_Theme) {
		clear_caches(cast(^Semantic_Tokens_Styling_Service)data)
	})
	return s
}

semantic_tokens_styling_service_destroy :: proc(s: ^Semantic_Tokens_Styling_Service) {
	if s == nil do return
	base.dispose(&s.on_did_color_theme_change)
	clear_caches(s)
	delete(s.caches)
	free(s, s.allocator)
}

@(private = "file")
clear_caches :: proc(s: ^Semantic_Tokens_Styling_Service) {
	for _, styling in s.caches do semantic_tokens_provider_styling_destroy(styling)
	clear(&s.caches)
}

// Borrowed until the theme changes: do not keep it while waiting for a provider.
semantic_tokens_styling_service_get_styling :: proc {
	get_styling_of_document_provider,
	get_styling_of_range_provider,
}

@(private)
get_styling_of_document_provider :: proc(s: ^Semantic_Tokens_Styling_Service, provider: ^Document_Semantic_Tokens_Provider) -> ^Semantic_Tokens_Provider_Styling {
	return get_styling(s, provider, provider.data, provider.get_legend)
}

@(private)
get_styling_of_range_provider :: proc(s: ^Semantic_Tokens_Styling_Service, provider: ^Document_Range_Semantic_Tokens_Provider) -> ^Semantic_Tokens_Provider_Styling {
	return get_styling(s, provider, provider.data, provider.get_legend)
}

@(private = "file")
get_styling :: proc(s: ^Semantic_Tokens_Styling_Service, provider, data: rawptr, get_legend: proc(data: rawptr) -> Semantic_Tokens_Legend) -> ^Semantic_Tokens_Provider_Styling {
	if styling, ok := s.caches[provider]; ok do return styling
	styling := semantic_tokens_provider_styling_create(get_legend(data), s.theme, s.allocator)
	s.caches[provider] = styling
	return styling
}

// Call it when a provider is freed, as another one may get its address.
semantic_tokens_styling_service_forget :: proc(s: ^Semantic_Tokens_Styling_Service, provider: rawptr) {
	if styling, ok := s.caches[provider]; ok {
		semantic_tokens_provider_styling_destroy(styling)
		delete_key(&s.caches, provider)
	}
}
