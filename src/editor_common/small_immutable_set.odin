// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/smallImmutableSet.ts (MIT)
package editor_common

import "base:runtime"
import "core:slice"

// A set of small numbers. Sets of numbers below 63 are the bits themselves; larger ones are kept once in Small_Immutable_Sets
// and referred to by their index with the top bit set. So equal sets of the same Small_Immutable_Sets are equal numbers.
Small_Immutable_Set :: distinct u64

SMALL_IMMUTABLE_SET_EMPTY :: Small_Immutable_Set(0)

@(private = "file")
LARGE :: Small_Immutable_Set(1) << 63

// The zero value is ready to use.
Small_Immutable_Sets :: struct {
	large:     [dynamic][]u64, // without trailing zero words
	allocator: runtime.Allocator,
}

small_immutable_sets_destroy :: proc(s: ^Small_Immutable_Sets) {
	for words in s.large do delete(words, s.allocator)
	delete(s.large)
	s^ = {}
}

@(private = "file")
words_of :: proc(s: ^Small_Immutable_Sets, set: ^Small_Immutable_Set) -> []u64 {
	if set^ & LARGE != 0 do return s.large[set^ &~ LARGE]
	return ([^]u64)(set)[:1]
}

@(private = "file")
intern :: proc(s: ^Small_Immutable_Sets, raw_words: []u64) -> Small_Immutable_Set {
	words := raw_words
	for len(words) > 1 && words[len(words) - 1] == 0 do words = words[:len(words) - 1]
	if len(words) == 1 && words[0] & u64(LARGE) == 0 do return Small_Immutable_Set(words[0])
	for known, i in s.large do if slice.equal(known, words) do return LARGE | Small_Immutable_Set(i)
	if s.allocator.procedure == nil {
		s.allocator = context.allocator
		s.large.allocator = s.allocator
	}
	append(&s.large, slice.clone(words, s.allocator))
	return LARGE | Small_Immutable_Set(len(s.large) - 1)
}

small_immutable_set_add :: proc(s: ^Small_Immutable_Sets, set: Small_Immutable_Set, key: int) -> Small_Immutable_Set {
	if set & LARGE == 0 && key < 63 do return set | (Small_Immutable_Set(1) << uint(key))
	copied := set
	old := words_of(s, &copied)
	words := make([]u64, max(len(old), key / 64 + 1))
	defer delete(words)
	copy(words, old)
	words[key / 64] |= 1 << uint(key % 64)
	return intern(s, words)
}

small_immutable_set_merge :: proc(s: ^Small_Immutable_Sets, a, b: Small_Immutable_Set) -> Small_Immutable_Set {
	if (a | b) & LARGE == 0 do return a | b
	if a == b || b == 0 do return a
	if a == 0 do return b
	copied_a, copied_b := a, b
	wa, wb := words_of(s, &copied_a), words_of(s, &copied_b)
	words := make([]u64, max(len(wa), len(wb)))
	defer delete(words)
	copy(words, wa)
	for w, i in wb do words[i] |= w
	return intern(s, words)
}

small_immutable_set_intersects :: proc(s: ^Small_Immutable_Sets, a, b: Small_Immutable_Set) -> bool {
	if (a | b) & LARGE == 0 do return a & b != 0
	copied_a, copied_b := a, b
	wa, wb := words_of(s, &copied_a), words_of(s, &copied_b)
	for i in 0 ..< min(len(wa), len(wb)) do if wa[i] & wb[i] != 0 do return true
	return false
}

// Gives texts consecutive numbers. The zero value is ready to use.
Dense_Key_Provider :: struct {
	items:     map[string]int, // the keys are owned
	allocator: runtime.Allocator,
}

dense_key_provider_get_key :: proc(p: ^Dense_Key_Provider, value: string) -> int {
	if existing, ok := p.items[value]; ok do return existing
	if p.allocator.procedure == nil {
		p.allocator = context.allocator
		p.items.allocator = p.allocator
	}
	key := len(p.items)
	p.items[string(slice.clone(transmute([]u8)value, p.allocator))] = key
	return key
}

dense_key_provider_destroy :: proc(p: ^Dense_Key_Provider) {
	for key in p.items do delete(key, p.allocator)
	delete(p.items)
	p^ = {}
}
