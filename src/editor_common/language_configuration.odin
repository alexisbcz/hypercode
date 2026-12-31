// Ported from vscode/src/vs/editor/common/languages/languageConfiguration.ts (MIT)
package editor_common

import "base:runtime"
import "core:strings"

import "hc:base"
import "hc:regex"

// ---- regular expressions of language configurations

// A RegExp that is compiled when it is first used. Main thread only; the program it returns is immutable, so worker jobs
// may use it with their own matcher. A pattern that does not compile matches nothing (upstream throws where it is created).
Lazy_Reg_Exp :: struct {
	source:    string16,
	flags:     regex.Flags,
	regex:     regex.Regex, // see lazy_reg_exp_regex
	compiled:  bool,
	allocator: runtime.Allocator,
}

// Copies `source`. Free with lazy_reg_exp_destroy, or drop it with the arena behind `allocator`.
lazy_reg_exp_create :: proc(source: string16, flags: regex.Flags = {}, allocator := context.allocator) -> ^Lazy_Reg_Exp {
	r := new(Lazy_Reg_Exp, allocator)
	r^ = {source = base.text_clone(source, allocator), flags = flags, allocator = allocator}
	return r
}

lazy_reg_exp_destroy :: proc(r: ^Lazy_Reg_Exp) {
	if r == nil do return
	if r.regex.program != nil do regex.program_destroy(r.regex.program)
	base.text_delete_utf16(r.source, r.allocator)
	free(r, r.allocator)
}

// nil if the pattern is invalid.
lazy_reg_exp_program :: proc(r: ^Lazy_Reg_Exp) -> ^regex.Program {
	if !r.compiled {
		r.compiled = true
		program, err := regex.compile(r.source, r.flags, r.allocator)
		if err.kind == .None {
			r.regex = {program = program, matcher = shared_matcher()}
		} else {
			pattern := base.utf16_to_string(r.source, context.temp_allocator)
			message := strings.concatenate({"Invalid regular expression: /", pattern, "/"}, context.temp_allocator)
			base.on_unexpected_error(base.error_create(message))
		}
	}
	return r.regex.program
}

// A stateful RegExp object with the matcher of the main thread. nil if the pattern is invalid.
lazy_reg_exp_regex :: proc(r: ^Lazy_Reg_Exp) -> ^regex.Regex {
	return &r.regex if lazy_reg_exp_program(r) != nil else nil
}

@(private = "file")
main_thread_matcher: regex.Matcher

@(private = "file")
shared_matcher :: proc() -> ^regex.Matcher {
	if main_thread_matcher.allocator.procedure == nil do regex.matcher_init(&main_thread_matcher, runtime.heap_allocator())
	return &main_thread_matcher
}

// The captures are borrowed until the next lazy_reg_exp_exec or _test. Ignores `lastIndex`: always starts at `start`.
lazy_reg_exp_exec :: proc(r: ^Lazy_Reg_Exp, text: string16, start := 0) -> (match: regex.Match, ok: bool) {
	program := lazy_reg_exp_program(r)
	if program == nil do return
	status: regex.Status
	match, status = regex.exec(shared_matcher(), program, regex.input(text), start, .Sticky in program.flags)
	return match, status == .Match
}

lazy_reg_exp_test :: proc(r: ^Lazy_Reg_Exp, text: string16) -> bool {
	_, ok := lazy_reg_exp_exec(r, text)
	return ok
}

// ---- configuration

// A pair like the opening and closing brackets.
Character_Pair :: [2]string16

Comment_Rule :: struct {
	line_comment:           string16, // like `//`; "" = none
	line_comment_no_indent: bool, // the token belongs in the first column
	block_comment:          Maybe(Character_Pair),
}

// What a language configures for editing. nil and "" mean "not configured", which is different from an empty list. The
// registry borrows the configuration and everything in it until the registration is disposed.
Language_Configuration :: struct {
	comments:                      Maybe(Comment_Rule),
	brackets:                      Maybe([]Character_Pair),
	word_pattern:                  ^Lazy_Reg_Exp,
	indentation_rules:             ^Indentation_Rule,
	on_enter_rules:                Maybe([]On_Enter_Rule),
	auto_closing_pairs:            Maybe([]Auto_Closing_Pair_Conditional), // nil: the brackets
	surrounding_pairs:             Maybe([]Auto_Closing_Pair), // nil: the auto closing pairs
	colorized_bracket_pairs:       Maybe([]Character_Pair), // nil: the brackets
	// The characters that must follow the cursor for auto closing with the strategy .Language_Defined: usually those that
	// cannot start an expression.
	auto_close_before:             string16,
	folding:                       Maybe(Folding_Rules),
	electric_character_doc_comment: Maybe(Doc_Comment), // `__electricCharacterSupport.docComment`; deprecated
}

Indentation_Rule :: struct {
	decrease_indent_pattern:  ^Lazy_Reg_Exp, // all lines from this one on are unindented once
	increase_indent_pattern:  ^Lazy_Reg_Exp, // all lines after this one are indented once
	indent_next_line_pattern: ^Lazy_Reg_Exp, // only the next line is indented once; may be nil
	un_indented_line_pattern: ^Lazy_Reg_Exp, // the line keeps its indentation and no other rule is evaluated; may be nil
}

// Region markers such as `#region`. Tested on every line: the patterns should start with `^`.
Folding_Markers :: struct {
	start: ^Lazy_Reg_Exp,
	end:   ^Lazy_Reg_Exp,
}

Folding_Rules :: struct {
	off_side: bool, // blocks are expressed by indentation: empty lines belong to the next block
	markers:  Maybe(Folding_Markers),
}

// Runs when all given patterns match.
On_Enter_Rule :: struct {
	before_text:        ^Lazy_Reg_Exp, // the text before the cursor
	after_text:         ^Lazy_Reg_Exp, // the text after the cursor; may be nil
	previous_line_text: ^Lazy_Reg_Exp, // the line above; may be nil
	action:             Enter_Action,
}

Doc_Comment :: struct {
	open:  string16,
	close: string16,
}

Auto_Closing_Pair :: struct {
	open:  string16,
	close: string16,
}

Auto_Closing_Pair_Not_In :: enum u8 {
	String,
	Comment,
	Regex,
}

Auto_Closing_Pair_Conditional :: struct {
	using pair:  Auto_Closing_Pair,
	not_in_tokens:bit_set[Auto_Closing_Pair_Not_In;u8],
	before_text: ^Lazy_Reg_Exp, // may be nil
}

Indent_Action :: enum u8 {
	None           = 0, // copy the indentation of the previous line
	Indent         = 1, // indent once
	Indent_Outdent = 2, // two new lines: the first indented, with the cursor, the second at the same level
	Outdent        = 3, // outdent once
}

Enter_Action :: struct {
	indent_action: Indent_Action,
	append_text:   string16, // after the new line and its indentation
	remove_text:   int, // characters to remove from the indentation of the new line
}

Complete_Enter_Action :: struct {
	indent_action: Indent_Action,
	append_text:   string16,
	remove_text:   int,
	indentation:   string16, // the line's indentation without remove_text
}

// ---- auto closing pairs

Standard_Auto_Closing_Pair_Conditional :: struct {
	open:                       string16,
	close:                      string16,
	before_text:                ^Lazy_Reg_Exp, // may be nil
	not_in_tokens:              bit_set[Auto_Closing_Pair_Not_In;u8],
	neutral_character:          string16,
	neutral_character_searched: bool,
}

standard_auto_closing_pair_conditional_should_auto_close_before :: proc(p: ^Standard_Auto_Closing_Pair_Conditional, text: string16) -> bool {
	return p.before_text == nil || lazy_reg_exp_test(p.before_text, text)
}

standard_auto_closing_pair_conditional_is_ok :: proc(p: ^Standard_Auto_Closing_Pair_Conditional, token: Standard_Token_Type) -> bool {
	switch token {
	case .Other: return true
	case .Comment: return .Comment not_in p.not_in_tokens
	case .String: return .String not_in p.not_in_tokens
	case .Reg_Ex: return .Regex not_in p.not_in_tokens
	}
	return false
}

standard_auto_closing_pair_conditional_should_auto_close :: proc(
	p: ^Standard_Auto_Closing_Pair_Conditional,
	tokens: Scoped_Line_Tokens,
	column: int,
) -> bool {
	if scoped_line_tokens_get_token_count(tokens) == 0 do return true // always complete on an empty line
	token_index := scoped_line_tokens_find_token_index_at_offset(tokens, column - 2)
	return standard_auto_closing_pair_conditional_is_ok(p, scoped_line_tokens_get_standard_token_type(tokens, token_index))
}

// A character of [0-9a-zA-Z] that is neither in the open nor in the close text.
standard_auto_closing_pair_conditional_find_neutral_character :: proc(p: ^Standard_Auto_Closing_Pair_Conditional) -> (character: string16, ok: bool) {
	if !p.neutral_character_searched {
		p.neutral_character_searched = true
		candidates: string16 = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
		for i in 0 ..< len(candidates) {
			c := candidates[i:i + 1]
			if !base.text_includes(p.open, c) && !base.text_includes(p.close, c) {
				p.neutral_character = c
				break
			}
		}
	}
	return p.neutral_character, len(p.neutral_character) > 0
}

// The pairs by either end of open and close. The keys are single UTF-16 units. Pairs keep their order.
Auto_Closing_Pairs :: struct {
	auto_closing_pairs_open_by_start:     map[string16][dynamic]^Standard_Auto_Closing_Pair_Conditional, // first unit of open
	auto_closing_pairs_open_by_end:       map[string16][dynamic]^Standard_Auto_Closing_Pair_Conditional, // last unit of open
	auto_closing_pairs_close_by_start:    map[string16][dynamic]^Standard_Auto_Closing_Pair_Conditional, // first unit of close
	auto_closing_pairs_close_by_end:      map[string16][dynamic]^Standard_Auto_Closing_Pair_Conditional, // last unit of close
	auto_closing_pairs_close_single_char: map[string16][dynamic]^Standard_Auto_Closing_Pair_Conditional, // close; only one-unit pairs
}

// Borrows the pairs. Free with auto_closing_pairs_destroy.
auto_closing_pairs_create :: proc(pairs: []Standard_Auto_Closing_Pair_Conditional, allocator := context.allocator) -> ^Auto_Closing_Pairs {
	append_entry :: proc(
		target: ^map[string16][dynamic]^Standard_Auto_Closing_Pair_Conditional,
		key: string16,
		value: ^Standard_Auto_Closing_Pair_Conditional,
		allocator: runtime.Allocator,
	) {
		if key not_in target do target[key] = make([dynamic]^Standard_Auto_Closing_Pair_Conditional, allocator)
		append(&target[key], value)
	}
	first :: proc(s: string16) -> string16 {return s[:min(1, len(s))]}
	last :: proc(s: string16) -> string16 {return s[max(0, len(s) - 1):]}

	out := new(Auto_Closing_Pairs, allocator)
	out.auto_closing_pairs_open_by_start.allocator = allocator
	out.auto_closing_pairs_open_by_end.allocator = allocator
	out.auto_closing_pairs_close_by_start.allocator = allocator
	out.auto_closing_pairs_close_by_end.allocator = allocator
	out.auto_closing_pairs_close_single_char.allocator = allocator
	for &pair in pairs {
		append_entry(&out.auto_closing_pairs_open_by_start, first(pair.open), &pair, allocator)
		append_entry(&out.auto_closing_pairs_open_by_end, last(pair.open), &pair, allocator)
		append_entry(&out.auto_closing_pairs_close_by_start, first(pair.close), &pair, allocator)
		append_entry(&out.auto_closing_pairs_close_by_end, last(pair.close), &pair, allocator)
		if len(pair.close) == 1 && len(pair.open) == 1 {
			append_entry(&out.auto_closing_pairs_close_single_char, pair.close, &pair, allocator)
		}
	}
	return out
}

auto_closing_pairs_destroy :: proc(p: ^Auto_Closing_Pairs, allocator := context.allocator) {
	for m in ([?]map[string16][dynamic]^Standard_Auto_Closing_Pair_Conditional {
			p.auto_closing_pairs_open_by_start,
			p.auto_closing_pairs_open_by_end,
			p.auto_closing_pairs_close_by_start,
			p.auto_closing_pairs_close_by_end,
			p.auto_closing_pairs_close_single_char,
		}) {
		for _, list in m do delete(list)
		delete(m)
	}
	free(p, allocator)
}
