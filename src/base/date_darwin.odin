// Ported from vscode/src/vs/base/common/date.ts (MIT)
// The Intl services of date.odin, on top of the system's ICU (the library that JS engines use too).
package base

import "base:runtime"
import "core:c"
import "core:strings"
import CF "core:sys/darwin/CoreFoundation"

@(private = "file")
Error_Code :: c.int // failures are > 0, warnings < 0

foreign import icu "system:icucore"
@(default_calling_convention = "c", private = "file")
foreign icu {
	ucol_open :: proc(locale: cstring, status: ^Error_Code) -> rawptr ---
	ucol_setAttribute :: proc(collator: rawptr, attribute, value: c.int, status: ^Error_Code) ---
	ucol_strcoll :: proc(collator: rawptr, a: [^]u16, a_len: i32, b: [^]u16, b_len: i32) -> c.int ---
	ucol_close :: proc(collator: rawptr) ---
	ubrk_open :: proc(type: c.int, locale: cstring, text: [^]u16, len: i32, status: ^Error_Code) -> rawptr ---
	ubrk_first :: proc(iterator: rawptr) -> i32 ---
	ubrk_next :: proc(iterator: rawptr) -> i32 ---
	ubrk_getRuleStatus :: proc(iterator: rawptr) -> i32 ---
	ubrk_close :: proc(iterator: rawptr) ---
	ubrk_countAvailable :: proc() -> i32 ---
	ubrk_getAvailable :: proc(index: i32) -> cstring ---
	uloc_forLanguageTag :: proc(tag: cstring, id: [^]u8, capacity: i32, parsed: ^i32, status: ^Error_Code) -> i32 ---
	uloc_getLanguage :: proc(id: cstring, language: [^]u8, capacity: i32, status: ^Error_Code) -> i32 ---
}

foreign import CoreFoundation "system:CoreFoundation.framework"
@(default_calling_convention = "c", private = "file")
foreign CoreFoundation {
	CFLocaleCopyPreferredLanguages :: proc() -> CF.TypeRef ---
	CFArrayGetCount :: proc(array: CF.TypeRef) -> c.long ---
	CFArrayGetValueAtIndex :: proc(array: CF.TypeRef, index: c.long) -> CF.TypeRef ---
}

intl_default_locale :: proc(allocator := context.allocator) -> string {
	if languages := CFLocaleCopyPreferredLanguages(); languages != nil {
		defer CF.CFRelease(languages)
		if CFArrayGetCount(languages) > 0 {
			first := CF.String(CFArrayGetValueAtIndex(languages, 0)) // borrowed from the array
			buffer: [128]u8
			UTF8 :: CF.StringEncoding(CF.StringBuiltInEncodings.UTF8)
			if CF.StringGetCString(first, &buffer[0], len(buffer), UTF8) {
				return strings.clone(string(cstring(&buffer[0])), allocator)
			}
		}
	}
	return strings.clone(LANGUAGE_DEFAULT, allocator)
}

// The ICU id of a language tag, in temporary memory. Fails for a malformed tag, where JS throws a RangeError.
@(private = "file")
locale_id :: proc(tag: string) -> (id: cstring, ok: bool) {
	if tag == "" do return
	buffer := make([]u8, 256, context.temp_allocator)
	status: Error_Code
	parsed: i32
	n := uloc_forLanguageTag(strings.clone_to_cstring(tag, context.temp_allocator), &buffer[0], i32(len(buffer)), &parsed, &status)
	if status > 0 || int(parsed) != len(tag) || int(n) >= len(buffer) do return
	return cstring(&buffer[0]), true
}

@(private = "file")
default_locale_id :: proc() -> cstring {
	return locale_id(intl_default_locale(context.temp_allocator)) or_else LANGUAGE_DEFAULT
}

Intl_Collator :: struct {
	handle: rawptr,
}

// Free with intl_collator_destroy.
intl_collator_create :: proc(options := Intl_Collator_Options{}) -> (collator: Intl_Collator) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	CASE_LEVEL :: 3
	NORMALIZATION_MODE :: 4
	STRENGTH :: 5
	NUMERIC_COLLATION :: 7
	PRIMARY :: 0
	SECONDARY :: 1
	TERTIARY :: 2
	ON :: 17

	status: Error_Code
	handle := ucol_open(default_locale_id(), &status)
	if status > 0 || handle == nil {
		status = 0
		handle = ucol_open("", &status) // the root collation
	}
	assert(status <= 0 && handle != nil, "ICU has no collation data")

	// JS compares canonically equivalent strings as equal
	ucol_setAttribute(handle, NORMALIZATION_MODE, ON, &status)
	if options.numeric do ucol_setAttribute(handle, NUMERIC_COLLATION, ON, &status)
	switch options.sensitivity {
	case .Variant: ucol_setAttribute(handle, STRENGTH, TERTIARY, &status)
	case .Accent: ucol_setAttribute(handle, STRENGTH, SECONDARY, &status)
	case .Base: ucol_setAttribute(handle, STRENGTH, PRIMARY, &status)
	case .Case:
		ucol_setAttribute(handle, STRENGTH, PRIMARY, &status)
		ucol_setAttribute(handle, CASE_LEVEL, ON, &status)
	}
	return {handle}
}

intl_collator_destroy :: proc(collator: ^Intl_Collator) {
	if collator.handle != nil do ucol_close(collator.handle)
	collator^ = {}
}

// -1, 0 or 1.
intl_collator_compare :: proc(collator: Intl_Collator, a, b: string16) -> int {
	x, y := text_units(a), text_units(b)
	return int(ucol_strcoll(collator.handle, raw_data(x), i32(len(x)), raw_data(y), i32(len(y))))
}

intl_segmenter_supports_locale :: proc(tag: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	id := locale_id(tag) or_return
	return has_break_data(id)
}

@(private = "file")
has_break_data :: proc(id: cstring) -> bool {
	language_of :: proc(id: cstring, buffer: ^[16]u8) -> string {
		status: Error_Code
		n := uloc_getLanguage(id, &buffer[0], len(buffer), &status)
		return "" if status > 0 else string(buffer[:clamp(int(n), 0, len(buffer))])
	}
	wanted_buffer, buffer: [16]u8
	wanted := language_of(id, &wanted_buffer)
	if wanted == "" do return false
	for i in 0 ..< ubrk_countAvailable() {
		if language_of(ubrk_getAvailable(i), &buffer) == wanted do return true
	}
	return false
}

Intl_Segmenter :: struct {
	locale: cstring, // ICU id; owned
}

// Splits text at word boundaries, by dictionary for languages without spaces. Uses the first supported locale; the
// default one if there is none or if a tag is malformed. Free with intl_segmenter_destroy.
intl_segmenter_create :: proc(locales: []string = nil) -> Intl_Segmenter {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	chosen: cstring
	for tag in locales {
		id, ok := locale_id(tag)
		if !ok {
			chosen = nil
			break
		}
		if chosen == nil && has_break_data(id) do chosen = id
	}
	if chosen == nil do chosen = default_locale_id()
	return {strings.clone_to_cstring(string(chosen), runtime.heap_allocator())}
}

intl_segmenter_destroy :: proc(segmenter: ^Intl_Segmenter) {
	delete(segmenter.locale, runtime.heap_allocator())
	segmenter^ = {}
}

// All segments of `text`, without gaps. The slice is owned by the caller.
intl_segmenter_segment :: proc(
	segmenter: Intl_Segmenter,
	text: string16,
	allocator := context.allocator,
) -> []Intl_Segment_Data {
	if len(text) == 0 do return nil
	WORD :: 1
	units := text_units(text)
	status: Error_Code
	iterator := ubrk_open(WORD, segmenter.locale, raw_data(units), i32(len(units)), &status)
	if status > 0 || iterator == nil {
		status = 0
		iterator = ubrk_open(WORD, "", raw_data(units), i32(len(units)), &status)
	}
	assert(status <= 0 && iterator != nil, "ICU has no word break data")
	defer ubrk_close(iterator)

	result := make([dynamic]Intl_Segment_Data, 0, 16, allocator)
	start := ubrk_first(iterator)
	for end := ubrk_next(iterator); end >= 0; end = ubrk_next(iterator) {
		// The statuses 0..<100 mark spaces, punctuation and symbols
		append(&result, Intl_Segment_Data{text[start:end], int(start), ubrk_getRuleStatus(iterator) >= 100})
		start = end
	}
	return result[:]
}
