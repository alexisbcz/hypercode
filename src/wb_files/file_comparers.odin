// Ported from vscode/src/vs/base/common/comparers.ts (MIT)
// The orders of file names for explorer.sortOrderLexicographicOptions. Main thread only, like all collation.
package wb_files

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "hc:base"

Lexicographic_Order :: enum u8 {
	Default,
	Upper,
	Lower,
	Unicode,
}

@(private = "file")
numeric, numeric_ignore_case: base.Intl_Collator
@(private = "file")
has_collators: bool

@(private = "file")
collators_ensure :: proc() {
	if has_collators do return
	has_collators = true
	numeric = base.intl_collator_create({numeric = true})
	numeric_ignore_case = base.intl_collator_create({numeric = true, sensitivity = .Accent})
}

@(private)
file_comparers_shutdown :: proc() {
	if !has_collators do return
	base.intl_collator_destroy(&numeric)
	base.intl_collator_destroy(&numeric_ignore_case)
	has_collators = false
}

@(private = "file")
compare_by_length :: proc(collator: base.Intl_Collator, one, other: string) -> int {
	if one == other do return 0
	a, b := u16s(one), u16s(other)
	if result := base.intl_collator_compare(collator, a, b); result != 0 do return result
	// `foo1` and `foo01` are equivalent: the shorter one first
	return len(a) - len(b)
}

@(private = "file")
compare_case_first :: proc(one, other: string, order: Lexicographic_Order) -> int {
	first :: proc(s: string) -> (lower, upper: bool) {
		r, _ := utf8.decode_rune_in_string(s)
		return s != "" && unicode.to_upper(r) != r, s != "" && unicode.to_lower(r) != r
	}
	one_lower, one_upper := first(one)
	other_lower, other_upper := first(other)
	result := 0
	if one_lower && other_upper do result = -1
	else if one_upper && other_lower do result = 1
	return -result if order == .Upper else result
}

compare_file_names :: proc(one, other: string, order: Lexicographic_Order) -> int {
	if order == .Unicode do return strings.compare(one, other)
	collators_ensure()
	if order != .Default do if result := compare_case_first(one, other, order); result != 0 do return result
	return compare_by_length(numeric, one, other)
}

// By extension, then by name. A name with a dot in front has no extension.
compare_file_extensions :: proc(one, other: string, order: Lexicographic_Order) -> int {
	extension :: proc(name: string) -> string {
		dot := strings.last_index_byte(name, '.')
		return name[dot + 1:] if dot > 0 && name[0] != '.' else ""
	}
	a, b := extension(one), extension(other)
	if order == .Unicode {
		if result := strings.compare(strings.to_lower(a, temp()), strings.to_lower(b, temp())); result != 0 do return result
		return strings.compare(one, other)
	}
	collators_ensure()
	if result := compare_by_length(numeric_ignore_case, a, b); result != 0 do return result
	return compare_file_names(one, other, order)
}
