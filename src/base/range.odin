// Ported from vscode/src/vs/base/common/range.ts (MIT)
// One-dimensional ranges in pixels or indexes. The editor's text ranges are a different type, in editor_common.
package base

Range :: struct {
	start, end: f64,
}

Ranged_Group :: struct {
	range: Range,
	size:  f64,
}

// {0, 0} if the intersection is empty.
range_intersect :: proc(one, other: Range) -> Range {
	result := Range{max(one.start, other.start), min(one.end, other.end)}
	return {} if range_is_empty(result) || one.start >= other.end || other.start >= one.end else result
}

range_is_empty :: proc(range: Range) -> bool {
	return range.end - range.start <= 0
}

range_intersects :: proc(one, other: Range) -> bool {
	return !range_is_empty(range_intersect(one, other))
}

// The parts of `one` before and after `other`; `count` tells how many of them are not empty.
range_relative_complement :: proc(one, other: Range) -> (result: [2]Range, count: int) {
	first := Range{one.start, min(other.start, one.end)}
	second := Range{max(other.end, one.start), one.end}
	for r in ([2]Range{first, second}) do if !range_is_empty(r) {
		result[count] = r
		count += 1
	}
	return
}
