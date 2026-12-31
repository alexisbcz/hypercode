// Ported from vscode/src/vs/editor/common/languages/supports/languageBracketsConfiguration.ts (MIT)
package editor_common

import "base:runtime"
import "core:slice"

// All bracket information of one language. Immutable. Kinds are compared by pointer and live as long as the configuration.
Language_Brackets_Configuration :: struct {
	language_id:      string,
	opening_brackets: []^Opening_Bracket_Kind, // no two have the same text
	closing_brackets: []^Closing_Bracket_Kind, // no two have the same text
	bracket_reg_exps: [2]^Lazy_Reg_Exp, // without and with the flag `g`; made when they are first needed
	allocator:        runtime.Allocator,
}

Opening_Bracket_Kind :: struct {
	config:          ^Language_Brackets_Configuration,
	bracket_text:    string16,
	opened_brackets: [dynamic]^Closing_Bracket_Kind, // a set in insertion order
}

Closing_Bracket_Kind :: struct {
	config:                     ^Language_Brackets_Configuration,
	bracket_text:               string16,
	opening_brackets:           [dynamic]^Opening_Bracket_Kind, // not empty: all brackets that this one closes
	opening_colorized_brackets: [dynamic]^Opening_Bracket_Kind,
}

// `allocator` should be an arena: there is no destroy. Texts are borrowed from `config`.
language_brackets_configuration_create :: proc(
	language_id: string,
	config: ^Language_Configuration,
	allocator := context.allocator,
) -> ^Language_Brackets_Configuration {
	c := new(Language_Brackets_Configuration, allocator)
	c.language_id = language_id
	c.allocator = allocator
	opening := make([dynamic]^Opening_Bracket_Kind, allocator)
	closing := make([dynamic]^Closing_Bracket_Kind, allocator)

	add :: proc(set: ^[dynamic]$T, value: T) {
		if !slice.contains(set[:], value) do append(set, value)
	}
	pair_kinds :: proc(
		c: ^Language_Brackets_Configuration,
		opening: ^[dynamic]^Opening_Bracket_Kind,
		closing: ^[dynamic]^Closing_Bracket_Kind,
		pair: Character_Pair,
	) -> (
		open: ^Opening_Bracket_Kind,
		close: ^Closing_Bracket_Kind,
	) {
		allocator := opening.allocator
		for k in opening do if k.bracket_text == pair[0] do open = k
		if open == nil {
			open = new(Opening_Bracket_Kind, allocator)
			open^ = {config = c, bracket_text = pair[0]}
			open.opened_brackets.allocator = allocator
			append(opening, open)
		}
		for k in closing do if k.bracket_text == pair[1] do close = k
		if close == nil {
			close = new(Closing_Bracket_Kind, allocator)
			close^ = {config = c, bracket_text = pair[1]}
			close.opening_brackets.allocator = allocator
			close.opening_colorized_brackets.allocator = allocator
			append(closing, close)
		}
		add(&open.opened_brackets, close)
		add(&close.opening_brackets, open)
		return
	}

	brackets := config.brackets.? or_else nil
	for pair in brackets do if len(pair[0]) > 0 && len(pair[1]) > 0 do pair_kinds(c, &opening, &closing, pair)

	// Colorized brackets are brackets too. If they are not configured: take all brackets except `<` ... `>`, which many
	// languages set as a bracket pair even though they also use it as a comparison operator.
	// https://github.com/microsoft/vscode/issues/132476
	colorized, configured := config.colorized_bracket_pairs.?
	if !configured do colorized = brackets
	for pair in colorized {
		if len(pair[0]) == 0 || len(pair[1]) == 0 do continue
		if !configured && pair[0] == "<" && pair[1] == ">" do continue
		open, close := pair_kinds(c, &opening, &closing, pair)
		add(&close.opening_colorized_brackets, open)
	}
	c.opening_brackets = opening[:]
	c.closing_brackets = closing[:]
	return c
}

language_brackets_configuration_get_opening_bracket_info :: proc(c: ^Language_Brackets_Configuration, bracket_text: string16) -> ^Opening_Bracket_Kind {
	for k in c.opening_brackets do if k.bracket_text == bracket_text do return k
	return nil
}

language_brackets_configuration_get_closing_bracket_info :: proc(c: ^Language_Brackets_Configuration, bracket_text: string16) -> ^Closing_Bracket_Kind {
	for k in c.closing_brackets do if k.bracket_text == bracket_text do return k
	return nil
}

// The opening bracket wins if the text is both. Both nil if it is no bracket.
language_brackets_configuration_get_bracket_info :: proc(
	c: ^Language_Brackets_Configuration,
	bracket_text: string16,
) -> (
	opening: ^Opening_Bracket_Kind,
	closing: ^Closing_Bracket_Kind,
) {
	opening = language_brackets_configuration_get_opening_bracket_info(c, bracket_text)
	if opening == nil do closing = language_brackets_configuration_get_closing_bracket_info(c, bracket_text)
	return
}

// Matches every bracket. Made once and owned by the configuration.
language_brackets_configuration_get_bracket_reg_exp :: proc(c: ^Language_Brackets_Configuration, global := false) -> ^Lazy_Reg_Exp {
	cached := &c.bracket_reg_exps[int(global)]
	if cached^ == nil {
		texts := make([dynamic]string16, context.temp_allocator)
		for k in c.opening_brackets do append(&texts, k.bracket_text)
		for k in c.closing_brackets do append(&texts, k.bracket_text)
		cached^ = create_bracket_or_reg_exp(texts[:], {global = global}, c.allocator)
	}
	return cached^
}

bracket_kind_language_id :: proc {
	opening_bracket_kind_language_id,
	closing_bracket_kind_language_id,
}
opening_bracket_kind_language_id :: proc(k: ^Opening_Bracket_Kind) -> string {return k.config.language_id}
closing_bracket_kind_language_id :: proc(k: ^Closing_Bracket_Kind) -> string {return k.config.language_id}

// False if the two come from different configurations.
closing_bracket_kind_closes :: proc(k: ^Closing_Bracket_Kind, other: ^Opening_Bracket_Kind) -> bool {
	return other.config == k.config && slice.contains(k.opening_brackets[:], other)
}

closing_bracket_kind_closes_colorized :: proc(k: ^Closing_Bracket_Kind, other: ^Opening_Bracket_Kind) -> bool {
	return other.config == k.config && slice.contains(k.opening_colorized_brackets[:], other)
}

// Borrowed.
closing_bracket_kind_get_opening_brackets :: proc(k: ^Closing_Bracket_Kind) -> []^Opening_Bracket_Kind {return k.opening_brackets[:]}
