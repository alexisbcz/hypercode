// Ported from vscode/src/vs/base/common/assert.ts (MIT)
// assert, ok and assertFn are Odin's assert; assertNever is unreachable().
package base

check_adjacent_items :: proc(items: []$T, predicate: proc(item1, item2: T) -> bool) -> bool {
	for i in 0 ..< len(items) - 1 do if !predicate(items[i], items[i + 1]) do return false
	return true
}
