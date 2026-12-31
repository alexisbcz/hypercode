// Ported from vscode/src/vs/base/common/date.ts (MIT)
// The Intl services of date.odin, on top of the ICU of the distribution. Its version is part of the name of every file and procedure, so
// it is looked up at run time. Nearly every desktop has it; without it
//   - text is compared by the rules in fallback_compare below, which follow the root collation for Latin text and know no language,
//   - no language has a segmenter, and intl_segmenter_segment splits at the simple boundaries of fallback_segment.
package base

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:unicode"

@(private = "file")
Error_Code :: c.int // failures are > 0, warnings < 0

@(private = "file")
Icu :: struct {
	ucol_open:           proc "c" (locale: cstring, status: ^Error_Code) -> rawptr,
	ucol_setAttribute:   proc "c" (collator: rawptr, attribute, value: c.int, status: ^Error_Code),
	ucol_strcoll:        proc "c" (collator: rawptr, a: [^]u16, a_len: i32, b: [^]u16, b_len: i32) -> c.int,
	ucol_close:          proc "c" (collator: rawptr),
	ubrk_open:           proc "c" (type: c.int, locale: cstring, text: [^]u16, len: i32, status: ^Error_Code) -> rawptr,
	ubrk_first:          proc "c" (iterator: rawptr) -> i32,
	ubrk_next:           proc "c" (iterator: rawptr) -> i32,
	ubrk_getRuleStatus:  proc "c" (iterator: rawptr) -> i32,
	ubrk_close:          proc "c" (iterator: rawptr),
	ubrk_countAvailable: proc "c" () -> i32,
	ubrk_getAvailable:   proc "c" (index: i32) -> cstring,
	uloc_forLanguageTag: proc "c" (tag: cstring, id: [^]u8, capacity: i32, parsed: ^i32, status: ^Error_Code) -> i32,
	uloc_getLanguage:    proc "c" (id: cstring, language: [^]u8, capacity: i32, status: ^Error_Code) -> i32,
}

@(private = "file")
icu: Icu
@(private = "file")
icu_once: sync.Once
@(private = "file")
icu_found: bool // valid after icu_once

@(private = "file")
has_icu :: proc() -> bool {
	sync.once_do(&icu_once, proc() {
		if string(posix.getenv("HYPERCODE_NO_ICU")) != "" do return // to try the fallback
		NEWEST, OLDEST :: 99, 50
		for version := NEWEST; version >= OLDEST; version -= 1 {
			name: [64]u8
			fmt.bprintf(name[:len(name) - 1], "libicui18n.so.%d", version)
			collation := posix.dlopen(cstring(&name[0]), {.LAZY})
			if collation == nil do continue
			name = {}
			fmt.bprintf(name[:len(name) - 1], "libicuuc.so.%d", version)
			common := posix.dlopen(cstring(&name[0]), {.LAZY})
			if common != nil && load(collation, common, version) {
				icu_found = true // the libraries stay
				return
			}
			if common != nil do posix.dlclose(common)
			posix.dlclose(collation)
		}
	})
	return icu_found
}

@(private = "file")
load :: proc(collation, common: posix.Symbol_Table, version: int) -> bool {
	find :: proc(library: posix.Symbol_Table, name: string, version: int, target: ^$T) -> bool {
		buffer: [64]u8
		fmt.bprintf(buffer[:len(buffer) - 1], "%s_%d", name, version)
		symbol := posix.dlsym(library, cstring(&buffer[0]))
		if symbol == nil { // built without versions in the names
			buffer = {}
			fmt.bprintf(buffer[:len(buffer) - 1], "%s", name)
			symbol = posix.dlsym(library, cstring(&buffer[0]))
		}
		target^ = cast(T)symbol
		return symbol != nil
	}
	return(
		find(collation, "ucol_open", version, &icu.ucol_open) &&
		find(collation, "ucol_setAttribute", version, &icu.ucol_setAttribute) &&
		find(collation, "ucol_strcoll", version, &icu.ucol_strcoll) &&
		find(collation, "ucol_close", version, &icu.ucol_close) &&
		find(common, "ubrk_open", version, &icu.ubrk_open) &&
		find(common, "ubrk_first", version, &icu.ubrk_first) &&
		find(common, "ubrk_next", version, &icu.ubrk_next) &&
		find(common, "ubrk_getRuleStatus", version, &icu.ubrk_getRuleStatus) &&
		find(common, "ubrk_close", version, &icu.ubrk_close) &&
		find(common, "ubrk_countAvailable", version, &icu.ubrk_countAvailable) &&
		find(common, "ubrk_getAvailable", version, &icu.ubrk_getAvailable) &&
		find(common, "uloc_forLanguageTag", version, &icu.uloc_forLanguageTag) &&
		find(common, "uloc_getLanguage", version, &icu.uloc_getLanguage) \
	)
}

// From the environment, as ICU itself does: "de_AT.UTF-8" is de-AT.
intl_default_locale :: proc(allocator := context.allocator) -> string {
	value := ""
	for name in ([?]cstring{"LC_ALL", "LC_MESSAGES", "LANG"}) {
		if value = string(posix.getenv(name)); value != "" do break
	}
	modifier := ""
	if at := strings.index_byte(value, '@'); at >= 0 do value, modifier = value[:at], value[at + 1:]
	if dot := strings.index_byte(value, '.'); dot >= 0 do value = value[:dot]
	if value == "" || value == "C" || value == "POSIX" do return strings.clone(LANGUAGE_DEFAULT, allocator)
	for b in transmute([]u8)value {
		switch b {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
		case: return strings.clone(LANGUAGE_DEFAULT, allocator)
		}
	}
	script := ""
	switch modifier {
	case "latin": script = "Latn"
	case "cyrillic": script = "Cyrl"
	case "devanagari": script = "Deva"
	}
	language, separator, region := strings.partition(value, "_")
	b := strings.builder_make(allocator)
	strings.write_string(&b, language)
	if script != "" {
		strings.write_byte(&b, '-')
		strings.write_string(&b, script)
	}
	if separator != "" {
		strings.write_byte(&b, '-')
		for i in 0 ..< len(region) do strings.write_byte(&b, '-' if region[i] == '_' else region[i])
	}
	return strings.to_string(b)
}

// The ICU id of a language tag, in temporary memory. Fails for a malformed tag, where JS throws a RangeError.
@(private = "file")
locale_id :: proc(tag: string) -> (id: cstring, ok: bool) {
	if tag == "" do return
	buffer := make([]u8, 256, context.temp_allocator)
	status: Error_Code
	parsed: i32
	n := icu.uloc_forLanguageTag(strings.clone_to_cstring(tag, context.temp_allocator), &buffer[0], i32(len(buffer)), &parsed, &status)
	if status > 0 || int(parsed) != len(tag) || int(n) >= len(buffer) do return
	return cstring(&buffer[0]), true
}

@(private = "file")
default_locale_id :: proc() -> cstring {
	return locale_id(intl_default_locale(context.temp_allocator)) or_else LANGUAGE_DEFAULT
}

// ---------------------------------------------------------------------------------------------------------------------
// Collation

Intl_Collator :: struct {
	handle:  rawptr, // without ICU: a mark that it was made
	options: Intl_Collator_Options, // for the fallback
}

@(private = "file")
fallback_mark: u8

// Free with intl_collator_destroy.
intl_collator_create :: proc(options := Intl_Collator_Options{}) -> (collator: Intl_Collator) {
	if !has_icu() do return {&fallback_mark, options}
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
	handle := icu.ucol_open(default_locale_id(), &status)
	if status > 0 || handle == nil {
		status = 0
		handle = icu.ucol_open("", &status) // the root collation
	}
	if status > 0 || handle == nil do return {&fallback_mark, options} // built without its data

	// JS compares canonically equivalent strings as equal
	icu.ucol_setAttribute(handle, NORMALIZATION_MODE, ON, &status)
	if options.numeric do icu.ucol_setAttribute(handle, NUMERIC_COLLATION, ON, &status)
	switch options.sensitivity {
	case .Variant: icu.ucol_setAttribute(handle, STRENGTH, TERTIARY, &status)
	case .Accent: icu.ucol_setAttribute(handle, STRENGTH, SECONDARY, &status)
	case .Base: icu.ucol_setAttribute(handle, STRENGTH, PRIMARY, &status)
	case .Case:
		icu.ucol_setAttribute(handle, STRENGTH, PRIMARY, &status)
		icu.ucol_setAttribute(handle, CASE_LEVEL, ON, &status)
	}
	return {handle, options}
}

intl_collator_destroy :: proc(collator: ^Intl_Collator) {
	if collator.handle != nil && collator.handle != &fallback_mark do icu.ucol_close(collator.handle)
	collator^ = {}
}

// -1, 0 or 1.
intl_collator_compare :: proc(collator: Intl_Collator, a, b: string16) -> int {
	if collator.handle == &fallback_mark do return fallback_compare(collator.options, a, b)
	x, y := text_units(a), text_units(b)
	return int(icu.ucol_strcoll(collator.handle, raw_data(x), i32(len(x)), raw_data(y), i32(len(y))))
}

// Three passes in one: the first difference of base characters decides, else the first one of accents, else that of case (small first).
// Base characters: spaces, punctuation and symbols, digits, then letters by their small form; Latin before others by code point.
@(private = "file")
fallback_compare :: proc(options: Intl_Collator_Options, a, b: string16) -> int {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	x, y := normalize_nfd(a, context.temp_allocator), normalize_nfd(b, context.temp_allocator)
	accent, letter_case := 0, 0
	order :: proc(p, q: int) -> int {return -1 if p < q else 1 if p > q else 0}
	digit :: proc(r: rune) -> bool {return r >= '0' && r <= '9'}
	mark :: proc(r: rune) -> bool {return r >= 0x300 && unicode.is_combining(r)}
	at :: proc(s: string16, i: int) -> (rune, int) {
		cp, w := text_code_point_at(s, i)
		return rune(cp), w
	}
	i, j := 0, 0
	for {
		// The accents after the previous base characters
		for {
			p, q, wp, wq := rune(0), rune(0), 0, 0
			if i < len(x) do p, wp = at(x, i)
			if j < len(y) do q, wq = at(y, j)
			has_p, has_q := wp > 0 && mark(p), wq > 0 && mark(q)
			if !has_p && !has_q do break
			if accent == 0 do accent = order(int(p) if has_p else 0, int(q) if has_q else 0)
			if has_p do i += wp
			if has_q do j += wq
		}
		if i >= len(x) || j >= len(y) do break
		p, wp := at(x, i)
		q, wq := at(y, j)
		if options.numeric && digit(p) && digit(q) {
			number :: proc(s: string16, i: ^int) -> string16 {
				for i^ < len(s) && s[i^] == '0' do i^ += 1
				start := i^
				for i^ < len(s) && s[i^] >= '0' && s[i^] <= '9' do i^ += 1
				return s[start:i^]
			}
			m, n := number(x, &i), number(y, &j)
			if len(m) != len(n) do return order(len(m), len(n))
			for k in 0 ..< len(m) do if m[k] != n[k] do return order(int(m[k]), int(n[k]))
			continue
		}
		if d := order(primary(p), primary(q)); d != 0 do return d
		if letter_case == 0 do letter_case = order(int(unicode.is_upper(p)), int(unicode.is_upper(q)))
		i += wp
		j += wq
	}
	if d := order(len(x) - i, 0) - order(len(y) - j, 0); d != 0 do return d
	switch options.sensitivity {
	case .Variant: return accent if accent != 0 else letter_case
	case .Accent: return accent
	case .Case: return letter_case
	case .Base:
	}
	return 0
}

@(private = "file")
primary :: proc(r: rune) -> int {
	// ASCII and what it is mixed with, in the order of the root collation
	SIGNS :: "_-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$"
	switch {
	case r < 0x21 || unicode.is_space(r): return int(r)
	case r >= '0' && r <= '9': return 1 << 22 | int(r)
	case r < 0x80 && !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z'): return 1 << 21 | strings.index_byte(SIGNS, u8(r)) + 1
	case unicode.is_letter(r): return 1 << 23 | int(unicode.to_lower(r))
	}
	return 1 << 21 | 1 << 8 + int(r)
}

// ---------------------------------------------------------------------------------------------------------------------
// Words

intl_segmenter_supports_locale :: proc(tag: string) -> bool {
	if !has_icu() do return false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	id := locale_id(tag) or_return
	return has_break_data(id)
}

@(private = "file")
has_break_data :: proc(id: cstring) -> bool {
	language_of :: proc(id: cstring, buffer: ^[16]u8) -> string {
		status: Error_Code
		n := icu.uloc_getLanguage(id, &buffer[0], len(buffer), &status)
		return "" if status > 0 else string(buffer[:clamp(int(n), 0, len(buffer))])
	}
	wanted_buffer, buffer: [16]u8
	wanted := language_of(id, &wanted_buffer)
	if wanted == "" do return false
	for i in 0 ..< icu.ubrk_countAvailable() {
		if language_of(icu.ubrk_getAvailable(i), &buffer) == wanted do return true
	}
	return false
}

Intl_Segmenter :: struct {
	locale: cstring, // ICU id; owned
}

// Splits text at word boundaries, by dictionary for languages without spaces. Uses the first supported locale; the
// default one if there is none or if a tag is malformed. Free with intl_segmenter_destroy.
intl_segmenter_create :: proc(locales: []string = nil) -> Intl_Segmenter {
	if !has_icu() do return {}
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
	if !has_icu() do return fallback_segment(text, allocator)
	WORD :: 1
	units := text_units(text)
	status: Error_Code
	iterator := icu.ubrk_open(WORD, segmenter.locale, raw_data(units), i32(len(units)), &status)
	if status > 0 || iterator == nil {
		status = 0
		iterator = icu.ubrk_open(WORD, "", raw_data(units), i32(len(units)), &status)
	}
	if status > 0 || iterator == nil do return fallback_segment(text, allocator)
	defer icu.ubrk_close(iterator)

	result := make([dynamic]Intl_Segment_Data, 0, 16, allocator)
	start := icu.ubrk_first(iterator)
	for end := icu.ubrk_next(iterator); end >= 0; end = icu.ubrk_next(iterator) {
		// The statuses 0..<100 mark spaces, punctuation and symbols
		append(&result, Intl_Segment_Data{text[start:end], int(start), icu.ubrk_getRuleStatus(iterator) >= 100})
		start = end
	}
	return result[:]
}

// Runs of letters, digits, marks and underscores are words, runs of spaces are one segment, each other character is one of its own. So is
// each Chinese character, because only a dictionary can tell the words.
@(private = "file")
fallback_segment :: proc(text: string16, allocator: runtime.Allocator) -> []Intl_Segment_Data {
	Kind :: enum {
		Word,
		Space,
		Ideograph,
		Other,
	}
	kind_of :: proc(r: rune) -> Kind {
		switch {
		case r >= 0x3400 && r <= 0x9FFF || r >= 0xF900 && r <= 0xFAFF || r >= 0x20000 && r <= 0x3FFFF: return .Ideograph
		case r == '_' || unicode.is_letter(r) || unicode.is_number(r): return .Word
		case r != '\n' && r != '\r' && unicode.is_space(r): return .Space
		}
		return .Other
	}
	result := make([dynamic]Intl_Segment_Data, 0, 16, allocator)
	last := Kind.Other
	for i := 0; i < len(text); {
		cp, w := text_code_point_at(text, i)
		r := rune(cp)
		kind := kind_of(r)
		n := len(result)
		joins := n > 0 && (kind == last && (kind == .Word || kind == .Space) || unicode.is_combining(r) || r == '\n' && text[i - 1] == '\r')
		if joins {
			s := &result[n - 1]
			s.segment = text[s.index:i + w]
		} else {
			append(&result, Intl_Segment_Data{text[i:i + w], i, kind == .Word || kind == .Ideograph})
			last = kind
		}
		i += w
	}
	return result[:]
}
