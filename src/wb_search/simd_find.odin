// Written for Hypercode: upstream searches with ripgrep.
// Substring search over bytes, 16 at a time: two rare bytes of the needle are compared at their distance, and only places where
// both fit are looked at more closely.
package wb_search

import "base:intrinsics"
import "core:simd"

@(private)
Needle :: struct {
	bytes:          []u8, // borrowed. ASCII letters are lower case when `fold`
	fold:           bool, // ASCII letters match in either case
	first, second:  int, // offsets of the two rare bytes, first <= second
}

@(private = "file")
Block :: #simd[16]u8

@(private = "file")
is_lower :: #force_inline proc "contextless" (b: u8) -> bool {return b >= 'a' && b <= 'z'}

@(private)
ascii_lower :: #force_inline proc "contextless" (b: u8) -> u8 {return b | 0x20 if b >= 'A' && b <= 'Z' else b}

// How common a byte is in source code; small = rare. A guess is enough: it only decides how often the slow check runs.
@(private = "file")
commonness :: proc "contextless" (b: u8) -> int {
	switch b {
	case ' ': return 255
	case 'e', 't': return 240
	case 'a', 'i', 'n', 'o', 'r', 's': return 220
	case 'c', 'd', 'l', 'p', 'u', 'm': return 180
	case 'f', 'g', 'h', '\t', '(', ')', '.', ',', ';', '_', '"': return 140
	case '\n', '=', '-', '/', '*', ':', '\'', '0', '1', '2': return 110
	case 'b', 'v', 'w', 'x', 'y', 'k': return 90
	case 'A' ..= 'Z': return 60
	case '3' ..= '9': return 50
	case 0x80 ..= 0xff: return 40
	}
	return 30
}

// `bytes` must stay valid, and must be lower case already when `fold` is set.
@(private)
needle_make :: proc "contextless" (bytes: []u8, fold: bool) -> (n: Needle) {
	n.bytes, n.fold = bytes, fold
	if len(bytes) == 0 do return
	best, next := max(int), max(int)
	first, second := 0, len(bytes) - 1
	for b, i in bytes {
		c := commonness(b)
		if fold && is_lower(b) do c += 20 // two bytes fit
		if c < best {
			next, second = best, first
			best, first = c, i
		} else if c < next && i != first {
			next, second = c, i
		}
	}
	if second >= len(bytes) do second = 0
	n.first, n.second = min(first, second), max(first, second)
	return
}

@(private = "file")
fits :: #force_inline proc "contextless" (text: []u8, at: int, n: ^Needle) -> bool #no_bounds_check {
	if n.fold {
		for b, i in n.bytes do if ascii_lower(text[at + i]) != b do return false
	} else {
		for b, i in n.bytes do if text[at + i] != b do return false
	}
	return true
}

// The offset of the first occurrence at or after `from`, or -1.
@(private)
needle_find :: proc "contextless" (text: []u8, n: ^Needle, from := 0) -> int #no_bounds_check {
	size := len(n.bytes)
	last := len(text) - size // the last place where it can start
	if size == 0 || from > last do return -1
	a, b := n.bytes[n.first], n.bytes[n.second]
	at := from
	// In ASCII, setting bit 5 makes a letter lower case, and no other byte becomes a letter that way
	mask_a := u8(0x20) if n.fold && is_lower(a) else 0
	mask_b := u8(0x20) if n.fold && is_lower(b) else 0
	want_a, want_b := Block(a), Block(b)
	bits_a, bits_b := Block(mask_a), Block(mask_b)
	for at + 15 <= last {
		x := intrinsics.unaligned_load(cast(^Block)raw_data(text[at + n.first:]))
		y := intrinsics.unaligned_load(cast(^Block)raw_data(text[at + n.second:]))
		hits := simd.bit_and(simd.lanes_eq(simd.bit_or(x, bits_a), want_a), simd.lanes_eq(simd.bit_or(y, bits_b), want_b))
		if simd.reduce_or(hits) != 0 {
			lanes := simd.to_array(hits)
			for lane, i in lanes do if lane != 0 && fits(text, at + i, n) do return at + i
		}
		at += 16
	}
	for ; at <= last; at += 1 {
		if text[at + n.first] | mask_a == a && text[at + n.second] | mask_b == b && fits(text, at, n) do return at
	}
	return -1
}

// The offset of a byte at or after `from`, or -1.
@(private)
byte_find :: proc "contextless" (text: []u8, b: u8, from := 0) -> int #no_bounds_check {
	at := from
	want := Block(b)
	for at + 16 <= len(text) {
		hits := simd.lanes_eq(intrinsics.unaligned_load(cast(^Block)raw_data(text[at:])), want)
		if simd.reduce_or(hits) != 0 {
			lanes := simd.to_array(hits)
			for lane, i in lanes do if lane != 0 do return at + i
		}
		at += 16
	}
	for ; at < len(text); at += 1 do if text[at] == b do return at
	return -1
}

@(private)
byte_find_last :: proc "contextless" (text: []u8, b: u8) -> int #no_bounds_check {
	for i := len(text) - 1; i >= 0; i -= 1 do if text[i] == b do return i
	return -1
}

@(private)
byte_count :: proc "contextless" (text: []u8, b: u8) -> (count: int) #no_bounds_check {
	at := 0
	want, one := Block(b), Block(1)
	for at + 16 <= len(text) {
		sums: Block
		// Each lane can count to 255
		for _ in 0 ..< 255 {
			if at + 16 > len(text) do break
			sums += simd.bit_and(simd.lanes_eq(intrinsics.unaligned_load(cast(^Block)raw_data(text[at:])), want), one)
			at += 16
		}
		for lane in simd.to_array(sums) do count += int(lane)
	}
	for ; at < len(text); at += 1 do if text[at] == b do count += 1
	return
}

@(private)
is_ascii :: proc "contextless" (text: []u8) -> bool #no_bounds_check {
	at := 0
	for at + 16 <= len(text) {
		if simd.reduce_or(intrinsics.unaligned_load(cast(^Block)raw_data(text[at:]))) >= 0x80 do return false
		at += 16
	}
	for ; at < len(text); at += 1 do if text[at] >= 0x80 do return false
	return true
}

// JavaScript `length` of valid UTF-8.
@(private)
utf16_units :: proc "contextless" (text: []u8) -> int #no_bounds_check {
	if is_ascii(text) do return len(text)
	n := 0
	for b in text {
		if b & 0xc0 != 0x80 do n += 1 // starts a character
		if b >= 0xf0 do n += 1 // that takes two units
	}
	return n
}
