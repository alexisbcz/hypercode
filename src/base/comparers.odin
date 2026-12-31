// Ported from vscode/src/vs/base/common/comparers.ts (MIT)
package base

import "base:runtime"

// Created on first use and kept until the program ends. Main thread only.
@(private = "file")
file_name_collator: Intl_Collator // numeric; ignores case, accents and diacritics
@(private = "file")
default_collator: Intl_Collator // `String.prototype.localeCompare`

@(private = "file")
collate :: proc(collator: ^Intl_Collator, options: Intl_Collator_Options, a, b: string) -> int {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if collator.handle == nil do collator^ = intl_collator_create(options)
	return intl_collator_compare(
		collator^,
		string_to_utf16(a, context.temp_allocator),
		string_to_utf16(b, context.temp_allocator),
	)
}

// Compares filenames without distinguishing the name from the extension. Disambiguates by unicode comparison.
// Upstream's `caseSensitive` parameter is left out because upstream ignores it.
compare_file_names :: proc(one, other: string) -> int {
	result := collate(&file_name_collator, {numeric = true, sensitivity = .Base}, one, other)
	// Using the numeric option will make compare(`foo1`, `foo01`) == 0. Disambiguate.
	return compare(one, other) if result == 0 else result
}

// `look_for` must be lower case.
compare_anything :: proc(one, other, look_for: string) -> int {
	// Sort prefix matches over non prefix matches
	if prefix_compare := compare_by_prefix(one, other, look_for); prefix_compare != 0 do return prefix_compare

	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	a := text_to_lower_case(one, context.temp_allocator)
	b := text_to_lower_case(other, context.temp_allocator)

	// Sort suffix matches over non suffix matches
	a_suffix_match := text_ends_with(a, look_for)
	if a_suffix_match != text_ends_with(b, look_for) do return -1 if a_suffix_match else 1

	// Understand file names
	if r := compare_file_names(a, b); r != 0 do return r

	// Compare by name
	return collate(&default_collator, {}, a, b)
}

// `look_for` must be lower case.
compare_by_prefix :: proc(one, other, look_for: string) -> int {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	a := text_to_lower_case(one, context.temp_allocator)
	b := text_to_lower_case(other, context.temp_allocator)

	// Sort prefix matches over non prefix matches
	a_prefix_match := text_starts_with(a, look_for)
	if a_prefix_match != text_starts_with(b, look_for) do return -1 if a_prefix_match else 1
	if !a_prefix_match do return 0

	// Same prefix: Sort shorter matches to the top to have those on top that match more precisely
	a_len, b_len := utf16_length(a), utf16_length(b)
	return -1 if a_len < b_len else 1 if a_len > b_len else 0
}
