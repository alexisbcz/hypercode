// Ported from vscode/src/vs/base/common/navigator.ts (MIT)
package base

// Walks over a borrowed array. All results are nil when the position is before the first or after the last item.
Array_Navigator :: struct($T: typeid) {
	items:             []T,
	start, end, index: int,
}

// `index` defaults to the position before `start`.
array_navigator_create :: proc(items: []$T, start := 0, end: Maybe(int) = nil, index: Maybe(int) = nil) -> Array_Navigator(T) {
	return {items, start, end.? or_else len(items), index.? or_else start - 1}
}

array_navigator_current :: proc(n: ^Array_Navigator($T)) -> Maybe(T) {
	if n.index == n.start - 1 || n.index == n.end || n.index < 0 || n.index >= len(n.items) do return nil
	return n.items[n.index]
}

array_navigator_next :: proc(n: ^Array_Navigator($T)) -> Maybe(T) {
	n.index = min(n.index + 1, n.end)
	return array_navigator_current(n)
}

array_navigator_previous :: proc(n: ^Array_Navigator($T)) -> Maybe(T) {
	n.index = max(n.index - 1, n.start - 1)
	return array_navigator_current(n)
}

array_navigator_first :: proc(n: ^Array_Navigator($T)) -> Maybe(T) {
	n.index = n.start
	return array_navigator_current(n)
}

array_navigator_last :: proc(n: ^Array_Navigator($T)) -> Maybe(T) {
	n.index = n.end - 1
	return array_navigator_current(n)
}
