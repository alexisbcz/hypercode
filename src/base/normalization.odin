// Ported from vscode/src/vs/base/common/normalization.ts (MIT)
// Upstream caches results per string; here ASCII takes a fast path and the rest is a table lookup.
package base

import "base:runtime"

@(private = "file")
Mark :: struct {
	cp:    u32,
	class: u8,
}

@(private = "file")
combining_class :: proc(cp: u32) -> u8 #no_bounds_check {
	if cp < 0x300 do return 0
	lo, hi := 0, len(UNICODE_COMBINING_CLASS)
	for lo < hi {
		mid := (lo + hi) / 2
		row := &UNICODE_COMBINING_CLASS[mid]
		if cp < row[0] do hi = mid
		else if cp > row[1] do lo = mid + 1
		else do return u8(row[2])
	}
	return 0
}

// Appends a code point in canonical order: a mark moves before the preceding marks of a higher class.
@(private = "file")
append_ordered :: proc(out: ^[dynamic]Mark, cp: u32) {
	m := Mark{cp, combining_class(cp)}
	append(out, m)
	if m.class == 0 do return
	i := len(out) - 1
	for i > 0 && out[i - 1].class > m.class {
		out[i] = out[i - 1]
		i -= 1
	}
	out[i] = m
}

// `str.normalize('NFD')`. Owned by the caller.
normalize_nfd :: proc(str: string16, allocator := context.allocator) -> string16 {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	marks := make([dynamic]Mark, 0, len(str) + 8, context.temp_allocator)
	for i := 0; i < len(str); {
		cp, w := text_code_point_at(str, i)
		i += w
		if cp >= 0xAC00 && cp <= 0xD7A3 {
			index := cp - 0xAC00
			append(&marks, Mark{0x1100 + index / 588, 0}, Mark{0x1161 + index % 588 / 28, 0})
			if index % 28 != 0 do append(&marks, Mark{0x11A7 + index % 28, 0})
			continue
		}
		row := -1
		if cp >= 0xC0 do row = unicode_find_row(cp, UNICODE_CANONICAL_DECOMPOSITION[:])
		if row < 0 {
			append_ordered(&marks, cp)
			continue
		}
		for k in 1 ..= 4 {
			part := UNICODE_CANONICAL_DECOMPOSITION[row][k]
			if part == 0 do break
			append_ordered(&marks, part)
		}
	}
	buf := text_buffer(u16, len(str), allocator)
	for m in marks do text_append_code_point(&buf, m.cp)
	return text_finish(buf)
}

// Attempts to normalize the string to Unicode base format (NFD -> remove accents -> lower case).
// When the string contains accent characters directly, only lower casing is performed: this keeps the string length the
// same, so that indices stay valid. Owned by the caller.
try_normalize_to_base :: proc(str: string16, allocator := context.allocator) -> string16 {
	ascii := true
	for i in 0 ..< len(str) do if str[i] > 0x80 {
		ascii = false
		break
	}
	if ascii do return text_to_lower_case(str, allocator)

	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	units := text_units(normalize_nfd(str, context.temp_allocator))
	kept := 0
	for u in units {
		if u >= 0x300 && u <= 0x36F do continue
		units[kept] = u
		kept += 1
	}
	return text_to_lower_case(string16(units[:kept]) if kept == len(str) else str, allocator)
}
