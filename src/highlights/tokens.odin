// Ported from pierre/packages/highlights/lib/{tokens,languages}.ts (Apache-2.0)
package highlights

import "core:strings"

// One coloured run of a line. It starts where the previous run ends, or at 0.
Token_Run :: struct {
	end:      u32, // UTF-16 offset in the line, exclusive
	type:     Token_Type,
	language: u16, // Language_Id of the embedded language, or of the document
}

// What bracket matching, auto-closing and the comment commands need to know about a token.
Token_Class :: enum u8 {
	Other,
	Comment,
	String,
	Regex,
}

token_class :: proc(type: Token_Type) -> Token_Class {
	#partial switch type {
	case .Comment, .Comment_Doc:
		return .Comment
	case .String, .String_Escape, .String_Special, .String_Special_Symbol:
		return .String
	case .String_Regex:
		return .Regex
	}
	return .Other
}

// The name themes use, such as "keyword.control".
token_type_name :: proc(type: Token_Type) -> string {
	return TOKEN_TYPE_NAMES[type]
}

token_type_by_name :: proc(name: string) -> (Token_Type, bool) {
	for n, type in TOKEN_TYPE_NAMES {
		if n == name do return type, true
	}
	return .None, false
}

// The run that covers a UTF-16 column. At or past the end it is the last run.
token_at :: proc(runs: []Token_Run, column: int) -> (run: Token_Run, start: int, ok: bool) {
	if len(runs) == 0 do return
	lo, hi := 0, len(runs) - 1
	for lo < hi {
		mid := (lo + hi) / 2
		if int(runs[mid].end) <= column {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return runs[lo], int(runs[lo - 1].end) if lo > 0 else 0, true
}

// The parts of a line in comments, strings and regular expressions, joined where they touch: UTF-16
// offsets, end exclusive. Bracket matching skips them.
bracket_ignored_ranges :: proc(runs: []Token_Run, allocator := context.allocator) -> [][2]u32 {
	ranges := make([dynamic][2]u32, allocator)
	start: u32
	for run in runs {
		if token_class(run.type) != .Other {
			if n := len(ranges); n > 0 && ranges[n - 1][1] >= start {
				ranges[n - 1][1] = run.end
			} else {
				append(&ranges, [2]u32{start, run.end})
			}
		}
		start = run.end
	}
	return ranges[:]
}

// The language with this name or alias, ignoring ASCII case.
language_by_name :: proc(name: string) -> (Language_Id, bool) {
	if len(name) == 0 || len(name) > 18 do return LANGUAGE_PLAIN, false
	for names, id in LANGUAGE_NAMES {
		for candidate in names {
			if len(candidate) == len(name) && strings.equal_fold(candidate, name) do return Language_Id(id), true
		}
	}
	return LANGUAGE_PLAIN, false
}

language_name :: proc(language: Language_Id) -> string {
	return LANGUAGE_NAMES[language][0]
}

// The canonical name first, then the aliases.
language_names :: proc(language: Language_Id) -> []string {
	return LANGUAGE_NAMES[language]
}

// False while a language has no lexer yet; its text is one plain token.
language_is_ported :: proc(language: Language_Id) -> bool {
	return LANGUAGE_PORTED[language]
}
