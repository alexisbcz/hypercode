// Ported from vscode/src/vs/editor/common/languages/supports/onEnter.ts (MIT)
package editor_common

import "hc:base"
import "hc:regex"

@(private = "file")
Processed_Bracket_Pair :: struct {
	open:  ^Lazy_Reg_Exp, // the bracket at the end of the text
	close: ^Lazy_Reg_Exp, // the bracket at the start of the text
}

On_Enter_Support :: struct {
	brackets:      []Processed_Bracket_Pair,
	reg_exp_rules: []On_Enter_Rule,
}

@(private = "file")
default_brackets := [?]Character_Pair{{"(", ")"}, {"{", "}"}, {"[", "]"}}

// Borrows the rules. Everything else comes from `allocator`, which should be an arena.
on_enter_support_create :: proc(brackets: Maybe([]Character_Pair), rules: []On_Enter_Rule, allocator := context.allocator) -> (s: On_Enter_Support) {
	pairs := brackets.? or_else default_brackets[:]
	s.reg_exp_rules = rules
	s.brackets = make([]Processed_Bracket_Pair, len(pairs), allocator)
	for pair, i in pairs {
		open := regex.escape_reg_exp_characters(pair[0], context.temp_allocator)
		close := regex.escape_reg_exp_characters(pair[1], context.temp_allocator)
		// upstream looks at the escaped text, whose first unit is a backslash for most brackets
		open_boundary: string16 = "\\b" if len(open) > 0 && is_word_unit(open[0]) else ""
		close_boundary: string16 = "\\b" if len(close) > 0 && is_word_unit(close[len(close) - 1]) else ""
		s.brackets[i] = {
			open = lazy_reg_exp_create(base.text_join([]string16{open_boundary, open, "\\s*$"}, "", context.temp_allocator), {}, allocator),
			close = lazy_reg_exp_create(base.text_join([]string16{"^\\s*", close, close_boundary}, "", context.temp_allocator), {}, allocator),
		}
	}
	return
}

@(private = "file")
is_word_unit :: proc(u: u16) -> bool {return base.text_is_word_char(u32(u))}

on_enter_support_on_enter :: proc(
	s: ^On_Enter_Support,
	auto_indent: Editor_Auto_Indent_Strategy,
	previous_line_text, before_enter_text, after_enter_text: string16,
) -> (
	action: Enter_Action,
	ok: bool,
) {
	// (1): the rules
	if auto_indent >= .Advanced {
		matches :: proc(r: ^Lazy_Reg_Exp, text: string16) -> bool {return r == nil || lazy_reg_exp_test(r, text)}
		for rule in s.reg_exp_rules {
			if matches(rule.before_text, before_enter_text) &&
			   matches(rule.after_text, after_enter_text) &&
			   matches(rule.previous_line_text, previous_line_text) {
				return rule.action, true
			}
		}
	}
	if auto_indent >= .Brackets && len(before_enter_text) > 0 {
		// (2): special indent-outdent
		if len(after_enter_text) > 0 do for b in s.brackets {
			if lazy_reg_exp_test(b.open, before_enter_text) && lazy_reg_exp_test(b.close, after_enter_text) {
				return {indent_action = .Indent_Outdent}, true
			}
		}
		// (4): open bracket based logic
		for b in s.brackets do if lazy_reg_exp_test(b.open, before_enter_text) do return {indent_action = .Indent}, true
	}
	return
}
