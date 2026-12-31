// Ported from vscode/src/vs/base/common/cache.ts (MIT)
package base

import "base:intrinsics"

// Caches just the last key and value. The caller owns the values.
Lru_Cached_Function :: struct($A, $R: typeid) where intrinsics.type_is_comparable(A) {
	data:       rawptr,
	fn:         proc(data: rawptr, arg: A) -> R,
	last_arg:   A,
	last_cache: R,
	has_cache:  bool,
}

lru_cached_function_get :: proc(c: ^Lru_Cached_Function($A, $R), arg: A) -> R {
	if !c.has_cache || c.last_arg != arg {
		c.last_cache = c.fn(c.data, arg)
		c.last_arg = arg
		c.has_cache = true
	}
	return c.last_cache
}

// Unbounded. Set `data` and `fn`; `cached_values` keeps insertion order. Arguments and values are not copied.
Cached_Function :: struct($A, $R: typeid) where intrinsics.type_is_comparable(A) {
	data:          rawptr,
	fn:            proc(data: rawptr, arg: A) -> R,
	cached_values: Js_Map(A, R),
}

cached_function_get :: proc(c: ^Cached_Function($A, $R), arg: A) -> R {
	if value, ok := js_map_get(&c.cached_values, arg); ok do return value
	value := c.fn(c.data, arg)
	js_map_set(&c.cached_values, arg, value)
	return value
}

cached_function_destroy :: proc(c: ^Cached_Function($A, $R)) {
	js_map_destroy(&c.cached_values)
}
