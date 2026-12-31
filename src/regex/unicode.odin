// Written for Hypercode. Code point sets, Unicode properties and case mapping.
package hc_regex

import "core:slice"

@(private)
MAX_CODE_POINT :: 0x10FFFF
@(private)
Range :: [2]u32 // inclusive

// Sorted, disjoint and non-adjacent after set_normalize.
@(private)
Code_Set :: [dynamic]Range

@(private)
set_add :: proc(s: ^Code_Set, lo, hi: u32) {append(s, Range{lo, hi})}

@(private)
set_normalize :: proc(s: ^Code_Set) {
	if len(s) < 2 {
		return
	}
	slice.sort_by(s[:], proc(a, b: Range) -> bool {return a[0] < b[0]})
	w := 0
	for i in 1 ..< len(s) {
		if s[i][0] <= s[w][1] + 1 {
			s[w][1] = max(s[w][1], s[i][1])
		} else {
			w += 1
			s[w] = s[i]
		}
	}
	resize(s, w + 1)
}

// The sets passed to the procedures below are normalized, and so are their results.
@(private)
set_invert :: proc(s: Code_Set) -> (out: Code_Set) {
	next := u32(0)
	for r in s {
		if r[0] > next {
			set_add(&out, next, r[0] - 1)
		}
		next = r[1] + 1
	}
	if next <= MAX_CODE_POINT {
		set_add(&out, next, MAX_CODE_POINT)
	}
	return
}

@(private)
set_intersect :: proc(a, b: Code_Set) -> (out: Code_Set) {
	i, j := 0, 0
	for i < len(a) && j < len(b) {
		lo, hi := max(a[i][0], b[j][0]), min(a[i][1], b[j][1])
		if lo <= hi {
			set_add(&out, lo, hi)
		}
		if a[i][1] < b[j][1] {i += 1} else {j += 1}
	}
	return
}

@(private)
ranges_contain :: proc "contextless" (r: []Range, cp: u32) -> bool #no_bounds_check {
	lo, hi := 0, len(r)
	for lo < hi {
		mid := int(uint(lo + hi) >> 1)
		if cp > r[mid][1] {
			lo = mid + 1
		} else if cp < r[mid][0] {
			hi = mid
		} else {
			return true
		}
	}
	return false
}

// Adds every code point that is case-insensitively equal to a member.
@(private)
set_close_over_case :: proc(s: ^Code_Set, unicode: bool) {
	if len(s) == 0 || (len(s) == 1 && s[0] == {0, MAX_CODE_POINT}) {
		return
	}
	count := len(s)
	last := s[count - 1][1]
	r := 0
	for i in 0 ..< (len(FOLD_ORBITS) if unicode else len(LEGACY_ORBITS)) {
		cp := FOLD_ORBITS[i][0] if unicode else u32(LEGACY_ORBITS[i][0])
		if cp > last {
			break
		}
		for s[r][1] < cp {
			r += 1
		}
		if cp < s[r][0] {
			continue
		}
		for m := orbit_next(cp, unicode); m != cp; m = orbit_next(m, unicode) {
			set_add(s, m, m)
		}
	}
	if len(s) != count {
		set_normalize(s)
	}
}

// The next member of the case-insensitive class of cp: cp itself when the class has no other member.
@(private)
orbit_next :: proc "contextless" (cp: u32, unicode: bool) -> u32 {
	if unicode {
		return pair_lookup(FOLD_ORBITS[:], cp)
	}
	if cp > 0xFFFF {
		return cp
	}
	lo, hi := 0, len(LEGACY_ORBITS)
	for lo < hi {
		mid := int(uint(lo + hi) >> 1)
		if u32(LEGACY_ORBITS[mid][0]) < cp {lo = mid + 1} else {hi = mid}
	}
	if lo < len(LEGACY_ORBITS) && u32(LEGACY_ORBITS[lo][0]) == cp {
		return u32(LEGACY_ORBITS[lo][1])
	}
	return cp
}

@(private)
equal_ignoring_case :: proc "contextless" (a, b: u32, unicode: bool) -> bool {
	if a == b {
		return true
	}
	if a < 128 && b < 128 {
		return a | 0x20 == b | 0x20 && a | 0x20 >= 'a' && a | 0x20 <= 'z'
	}
	for m := orbit_next(a, unicode); m != a; m = orbit_next(m, unicode) {
		if m == b {
			return true
		}
	}
	return false
}

// The value that stands for the whole case-insensitive class of cp.
@(private)
orbit_leader :: proc "contextless" (cp: u32, unicode: bool) -> u32 {
	leader := cp
	for m := orbit_next(cp, unicode); m != cp; m = orbit_next(m, unicode) {
		leader = min(leader, m)
	}
	return leader
}

@(private)
pair_lookup :: proc "contextless" (table: [][2]u32, cp: u32) -> u32 {
	lo, hi := 0, len(table)
	for lo < hi {
		mid := int(uint(lo + hi) >> 1)
		if table[mid][0] < cp {lo = mid + 1} else {hi = mid}
	}
	if lo < len(table) && table[lo][0] == cp {
		return table[lo][1]
	}
	return cp
}

// Borrowed, static ranges.
@(private)
property_find :: proc(name: string, kind: Property_Kind) -> (ranges: []Range, ok: bool) {
	for p in PROPERTIES {
		if p.kind == kind && p.name == name {
			return PROPERTY_RANGES[p.start:][:p.count], true
		}
	}
	return nil, false
}

@(private)
is_id_start :: proc(cp: u32) -> bool {
	switch cp {
	case 'a' ..= 'z', 'A' ..= 'Z', '$', '_':
		return true
	case 0 ..< 128:
		return false
	}
	r, _ := property_find("ID_Start", .Binary)
	return ranges_contain(r, cp)
}

@(private)
is_id_continue :: proc(cp: u32) -> bool {
	switch cp {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '$', '_', 0x200C, 0x200D:
		return true
	case 0 ..< 128:
		return false
	}
	r, _ := property_find("ID_Continue", .Binary)
	return ranges_contain(r, cp)
}

@(private, rodata)
SPACE_RANGES := [?]Range {
	{0x09, 0x0D}, {0x20, 0x20}, {0xA0, 0xA0}, {0x1680, 0x1680}, {0x2000, 0x200A}, {0x2028, 0x2029}, {0x202F, 0x202F},
	{0x205F, 0x205F}, {0x3000, 0x3000}, {0xFEFF, 0xFEFF},
}
@(private, rodata)
DIGIT_RANGES := [?]Range{{'0', '9'}}
@(private, rodata)
WORD_RANGES := [?]Range{{'0', '9'}, {'A', 'Z'}, {'_', '_'}, {'a', 'z'}}
// \w with both i and u or v: ſ folds to s and the Kelvin sign to k.
@(private, rodata)
WORD_FOLD_RANGES := [?]Range{{'0', '9'}, {'A', 'Z'}, {'_', '_'}, {'a', 'z'}, {0x17F, 0x17F}, {0x212A, 0x212A}}

@(private)
is_word_unit :: #force_inline proc "contextless" (u: u16, fold: bool) -> bool {
	switch u {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_':
		return true
	case 0x17F, 0x212A:
		return fold
	}
	return false
}

@(private)
is_line_terminator :: #force_inline proc "contextless" (u: u16) -> bool {
	return u == '\n' || u == '\r' || u == 0x2028 || u == 0x2029
}

// The full, locale-independent mapping of String.prototype.toUpperCase for one code point; count is 1 to 3.
@(private)
upper_code_point :: proc "contextless" (cp: u32) -> (out: [3]u32, count: int) {
	if cp < 128 {
		return {cp - 32 if cp >= 'a' && cp <= 'z' else cp, 0, 0}, 1
	}
	return full_mapping(UPPER_SINGLE[:], UPPER_MULTI[:], cp)
}

// The same for toLowerCase, without the context-dependent final sigma.
@(private)
lower_code_point :: proc "contextless" (cp: u32) -> (out: [3]u32, count: int) {
	if cp < 128 {
		return {cp + 32 if cp >= 'A' && cp <= 'Z' else cp, 0, 0}, 1
	}
	return full_mapping(LOWER_SINGLE[:], LOWER_MULTI[:], cp)
}

@(private)
full_mapping :: proc "contextless" (single: [][2]u32, multi: [][4]u32, cp: u32) -> (out: [3]u32, count: int) {
	for m in multi {
		if m[0] == cp {
			return {m[1], m[2], m[3]}, 3 if m[3] != 0 else 2
		}
	}
	return {pair_lookup(single, cp), 0, 0}, 1
}

// Decodes the code point at i; a lone surrogate stands for itself.
@(private)
decode_at :: proc "contextless" (s: []u16, i: int) -> (cp: u32, width: int) {
	u := s[i]
	if is_high(u) && i + 1 < len(s) && is_low(s[i + 1]) {
		return join_surrogates(u, s[i + 1]), 2
	}
	return u32(u), 1
}

@(private)
decode_before :: proc "contextless" (s: []u16, i: int) -> (cp: u32, width: int) {
	u := s[i - 1]
	if is_low(u) && i >= 2 && is_high(s[i - 2]) {
		return join_surrogates(s[i - 2], u), 2
	}
	return u32(u), 1
}

@(private)
append_upper :: proc(out: ^[dynamic]u16, s: []u16) {
	for i := 0; i < len(s); {
		cp, w := decode_at(s, i)
		m, n := upper_code_point(cp)
		for c in m[:n] {
			append_code_point(out, c)
		}
		i += w
	}
}

@(private)
append_lower :: proc(out: ^[dynamic]u16, s: []u16) {
	for i := 0; i < len(s); {
		cp, w := decode_at(s, i)
		if cp == 0x3A3 && is_final_sigma(s, i) {
			append(out, u16(0x3C2))
		} else {
			m, n := lower_code_point(cp)
			for c in m[:n] {
				append_code_point(out, c)
			}
		}
		i += w
	}
}

// The Final_Sigma condition of SpecialCasing.txt: a cased letter before, none after, case-ignorable ones skipped.
@(private = "file")
is_final_sigma :: proc(s: []u16, at: int) -> bool {
	cased, _ := property_find("Cased", .Binary)
	ignorable, _ := property_find("Case_Ignorable", .Binary)
	before := false
	for i := at; i > 0; {
		cp, w := decode_before(s, i)
		i -= w
		if ranges_contain(ignorable, cp) {
			continue
		}
		before = ranges_contain(cased, cp)
		break
	}
	if !before {
		return false
	}
	for i := at + 1; i < len(s); {
		cp, w := decode_at(s, i)
		i += w
		if ranges_contain(ignorable, cp) {
			continue
		}
		return !ranges_contain(cased, cp)
	}
	return true
}

// s == s.toUpperCase() and s == s.toLowerCase(). Mapped output never contains a code point that still maps, so
// comparing code point by code point is exact.
@(private)
is_upper_text :: proc(s: []u16) -> bool {
	for i := 0; i < len(s); {
		cp, w := decode_at(s, i)
		m, n := upper_code_point(cp)
		if n != 1 || m[0] != cp {
			return false
		}
		i += w
	}
	return true
}

@(private)
is_lower_text :: proc(s: []u16) -> bool {
	for i := 0; i < len(s); {
		cp, w := decode_at(s, i)
		m, n := lower_code_point(cp)
		if n != 1 || m[0] != cp {
			return false
		}
		i += w
	}
	return true
}
