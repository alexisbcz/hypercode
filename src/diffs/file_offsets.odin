// Ported from pierre/packages/diffs/src/utils/computeFileOffsets.ts (Apache-2.0)
// Line starts of a text. "\n", "\r\n" and a lone "\r" each end a line, and a break at the end starts an empty last line.
package diffs

import "hc:base"

@(private = "file")
next_line :: proc(units: []u16, from: int) -> int #no_bounds_check {
	for i in from ..< len(units) {
		if units[i] > '\r' do continue
		if units[i] == '\n' do return i + 1
		if units[i] == '\r' do return i + 2 if i + 1 < len(units) && units[i + 1] == '\n' else i + 1
	}
	return -1
}

count_line_breaks :: proc(contents: string16) -> int {
	units := base.text_units(contents)
	count := 0
	for at := next_line(units, 0); at >= 0; at = next_line(units, at) do count += 1
	return count
}

// The offset of each line start; the first is 0.
compute_line_offsets :: proc(contents: string16, allocator := context.allocator) -> []int {
	units := base.text_units(contents)
	offsets := make([]int, count_line_breaks(contents) + 1, allocator)
	n := 1
	for at := next_line(units, 0); at >= 0; at = next_line(units, at) {
		offsets[n] = at
		n += 1
	}
	return offsets
}

// The lines with their breaks. Unlike split_file_contents, a break at the end gives a final empty line. They point into
// `contents`.
lines_from_file_contents :: proc(contents: string16, allocator := context.allocator) -> []string16 {
	units := base.text_units(contents)
	lines := make([]string16, count_line_breaks(contents) + 1, allocator)
	start := 0
	for &line in lines {
		end := next_line(units, start)
		if end < 0 do end = len(units)
		line = contents[start:end]
		start = end
	}
	return lines
}
