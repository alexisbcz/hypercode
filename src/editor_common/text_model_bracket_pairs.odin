// Ported from vscode/src/vs/editor/common/textModelBracketPairs.ts (MIT)
// `IBracketPairsTextModelPart` is `^Bracket_Pairs_Text_Model_Part` (bracket_pairs_impl.odin).
package editor_common

// `OpeningBracketKind | ClosingBracketKind`
Bracket_Kind :: union {
	^Opening_Bracket_Kind,
	^Closing_Bracket_Kind,
}

Found_Bracket :: struct {
	range:        Range,
	bracket_info: Bracket_Kind,
}

Bracket_Info :: struct {
	range:                                  Range,
	nesting_level:                          int, // 0-based
	nesting_level_of_equal_bracket_type:    int,
	is_invalid:                             bool,
}

Bracket_Pair_Info :: struct {
	range:                               Range,
	opening_bracket_range:               Range,
	closing_bracket_range:               Maybe(Range),
	nesting_level:                       int, // 0-based
	nesting_level_of_equal_bracket_type: int,
	// Languages own these.
	opening_bracket_info:                ^Opening_Bracket_Kind,
	closing_bracket_info:                ^Closing_Bracket_Kind, // nil if the pair is not closed
}

Bracket_Pair_With_Min_Indentation_Info :: struct {
	using pair:                     Bracket_Pair_Info,
	min_visible_column_indentation: int, // 0-based; -1 if not requested
}
