// Ported from vscode/src/vs/editor/common/languages/supports/indentRules.ts (MIT)
package editor_common

Indent_Metadata_Flag :: enum u8 {
	Increase,
	Decrease,
	Indent_Next_Line,
	Unindent,
}
// `IndentConsts`: a set instead of a mask.
Indent_Metadata :: bit_set[Indent_Metadata_Flag;u8]

Indent_Rules_Support :: struct {
	indentation_rules: ^Indentation_Rule,
}

@(private = "file")
matches :: proc(pattern: ^Lazy_Reg_Exp, text: string16) -> bool {
	return pattern != nil && lazy_reg_exp_test(pattern, text)
}

indent_rules_support_should_increase :: proc(s: ^Indent_Rules_Support, text: string16) -> bool {
	return matches(s.indentation_rules.increase_indent_pattern, text)
}

indent_rules_support_should_decrease :: proc(s: ^Indent_Rules_Support, text: string16) -> bool {
	return matches(s.indentation_rules.decrease_indent_pattern, text)
}

indent_rules_support_should_indent_next_line :: proc(s: ^Indent_Rules_Support, text: string16) -> bool {
	return matches(s.indentation_rules.indent_next_line_pattern, text)
}

indent_rules_support_should_ignore :: proc(s: ^Indent_Rules_Support, text: string16) -> bool {
	return matches(s.indentation_rules.un_indented_line_pattern, text)
}

indent_rules_support_get_indent_metadata :: proc(s: ^Indent_Rules_Support, text: string16) -> (metadata: Indent_Metadata) {
	if indent_rules_support_should_increase(s, text) do metadata += {.Increase}
	if indent_rules_support_should_decrease(s, text) do metadata += {.Decrease}
	if indent_rules_support_should_indent_next_line(s, text) do metadata += {.Indent_Next_Line}
	if indent_rules_support_should_ignore(s, text) do metadata += {.Unindent}
	return
}
