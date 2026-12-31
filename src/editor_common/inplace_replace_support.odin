// Ported from vscode/src/vs/editor/common/languages/supports/inplaceReplaceSupport.ts (MIT)
package editor_common

import "core:math"
import "core:strconv"

import "hc:base"

// Replaces a number or a word such as `true` by its neighbour: first the text of range1, then the one of range2. The caller
// frees `value`.
basic_inplace_replace_navigate_value_set :: proc(
	range1: Range,
	text1: string16,
	range2: Range,
	text2: string16,
	up: bool,
	allocator := context.allocator,
) -> (
	result: Inplace_Replace_Support_Result,
	ok: bool,
) {
	if len(text1) > 0 {
		if value, found := do_navigate_value_set(text1, up, allocator); found do return {range = range1, value = value}, true
	}
	if len(text2) > 0 {
		if value, found := do_navigate_value_set(text2, up, allocator); found do return {range = range2, value = value}, true
	}
	return
}

@(private = "file")
do_navigate_value_set :: proc(text: string16, up: bool, allocator := context.allocator) -> (string16, bool) {
	if value, ok := number_replace(text, up, allocator); ok do return value, true
	for set in value_sets do for value, i in set {
		if value != text do continue
		return base.text_clone(set[(i + (1 if up else len(set) - 1)) % len(set)], allocator), true
	}
	return "", false
}

@(private = "file")
number_replace :: proc(value: string16, up: bool, allocator := context.allocator) -> (string16, bool) {
	precision := math.pow(10, f64(len(value) - (base.text_last_index_of(value, ".") + 1)))
	n, decimal, ok := js_string_to_number(value)
	if !ok || !decimal || (n == 0 && !up) do return "", false // no negative numbers
	n = math.floor(n * precision)
	n += precision if up else -precision
	return base.string_to_utf16(base.js_number_to_string(n / precision, context.temp_allocator), allocator), true
}

@(private = "file")
value_sets := [?][]string16 {
	{"true", "false"},
	{"True", "False"},
	{"Private", "Public", "Friend", "ReadOnly", "Partial", "Protected", "WriteOnly"},
	{"public", "protected", "private"},
}

// JavaScript's Number(text); ok is false for NaN. `decimal` tells whether parseFloat gives the same value: false for blank
// text and for the prefixes 0x, 0o and 0b.
@(private)
js_string_to_number :: proc(text: string16) -> (value: f64, decimal: bool, ok: bool) {
	s := base.text_trim(text)
	if len(s) == 0 do return 0, false, true
	if len(s) > 2 && s[0] == '0' {
		radix := 0
		switch s[1] {
		case 'x', 'X': radix = 16
		case 'o', 'O': radix = 8
		case 'b', 'B': radix = 2
		}
		if radix > 0 {
			for u in base.text_units(s)[2:] {
				digit := 99
				switch u {
				case '0' ..= '9': digit = int(u - '0')
				case 'a' ..= 'f': digit = int(u - 'a') + 10
				case 'A' ..= 'F': digit = int(u - 'A') + 10
				}
				if digit >= radix do return
				value = value * f64(radix) + f64(digit)
			}
			return value, false, true
		}
	}
	buf: [400]u8
	if len(s) > len(buf) {
		// More digits than any double needs: only a run of digits this long can still be a number.
		for u in base.text_units(s) do if u < '0' || u > '9' do return
		return math.inf_f64(1), true, true
	}
	i, digits, exponent_digits := 0, 0, 0
	for u, k in base.text_units(s) {
		if u > 127 do return
		buf[k] = u8(u)
	}
	ascii := string(buf[:len(s)])
	if ascii[0] == '+' || ascii[0] == '-' do i = 1
	if ascii[i:] == "Infinity" do return math.inf_f64(-1 if ascii[0] == '-' else 1), true, true
	for i < len(ascii) && ascii[i] >= '0' && ascii[i] <= '9' {i += 1; digits += 1}
	if i < len(ascii) && ascii[i] == '.' {
		i += 1
		for i < len(ascii) && ascii[i] >= '0' && ascii[i] <= '9' {i += 1; digits += 1}
	}
	if digits == 0 do return
	if i < len(ascii) && (ascii[i] == 'e' || ascii[i] == 'E') {
		i += 1
		if i < len(ascii) && (ascii[i] == '+' || ascii[i] == '-') do i += 1
		for i < len(ascii) && ascii[i] >= '0' && ascii[i] <= '9' {i += 1; exponent_digits += 1}
		if exponent_digits == 0 do return
	}
	if i != len(ascii) do return
	number, _ := strconv.parse_f64(ascii)
	return number, true, true
}
