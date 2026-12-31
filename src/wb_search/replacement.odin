// Written for Hypercode; behaviour follows vscode/src/vs/workbench/services/search/common/replace.ts (MIT)
// What a match becomes. Immutable; a copy works on another thread.
package wb_search

import "core:strings"
import "hc:base"
import "hc:regex"

@(private)
Replacement :: struct {
	text:          string, // owned, as typed
	pattern:       regex.Replace_Pattern,
	preserve_case: bool,
}

// `for_pattern` tells whether "$1", "\n" and the like mean something.
@(private)
replacement_create :: proc(text: string, for_pattern: ^Compiled_Pattern, preserve_case: bool) -> ^Replacement {
	h := heap()
	r := new(Replacement, h)
	r.text, r.preserve_case = strings.clone(text, h), preserve_case
	units := base.string_to_utf16(text, context.temp_allocator)
	if for_pattern != nil && for_pattern.source.is_regex && for_pattern.program != nil do r.pattern = regex.parse_replace_string(units, for_pattern.program.names, h)
	else do r.pattern = regex.replace_pattern_from_static_value(units, h)
	return r
}

@(private)
replacement_destroy :: proc(r: ^Replacement) {
	if r == nil do return
	regex.replace_pattern_destroy(&r.pattern)
	delete(r.text, heap())
	free(r, heap())
}

@(private)
replacement_build :: proc(r: ^Replacement, matches: []string16, allocator := context.allocator) -> string16 {
	return regex.build_replace_string(r.pattern, matches, r.preserve_case, allocator)
}

// For showing only: groups are found again in the preview, which may not have all of the line. Main thread, temp allocator.
@(private)
replacement_preview :: proc(r: ^Replacement, pattern: ^Compiled_Pattern, m: ^Search_Match) -> string {
	t := context.temp_allocator
	inside := base.string_to_utf16(m.preview[m.highlight[0]:m.highlight[1]], t)
	matches := make([]string16, 1, t)
	matches[0] = inside
	if pattern.program != nil && !m.is_long {
		matcher: regex.Matcher
		regex.matcher_init(&matcher, t)
		matcher.step_budget = 200_000
		line := base.string_to_utf16(m.preview, t)
		input := regex.input_from_string16(line)
		start := base.utf16_length(m.preview[:m.highlight[0]])
		if found, status := regex.exec(&matcher, pattern.program, input, start, true); status == .Match do matches = regex.match_strings(input, found, t)
		else {
			alone := regex.input_from_string16(inside)
			if again, second := regex.exec(&matcher, pattern.program, alone, 0, true); second == .Match do matches = regex.match_strings(alone, again, t)
		}
	}
	return base.utf16_to_string(replacement_build(r, matches, t), t)
}
