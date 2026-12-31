// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsImpl.ts (MIT)
//
// Documents of up to 5 million units have a tree of their brackets, built when somebody asks for brackets. In larger ones the
// procedures look at the lines around the position; those take a maximum duration.
package editor_common

import "base:runtime"
import "core:time"
import "hc:base"

Bracket_Pairs_Text_Model_Part :: struct {
	text_model:             ^Text_Model,
	language_configuration: ^Language_Configuration_Service,
	tree:                   ^Bracket_Pairs_Tree, // nil if it was not requested yet, or the document is too large
	tree_listener:          base.Disposable,
	brackets_requested:     bool,
	on_did_change:          base.Emitter(struct{}),
	allocator:              runtime.Allocator,
}

bracket_pairs_text_model_part_create :: proc(model: ^Text_Model, language_configuration: ^Language_Configuration_Service, allocator := context.allocator) -> ^Bracket_Pairs_Text_Model_Part {
	p := new(Bracket_Pairs_Text_Model_Part, allocator)
	p.allocator = allocator
	p.text_model = model
	p.language_configuration = language_configuration
	return p
}

bracket_pairs_text_model_part_destroy :: proc(p: ^Bracket_Pairs_Text_Model_Part) {
	clear_tree(p)
	base.emitter_destroy(&p.on_did_change)
	free(p, p.allocator)
}

// Trees can take up a lot of memory for very large documents.
@(private = "file")
can_build_ast :: proc(p: ^Bracket_Pairs_Text_Model_Part) -> bool {
	MAX_SUPPORTED_DOCUMENT_LENGTH :: /* max lines */ 50_000 * /* average column count */ 100
	return text_model_get_value_length(p.text_model) <= MAX_SUPPORTED_DOCUMENT_LENGTH
}

@(private = "file")
clear_tree :: proc(p: ^Bracket_Pairs_Text_Model_Part) {
	if p.tree == nil do return
	base.dispose(&p.tree_listener)
	bracket_pairs_tree_destroy(p.tree)
	p.tree = nil
}

// #region TextModel events

bracket_pairs_text_model_part_handle_language_configuration_service_change :: proc(p: ^Bracket_Pairs_Text_Model_Part, e: Language_Configuration_Service_Change_Event) {
	if e.language_id != "" && (p.tree == nil || !bracket_pairs_tree_did_language_change(p.tree, e.language_id)) do return
	clear_tree(p)
	update_tree(p)
}

bracket_pairs_text_model_part_handle_did_change_options :: proc(p: ^Bracket_Pairs_Text_Model_Part, e: Model_Options_Changed_Event) {
	clear_tree(p)
	update_tree(p)
}

bracket_pairs_text_model_part_handle_did_change_language :: proc(p: ^Bracket_Pairs_Text_Model_Part, e: Model_Language_Changed_Event) {
	clear_tree(p)
	update_tree(p)
}

bracket_pairs_text_model_part_handle_did_change_content :: proc(p: ^Bracket_Pairs_Text_Model_Part, e: Model_Content_Changed_Event) {
	if p.tree == nil do return
	if e.is_flush {
		// Our flush events do not carry the new text (upstream's do), so start again.
		clear_tree(p)
		return
	}
	if e.is_eol_change do return // positions stay the same
	bracket_pairs_tree_handle_content_changed(p.tree, e)
}

bracket_pairs_text_model_part_handle_did_change_background_tokenization_state :: proc(p: ^Bracket_Pairs_Text_Model_Part) {
	if p.tree != nil do bracket_pairs_tree_handle_did_change_background_tokenization_state(p.tree)
}

bracket_pairs_text_model_part_handle_did_change_tokens :: proc(p: ^Bracket_Pairs_Text_Model_Part, e: Model_Tokens_Changed_Event) {
	if p.tree != nil do bracket_pairs_tree_handle_did_change_tokens(p.tree, e)
}

// #endregion

@(private = "file")
update_tree :: proc(p: ^Bracket_Pairs_Text_Model_Part) {
	if p.brackets_requested && can_build_ast(p) {
		if p.tree != nil do return
		p.tree = bracket_pairs_tree_create(p.text_model, p.language_configuration, p.allocator)
		p.tree_listener = base.subscribe(&p.tree.on_did_change, p, proc(data: rawptr, _: struct{}) {
			base.fire(&(^Bracket_Pairs_Text_Model_Part)(data).on_did_change, struct{}{})
		})
		base.fire(&p.on_did_change, struct{}{})
	} else if p.tree != nil {
		clear_tree(p)
		// Important: Don't call fire if there was no change!
		base.fire(&p.on_did_change, struct{}{})
	}
}

@(private = "file")
request_tree :: proc(p: ^Bracket_Pairs_Text_Model_Part) -> ^Bracket_Pairs_Tree {
	p.brackets_requested = true
	update_tree(p)
	return p.tree
}

// Returns all bracket pairs that intersect the given range. The result is sorted by the start position.
// min_visible_column_indentation is only computed on request. Owned by the caller; nil in documents without a tree.
bracket_pairs_text_model_part_get_bracket_pairs_in_range :: proc(
	p: ^Bracket_Pairs_Text_Model_Part,
	range: Range,
	with_min_indentation := false,
	allocator := context.allocator,
) -> []Bracket_Pair_With_Min_Indentation_Info {
	tree := request_tree(p)
	if tree == nil do return nil
	result := make([dynamic]Bracket_Pair_With_Min_Indentation_Info, allocator)
	bracket_pairs_tree_get_bracket_pairs_in_range(tree, range, with_min_indentation, &result)
	return result[:]
}

// The result is sorted by the start position. Owned by the caller; nil in documents without a tree.
bracket_pairs_text_model_part_get_brackets_in_range :: proc(p: ^Bracket_Pairs_Text_Model_Part, range: Range, only_colorized_brackets := false, allocator := context.allocator) -> []Bracket_Info {
	tree := request_tree(p)
	if tree == nil do return nil
	result := make([dynamic]Bracket_Info, allocator)
	bracket_pairs_tree_get_brackets_in_range(tree, range, only_colorized_brackets, &result)
	return result[:]
}

// Whether a bracket typed at the position would close with a bracket that has no partner yet.
bracket_pairs_text_model_part_has_unmatched_closing_bracket_after :: proc(p: ^Bracket_Pairs_Text_Model_Part, raw_position: Position, opening_bracket: string16) -> bool {
	position := text_model_validate_position(p.text_model, raw_position)
	language_id := text_model_get_language_id_at_position(p.text_model, position.line_number, position.column)
	info := language_brackets_configuration_get_opening_bracket_info(configuration(p, language_id).brackets_new, opening_bracket)
	if info == nil do return false
	tree := request_tree(p)
	return tree != nil && bracket_pairs_tree_has_unmatched_closing_bracket_after(tree, position, info)
}

@(private = "file")
configuration :: proc(p: ^Bracket_Pairs_Text_Model_Part, language_id: string) -> ^Resolved_Language_Configuration {
	return language_configuration_service_get_language_configuration(p.language_configuration, language_id)
}

// An opening and a closing bracket.
Bracket_Range_Pair :: [2]Range

// Find the matching bracket of `request` up, counting brackets.
// - bracket: the bracket we're searching for
// - position: the position at which to start the search
bracket_pairs_text_model_part_find_matching_bracket_up :: proc(
	p: ^Bracket_Pairs_Text_Model_Part,
	bracket: string16,
	raw_position: Position,
	max_duration: Maybe(time.Duration) = nil,
) -> (range: Range, ok: bool) {
	position := text_model_validate_position(p.text_model, raw_position)
	config := configuration(p, text_model_get_language_id_at_position(p.text_model, position.line_number, position.column))
	if can_build_ast(p) {
		closing := language_brackets_configuration_get_closing_bracket_info(config.brackets_new, bracket)
		if closing == nil do return
		pairs := bracket_pairs_text_model_part_get_bracket_pairs_in_range(p, range_from_positions(raw_position, raw_position))
		defer delete(pairs)
		#reverse for pair in pairs do if closing_bracket_kind_closes(closing, pair.opening_bracket_info) do return pair.opening_bracket_range, true
		return
	}
	// Fallback to old bracket matching code:
	brackets := resolved_language_configuration_get_brackets(config)
	if brackets == nil do return // no bracket support
	data := group_of(brackets, bracket)
	if data == nil do return // not a bracket
	s := search_create(max_duration)
	return find_matching_bracket_up(p, data, position, &s)
}

// Given a position (can be inside a bracket or next to one), finds the bracket and its partner.
bracket_pairs_text_model_part_match_bracket :: proc(p: ^Bracket_Pairs_Text_Model_Part, position: Position, max_duration: Maybe(time.Duration) = nil) -> (result: Bracket_Range_Pair, ok: bool) {
	if can_build_ast(p) {
		pairs := bracket_pairs_text_model_part_get_bracket_pairs_in_range(p, range_from_positions(position, position))
		defer delete(pairs)
		best: Range
		for pair in pairs {
			closing := pair.closing_bracket_range.? or_continue
			touched := pair.opening_bracket_range
			if !range_contains_position(touched, position) {
				if !range_contains_position(closing, position) do continue
				touched = closing
			}
			// The last of the largest: compares the starts, then the ends.
			if ok && range_compare_ranges_using_starts(touched, best) < 0 do continue
			best = touched
			result = {pair.opening_bracket_range, closing}
			ok = true
		}
		return
	}
	// Fallback to old bracket matching code:
	s := search_create(max_duration)
	return match_bracket(p, text_model_validate_position(p.text_model, position), &s)
}

// The closest bracket before the position.
bracket_pairs_text_model_part_find_prev_bracket :: proc(p: ^Bracket_Pairs_Text_Model_Part, raw_position: Position) -> (found: Found_Bracket, ok: bool) {
	position := text_model_validate_position(p.text_model, raw_position)
	if can_build_ast(p) {
		tree := request_tree(p)
		if tree == nil do return
		return bracket_pairs_tree_get_first_bracket_before(tree, position)
	}
	Finder :: struct {
		part:  ^Bracket_Pairs_Text_Model_Part,
		found: Found_Bracket,
	}
	f := Finder{part = p}
	ok = scan_backwards(p, position, "", &f, proc(data: rawptr, config: ^Resolved_Language_Configuration, line_number: int, line_text: string16, start, end: int) -> Scan_Result {
		f := (^Finder)(data)
		r, hit := brackets_utils_find_prev_bracket_in_range(resolved_language_configuration_get_brackets(config).reversed_regex, line_number, line_text, start, end)
		if !hit do return .Go_On
		f.found, hit = to_found_bracket(f.part, config.brackets_new, r)
		return .Found if hit else .Not_Found
	}) == .Found
	return f.found, ok
}

// The closest bracket after the position.
bracket_pairs_text_model_part_find_next_bracket :: proc(p: ^Bracket_Pairs_Text_Model_Part, raw_position: Position) -> (found: Found_Bracket, ok: bool) {
	position := text_model_validate_position(p.text_model, raw_position)
	if can_build_ast(p) {
		tree := request_tree(p)
		if tree == nil do return
		return bracket_pairs_tree_get_first_bracket_after(tree, position)
	}
	Finder :: struct {
		part:  ^Bracket_Pairs_Text_Model_Part,
		found: Found_Bracket,
	}
	f := Finder{part = p}
	ok = scan_forwards(p, position, "", &f, proc(data: rawptr, config: ^Resolved_Language_Configuration, line_number: int, line_text: string16, start, end: int) -> Scan_Result {
		f := (^Finder)(data)
		r, hit := brackets_utils_find_next_bracket_in_range(resolved_language_configuration_get_brackets(config).forward_regex, line_number, line_text, start, end)
		if !hit do return .Go_On
		f.found, hit = to_found_bracket(f.part, config.brackets_new, r)
		return .Found if hit else .Not_Found
	}) == .Found
	return f.found, ok
}

// The brackets around the position.
bracket_pairs_text_model_part_find_enclosing_brackets :: proc(p: ^Bracket_Pairs_Text_Model_Part, raw_position: Position, max_duration: Maybe(time.Duration) = nil) -> (result: Bracket_Range_Pair, ok: bool) {
	position := text_model_validate_position(p.text_model, raw_position)
	at := range_from_positions(position, position)
	if can_build_ast(p) {
		pairs := bracket_pairs_text_model_part_get_bracket_pairs_in_range(p, at)
		defer delete(pairs)
		#reverse for pair in pairs {
			closing := pair.closing_bracket_range.? or_continue
			if range_strict_contains_range(pair.range, at) do return {pair.opening_bracket_range, closing}, true
		}
		return
	}

	Count_Key :: struct {
		language_id: string,
		index:       int,
	}
	Finder :: struct {
		part:   ^Bracket_Pairs_Text_Model_Part,
		search: Search,
		counts: map[Count_Key]int, // open minus closed brackets, per language and group
		result: Bracket_Range_Pair,
	}
	f := Finder{part = p, search = search_create(max_duration)}
	defer delete(f.counts)
	ok = scan_forwards(p, position, "", &f, proc(data: rawptr, config: ^Resolved_Language_Configuration, line_number: int, line_text: string16, raw_start, end: int) -> Scan_Result {
		f := (^Finder)(data)
		brackets := resolved_language_configuration_get_brackets(config)
		start := raw_start
		for {
			if search_is_canceled(&f.search) do return .Not_Found
			r, hit := brackets_utils_find_next_bracket_in_range(brackets.forward_regex, line_number, line_text, start, end)
			if !hit do return .Go_On
			text := hit_text(line_text, r)
			bracket := brackets.text_is_bracket[text]
			if bracket != nil {
				key := Count_Key{config.language_id, bracket.index}
				if rich_edit_bracket_is_open(bracket, text) do f.counts[key] += 1
				else if rich_edit_bracket_is_close(bracket, text) do f.counts[key] -= 1
				if f.counts[key] == -1 {
					matched: Range
					matched, hit = find_matching_bracket_up(f.part, bracket, range_get_start_position(r), &f.search)
					if f.search.canceled do return .Not_Found
					if hit {
						f.result = {r, matched}
						return .Found
					}
					return .Go_On
				}
			}
			start = r.end_column - 1
		}
	}) == .Found
	return f.result, ok
}

@(private = "file")
to_found_bracket :: proc(p: ^Bracket_Pairs_Text_Model_Part, config: ^Language_Brackets_Configuration, r: Range) -> (found: Found_Bracket, ok: bool) {
	line := text_model_get_line_content(p.text_model, r.start_line_number)
	opening, closing := language_brackets_configuration_get_bracket_info(config, hit_text(line, r))
	if opening != nil do return {r, opening}, true
	if closing != nil do return {r, closing}, true
	return
}

// #region Search without a tree

// Stops a search that takes too long. Looks at the clock on every hundredth call.
@(private = "file")
Search :: struct {
	start:      time.Tick,
	limit:      Maybe(time.Duration),
	call_count: int,
	canceled:   bool,
}

@(private = "file")
search_create :: proc(limit: Maybe(time.Duration)) -> Search {
	return {start = time.tick_now(), limit = limit}
}

@(private = "file")
search_is_canceled :: proc(s: ^Search) -> bool {
	s.call_count += 1
	if limit, ok := s.limit.?; ok && s.call_count % 100 == 0 && time.tick_since(s.start) > limit do s.canceled = true
	return s.canceled
}

// The text of a bracket in lower case; in temporary memory if that is not how it is written.
@(private = "file")
hit_text :: proc(line_text: string16, r: Range) -> string16 {
	text := line_text[r.start_column - 1:r.end_column - 1]
	for u in base.text_units(text) do if u >= 128 || (u >= 'A' && u <= 'Z') do return base.text_to_lower_case(text, context.temp_allocator)
	return text
}

@(private = "file")
group_of :: proc(brackets: ^Rich_Edit_Brackets, text: string16) -> ^Rich_Edit_Bracket {
	return brackets.text_is_bracket[base.text_to_lower_case(text, context.temp_allocator)]
}

@(private = "file")
Scan_Result :: enum u8 {
	Go_On, // nothing here
	Found,
	Not_Found, // nothing here, and stop
}

// Gets a part of a line that is code of one language with bracket support.
@(private = "file")
Scan_Proc :: proc(data: rawptr, config: ^Resolved_Language_Configuration, line_number: int, line_text: string16, start, end: int) -> Scan_Result

// Upstream writes this loop out in each of its searches. Calls `visit` with the largest parts of lines from the position to the
// end of the document that are neither comment nor string nor regular expression and have one language. only_language "" takes
// every language that has brackets.
@(private = "file")
scan_forwards :: proc(p: ^Bracket_Pairs_Text_Model_Part, position: Position, only_language: string, data: rawptr, visit: Scan_Proc) -> Scan_Result {
	for line_number in position.line_number ..= text_model_get_line_count(p.text_model) {
		tokens := tokenization_text_model_part_get_line_tokens(p.text_model.tokenization, line_number)
		line_text := text_model_get_line_content(p.text_model, line_number)
		count := line_tokens_get_count(tokens)
		token, from := 0, 0
		if line_number == position.line_number {
			token = line_tokens_find_token_index_at_offset(tokens, position.column - 1)
			from = position.column - 1
		}
		for token < count {
			config := searchable(p, tokens, token, only_language)
			if config == nil {
				token += 1
				if token < count do from = line_tokens_get_start_offset(tokens, token)
				continue
			}
			end := line_tokens_get_end_offset(tokens, token)
			token += 1
			for token < count && searchable(p, tokens, token, only_language) == config {
				end = line_tokens_get_end_offset(tokens, token)
				token += 1
			}
			if from != end {
				if r := visit(data, config, line_number, line_text, from, end); r != .Go_On do return r
			}
			from = end
		}
	}
	return .Not_Found
}

@(private = "file")
scan_backwards :: proc(p: ^Bracket_Pairs_Text_Model_Part, position: Position, only_language: string, data: rawptr, visit: Scan_Proc) -> Scan_Result {
	for line_number := position.line_number; line_number >= 1; line_number -= 1 {
		tokens := tokenization_text_model_part_get_line_tokens(p.text_model.tokenization, line_number)
		line_text := text_model_get_line_content(p.text_model, line_number)
		token := line_tokens_get_count(tokens) - 1
		to := len(line_text)
		if line_number == position.line_number {
			token = line_tokens_find_token_index_at_offset(tokens, position.column - 1)
			to = position.column - 1
		}
		for token >= 0 {
			config := searchable(p, tokens, token, only_language)
			if config == nil {
				to = line_tokens_get_start_offset(tokens, token)
				token -= 1
				continue
			}
			start := line_tokens_get_start_offset(tokens, token)
			token -= 1
			for token >= 0 && searchable(p, tokens, token, only_language) == config {
				start = line_tokens_get_start_offset(tokens, token)
				token -= 1
			}
			if start != to {
				if r := visit(data, config, line_number, line_text, start, to); r != .Go_On do return r
			}
			to = start
		}
	}
	return .Not_Found
}

// The configuration of the language of a token, nil if the token is not to be searched.
@(private = "file")
searchable :: proc(p: ^Bracket_Pairs_Text_Model_Part, tokens: Line_Tokens, token: int, only_language: string) -> ^Resolved_Language_Configuration {
	if ignore_brackets_in_token(line_tokens_get_standard_token_type(tokens, token)) do return nil
	config := configuration(p, line_tokens_get_language_id(tokens, token))
	if only_language != "" && config.language_id != only_language do return nil
	return config if resolved_language_configuration_get_brackets(config) != nil else nil
}

@(private = "file")
Matching_Finder :: struct {
	bracket: ^Rich_Edit_Bracket,
	search:  ^Search,
	count:   int,
	range:   Range,
}

@(private = "file")
count_hit :: proc(f: ^Matching_Finder, text: string16) {
	if rich_edit_bracket_is_open(f.bracket, text) do f.count += 1
	else if rich_edit_bracket_is_close(f.bracket, text) do f.count -= 1
}

@(private = "file")
find_matching_bracket_up :: proc(p: ^Bracket_Pairs_Text_Model_Part, bracket: ^Rich_Edit_Bracket, position: Position, s: ^Search) -> (range: Range, ok: bool) {
	f := Matching_Finder{bracket = bracket, search = s, count = -1}
	ok = scan_backwards(p, position, bracket.language_id, &f, proc(data: rawptr, _: ^Resolved_Language_Configuration, line_number: int, line_text: string16, start, raw_end: int) -> Scan_Result {
		f := (^Matching_Finder)(data)
		end := raw_end
		for {
			if search_is_canceled(f.search) do return .Not_Found
			r, hit := brackets_utils_find_prev_bracket_in_range(f.bracket.reversed_regex, line_number, line_text, start, end)
			if !hit do return .Go_On
			count_hit(f, hit_text(line_text, r))
			if f.count == 0 {
				f.range = r
				return .Found
			}
			end = r.start_column - 1
		}
	}) == .Found
	return f.range, ok
}

@(private = "file")
find_matching_bracket_down :: proc(p: ^Bracket_Pairs_Text_Model_Part, bracket: ^Rich_Edit_Bracket, position: Position, s: ^Search) -> (range: Range, ok: bool) {
	f := Matching_Finder{bracket = bracket, search = s, count = 1}
	ok = scan_forwards(p, position, bracket.language_id, &f, proc(data: rawptr, _: ^Resolved_Language_Configuration, line_number: int, line_text: string16, raw_start, end: int) -> Scan_Result {
		f := (^Matching_Finder)(data)
		start := raw_start
		for {
			if search_is_canceled(f.search) do return .Not_Found
			r, hit := brackets_utils_find_next_bracket_in_range(f.bracket.forward_regex, line_number, line_text, start, end)
			if !hit do return .Go_On
			count_hit(f, hit_text(line_text, r))
			if f.count == 0 {
				f.range = r
				return .Found
			}
			start = r.end_column - 1
		}
	}) == .Found
	return f.range, ok
}

// The part of the line around the position where a bracket that touches it can be.
@(private = "file")
establish_bracket_search_offsets :: proc(position: Position, tokens: Line_Tokens, brackets: ^Rich_Edit_Brackets, token_index: int) -> (start, end: int) {
	language_id := line_tokens_get_language_id(tokens, token_index)
	// limit search to not go before `maxBracketLength`
	start = max(0, position.column - 1 - brackets.max_bracket_length)
	for i := token_index - 1; i >= 0; i -= 1 {
		token_end_offset := line_tokens_get_end_offset(tokens, i)
		if token_end_offset <= start do break
		if ignore_brackets_in_token(line_tokens_get_standard_token_type(tokens, i)) || line_tokens_get_language_id(tokens, i) != language_id {
			start = token_end_offset
			break
		}
	}
	// limit search to not go after `maxBracketLength`
	end = min(len(tokens.text), position.column - 1 + brackets.max_bracket_length)
	for i in token_index + 1 ..< line_tokens_get_count(tokens) {
		token_start_offset := line_tokens_get_start_offset(tokens, i)
		if token_start_offset >= end do break
		if ignore_brackets_in_token(line_tokens_get_standard_token_type(tokens, i)) || line_tokens_get_language_id(tokens, i) != language_id {
			end = token_start_offset
			break
		}
	}
	return
}

@(private = "file")
match_bracket :: proc(p: ^Bracket_Pairs_Text_Model_Part, position: Position, s: ^Search) -> (result: Bracket_Range_Pair, ok: bool) {
	line_number := position.line_number
	tokens := tokenization_text_model_part_get_line_tokens(p.text_model.tokenization, line_number)
	line_text := text_model_get_line_content(p.text_model, line_number)
	token_index := line_tokens_find_token_index_at_offset(tokens, position.column - 1)
	if token_index < 0 do return

	// check that the token is not to be ignored
	if config := searchable(p, tokens, token_index, ""); config != nil {
		brackets := resolved_language_configuration_get_brackets(config)
		start, end := establish_bracket_search_offsets(position, tokens, brackets, token_index)
		// it might be the case that [currentTokenStart -> currentTokenEnd] contains multiple brackets
		// `bestResult` will contain the most right-side result
		for {
			found := brackets_utils_find_next_bracket_in_range(brackets.forward_regex, line_number, line_text, start, end) or_break
			// check that we didn't hit a bracket too far away from position
			if found.start_column <= position.column && position.column <= found.end_column {
				r, hit := match_found_bracket(p, found, brackets, hit_text(line_text, found), s)
				if s.canceled do return {}, false
				if hit do result, ok = r, true
			}
			start = found.end_column - 1
		}
		if ok do return
	}

	// If position is in between two tokens, try also looking in the previous token
	if token_index > 0 && line_tokens_get_start_offset(tokens, token_index) == position.column - 1 {
		config := searchable(p, tokens, token_index - 1, "")
		if config == nil do return
		brackets := resolved_language_configuration_get_brackets(config)
		start, end := establish_bracket_search_offsets(position, tokens, brackets, token_index - 1)
		found := brackets_utils_find_prev_bracket_in_range(brackets.reversed_regex, line_number, line_text, start, end) or_return
		if found.start_column <= position.column && position.column <= found.end_column {
			result, ok = match_found_bracket(p, found, brackets, hit_text(line_text, found), s)
			if s.canceled do return {}, false
		}
	}
	return
}

@(private = "file")
match_found_bracket :: proc(p: ^Bracket_Pairs_Text_Model_Part, found: Range, brackets: ^Rich_Edit_Brackets, text: string16, s: ^Search) -> (result: Bracket_Range_Pair, ok: bool) {
	data := brackets.text_is_bracket[text]
	if data == nil do return
	matched: Range
	if brackets.text_is_open_bracket[text] do matched, ok = find_matching_bracket_down(p, data, range_get_end_position(found), s)
	else do matched, ok = find_matching_bracket_up(p, data, range_get_start_position(found), s)
	return {found, matched}, ok
}

// #endregion
