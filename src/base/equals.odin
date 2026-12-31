// Ported from vscode/src/vs/base/common/equals.ts (MIT)
// `structuralEquals` is js_value_equals, `arrayEquals` is slice.equal or arrays_equals.
package base

// Whether both values are nil, or equal according to `equals`.
equals_if_defined :: proc(a, b: Maybe($T), data: rawptr, equals: proc(data: rawptr, a, b: T) -> bool) -> bool {
	x, x_ok := a.?
	y, y_ok := b.?
	if !x_ok || !y_ok do return x_ok == y_ok
	return equals(data, x, y)
}
