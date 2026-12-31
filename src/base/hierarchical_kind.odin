// Ported from vscode/src/vs/base/common/hierarchicalKind.ts (MIT)
package base

import "core:strings"

// Dot-separated kinds such as `refactor.extract`; compare them with `==`.
Hierarchical_Kind :: struct {
	value: string,
}

HIERARCHICAL_KIND_SEP :: "."
HIERARCHICAL_KIND_NONE :: Hierarchical_Kind{"@@none@@"} // special kind that matches nothing
HIERARCHICAL_KIND_EMPTY :: Hierarchical_Kind{""}

hierarchical_kind_contains :: proc(k, other: Hierarchical_Kind) -> bool {
	if k == other || k.value == "" do return true
	return strings.has_prefix(other.value, k.value) && strings.has_prefix(other.value[len(k.value):], HIERARCHICAL_KIND_SEP)
}

hierarchical_kind_intersects :: proc(k, other: Hierarchical_Kind) -> bool {
	return hierarchical_kind_contains(k, other) || hierarchical_kind_contains(other, k)
}

// The value is owned by the caller.
hierarchical_kind_append :: proc(k: Hierarchical_Kind, parts: ..string, allocator := context.allocator) -> Hierarchical_Kind {
	joined := strings.join(parts, HIERARCHICAL_KIND_SEP, context.temp_allocator)
	if k.value == "" do return {strings.clone(joined, allocator)}
	if len(parts) == 0 do return {strings.clone(k.value, allocator)}
	return {strings.concatenate({k.value, HIERARCHICAL_KIND_SEP, joined}, allocator)}
}
