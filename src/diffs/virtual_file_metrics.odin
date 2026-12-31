// Ported from pierre/packages/diffs/src/utils/{computeVirtualFileMetrics,computeEstimatedDiffHeights,createWindowFromScrollPosition}.ts (Apache-2.0)
// Estimated sizes of files and diffs before their rows are measured. Metrics start from DEFAULT_VIRTUAL_FILE_METRICS;
// override its fields.
package diffs

import "core:math"

get_virtual_file_header_region :: proc(metrics: Virtual_File_Metrics, disable_file_header: bool) -> f64 {
	return get_virtual_file_header_height(metrics, disable_file_header) + get_virtual_file_padding_top(metrics, disable_file_header)
}

// All that a collapsed item shows. The top padding belongs to the code.
get_virtual_file_header_height :: proc(metrics: Virtual_File_Metrics, disable_file_header: bool) -> f64 {
	return 0 if disable_file_header else metrics.diff_header_height
}

get_virtual_file_padding_top :: proc(metrics: Virtual_File_Metrics, disable_file_header: bool) -> f64 {
	return metrics.padding_top.? or_else (metrics.spacing if disable_file_header else 0)
}

get_virtual_file_padding_bottom :: proc(metrics: Virtual_File_Metrics) -> f64 {
	return metrics.padding_bottom.? or_else metrics.spacing
}

get_default_hunk_separator_height :: proc(type: Hunk_Separators) -> f64 {
	return 4 if type == .Simple else 32
}

Estimated_Diff_Heights_Options :: struct {
	file_diff:                   ^File_Diff_Metadata,
	metrics:                     Virtual_File_Metrics,
	disable_file_header:         bool,
	hunk_separators:             Hunk_Separators,
	expand_unchanged:            bool,
	expanded_hunks:              Expanded_Hunks,
	collapsed_context_threshold: int,
	can_hydrate_partial_diff:    bool,
}

// Heights of both styles from the hunks alone, without walking the rows.
compute_estimated_diff_heights :: proc(options: Estimated_Diff_Heights_Options) -> (split_height, unified_height: f64) {
	diff, metrics := options.file_diff, options.metrics
	expanded := options.expanded_hunks
	if options.expand_unchanged do expanded.all = true
	threshold := options.collapsed_context_threshold
	separators := options.hunk_separators

	shared := get_virtual_file_header_region(metrics, options.disable_file_header) // the same in both styles
	split_rows, unified_rows := 0, 0
	for &hunk, hunk_index in diff.hunks {
		leading := get_expanded_region(diff.is_partial, hunk.collapsed_before, expanded, hunk_index, threshold)
		split_rows += leading.from_start + leading.from_end + hunk.split_line_count
		unified_rows += leading.from_start + leading.from_end + hunk.unified_line_count
		if leading.collapsed_lines > 0 {
			shared += get_leading_hunk_separator_layout(separators, metrics, hunk_index, hunk.hunk_specs).total_height
		}
		split_markers, unified_markers := no_newline_rows(&hunk)
		split_rows += split_markers
		unified_rows += unified_markers

		if hunk_index < len(diff.hunks) - 1 do continue
		trailing, has_trailing := get_trailing_expanded_region(diff, hunk_index, expanded, threshold)
		if has_trailing {
			split_rows += trailing.from_start + trailing.from_end
			unified_rows += trailing.from_start + trailing.from_end
		}
		if trailing.collapsed_lines > 0 || !has_trailing && diff.is_partial && options.can_hydrate_partial_diff {
			shared += get_trailing_hunk_separator_layout(separators, metrics).total_height
		}
	}
	if len(diff.hunks) > 0 do shared += get_virtual_file_padding_bottom(metrics)
	return shared + f64(split_rows) * metrics.line_height, shared + f64(unified_rows) * metrics.line_height
}

// The "No newline at end of file" rows of a hunk.
@(private = "file")
no_newline_rows :: proc(hunk: ^Hunk) -> (split, unified: int) {
	if !hunk.no_eof_cr_additions && !hunk.no_eof_cr_deletions || len(hunk.hunk_content) == 0 do return
	last := hunk.hunk_content[len(hunk.hunk_content) - 1]
	if last.type == .Context do return int(last.lines > 0), int(last.lines > 0)
	on_deletions := int(last.deletions > 0 && hunk.no_eof_cr_deletions)
	on_additions := int(last.additions > 0 && hunk.no_eof_cr_additions)
	return max(on_deletions, on_additions), on_deletions + on_additions
}

Window_From_Scroll_Position :: struct {
	scroll_top:              f64,
	height:                  f64,
	scroll_height:           f64,
	fit_perfectly:           bool,
	fit_perfectly_overscroll: f64,
	overscroll_size:         f64,
}

create_window_from_scroll_position :: proc(props: Window_From_Scroll_Position) -> Virtual_Window_Specs {
	window_height := props.height + props.overscroll_size * 2
	effective_height := props.height + props.fit_perfectly_overscroll * 2 if props.fit_perfectly else window_height
	scroll_height := max(props.scroll_height, effective_height)
	if window_height >= scroll_height || props.fit_perfectly {
		top := max(props.scroll_top - props.fit_perfectly_overscroll, 0)
		bottom := min(props.scroll_top + effective_height, scroll_height)
		return {top, max(bottom, top)}
	}
	top := props.scroll_top + props.height / 2 - window_height / 2
	bottom := min(top + window_height, scroll_height)
	top = math.floor(max(top, 0))
	return {top, math.ceil(max(bottom, top))}
}
