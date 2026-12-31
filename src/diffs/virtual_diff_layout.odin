// Ported from pierre/packages/diffs/src/utils/virtualDiffLayout.ts (Apache-2.0)
// Which lines of the collapsed regions show, and how much space separators take.
package diffs

import "core:log"

// How a collapsed region of `range_size` unchanged lines shows: `from_start` lines at its top, `from_end` at its bottom.
Expanded_Region_Result :: struct {
	from_start:      int,
	from_end:        int,
	range_size:      int,
	collapsed_lines: int, // still hidden
	render_all:      bool,
}

Hunk_Separator_Layout :: struct {
	height:       f64,
	gap_before:   f64,
	gap_after:    f64,
	total_height: f64,
}

// 1-based lines a hunk covers on one side; `end` is exclusive.
get_hunk_line_range :: proc(hunk: ^Hunk, side: Selection_Side) -> (start, end: int) {
	first := hunk.addition_start if side == .Additions else hunk.deletion_start
	count := hunk.addition_count if side == .Additions else hunk.deletion_count
	return get_hunk_side_start_boundary(first, count) + 1, get_hunk_side_end_boundary(first, count) + 1
}

// The expansion of one collapsed region after it opens `line_count` more lines: .Up from its start, .Down from its end.
grow_expanded_region :: proc(region: Hunk_Expansion_Region, direction: Expansion_Directions, line_count: int) -> Hunk_Expansion_Region {
	grown := region
	if direction == .Up || direction == .Both do grown.from_start += line_count
	if direction == .Down || direction == .Both do grown.from_end += line_count
	return grown
}

@(private = "file")
expansion_of :: proc(expanded: Expanded_Hunks, hunk_index: int) -> Hunk_Expansion_Region {
	return expanded.regions[hunk_index] if expanded.regions != nil else {}
}

// The visible parts of the collapsed lines before a hunk.
get_expanded_region :: proc(
	is_partial: bool,
	range_size: int,
	expanded: Expanded_Hunks,
	hunk_index: int,
	collapsed_context_threshold: int,
) -> Expanded_Region_Result {
	size := max(range_size, 0)
	if size == 0 || is_partial do return {range_size = size, collapsed_lines = size}
	if expanded.all || size <= collapsed_context_threshold do return {from_start = size, range_size = size, render_all = true}

	region := expansion_of(expanded, hunk_index)
	from_start := clamp(region.from_start, 0, size)
	from_end := clamp(region.from_end, 0, size)
	if from_start + from_end >= size do return {from_start = size, range_size = size, render_all = true}
	return {from_start = from_start, from_end = from_end, range_size = size, collapsed_lines = size - from_start - from_end}
}

// Lines after the last hunk on each side. false when the diff has no such lines or does not hold them.
@(private = "file")
trailing_lines :: proc(diff: ^File_Diff_Metadata) -> (additions, deletions: int, ok: bool) {
	if len(diff.hunks) == 0 || diff.is_partial || len(diff.addition_lines) == 0 || len(diff.deletion_lines) == 0 do return
	last := &diff.hunks[len(diff.hunks) - 1]
	additions = len(diff.addition_lines) - get_hunk_side_end_boundary(last.addition_start, last.addition_count)
	deletions = len(diff.deletion_lines) - get_hunk_side_end_boundary(last.deletion_start, last.deletion_count)
	return additions, deletions, additions > 0 || deletions > 0
}

has_trailing_context :: proc(diff: ^File_Diff_Metadata) -> bool {
	_, _, ok := trailing_lines(diff)
	return ok
}

// The number of unchanged lines after the last hunk. Upstream throws when the sides disagree, which only a damaged diff can
// cause; here the shorter side counts.
get_trailing_context_range_size :: proc(diff: ^File_Diff_Metadata) -> int {
	additions, deletions, ok := trailing_lines(diff)
	if !ok do return 0
	if additions != deletions do log.errorf("trailing context mismatch (additions=%d, deletions=%d) for %s", additions, deletions, diff.name)
	return max(min(additions, deletions), 0)
}

// The visible part of the collapsed lines after the last hunk; it only opens from its start. false when there are none.
get_trailing_expanded_region :: proc(
	diff: ^File_Diff_Metadata,
	hunk_index: int,
	expanded: Expanded_Hunks,
	collapsed_context_threshold: int,
) -> (
	region: Expanded_Region_Result,
	ok: bool,
) {
	if hunk_index != len(diff.hunks) - 1 do return
	size := get_trailing_context_range_size(diff)
	if size <= 0 do return
	if expanded.all || size <= collapsed_context_threshold do return {from_start = size, range_size = size, render_all = true}, true
	from_start := clamp(expansion_of(expanded, len(diff.hunks)).from_start, 0, size)
	return {from_start = from_start, range_size = size, collapsed_lines = size - from_start, render_all = from_start >= size}, true
}

// Whether a 1-based line of one side has no row because it is hidden in collapsed context. false for lines outside the diff.
is_diff_line_in_collapsed_context :: proc(
	diff: ^File_Diff_Metadata,
	line_number: int,
	side: Selection_Side,
	expanded: Expanded_Hunks,
	collapsed_context_threshold: int,
) -> bool {
	if expanded.all || diff.is_partial do return false
	hunk_end := 0
	for &hunk, hunk_index in diff.hunks {
		hunk_start: int
		hunk_start, hunk_end = get_hunk_line_range(&hunk, side)
		if line_number < hunk_start {
			region := get_expanded_region(diff.is_partial, hunk.collapsed_before, expanded, hunk_index, collapsed_context_threshold)
			gap_start := hunk_start - region.range_size
			return !region.render_all && line_number >= gap_start + region.from_start && line_number < hunk_start - region.from_end
		}
		if line_number < hunk_end do return false
	}
	region, ok := get_trailing_expanded_region(diff, len(diff.hunks) - 1, expanded, collapsed_context_threshold)
	if !ok || region.render_all do return false
	return line_number >= hunk_end + region.from_start && line_number < hunk_end + region.range_size
}

get_hunk_separator_height :: proc(type: Hunk_Separators, metrics: Virtual_File_Metrics) -> f64 {
	return metrics.hunk_separator_height.? or_else get_default_hunk_separator_height(type)
}

get_hunk_separator_gap :: proc(type: Hunk_Separators, metrics: Virtual_File_Metrics) -> f64 {
	#partial switch type {
	case .Simple, .Metadata, .Line_Info_Basic: return 0
	}
	return metrics.spacing
}

has_leading_hunk_separator :: proc(type: Hunk_Separators, hunk_index: int, hunk_specs: string16) -> bool {
	#partial switch type {
	case .Simple: return hunk_index > 0
	case .Metadata: return len(hunk_specs) > 0
	}
	return true
}

has_trailing_hunk_separator :: proc(type: Hunk_Separators) -> bool {
	return type != .Simple && type != .Metadata
}

// The space of the separator before a hunk, as the stylesheet lays it out. All 0 when there is none.
get_leading_hunk_separator_layout :: proc(
	type: Hunk_Separators,
	metrics: Virtual_File_Metrics,
	hunk_index: int,
	hunk_specs: string16,
) -> (
	layout: Hunk_Separator_Layout,
	ok: bool,
) #optional_ok {
	if !has_leading_hunk_separator(type, hunk_index, hunk_specs) do return
	height := get_hunk_separator_height(type, metrics)
	gap := get_hunk_separator_gap(type, metrics)
	gap_before := gap if hunk_index > 0 else 0
	return {height, gap_before, gap, gap_before + height + gap}, true
}

// The space of the separator after the last hunk.
get_trailing_hunk_separator_layout :: proc(
	type: Hunk_Separators,
	metrics: Virtual_File_Metrics,
) -> (
	layout: Hunk_Separator_Layout,
	ok: bool,
) #optional_ok {
	if !has_trailing_hunk_separator(type) do return
	height := get_hunk_separator_height(type, metrics)
	gap := get_hunk_separator_gap(type, metrics)
	return {height, gap, 0, gap + height}, true
}
