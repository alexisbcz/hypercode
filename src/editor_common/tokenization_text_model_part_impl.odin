// Ported from vscode/src/vs/editor/common/model/tokens/tokenizationTextModelPart.ts (MIT)
//
// The language of a text model, its tokens and the semantic tokens over them.
package editor_common

import "base:runtime"
import "core:mem/virtual"
import "core:strings"
import "hc:base"
import "hc:highlights"

Tokenization_Text_Model_Part :: struct {
	using part:             Text_Model_Part,
	text_model:             ^Text_Model,
	bracket_pairs:          ^Bracket_Pairs_Text_Model_Part,
	language_id:            string, // lives as long as the part, also after a change
	language_service:       ^Language_Service,
	language_configuration: ^Language_Configuration_Service,
	tokens:                 Syntax_Tokens,
	semantic_tokens:        Sparse_Tokens_Store,
	registry_listener:      base.Disposable,

	// 0 is the language of the document, n > 0 is language n - 1 of `highlights`, for embedded languages.
	codec:                  Language_Id_Codec,
	embedded_languages:     [256]string, // "" = not looked up yet

	// The tokens of lines, built when somebody asks for them.
	lines:                  map[int]Line_Tokens,
	line_memory:            virtual.Arena, // of `lines`
	retired:                [dynamic]virtual.Arena, // of lines that callers may still look at in this turn
	free_retired:           base.Run_Once_Scheduler,
	language_ids:           virtual.Arena,
	allocator:              runtime.Allocator,
}

@(private = "file")
MAX_CACHED_LINES :: 2000

tokenization_text_model_part_create :: proc(
	model: ^Text_Model,
	bracket_pairs: ^Bracket_Pairs_Text_Model_Part,
	language_id: string,
	attached_views: ^Attached_Views,
	language_service: ^Language_Service,
	language_configuration: ^Language_Configuration_Service,
	allocator := context.allocator,
) -> ^Tokenization_Text_Model_Part {
	p := new(Tokenization_Text_Model_Part, allocator)
	p.allocator = allocator
	p.text_model = model
	p.bracket_pairs = bracket_pairs
	p.language_service = language_service
	p.language_configuration = language_configuration
	p.lines.allocator = allocator
	p.retired.allocator = allocator
	_ = virtual.arena_init_growing(&p.line_memory, 64 * 1024)
	_ = virtual.arena_init_growing(&p.language_ids, 4 * 1024)
	p.language_id = strings.clone(language_id, virtual.arena_allocator(&p.language_ids))
	p.codec = {p, encode_language_id, decode_language_id}
	sparse_tokens_store_init(&p.semantic_tokens, allocator)
	base.run_once_scheduler_init(&p.free_retired, p, proc(data: rawptr) {
		p := (^Tokenization_Text_Model_Part)(data)
		for &arena in p.retired do virtual.arena_destroy(&arena)
		clear(&p.retired)
	}, 0)

	syntax_tokens_init(&p.tokens, model, attached_views, allocator)
	p.tokens.data = p
	p.tokens.on_tokens_invalidated = proc(data: rawptr) {forget_lines((^Tokenization_Text_Model_Part)(data))}
	p.tokens.on_did_change_tokens = proc(data: rawptr, ranges: []Line_Number_Range) {
		emit_model_tokens_changed_event((^Tokenization_Text_Model_Part)(data), {false, ranges})
	}
	p.tokens.on_did_change_state = proc(data: rawptr) {
		bracket_pairs_text_model_part_handle_did_change_background_tokenization_state((^Tokenization_Text_Model_Part)(data).bracket_pairs)
	}
	syntax_tokens_reset(&p.tokens, language_service, p.language_id, false)

	p.registry_listener = base.subscribe(&tokenization_registry.on_did_change, p, proc(data: rawptr, e: Tokenization_Support_Changed_Event) {
		p := (^Tokenization_Text_Model_Part)(data)
		if e.changed_color_map do forget_lines(p) // the views ask again
		for id in e.changed_languages do if id == p.language_id {
			tokenization_text_model_part_reset_tokenization(p)
			break
		}
	})
	return p
}

tokenization_text_model_part_destroy :: proc(p: ^Tokenization_Text_Model_Part) {
	p.is_disposed = true
	base.dispose(&p.registry_listener)
	syntax_tokens_destroy(&p.tokens)
	sparse_tokens_store_destroy(&p.semantic_tokens)
	base.run_once_scheduler_destroy(&p.free_retired)
	for &arena in p.retired do virtual.arena_destroy(&arena)
	delete(p.retired)
	delete(p.lines)
	virtual.arena_destroy(&p.line_memory)
	virtual.arena_destroy(&p.language_ids)
	free(p, p.allocator)
}

tokenization_text_model_part_handle_language_configuration_service_change :: proc(p: ^Tokenization_Text_Model_Part, e: Language_Configuration_Service_Change_Event) {
	if language_configuration_service_change_event_affects(e, p.language_id) {
		base.fire(&p.text_model.on_did_change_language_configuration, Model_Language_Configuration_Changed_Event{})
	}
}

tokenization_text_model_part_handle_did_change_content :: proc(p: ^Tokenization_Text_Model_Part, e: Model_Content_Changed_Event) {
	forget_lines(p)
	if e.is_flush {
		sparse_tokens_store_flush(&p.semantic_tokens)
		// No event: the content changed anyway.
		syntax_tokens_reset(&p.tokens, p.language_service, p.language_id, false)
		return
	}
	if !e.is_eol_change { // We don't have to do anything on an EOL change
		for c in e.changes {
			eol_count, first_line_length, last_line_length, _ := count_eol(c.text)
			units := base.text_units(c.text)
			sparse_tokens_store_accept_edit(&p.semantic_tokens, c.range, eol_count, first_line_length, last_line_length, units[0] if len(units) > 0 else 0)
		}
	}
	syntax_tokens_handle_did_change_content(&p.tokens, e)
}

tokenization_text_model_part_handle_did_change_attached :: proc(p: ^Tokenization_Text_Model_Part) {
	syntax_tokens_handle_did_change_attached(&p.tokens)
}

// #region Tokens of a line

@(private = "file")
encode_language_id :: proc(data: rawptr, language_id: string) -> Language_Id {
	p := (^Tokenization_Text_Model_Part)(data)
	if language_id == p.language_id do return Language_Id(0)
	language, ok := language_service_get_highlights_language(p.language_service, language_id)
	return language_id_of(p, u16(language)) if ok else Language_Id(0)
}

@(private = "file")
language_id_of :: proc(p: ^Tokenization_Text_Model_Part, language: u16) -> Language_Id {
	#assert(highlights.LANGUAGE_COUNT < 256)
	return Language_Id(0) if highlights.Language_Id(language) == p.tokens.language else Language_Id(language + 1)
}

@(private = "file")
decode_language_id :: proc(data: rawptr, language_id: Language_Id) -> string {
	p := (^Tokenization_Text_Model_Part)(data)
	n := int(language_id)
	if n == 0 || n > highlights.LANGUAGE_COUNT do return p.language_id
	if p.embedded_languages[n] == "" {
		name := highlights.language_name(highlights.Language_Id(n - 1))
		id, ok := language_service_get_language_id_by_highlights_name(p.language_service, name)
		p.embedded_languages[n] = strings.clone(id if ok else name, virtual.arena_allocator(&p.language_ids))
	}
	return p.embedded_languages[n]
}

@(private = "file")
forget_lines :: proc(p: ^Tokenization_Text_Model_Part) {
	if len(p.lines) == 0 do return
	clear(&p.lines)
	append(&p.retired, p.line_memory)
	p.line_memory = {}
	_ = virtual.arena_init_growing(&p.line_memory, 64 * 1024)
	if p.free_retired.timeout_token == 0 do base.run_once_scheduler_schedule(&p.free_retired)
}

// The tokens of runs, in memory of the allocator.
@(private = "file")
line_tokens_from_runs :: proc(p: ^Tokenization_Text_Model_Part, runs: []highlights.Token_Run, text: string16, allocator: runtime.Allocator) -> Line_Tokens {
	tokens := make([dynamic]u32, 0, 2 * (len(runs) + 1), allocator)
	add :: proc(tokens: ^[dynamic]u32, end: int, metadata: u32) {
		n := len(tokens)
		if n > 0 && int(tokens[n - 2]) >= end do return
		if n > 0 && tokens[n - 1] == metadata do tokens[n - 2] = u32(end)
		else do append(tokens, u32(end), metadata)
	}
	for r in runs do add(&tokens, min(int(r.end), len(text)), token_metadata_of_run(r.type, language_id_of(p, r.language)))
	// Without runs: if there is no lexer, we just take a guess and match brackets.
	add(&tokens, len(text), token_metadata_of_run(.None, Language_Id(0)))
	return line_tokens_create(tokens[:], text, &p.codec)
}

// Borrowed until the document changes. If only tokens change, it stays readable until control returns to the event loop.
tokenization_text_model_part_get_line_tokens :: proc(p: ^Tokenization_Text_Model_Part, line_number: int) -> Line_Tokens {
	if known, ok := p.lines[line_number]; ok do return known
	if len(p.lines) >= MAX_CACHED_LINES do forget_lines(p)
	text := text_model_get_line_content(p.text_model, line_number)
	allocator := virtual.arena_allocator(&p.line_memory)
	syntactic := line_tokens_from_runs(p, syntax_tokens_get_runs(&p.tokens, line_number), text, allocator)
	result := sparse_tokens_store_add_sparse_tokens(&p.semantic_tokens, line_number, syntactic, allocator)
	p.lines[line_number] = result
	return result
}

// For the bracket tree, which needs no colours: the runs of `highlights`, borrowed until the next change. Empty: one run of the
// language of the document.
tokenization_text_model_part_get_token_runs :: proc(p: ^Tokenization_Text_Model_Part, line_number: int) -> []highlights.Token_Run {
	return syntax_tokens_get_runs(&p.tokens, line_number)
}

tokenization_text_model_part_get_run_language :: proc(p: ^Tokenization_Text_Model_Part, run: highlights.Token_Run) -> string {
	return decode_language_id(p, language_id_of(p, run.language))
}

// #endregion

@(private = "file")
emit_model_tokens_changed_event :: proc(p: ^Tokenization_Text_Model_Part, e: Model_Tokens_Changed_Event) {
	if p.text_model.is_disposing do return
	bracket_pairs_text_model_part_handle_did_change_tokens(p.bracket_pairs, e)
	base.fire(&p.text_model.on_did_change_tokens, e)
}

@(private = "file")
validate_line_number :: proc(p: ^Tokenization_Text_Model_Part, line_number: int, loc := #caller_location) {
	assert(line_number >= 1 && line_number <= text_model_get_line_count(p.text_model), "Illegal value for lineNumber", loc)
}

tokenization_text_model_part_has_tokens :: proc(p: ^Tokenization_Text_Model_Part) -> bool {return p.tokens.has_tokens}

tokenization_text_model_part_reset_tokenization :: proc(p: ^Tokenization_Text_Model_Part) {
	syntax_tokens_reset(&p.tokens, p.language_service, p.language_id)
}

tokenization_text_model_part_get_background_tokenization_state :: proc(p: ^Tokenization_Text_Model_Part) -> Background_Tokenization_State {
	return p.tokens.background_tokenization_state
}

// Force tokenization information for all the lines up to `line_number`.
tokenization_text_model_part_force_tokenization :: proc(p: ^Tokenization_Text_Model_Part, line_number: int) {
	validate_line_number(p, line_number)
	syntax_tokens_force_tokenization(&p.tokens, line_number)
}

tokenization_text_model_part_has_accurate_tokens_for_line :: proc(p: ^Tokenization_Text_Model_Part, line_number: int) -> bool {
	validate_line_number(p, line_number)
	return syntax_tokens_has_accurate_tokens_for_line(&p.tokens, line_number)
}

// Check if calling force_tokenization for this line will be cheap (time-wise).
tokenization_text_model_part_is_cheap_to_tokenize :: proc(p: ^Tokenization_Text_Model_Part, line_number: int) -> bool {
	validate_line_number(p, line_number)
	return syntax_tokens_is_cheap_to_tokenize(&p.tokens, line_number)
}

tokenization_text_model_part_tokenize_if_cheap :: proc(p: ^Tokenization_Text_Model_Part, line_number: int) {
	if tokenization_text_model_part_is_cheap_to_tokenize(p, line_number) do syntax_tokens_force_tokenization(&p.tokens, line_number)
}

tokenization_text_model_part_get_token_type_if_inserting_character :: proc(p: ^Tokenization_Text_Model_Part, line_number, column: int, character: string16) -> Standard_Token_Type {
	return syntax_tokens_get_token_type_if_inserting_character(&p.tokens, line_number, column, character)
}

// Tokenizes lines as if they stood before `line_number`. nil without a tokenizer. The lines are borrowed; the rest belongs to the
// caller: use an arena, or free the `tokens` of each and the slice.
tokenization_text_model_part_tokenize_lines_at :: proc(p: ^Tokenization_Text_Model_Part, line_number: int, lines: []string16, allocator := context.allocator) -> []Line_Tokens {
	Request :: struct {
		part:      ^Tokenization_Text_Model_Part,
		lines:     []string16,
		result:    []Line_Tokens,
		allocator: runtime.Allocator,
	}
	request := Request{p, lines, make([]Line_Tokens, len(lines), allocator), allocator}
	ok := syntax_tokens_tokenize_lines_at(&p.tokens, line_number, lines, &request, proc(data: rawptr, line: int, runs: []highlights.Token_Run) {
		r := (^Request)(data)
		r.result[line] = line_tokens_from_runs(r.part, runs, r.lines[line], r.allocator)
	})
	if !ok {
		delete(request.result, allocator)
		return nil
	}
	return request.result
}

// #region Semantic tokens

// Takes over the pieces, but not the slice. nil removes all semantic tokens.
tokenization_text_model_part_set_semantic_tokens :: proc(p: ^Tokenization_Text_Model_Part, tokens: []Sparse_Multiline_Tokens, is_complete: bool) {
	sparse_tokens_store_set(&p.semantic_tokens, tokens, is_complete, p.text_model)
	forget_lines(p)
	ranges := [1]Line_Number_Range{{1, text_model_get_line_count(p.text_model)}}
	emit_model_tokens_changed_event(p, {tokens != nil, ranges[:]})
}

tokenization_text_model_part_has_complete_semantic_tokens :: proc(p: ^Tokenization_Text_Model_Part) -> bool {return p.semantic_tokens.is_complete}

tokenization_text_model_part_has_some_semantic_tokens :: proc(p: ^Tokenization_Text_Model_Part) -> bool {
	return !sparse_tokens_store_is_empty(&p.semantic_tokens)
}

// Takes over the pieces, but not the slice.
tokenization_text_model_part_set_partial_semantic_tokens :: proc(p: ^Tokenization_Text_Model_Part, range: Range, tokens: []Sparse_Multiline_Tokens) {
	if p.semantic_tokens.is_complete {
		for &t in tokens do sparse_multiline_tokens_destroy(&t)
		return
	}
	changed := text_model_validate_range(p.text_model, sparse_tokens_store_set_partial(&p.semantic_tokens, range, tokens))
	forget_lines(p)
	ranges := [1]Line_Number_Range{{changed.start_line_number, changed.end_line_number}}
	emit_model_tokens_changed_event(p, {true, ranges[:]})
}

// #endregion
// #region Words

// The word is borrowed until the next edit.
tokenization_text_model_part_get_word_at_position :: proc(p: ^Tokenization_Text_Model_Part, raw_position: Position) -> (word: Word_At_Position, ok: bool) {
	text_model_part_assert_not_disposed(p)
	Request :: struct {
		tokens:  Line_Tokens,
		service: ^Language_Configuration_Service,
	}
	position := text_model_validate_position(p.text_model, raw_position)
	request := Request{tokenization_text_model_part_get_line_tokens(p, position.line_number), p.language_configuration}
	return get_word_at_column(position.column, raw_position.column, &request, proc(data: rawptr, offset: int) -> Line_Word_Scope {
		r := (^Request)(data)
		return scoped_line_tokens_get_word_scope(create_scoped_line_tokens(r.tokens, offset), r.service)
	}).?
}

tokenization_text_model_part_get_word_until_position :: proc(p: ^Tokenization_Text_Model_Part, position: Position) -> Word_At_Position {
	word, ok := tokenization_text_model_part_get_word_at_position(p, position)
	if !ok do return {"", position.column, position.column}
	return {word.word[:clamp(position.column - word.start_column, 0, len(word.word))], word.start_column, position.column}
}

// #endregion
// #region Language

tokenization_text_model_part_get_language_id :: proc(p: ^Tokenization_Text_Model_Part) -> string {return p.language_id}

tokenization_text_model_part_get_language_id_at_position :: proc(p: ^Tokenization_Text_Model_Part, line_number, column: int) -> string {
	position := text_model_validate_position(p.text_model, {line_number, column})
	tokens := tokenization_text_model_part_get_line_tokens(p, position.line_number)
	return line_tokens_get_language_id(tokens, line_tokens_find_token_index_at_offset(tokens, position.column - 1))
}

// source "" = "api".
tokenization_text_model_part_set_language_id :: proc(p: ^Tokenization_Text_Model_Part, language_id: string, source := "") {
	if p.language_id == language_id do return // There's nothing to do
	e := Model_Language_Changed_Event {
		old_language = p.language_id,
		new_language = strings.clone(language_id, virtual.arena_allocator(&p.language_ids)),
		source       = source if source != "" else "api",
	}
	p.language_id = e.new_language
	syntax_tokens_reset(&p.tokens, p.language_service, p.language_id)
	bracket_pairs_text_model_part_handle_did_change_language(p.bracket_pairs, e)
	base.fire(&p.text_model.on_did_change_language, e)
	base.fire(&p.text_model.on_did_change_language_configuration, Model_Language_Configuration_Changed_Event{})
}

// #endregion
