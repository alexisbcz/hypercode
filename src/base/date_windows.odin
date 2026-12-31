// Ported from vscode/src/vs/base/common/date.ts (MIT)
// The Intl services of date.odin on Windows: CompareStringEx for the order of strings, and the ICU of the system (icu.dll, since Windows 10
// 1903) for words. Without that library no locale has word data, so the editor does not segment; the fallback splits at spaces and signs.
package base

import "base:runtime"
import "core:strings"
import "core:sync"
import win "core:sys/windows"

foreign import date_kernel32 "system:Kernel32.lib"
@(private = "file", default_calling_convention = "system")
foreign date_kernel32 {
	CompareStringEx :: proc(locale: win.wstring, flags: u32, a: [^]u16, a_len: i32, b: [^]u16, b_len: i32, version, reserved: rawptr, param: uintptr) -> i32 ---
	CompareStringOrdinal :: proc(a: [^]u16, a_len: i32, b: [^]u16, b_len: i32, ignore_case: win.BOOL) -> i32 ---
	GetUserPreferredUILanguages :: proc(flags: u32, count: ^u32, languages: [^]u16, size: ^u32) -> win.BOOL ---
}

intl_default_locale :: proc(allocator := context.allocator) -> string {
	MUI_LANGUAGE_NAME :: 0x8
	buffer: [512]u16
	count: u32
	size := u32(len(buffer))
	// A list of zero terminated names, the favourite first
	if GetUserPreferredUILanguages(MUI_LANGUAGE_NAME, &count, raw_data(buffer[:]), &size) && count > 0 {
		n := 0
		for n < len(buffer) && buffer[n] != 0 do n += 1
		if text, _ := win.utf16_to_utf8(buffer[:n], context.temp_allocator); text != "" do return strings.clone(text, allocator)
	}
	return strings.clone(LANGUAGE_DEFAULT, allocator)
}

Intl_Collator :: struct {
	handle: rawptr, // not nil once it is created
	flags:  u32,
}

// Free with intl_collator_destroy.
intl_collator_create :: proc(options := Intl_Collator_Options{}) -> (collator: Intl_Collator) {
	IGNORE_CASE :: 0x1
	IGNORE_NON_SPACE :: 0x2 // accents
	DIGITS_AS_NUMBERS :: 0x8
	STRING_SORT :: 0x1000 // hyphens and apostrophes count like other signs, as they do for JS
	IGNORE_KANA_TYPE :: 0x10000
	IGNORE_WIDTH :: 0x20000

	collator = {rawptr(uintptr(1)), STRING_SORT}
	if options.numeric do collator.flags |= DIGITS_AS_NUMBERS
	switch options.sensitivity {
	case .Variant:
	case .Accent: collator.flags |= IGNORE_CASE | IGNORE_KANA_TYPE | IGNORE_WIDTH
	case .Base: collator.flags |= IGNORE_CASE | IGNORE_NON_SPACE | IGNORE_KANA_TYPE | IGNORE_WIDTH
	case .Case: collator.flags |= IGNORE_NON_SPACE | IGNORE_KANA_TYPE | IGNORE_WIDTH
	}
	return
}

intl_collator_destroy :: proc(collator: ^Intl_Collator) {collator^ = {}}

// -1, 0 or 1.
intl_collator_compare :: proc(collator: Intl_Collator, a, b: string16) -> int {
	x, y := text_units(a), text_units(b)
	if len(x) == 0 || len(y) == 0 do return int(len(x) > 0) - int(len(y) > 0)
	CSTR_EQUAL :: 2
	result := CompareStringEx(nil, collator.flags, raw_data(x), i32(len(x)), raw_data(y), i32(len(y)), nil, nil, 0) // nil: the locale of the user
	if result == 0 do result = CompareStringOrdinal(raw_data(x), i32(len(x)), raw_data(y), i32(len(y)), true)
	return int(result) - CSTR_EQUAL if result != 0 else 0
}

// ---------------------------------------------------------------------------------------------------------------------
// ICU. Its procedures have the C calling convention and failures > 0.

@(private = "file")
icu: struct {
	once:                 sync.Once,
	ready:                bool,
	ubrk_open:            proc "c" (type: i32, locale: cstring, text: [^]u16, len: i32, status: ^i32) -> rawptr,
	ubrk_first:           proc "c" (iterator: rawptr) -> i32,
	ubrk_next:            proc "c" (iterator: rawptr) -> i32,
	ubrk_getRuleStatus:   proc "c" (iterator: rawptr) -> i32,
	ubrk_close:           proc "c" (iterator: rawptr),
	ubrk_countAvailable:  proc "c" () -> i32,
	ubrk_getAvailable:    proc "c" (index: i32) -> cstring,
	uloc_forLanguageTag:  proc "c" (tag: cstring, id: [^]u8, capacity: i32, parsed: ^i32, status: ^i32) -> i32,
	uloc_getLanguage:     proc "c" (id: cstring, language: [^]u8, capacity: i32, status: ^i32) -> i32,
}

@(private = "file")
has_icu :: proc() -> bool {
	sync.once_do(&icu.once, proc() {
		library := win.LoadLibraryExW(win.L("icu.dll"), nil, {.LOAD_LIBRARY_SEARCH_SYSTEM32}) // only the one of the system
		if library == nil do return
		load :: proc(library: win.HMODULE, name: cstring, to: ^$T) -> bool {
			to^ = cast(T)win.GetProcAddress(library, name)
			return to^ != nil
		}
		icu.ready = load(library, "ubrk_open", &icu.ubrk_open) && load(library, "ubrk_first", &icu.ubrk_first) && load(library, "ubrk_next", &icu.ubrk_next) &&
			load(library, "ubrk_getRuleStatus", &icu.ubrk_getRuleStatus) && load(library, "ubrk_close", &icu.ubrk_close) &&
			load(library, "ubrk_countAvailable", &icu.ubrk_countAvailable) && load(library, "ubrk_getAvailable", &icu.ubrk_getAvailable) &&
			load(library, "uloc_forLanguageTag", &icu.uloc_forLanguageTag) && load(library, "uloc_getLanguage", &icu.uloc_getLanguage)
	})
	return icu.ready
}

// The ICU id of a language tag, in temporary memory. Fails for a malformed tag, where JS throws a RangeError.
@(private = "file")
locale_id :: proc(tag: string) -> (id: cstring, ok: bool) {
	if tag == "" || !has_icu() do return
	buffer := make([]u8, 256, context.temp_allocator)
	status, parsed: i32
	n := icu.uloc_forLanguageTag(strings.clone_to_cstring(tag, context.temp_allocator), raw_data(buffer), i32(len(buffer)), &parsed, &status)
	if status > 0 || int(parsed) != len(tag) || int(n) >= len(buffer) do return
	return cstring(raw_data(buffer)), true
}

intl_segmenter_supports_locale :: proc(tag: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	id := locale_id(tag) or_return
	return has_break_data(id)
}

@(private = "file")
has_break_data :: proc(id: cstring) -> bool {
	language_of :: proc(id: cstring, buffer: ^[16]u8) -> string {
		status: i32
		n := icu.uloc_getLanguage(id, &buffer[0], len(buffer), &status)
		return "" if status > 0 else string(buffer[:clamp(int(n), 0, len(buffer))])
	}
	wanted_buffer, buffer: [16]u8
	wanted := language_of(id, &wanted_buffer)
	if wanted == "" do return false
	for i in 0 ..< icu.ubrk_countAvailable() do if language_of(icu.ubrk_getAvailable(i), &buffer) == wanted do return true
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
	if chosen == nil do chosen = locale_id(intl_default_locale(context.temp_allocator)) or_else LANGUAGE_DEFAULT
	return {strings.clone_to_cstring(string(chosen), runtime.heap_allocator())}
}

intl_segmenter_destroy :: proc(segmenter: ^Intl_Segmenter) {
	delete(segmenter.locale, runtime.heap_allocator())
	segmenter^ = {}
}

// All segments of `text`, without gaps. The slice is owned by the caller.
intl_segmenter_segment :: proc(segmenter: Intl_Segmenter, text: string16, allocator := context.allocator) -> []Intl_Segment_Data {
	if len(text) == 0 do return nil
	WORD :: 1
	units := text_units(text)
	result := make([dynamic]Intl_Segment_Data, 0, 16, allocator)
	iterator: rawptr
	if has_icu() {
		status: i32
		iterator = icu.ubrk_open(WORD, segmenter.locale, raw_data(units), i32(len(units)), &status)
		if status > 0 || iterator == nil {
			status = 0
			iterator = icu.ubrk_open(WORD, "", raw_data(units), i32(len(units)), &status)
			if status > 0 do iterator = nil
		}
	}
	if iterator == nil {
		class_of :: proc(u: u16) -> int { // letters, spaces, signs
			switch {
			case u >= 0x80 && u != 0xA0 && u != 0x3000 || u >= '0' && u <= '9' || u >= 'A' && u <= 'Z' || u >= 'a' && u <= 'z' || u == '_': return 0
			case u <= ' ' || u == 0xA0 || u == 0x3000: return 1
			}
			return 2
		}
		start := 0
		for i in 1 ..= len(units) {
			class := class_of(units[i - 1])
			if i < len(units) && class != 2 && class_of(units[i]) == class do continue
			append(&result, Intl_Segment_Data{text[start:i], start, class == 0})
			start = i
		}
		return result[:]
	}
	defer icu.ubrk_close(iterator)
	start := icu.ubrk_first(iterator)
	for end := icu.ubrk_next(iterator); end >= 0; end = icu.ubrk_next(iterator) {
		// The statuses 0..<100 mark spaces, punctuation and symbols
		append(&result, Intl_Segment_Data{text[start:end], int(start), icu.ubrk_getRuleStatus(iterator) >= 100})
		start = end
	}
	return result[:]
}
