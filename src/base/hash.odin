// Ported from vscode/src/vs/base/common/hash.ts (MIT)
// Hash values are the int32 values of upstream, so they agree with hashes that VS Code computes.
package base

import "base:runtime"
import "core:crypto/legacy/sha1"
import "core:math"
import "core:slice"

// `hashVal * 31 + val`, kept as int32.
number_hash_int :: proc(val: int, initial_hash_val: i32) -> i32 {
	return i32(u32(initial_hash_val) * 31 + u32(uint(val) & 0xFFFF_FFFF))
}
number_hash_f64 :: proc(val: f64, initial_hash_val: i32) -> i32 {
	// The sum is a double upstream; `| 0` then drops the fraction and wraps, and turns NaN and infinities into 0.
	sum := f64(initial_hash_val << 5) - f64(initial_hash_val) + val
	if math.is_nan(sum) || math.is_inf(sum) do return 0
	m := math.mod(math.trunc(sum), 4294967296)
	if m < 0 do m += 4294967296
	return i32(u32(m))
}
number_hash :: proc {
	number_hash_int,
	number_hash_f64,
}

boolean_hash :: proc(b: bool, initial_hash_val: i32) -> i32 {return number_hash_int(433 if b else 863, initial_hash_val)}

string_hash_utf16 :: proc(s: string16, hash_val: i32) -> i32 {
	h := number_hash_int(149417, hash_val)
	for i in 0 ..< len(s) do h = number_hash_int(int(s[i]), h)
	return h
}
// Hashes the UTF-16 code units of `s`, so both encodings of a text have the same hash.
string_hash_utf8 :: proc(s: string, hash_val: i32) -> i32 {
	h := number_hash_int(149417, hash_val)
	for i := 0; i < len(s); {
		cp, w := text_code_point_at(s, i)
		if cp >= 0x10000 {
			h = number_hash_int(int(0xD800 + ((cp - 0x10000) >> 10)), h)
			h = number_hash_int(int(0xDC00 + ((cp - 0x10000) & 0x3FF)), h)
		} else {
			h = number_hash_int(int(cp), h)
		}
		i += w
	}
	return h
}
string_hash :: proc {
	string_hash_utf16,
	string_hash_utf8,
}

// Seed mixed in before hashing the array elements. Hash a slice or struct like upstream hashes the equivalent array or
// object: mix in the seed with number_hash, then each element (for objects: string_hash of the key, do_hash of the
// value, with the keys in sorted order).
ARRAY_HASH_SEED :: 104579

// Seed mixed in before hashing the object entries.
OBJECT_HASH_SEED :: 181387

do_hash_value :: proc(obj: Js_Value, hash_val: i32) -> i32 {
	switch x in obj {
	case nil: return number_hash_int(937, hash_val)
	case Js_Null: return number_hash_int(349, hash_val)
	case bool: return boolean_hash(x, hash_val)
	case f64: return number_hash_f64(x, hash_val)
	case string: return string_hash_utf8(x, hash_val)
	case ^Js_Array:
		h := number_hash_int(ARRAY_HASH_SEED, hash_val)
		for item in x.items do h = do_hash_value(item, h)
		return h
	case ^Js_Object:
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		h := number_hash_int(OBJECT_HASH_SEED, hash_val)
		keys := js_map_keys(&x.props, context.temp_allocator)
		slice.sort_by(keys, proc(a, b: string) -> bool {return text_less(a, b)})
		for key in keys do h = do_hash_value(js_object_get(x, key), string_hash_utf8(key, h))
		return h
	}
	return hash_val
}
do_hash_strings :: proc(items: []string, hash_val: i32) -> i32 {
	h := number_hash_int(ARRAY_HASH_SEED, hash_val)
	for item in items do h = string_hash_utf8(item, h)
	return h
}
do_hash :: proc {
	do_hash_value,
	do_hash_strings,
	string_hash_utf16,
	string_hash_utf8,
	boolean_hash,
	number_hash_int,
	number_hash_f64,
}

// Return a hash value for a value: a string, number, boolean, string list or Js_Value tree.
hash :: proc(obj: $T) -> i32 {return do_hash(obj, i32(0))}

// Precomputes the affine transform of string_hash for a fixed string.
Constant_String_Hash :: struct {
	multiplier: u32,
	addend:     i32,
}

constant_string_hash_create :: proc(value: string) -> Constant_String_Hash {
	multiplier: u32 = 31 // accounts for the seed step of string_hash
	for _ in 0 ..< utf16_length(value) do multiplier *= 31
	return {multiplier, string_hash_utf8(value, 0)}
}

// Equivalent to `string_hash(value, hash_val)`.
constant_string_hash_apply :: proc(h: Constant_String_Hash, hash_val: i32) -> i32 {
	return i32(u32(hash_val) * h.multiplier + u32(h.addend))
}

// SHA-1 of the UTF-8 form of text that arrives in pieces. A surrogate pair may be split between two updates; lone
// surrogates count as U+FFFD.
String_SHA1 :: struct {
	ctx:                     sha1.Context,
	leftover_high_surrogate: u16,
	finished:                bool,
	digest:                  [sha1.DIGEST_SIZE]u8,
}

string_sha1_init :: proc(s: ^String_SHA1) {
	s^ = {}
	sha1.init(&s.ctx)
}

string_sha1_update_utf16 :: proc(s: ^String_SHA1, str: string16) {
	if len(str) == 0 do return
	text := str
	chunk: [dynamic; 256]u8
	if s.leftover_high_surrogate != 0 {
		pair := [2]u16{s.leftover_high_surrogate, text[0]}
		s.leftover_high_surrogate = 0
		cp, w := text_code_point_at(string16(pair[:]), 0)
		sha1_push(s, &chunk, cp)
		if w == 2 do text = text[1:]
	}
	if len(text) > 0 && is_high_surrogate(int(text[len(text) - 1])) {
		s.leftover_high_surrogate = text[len(text) - 1]
		text = text[:len(text) - 1]
	}
	for i := 0; i < len(text); {
		cp, w := text_code_point_at(text, i)
		sha1_push(s, &chunk, cp)
		i += w
	}
	sha1.update(&s.ctx, chunk[:])
}
string_sha1_update_utf8 :: proc(s: ^String_SHA1, str: string) {
	if len(str) == 0 do return
	string_sha1_flush_leftover(s)
	sha1.update(&s.ctx, transmute([]u8)str)
}
string_sha1_update :: proc {
	string_sha1_update_utf16,
	string_sha1_update_utf8,
}

@(private = "file")
sha1_push :: proc(s: ^String_SHA1, chunk: ^[dynamic; 256]u8, cp: u32) {
	if len(chunk) + 4 > cap(chunk) {
		sha1.update(&s.ctx, chunk[:])
		clear(chunk)
	}
	switch {
	case cp < 0x80: append(chunk, u8(cp))
	case cp < 0x800: append(chunk, u8(0xC0 | cp >> 6), u8(0x80 | cp & 0x3F))
	case cp >= 0xD800 && cp <= 0xDFFF: append(chunk, 0xEF, 0xBF, 0xBD)
	case cp < 0x10000: append(chunk, u8(0xE0 | cp >> 12), u8(0x80 | cp >> 6 & 0x3F), u8(0x80 | cp & 0x3F))
	case: append(chunk, u8(0xF0 | cp >> 18), u8(0x80 | cp >> 12 & 0x3F), u8(0x80 | cp >> 6 & 0x3F), u8(0x80 | cp & 0x3F))
	}
}

@(private = "file")
string_sha1_flush_leftover :: proc(s: ^String_SHA1) {
	if s.leftover_high_surrogate == 0 do return
	s.leftover_high_surrogate = 0
	sha1.update(&s.ctx, []u8{0xEF, 0xBF, 0xBD})
}

// 40 hex digits, owned by the caller. Can be called more than once.
string_sha1_digest :: proc(s: ^String_SHA1, allocator := context.allocator) -> string {
	if !s.finished {
		s.finished = true
		string_sha1_flush_leftover(s)
		sha1.final(&s.ctx, s.digest[:])
	}
	HEX := "0123456789abcdef"
	out := make([]u8, 2 * len(s.digest), allocator)
	for b, i in s.digest do out[2 * i], out[2 * i + 1] = HEX[b >> 4], HEX[b & 15]
	return string(out)
}
