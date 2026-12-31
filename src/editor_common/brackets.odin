// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/brackets.ts (MIT)
//
// Brackets are found with a table of first characters instead of a regular expression. The order in which they are tried is the
// one of upstream's alternation, so the matches are the same.
package editor_common

import "base:runtime"
import "core:mem/virtual"
import "core:slice"

import "hc:base"

// The brackets of one language. Everything lives in the arena of the Language_Agnostic_Bracket_Tokens.
Bracket_Tokens :: struct {
	entries:      []Bracket_Tokens_Entry, // in the order in which they are tried
	first_units:  [128]bool, // ASCII units that an entry may start with, in either case
	any_non_ascii: bool, // an entry starts with something else
}

@(private)
Bracket_Tokens_Entry :: struct {
	text:                  string16, // lower case
	token:                 Bracket_Token,
	word_start, word_end:  bool, // must start or end at a word boundary
}

// What the tokenizer returns.
Bracket_Token_Kind :: enum u8 {
	Text,
	Opening_Bracket,
	Closing_Bracket,
}

Bracket_Token :: struct {
	length:      Length,
	kind:        Bracket_Token_Kind,
	// If this token is an opening bracket, this is the id of the opening bracket.
	// If this token is a closing bracket, this is the id of the first opening bracket that is closed by this bracket.
	// Otherwise, it is -1.
	bracket_id:  int,
	// If this token is an opening bracket, this just contains `bracket_id`.
	// If this token is a closing bracket, this lists all opening bracket ids, that it closes.
	// Otherwise, it is empty.
	bracket_ids: Small_Immutable_Set,
	ast_node:    ^Ast_Node, // not nil, but the node of a text is only made when it is needed
}

@(private = "file")
create_from_language :: proc(b: ^Language_Agnostic_Bracket_Tokens, config: ^Language_Brackets_Configuration) -> ^Bracket_Tokens {
	get_id :: proc(b: ^Language_Agnostic_Bracket_Tokens, language_id: string, text: string16) -> int {
		key: [dynamic]u8
		defer delete(key)
		append(&key, language_id)
		append(&key, ":::")
		base.text_append(&key, text)
		return dense_key_provider_get_key(&b.keys, string(key[:]))
	}
	bracket_node :: proc(info: Bracket_Kind, length: Length, ids: Small_Immutable_Set, allocator: runtime.Allocator) -> ^Ast_Node {
		n := new(Ast_Node, allocator)
		n.kind = .Bracket
		n.length = length
		n.bracket_info = info
		n.bracket_ids = ids
		return n
	}
	Named_Token :: struct {
		text:  string16,
		token: Bracket_Token,
	}
	allocator := virtual.arena_allocator(&b.arena)
	named: [dynamic]Named_Token
	defer delete(named)
	for opening in config.opening_brackets {
		length := to_length(0, len(opening.bracket_text))
		id := get_id(b, config.language_id, opening.bracket_text)
		ids := small_immutable_set_add(&b.sets, SMALL_IMMUTABLE_SET_EMPTY, id)
		append(&named, Named_Token{opening.bracket_text, {length, .Opening_Bracket, id, ids, bracket_node(opening, length, ids, allocator)}})
	}
	for closing in config.closing_brackets {
		length := to_length(0, len(closing.bracket_text))
		ids := SMALL_IMMUTABLE_SET_EMPTY
		for opening in closing.opening_brackets do ids = small_immutable_set_add(&b.sets, ids, get_id(b, config.language_id, opening.bracket_text))
		first := get_id(b, config.language_id, closing.opening_brackets[0].bracket_text)
		token := Bracket_Token{length, .Closing_Bracket, first, ids, bracket_node(closing, length, ids, allocator)}
		// A text that is both an opening and a closing bracket is a closing one.
		known := false
		for &n in named do if n.text == closing.bracket_text {
			n.token = token
			known = true
		}
		if !known do append(&named, Named_Token{closing.bracket_text, token})
	}
	slice.sort_by(named[:], proc(x, y: Named_Token) -> bool {
		return x.text > y.text
	})

	t := new(Bracket_Tokens, allocator)
	t.entries = make([]Bracket_Tokens_Entry, len(named), allocator)
	for n, i in named {
		text := base.text_to_lower_case(n.text, allocator)
		units := base.text_units(text)
		t.entries[i] = {
			text       = text,
			token      = n.token,
			word_start = is_word_or_space(units[0]),
			word_end   = is_word_or_space(units[len(units) - 1]),
		}
		if units[0] < 128 {
			t.first_units[units[0]] = true
			if units[0] >= 'a' && units[0] <= 'z' do t.first_units[units[0] - 32] = true
		} else {
			t.any_non_ascii = true
		}
	}
	return t
}

@(private = "file")
is_word_or_space :: proc(u: u16) -> bool {return u == ' ' || base.text_is_word_char(u32(u))}

@(private = "file")
lower :: #force_inline proc "contextless" (u: u16) -> u16 {return u + 32 if u >= 'A' && u <= 'Z' else u}

@(private = "file")
is_word_boundary :: proc(text: []u16, at: int) -> bool {
	before := at > 0 && base.text_is_word_char(u32(text[at - 1]))
	after := at < len(text) && base.text_is_word_char(u32(text[at]))
	return before != after
}

// The first bracket in a text, ignoring the case of ASCII letters. Borrowed; nil if there is none.
bracket_tokens_find :: proc(t: ^Bracket_Tokens, text: []u16) -> (token: ^Bracket_Token, index: int) {
	if len(t.entries) == 0 do return nil, -1
	for u, i in text {
		if u < 128 {
			if !t.first_units[u] do continue
		} else if !t.any_non_ascii {
			continue
		}
		next_entry: for &e in t.entries {
			units := base.text_units(e.text)
			if i + len(units) > len(text) do continue
			for c, j in units do if lower(text[i + j]) != c do continue next_entry
			if e.word_start && !is_word_boundary(text, i) do continue
			if e.word_end && !is_word_boundary(text, i + len(units)) do continue
			return &e.token, i
		}
	}
	return nil, -1
}

// The brackets of all languages in a document. Must not move after the first use.
Language_Agnostic_Bracket_Tokens :: struct {
	keys:            Dense_Key_Provider,
	sets:            Small_Immutable_Sets,
	by_language:     map[string]^Bracket_Tokens, // the keys are owned
	last_language:   string,
	last_tokens:     ^Bracket_Tokens,
	configurations:  ^Language_Configuration_Service,
	arena:           virtual.Arena,
	allocator:       runtime.Allocator,
}

language_agnostic_bracket_tokens_init :: proc(b: ^Language_Agnostic_Bracket_Tokens, configurations: ^Language_Configuration_Service, allocator := context.allocator) {
	b^ = {configurations = configurations, allocator = allocator}
	b.by_language.allocator = allocator
	_ = virtual.arena_init_growing(&b.arena, 16 * 1024)
}

language_agnostic_bracket_tokens_destroy :: proc(b: ^Language_Agnostic_Bracket_Tokens) {
	for id in b.by_language do delete(id, b.allocator)
	delete(b.by_language)
	dense_key_provider_destroy(&b.keys)
	small_immutable_sets_destroy(&b.sets)
	virtual.arena_destroy(&b.arena)
}

// Whether the brackets depend on the configuration of a language.
language_agnostic_bracket_tokens_did_language_change :: proc(b: ^Language_Agnostic_Bracket_Tokens, language_id: string) -> bool {
	return language_id in b.by_language
}

language_agnostic_bracket_tokens_get :: proc(b: ^Language_Agnostic_Bracket_Tokens, language_id: string) -> ^Bracket_Tokens {
	if b.last_tokens != nil && b.last_language == language_id do return b.last_tokens
	tokens, ok := b.by_language[language_id]
	if !ok {
		context.allocator = b.allocator
		config := language_configuration_service_get_language_configuration(b.configurations, language_id)
		tokens = create_from_language(b, config.brackets_new)
		key := string(slice.clone(transmute([]u8)language_id, b.allocator))
		b.by_language[key] = tokens
	}
	for key in b.by_language do if key == language_id do b.last_language = key
	b.last_tokens = tokens
	return tokens
}

// nil if the text is no bracket of the language.
language_agnostic_bracket_tokens_get_token :: proc(b: ^Language_Agnostic_Bracket_Tokens, value: string16, language_id: string) -> ^Bracket_Token {
	tokens := language_agnostic_bracket_tokens_get(b, language_id)
	units := base.text_units(value)
	next_entry: for &e in tokens.entries {
		text := base.text_units(e.text)
		if len(text) != len(units) do continue
		for c, i in text do if lower(units[i]) != c do continue next_entry
		return &e.token
	}
	return nil
}
