// Ported from pierrecomputer/pierre/packages/path-store-wat/src/compare.wat and path-store/src/sort.ts (Apache-2.0)
package path_store

import "base:runtime"
import "core:slice"
import "core:strings"
import "hc:base"

@(private = "file")
is_digit :: #force_inline proc(c: u8) -> bool {return c - '0' < 10}

@(private = "file")
lower :: #force_inline proc(c: u8) -> u8 {return c + 32 if c - 'A' < 26 else c}

// UTF-16 order of two bytes at the first difference: surrogate pairs (F0..F4) sort before U+E000..U+FFFF (EE, EF).
@(private = "file")
byte_order :: #force_inline proc(a, b: u8) -> int {
	x, y := a, b
	if x == 0xEE || x == 0xEF do x |= 0x10
	if y == 0xEE || y == 0xEF do y |= 0x10
	return -1 if x < y else 1
}

@(private = "file")
compare_lower :: proc(a, b: string) -> int #no_bounds_check {
	for i in 0 ..< min(len(a), len(b)) {
		x, y := lower(a[i]), lower(b[i])
		if x != y do return byte_order(x, y)
	}
	return int(len(a) > len(b)) - int(len(a) < len(b))
}

@(private = "file")
compare_raw :: proc(a, b: string) -> int {
	if a == b do return 0
	return -1 if base.text_less(a, b) else 1
}

// The next run of digits or of other characters. An empty name has one empty token.
@(private = "file")
next_token :: proc(s: string, at: int) -> (end: int, digits: bool) #no_bounds_check {
	if at >= len(s) do return at, false
	digits = is_digit(s[at])
	end = at + 1
	for end < len(s) && is_digit(s[end]) == digits do end += 1
	return
}

// JavaScript adds up digit runs as doubles, so very long runs lose precision or become Infinity.
@(private = "file")
number :: proc(s: string) -> (n: f64) {
	for c in transmute([]u8)s do n = n * 10 + f64(c - '0')
	return
}

@(private = "file")
number_first_char :: proc(n: f64) -> u8 {return 'I' if n > max(f64) else '1'}

// Case-insensitive order with digit runs compared as numbers. Non-ASCII input must be lower-cased already.
@(private)
compare_natural :: proc(a, b: string) -> int #no_bounds_check {
	has_digit := false
	for c in transmute([]u8)a do has_digit |= is_digit(c)
	for c in transmute([]u8)b do has_digit |= is_digit(c)
	if !has_digit do return compare_lower(a, b)
	pa, pb := 0, 0
	more_a, more_b := true, true
	for more_a && more_b {
		ta, digits_a := next_token(a, pa)
		tb, digits_b := next_token(b, pb)
		switch {
		case digits_a && digits_b:
			x, y := number(a[pa:ta]), number(b[pb:tb])
			if x != y do return -1 if x < y else 1
		case digits_a || digits_b:
			// A number against text: the first characters decide, and they always differ.
			x := number_first_char(number(a[pa:ta])) if digits_a else lower(a[pa]) if pa < len(a) else 0
			y := number_first_char(number(b[pb:tb])) if digits_b else lower(b[pb]) if pb < len(b) else 0
			return byte_order(x, y)
		case:
			if r := compare_lower(a[pa:ta], b[pb:tb]); r != 0 do return r
		}
		pa, pb = ta, tb
		more_a, more_b = pa < len(a), pb < len(b)
	}
	if more_a != more_b do return 1 if more_a else -1
	return compare_lower(a, b)
}

// Order of two names of the same kind.
compare_segment_values :: proc(a, b: string) -> int {
	r: int
	if base.is_basic_ascii(a) && base.is_basic_ascii(b) do r = compare_natural(a, b)
	else {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		r = compare_natural(
			base.text_to_lower_case(a, context.temp_allocator),
			base.text_to_lower_case(b, context.temp_allocator),
		)
	}
	return r if r != 0 else compare_raw(a, b)
}

// Default tree order of two canonical paths: the first different component decides, directories before files, then natural
// order. A path sorts before the paths inside it. Upstream: comparePreparedPaths.
compare_paths :: proc(left, right: string) -> int #no_bounds_check {
	a, b := left, right
	a_dir, b_dir := strings.has_suffix(a, "/"), strings.has_suffix(b, "/")
	if a_dir do a = a[:len(a) - 1]
	if b_dir do b = b[:len(b) - 1]
	// Skip the common bytes, then go back to the start of the component.
	n := min(len(a), len(b))
	same := 0
	for same < n && a[same] == b[same] do same += 1
	a_ends, b_ends := same == len(a), same == len(b)
	switch {
	case a_ends && b_ends: return 0 if a_dir == b_dir else -1 if a_dir else 1
	case a_ends && b[same] == '/': return -1
	case b_ends && a[same] == '/': return 1
	}
	start := same
	for start > 0 && a[start - 1] != '/' do start -= 1
	sa, sb := same, same
	for sa < len(a) && a[sa] != '/' do sa += 1
	for sb < len(b) && b[sb] != '/' do sb += 1
	a_kind := sa < len(a) || a_dir
	b_kind := sb < len(b) || b_dir
	if a_kind != b_kind do return -1 if a_kind else 1
	return compare_segment_values(a[start:sa], b[start:sb])
}

// Components of a canonical path, borrowed from it.
split_path :: proc(path: string, allocator := context.allocator) -> []string {
	content := path[:len(path) - 1] if strings.has_suffix(path, "/") else path
	parts := make([]string, strings.count(content, "/") + 1, allocator)
	for &part in parts {
		end := strings.index_byte(content, '/')
		if end < 0 do end = len(content)
		part = content[:end]
		content = content[min(end + 1, len(content)):]
	}
	return parts
}

// `segments` is allocated, everything else is borrowed from `path`. Upstream: parseInputPath.
compare_entry_create :: proc(path: string, allocator := context.allocator) -> Compare_Entry {
	segments := split_path(path, allocator)
	return {segments[len(segments) - 1], len(segments), strings.has_suffix(path, "/"), path, segments}
}

// Sorts paths into tree order. The result is allocated, the strings are borrowed.
prepare_paths :: proc(paths: []string, options := Options{}, allocator := context.allocator) -> []string {
	sorted := slice.clone(paths, allocator)
	if options.sort.call == nil {
		in_order := true
		for i in 1 ..< len(sorted) do if compare_paths(sorted[i - 1], sorted[i]) > 0 {
			in_order = false
			break
		}
		// Equal paths are identical strings, so stability cannot be observed.
		if !in_order do slice.sort_by_cmp(sorted, proc(a, b: string) -> slice.Ordering {return slice.Ordering(compare_paths(a, b))})
		return sorted
	}
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)
	entries := make([]Compare_Entry, len(paths), scratch)
	for path, i in paths do entries[i] = compare_entry_create(path, scratch)
	sort := options.sort
	context.user_ptr = &sort
	slice.stable_sort_by(entries, proc(a, b: Compare_Entry) -> bool {
		sort := cast(^Path_Comparator)context.user_ptr
		x, y := a, b
		return sort.call(sort.data, &x, &y) < 0
	})
	for entry, i in entries do sorted[i] = entry.path
	return sorted
}
