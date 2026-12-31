// Ported from vscode/src/vs/editor/common/core/characterClassifier.ts (MIT)
package editor_common

import "base:intrinsics"

// A fast map from UTF-16 units (or code points) to a small enum. Initialize it with character_classifier_init.
Character_Classifier :: struct($T: typeid) where intrinsics.type_is_enum(T) || intrinsics.type_is_integer(T) {
	ascii_map:     [256]u8,
	others:        map[int]u8,
	default_value: u8,
}

character_classifier_init :: proc(c: ^Character_Classifier($T), default_value: T, allocator := context.allocator) {
	c.default_value = u8(default_value)
	c.others = make(map[int]u8, allocator)
	for &v in c.ascii_map do v = c.default_value
}

character_classifier_destroy :: proc(c: ^Character_Classifier($T)) {
	delete(c.others)
	c.others = nil
}

character_classifier_set :: proc(c: ^Character_Classifier($T), char_code: int, value: T) {
	if char_code >= 0 && char_code < 256 do c.ascii_map[char_code] = u8(value)
	else do c.others[char_code] = u8(value)
}

character_classifier_get :: proc(c: ^Character_Classifier($T), char_code: int) -> T {
	if char_code >= 0 && char_code < 256 do return T(c.ascii_map[char_code])
	value := c.others[char_code]
	return T(value if value != 0 else c.default_value) // upstream: a stored 0 gives the default
}

character_classifier_clear :: proc(c: ^Character_Classifier($T)) {
	for &v in c.ascii_map do v = c.default_value
	clear(&c.others)
}

// The zero value is an empty set.
Character_Set :: struct {
	ascii:  bit_set[0 ..< 128],
	others: map[int]struct{},
}

character_set_add :: proc(s: ^Character_Set, char_code: int) {
	if char_code >= 0 && char_code < 128 do s.ascii += {char_code}
	else do s.others[char_code] = {}
}

character_set_has :: proc(s: ^Character_Set, char_code: int) -> bool {
	if char_code >= 0 && char_code < 128 do return char_code in s.ascii
	return char_code in s.others
}

character_set_clear :: proc(s: ^Character_Set) {
	s.ascii = {}
	clear(&s.others)
}

character_set_destroy :: proc(s: ^Character_Set) {
	delete(s.others)
	s^ = {}
}
