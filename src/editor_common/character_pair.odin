// Ported from vscode/src/vs/editor/common/languages/supports/characterPair.ts (MIT)
package editor_common

DEFAULT_AUTOCLOSE_BEFORE_LANGUAGE_DEFINED_QUOTES :: ";:.,=}])> \n\t"
DEFAULT_AUTOCLOSE_BEFORE_LANGUAGE_DEFINED_BRACKETS :: "'\"`;:.,=}])> \n\t"
DEFAULT_AUTOCLOSE_BEFORE_WHITESPACE :: " \n\t"

Character_Pair_Support :: struct {
	auto_closing_pairs:             []Standard_Auto_Closing_Pair_Conditional,
	surrounding_pairs:              []Auto_Closing_Pair,
	auto_close_before_for_quotes:   string16,
	auto_close_before_for_brackets: string16,
}

// The texts are borrowed from `config`, the lists come from `allocator`.
character_pair_support_create :: proc(config: ^Language_Configuration, allocator := context.allocator) -> (s: Character_Pair_Support) {
	pairs := make([dynamic]Standard_Auto_Closing_Pair_Conditional, allocator)
	if configured, ok := config.auto_closing_pairs.?; ok {
		for p in configured do append(&pairs, Standard_Auto_Closing_Pair_Conditional{open = p.open, close = p.close, before_text = p.before_text, not_in_tokens = p.not_in_tokens})
	} else if brackets, has_brackets := config.brackets.?; has_brackets {
		for b in brackets do append(&pairs, Standard_Auto_Closing_Pair_Conditional{open = b[0], close = b[1]})
	}
	if doc, ok := config.electric_character_doc_comment.?; ok {
		// legacy, only partially supported
		append(&pairs, Standard_Auto_Closing_Pair_Conditional{open = doc.open, close = doc.close})
	}
	s.auto_closing_pairs = pairs[:]

	s.auto_close_before_for_quotes = DEFAULT_AUTOCLOSE_BEFORE_LANGUAGE_DEFINED_QUOTES
	s.auto_close_before_for_brackets = DEFAULT_AUTOCLOSE_BEFORE_LANGUAGE_DEFINED_BRACKETS
	if len(config.auto_close_before) > 0 {
		s.auto_close_before_for_quotes = config.auto_close_before
		s.auto_close_before_for_brackets = config.auto_close_before
	}

	if surrounding, ok := config.surrounding_pairs.?; ok {
		s.surrounding_pairs = surrounding
	} else {
		s.surrounding_pairs = make([]Auto_Closing_Pair, len(pairs), allocator)
		for p, i in pairs do s.surrounding_pairs[i] = {p.open, p.close}
	}
	return
}

character_pair_support_get_auto_close_before_set :: proc(s: ^Character_Pair_Support, for_quotes: bool) -> string16 {
	return s.auto_close_before_for_quotes if for_quotes else s.auto_close_before_for_brackets
}
